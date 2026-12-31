//! CLI-route providers: drive the user's installed `codex`, `claude` or
//! `opencode` CLI over stdio using the pure codecs in `cli_routes`.
//!
//! Each model call spawns one child process, performs the route handshake,
//! streams text deltas through `on_delta` and returns the accumulated reply
//! once the CLI reports its turn done. Tool telemetry from the CLI is ignored:
//! those routes complete their own tool work and only the final text crosses
//! back into the engine.
//!
//! stdout/stderr content is never logged. All waits are bounded (60 s total,
//! 15 s idle) and cancellation kills the child process cleanly.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const cli_routes = @import("cli_routes");
const codex = cli_routes.codex_protocol;
const claude = cli_routes.claude_stream;
const acp = cli_routes.acp;

pub const total_timeout_ms: i64 = 60_000;
pub const idle_timeout_ms: i64 = 15_000;
const wait_slice_ms: u64 = 250;

/// Minimal line-oriented transport. `write_line` sends one encoded message
/// without a trailing newline; `read_line` returns a line owned by `alloc`
/// (without the terminator), null at EOF, or `error.Timeout`.
pub const Transport = struct {
    ctx: *anyopaque,
    write_line: *const fn (ctx: *anyopaque, line: []const u8) anyerror!void,
    read_line: *const fn (ctx: *anyopaque, alloc: Allocator, timeout_ms: u64) anyerror!?[]u8,
    close: *const fn (ctx: *anyopaque) void,
};

/// Test hooks: script a fake transport or force a spawn failure. Null in
/// production.
pub var test_transport: ?Transport = null;
pub var test_force_spawn_error: ?types.Error = null;

fn mapSpawnError(err: anyerror) types.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Cancelled,
        else => error.CliNotFound,
    };
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds, std.time.ns_per_ms));
}

// --- process transport ------------------------------------------------------

const LineQueue = struct {
    gpa: Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    lines: std.ArrayList([]u8) = .empty,
    eof: bool = false,
    failed: bool = false,

    fn push(self: *LineQueue, line: []u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.lines.append(self.gpa, line) catch {
            self.gpa.free(line);
            self.failed = true;
            self.cond.broadcast(self.io);
            return;
        };
        self.cond.broadcast(self.io);
    }

    fn markFailed(self: *LineQueue) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.failed = true;
        self.cond.broadcast(self.io);
    }

    fn finish(self: *LineQueue) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.eof = true;
        self.cond.broadcast(self.io);
    }

    fn pop(self: *LineQueue, timeout_ms: u64) error{Timeout}!?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const deadline = std.Io.Clock.Timestamp.fromNow(self.io, .{
            .raw = std.Io.Duration.fromMilliseconds(@intCast(timeout_ms)),
            .clock = .awake,
        });
        while (self.lines.items.len == 0) {
            if (self.eof or self.failed) return null;
            self.cond.waitTimeout(self.io, &self.mutex, .{ .deadline = deadline }) catch |err| switch (err) {
                error.Timeout, error.Canceled => return error.Timeout,
            };
        }
        return self.lines.orderedRemove(0);
    }

    fn deinit(self: *LineQueue) void {
        for (self.lines.items) |line| self.gpa.free(line);
        self.lines.deinit(self.gpa);
        self.* = undefined;
    }
};

const ProcessTransport = struct {
    io: std.Io,
    gpa: Allocator,
    child: std.process.Child,
    queue: *LineQueue,
    reader: std.Thread,
    closed: bool = false,

    fn startArgv(io: std.Io, gpa: Allocator, argv: []const []const u8) types.Error!*ProcessTransport {
        const queue = gpa.create(LineQueue) catch return error.OutOfMemory;
        queue.* = .{ .gpa = gpa, .io = io };
        errdefer {
            queue.deinit();
            gpa.destroy(queue);
        }

        var child = std.process.spawn(io, .{
            .argv = argv,
            .cwd = .inherit,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch |err| return mapSpawnError(err);
        errdefer child.kill(io);

        const stdout = child.stdout orelse return error.ProviderError;
        const self = gpa.create(ProcessTransport) catch return error.OutOfMemory;
        errdefer gpa.destroy(self);
        self.* = .{
            .io = io,
            .gpa = gpa,
            .child = child,
            .queue = queue,
            .reader = undefined,
        };
        self.reader = std.Thread.spawn(.{}, readerMain, .{ queue, io, stdout }) catch return error.ProviderError;
        return self;
    }

    fn start(ctx: *const types.Context, kind: types.ProviderKind) types.Error!*ProcessTransport {
        const argv: []const []const u8 = switch (kind) {
            .codex => &.{ "codex", "app-server" },
            .claude => &.{ "claude", "-p", "--input-format", "stream-json", "--output-format", "stream-json" },
            .opencode => &.{ "opencode", "acp" },
            else => return error.BadConfig,
        };
        return startArgv(ctx.io, ctx.scratch, argv);
    }

    fn readerMain(queue: *LineQueue, io: std.Io, file: std.Io.File) void {
        var lines: cli_routes.LineBuffer = .{};
        defer lines.deinit(queue.gpa);
        var chunk: [8192]u8 = undefined;
        while (true) {
            const count = file.readStreaming(io, &.{&chunk}) catch {
                queue.markFailed();
                break;
            };
            if (count == 0) break;
            lines.append(queue.gpa, chunk[0..count]) catch {
                queue.markFailed();
                break;
            };
            drainLines(queue, &lines);
        }
        const tail = lines.flush(queue.gpa) catch null;
        if (tail) |line| queue.push(line);
        queue.finish();
    }

    fn drainLines(queue: *LineQueue, lines: *cli_routes.LineBuffer) void {
        while (true) {
            const next = lines.nextLine(queue.gpa);
            const maybe = next catch |err| switch (err) {
                error.LineTooLong => continue,
                error.OutOfMemory => {
                    queue.markFailed();
                    return;
                },
            };
            const line = maybe orelse return;
            queue.push(line);
        }
    }

    fn writeLine(self: *ProcessTransport, line: []const u8) anyerror!void {
        if (std.mem.indexOfScalar(u8, line, '\n') != null or std.mem.indexOfScalar(u8, line, '\r') != null) {
            return error.ProviderError;
        }
        const stdin = self.child.stdin orelse return error.ProviderError;
        stdin.writeStreamingAll(self.io, line) catch return error.ProviderError;
        stdin.writeStreamingAll(self.io, "\n") catch return error.ProviderError;
    }

    fn readLine(self: *ProcessTransport, alloc: Allocator, timeout_ms: u64) anyerror!?[]u8 {
        _ = alloc;
        const line = self.queue.pop(timeout_ms) catch return error.Timeout;
        return line;
    }

    fn close(self: *ProcessTransport) void {
        if (self.closed) return;
        self.closed = true;
        // SIGKILL the child without closing its stdout pipe from another
        // thread; the reader observes EOF and exits, then we join and reap.
        if (self.child.id) |pid| std.posix.kill(pid, .KILL) catch {};
        self.reader.join();
        _ = self.child.wait(self.io) catch {
            self.child.kill(self.io);
        };
        const gpa = self.gpa;
        self.queue.deinit();
        gpa.destroy(self.queue);
        gpa.destroy(self);
    }

    fn transport(proc: *ProcessTransport) Transport {
        return .{
            .ctx = @ptrCast(proc),
            .write_line = struct {
                fn f(ctx: *anyopaque, line: []const u8) anyerror!void {
                    const self: *ProcessTransport = @ptrCast(@alignCast(ctx));
                    return self.writeLine(line);
                }
            }.f,
            .read_line = struct {
                fn f(ctx: *anyopaque, alloc: Allocator, timeout_ms: u64) anyerror!?[]u8 {
                    const self: *ProcessTransport = @ptrCast(@alignCast(ctx));
                    return self.readLine(alloc, timeout_ms);
                }
            }.f,
            .close = struct {
                fn f(ctx: *anyopaque) void {
                    const self: *ProcessTransport = @ptrCast(@alignCast(ctx));
                    self.close();
                }
            }.f,
        };
    }
};

// --- deadline-managed connection -------------------------------------------

const Conn = struct {
    transport: Transport,
    io: std.Io,
    scratch: Allocator,
    cancel_ctx: ?*anyopaque,
    should_cancel: types.CancelFn,
    total_deadline_ms: i64,
    last_activity_ms: i64,

    fn init(transport: Transport, ctx: *const types.Context) Conn {
        const now = nowMs(ctx.io);
        return .{
            .transport = transport,
            .io = ctx.io,
            .scratch = ctx.scratch,
            .cancel_ctx = ctx.cancel_ctx,
            .should_cancel = ctx.should_cancel,
            .total_deadline_ms = now + total_timeout_ms,
            .last_activity_ms = now,
        };
    }

    fn readLine(self: *Conn) types.Error![]u8 {
        while (true) {
            if (self.should_cancel(self.cancel_ctx)) return error.Cancelled;
            const now = nowMs(self.io);
            const total_left = self.total_deadline_ms - now;
            const idle_left = self.last_activity_ms + idle_timeout_ms - now;
            if (total_left <= 0 or idle_left <= 0) return error.Timeout;
            const slice = @min(@min(total_left, idle_left), @as(i64, wait_slice_ms));
            const wait_ms: u64 = @intCast(@max(slice, 1));
            const line = self.transport.read_line(self.transport.ctx, self.scratch, wait_ms) catch |err| switch (err) {
                error.Timeout => continue,
                error.OutOfMemory => return error.OutOfMemory,
                error.Cancelled => return error.Cancelled,
                else => return error.ProviderError,
            };
            if (line) |l| {
                self.last_activity_ms = nowMs(self.io);
                return l;
            }
            return error.ProviderError;
        }
    }

    fn writeLine(self: *Conn, line: []const u8) types.Error!void {
        if (self.should_cancel(self.cancel_ctx)) return error.Cancelled;
        self.transport.write_line(self.transport.ctx, line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Cancelled => return error.Cancelled,
            else => return error.ProviderError,
        };
        self.last_activity_ms = nowMs(self.io);
    }
};

// --- shared helpers ---------------------------------------------------------

fn promptText(alloc: Allocator, messages: []const types.Message) Allocator.Error![]u8 {
    var last_user: ?usize = null;
    for (messages, 0..) |m, i| {
        if (m.role == .user) last_user = i;
    }
    const idx = last_user orelse return alloc.dupe(u8, "");
    var has_prior = false;
    for (messages[0..idx]) |m| {
        if ((m.role == .user or m.role == .assistant) and m.text.len > 0) {
            has_prior = true;
            break;
        }
    }
    if (!has_prior) return alloc.dupe(u8, messages[idx].text);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (messages[0 .. idx + 1]) |m| {
        if (m.role == .tool or m.text.len == 0) continue;
        if (out.items.len > 0) try out.appendSlice(alloc, "\n\n");
        try out.appendSlice(alloc, switch (m.role) {
            .user => "User: ",
            .assistant => "Assistant: ",
            .tool => "",
        });
        try out.appendSlice(alloc, m.text);
    }
    return out.toOwnedSlice(alloc);
}

fn appendDelta(ctx: *const types.Context, text: *std.ArrayList(u8), delta: []const u8) types.Error!void {
    if (delta.len == 0) return;
    text.appendSlice(ctx.scratch, delta) catch return error.OutOfMemory;
    ctx.on_delta(ctx.on_delta_ctx, delta);
}

fn finishResponse(ctx: *const types.Context, text: *const std.ArrayList(u8)) types.Error!types.Response {
    const out = ctx.alloc.dupe(u8, text.items) catch return error.OutOfMemory;
    return .{ .text = out, .tool_calls = &.{} };
}

fn mapErrorCode(code: []const u8) types.Error {
    if (std.mem.eql(u8, code, "cancelled")) return error.Cancelled;
    return error.ProviderError;
}

const Reply = struct {
    id: ?u64 = null,
    is_error: bool = false,
    has_result: bool = false,
};

fn inspectReply(alloc: Allocator, line: []const u8) Reply {
    const value = std.json.parseFromSliceLeaky(std.json.Value, alloc, line, .{}) catch return .{};
    const root = switch (value) {
        .object => |o| o,
        else => return .{},
    };
    var out: Reply = .{};
    if (root.get("id")) |idv| {
        switch (idv) {
            .integer => |i| if (i >= 0) {
                out.id = @intCast(i);
            },
            .number_string => |s| out.id = std.fmt.parseInt(u64, s, 10) catch null,
            else => {},
        }
    }
    if (root.get("error")) |ev| {
        if (ev != .null) out.is_error = true;
    }
    if (root.get("result")) |rv| {
        if (rv != .null) out.has_result = true;
    }
    return out;
}

fn jsonStringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| if (s.len > 0) s else null,
        else => null,
    };
}

fn extractThreadId(alloc: Allocator, line_alloc: Allocator, line: []const u8) ?[]const u8 {
    const value = std.json.parseFromSliceLeaky(std.json.Value, line_alloc, line, .{}) catch return null;
    const root = switch (value) {
        .object => |o| o,
        else => return null,
    };
    const result_val = root.get("result") orelse return null;
    const result = switch (result_val) {
        .object => |o| o,
        else => return null,
    };
    if (result.get("thread")) |tv| {
        if (tv == .object) {
            if (jsonStringField(tv.object, "id")) |id| return alloc.dupe(u8, id) catch null;
        }
    }
    const keys = [_][]const u8{ "threadId", "thread_id", "id" };
    for (keys) |key| {
        if (jsonStringField(result, key)) |id| return alloc.dupe(u8, id) catch null;
    }
    return null;
}

fn encodePermissionCancel(alloc: Allocator, id_text: []const u8) Allocator.Error![]u8 {
    if (std.fmt.parseInt(u64, id_text, 10)) |numeric| {
        return acp.encodePermissionResponse(alloc, numeric, .cancel);
    } else |_| {
        const id_json = try std.json.Stringify.valueAlloc(alloc, id_text, .{});
        defer alloc.free(id_json);
        return std.fmt.allocPrint(
            alloc,
            "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"outcome\":{{\"outcome\":\"cancelled\"}}}}}}",
            .{id_json},
        );
    }
}

// --- route state machines ---------------------------------------------------

fn runCodex(ctx: *const types.Context, conn: *Conn, prompt: []const u8, text: *std.ArrayList(u8)) types.Error!types.Response {
    const gpa = ctx.scratch;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    {
        const msg = codex.encodeInitialize(a, 1) catch return error.OutOfMemory;
        try conn.writeLine(msg);
        while (true) {
            const line = try conn.readLine();
            defer gpa.free(line);
            var line_arena = std.heap.ArenaAllocator.init(gpa);
            defer line_arena.deinit();
            const la = line_arena.allocator();
            const ev = codex.normalizeLine(la, line) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (ev == .error_code) return error.ProviderError;
            if (ev == .text_delta) try appendDelta(ctx, text, ev.text_delta);
            const reply = inspectReply(la, line);
            if (reply.id == 1) {
                if (reply.is_error) return error.ProviderError;
                if (reply.has_result) break;
            }
        }
    }

    {
        const msg = codex.encodeNotification(a, "initialized", null) catch return error.OutOfMemory;
        try conn.writeLine(msg);
    }

    var thread_id: ?[]const u8 = null;
    {
        const msg = codex.encodeThreadStart(a, 2) catch return error.OutOfMemory;
        try conn.writeLine(msg);
        while (true) {
            const line = try conn.readLine();
            defer gpa.free(line);
            var line_arena = std.heap.ArenaAllocator.init(gpa);
            defer line_arena.deinit();
            const la = line_arena.allocator();
            const ev = codex.normalizeLine(la, line) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (ev == .error_code) return error.ProviderError;
            if (ev == .text_delta) try appendDelta(ctx, text, ev.text_delta);
            const reply = inspectReply(la, line);
            if (reply.id == 2) {
                if (reply.is_error) return error.ProviderError;
                thread_id = extractThreadId(a, la, line);
                break;
            }
        }
    }

    {
        const msg = codex.encodeUserTurn(a, 3, thread_id, prompt) catch return error.OutOfMemory;
        try conn.writeLine(msg);
        while (true) {
            const line = try conn.readLine();
            defer gpa.free(line);
            var line_arena = std.heap.ArenaAllocator.init(gpa);
            defer line_arena.deinit();
            const la = line_arena.allocator();
            const ev = codex.normalizeLine(la, line) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            switch (ev) {
                .text_delta => |delta| try appendDelta(ctx, text, delta),
                .turn_done => return finishResponse(ctx, text),
                .error_code => |code| return mapErrorCode(code),
                .tool_call, .tool_result, .ignored => {},
            }
            const reply = inspectReply(la, line);
            if (reply.id == 3 and reply.is_error) return error.ProviderError;
        }
    }
}

fn runClaude(ctx: *const types.Context, conn: *Conn, prompt: []const u8, text: *std.ArrayList(u8)) types.Error!types.Response {
    const gpa = ctx.scratch;
    {
        var line_arena = std.heap.ArenaAllocator.init(gpa);
        defer line_arena.deinit();
        const msg = claude.encodeUserMessage(line_arena.allocator(), prompt) catch return error.OutOfMemory;
        try conn.writeLine(msg);
    }
    while (true) {
        const line = try conn.readLine();
        defer gpa.free(line);
        var line_arena = std.heap.ArenaAllocator.init(gpa);
        defer line_arena.deinit();
        const la = line_arena.allocator();
        var events: std.ArrayList(claude.ClaudeEvent) = .empty;
        claude.parseLineInto(la, line, &events) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        for (events.items) |ev| {
            switch (ev) {
                .text => |t| try appendDelta(ctx, text, t),
                .result => |res| {
                    if (!res.ok) return mapErrorCode(res.error_kind orelse "provider_error");
                    if (text.items.len == 0) {
                        if (res.text) |rt| try appendDelta(ctx, text, rt);
                    }
                    return finishResponse(ctx, text);
                },
                else => {},
            }
        }
    }
}

fn runOpencode(ctx: *const types.Context, conn: *Conn, prompt: []const u8, text: *std.ArrayList(u8)) types.Error!types.Response {
    const gpa = ctx.scratch;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    {
        const msg = acp.encodeInitialize(a, 1) catch return error.OutOfMemory;
        try conn.writeLine(msg);
        while (true) {
            const line = try conn.readLine();
            defer gpa.free(line);
            var line_arena = std.heap.ArenaAllocator.init(gpa);
            defer line_arena.deinit();
            const la = line_arena.allocator();
            const reply = inspectReply(la, line);
            if (reply.id == 1) {
                if (reply.is_error) return error.ProviderError;
                if (reply.has_result) break;
            } else if (reply.is_error) {
                return error.ProviderError;
            }
        }
    }

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd: []const u8 = if (std.process.currentPath(ctx.io, &cwd_buf)) |n| cwd_buf[0..n] else |_| "/";

    const session_id: []const u8 = blk: {
        const msg = acp.encodeSessionNew(a, 2, cwd) catch return error.OutOfMemory;
        try conn.writeLine(msg);
        while (true) {
            const line = try conn.readLine();
            defer gpa.free(line);
            var line_arena = std.heap.ArenaAllocator.init(gpa);
            defer line_arena.deinit();
            const la = line_arena.allocator();
            const ev = acp.parseLine(la, line) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            switch (ev) {
                .session_id => |sid| break :blk (a.dupe(u8, sid) catch return error.OutOfMemory),
                .error_code => return error.ProviderError,
                else => {},
            }
            const reply = inspectReply(la, line);
            if (reply.id == 2 and reply.is_error) return error.ProviderError;
        }
    };

    {
        const msg = acp.encodeSessionPrompt(a, 3, session_id, prompt) catch return error.OutOfMemory;
        try conn.writeLine(msg);
    }

    while (true) {
        const line = try conn.readLine();
        defer gpa.free(line);
        var line_arena = std.heap.ArenaAllocator.init(gpa);
        defer line_arena.deinit();
        const la = line_arena.allocator();
        const ev = acp.parseLine(la, line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        switch (ev) {
            .agent_text => |t| try appendDelta(ctx, text, t),
            .permission_request => |req| {
                // Decline every permission request; the CLI only performs the
                // work it is already allowed to do on its own.
                const resp = encodePermissionCancel(a, req.id) catch return error.OutOfMemory;
                conn.writeLine(resp) catch {};
            },
            .done => |reason| {
                if (reason) |r| {
                    if (std.mem.eql(u8, r, "cancelled")) {
                        if (conn.should_cancel(conn.cancel_ctx)) return error.Cancelled;
                        return error.ProviderError;
                    }
                }
                return finishResponse(ctx, text);
            },
            .error_code => return error.ProviderError,
            else => {
                const reply = inspectReply(la, line);
                if (reply.is_error) return error.ProviderError;
            },
        }
    }
}

/// One streaming model call through the configured CLI route.
pub fn stream(ctx: *const types.Context) types.Error!types.Response {
    if (test_force_spawn_error) |err| return err;
    const kind = ctx.config.kind;
    switch (kind) {
        .codex, .claude, .opencode => {},
        else => return error.BadConfig,
    }

    var prompt_arena = std.heap.ArenaAllocator.init(ctx.scratch);
    defer prompt_arena.deinit();
    const prompt = promptText(prompt_arena.allocator(), ctx.messages) catch return error.OutOfMemory;
    if (prompt.len == 0) return error.ProviderError;

    var transport: Transport = undefined;
    if (test_transport) |t| {
        transport = t;
    } else {
        const proc = ProcessTransport.start(ctx, kind) catch |err| return err;
        transport = proc.transport();
    }
    defer transport.close(transport.ctx);

    var conn = Conn.init(transport, ctx);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(ctx.scratch);
    return switch (kind) {
        .codex => runCodex(ctx, &conn, prompt, &text),
        .claude => runClaude(ctx, &conn, prompt, &text),
        .opencode => runOpencode(ctx, &conn, prompt, &text),
        else => error.BadConfig,
    };
}

// --- tests ------------------------------------------------------------------

const testing = std.testing;

fn testContext(arena: Allocator, kind: types.ProviderKind, messages: []const types.Message, deltas: *std.ArrayList(u8)) types.Context {
    return .{
        .alloc = arena,
        .io = testing.io,
        .client = undefined,
        .config = .{ .kind = kind },
        .system_prompt = "",
        .messages = messages,
        .tools_json = "[]",
        .on_delta = struct {
            fn f(ctx: ?*anyopaque, delta: []const u8) void {
                const list: *std.ArrayList(u8) = @ptrCast(@alignCast(ctx.?));
                list.appendSlice(testing.allocator, delta) catch {};
            }
        }.f,
        .on_delta_ctx = deltas,
        .should_cancel = struct {
            fn f(_: ?*anyopaque) bool {
                return false;
            }
        }.f,
        .cancel_ctx = null,
        .scratch = testing.allocator,
    };
}

const FakeScript = struct {
    gpa: Allocator,
    kind: types.ProviderKind,
    queued: std.ArrayList([]u8) = .empty,
    writes: std.ArrayList([]u8) = .empty,

    fn deinit(self: *FakeScript) void {
        for (self.queued.items) |line| self.gpa.free(line);
        self.queued.deinit(self.gpa);
        for (self.writes.items) |line| self.gpa.free(line);
        self.writes.deinit(self.gpa);
    }

    fn push(self: *FakeScript, text: []const u8) void {
        const copy = self.gpa.dupe(u8, text) catch @panic("out of memory");
        self.queued.append(self.gpa, copy) catch @panic("out of memory");
    }

    fn write(ctx: *anyopaque, line: []const u8) anyerror!void {
        const self: *FakeScript = @ptrCast(@alignCast(ctx));
        const copy = try self.gpa.dupe(u8, line);
        errdefer self.gpa.free(copy);
        try self.writes.append(self.gpa, copy);

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), line, .{}) catch return error.BadTestLine;
        const root = switch (value) {
            .object => |o| o,
            else => return error.BadTestLine,
        };
        if (self.kind == .claude) {
            self.push("{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"sess_1\"}");
            self.push("{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"Hello \"},{\"type\":\"text\",\"text\":\"world\"}]}}");
            self.push("{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"Hello world\"}");
            return;
        }
        const method = jsonStringField(root, "method") orelse return;

        switch (self.kind) {
            .codex => {
                if (std.mem.eql(u8, method, "initialize")) {
                    self.push("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"userAgent\":\"test\"}}");
                } else if (std.mem.eql(u8, method, "thread/start")) {
                    self.push("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"thread\":{\"id\":\"thr_test\"}}}");
                } else if (std.mem.eql(u8, method, "turn/start")) {
                    self.push("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"turn\":{\"id\":\"turn_1\"}}}");
                    self.push("{\"method\":\"item/agentMessage/delta\",\"params\":{\"delta\":\"Done \"}}");
                    self.push("{\"method\":\"item/agentMessage/delta\",\"params\":{\"delta\":\"in codex\"}}");
                    self.push("{\"method\":\"turn/completed\",\"params\":{\"turn\":{\"status\":\"completed\"}}}");
                }
            },
            .opencode => {
                if (std.mem.eql(u8, method, "initialize")) {
                    self.push("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1,\"agentCapabilities\":{}}}");
                } else if (std.mem.eql(u8, method, "session/new")) {
                    self.push("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"sess_1\"}}");
                } else if (std.mem.eql(u8, method, "session/prompt")) {
                    self.push("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"sess_1\",\"toolCall\":{\"toolCallId\":\"tc_1\",\"title\":\"Run shell\"},\"options\":[]}}");
                    self.push("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess_1\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"Hi from acp\"}}}}");
                    self.push("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"stopReason\":\"end_turn\"}}");
                }
            },
            else => {},
        }
    }

    fn read(ctx: *anyopaque, alloc: Allocator, timeout_ms: u64) anyerror!?[]u8 {
        _ = timeout_ms;
        const self: *FakeScript = @ptrCast(@alignCast(ctx));
        if (self.queued.items.len == 0) return null;
        const line = self.queued.orderedRemove(0);
        defer self.gpa.free(line);
        const copy = try alloc.dupe(u8, line);
        return copy;
    }

    fn close(_: *anyopaque) void {}

    fn transport(self: *FakeScript) Transport {
        return .{
            .ctx = @ptrCast(self),
            .write_line = FakeScript.write,
            .read_line = FakeScript.read,
            .close = FakeScript.close,
        };
    }
};

fn writeContains(script: *const FakeScript, needle: []const u8) bool {
    for (script.writes.items) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) return true;
    }
    return false;
}

test "codex route handshake, text deltas and completion" {
    var fake = FakeScript{ .gpa = testing.allocator, .kind = .codex };
    defer fake.deinit();
    test_transport = fake.transport();
    defer test_transport = null;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    const messages = [_]types.Message{.{ .role = .user, .text = "open Notes" }};
    const ctx = testContext(arena.allocator(), .codex, &messages, &deltas);

    const resp = try stream(&ctx);
    try testing.expectEqualStrings("Done in codex", resp.text);
    try testing.expectEqual(@as(usize, 0), resp.tool_calls.len);
    try testing.expectEqualStrings("Done in codex", deltas.items);

    try testing.expect(writeContains(&fake, "\"method\":\"initialize\""));
    try testing.expect(writeContains(&fake, "\"method\":\"initialized\""));
    try testing.expect(writeContains(&fake, "\"method\":\"thread/start\""));
    try testing.expect(writeContains(&fake, "\"threadId\":\"thr_test\""));
    try testing.expect(writeContains(&fake, "open Notes"));
}

test "claude stream-json route streams text and finishes at result" {
    var fake = FakeScript{ .gpa = testing.allocator, .kind = .claude };
    defer fake.deinit();
    test_transport = fake.transport();
    defer test_transport = null;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    const messages = [_]types.Message{.{ .role = .user, .text = "say hello" }};
    const ctx = testContext(arena.allocator(), .claude, &messages, &deltas);

    const resp = try stream(&ctx);
    try testing.expectEqualStrings("Hello world", resp.text);
    try testing.expectEqualStrings("Hello world", deltas.items);
    try testing.expectEqual(@as(usize, 1), fake.writes.items.len);
    try testing.expect(writeContains(&fake, "\"type\":\"user\""));
    try testing.expect(writeContains(&fake, "say hello"));
}

test "opencode acp route creates a session, declines permissions and finishes" {
    var fake = FakeScript{ .gpa = testing.allocator, .kind = .opencode };
    defer fake.deinit();
    test_transport = fake.transport();
    defer test_transport = null;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    const messages = [_]types.Message{.{ .role = .user, .text = "do it" }};
    const ctx = testContext(arena.allocator(), .opencode, &messages, &deltas);

    const resp = try stream(&ctx);
    try testing.expectEqualStrings("Hi from acp", resp.text);
    try testing.expectEqualStrings("Hi from acp", deltas.items);
    try testing.expect(writeContains(&fake, "\"method\":\"initialize\""));
    try testing.expect(writeContains(&fake, "\"method\":\"session/new\""));
    try testing.expect(writeContains(&fake, "\"method\":\"session/prompt\""));
    try testing.expect(writeContains(&fake, "\"outcome\":\"cancelled\""));
    try testing.expect(writeContains(&fake, "\"id\":7"));
}

test "process transport round trips a line through a child process" {
    const gpa = std.heap.c_allocator;
    const proc = try ProcessTransport.startArgv(testing.io, gpa, &.{"/bin/cat"});
    defer proc.close();
    try proc.writeLine("{\"ok\":true}");
    const line = (try proc.readLine(gpa, 1000)).?;
    defer gpa.free(line);
    try testing.expectEqualStrings("{\"ok\":true}", line);
}

test "missing executable maps to cli not found" {
    try testing.expectError(
        error.CliNotFound,
        ProcessTransport.startArgv(testing.io, testing.allocator, &.{"mac-missing-cli-binary-for-tests"}),
    );
    try testing.expectEqual(error.CliNotFound, mapSpawnError(error.FileNotFound));
    try testing.expectEqual(error.OutOfMemory, mapSpawnError(error.OutOfMemory));
}

test "prompt text keeps a single user message verbatim and labels history" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = [_]types.Message{.{ .role = .user, .text = "first" }};
    try testing.expectEqualStrings("first", try promptText(a, &one));
    const two = [_]types.Message{
        .{ .role = .user, .text = "first" },
        .{ .role = .assistant, .text = "answer" },
        .{ .role = .user, .text = "second" },
    };
    try testing.expectEqualStrings(
        "User: first\n\nAssistant: answer\n\nUser: second",
        try promptText(a, &two),
    );
}
