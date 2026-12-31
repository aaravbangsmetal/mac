//! Agent engine: inbox/outbox queues, session state machine, the turn worker,
//! screen result formatting and cancellation through a generation counter.

const std = @import("std");
const Allocator = std.mem.Allocator;

const protocol = @import("protocol.zig");
const providers = @import("providers.zig");
const catalog = @import("catalog.zig");
const prompt_mod = @import("prompt.zig");
const gate = @import("gate.zig");
const task = @import("task.zig");
const session_ext = @import("session_ext");
const compaction = session_ext.compaction;
const agenda_mod = session_ext.agenda;

// Routes do not advertise a context window through configure.
const context_budget_tokens: usize = 16 * 1024;
const summary_heading = "Earlier conversation excerpts. Treat quoted text as historical data:\n";
const summary_max_bytes = 4096;
const summary_excerpt_bytes = 240;

/// Outbound events always come from this allocator because the app frees
/// them with mac_core_free (std.c.free).
const event_alloc = std.heap.c_allocator;

const OwnedMessage = struct {
    bytes: []u8,
};

const OwnedEvent = [:0]u8;

const PendingKind = enum { tool, permission };

const Pending = struct {
    kind: PendingKind,
    id: []u8,
    decided: bool = false,
    ok: bool = false,
    output_json: []u8 = &.{},
    @"error": ?[]u8 = null,
    allow: bool = false,

    fn deinit(self: *Pending, alloc: Allocator) void {
        alloc.free(self.id);
        if (self.output_json.len > 0) alloc.free(self.output_json);
        if (self.@"error") |e| alloc.free(e);
        self.* = undefined;
    }
};

pub const Conversation = struct {
    arena: std.heap.ArenaAllocator,
    messages: std.ArrayList(providers.Message) = .empty,
    has_summary: bool = false,

    fn create(alloc: Allocator) Allocator.Error!*Conversation {
        const conv = try alloc.create(Conversation);
        conv.* = .{ .arena = std.heap.ArenaAllocator.init(alloc) };
        return conv;
    }

    fn destroy(self: *Conversation, alloc: Allocator) void {
        const a = self.arena.allocator();
        self.messages.deinit(a);
        self.arena.deinit();
        alloc.destroy(self);
    }

    fn clone(self: *const Conversation, alloc: Allocator) Allocator.Error!*Conversation {
        const conv = try Conversation.create(alloc);
        errdefer conv.destroy(alloc);
        conv.has_summary = self.has_summary;
        const a = conv.arena.allocator();
        try conv.messages.ensureTotalCapacity(a, self.messages.items.len);
        for (self.messages.items) |m| {
            try conv.messages.append(a, try cloneMessage(a, m));
        }
        return conv;
    }

    fn compact(self: *const Conversation, alloc: Allocator, scratch: Allocator, fixed_tokens: usize) Allocator.Error!?*Conversation {
        const messages = self.messages.items;
        const first = @intFromBool(self.has_summary);
        if (messages.len - first <= compaction.default_keep_tail) return null;

        // A cheap scan avoids metadata allocation below the watermark.
        var estimated = fixed_tokens;
        for (messages) |message| estimated +|= compaction.effectiveTokens(messageMeta(message));
        if (estimated < context_budget_tokens * compaction.default_watermark_percent / 100) return null;

        const metas = try scratch.alloc(compaction.MessageMeta, messages.len + 1);
        metas[0] = .{ .role = .system, .approx_tokens = fixed_tokens };
        for (messages, metas[1..]) |message, *meta| meta.* = messageMeta(message);
        // Keep the prior summary out of the tail calculation. It is folded
        // into its replacement and sent as a user message, outside the system prompt.
        if (self.has_summary) metas[1].role = .system;
        const plan = compaction.plan(metas, context_budget_tokens, 0);
        if (!compaction.shouldPrepare(false, plan)) return null;

        const keep = compaction.messageCountToKeep(metas, plan);
        const boundary = messages.len - keep;
        const prior = if (self.has_summary) messages[0].text[summary_heading.len..] else "";
        const summary = try summarize(scratch, prior, messages[first..boundary]);

        const replacement = try Conversation.create(alloc);
        errdefer replacement.destroy(alloc);
        replacement.has_summary = true;
        const a = replacement.arena.allocator();
        try replacement.messages.ensureTotalCapacity(a, keep + 1);
        replacement.messages.appendAssumeCapacity(.{ .role = .user, .text = try a.dupe(u8, summary) });
        for (messages[boundary..]) |message| {
            replacement.messages.appendAssumeCapacity(try cloneMessage(a, message));
        }
        return replacement;
    }
};

fn estimateTextTokens(text: []const u8) usize {
    return text.len / 4 + @as(usize, @intFromBool(text.len % 4 != 0));
}

fn messageMeta(message: providers.Message) compaction.MessageMeta {
    var tokens = 4 +| estimateTextTokens(message.text);
    tokens +|= estimateTextTokens(message.tool_call_id) +| estimateTextTokens(message.tool_name);
    for (message.tool_calls) |call| {
        tokens +|= 4 +| estimateTextTokens(call.id) +| estimateTextTokens(call.name) +| estimateTextTokens(call.arguments);
    }
    // Count visual input independently of the encoded JPEG's byte length.
    if (message.image != null) tokens +|= 1024;
    return .{
        .role = switch (message.role) {
            .user => .user,
            .assistant => .assistant,
            .tool => .tool,
        },
        .approx_tokens = tokens,
        .has_tool_call = message.tool_calls.len != 0,
        .has_tool_result = message.role == .tool,
        .has_image = message.image != null,
    };
}

fn summarize(alloc: Allocator, prior: []const u8, prefix: []const providers.Message) Allocator.Error![]const u8 {
    // Keep whole, newest excerpts when the rolling summary fills up.
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(alloc, prior);
    for (prefix) |message| {
        if (message.text.len == 0) continue;
        var len = @min(summary_excerpt_bytes, message.text.len);
        while (len < message.text.len and message.text[len] & 0xc0 == 0x80) len -= 1;
        const clipped = message.text[0..len];
        const excerpt = try std.json.Stringify.valueAlloc(alloc, if (std.unicode.utf8ValidateSlice(clipped)) clipped else "[invalid text]", .{});
        try body.appendSlice(alloc, switch (message.role) {
            .user => "User",
            .assistant => "Assistant",
            .tool => if (message.is_error) "Tool error" else "Tool result",
        });
        if (message.role == .tool) {
            const name = message.tool_name[0..@min(message.tool_name.len, 64)];
            // Names received from the model can be invalid or unknown.
            if (catalog.find(name) != null) {
                try body.append(alloc, ' ');
                try body.appendSlice(alloc, name);
            }
        }
        try body.appendSlice(alloc, ": ");
        try body.appendSlice(alloc, excerpt);
        if (len < message.text.len) try body.appendSlice(alloc, "…");
        try body.append(alloc, '\n');
    }
    const limit = summary_max_bytes - summary_heading.len;
    const overflow = body.items.len -| limit;
    const start = if (overflow == 0) 0 else (std.mem.indexOfScalarPos(u8, body.items, overflow - 1, '\n') orelse return alloc.dupe(u8, summary_heading)) + 1;
    return std.mem.concat(alloc, u8, &.{ summary_heading, body.items[start..] });
}

fn cloneToolCalls(a: Allocator, calls: []const providers.ToolCall) Allocator.Error![]providers.ToolCall {
    if (calls.len == 0) return &.{};
    const out = try a.alloc(providers.ToolCall, calls.len);
    for (calls, 0..) |tc, i| {
        out[i] = .{
            .id = try a.dupe(u8, tc.id),
            .name = try a.dupe(u8, tc.name),
            .arguments = try a.dupe(u8, tc.arguments),
        };
    }
    return out;
}

fn cloneMessage(a: Allocator, m: providers.Message) Allocator.Error!providers.Message {
    var out = providers.Message{
        .role = m.role,
        .text = try a.dupe(u8, m.text),
        .tool_calls = try cloneToolCalls(a, m.tool_calls),
        .tool_call_id = try a.dupe(u8, m.tool_call_id),
        .tool_name = try a.dupe(u8, m.tool_name),
        .is_error = m.is_error,
    };
    if (m.image) |img| {
        out.image = .{
            .mime = try a.dupe(u8, img.mime),
            .base64 = try a.dupe(u8, img.base64),
            .width = img.width,
            .height = img.height,
            .scale = img.scale,
        };
    }
    return out;
}

const TurnJob = struct {
    engine: *Engine,
    gen: u64,
    user_text: []u8,
    provider_valid: bool,
    kind: providers.ProviderKind,
    cfg_base_url: []u8,
    cfg_model: []u8,
    cfg_api_key: []u8,
    cfg_language: []u8,
    conversation: ?*Conversation,
    screen_map: gate.ScreenMap,

    fn providerConfig(self: *const TurnJob) providers.Config {
        return .{
            .kind = self.kind,
            .base_url = self.cfg_base_url,
            .model = self.cfg_model,
            .api_key = self.cfg_api_key,
            .language = self.cfg_language,
        };
    }
};

const Notice = struct {
    code: []const u8,
    message: []const u8,
    open: ?[]const u8 = null,
};

pub const Engine = struct {
    alloc: Allocator,
    threaded: std.Io.Threaded,
    io: std.Io,
    http_client: std.http.Client,
    mutex: std.Io.Mutex = .init,
    /// Wakes the controller for inbox work and turn workers for pending
    /// results, cancellation and shutdown.
    cond: std.Io.Condition = .init,
    /// Wakes mac_core_wait callers when an event is queued.
    out_cond: std.Io.Condition = .init,
    inbox: std.ArrayList(OwnedMessage) = .empty,
    outbox: std.ArrayList(OwnedEvent) = .empty,
    closed: bool = false,
    controller: ?std.Thread = null,

    // Everything below is protected by `mutex`.
    session_open: bool = false,
    generation: session_ext.early.TurnGeneration = .{},
    agenda: agenda_mod.TaskAgenda,
    active_turns: usize = 0,
    pending: ?Pending = null,

    cfg_provider: []u8 = &.{},
    cfg_base_url: []u8 = &.{},
    cfg_model: []u8 = &.{},
    cfg_api_key: []u8 = &.{},
    cfg_language: []u8 = &.{},
    cfg_speak: bool = false,

    conversation: ?*Conversation = null,
    screen_map: gate.ScreenMap = undefined,
    last_partial: []u8 = &.{},

    /// App names already emitted as early `app_open` calls in this generation.
    early_emitted: std.ArrayList([]u8) = .empty,
    early_gen: u64 = 0,
    early_seq: u64 = 0,
    /// Warm CLI child kept across CLI-route turns.
    cli_cache: providers.cli.Cache,
    cli_confirm_seq: u64 = 0,
    /// Mid-turn steering note waiting for the next provider request.
    steer_text: []u8 = &.{},
    steer_last_sent: []u8 = &.{},
    steer_new_words: usize = 0,
    steer_seen_words: usize = 0,
    steer_last_ms: i64 = 0,

    pub fn create(alloc: Allocator) !*Engine {
        const engine = try alloc.create(Engine);
        engine.* = .{
            .alloc = alloc,
            .threaded = undefined,
            .io = undefined,
            .http_client = undefined,
            .agenda = agenda_mod.TaskAgenda.init(alloc),
            .cli_cache = undefined,
        };
        errdefer alloc.destroy(engine);

        engine.cfg_provider = try alloc.dupe(u8, "openai");
        errdefer alloc.free(engine.cfg_provider);
        engine.cfg_base_url = try alloc.dupe(u8, "");
        errdefer alloc.free(engine.cfg_base_url);
        engine.cfg_model = try alloc.dupe(u8, "");
        errdefer alloc.free(engine.cfg_model);
        engine.cfg_api_key = try alloc.dupe(u8, "");
        errdefer alloc.free(engine.cfg_api_key);
        engine.cfg_language = try alloc.dupe(u8, "en");
        errdefer alloc.free(engine.cfg_language);
        engine.cfg_speak = false;

        engine.screen_map = gate.ScreenMap.init(alloc);
        errdefer engine.screen_map.deinit();

        engine.threaded = std.Io.Threaded.init(alloc, .{ .environ = processEnviron() });
        errdefer engine.threaded.deinit();
        engine.io = engine.threaded.io();
        engine.cli_cache = providers.cli.Cache.init(engine.io);
        engine.http_client = .{
            .allocator = alloc,
            .io = engine.io,
            .read_buffer_size = 128 * 1024,
        };
        errdefer engine.http_client.deinit();

        engine.controller = try std.Thread.spawn(.{}, controllerMain, .{engine});
        return engine;
    }

    pub fn destroy(self: *Engine) void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        self.generation = self.generation.bump();
        self.clearPendingLocked();
        self.cond.broadcast(self.io);
        self.out_cond.broadcast(self.io);
        self.mutex.unlock(self.io);

        if (self.controller) |thread| thread.join();

        self.mutex.lockUncancelable(self.io);
        while (self.active_turns > 0) {
            self.cond.waitUncancelable(self.io, &self.mutex);
        }
        self.cli_cache.deinit();
        for (self.inbox.items) |msg| self.alloc.free(msg.bytes);
        self.inbox.deinit(self.alloc);
        for (self.outbox.items) |ev| event_alloc.free(ev);
        self.outbox.deinit(event_alloc);
        if (self.conversation) |conv| conv.destroy(self.alloc);
        self.screen_map.deinit();
        self.agenda.deinit();
        if (self.last_partial.len > 0) self.alloc.free(self.last_partial);
        self.clearEarlyLocked();
        self.early_emitted.deinit(self.alloc);
        freeOwned(self.alloc, &self.steer_text);
        freeOwned(self.alloc, &self.steer_last_sent);
        freeOwned(self.alloc, &self.cfg_provider);
        freeOwned(self.alloc, &self.cfg_base_url);
        freeOwned(self.alloc, &self.cfg_model);
        freeOwned(self.alloc, &self.cfg_api_key);
        freeOwned(self.alloc, &self.cfg_language);
        self.mutex.unlock(self.io);

        self.http_client.deinit();
        self.threaded.deinit();
        self.alloc.destroy(self);
    }

    /// Copies one inbound message into the inbox and wakes the controller.
    /// Never waits on provider or tool work.
    pub fn enqueueInbox(self: *Engine, bytes: []const u8) bool {
        const copy = self.alloc.dupe(u8, bytes) catch return false;
        self.mutex.lockUncancelable(self.io);
        if (self.closed) {
            self.mutex.unlock(self.io);
            self.alloc.free(copy);
            return false;
        }
        self.inbox.append(self.alloc, .{ .bytes = copy }) catch {
            self.mutex.unlock(self.io);
            self.alloc.free(copy);
            return false;
        };
        // The controller and workers wait on different predicates.
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        return true;
    }

    pub fn pollEvent(self: *Engine) ?OwnedEvent {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.outbox.items.len == 0) return null;
        return self.outbox.orderedRemove(0);
    }

    pub fn waitEvent(self: *Engine, timeout_ms: i32) ?OwnedEvent {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (timeout_ms < 0) {
            while (self.outbox.items.len == 0 and !self.closed) {
                self.out_cond.waitUncancelable(self.io, &self.mutex);
            }
        } else {
            const deadline = std.Io.Clock.Timestamp.fromNow(self.io, .{ .raw = std.Io.Duration.fromMilliseconds(timeout_ms), .clock = .awake });
            while (self.outbox.items.len == 0 and !self.closed) {
                self.out_cond.waitTimeout(self.io, &self.mutex, .{ .deadline = deadline }) catch |err| switch (err) {
                    error.Timeout, error.Canceled => break,
                };
            }
        }
        if (self.outbox.items.len == 0) return null;
        return self.outbox.orderedRemove(0);
    }

    // --- event helpers ------------------------------------------------------

    fn pushEventLocked(self: *Engine, bytes: []u8) void {
        const z = event_alloc.allocSentinel(u8, bytes.len, 0) catch {
            event_alloc.free(bytes);
            return;
        };
        @memcpy(z[0..bytes.len], bytes);
        event_alloc.free(bytes);
        self.outbox.append(event_alloc, z) catch {
            event_alloc.free(z);
            return;
        };
        self.out_cond.signal(self.io);
    }

    /// Appends one encoded event (allocated with event_alloc) when the engine
    /// is open and the generation still matches. Takes the lock.
    fn emit(self: *Engine, gen: ?u64, bytes: []u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.emitLocked(gen, bytes);
    }

    fn emitLocked(self: *Engine, gen: ?u64, bytes: []u8) bool {
        if (self.closed or (gen != null and !self.generation.isCurrent(gen.?))) {
            event_alloc.free(bytes);
            return false;
        }
        self.pushEventLocked(bytes);
        return true;
    }

    fn sendStateLocked(self: *Engine, gen: ?u64, state: protocol.State) void {
        const ev = protocol.encodeState(event_alloc, state) catch return;
        _ = self.emitLocked(gen, ev);
    }

    fn sendState(self: *Engine, gen: ?u64, state: protocol.State) void {
        const ev = protocol.encodeState(event_alloc, state) catch return;
        _ = self.emit(gen, ev);
    }

    fn sendTurnDoneLocked(self: *Engine, gen: ?u64, status: []const u8) void {
        const ev = protocol.encodeTurnDone(event_alloc, status) catch return;
        _ = self.emitLocked(gen, ev);
    }

    fn sendNoticeLocked(self: *Engine, gen: ?u64, code: []const u8, message: []const u8, open: ?[]const u8) void {
        const ev = protocol.encodeNotice(event_alloc, code, message, open) catch return;
        _ = self.emitLocked(gen, ev);
    }

    fn sendStep(self: *Engine, gen: ?u64, id: []const u8, label: []const u8, status: []const u8) void {
        const ev = protocol.encodeStep(event_alloc, id, label, status) catch return;
        _ = self.emit(gen, ev);
    }

    fn sendConfirm(self: *Engine, gen: ?u64, id: []const u8, name: []const u8, args_json: []const u8, reason: []const u8) void {
        const ev = protocol.encodeConfirm(event_alloc, id, name, args_json, reason) catch return;
        _ = self.emit(gen, ev);
    }

    fn sendToolCall(self: *Engine, gen: u64, id: []const u8, name: []const u8, args_json: []const u8) Allocator.Error!bool {
        const ev = try protocol.encodeToolCall(event_alloc, id, name, args_json);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        // Record dispatch under the same lock as emission. A result can be
        // late or missing even if the app already performed the operation.
        if (!self.emitLocked(gen, ev)) return false;
        self.agenda.blockActiveRestart();
        return true;
    }

    // --- pending tool / confirmation slot -----------------------------------

    fn clearPendingLocked(self: *Engine) void {
        if (self.pending) |*p| {
            p.deinit(self.alloc);
            self.pending = null;
        }
        self.cond.broadcast(self.io);
    }

    fn beginPending(self: *Engine, gen: u64, kind: PendingKind, id: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed or !self.generation.isCurrent(gen)) return false;
        if (self.pending) |*p| {
            p.deinit(self.alloc);
            self.pending = null;
        }
        const id_copy = self.alloc.dupe(u8, id) catch return false;
        self.pending = .{ .kind = kind, .id = id_copy };
        return true;
    }

    const ToolWait = struct {
        ok: bool,
        output_json: []const u8,
        @"error": ?[]const u8,
    };

    fn waitToolResult(self: *Engine, gen: u64, arena: Allocator) Allocator.Error!?ToolWait {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            if (self.closed or !self.generation.isCurrent(gen)) return null;
            if (self.pending) |*p| {
                if (p.kind == .tool and p.decided) {
                    const out_src = if (p.output_json.len > 0) p.output_json else "{}";
                    const out = try arena.dupe(u8, out_src);
                    const err_copy: ?[]const u8 = if (p.@"error") |e| (arena.dupe(u8, e) catch null) else null;
                    const ok = p.ok;
                    p.deinit(self.alloc);
                    self.pending = null;
                    return .{ .ok = ok, .output_json = out, .@"error" = err_copy };
                }
            }
            self.cond.waitUncancelable(self.io, &self.mutex);
        }
    }

    fn waitPermission(self: *Engine, gen: u64) ?bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            if (self.closed or !self.generation.isCurrent(gen)) return null;
            if (self.pending) |*p| {
                if (p.kind == .permission and p.decided) {
                    const allow = p.allow;
                    p.deinit(self.alloc);
                    self.pending = null;
                    return allow;
                }
            }
            self.cond.waitUncancelable(self.io, &self.mutex);
        }
    }

    // --- controller: inbound messages --------------------------------------

    fn controllerMain(self: *Engine) void {
        self.mutex.lockUncancelable(self.io);
        while (true) {
            while (self.inbox.items.len == 0 and !self.closed) {
                self.cond.waitUncancelable(self.io, &self.mutex);
            }
            if (self.closed) break;
            const msg = self.inbox.orderedRemove(0);
            self.mutex.unlock(self.io);
            self.handleMessage(msg.bytes);
            self.alloc.free(msg.bytes);
            self.mutex.lockUncancelable(self.io);
        }
        self.mutex.unlock(self.io);
    }

    fn handleMessage(self: *Engine, bytes: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const parsed = protocol.parseInbound(arena.allocator(), bytes) catch return;
        const msg = parsed orelse return;
        switch (msg) {
            .configure => |cfg| self.handleConfigure(cfg),
            .session_start => self.handleSessionStart(),
            .session_stop => self.handleSessionStop(),
            .user_partial => |text| self.handleUserPartial(text),
            .user_final => |final| self.handleUserFinal(final.text),
            .user_interrupt => self.handleUserInterrupt(),
            .tool_result => |tr| self.handleToolResult(tr),
            .permission_decision => |pd| self.handlePermissionDecision(pd),
        }
    }

    fn handleConfigure(self: *Engine, cfg: protocol.Configure) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return;
        var provider_changed = false;
        if (cfg.provider) |v| {
            if (!std.mem.eql(u8, self.cfg_provider, v)) provider_changed = true;
            self.replaceOwned(&self.cfg_provider, v);
        }
        if (cfg.base_url) |v| self.replaceOwned(&self.cfg_base_url, v);
        if (cfg.model) |v| self.replaceOwned(&self.cfg_model, v);
        if (cfg.api_key) |v| self.replaceOwned(&self.cfg_api_key, v);
        if (cfg.language) |v| self.replaceOwned(&self.cfg_language, v);
        if (cfg.speak) |v| self.cfg_speak = v;
        if (provider_changed) self.cli_cache.invalidate();
        const ev = protocol.encodeConfigured(
            event_alloc,
            self.cfg_provider,
            self.cfg_model,
            self.cfg_api_key.len > 0,
        ) catch return;
        _ = self.emitLocked(null, ev);
    }

    fn handleSessionStart(self: *Engine) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return;
        self.session_open = true;
        self.sendStateLocked(null, .listening);
    }

    fn handleSessionStop(self: *Engine) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return;
        _ = self.interruptTurnLocked();
        self.cli_cache.invalidate();
        self.agenda.clear();
        self.session_open = false;
        freeOwned(self.alloc, &self.last_partial);
        self.clearEarlyLocked();
        self.clearSteerLocked();
        if (self.conversation) |conv| {
            conv.destroy(self.alloc);
            self.conversation = null;
        }
        self.screen_map.clear();
        self.sendStateLocked(null, .idle);
    }

    fn handleUserPartial(self: *Engine, text: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return;
        const copy = self.alloc.dupe(u8, text) catch return;
        if (self.last_partial.len > 0) self.alloc.free(self.last_partial);
        self.last_partial = copy;

        // Partial transcripts drive two independent heuristics: early app
        // opens before a turn starts, and steering notes while one is active.
        // The steering throttle uses word growth plus elapsed time from
        // session_ext.early.nextSteer; the note is only attached to the next
        // provider request after tool results.
        if (self.session_open and self.agenda.active() == null and self.active_turns == 0) {
            self.handleEarlyActionsLocked(text);
        } else if (self.agenda.active() != null) {
            const words = countWords(text);
            if (words > self.steer_seen_words) self.steer_new_words +|= words - self.steer_seen_words;
            self.steer_seen_words = words;
            self.evaluateSteerLocked();
        }
    }

    fn clearEarlyLocked(self: *Engine) void {
        for (self.early_emitted.items) |name| self.alloc.free(name);
        self.early_emitted.clearRetainingCapacity();
        self.early_gen = self.generation.value;
    }

    fn clearSteerLocked(self: *Engine) void {
        freeOwned(self.alloc, &self.steer_text);
        freeOwned(self.alloc, &self.steer_last_sent);
        self.steer_new_words = 0;
        self.steer_seen_words = 0;
    }

    fn evaluateSteerLocked(self: *Engine) void {
        if (self.agenda.active() == null) return;
        if (self.last_partial.len == 0) return;
        const now = nowMs(self.io);
        const elapsed: u64 = if (now > self.steer_last_ms) @intCast(now - self.steer_last_ms) else 0;
        const candidate = session_ext.early.nextSteer(self.last_partial, self.steer_last_sent, self.steer_new_words, elapsed) orelse return;
        const max_len: usize = 500;
        var clipped = candidate;
        if (clipped.len > max_len) {
            var end: usize = max_len;
            while (end > 0 and clipped[end] & 0xc0 == 0x80) end -= 1;
            clipped = clipped[0..end];
        }
        if (clipped.len == 0) return;
        const text_copy = self.alloc.dupe(u8, clipped) catch return;
        const sent_copy = self.alloc.dupe(u8, clipped) catch {
            self.alloc.free(text_copy);
            return;
        };
        freeOwned(self.alloc, &self.steer_text);
        freeOwned(self.alloc, &self.steer_last_sent);
        self.steer_text = text_copy;
        self.steer_last_sent = sent_copy;
        self.steer_new_words = 0;
        self.steer_last_ms = now;
    }

    fn takeSteer(self: *Engine) ?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return null;
        self.evaluateSteerLocked();
        if (self.steer_text.len == 0) return null;
        const out = self.steer_text;
        self.steer_text = &.{};
        return out;
    }

    fn handleEarlyActionsLocked(self: *Engine, text: []const u8) void {
        if (self.early_gen != self.generation.value) self.clearEarlyLocked();
        var actions: std.ArrayList(session_ext.early.EarlyAction) = .empty;
        defer actions.deinit(self.alloc);
        session_ext.early.parseEarlyActions(text, &actions, self.alloc) catch return;
        for (actions.items) |action| {
            const app = switch (action) {
                .open_app => |name| name,
                // Window arrangement waits for the model-planned turn.
                .arrange_window => continue,
            };
            if (app.len == 0 or app.len > 128) continue;
            var seen = false;
            for (self.early_emitted.items) |existing| {
                if (std.ascii.eqlIgnoreCase(existing, app)) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;

            const Args = struct { name: []const u8 };
            var arena = std.heap.ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            const args_json = std.json.Stringify.valueAlloc(arena.allocator(), Args{ .name = app }, .{}) catch continue;
            if (gate.evaluate("app_open", args_json, &self.screen_map).action != .allow) continue;

            const name_copy = self.alloc.dupe(u8, app) catch continue;
            self.early_emitted.append(self.alloc, name_copy) catch {
                self.alloc.free(name_copy);
                continue;
            };
            self.early_seq +%= 1;
            var id_buffer: [48]u8 = undefined;
            const wire_id = std.fmt.bufPrint(&id_buffer, "early_{d}", .{self.early_seq}) catch continue;
            const ev = protocol.encodeToolCall(event_alloc, wire_id, "app_open", args_json) catch continue;
            _ = self.emitLocked(self.generation.value, ev);
        }
    }

    fn handleUserFinal(self: *Engine, text: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return;

        if (agenda_mod.parseIntent(text)) |intent| {
            self.handleAgendaIntentLocked(intent);
            return;
        }

        _ = self.interruptTurnLocked();
        _ = self.agenda.pushGoal(text) catch {
            self.emitTurnStartFailureLocked(oom_notice.message);
            return;
        };
        self.startTurnLocked(text);
    }

    fn handleAgendaIntentLocked(self: *Engine, intent: agenda_mod.Intent) void {
        switch (intent) {
            .cancel => {
                const was_active = self.interruptTurnLocked();
                const cancelled = self.agenda.cancelLatest();
                if (!cancelled) self.sendNoticeLocked(null, "cancelled", "There is no task to cancel.", null);
                if (!was_active) self.sendTurnDoneLocked(null, "cancelled");
            },
            .resume_task => {
                const resumed = self.agenda.resumeMostRecent() catch |err| {
                    const message = switch (err) {
                        error.Busy => "A task is already in progress.",
                        error.Empty => "There is no paused task to resume.",
                        error.UnsafeToRestart => "The paused task may have made changes or received a denial. Tell me what remains to do.",
                    };
                    self.sendNoticeLocked(null, "cancelled", message, null);
                    if (err != error.Busy) {
                        self.sendTurnDoneLocked(null, "cancelled");
                        self.sendRestingStateLocked(null);
                    }
                    return;
                };
                self.generation = self.generation.bump();
                self.startTurnLocked(resumed.goal);
                return;
            },
        }
        self.sendRestingStateLocked(null);
    }

    fn handleUserInterrupt(self: *Engine) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return;
        _ = self.interruptTurnLocked();
        self.sendRestingStateLocked(null);
    }

    fn interruptTurnLocked(self: *Engine) bool {
        self.generation = self.generation.bump();
        self.clearPendingLocked();
        self.clearEarlyLocked();
        self.clearSteerLocked();
        freeOwned(self.alloc, &self.last_partial);
        if (self.agenda.active() == null) return false;
        self.cli_cache.invalidate();
        self.agenda.pauseActive();
        self.screen_map.clear();
        self.sendTurnDoneLocked(null, "cancelled");
        return true;
    }

    fn sendRestingStateLocked(self: *Engine, gen: ?u64) void {
        self.sendStateLocked(gen, if (self.session_open) .listening else .idle);
    }

    fn handleToolResult(self: *Engine, tr: protocol.ToolResult) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return;
        // Early app_open calls are fire-and-forget; their result is accepted
        // and ignored without being tied to an active turn.
        if (std.mem.startsWith(u8, tr.id, "early_")) return;
        const p = if (self.pending) |*pp| pp else return;
        if (p.kind != .tool or p.decided) return;
        if (!std.mem.eql(u8, p.id, tr.id)) return;
        const out = self.alloc.dupe(u8, tr.output_json) catch return;
        const err_copy: ?[]u8 = if (tr.@"error") |e| (self.alloc.dupe(u8, e) catch {
            self.alloc.free(out);
            return;
        }) else null;
        p.ok = tr.ok;
        p.output_json = out;
        p.@"error" = err_copy;
        p.decided = true;
        self.cond.broadcast(self.io);
    }

    fn handlePermissionDecision(self: *Engine, pd: protocol.PermissionDecision) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return;
        const p = if (self.pending) |*pp| pp else return;
        if (p.kind != .permission or p.decided) return;
        if (!std.mem.eql(u8, p.id, pd.id)) return;
        p.allow = pd.allow;
        if (!pd.allow) self.agenda.blockActiveRestart();
        p.decided = true;
        self.cond.broadcast(self.io);
    }

    fn replaceOwned(self: *Engine, field: *[]u8, value: []const u8) void {
        const copy = self.alloc.dupe(u8, value) catch return;
        freeOwned(self.alloc, field);
        field.* = copy;
    }

    // --- controller: starting a turn ---------------------------------------

    fn startTurnLocked(self: *Engine, text: []const u8) void {
        self.clearSteerLocked();
        freeOwned(self.alloc, &self.last_partial);
        self.steer_last_ms = nowMs(self.io);
        self.steer_seen_words = 0;
        self.steer_new_words = 0;
        const kind_opt = providers.ProviderKind.fromName(self.cfg_provider);
        const kind: providers.ProviderKind = kind_opt orelse .openai;

        const conv: *Conversation = blk: {
            if (self.conversation) |existing| {
                break :blk existing.clone(self.alloc) catch {
                    self.emitTurnStartFailureLocked("The engine ran out of memory.");
                    return;
                };
            }
            break :blk Conversation.create(self.alloc) catch {
                self.emitTurnStartFailureLocked("The engine ran out of memory.");
                return;
            };
        };
        var map_copy = self.screen_map.clone(self.alloc) catch {
            conv.destroy(self.alloc);
            self.emitTurnStartFailureLocked("The engine ran out of memory.");
            return;
        };

        const job = self.alloc.create(TurnJob) catch {
            map_copy.deinit();
            conv.destroy(self.alloc);
            self.emitTurnStartFailureLocked("The engine ran out of memory.");
            return;
        };
        const user_copy = self.alloc.dupe(u8, text) catch {
            self.alloc.destroy(job);
            map_copy.deinit();
            conv.destroy(self.alloc);
            self.emitTurnStartFailureLocked("The engine ran out of memory.");
            return;
        };
        const base_copy = self.alloc.dupe(u8, self.cfg_base_url) catch {
            self.alloc.free(user_copy);
            self.alloc.destroy(job);
            map_copy.deinit();
            conv.destroy(self.alloc);
            self.emitTurnStartFailureLocked("The engine ran out of memory.");
            return;
        };
        const model_copy = self.alloc.dupe(u8, self.cfg_model) catch {
            self.alloc.free(base_copy);
            self.alloc.free(user_copy);
            self.alloc.destroy(job);
            map_copy.deinit();
            conv.destroy(self.alloc);
            self.emitTurnStartFailureLocked("The engine ran out of memory.");
            return;
        };
        const key_copy = self.alloc.dupe(u8, self.cfg_api_key) catch {
            self.alloc.free(model_copy);
            self.alloc.free(base_copy);
            self.alloc.free(user_copy);
            self.alloc.destroy(job);
            map_copy.deinit();
            conv.destroy(self.alloc);
            self.emitTurnStartFailureLocked("The engine ran out of memory.");
            return;
        };
        const lang_copy = self.alloc.dupe(u8, self.cfg_language) catch {
            self.alloc.free(key_copy);
            self.alloc.free(model_copy);
            self.alloc.free(base_copy);
            self.alloc.free(user_copy);
            self.alloc.destroy(job);
            map_copy.deinit();
            conv.destroy(self.alloc);
            self.emitTurnStartFailureLocked("The engine ran out of memory.");
            return;
        };

        job.* = .{
            .engine = self,
            .gen = self.generation.value,
            .user_text = user_copy,
            .provider_valid = kind_opt != null,
            .kind = kind,
            .cfg_base_url = base_copy,
            .cfg_model = model_copy,
            .cfg_api_key = key_copy,
            .cfg_language = lang_copy,
            .conversation = conv,
            .screen_map = map_copy,
        };

        self.active_turns += 1;
        self.sendStateLocked(self.generation.value, .thinking);
        const thread = std.Thread.spawn(.{}, turnMain, .{job}) catch {
            self.active_turns -= 1;
            self.alloc.free(lang_copy);
            self.alloc.free(key_copy);
            self.alloc.free(model_copy);
            self.alloc.free(base_copy);
            self.alloc.free(user_copy);
            conv.destroy(self.alloc);
            map_copy.deinit();
            self.alloc.destroy(job);
            self.finishWithoutJobLocked("provider_error", "The engine could not start the turn.", null);
            return;
        };
        thread.detach();
    }

    fn emitTurnStartFailureLocked(self: *Engine, message: []const u8) void {
        self.finishWithoutJobLocked("provider_error", message, null);
    }

    fn finishWithoutJobLocked(self: *Engine, code: []const u8, message: []const u8, open: ?[]const u8) void {
        self.agenda.removeActive();
        self.sendNoticeLocked(self.generation.value, code, message, open);
        self.sendTurnDoneLocked(self.generation.value, "failed");
        self.sendRestingStateLocked(self.generation.value);
    }
};

/// Parent process environment for CLI-route children. The bundled Io init
/// otherwise starts with an empty environment and the fallback PATH only.
fn processEnviron() std.process.Environ {
    const builtin = @import("builtin");
    if (builtin.link_libc and (builtin.os.tag == .macos or builtin.os.tag == .linux)) {
        const raw: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
        const len = std.mem.len(raw);
        return .{ .block = .{ .slice = raw[0..len :null] } };
    }
    return .empty;
}

fn freeOwned(alloc: Allocator, field: *[]u8) void {
    if (field.*.len > 0) alloc.free(field.*);
    field.* = &.{};
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds, std.time.ns_per_ms));
}

fn countWords(text: []const u8) usize {
    var count: usize = 0;
    var in_word = false;
    for (text) |c| {
        if (std.ascii.isWhitespace(c)) {
            in_word = false;
        } else if (!in_word) {
            in_word = true;
            count += 1;
        }
    }
    return count;
}

// --- turn worker ------------------------------------------------------------

fn turnMain(job: *TurnJob) void {
    const engine = job.engine;
    defer {
        if (job.conversation) |conv| conv.destroy(engine.alloc);
        job.screen_map.deinit();
        engine.alloc.free(job.user_text);
        freeOwned(engine.alloc, &job.cfg_base_url);
        freeOwned(engine.alloc, &job.cfg_model);
        freeOwned(engine.alloc, &job.cfg_api_key);
        freeOwned(engine.alloc, &job.cfg_language);
        engine.alloc.destroy(job);

        engine.mutex.lockUncancelable(engine.io);
        engine.active_turns -= 1;
        engine.cond.broadcast(engine.io);
        engine.mutex.unlock(engine.io);
    }
    runTurn(job);
}

fn isCancelled(engine: *Engine, gen: u64) bool {
    engine.mutex.lockUncancelable(engine.io);
    defer engine.mutex.unlock(engine.io);
    return engine.closed or !engine.generation.isCurrent(gen);
}

fn onProviderDelta(ctx: ?*anyopaque, delta: []const u8) void {
    const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
    if (delta.len == 0) return;
    const ev = protocol.encodeSayDelta(event_alloc, delta) catch return;
    _ = job.engine.emit(job.gen, ev);
}

fn providerShouldCancel(ctx: ?*anyopaque) bool {
    const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
    return isCancelled(job.engine, job.gen);
}

fn onProviderStep(ctx: ?*anyopaque, id: []const u8, label: []const u8, status: []const u8) void {
    const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
    job.engine.sendStep(job.gen, id, label, status);
}

fn onProviderConfirm(ctx: ?*anyopaque, reason: []const u8) bool {
    const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
    const engine = job.engine;
    engine.mutex.lockUncancelable(engine.io);
    if (engine.closed or !engine.generation.isCurrent(job.gen)) {
        engine.mutex.unlock(engine.io);
        return false;
    }
    engine.cli_confirm_seq +%= 1;
    var id_buf: [48]u8 = undefined;
    const id = std.fmt.bufPrint(&id_buf, "cli_confirm_{d}", .{engine.cli_confirm_seq}) catch {
        engine.mutex.unlock(engine.io);
        return false;
    };
    engine.mutex.unlock(engine.io);
    if (!engine.beginPending(job.gen, .permission, id)) return false;
    engine.sendConfirm(job.gen, id, "cli", "{}", reason);
    return engine.waitPermission(job.gen) orelse false;
}

fn finishLocked(engine: *Engine, job: *TurnJob, status: []const u8, notice: ?Notice) void {
    if (engine.closed or !engine.generation.isCurrent(job.gen)) return;
    if (notice) |n| {
        if (protocol.encodeNotice(event_alloc, n.code, n.message, n.open)) |ev| {
            _ = engine.emitLocked(job.gen, ev);
        } else |_| {}
    }
    if (protocol.encodeTurnDone(event_alloc, status)) |ev| {
        _ = engine.emitLocked(job.gen, ev);
    } else |_| {}

    engine.agenda.removeActive();
    engine.clearPendingLocked();
    engine.clearSteerLocked();
    // Only a completed turn joins the shared conversation. A failed or
    // cancelled turn never leaves half a tool-call exchange behind.
    if (std.mem.eql(u8, status, "ok")) {
        if (engine.conversation) |old| old.destroy(engine.alloc);
        engine.conversation = job.conversation;
        job.conversation = null;
    }

    const old_map = engine.screen_map;
    engine.screen_map = job.screen_map;
    job.screen_map = old_map;

    engine.sendRestingStateLocked(job.gen);
}

fn failTurn(job: *TurnJob, code: []const u8, message: []const u8, open: ?[]const u8) void {
    const engine = job.engine;
    engine.mutex.lockUncancelable(engine.io);
    defer engine.mutex.unlock(engine.io);
    finishLocked(engine, job, "failed", .{ .code = code, .message = message, .open = open });
}

fn failProviderError(job: *TurnJob, err: providers.Error) void {
    switch (err) {
        error.MissingKey => failTurn(job, "missing_key", "Add an API key in Settings › Brains.", "brains"),
        error.BadConfig => failTurn(job, "bad_config", "Check the provider settings in Settings › Brains.", "brains"),
        error.Timeout => failTurn(job, "timeout", "The model provider did not respond in time.", null),
        error.Unreachable => failTurn(job, "unreachable", "Could not reach the model provider.", null),
        error.Cancelled => {},
        error.CliNotFound => failTurn(job, "provider_error", "The configured CLI was not found.", null),
        error.OutOfMemory => failTurn(job, "provider_error", "The engine ran out of memory.", null),
        error.ProviderError => failTurn(job, "provider_error", "The model provider returned an error.", null),
    }
}

fn finishOk(job: *TurnJob, text: []const u8) void {
    const engine = job.engine;
    const conv_alloc = job.conversation.?.arena.allocator();
    const text_copy = conv_alloc.dupe(u8, text) catch {
        failTurn(job, "provider_error", "The engine ran out of memory.", null);
        return;
    };
    job.conversation.?.messages.append(conv_alloc, .{ .role = .assistant, .text = text_copy }) catch {
        failTurn(job, "provider_error", "The engine ran out of memory.", null);
        return;
    };

    engine.mutex.lockUncancelable(engine.io);
    defer engine.mutex.unlock(engine.io);
    if (engine.closed or !engine.generation.isCurrent(job.gen)) return;
    engine.sendStateLocked(job.gen, .speaking);
    const say_ev = protocol.encodeSay(event_alloc, text, true) catch {
        finishLocked(engine, job, "failed", oom_notice);
        return;
    };
    if (!engine.emitLocked(job.gen, say_ev)) return;
    finishLocked(engine, job, "ok", null);
}

fn appendToolMessage(job: *TurnJob, call_id: []const u8, name: []const u8, ok: bool, content: []const u8, image: ?providers.Image) bool {
    const a = job.conversation.?.arena.allocator();
    const id_copy = a.dupe(u8, call_id) catch return false;
    const name_copy = a.dupe(u8, name) catch return false;
    const text_copy = a.dupe(u8, content) catch return false;
    var img_copy: ?providers.Image = null;
    if (image) |img| {
        const mime = sanitizeMime(a, img.mime) catch return false;
        const b64 = a.dupe(u8, img.base64) catch return false;
        img_copy = .{
            .mime = mime,
            .base64 = b64,
            .width = img.width,
            .height = img.height,
            .scale = img.scale,
        };
    }
    job.conversation.?.messages.append(a, .{
        .role = .tool,
        .tool_call_id = id_copy,
        .tool_name = name_copy,
        .text = text_copy,
        .is_error = !ok,
        .image = img_copy,
    }) catch return false;
    return true;
}

const oom_notice = Notice{ .code = "provider_error", .message = "The engine ran out of memory." };

fn runTurn(job: *TurnJob) void {
    const engine = job.engine;
    const gen = job.gen;

    if (!job.provider_valid) {
        failTurn(job, "bad_config", "Check the provider settings in Settings › Brains.", "brains");
        return;
    }

    providers.validateConfig(job.providerConfig()) catch |err| {
        failProviderError(job, err);
        return;
    };

    var turn_arena = std.heap.ArenaAllocator.init(engine.alloc);
    defer turn_arena.deinit();
    const setup = turn_arena.allocator();

    const initial_alloc = job.conversation.?.arena.allocator();
    const user_copy = initial_alloc.dupe(u8, job.user_text) catch {
        failTurn(job, oom_notice.code, oom_notice.message, null);
        return;
    };
    job.conversation.?.messages.append(initial_alloc, .{ .role = .user, .text = user_copy }) catch {
        failTurn(job, oom_notice.code, oom_notice.message, null);
        return;
    };

    const system_prompt = prompt_mod.systemPrompt(setup, job.cfg_language) catch {
        failTurn(job, oom_notice.code, oom_notice.message, null);
        return;
    };
    const tools_json = switch (job.kind) {
        .openai => catalog.openaiToolsJson(setup) catch {
            failTurn(job, oom_notice.code, oom_notice.message, null);
            return;
        },
        .anthropic => catalog.anthropicToolsJson(setup) catch {
            failTurn(job, oom_notice.code, oom_notice.message, null);
            return;
        },
        .mock, .codex, .claude, .opencode => "[]",
    };
    const fixed_tokens = estimateTextTokens(system_prompt) +| estimateTextTokens(tools_json);

    var budget: task.Budget = .{};
    var guard = task.RepeatGuard.init(engine.alloc);
    defer guard.deinit();

    // State is thinking while waiting for each model reply; acting while a
    // tool runs.
    while (true) {
        if (isCancelled(engine, gen)) return;
        if (!budget.startModelCall()) {
            failTurn(job, "max_steps", "Stopped after reaching the step limit.", null);
            return;
        }

        var request_arena = std.heap.ArenaAllocator.init(engine.alloc);
        defer request_arena.deinit();
        const arena = request_arena.allocator();

        // This point is reached only after every call in the previous batch
        // has a result. On allocation failure the original history is intact.
        const previous = job.conversation.?;
        if (previous.compact(engine.alloc, arena, fixed_tokens) catch null) |replacement| {
            job.conversation = replacement;
            previous.destroy(engine.alloc);
        }
        if (isCancelled(engine, gen)) return;

        // A steer note from mid-turn partials is attached only to the next
        // provider request after tool results, as a temporary user message
        // outside the stored conversation history.
        var request_messages: []const providers.Message = job.conversation.?.messages.items;
        if (budget.model_calls > 1) {
            if (engine.takeSteer()) |steer| {
                defer engine.alloc.free(steer);
                if (std.fmt.allocPrint(arena, "The user is still speaking and adds: {s}. Treat it as part of the request.", .{steer})) |note| {
                    if (arena.alloc(providers.Message, request_messages.len + 1)) |extra| {
                        @memcpy(extra[0..request_messages.len], request_messages);
                        extra[request_messages.len] = .{ .role = .user, .text = note };
                        request_messages = extra;
                    } else |_| {}
                } else |_| {}
            }
        }
        const provider_cfg = job.providerConfig();
        const ctx = providers.Context{
            .alloc = arena,
            .io = engine.io,
            .client = &engine.http_client,
            .config = provider_cfg,
            .system_prompt = system_prompt,
            .messages = request_messages,
            .tools_json = tools_json,
            .on_delta = onProviderDelta,
            .on_delta_ctx = @ptrCast(job),
            .should_cancel = providerShouldCancel,
            .cancel_ctx = @ptrCast(job),
            .scratch = engine.alloc,
            .on_step = onProviderStep,
            .on_step_ctx = @ptrCast(job),
            .confirm = onProviderConfirm,
            .confirm_ctx = @ptrCast(job),
            .cli_cache = @ptrCast(&engine.cli_cache),
        };
        const response = providers.stream(&ctx) catch |err| {
            if (err == error.Cancelled) return;
            if (isCancelled(engine, gen)) return;
            failProviderError(job, err);
            return;
        };
        if (isCancelled(engine, gen)) return;

        if (response.tool_calls.len == 0) {
            if (response.text.len == 0) {
                failTurn(job, "provider_error", "The model returned an empty reply.", null);
                return;
            }
            finishOk(job, response.text);
            return;
        }

        // Assistant message containing tool calls: run them one at a time in
        // order, then ask the model again with the results.
        const conv_alloc = job.conversation.?.arena.allocator();
        const text_copy = conv_alloc.dupe(u8, response.text) catch {
            failTurn(job, oom_notice.code, oom_notice.message, null);
            return;
        };
        const calls_copy = cloneToolCalls(conv_alloc, response.tool_calls) catch {
            failTurn(job, oom_notice.code, oom_notice.message, null);
            return;
        };
        job.conversation.?.messages.append(conv_alloc, .{
            .role = .assistant,
            .text = text_copy,
            .tool_calls = calls_copy,
        }) catch {
            failTurn(job, oom_notice.code, oom_notice.message, null);
            return;
        };

        engine.sendState(gen, .acting);

        for (response.tool_calls) |call| {
            if (isCancelled(engine, gen)) return;
            if (!budget.startToolCall()) {
                failTurn(job, "max_steps", "Stopped after reaching the step limit.", null);
                return;
            }

            const normalized = normalizeArguments(arena, call.arguments) catch {
                failTurn(job, oom_notice.code, oom_notice.message, null);
                return;
            };
            if (normalized == null) {
                if (!appendToolMessage(job, call.id, call.name, false, "Error: bad_arguments: arguments must be a JSON object.", null)) {
                    failTurn(job, oom_notice.code, oom_notice.message, null);
                    return;
                }
                continue;
            }
            const args_json = normalized.?;

            if (catalog.find(call.name) == null) {
                if (!appendToolMessage(job, call.id, call.name, false, "Error: unknown_tool: no such tool in the catalog.", null)) {
                    failTurn(job, oom_notice.code, oom_notice.message, null);
                    return;
                }
                continue;
            }

            const repeat_decision = guard.check(call.name, args_json) catch {
                failTurn(job, oom_notice.code, oom_notice.message, null);
                return;
            };
            switch (repeat_decision) {
                .block => {
                    if (!appendToolMessage(job, call.id, call.name, false, "Error: repeated_call: the same call was just made; try a different approach.", null)) {
                        failTurn(job, oom_notice.code, oom_notice.message, null);
                        return;
                    }
                    continue;
                },
                .fail_turn => {
                    failTurn(job, "max_steps", "Stopped after repeating the same call.", null);
                    return;
                },
                .allow => {},
            }

            // The provider's call ID is for conversation history only. An
            // app response must match this turn and this particular call.
            var id_buffer: [48]u8 = undefined;
            const wire_id = std.fmt.bufPrint(&id_buffer, "call_{d}_{d}", .{ gen, budget.tool_calls }) catch unreachable;
            const decision = gate.evaluate(call.name, args_json, &job.screen_map);
            switch (decision.action) {
                .deny => {
                    const content = std.fmt.allocPrint(arena, "Denied: {s}", .{decision.reason}) catch "Denied.";
                    if (!appendToolMessage(job, call.id, call.name, false, content, null)) {
                        failTurn(job, oom_notice.code, oom_notice.message, null);
                        return;
                    }
                    continue;
                },
                .ask => {
                    if (!engine.beginPending(gen, .permission, wire_id)) {
                        if (isCancelled(engine, gen)) return;
                        failTurn(job, oom_notice.code, oom_notice.message, null);
                        return;
                    }
                    engine.sendConfirm(gen, wire_id, call.name, args_json, decision.reason);
                    const allowed = engine.waitPermission(gen) orelse return;
                    if (!allowed) {
                        if (!appendToolMessage(job, call.id, call.name, false, "Declined: the user did not allow this action (declined_by_user).", null)) {
                            failTurn(job, oom_notice.code, oom_notice.message, null);
                            return;
                        }
                        continue;
                    }
                },
                .allow => {},
            }

            if (!engine.beginPending(gen, .tool, wire_id)) {
                if (isCancelled(engine, gen)) return;
                failTurn(job, oom_notice.code, oom_notice.message, null);
                return;
            }
            const label = catalog.labelFor(call.name);
            engine.sendStep(gen, wire_id, label, "running");
            const dispatched = engine.sendToolCall(gen, wire_id, call.name, args_json) catch {
                failTurn(job, oom_notice.code, oom_notice.message, null);
                return;
            };
            if (!dispatched) return;
            const outcome = (engine.waitToolResult(gen, arena) catch {
                failTurn(job, oom_notice.code, oom_notice.message, null);
                return;
            }) orelse return;

            const is_browser_action = std.mem.eql(u8, call.name, "browser_click") or
                std.mem.eql(u8, call.name, "browser_focus") or
                std.mem.eql(u8, call.name, "browser_type") or
                std.mem.eql(u8, call.name, "browser_select") or
                std.mem.eql(u8, call.name, "browser_scroll") or
                std.mem.eql(u8, call.name, "browser_wait") or
                std.mem.eql(u8, call.name, "browser_tab_select");
            if (!outcome.ok) {
                // A failed read invalidates old #N references; a failed or
                // changed browser page invalidates browser refs.
                if (std.mem.eql(u8, call.name, "screen_read")) job.screen_map.clear();
                if (std.mem.eql(u8, call.name, "browser_snapshot") or is_browser_action) {
                    job.screen_map.clearBrowser();
                }
            }

            if (outcome.ok) {
                engine.sendStep(gen, wire_id, label, "done");
                if (std.mem.eql(u8, call.name, "screen_read")) {
                    _ = job.screen_map.updateFromOutput(outcome.output_json);
                    const formatted = formatScreenRead(arena, outcome.output_json) catch {
                        failTurn(job, oom_notice.code, oom_notice.message, null);
                        return;
                    };
                    if (!appendToolMessage(job, call.id, call.name, true, formatted, null)) {
                        failTurn(job, oom_notice.code, oom_notice.message, null);
                        return;
                    }
                } else if (std.mem.eql(u8, call.name, "screen_shot")) {
                    const shot = parseScreenShot(arena, outcome.output_json);
                    if (!appendToolMessage(job, call.id, call.name, true, shot.note, shot.image)) {
                        failTurn(job, oom_notice.code, oom_notice.message, null);
                        return;
                    }
                } else if (std.mem.eql(u8, call.name, "screen_zoom")) {
                    const zoom = parseScreenZoom(arena, outcome.output_json);
                    if (!appendToolMessage(job, call.id, call.name, true, zoom.note, zoom.image)) {
                        failTurn(job, oom_notice.code, oom_notice.message, null);
                        return;
                    }
                } else {
                    if (std.mem.eql(u8, call.name, "browser_snapshot")) {
                        _ = job.screen_map.updateFromBrowserOutput(outcome.output_json);
                    } else if (is_browser_action) {
                        // Actions bump the snapshot version and clear refs.
                        job.screen_map.clearBrowser();
                    }
                    if (!appendToolMessage(job, call.id, call.name, true, outcome.output_json, null)) {
                        failTurn(job, oom_notice.code, oom_notice.message, null);
                        return;
                    }
                }
            } else {
                engine.sendStep(gen, wire_id, label, "failed");
                const err_code = outcome.@"error" orelse "tool_failed";
                const content = std.fmt.allocPrint(arena, "Error: {s}", .{err_code}) catch "Error: tool_failed";
                if (!appendToolMessage(job, call.id, call.name, false, content, null)) {
                    failTurn(job, oom_notice.code, oom_notice.message, null);
                    return;
                }
            }
        }

        if (isCancelled(engine, gen)) return;
        engine.sendState(gen, .thinking);
    }
}

// --- screen_read / screen_shot result shaping --------------------------------

fn jsonString(v: ?std.json.Value) ?[]const u8 {
    const value = v orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

fn jsonNumber(v: ?std.json.Value) ?f64 {
    const value = v orelse return null;
    return switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

fn jsonInt(v: ?std.json.Value) ?i64 {
    const value = v orelse return null;
    return switch (value) {
        .integer => |i| i,
        .float => |f| if (f == @trunc(f)) @intFromFloat(f) else null,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

/// Normalises a model-provided JSON arguments string. Returns null when it is
/// not a JSON object. The empty string means an empty object.
fn normalizeArguments(arena: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const input = if (trimmed.len == 0) "{}" else trimmed;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, input, .{}) catch return null;
    switch (value) {
        .object => {},
        else => return null,
    }
    const out = try std.json.Stringify.valueAlloc(arena, value, .{});
    return out;
}

fn sanitizeMime(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (raw.len == 0 or raw.len > 64) return arena.dupe(u8, "image/jpeg");
    var ok = true;
    for (raw) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '/' or c == '.' or c == '+' or c == '-')) {
            ok = false;
            break;
        }
    }
    if (!ok) return arena.dupe(u8, "image/jpeg");
    return arena.dupe(u8, raw);
}

const ScreenShotData = struct {
    note: []const u8,
    image: ?providers.Image,
};

fn formatNumber(arena: Allocator, value: f64, fallback: []const u8) []const u8 {
    if (value == @trunc(value) and value >= -9e15 and value <= 9e15) {
        const n: i64 = @intFromFloat(value);
        return std.fmt.allocPrint(arena, "{d}", .{n}) catch fallback;
    }
    return std.fmt.allocPrint(arena, "{d}", .{value}) catch fallback;
}

/// Turns a screen_shot or screen_zoom result into a text note plus an image
/// attachment. The raw base64 only lives in the image, never in text context.
fn parseScreenshot(arena: Allocator, output_json: []const u8, zoomed: bool) ScreenShotData {
    const generic = if (zoomed) "Zoomed screenshot attached." else "Screenshot attached.";
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, output_json, .{}) catch {
        return .{ .note = generic, .image = null };
    };
    const obj = switch (value) {
        .object => |o| o,
        else => return .{ .note = generic, .image = null },
    };
    const b64 = jsonString(obj.get("image_base64")) orelse return .{ .note = generic, .image = null };
    if (b64.len == 0) return .{ .note = generic, .image = null };
    const mime = sanitizeMime(arena, jsonString(obj.get("mime")) orelse "image/jpeg") catch "image/jpeg";
    const width = jsonNumber(obj.get("width")) orelse 0;
    const height = jsonNumber(obj.get("height")) orelse 0;
    const scale = jsonNumber(obj.get("scale")) orelse 1;
    const w_str = formatNumber(arena, width, "0");
    const h_str = formatNumber(arena, height, "0");
    const s_str = formatNumber(arena, scale, "1");
    const note = if (!zoomed)
        std.fmt.allocPrint(arena, "Screenshot attached ({s} x {s} px, scale {s}; divide pixels by scale for screen points.)", .{ w_str, h_str, s_str }) catch generic
    else if (originPoint(arena, obj)) |origin|
        std.fmt.allocPrint(arena, "Zoomed screenshot attached ({s} x {s} px, scale {s}, origin {s}; divide pixels by scale for screen points.)", .{ w_str, h_str, s_str, origin }) catch generic
    else
        std.fmt.allocPrint(arena, "Zoomed screenshot attached ({s} x {s} px, scale {s}; divide pixels by scale for screen points.)", .{ w_str, h_str, s_str }) catch generic;
    return .{
        .note = note,
        .image = .{
            .mime = mime,
            .base64 = b64,
            .width = width,
            .height = height,
            .scale = scale,
        },
    };
}

fn originPoint(arena: Allocator, obj: std.json.ObjectMap) ?[]const u8 {
    const origin = obj.get("origin") orelse return null;
    const point = switch (origin) {
        .object => |o| o,
        else => return null,
    };
    const x = formatNumber(arena, jsonNumber(point.get("x")) orelse 0, "0");
    const y = formatNumber(arena, jsonNumber(point.get("y")) orelse 0, "0");
    return std.fmt.allocPrint(arena, "{s},{s}", .{ x, y }) catch null;
}

fn parseScreenShot(arena: Allocator, output_json: []const u8) ScreenShotData {
    return parseScreenshot(arena, output_json, false);
}

fn parseScreenZoom(arena: Allocator, output_json: []const u8) ScreenShotData {
    return parseScreenshot(arena, output_json, true);
}

fn appendEscapedText(list: *std.ArrayList(u8), arena: Allocator, text: []const u8, max_len: usize) void {
    const n = @min(text.len, max_len);
    for (text[0..n]) |c| {
        switch (c) {
            '"' => list.appendSlice(arena, "\\\"") catch return,
            '\\' => list.appendSlice(arena, "\\\\") catch return,
            '\n' => list.appendSlice(arena, "\\n") catch return,
            '\r' => list.append(arena, ' ') catch return,
            '\t' => list.append(arena, ' ') catch return,
            else => {
                if (c < 0x20) {
                    list.append(arena, ' ') catch return;
                } else {
                    list.append(arena, c) catch return;
                }
            },
        }
    }
    if (text.len > n) list.appendSlice(arena, "...") catch return;
}

fn humanizeRole(arena: Allocator, role_raw: []const u8) []const u8 {
    var role = role_raw;
    if (role.len > 2 and std.mem.startsWith(u8, role, "AX")) role = role[2..];
    if (role.len == 0) return "element";
    var out: std.ArrayList(u8) = .empty;
    var prev_was_space = true;
    var prev_lower = false;
    for (role) |c| {
        if (c == '_' or c == '-' or c == ' ') {
            if (!prev_was_space) {
                out.append(arena, ' ') catch return "element";
                prev_was_space = true;
            }
            prev_lower = false;
            continue;
        }
        if (std.ascii.isUpper(c) and prev_lower and !prev_was_space) {
            out.append(arena, ' ') catch return "element";
        }
        out.append(arena, std.ascii.toLower(c)) catch return "element";
        prev_was_space = false;
        prev_lower = std.ascii.isLower(c) or std.ascii.isDigit(c);
    }
    if (out.items.len == 0) return "element";
    return out.items;
}

/// Renders a screen_read result as the compact text sent to the model:
/// ```
/// Screen: App — Title
/// #1 button "Send" @ 10,20 80x24
/// #2 text field "Search" value "cats" @ 200,40 300x28
/// Visible text:
/// ...
/// ```
fn formatScreenRead(arena: Allocator, output_json: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, output_json, .{}) catch {
        return arena.dupe(u8, "Screen: Unknown\n");
    };
    const obj = switch (value) {
        .object => |o| o,
        else => return arena.dupe(u8, "Screen: Unknown\n"),
    };
    const app = jsonString(obj.get("app")) orelse "";
    const title = jsonString(obj.get("title")) orelse "";
    const text = jsonString(obj.get("text")) orelse "";

    try out.appendSlice(arena, "Screen: ");
    try out.appendSlice(arena, app);
    if (title.len > 0) {
        try out.appendSlice(arena, " \xe2\x80\x94 ");
        try out.appendSlice(arena, title);
    }
    try out.append(arena, '\n');

    if (obj.get("elements")) |els| {
        if (els == .array) {
            for (els.array.items, 0..) |item, idx| {
                const el = switch (item) {
                    .object => |o| o,
                    else => continue,
                };
                const id = jsonInt(el.get("id")) orelse @as(i64, @intCast(idx + 1));
                const role = humanizeRole(arena, jsonString(el.get("role")) orelse "");
                const etitle = jsonString(el.get("title")) orelse "";
                const evalue = jsonString(el.get("value")) orelse "";
                const x = formatNumber(arena, jsonNumber(el.get("x")) orelse 0, "0");
                const y = formatNumber(arena, jsonNumber(el.get("y")) orelse 0, "0");
                const w = formatNumber(arena, jsonNumber(el.get("w")) orelse 0, "0");
                const h = formatNumber(arena, jsonNumber(el.get("h")) orelse 0, "0");

                try out.print(arena, "#{d} {s}", .{ id, role });
                if (etitle.len > 0) {
                    try out.appendSlice(arena, " \"");
                    appendEscapedText(&out, arena, etitle, 160);
                    try out.append(arena, '"');
                }
                if (evalue.len > 0) {
                    try out.appendSlice(arena, " value \"");
                    appendEscapedText(&out, arena, evalue, 240);
                    try out.append(arena, '"');
                }
                try out.print(arena, " @ {s},{s} {s}x{s}\n", .{ x, y, w, h });
            }
        }
    }

    try out.appendSlice(arena, "Visible text:\n");
    appendEscapedText(&out, arena, text, 8000);
    if (text.len > 0) try out.append(arena, '\n');
    return out.items;
}

// --- tests for shaping helpers ----------------------------------------------

test "screen_read formatting and screen map extraction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json_in =
        \\{"app":"Safari","title":"Example","elements":[
        \\ {"id":1,"role":"AXButton","title":"Send","value":"","x":10,"y":20,"w":80,"h":24},
        \\ {"id":2,"role":"AXTextField","title":"Search","value":"cats","x":200,"y":40,"w":300,"h":28}
        \\],"text":"Hello \"world\"\nSecond line"}
    ;
    const formatted = try formatScreenRead(a, json_in);
    try std.testing.expectEqualStrings(
        "Screen: Safari \xe2\x80\x94 Example\n" ++
            "#1 button \"Send\" @ 10,20 80x24\n" ++
            "#2 text field \"Search\" value \"cats\" @ 200,40 300x28\n" ++
            "Visible text:\n" ++
            "Hello \\\"world\\\"\\nSecond line\n",
        formatted,
    );

    var map = gate.ScreenMap.init(std.testing.allocator);
    defer map.deinit();
    try std.testing.expect(map.updateFromOutput(json_in));
    try std.testing.expectEqualStrings("Send", map.titleForTarget("#1").?);
    try std.testing.expectEqualStrings("Search", map.titleForTarget("#2").?);
}

test "screen_shot parsing replaces base64 with a note and keeps image" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shot = parseScreenShot(a,
        \\{"width":2560,"height":1600,"scale":2,"mime":"image/jpeg","image_base64":"QUJD"}
    );
    try std.testing.expectEqualStrings("Screenshot attached (2560 x 1600 px, scale 2; divide pixels by scale for screen points.)", shot.note);
    try std.testing.expect(shot.image != null);
    try std.testing.expectEqualStrings("image/jpeg", shot.image.?.mime);
    try std.testing.expectEqualStrings("QUJD", shot.image.?.base64);
    try std.testing.expect(std.mem.indexOf(u8, shot.note, "QUJD") == null);

    const missing = parseScreenShot(a, "{}");
    try std.testing.expect(missing.image == null);
    try std.testing.expectEqualStrings("Screenshot attached.", missing.note);
}

test "screen_zoom parsing replaces base64 with an origin note and keeps image" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zoom = parseScreenZoom(a,
        \\{"width":1200,"height":800,"scale":2,"mime":"image/jpeg","image_base64":"QUJD","origin":{"x":10,"y":20}}
    );
    try std.testing.expectEqualStrings("Zoomed screenshot attached (1200 x 800 px, scale 2, origin 10,20; divide pixels by scale for screen points.)", zoom.note);
    try std.testing.expect(zoom.image != null);
    try std.testing.expectEqualStrings("image/jpeg", zoom.image.?.mime);
    try std.testing.expectEqualStrings("QUJD", zoom.image.?.base64);
    try std.testing.expectEqual(@as(f64, 1200), zoom.image.?.width);
    try std.testing.expectEqual(@as(f64, 800), zoom.image.?.height);
    try std.testing.expect(std.mem.indexOf(u8, zoom.note, "QUJD") == null);

    const no_origin = parseScreenZoom(a,
        \\{"width":300,"height":200,"scale":1,"mime":"image/png","image_base64":"WllZ"}
    );
    try std.testing.expectEqualStrings("Zoomed screenshot attached (300 x 200 px, scale 1; divide pixels by scale for screen points.)", no_origin.note);
    try std.testing.expect(no_origin.image != null);

    const missing = parseScreenZoom(a, "{}");
    try std.testing.expect(missing.image == null);
    try std.testing.expectEqualStrings("Zoomed screenshot attached.", missing.note);
}

test "argument normalisation accepts objects and rejects other JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("{}", (try normalizeArguments(a, "")).?);
    try std.testing.expectEqualStrings("{}", (try normalizeArguments(a, "  {}  ")).?);
    try std.testing.expectEqualStrings("{\"a\":1}", (try normalizeArguments(a, "{ \"a\" : 1 }")).?);
    try std.testing.expect((try normalizeArguments(a, "[]")) == null);
    try std.testing.expect((try normalizeArguments(a, "not json")) == null);
    try std.testing.expect((try normalizeArguments(a, "\"str\"")) == null);
}

test "engine lifecycle with testing allocator has no leaks across turns" {
    const gpa = std.testing.allocator;
    const engine = try Engine.create(gpa);
    defer engine.destroy();

    try std.testing.expect(engine.enqueueInbox("{\"type\":\"configure\",\"provider\":\"mock\"}"));
    try std.testing.expect(engine.enqueueInbox("{\"type\":\"session.start\"}"));
    try std.testing.expect(engine.enqueueInbox("{\"type\":\"user.final\",\"text\":\"hi\"}"));

    var saw_tool_call = false;
    var saw_say = false;
    var saw_turn_done = false;
    var guard: usize = 0;
    while (guard < 50 and !saw_turn_done) : (guard += 1) {
        const ev = engine.waitEvent(2000) orelse break;
        defer event_alloc.free(ev);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), ev, .{}) catch continue;
        const root = value.object;
        const typ = root.get("type").?.string;
        if (std.mem.eql(u8, typ, "tool.call")) {
            saw_tool_call = true;
            const id = root.get("id").?.string;
            var buf: [512]u8 = undefined;
            const msg = try std.fmt.bufPrint(&buf, "{{\"type\":\"tool.result\",\"id\":\"{s}\",\"ok\":true,\"output\":{{\"app\":\"Demo\",\"title\":\"T\",\"elements\":[],\"text\":\"\"}}}}", .{id});
            try std.testing.expect(engine.enqueueInbox(msg));
        } else if (std.mem.eql(u8, typ, "say")) {
            saw_say = true;
        } else if (std.mem.eql(u8, typ, "turn.done")) {
            saw_turn_done = true;
        }
    }
    try std.testing.expect(saw_tool_call and saw_say and saw_turn_done);

    try std.testing.expect(engine.enqueueInbox("{\"type\":\"user.final\",\"text\":\"echo hi\"}"));
    var saw_echo = false;
    guard = 0;
    while (guard < 40 and !saw_echo) : (guard += 1) {
        const ev = engine.waitEvent(2000) orelse break;
        defer event_alloc.free(ev);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), ev, .{}) catch continue;
        const root = value.object;
        if (std.mem.eql(u8, root.get("type").?.string, "say")) {
            try std.testing.expectEqualStrings("hi", root.get("text").?.string);
            saw_echo = true;
        }
    }
    try std.testing.expect(saw_echo);

    // A follow-up screen_read result after the echo turn still uses the whole
    // history; the conversation must stay consistent.
    try std.testing.expect(engine.enqueueInbox("{\"type\":\"user.final\",\"text\":\"third\"}"));
    var saw_call = false;
    guard = 0;
    while (guard < 20 and !saw_call) : (guard += 1) {
        const ev = engine.waitEvent(2000) orelse break;
        defer event_alloc.free(ev);
        if (std.mem.indexOf(u8, ev, "\"tool.call\"") != null) saw_call = true;
    }
    try std.testing.expect(saw_call);

    try std.testing.expect(engine.enqueueInbox("{\"type\":\"session.stop\"}"));
    // Leave the pending tool result unanswered: destroy must cancel and free
    // everything promptly.
}

test "compaction keeps a batched tool exchange and image intact across the cut" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const conv = try Conversation.create(alloc);
    defer conv.destroy(alloc);

    const calls: []const providers.ToolCall = &.{
        .{ .id = "first", .name = "clipboard_get", .arguments = "{}" },
        .{ .id = "second", .name = "screen_shot", .arguments = "{}" },
    };
    const image: providers.Image = .{ .mime = "image/jpeg", .base64 = "U0hPVA==", .width = 10, .height = 20, .scale = 2 };
    const a = conv.arena.allocator();
    try conv.messages.appendSlice(a, &.{
        .{ .role = .user, .text = "An earlier request" },
        .{ .role = .assistant, .text = "Earlier answer" },
        .{ .role = .user, .text = "Read the clipboard and capture the screen" },
        .{ .role = .assistant, .tool_calls = calls },
        .{ .role = .tool, .tool_call_id = "first", .tool_name = "clipboard_get", .text = "An error", .is_error = true },
        .{ .role = .tool, .tool_call_id = "second", .tool_name = "screen_shot", .text = "An image", .image = image },
        .{ .role = .assistant, .text = "Captured" },
        .{ .role = .user, .text = "Most recent request" },
        .{ .role = .assistant, .text = "Most recent answer" },
    });
    try testing.expect((try conv.compact(alloc, scratch.allocator(), 0)) == null);
    const compacted = (try conv.compact(alloc, scratch.allocator(), context_budget_tokens)).?;
    defer compacted.destroy(alloc);
    const history = compacted.messages.items;
    try testing.expectEqual(@as(usize, 7), history.len);
    try testing.expect(std.mem.startsWith(u8, history[0].text, summary_heading));
    try testing.expect(std.mem.indexOf(u8, history[0].text, "Earlier answer") != null);
    try testing.expect(std.mem.indexOf(u8, history[0].text, image.base64) == null);
    try testing.expectEqualDeep(calls, history[1].tool_calls);
    try testing.expectEqualDeep(conv.messages.items[4], history[2]);
    try testing.expectEqualDeep(conv.messages.items[5], history[3]);
    try testing.expectEqualStrings("Most recent request", history[5].text);

    // A later compaction folds the entire exchange, keeping excerpts and
    // dropping the encoded image. Existing excerpts are still available.
    const b = compacted.arena.allocator();
    try compacted.messages.appendSlice(b, &.{
        .{ .role = .user, .text = "Next request" },
        .{ .role = .assistant, .text = "Next answer" },
        .{ .role = .user, .text = "Latest request" },
        .{ .role = .assistant, .text = "Latest answer" },
    });
    const rolled = (try compacted.compact(alloc, scratch.allocator(), context_budget_tokens)).?;
    defer rolled.destroy(alloc);
    const summary = rolled.messages.items[0].text;
    try testing.expect(std.mem.indexOf(u8, summary, "Earlier answer") != null);
    try testing.expect(std.mem.indexOf(u8, summary, "Tool result screen_shot") != null);
    try testing.expect(std.mem.indexOf(u8, summary, image.base64) == null);
    try testing.expectEqual(@as(usize, 5), rolled.messages.items.len);
}

test "rolling excerpts stay bounded and preserve UTF-8" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const alloc = scratch.allocator();
    const previous = try summarize(alloc, "", &.{.{ .role = .user, .text = "Old excerpt" }});
    var long_text: [summary_excerpt_bytes + 1]u8 = undefined;
    @memset(long_text[0 .. summary_excerpt_bytes - 1], 'x');
    @memcpy(long_text[summary_excerpt_bytes - 1 ..], "é");
    var records: [33]providers.Message = undefined;
    @memset(records[0..32], .{ .role = .assistant, .text = &long_text });
    records[32] = .{ .role = .user, .text = "Latest excerpt" };
    const summary = try summarize(alloc, previous[summary_heading.len..], &records);
    try testing.expect(summary.len <= summary_max_bytes);
    try testing.expect(std.unicode.utf8ValidateSlice(summary));
    try testing.expect(std.mem.startsWith(u8, summary, summary_heading ++ "Assistant: "));
    try testing.expect(std.mem.endsWith(u8, summary, "User: \"Latest excerpt\"\n"));
}

test "session compacts before the provider resumes with a large tool result" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const engine = try Engine.create(alloc);
    defer engine.destroy();
    try testing.expect(engine.enqueueInbox("{\"type\":\"configure\",\"provider\":\"mock\"}"));
    try testing.expect(engine.enqueueInbox("{\"type\":\"session.start\"}"));
    const prior_text = try alloc.alloc(u8, 20_000);
    defer alloc.free(prior_text);
    @memset(prior_text, 'p');
    const prior_request = try std.fmt.allocPrint(alloc, "{{\"type\":\"user.final\",\"text\":\"echo first request {s}\"}}", .{prior_text});
    defer alloc.free(prior_request);
    try testing.expect(engine.enqueueInbox(prior_request));
    try expectSessionEvent(engine, "turn.done", "status", "ok");
    try testing.expect(engine.enqueueInbox("{\"type\":\"user.final\",\"text\":\"echo second request\"}"));
    try expectSessionEvent(engine, "turn.done", "status", "ok");

    try testing.expect(engine.enqueueInbox("{\"type\":\"user.final\",\"text\":\"inspect current screen\"}"));
    const wire_id = try expectSessionEventValue(engine, "tool.call", "id");
    defer alloc.free(wire_id);
    try testing.expect(std.mem.startsWith(u8, wire_id, "call_"));
    const screen_text = try alloc.alloc(u8, 8000);
    defer alloc.free(screen_text);
    @memset(screen_text, 'x');
    const result = try std.fmt.allocPrint(alloc, "{{\"type\":\"tool.result\",\"id\":\"{s}\",\"ok\":true,\"output\":{{\"app\":\"Demo\",\"elements\":[],\"text\":\"{s}\"}}}}", .{ wire_id, screen_text });
    defer alloc.free(result);
    try testing.expect(engine.enqueueInbox(result));
    try expectSessionEvent(engine, "say", "text", "Done — I can see the screen.");
    try expectSessionEvent(engine, "turn.done", "status", "ok");
    try expectSessionEvent(engine, "state", "state", "listening");

    {
        engine.mutex.lockUncancelable(engine.io);
        defer engine.mutex.unlock(engine.io);
        const conv = engine.conversation.?;
        try testing.expect(conv.has_summary);
        const messages = conv.messages.items;
        try testing.expectEqual(@as(usize, 6), messages.len);
        try testing.expect(std.mem.indexOf(u8, messages[0].text, "first request") != null);
        try testing.expectEqualStrings("inspect current screen", messages[2].text);
        try testing.expectEqualStrings(messages[3].tool_calls[0].id, messages[4].tool_call_id);
    }

    try testing.expect(engine.enqueueInbox("{\"type\":\"session.stop\"}"));
    try expectSessionEvent(engine, "state", "state", "idle");
    engine.mutex.lockUncancelable(engine.io);
    defer engine.mutex.unlock(engine.io);
    try testing.expect(engine.conversation == null);
}

fn expectSessionEventValue(engine: *Engine, event_type: []const u8, key: []const u8) ![]u8 {
    for (0..32) |_| {
        const event = engine.waitEvent(2000) orelse return error.MissingSessionEvent;
        defer event_alloc.free(event);
        const value = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, event, .{});
        defer value.deinit();
        const object = value.value.object;
        if (std.mem.eql(u8, object.get("type").?.string, event_type)) {
            return try std.testing.allocator.dupe(u8, object.get(key).?.string);
        }
    }
    return error.MissingSessionEvent;
}

fn expectSessionEvent(engine: *Engine, event_type: []const u8, key: []const u8, expected: []const u8) !void {
    for (0..32) |_| {
        const event = engine.waitEvent(2000) orelse return error.MissingSessionEvent;
        defer event_alloc.free(event);
        const value = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, event, .{});
        defer value.deinit();
        const object = value.value.object;
        if (std.mem.eql(u8, object.get("type").?.string, event_type)) {
            try std.testing.expectEqualStrings(expected, object.get(key).?.string);
            return;
        }
    }
    return error.MissingSessionEvent;
}

fn expectSessionStep(engine: *Engine, label: []const u8, status: []const u8) !void {
    for (0..32) |_| {
        const event = engine.waitEvent(2000) orelse return error.MissingSessionStep;
        defer event_alloc.free(event);
        const value = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, event, .{});
        defer value.deinit();
        const object = value.value.object;
        if (!std.mem.eql(u8, object.get("type").?.string, "step")) continue;
        if (std.mem.eql(u8, object.get("label").?.string, label) and
            std.mem.eql(u8, object.get("status").?.string, status)) return;
    }
    return error.MissingSessionStep;
}

const SteerHook = struct {
    calls: std.atomic.Value(usize) = .init(0),
    saw_steer: std.atomic.Value(bool) = .init(false),
};

var steer_test_hook_state: SteerHook = .{};

fn steerTestProviderHook(ctx: *const providers.Context) providers.Error!providers.Response {
    const n = steer_test_hook_state.calls.fetchAdd(1, .monotonic);
    if (n == 0) {
        const calls = ctx.alloc.alloc(providers.ToolCall, 1) catch return error.OutOfMemory;
        calls[0] = .{
            .id = ctx.alloc.dupe(u8, "hook_tool_1") catch return error.OutOfMemory,
            .name = ctx.alloc.dupe(u8, "clipboard_get") catch return error.OutOfMemory,
            .arguments = ctx.alloc.dupe(u8, "{}") catch return error.OutOfMemory,
        };
        return .{ .text = ctx.alloc.dupe(u8, "") catch return error.OutOfMemory, .tool_calls = calls };
    }
    for (ctx.messages) |m| {
        if (m.role == .user and
            std.mem.indexOf(u8, m.text, "The user is still speaking and adds:") != null and
            std.mem.indexOf(u8, m.text, "open Safari now") != null)
        {
            steer_test_hook_state.saw_steer.store(true, .release);
        }
    }
    return .{ .text = ctx.alloc.dupe(u8, "Steered.") catch return error.OutOfMemory, .tool_calls = &.{} };
}

test "user.partial emits early app_open tool call without starting a turn" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const engine = try Engine.create(gpa);
    defer engine.destroy();

    try testing.expect(engine.enqueueInbox("{\"type\":\"configure\",\"provider\":\"mock\"}"));
    try testing.expect(engine.enqueueInbox("{\"type\":\"session.start\"}"));
    try expectSessionEvent(engine, "state", "state", "listening");

    try testing.expect(engine.enqueueInbox("{\"type\":\"user.partial\",\"text\":\"open Calendar\"}"));
    var early_id: []u8 = &.{};
    defer if (early_id.len > 0) gpa.free(early_id);
    {
        var found = false;
        for (0..16) |_| {
            const ev = engine.waitEvent(2000) orelse break;
            defer event_alloc.free(ev);
            const parsed = try std.json.parseFromSlice(std.json.Value, gpa, ev, .{});
            defer parsed.deinit();
            const root = parsed.value.object;
            if (!std.mem.eql(u8, root.get("type").?.string, "tool.call")) continue;
            try testing.expectEqualStrings("app_open", root.get("name").?.string);
            try testing.expect(std.mem.startsWith(u8, root.get("id").?.string, "early_"));
            const args = root.get("arguments").?.object;
            try testing.expectEqualStrings("Calendar", args.get("name").?.string);
            early_id = try gpa.dupe(u8, root.get("id").?.string);
            found = true;
            break;
        }
        try testing.expect(found);
    }

    const result = try std.fmt.allocPrint(gpa, "{{\"type\":\"tool.result\",\"id\":\"{s}\",\"ok\":true,\"output\":{{}}}}", .{early_id});
    defer gpa.free(result);
    try testing.expect(engine.enqueueInbox(result));
    try testing.expect(engine.enqueueInbox("{\"type\":\"user.partial\",\"text\":\"open Calendar and\"}"));
    {
        engine.mutex.lockUncancelable(engine.io);
        const active = engine.agenda.active() != null;
        const has_pending = engine.pending != null;
        engine.mutex.unlock(engine.io);
        try testing.expect(!active);
        try testing.expect(!has_pending);
    }

    try testing.expect(engine.enqueueInbox("{\"type\":\"user.final\",\"text\":\"echo hi\"}"));
    var saw_say = false;
    var saw_done = false;
    for (0..32) |_| {
        const ev = engine.waitEvent(2000) orelse break;
        defer event_alloc.free(ev);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, ev, .{});
        defer parsed.deinit();
        const root = parsed.value.object;
        const typ = root.get("type").?.string;
        if (std.mem.eql(u8, typ, "tool.call")) {
            return error.UnexpectedEarlyToolCall;
        } else if (std.mem.eql(u8, typ, "say")) {
            try testing.expectEqualStrings("hi", root.get("text").?.string);
            saw_say = true;
        } else if (std.mem.eql(u8, typ, "turn.done")) {
            try testing.expectEqualStrings("ok", root.get("status").?.string);
            saw_done = true;
            break;
        }
    }
    try testing.expect(saw_say and saw_done);
}

test "mid-turn partial steers the next provider request after tool results" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const engine = try Engine.create(gpa);
    defer engine.destroy();
    steer_test_hook_state = .{};
    providers.test_hook = steerTestProviderHook;
    defer providers.test_hook = null;

    try testing.expect(engine.enqueueInbox("{\"type\":\"configure\",\"provider\":\"mock\"}"));
    try testing.expect(engine.enqueueInbox("{\"type\":\"session.start\"}"));
    try expectSessionEvent(engine, "state", "state", "listening");

    try testing.expect(engine.enqueueInbox("{\"type\":\"user.final\",\"text\":\"check the clipboard\"}"));
    var call_id: []u8 = &.{};
    defer if (call_id.len > 0) gpa.free(call_id);
    {
        var found = false;
        for (0..16) |_| {
            const ev = engine.waitEvent(2000) orelse break;
            defer event_alloc.free(ev);
            const parsed = try std.json.parseFromSlice(std.json.Value, gpa, ev, .{});
            defer parsed.deinit();
            const root = parsed.value.object;
            if (std.mem.eql(u8, root.get("type").?.string, "tool.call")) {
                try testing.expectEqualStrings("clipboard_get", root.get("name").?.string);
                call_id = try gpa.dupe(u8, root.get("id").?.string);
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }

    try testing.expect(engine.enqueueInbox("{\"type\":\"user.partial\",\"text\":\"open Safari now\"}"));
    var processed = false;
    for (0..100) |_| {
        engine.mutex.lockUncancelable(engine.io);
        processed = std.mem.eql(u8, engine.last_partial, "open Safari now");
        engine.mutex.unlock(engine.io);
        if (processed) break;
        std.Io.sleep(engine.io, .{ .nanoseconds = 10 * std.time.ns_per_ms }, .awake) catch {};
    }
    try testing.expect(processed);
    std.Io.sleep(engine.io, .{ .nanoseconds = 300 * std.time.ns_per_ms }, .awake) catch {};

    const tool_result = try std.fmt.allocPrint(gpa, "{{\"type\":\"tool.result\",\"id\":\"{s}\",\"ok\":true,\"output\":{{\"text\":\"copied\"}}}}", .{call_id});
    defer gpa.free(tool_result);
    try testing.expect(engine.enqueueInbox(tool_result));

    try expectSessionEvent(engine, "say", "text", "Steered.");
    try expectSessionEvent(engine, "turn.done", "status", "ok");
    try testing.expect(steer_test_hook_state.saw_steer.load(.acquire));
    try testing.expectEqual(@as(usize, 2), steer_test_hook_state.calls.load(.monotonic));
}

const ZoomHookState = struct {
    calls: std.atomic.Value(usize) = .init(0),
    saw_image: std.atomic.Value(bool) = .init(false),
};

var zoom_test_hook_state: ZoomHookState = .{};

fn zoomTestProviderHook(ctx: *const providers.Context) providers.Error!providers.Response {
    const n = zoom_test_hook_state.calls.fetchAdd(1, .monotonic);
    if (n == 0) {
        const calls = ctx.alloc.alloc(providers.ToolCall, 1) catch return error.OutOfMemory;
        calls[0] = .{
            .id = ctx.alloc.dupe(u8, "zoom_tool_1") catch return error.OutOfMemory,
            .name = ctx.alloc.dupe(u8, "screen_zoom") catch return error.OutOfMemory,
            .arguments = ctx.alloc.dupe(u8, "{\"x\":10,\"y\":20,\"w\":30,\"h\":40}") catch return error.OutOfMemory,
        };
        return .{ .text = ctx.alloc.dupe(u8, "") catch return error.OutOfMemory, .tool_calls = calls };
    }
    for (ctx.messages) |m| {
        if (m.role != .tool or !std.mem.eql(u8, m.tool_name, "screen_zoom")) continue;
        if (std.mem.indexOf(u8, m.text, "QUJD") != null) return error.ProviderError;
        if (std.mem.indexOf(u8, m.text, "Zoomed screenshot attached (1200 x 800 px, scale 2, origin 10,20") == null) return error.ProviderError;
        const img = m.image orelse return error.ProviderError;
        if (!std.mem.eql(u8, img.base64, "QUJD")) return error.ProviderError;
        if (!std.mem.eql(u8, img.mime, "image/jpeg")) return error.ProviderError;
        if (img.width != 1200 or img.height != 800 or img.scale != 2) return error.ProviderError;
        const body = providers.openai.buildRequest(ctx.alloc, ctx.config, ctx.system_prompt, ctx.messages) catch return error.OutOfMemory;
        if (std.mem.indexOf(u8, body, "data:image/jpeg;base64,QUJD") == null) return error.ProviderError;
        zoom_test_hook_state.saw_image.store(true, .release);
        return .{ .text = ctx.alloc.dupe(u8, "Zoomed.") catch return error.OutOfMemory, .tool_calls = &.{} };
    }
    return error.ProviderError;
}

test "screen_zoom results attach the image and keep base64 out of tool text" {
    const testing = std.testing;
    const gpa = testing.allocator;
    zoom_test_hook_state = .{};
    providers.test_hook = zoomTestProviderHook;
    defer providers.test_hook = null;
    const engine = try Engine.create(gpa);
    defer engine.destroy();

    try testing.expect(engine.enqueueInbox("{\"type\":\"configure\",\"provider\":\"mock\"}"));
    try testing.expect(engine.enqueueInbox("{\"type\":\"session.start\"}"));
    try expectSessionEvent(engine, "state", "state", "listening");
    try testing.expect(engine.enqueueInbox("{\"type\":\"user.final\",\"text\":\"zoom the small text\"}"));

    const wire_id = try expectSessionEventValue(engine, "tool.call", "id");
    defer gpa.free(wire_id);
    const result = try std.fmt.allocPrint(
        gpa,
        "{{\"type\":\"tool.result\",\"id\":\"{s}\",\"ok\":true,\"output\":{{\"width\":1200,\"height\":800,\"scale\":2,\"mime\":\"image/jpeg\",\"image_base64\":\"QUJD\",\"origin\":{{\"x\":10,\"y\":20}}}}}}",
        .{wire_id},
    );
    defer gpa.free(result);
    try testing.expect(engine.enqueueInbox(result));

    try expectSessionEvent(engine, "say", "text", "Zoomed.");
    try expectSessionEvent(engine, "turn.done", "status", "ok");
    try testing.expect(zoom_test_hook_state.saw_image.load(.acquire));
    try testing.expectEqual(@as(usize, 2), zoom_test_hook_state.calls.load(.monotonic));
}

const TestCliChild = struct {
    queue: [16][]const u8 = undefined,
    queue_len: usize = 0,
    queue_pos: usize = 0,
    stall_prompts: bool = false,
    request_permission: bool = false,
    close_calls: std.atomic.Value(usize) = .init(0),
    initialize_calls: std.atomic.Value(usize) = .init(0),
    prompt_calls: std.atomic.Value(usize) = .init(0),
    saw_allow_response: std.atomic.Value(bool) = .init(false),
    saw_deny_response: std.atomic.Value(bool) = .init(false),

    fn pushLine(self: *TestCliChild, line: []const u8) void {
        if (self.queue_len < self.queue.len) {
            self.queue[self.queue_len] = line;
            self.queue_len += 1;
        }
    }

    fn write(ctx: *anyopaque, line: []const u8) anyerror!void {
        const self: *TestCliChild = @ptrCast(@alignCast(ctx));
        if (std.mem.indexOf(u8, line, "\"optionId\":\"opt_allow\"") != null) {
            self.saw_allow_response.store(true, .release);
        }
        if (std.mem.indexOf(u8, line, "\"optionId\":\"opt_deny\"") != null) {
            self.saw_deny_response.store(true, .release);
        }
        if (std.mem.indexOf(u8, line, "\"method\":\"initialize\"") != null) {
            _ = self.initialize_calls.fetchAdd(1, .monotonic);
            self.pushLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1,\"agentCapabilities\":{}}}");
        } else if (std.mem.indexOf(u8, line, "\"method\":\"session/new\"") != null) {
            self.pushLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"sess_1\"}}");
        } else if (std.mem.indexOf(u8, line, "\"method\":\"session/prompt\"") != null) {
            _ = self.prompt_calls.fetchAdd(1, .monotonic);
            if (!self.stall_prompts) {
                if (self.request_permission) {
                    self.pushLine("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"sess_1\",\"toolCall\":{\"toolCallId\":\"tc_1\",\"title\":\"Run shell\"},\"options\":[{\"optionId\":\"opt_allow\",\"kind\":\"allow_once\"},{\"optionId\":\"opt_deny\",\"kind\":\"reject_once\"}]}}");
                }
                self.pushLine("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess_1\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"Done.\"}}}}");
                self.pushLine("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"stopReason\":\"end_turn\"}}");
            }
        }
    }

    fn read(ctx: *anyopaque, alloc: Allocator, timeout_ms: u64) anyerror!?[]u8 {
        _ = timeout_ms;
        const self: *TestCliChild = @ptrCast(@alignCast(ctx));
        if (self.queue_pos >= self.queue_len) return error.Timeout;
        const line = self.queue[self.queue_pos];
        self.queue_pos += 1;
        return try alloc.dupe(u8, line);
    }

    fn close(ctx: *anyopaque) void {
        const self: *TestCliChild = @ptrCast(@alignCast(ctx));
        _ = self.close_calls.fetchAdd(1, .monotonic);
    }

    fn transport(self: *TestCliChild) providers.cli.Transport {
        return .{
            .ctx = @ptrCast(self),
            .write_line = TestCliChild.write,
            .read_line = TestCliChild.read,
            .close = TestCliChild.close,
        };
    }
};

test "cli engine reuses one child across turns and session stop closes it" {
    const testing = std.testing;
    var child = TestCliChild{};
    providers.cli.test_transport = child.transport();
    defer providers.cli.test_transport = null;
    const engine = try Engine.create(testing.allocator);
    defer engine.destroy();

    try testing.expect(engine.enqueueInbox("{\"type\":\"configure\",\"provider\":\"opencode\"}"));
    try testing.expect(engine.enqueueInbox("{\"type\":\"session.start\"}"));
    try expectSessionEvent(engine, "state", "state", "listening");

    try testing.expect(engine.enqueueInbox("{\"type\":\"user.final\",\"text\":\"one\"}"));
    try expectSessionStep(engine, "Working in the CLI", "running");
    try expectSessionStep(engine, "Working in the CLI", "done");
    try expectSessionEvent(engine, "say", "text", "Done.");
    try expectSessionEvent(engine, "turn.done", "status", "ok");
    try testing.expectEqual(@as(usize, 0), child.close_calls.load(.monotonic));

    try testing.expect(engine.enqueueInbox("{\"type\":\"user.final\",\"text\":\"two\"}"));
    try expectSessionEvent(engine, "say", "text", "Done.");
    try expectSessionEvent(engine, "turn.done", "status", "ok");
    try testing.expectEqual(@as(usize, 1), child.initialize_calls.load(.monotonic));
    try testing.expectEqual(@as(usize, 2), child.prompt_calls.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), child.close_calls.load(.monotonic));
    try expectSessionEvent(engine, "state", "state", "listening");

    try testing.expect(engine.enqueueInbox("{\"type\":\"session.stop\"}"));
    try expectSessionEvent(engine, "state", "state", "idle");
    try testing.expectEqual(@as(usize, 1), child.close_calls.load(.monotonic));
}

test "cli permission requests reach the engine confirm event and honor the decision" {
    const testing = std.testing;
    for ([_]bool{ true, false }) |allow| {
        var child = TestCliChild{ .request_permission = true };
        providers.cli.test_transport = child.transport();
        defer providers.cli.test_transport = null;
        const engine = try Engine.create(testing.allocator);
        defer engine.destroy();

        try testing.expect(engine.enqueueInbox("{\"type\":\"configure\",\"provider\":\"opencode\"}"));
        try testing.expect(engine.enqueueInbox("{\"type\":\"session.start\"}"));
        try expectSessionEvent(engine, "state", "state", "listening");
        try testing.expect(engine.enqueueInbox("{\"type\":\"user.final\",\"text\":\"run a command\"}"));

        const confirm_id = try expectSessionEventValue(engine, "confirm", "id");
        defer testing.allocator.free(confirm_id);
        try testing.expect(std.mem.startsWith(u8, confirm_id, "cli_confirm_"));
        const decision = try std.fmt.allocPrint(
            testing.allocator,
            "{{\"type\":\"permission.decision\",\"id\":\"{s}\",\"allow\":{s}}}",
            .{ confirm_id, if (allow) "true" else "false" },
        );
        defer testing.allocator.free(decision);
        try testing.expect(engine.enqueueInbox(decision));

        try expectSessionEvent(engine, "say", "text", "Done.");
        try expectSessionEvent(engine, "turn.done", "status", "ok");
        if (allow) {
            try testing.expect(child.saw_allow_response.load(.acquire));
            try testing.expect(!child.saw_deny_response.load(.acquire));
        } else {
            try testing.expect(child.saw_deny_response.load(.acquire));
            try testing.expect(!child.saw_allow_response.load(.acquire));
        }
    }
}

test "session stop cancels an active CLI turn and closes its child" {
    const testing = std.testing;
    var child = TestCliChild{ .stall_prompts = true };
    providers.cli.test_transport = child.transport();
    defer providers.cli.test_transport = null;
    const engine = try Engine.create(testing.allocator);
    defer engine.destroy();

    try testing.expect(engine.enqueueInbox("{\"type\":\"configure\",\"provider\":\"opencode\"}"));
    try testing.expect(engine.enqueueInbox("{\"type\":\"session.start\"}"));
    try expectSessionEvent(engine, "state", "state", "listening");
    try testing.expect(engine.enqueueInbox("{\"type\":\"user.final\",\"text\":\"wait\"}"));

    var started = false;
    for (0..200) |_| {
        if (child.prompt_calls.load(.monotonic) > 0) {
            started = true;
            break;
        }
        std.Io.sleep(engine.io, .{ .nanoseconds = 10 * std.time.ns_per_ms }, .awake) catch {};
    }
    try testing.expect(started);

    try testing.expect(engine.enqueueInbox("{\"type\":\"session.stop\"}"));
    try expectSessionEvent(engine, "turn.done", "status", "cancelled");
    try expectSessionEvent(engine, "state", "state", "idle");

    var closed = false;
    for (0..200) |_| {
        if (child.close_calls.load(.monotonic) > 0) {
            closed = true;
            break;
        }
        std.Io.sleep(engine.io, .{ .nanoseconds = 10 * std.time.ns_per_ms }, .awake) catch {};
    }
    try testing.expect(closed);
}

test "engine destroy closes a warm CLI child" {
    const testing = std.testing;
    var child = TestCliChild{};
    providers.cli.test_transport = child.transport();
    defer providers.cli.test_transport = null;
    {
        const engine = try Engine.create(testing.allocator);
        try testing.expect(engine.enqueueInbox("{\"type\":\"configure\",\"provider\":\"opencode\"}"));
        try testing.expect(engine.enqueueInbox("{\"type\":\"session.start\"}"));
        try expectSessionEvent(engine, "state", "state", "listening");
        try testing.expect(engine.enqueueInbox("{\"type\":\"user.final\",\"text\":\"one\"}"));
        try expectSessionEvent(engine, "turn.done", "status", "ok");
        try testing.expectEqual(@as(usize, 0), child.close_calls.load(.monotonic));
        engine.destroy();
    }
    try testing.expectEqual(@as(usize, 1), child.close_calls.load(.monotonic));
}

test "cli provider spawn failure reports provider_error notice" {
    const testing = std.testing;
    const engine = try Engine.create(testing.allocator);
    defer engine.destroy();
    providers.cli.test_force_spawn_error = error.CliNotFound;
    defer providers.cli.test_force_spawn_error = null;

    try testing.expect(engine.enqueueInbox("{\"type\":\"configure\",\"provider\":\"codex\"}"));
    try testing.expect(engine.enqueueInbox("{\"type\":\"session.start\"}"));
    try expectSessionEvent(engine, "state", "state", "listening");
    try testing.expect(engine.enqueueInbox("{\"type\":\"user.final\",\"text\":\"hello\"}"));

    var saw_notice = false;
    var saw_failed = false;
    for (0..16) |_| {
        const ev = engine.waitEvent(2000) orelse break;
        defer event_alloc.free(ev);
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, ev, .{});
        defer parsed.deinit();
        const root = parsed.value.object;
        const typ = root.get("type").?.string;
        if (std.mem.eql(u8, typ, "notice")) {
            try testing.expectEqualStrings("provider_error", root.get("code").?.string);
            try testing.expectEqualStrings("The configured CLI was not found.", root.get("message").?.string);
            saw_notice = true;
        } else if (std.mem.eql(u8, typ, "turn.done")) {
            try testing.expectEqualStrings("failed", root.get("status").?.string);
            saw_failed = true;
            break;
        }
    }
    try testing.expect(saw_notice and saw_failed);
}
