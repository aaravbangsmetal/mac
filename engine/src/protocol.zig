//! JSON protocol: inbound messages from the app and outbound events to the app.
//! See docs/protocol.md. Every encoded event is one JSON object with a trailing
//! newline; the caller owns the returned buffer.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const State = enum {
    idle,
    listening,
    thinking,
    acting,
    speaking,
    failed,

    pub fn name(self: State) []const u8 {
        return switch (self) {
            .idle => "idle",
            .listening => "listening",
            .thinking => "thinking",
            .acting => "acting",
            .speaking => "speaking",
            .failed => "failed",
        };
    }
};

/// Effect classes for task records (docs/protocol.md).
pub const EffectClass = enum { read, reversible_change, consequential_change, prohibited_interaction };

pub const DispatchStatus = enum { not_sent, sent, uncertain };
pub const EffectStatus = enum { none, verified, contradicted, unknown };
pub const EffectEvidence = enum { none, ax_value, selection, window, visual };

/// Optional structured `effect` object on `tool.result`. Every field is
/// optional so older senders decode safely.
pub const EffectRecord = struct {
    dispatch: ?DispatchStatus = null,
    status: ?EffectStatus = null,
    evidence: ?EffectEvidence = null,
    changed: ?bool = null,
};

/// Task/target correlation fields. All are optional and additive.
pub const Correlation = struct {
    session_id: ?[]const u8 = null,
    turn: ?u64 = null,
    utterance_revision: ?u64 = null,
    action_id: ?[]const u8 = null,
    observation_id: ?[]const u8 = null,
    confirmation_id: ?[]const u8 = null,
    target_token: ?[]const u8 = null,
};

pub const Configure = struct {
    provider: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    model: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    language: ?[]const u8 = null,
    speak: ?bool = null,
    /// Installed app names for the local resolver (item 08).
    apps: ?[]const []const u8 = null,
    /// Optional app-supplied state snapshot for the prompt, treated as data.
    trusted_state: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    /// Optional CLI executable override for CLI routes (empty clears).
    cli_command: ?[]const u8 = null,
    /// Optional CLI protocol override: "app-server", "stream-json" or "acp".
    cli_protocol: ?[]const u8 = null,
    /// Optional user-configured fallback route (empty clears each field).
    fallback_provider: ?[]const u8 = null,
    fallback_base_url: ?[]const u8 = null,
    fallback_model: ?[]const u8 = null,
    fallback_api_key: ?[]const u8 = null,
};

pub const UserPartial = struct {
    text: []const u8,
    session_id: ?[]const u8 = null,
    turn: ?u64 = null,
    utterance_revision: ?u64 = null,
    utterance_id: ?[]const u8 = null,
    stable_prefix: ?[]const u8 = null,
    final: ?bool = null,
};

pub const UserFinal = struct {
    text: []const u8,
    source: []const u8 = "typed",
    session_id: ?[]const u8 = null,
    turn: ?u64 = null,
    utterance_revision: ?u64 = null,
    utterance_id: ?[]const u8 = null,
    stable_prefix: ?[]const u8 = null,
    final: ?bool = null,
};

pub const ToolResult = struct {
    id: []const u8,
    ok: bool,
    /// The `output` value serialised as compact JSON. `{}` when absent.
    output_json: []const u8 = "{}",
    @"error": ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    turn: ?u64 = null,
    action_id: ?[]const u8 = null,
    observation_id: ?[]const u8 = null,
    confirmation_id: ?[]const u8 = null,
    target_token: ?[]const u8 = null,
    effect: ?EffectRecord = null,
};

pub const PermissionDecision = struct {
    id: []const u8,
    allow: bool,
    session_id: ?[]const u8 = null,
    turn: ?u64 = null,
    confirmation_id: ?[]const u8 = null,
};

/// App-initiated deterministic skill playback. `parameters_json` is the
/// serialised parameters object (always a JSON object, `{}` when omitted).
pub const SkillInvoke = struct {
    name: []const u8,
    parameters_json: []const u8 = "{}",
    turn: ?u64 = null,
};

pub const Inbound = union(enum) {
    configure: Configure,
    session_start,
    session_stop,
    user_partial: UserPartial,
    user_final: UserFinal,
    user_interrupt,
    tool_result: ToolResult,
    permission_decision: PermissionDecision,
    skill_invoke: SkillInvoke,
};

/// Parses one inbound message. Returns null for malformed JSON, unknown types
/// or messages missing required fields; those are ignored per the protocol.
/// Strings in the result live in `arena`.
pub fn parseInbound(arena: Allocator, bytes: []const u8) error{OutOfMemory}!?Inbound {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    const typ = switch (obj.get("type") orelse return null) {
        .string => |s| s,
        else => return null,
    };

    if (std.mem.eql(u8, typ, "configure")) {
        var out: Configure = .{};
        out.provider = stringField(obj, "provider");
        out.base_url = stringField(obj, "base_url");
        out.model = stringField(obj, "model");
        out.api_key = stringField(obj, "api_key");
        out.language = stringField(obj, "language");
        out.speak = boolField(obj, "speak");
        out.apps = stringArrayField(arena, obj, "apps") catch return error.OutOfMemory;
        out.trusted_state = stringField(obj, "trusted_state");
        out.session_id = stringField(obj, "session_id");
        out.cli_command = stringField(obj, "cli_command");
        out.cli_protocol = stringField(obj, "cli_protocol");
        out.fallback_provider = stringField(obj, "fallback_provider");
        out.fallback_base_url = stringField(obj, "fallback_base_url");
        out.fallback_model = stringField(obj, "fallback_model");
        out.fallback_api_key = stringField(obj, "fallback_api_key");
        return .{ .configure = out };
    }
    if (std.mem.eql(u8, typ, "session.start")) return .session_start;
    if (std.mem.eql(u8, typ, "session.stop")) return .session_stop;
    if (std.mem.eql(u8, typ, "user.partial")) {
        const text = stringField(obj, "text") orelse return null;
        return .{ .user_partial = .{
            .text = text,
            .session_id = stringField(obj, "session_id"),
            .turn = uintField(obj, "turn"),
            .utterance_revision = uintField(obj, "revision") orelse uintField(obj, "utterance_revision"),
            .utterance_id = stringField(obj, "utterance_id"),
            .stable_prefix = stringField(obj, "stable_prefix"),
            .final = boolField(obj, "final"),
        } };
    }
    if (std.mem.eql(u8, typ, "user.final")) {
        const text = stringField(obj, "text") orelse return null;
        const source = stringField(obj, "source") orelse "typed";
        return .{ .user_final = .{
            .text = text,
            .source = source,
            .session_id = stringField(obj, "session_id"),
            .turn = uintField(obj, "turn"),
            .utterance_revision = uintField(obj, "revision") orelse uintField(obj, "utterance_revision"),
            .utterance_id = stringField(obj, "utterance_id"),
            .stable_prefix = stringField(obj, "stable_prefix"),
            .final = boolField(obj, "final"),
        } };
    }
    if (std.mem.eql(u8, typ, "user.interrupt")) return .user_interrupt;
    if (std.mem.eql(u8, typ, "tool.result")) {
        const id = stringField(obj, "id") orelse return null;
        const ok = boolField(obj, "ok") orelse false;
        var output_json: []const u8 = "{}";
        if (obj.get("output")) |raw| {
            if (raw != .null) {
                // Keep native evidence attached through the asynchronous result queue.
                var normalized = raw;
                if (obj.get("effect")) |effect| {
                    if (normalized == .object and effect == .object) {
                        try normalized.object.put(arena, "effect", effect);
                    }
                }
                output_json = std.json.Stringify.valueAlloc(arena, normalized, .{}) catch return error.OutOfMemory;
            }
        }
        var effect: ?EffectRecord = null;
        if (obj.get("effect")) |raw_effect| {
            if (raw_effect == .object) effect = parseEffectRecord(raw_effect.object);
        }
        return .{ .tool_result = .{
            .id = id,
            .ok = ok,
            .output_json = output_json,
            .@"error" = stringField(obj, "error"),
            .session_id = stringField(obj, "session_id"),
            .turn = uintField(obj, "turn"),
            .action_id = stringField(obj, "action_id"),
            .observation_id = stringField(obj, "observation_id"),
            .confirmation_id = stringField(obj, "confirmation_id"),
            .target_token = stringField(obj, "target_token"),
            .effect = effect,
        } };
    }
    if (std.mem.eql(u8, typ, "permission.decision")) {
        const id = stringField(obj, "id") orelse return null;
        const allow = boolField(obj, "allow") orelse return null;
        return .{ .permission_decision = .{
            .id = id,
            .allow = allow,
            .session_id = stringField(obj, "session_id"),
            .turn = uintField(obj, "turn"),
            .confirmation_id = stringField(obj, "confirmation_id"),
        } };
    }
    if (std.mem.eql(u8, typ, "skill.invoke")) {
        const name = stringField(obj, "name") orelse return null;
        var parameters_json: []const u8 = "{}";
        if (obj.get("parameters")) |raw_params| {
            if (raw_params == .object) {
                parameters_json = std.json.Stringify.valueAlloc(arena, raw_params, .{}) catch return error.OutOfMemory;
            }
        }
        return .{ .skill_invoke = .{
            .name = name,
            .parameters_json = parameters_json,
            .turn = uintField(obj, "turn"),
        } };
    }
    return null;
}

fn parseEffectRecord(obj: std.json.ObjectMap) EffectRecord {
    var out: EffectRecord = .{};
    if (stringField(obj, "dispatch")) |text| {
        if (std.mem.eql(u8, text, "not_sent")) out.dispatch = .not_sent else if (std.mem.eql(u8, text, "sent")) out.dispatch = .sent else if (std.mem.eql(u8, text, "uncertain")) out.dispatch = .uncertain;
    }
    if (stringField(obj, "status")) |text| {
        if (std.mem.eql(u8, text, "none")) out.status = .none else if (std.mem.eql(u8, text, "verified")) out.status = .verified else if (std.mem.eql(u8, text, "contradicted")) out.status = .contradicted else if (std.mem.eql(u8, text, "unknown")) out.status = .unknown;
    }
    if (stringField(obj, "evidence")) |text| {
        if (std.mem.eql(u8, text, "none")) out.evidence = .none else if (std.mem.eql(u8, text, "ax_value")) out.evidence = .ax_value else if (std.mem.eql(u8, text, "selection")) out.evidence = .selection else if (std.mem.eql(u8, text, "window")) out.evidence = .window else if (std.mem.eql(u8, text, "visual")) out.evidence = .visual;
    }
    out.changed = boolField(obj, "changed");
    return out;
}

fn stringArrayField(arena: Allocator, obj: std.json.ObjectMap, key: []const u8) Allocator.Error!?[]const []const u8 {
    const raw = obj.get(key) orelse return null;
    const array = switch (raw) {
        .array => |a| a,
        else => return null,
    };
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(arena);
    for (array.items) |item| {
        switch (item) {
            .string => |s| try list.append(arena, s),
            else => {},
        }
    }
    return try list.toOwnedSlice(arena);
}

fn uintField(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        .float => |f| if (f >= 0 and f == @trunc(f) and f <= 9e15) @intFromFloat(f) else null,
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch null,
        else => null,
    };
}

fn stringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn boolField(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

/// A small builder so events use a predictable key order and one escaping
/// implementation. The trailing newline is added by `finish`.
const Buf = struct {
    gpa: Allocator,
    list: std.ArrayList(u8) = .empty,
    has_item: bool = false,

    fn init(gpa: Allocator) Buf {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *Buf) void {
        self.list.deinit(self.gpa);
    }

    fn add(self: *Buf, s: []const u8) !void {
        try self.list.appendSlice(self.gpa, s);
    }

    fn byte(self: *Buf, c: u8) !void {
        try self.list.append(self.gpa, c);
    }

    fn str(self: *Buf, s: []const u8) !void {
        try writeJsonString(&self.list, self.gpa, s);
    }

    fn key(self: *Buf, k: []const u8) !void {
        if (self.has_item) try self.byte(',');
        try self.str(k);
        try self.byte(':');
        self.has_item = true;
    }

    fn fieldStr(self: *Buf, k: []const u8, v: []const u8) !void {
        try self.key(k);
        try self.str(v);
    }

    fn fieldRaw(self: *Buf, k: []const u8, raw: []const u8) !void {
        try self.key(k);
        try self.add(raw);
    }

    fn fieldBool(self: *Buf, k: []const u8, v: bool) !void {
        try self.key(k);
        try self.add(if (v) "true" else "false");
    }

    fn fieldUint(self: *Buf, k: []const u8, v: u64) !void {
        try self.key(k);
        var num_buf: [32]u8 = undefined;
        try self.add(std.fmt.bufPrint(&num_buf, "{d}", .{v}) catch "0");
    }

    fn finish(self: *Buf) ![]u8 {
        try self.byte('\n');
        return self.list.toOwnedSlice(self.gpa);
    }
};

/// Appends a JSON string literal (with quotes) to `list`.
pub fn writeJsonString(list: *std.ArrayList(u8), gpa: Allocator, s: []const u8) !void {
    const hex = "0123456789abcdef";
    try list.append(gpa, '"');
    for (s) |c| {
        switch (c) {
            '"' => try list.appendSlice(gpa, "\\\""),
            '\\' => try list.appendSlice(gpa, "\\\\"),
            '\n' => try list.appendSlice(gpa, "\\n"),
            '\r' => try list.appendSlice(gpa, "\\r"),
            '\t' => try list.appendSlice(gpa, "\\t"),
            0x08 => try list.appendSlice(gpa, "\\b"),
            0x0c => try list.appendSlice(gpa, "\\f"),
            else => {
                if (c < 0x20) {
                    try list.appendSlice(gpa, &.{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0x0f] });
                } else {
                    try list.append(gpa, c);
                }
            },
        }
    }
    try list.append(gpa, '"');
}

fn begin(gpa: Allocator, typ: []const u8) !Buf {
    var b = Buf.init(gpa);
    errdefer b.deinit();
    try b.add("{\"type\":");
    try b.str(typ);
    b.has_item = true;
    return b;
}

pub fn encodeConfigured(gpa: Allocator, provider: []const u8, model: []const u8, has_key: bool) ![]u8 {
    var b = try begin(gpa, "configured");
    errdefer b.deinit();
    try b.fieldStr("provider", provider);
    try b.fieldStr("model", model);
    try b.fieldBool("has_key", has_key);
    try b.byte('}');
    return b.finish();
}

pub fn encodeState(gpa: Allocator, state: State) ![]u8 {
    var b = try begin(gpa, "state");
    errdefer b.deinit();
    try b.fieldStr("state", state.name());
    try b.byte('}');
    return b.finish();
}

pub fn encodeStep(gpa: Allocator, id: []const u8, label: []const u8, status: []const u8) ![]u8 {
    var b = try begin(gpa, "step");
    errdefer b.deinit();
    try b.fieldStr("id", id);
    try b.fieldStr("label", label);
    try b.fieldStr("status", status);
    try b.byte('}');
    return b.finish();
}

pub fn encodeSayDelta(gpa: Allocator, text: []const u8) ![]u8 {
    var b = try begin(gpa, "say.delta");
    errdefer b.deinit();
    try b.fieldStr("text", text);
    try b.byte('}');
    return b.finish();
}

pub fn encodeSay(gpa: Allocator, text: []const u8, done: bool) ![]u8 {
    var b = try begin(gpa, "say");
    errdefer b.deinit();
    try b.fieldStr("text", text);
    try b.fieldBool("done", done);
    try b.byte('}');
    return b.finish();
}

/// Optional additive correlation and effect metadata on outbound calls.
pub const CallMeta = struct {
    session_id: ?[]const u8 = null,
    turn: ?u64 = null,
    effect_class: ?[]const u8 = null,
    target_token: ?[]const u8 = null,
    observation_id: ?[]const u8 = null,
};

pub const ConfirmMeta = struct {
    session_id: ?[]const u8 = null,
    turn: ?u64 = null,
    effect_class: ?[]const u8 = null,
    target_token: ?[]const u8 = null,
    confirmation_id: ?[]const u8 = null,
};

pub fn encodeToolCall(gpa: Allocator, id: []const u8, name: []const u8, arguments_json: []const u8) ![]u8 {
    return encodeToolCallEx(gpa, id, name, arguments_json, null);
}

pub fn encodeToolCallEx(gpa: Allocator, id: []const u8, name: []const u8, arguments_json: []const u8, meta: ?CallMeta) ![]u8 {
    var b = try begin(gpa, "tool.call");
    errdefer b.deinit();
    try b.fieldStr("id", id);
    try b.fieldStr("name", name);
    try b.fieldRaw("arguments", arguments_json);
    if (meta) |m| {
        if (m.session_id) |v| try b.fieldStr("session_id", v);
        if (m.turn) |v| try b.fieldUint("turn", v);
        if (m.effect_class) |v| try b.fieldStr("effect_class", v);
        if (m.target_token) |v| try b.fieldStr("target_token", v);
        if (m.observation_id) |v| try b.fieldStr("observation_id", v);
    }
    try b.byte('}');
    return b.finish();
}

pub fn encodeConfirm(gpa: Allocator, id: []const u8, name: []const u8, arguments_json: []const u8, reason: []const u8) ![]u8 {
    return encodeConfirmEx(gpa, id, name, arguments_json, reason, null);
}

pub fn encodeConfirmEx(gpa: Allocator, id: []const u8, name: []const u8, arguments_json: []const u8, reason: []const u8, meta: ?ConfirmMeta) ![]u8 {
    var b = try begin(gpa, "confirm");
    errdefer b.deinit();
    try b.fieldStr("id", id);
    try b.fieldStr("name", name);
    try b.fieldRaw("arguments", arguments_json);
    try b.fieldStr("reason", reason);
    if (meta) |m| {
        if (m.session_id) |v| try b.fieldStr("session_id", v);
        if (m.turn) |v| try b.fieldUint("turn", v);
        if (m.effect_class) |v| try b.fieldStr("effect_class", v);
        if (m.target_token) |v| try b.fieldStr("target_token", v);
        if (m.confirmation_id) |v| try b.fieldStr("confirmation_id", v);
    }
    try b.byte('}');
    return b.finish();
}

pub fn encodeNotice(gpa: Allocator, code: []const u8, message: []const u8, open: ?[]const u8) ![]u8 {
    var b = try begin(gpa, "notice");
    errdefer b.deinit();
    try b.fieldStr("code", code);
    try b.fieldStr("message", message);
    if (open) |o| try b.fieldStr("open", o);
    try b.byte('}');
    return b.finish();
}

pub fn encodeTurnDone(gpa: Allocator, status: []const u8) ![]u8 {
    var b = try begin(gpa, "turn.done");
    errdefer b.deinit();
    try b.fieldStr("status", status);
    try b.byte('}');
    return b.finish();
}

test "parse configure keeps omissions and ignores wrong types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const msg = try parseInbound(arena.allocator(),
        \\{"type":"configure","provider":"openai","model":"gpt-4.1-mini","api_key":"sk-test","speak":true,"extra":1}
    );
    try std.testing.expect(msg != null);
    const cfg = msg.?.configure;
    try std.testing.expectEqualStrings("openai", cfg.provider.?);
    try std.testing.expectEqualStrings("gpt-4.1-mini", cfg.model.?);
    try std.testing.expectEqualStrings("sk-test", cfg.api_key.?);
    try std.testing.expectEqual(true, cfg.speak.?);
    try std.testing.expect(cfg.base_url == null);
    try std.testing.expect(cfg.language == null);

    const partial = try parseInbound(arena.allocator(),
        \\{"type":"configure","provider":5,"base_url":"https://x.test","speak":"yes"}
    );
    try std.testing.expect(partial != null);
    try std.testing.expect(partial.?.configure.provider == null);
    try std.testing.expectEqualStrings("https://x.test", partial.?.configure.base_url.?);
    try std.testing.expect(partial.?.configure.speak == null);
}

test "parse user.final, partial, interrupt, session and unknown" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fin = (try parseInbound(a, "{\"type\":\"user.final\",\"text\":\"open Notes\",\"source\":\"voice\"}")).?;
    try std.testing.expectEqualStrings("open Notes", fin.user_final.text);
    try std.testing.expectEqualStrings("voice", fin.user_final.source);

    const typed = (try parseInbound(a, "{\"type\":\"user.final\",\"text\":\"hi\"}")).?;
    try std.testing.expectEqualStrings("typed", typed.user_final.source);

    const partial = (try parseInbound(a, "{\"type\":\"user.partial\",\"text\":\"open the\"}")).?;
    try std.testing.expectEqualStrings("open the", partial.user_partial.text);

    const intr = (try parseInbound(a, "{\"type\":\"user.interrupt\"}")).?;
    try std.testing.expect(intr == .user_interrupt);

    const start = (try parseInbound(a, "{\"type\":\"session.start\"}")).?;
    try std.testing.expect(start == .session_start);

    const stop = (try parseInbound(a, "{\"type\":\"session.stop\"}")).?;
    try std.testing.expect(stop == .session_stop);

    try std.testing.expect((try parseInbound(a, "{\"type\":\"something.else\"}")) == null);
    try std.testing.expect((try parseInbound(a, "not json")) == null);
    try std.testing.expect((try parseInbound(a, "[]")) == null);
    try std.testing.expect((try parseInbound(a, "{\"type\":\"user.final\"}")) == null);
}

test "parse tool.result and permission.decision" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const tr = (try parseInbound(a,
        \\{"type":"tool.result","id":"call_1","ok":true,"output":{"text":"hi","n":2},"error":null}
    )).?.tool_result;
    try std.testing.expectEqualStrings("call_1", tr.id);
    try std.testing.expect(tr.ok);
    try std.testing.expect(tr.@"error" == null);
    try std.testing.expectEqualStrings("{\"text\":\"hi\",\"n\":2}", tr.output_json);

    const failed = (try parseInbound(a,
        \\{"type":"tool.result","id":"call_2","ok":false,"output":null,"error":"not_found"}
    )).?.tool_result;
    try std.testing.expect(!failed.ok);
    try std.testing.expectEqualStrings("not_found", failed.@"error".?);
    try std.testing.expectEqualStrings("{}", failed.output_json);

    const pd = (try parseInbound(a, "{\"type\":\"permission.decision\",\"id\":\"call_2\",\"allow\":true}")).?.permission_decision;
    try std.testing.expectEqualStrings("call_2", pd.id);
    try std.testing.expect(pd.allow);
}

fn expectEvent(expected_json: []const u8, actual: []u8, gpa: Allocator) !void {
    defer gpa.free(actual);
    try std.testing.expectEqual(@as(u8, '\n'), actual[actual.len - 1]);
    try std.testing.expectEqualStrings(expected_json, actual[0 .. actual.len - 1]);
    // Must be valid JSON.
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, actual, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
}

test "encode events match docs/protocol.md" {
    const gpa = std.testing.allocator;
    try expectEvent(
        "{\"type\":\"configured\",\"provider\":\"openai\",\"model\":\"gpt-4.1-mini\",\"has_key\":true}",
        try encodeConfigured(gpa, "openai", "gpt-4.1-mini", true),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"state\",\"state\":\"thinking\"}",
        try encodeState(gpa, .thinking),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"step\",\"id\":\"call_1\",\"label\":\"Read the screen\",\"status\":\"running\"}",
        try encodeStep(gpa, "call_1", "Read the screen", "running"),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"say.delta\",\"text\":\"Done. \"}",
        try encodeSayDelta(gpa, "Done. "),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"say\",\"text\":\"Done. I opened Notes.\",\"done\":true}",
        try encodeSay(gpa, "Done. I opened Notes.", true),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"tool.call\",\"id\":\"call_1\",\"name\":\"screen_read\",\"arguments\":{}}",
        try encodeToolCall(gpa, "call_1", "screen_read", "{}"),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"confirm\",\"id\":\"call_2\",\"name\":\"ui_press\",\"arguments\":{\"target\":\"#4\"},\"reason\":\"Press \\\"Send\\\"?\"}",
        try encodeConfirm(gpa, "call_2", "ui_press", "{\"target\":\"#4\"}", "Press \"Send\"?"),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"notice\",\"code\":\"missing_key\",\"message\":\"Add an API key in Settings › Brains.\",\"open\":\"brains\"}",
        try encodeNotice(gpa, "missing_key", "Add an API key in Settings › Brains.", "brains"),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"notice\",\"code\":\"provider_error\",\"message\":\"The model provider returned an error.\"}",
        try encodeNotice(gpa, "provider_error", "The model provider returned an error.", null),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"turn.done\",\"status\":\"ok\"}",
        try encodeTurnDone(gpa, "ok"),
        gpa,
    );
}

test "compatibility: old-format messages decode without new fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cfg = (try parseInbound(a, "{\"type\":\"configure\",\"provider\":\"openai\",\"model\":\"m\"}")).?.configure;
    try std.testing.expect(cfg.apps == null);
    try std.testing.expect(cfg.trusted_state == null);
    try std.testing.expect(cfg.session_id == null);

    const fin = (try parseInbound(a, "{\"type\":\"user.final\",\"text\":\"hi\",\"source\":\"voice\"}")).?.user_final;
    try std.testing.expect(fin.turn == null);
    try std.testing.expect(fin.utterance_revision == null);
    try std.testing.expect(fin.session_id == null);
    try std.testing.expect(fin.stable_prefix == null);
    try std.testing.expect(fin.final == null);
    try std.testing.expect(cfg.cli_command == null);
    try std.testing.expect(cfg.fallback_provider == null);

    const tr = (try parseInbound(a, "{\"type\":\"tool.result\",\"id\":\"call_1\",\"ok\":true,\"output\":{\"changed\":true}}")).?.tool_result;
    try std.testing.expect(tr.turn == null);
    try std.testing.expect(tr.effect == null);
    try std.testing.expect(tr.target_token == null);

    const pd = (try parseInbound(a, "{\"type\":\"permission.decision\",\"id\":\"call_1\",\"allow\":false}")).?.permission_decision;
    try std.testing.expect(pd.turn == null);
    try std.testing.expect(pd.confirmation_id == null);
}

test "parse new task, target and effect fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cfg = (try parseInbound(a,
        \\{"type":"configure","apps":["Notes","Safari",5,"Calendar"],"trusted_state":"front: Notes","session_id":"s1"}
    )).?.configure;
    try std.testing.expectEqual(@as(usize, 3), cfg.apps.?.len);
    try std.testing.expectEqualStrings("Notes", cfg.apps.?[0]);
    try std.testing.expectEqualStrings("Calendar", cfg.apps.?[2]);
    try std.testing.expectEqualStrings("front: Notes", cfg.trusted_state.?);
    try std.testing.expectEqualStrings("s1", cfg.session_id.?);

    const routed = (try parseInbound(a,
        \\{"type":"configure","cli_command":"/opt/cursor-agent","cli_protocol":"acp","fallback_provider":"gemini","fallback_base_url":"https://g.example/v1","fallback_model":"gm","fallback_api_key":"fk"}
    )).?.configure;
    try std.testing.expectEqualStrings("/opt/cursor-agent", routed.cli_command.?);
    try std.testing.expectEqualStrings("acp", routed.cli_protocol.?);
    try std.testing.expectEqualStrings("gemini", routed.fallback_provider.?);
    try std.testing.expectEqualStrings("https://g.example/v1", routed.fallback_base_url.?);
    try std.testing.expectEqualStrings("gm", routed.fallback_model.?);
    try std.testing.expectEqualStrings("fk", routed.fallback_api_key.?);

    const fin = (try parseInbound(a,
        \\{"type":"user.final","text":"do it","session_id":"s1","turn":3,"utterance_revision":2,"utterance_id":"u9","stable_prefix":"do","final":true}
    )).?.user_final;
    try std.testing.expectEqual(@as(u64, 3), fin.turn.?);
    try std.testing.expectEqual(@as(u64, 2), fin.utterance_revision.?);
    try std.testing.expectEqualStrings("u9", fin.utterance_id.?);
    try std.testing.expectEqualStrings("do", fin.stable_prefix.?);
    try std.testing.expectEqual(true, fin.final.?);

    // Swift voice routing sends `revision`; old senders may use `utterance_revision`.
    const rev_final = (try parseInbound(a,
        \\{"type":"user.final","text":"go","utterance_id":"u10","revision":4,"stable_prefix":"g","final":true}
    )).?.user_final;
    try std.testing.expectEqual(@as(u64, 4), rev_final.utterance_revision.?);
    const rev_partial = (try parseInbound(a,
        \\{"type":"user.partial","text":"go th","utterance_id":"u10","revision":3,"stable_prefix":"go","final":false}
    )).?.user_partial;
    try std.testing.expectEqual(@as(u64, 3), rev_partial.utterance_revision.?);
    try std.testing.expectEqualStrings("u10", rev_partial.utterance_id.?);
    try std.testing.expectEqualStrings("go", rev_partial.stable_prefix.?);
    try std.testing.expectEqual(false, rev_partial.final.?);

    const tr = (try parseInbound(a,
        \\{"type":"tool.result","id":"call_2","ok":true,"output":{"changed":true},"session_id":"s1","turn":4,"action_id":"call_2","observation_id":"call_1","confirmation_id":"call_2","target_token":"tok_1","effect":{"dispatch":"sent","status":"verified","evidence":"ax_value","changed":true}}
    )).?.tool_result;
    try std.testing.expectEqual(@as(u64, 4), tr.turn.?);
    try std.testing.expectEqualStrings("call_1", tr.observation_id.?);
    try std.testing.expectEqualStrings("tok_1", tr.target_token.?);
    try std.testing.expectEqual(DispatchStatus.sent, tr.effect.?.dispatch.?);
    try std.testing.expectEqual(EffectStatus.verified, tr.effect.?.status.?);
    try std.testing.expectEqual(EffectEvidence.ax_value, tr.effect.?.evidence.?);
    try std.testing.expectEqual(true, tr.effect.?.changed.?);

    // Unknown enum values and wrong types are ignored, never panic.
    const weird = (try parseInbound(a,
        \\{"type":"tool.result","id":"call_3","ok":false,"error":"x","turn":"nope","effect":{"dispatch":"maybe","status":5,"evidence":"telepathy"}}
    )).?.tool_result;
    try std.testing.expect(weird.turn == null);
    try std.testing.expectEqual(DispatchStatus.sent, weird.effect.?.dispatch orelse .sent);
    try std.testing.expect(weird.effect.?.status == null);
    try std.testing.expect(weird.effect.?.evidence == null);

    const skill = (try parseInbound(a,
        \\{"type":"skill.invoke","name":"daily","parameters":{"who":"team","n":2},"turn":7}
    )).?.skill_invoke;
    try std.testing.expectEqualStrings("daily", skill.name);
    try std.testing.expectEqual(@as(u64, 7), skill.turn.?);
    try std.testing.expectEqualStrings("{\"who\":\"team\",\"n\":2}", skill.parameters_json);

    const no_params = (try parseInbound(a, "{\"type\":\"skill.invoke\",\"name\":\"x\"}")).?.skill_invoke;
    try std.testing.expectEqualStrings("{}", no_params.parameters_json);
    try std.testing.expect((try parseInbound(a, "{\"type\":\"skill.invoke\"}")) == null);
}

test "encode correlated calls and confirmations keeps old events stable" {
    const gpa = std.testing.allocator;
    try expectEvent(
        "{\"type\":\"tool.call\",\"id\":\"call_1\",\"name\":\"app_open\",\"arguments\":{\"name\":\"Notes\"},\"turn\":3,\"effect_class\":\"reversible_change\",\"target_token\":\"tok\",\"observation_id\":\"obs_1\"}",
        try encodeToolCallEx(gpa, "call_1", "app_open", "{\"name\":\"Notes\"}", .{
            .turn = 3,
            .effect_class = "reversible_change",
            .target_token = "tok",
            .observation_id = "obs_1",
        }),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"confirm\",\"id\":\"call_2\",\"name\":\"ui_press\",\"arguments\":{\"target\":\"#4\"},\"reason\":\"Press?\",\"turn\":3,\"effect_class\":\"consequential_change\",\"confirmation_id\":\"call_2\"}",
        try encodeConfirmEx(gpa, "call_2", "ui_press", "{\"target\":\"#4\"}", "Press?", .{
            .turn = 3,
            .effect_class = "consequential_change",
            .confirmation_id = "call_2",
        }),
        gpa,
    );
}

test "encode escapes control characters and quotes" {
    const gpa = std.testing.allocator;
    const ev = try encodeSayDelta(gpa, "a\"b\\c\nd\te\x01f");
    defer gpa.free(ev);
    try std.testing.expectEqualStrings("{\"type\":\"say.delta\",\"text\":\"a\\\"b\\\\c\\nd\\te\\u0001f\"}\n", ev);
}
