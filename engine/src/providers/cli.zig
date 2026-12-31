//! CLI-route providers: drive the user's installed `codex`, `claude` or
//! `opencode` CLI over stdio using the pure codecs in `cli_routes`.
//!
//! Model calls reuse one warm child per engine and route where the protocol
//! allows it (`codex` keeps its thread, `opencode` keeps its ACP session);
//! `claude` runs one process per call because its stream-json mode offers no
//! reuse without extra flags. Tool activity becomes generic progress steps
//! through `on_step` (never raw command or page content), and approval
//! requests are bridged to the engine's confirmation callback `confirm`.
//!
//! stdout/stderr content is never logged. All waits are bounded (60 s total,
//! 15 s idle) and cancellation kills the child process cleanly.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const cli_routes = @import("cli_routes");
const cli_event = cli_routes.cli_event;
const codex = cli_routes.codex_protocol;
const claude = cli_routes.claude_stream;
const acp = cli_routes.acp;
const discovery = cli_routes.discovery;
const catalog = @import("../catalog.zig");
const json = @import("../json.zig");

pub const total_timeout_ms: i64 = 60_000;
pub const idle_timeout_ms: i64 = 15_000;
const wait_slice_ms: u64 = 250;

pub const sentinel_prefix = "MAC_TOOL ";
const max_tool_calls_per_reply: usize = 16;
const max_tool_result_chars: usize = 24_000;

/// Resolves the CLI protocol for a route, honoring a `cli_protocol` override.
pub fn resolveProtocol(config: types.Config) ?discovery.CliProtocol {
    if (config.cli_protocol.len > 0) {
        const parsed = discovery.CliProtocol.fromName(config.cli_protocol) orelse return null;
        return if (parsed == .none) null else parsed;
    }
    return config.kind.cliProtocol();
}

fn tokenIsSafe(text: []const u8) bool {
    if (text.len == 0 or text.len > 4096) return false;
    for (text) |c| {
        if (c <= 0x20 or c == 0x7f) return false;
    }
    return true;
}

/// Validates CLI-route configuration: the command override must be one safe
/// token (no whitespace or control characters) and a protocol override must
/// name a supported protocol.
pub fn validateConfig(config: types.Config) types.Error!void {
    if (!config.kind.isCli()) return error.BadConfig;
    if (config.cli_command.len > 0 and !tokenIsSafe(config.cli_command)) return error.BadConfig;
    if (config.cli_protocol.len > 0 and resolveProtocol(config) == null) return error.BadConfig;
}

/// Executable for a CLI route: the command override or the route default.
pub fn resolveCommand(config: types.Config) []const u8 {
    if (config.cli_command.len > 0) return config.cli_command;
    if (discovery.findRoute(config.kind.name())) |info| return info.command;
    return config.kind.name();
}

/// Builds the full argv (executable plus protocol arguments) for a CLI route.
/// A non-empty model is passed for protocols that accept a model override:
/// `--model` for stream-json and `thread/start.model` for app-server.
pub fn argvFor(alloc: Allocator, config: types.Config) Allocator.Error![]const []const u8 {
    const protocol = resolveProtocol(config) orelse return error.OutOfMemory;
    const command = resolveCommand(config);
    const tail = discovery.defaultCliArgs(protocol);
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(alloc);
    try list.append(alloc, command);
    try list.appendSlice(alloc, tail);
    const model = std.mem.trim(u8, config.model, " \t\r\n");
    if (model.len > 0 and protocol == .stream_json) {
        try list.append(alloc, "--model");
        try list.append(alloc, model);
    }
    return list.toOwnedSlice(alloc);
}

/// Minimal line-oriented transport. `write_line` sends one encoded message
/// without a trailing newline; `read_line` returns a line owned by `alloc`
/// (without the terminator), null at EOF, or `error.Timeout`.
pub const Transport = struct {
    ctx: *anyopaque,
    write_line: *const fn (ctx: *anyopaque, line: []const u8) anyerror!void,
    read_line: *const fn (ctx: *anyopaque, alloc: Allocator, timeout_ms: u64) anyerror!?[]u8,
    close: *const fn (ctx: *anyopaque) void,
    /// Kills the child without freeing the transport. Safe to call from
    /// another thread while the owner is still reading; `close` still runs on
    /// the owner. Null for test transports.
    kill: ?*const fn (ctx: *anyopaque) void = null,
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
        _ = kind;
        const argv = argvFor(ctx.scratch, ctx.config) catch return error.OutOfMemory;
        defer ctx.scratch.free(argv);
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

    fn killOnly(self: *ProcessTransport) void {
        if (self.child.id) |pid| std.posix.kill(pid, .KILL) catch {};
    }

    fn close(self: *ProcessTransport) void {
        if (self.closed) return;
        self.closed = true;
        // SIGKILL the child without closing its stdout pipe from another
        // thread; the reader observes EOF and exits, then we join and reap.
        self.killOnly();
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
            .kill = struct {
                fn f(ctx: *anyopaque) void {
                    const self: *ProcessTransport = @ptrCast(@alignCast(ctx));
                    self.killOnly();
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

fn jsonIdText(alloc: Allocator, id_text: []const u8) Allocator.Error![]u8 {
    if (std.fmt.parseInt(u64, id_text, 10)) |numeric| {
        return std.fmt.allocPrint(alloc, "{d}", .{numeric});
    } else |_| {
        return std.json.Stringify.valueAlloc(alloc, id_text, .{});
    }
}

const AcpPermissionOutcome = enum { allow, reject, cancel };

fn encodeAcpPermission(alloc: Allocator, id_text: []const u8, outcome: AcpPermissionOutcome, option_id: ?[]const u8) Allocator.Error![]u8 {
    const id_json = try jsonIdText(alloc, id_text);
    defer alloc.free(id_json);
    if (outcome == .cancel) {
        return std.fmt.allocPrint(
            alloc,
            "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"outcome\":{{\"outcome\":\"cancelled\"}}}}}}",
            .{id_json},
        );
    }
    const fallback = if (outcome == .allow) "allow_once" else "reject_once";
    const option_json = try std.json.Stringify.valueAlloc(alloc, option_id orelse fallback, .{});
    defer alloc.free(option_json);
    return std.fmt.allocPrint(
        alloc,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"outcome\":{{\"outcome\":\"selected\",\"optionId\":{s}}}}}}}",
        .{ id_json, option_json },
    );
}

/// Builds a short, printable confirmation reason from an untrusted tool
/// title. Never includes raw command text beyond what the title already is.
fn permissionReason(arena: Allocator, title: []const u8) []const u8 {
    const fallback = "Allow the CLI to use a tool?";
    const trimmed = std.mem.trim(u8, title, " \t\r\n");
    if (trimmed.len == 0) return fallback;
    var clean: [96]u8 = undefined;
    var len: usize = 0;
    var i: usize = 0;
    while (i < trimmed.len and len < 48) {
        const c = trimmed[i];
        if (c < 0x20 or c == 0x7f) {
            if (len > 0 and clean[len - 1] != ' ') {
                clean[len] = ' ';
                len += 1;
            }
            i += 1;
            continue;
        }
        if (c == '"') {
            if (len + 1 > clean.len) break;
            clean[len] = '\'';
            len += 1;
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(c) catch {
            i += 1;
            continue;
        };
        if (i + seq_len > trimmed.len or !std.unicode.utf8ValidateSlice(trimmed[i .. i + seq_len])) {
            i += 1;
            continue;
        }
        if (len + seq_len > 48) break;
        @memcpy(clean[len .. len + seq_len], trimmed[i .. i + seq_len]);
        len += seq_len;
        i += seq_len;
    }
    const text = std.mem.trim(u8, clean[0..len], " ");
    if (text.len == 0) return fallback;
    return std.fmt.allocPrint(arena, "Allow the CLI to use \"{s}\"?", .{text}) catch fallback;
}

fn stepLabelFor(kind: cli_event.ToolKind) []const u8 {
    return switch (kind) {
        .command => "Running a command",
        .edit => "Editing files",
        .tool => "Using a tool",
    };
}

/// Emits generic progress lines for CLI work without exposing arguments or
/// tool text. Each tool call keeps one step id across running and done.
const StepTracker = struct {
    ctx: *const types.Context,
    gpa: Allocator,
    next_seq: u64 = 0,
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct {
        cli_id: []u8,
        seq: u64,
        kind: cli_event.ToolKind,
    };

    fn init(ctx: *const types.Context) StepTracker {
        return .{ .ctx = ctx, .gpa = ctx.scratch };
    }

    fn deinit(self: *StepTracker) void {
        for (self.entries.items) |entry| self.gpa.free(entry.cli_id);
        self.entries.deinit(self.gpa);
        self.* = undefined;
    }

    fn emit(self: *StepTracker, id: []const u8, label: []const u8, status: []const u8) void {
        if (self.ctx.on_step) |hook| hook(self.ctx.on_step_ctx, id, label, status);
    }

    fn work(self: *StepTracker, status: []const u8) void {
        self.emit("cli_work", "Working in the CLI", status);
    }

    fn toolStarted(self: *StepTracker, cli_id: []const u8, kind: cli_event.ToolKind) void {
        if (cli_id.len == 0) return;
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.cli_id, cli_id)) return;
        }
        self.next_seq +%= 1;
        const seq = self.next_seq;
        var id_buf: [40]u8 = undefined;
        const step_id = std.fmt.bufPrint(&id_buf, "cli_step_{d}", .{seq}) catch return;
        self.emit(step_id, stepLabelFor(kind), "running");
        const copy = self.gpa.dupe(u8, cli_id) catch return;
        self.entries.append(self.gpa, .{ .cli_id = copy, .seq = seq, .kind = kind }) catch {
            self.gpa.free(copy);
        };
    }

    fn toolFinished(self: *StepTracker, cli_id: []const u8, ok: bool) void {
        for (self.entries.items, 0..) |entry, index| {
            if (!std.mem.eql(u8, entry.cli_id, cli_id)) continue;
            const removed = self.entries.orderedRemove(index);
            defer self.gpa.free(removed.cli_id);
            var id_buf: [40]u8 = undefined;
            const step_id = std.fmt.bufPrint(&id_buf, "cli_step_{d}", .{removed.seq}) catch return;
            self.emit(step_id, stepLabelFor(removed.kind), if (ok) "done" else "failed");
            return;
        }
    }

    fn toolStatus(self: *StepTracker, cli_id: []const u8, status: []const u8) void {
        if (std.mem.eql(u8, status, "completed")) return self.toolFinished(cli_id, true);
        if (std.mem.eql(u8, status, "failed")) return self.toolFinished(cli_id, false);
    }
};

/// One warm CLI connection. Owned by the active stream call or parked in the
/// cache between calls.
const Connection = struct {
    gpa: Allocator,
    kind: types.ProviderKind,
    epoch: u64,
    protocol: discovery.CliProtocol,
    command: []u8,
    model: []u8,
    transport: Transport,
    ready: bool = false,
    thread_id: ?[]u8 = null,
    session_id: ?[]u8 = null,
    next_id: u64 = 1,

    fn allocId(self: *Connection) u64 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    fn killTransport(self: *Connection) void {
        if (self.transport.kill) |kill| kill(self.transport.ctx);
    }

    /// True when a parked child can serve the current configuration. A
    /// different route, protocol, command override or model must never reuse
    /// another profile's child.
    fn matches(self: *const Connection, kind: types.ProviderKind, protocol: discovery.CliProtocol, command: []const u8, model: []const u8) bool {
        return self.kind == kind and
            self.protocol == protocol and
            std.mem.eql(u8, self.command, command) and
            std.mem.eql(u8, self.model, model);
    }

    fn close(self: *Connection) void {
        const gpa = self.gpa;
        self.transport.close(self.transport.ctx);
        if (self.thread_id) |thread_id| gpa.free(thread_id);
        if (self.session_id) |session_id| gpa.free(session_id);
        gpa.free(self.command);
        gpa.free(self.model);
        gpa.destroy(self);
    }
};

/// Per-engine warm CLI child store. `invalidate` is safe to call from the
/// session thread on stop/configure; an idle child closes immediately and an
/// in-use child is killed so its owner closes it when the call unwinds.
pub const Cache = struct {
    io: std.Io,
    state_mutex: std.Io.Mutex = .init,
    conn: ?*Connection = null,
    busy: std.atomic.Value(bool) = .init(false),
    epoch: std.atomic.Value(u64) = .init(0),
    closed: std.atomic.Value(bool) = .init(false),

    pub fn init(io: std.Io) Cache {
        return .{ .io = io };
    }

    fn claim(self: *Cache) bool {
        if (self.closed.load(.acquire)) return false;
        return !self.busy.swap(true, .acquire);
    }

    fn detachForOwner(self: *Cache) ?*Connection {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        const existing = self.conn;
        self.conn = null;
        return existing;
    }

    fn install(self: *Cache, conn: *Connection) void {
        self.state_mutex.lockUncancelable(self.io);
        self.conn = conn;
        self.state_mutex.unlock(self.io);
    }

    fn release(self: *Cache, conn: *Connection, keep: bool) void {
        const healthy = keep and !self.closed.load(.acquire) and self.epoch.load(.acquire) == conn.epoch;
        if (!healthy) {
            self.state_mutex.lockUncancelable(self.io);
            if (self.conn == conn) self.conn = null;
            self.state_mutex.unlock(self.io);
            conn.close();
        }
        self.busy.store(false, .release);
    }

    pub fn invalidate(self: *Cache) void {
        _ = self.epoch.fetchAdd(1, .monotonic);
        if (!self.busy.swap(true, .acquire)) {
            self.state_mutex.lockUncancelable(self.io);
            const conn = self.conn;
            self.conn = null;
            self.state_mutex.unlock(self.io);
            if (conn) |c| c.close();
            self.busy.store(false, .release);
            return;
        }
        self.state_mutex.lockUncancelable(self.io);
        if (self.conn) |c| c.killTransport();
        self.state_mutex.unlock(self.io);
    }

    pub fn deinit(self: *Cache) void {
        self.closed.store(true, .release);
        self.invalidate();
    }
};

fn openConnection(ctx: *const types.Context, kind: types.ProviderKind, epoch: u64, protocol: discovery.CliProtocol) types.Error!*Connection {
    var transport: Transport = undefined;
    if (test_transport) |t| {
        transport = t;
    } else {
        const proc = ProcessTransport.start(ctx, kind) catch |err| return err;
        transport = proc.transport();
    }
    const command = ctx.scratch.dupe(u8, resolveCommand(ctx.config)) catch {
        transport.close(transport.ctx);
        return error.OutOfMemory;
    };
    const model = ctx.scratch.dupe(u8, std.mem.trim(u8, ctx.config.model, " \t\r\n")) catch {
        ctx.scratch.free(command);
        transport.close(transport.ctx);
        return error.OutOfMemory;
    };
    const conn = ctx.scratch.create(Connection) catch {
        ctx.scratch.free(command);
        ctx.scratch.free(model);
        transport.close(transport.ctx);
        return error.OutOfMemory;
    };
    conn.* = .{
        .gpa = ctx.scratch,
        .kind = kind,
        .epoch = epoch,
        .protocol = protocol,
        .command = command,
        .model = model,
        .transport = transport,
    };
    return conn;
}

fn handleCodexApproval(ctx: *const types.Context, link: *Conn, req: codex.ApprovalRequest, arena: Allocator) types.Error!void {
    const reason = switch (req.kind) {
        .command => "Allow the CLI to run a command?",
        .edit => "Allow the CLI to edit files?",
        .tool => "Allow the CLI to use a tool?",
    };
    const allowed = if (ctx.confirm) |confirm| confirm(ctx.confirm_ctx, reason) else false;
    const resp = codex.encodeApprovalResponse(arena, req.id_json, allowed, req.legacy) catch return error.OutOfMemory;
    link.writeLine(resp) catch {};
    if (link.should_cancel(link.cancel_ctx)) return error.Cancelled;
}

fn handleAcpPermission(
    ctx: *const types.Context,
    link: *Conn,
    id: []const u8,
    title: []const u8,
    allow_option: ?[]const u8,
    reject_option: ?[]const u8,
    arena: Allocator,
) types.Error!void {
    if (ctx.confirm) |confirm| {
        const reason = permissionReason(arena, title);
        const allowed = confirm(ctx.confirm_ctx, reason);
        const outcome: AcpPermissionOutcome = if (allowed) .allow else .reject;
        const option = if (allowed) allow_option else reject_option;
        const resp = encodeAcpPermission(arena, id, outcome, option) catch return error.OutOfMemory;
        link.writeLine(resp) catch {};
        if (link.should_cancel(link.cancel_ctx)) return error.Cancelled;
        return;
    }
    // Without a confirmation hook keep the original conservative decline.
    const resp = encodeAcpPermission(arena, id, .cancel, null) catch return error.OutOfMemory;
    link.writeLine(resp) catch {};
}

// --- structured Mac tool round trip ----------------------------------------

const DesktopMode = enum { full, text_only };

fn desktopModeFor(kind: types.ProviderKind) DesktopMode {
    const info = discovery.findRoute(kind.name()) orelse return .text_only;
    return if (info.capabilities.desktop_tools == .full) .full else .text_only;
}

/// Maps a provider-supplied tool identifier onto the engine's catalog action
/// id by stripping common provider prefixes. Unknown names are returned
/// unchanged so the session can report `unknown_tool` back to the CLI.
pub fn mapToolName(input: []const u8) []const u8 {
    var name = std.mem.trim(u8, input, " \t\r\n");
    const prefixes = [_][]const u8{ "mac.", "mac__", "functions.", "functions__", "tool.", "tool__" };
    var changed = true;
    while (changed) {
        changed = false;
        for (prefixes) |prefix| {
            if (std.mem.startsWith(u8, name, prefix) and name.len > prefix.len) {
                name = name[prefix.len..];
                changed = true;
            }
        }
    }
    return name;
}

/// Parses one complete `MAC_TOOL {json}` line. Returns null for anything
/// incomplete or malformed; a malformed line is ordinary text and never a
/// tool call.
pub fn parseMacToolLine(alloc: Allocator, raw_line: []const u8) ?types.ToolCall {
    var line = raw_line;
    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
    if (!std.mem.startsWith(u8, line, sentinel_prefix)) return null;
    const payload = std.mem.trim(u8, line[sentinel_prefix.len..], " \t");
    if (payload.len == 0) return null;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, payload, .{}) catch return null;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return null,
    };
    const id_v = root.get("id") orelse return null;
    const name_v = root.get("name") orelse return null;
    const args_v = root.get("arguments") orelse return null;
    if (id_v != .string or name_v != .string or args_v != .object) return null;
    if (id_v.string.len == 0 or id_v.string.len > 128) return null;
    if (name_v.string.len == 0 or name_v.string.len > 128) return null;
    for (id_v.string) |c| {
        if (c < 0x20 or c == 0x7f) return null;
    }
    const mapped = mapToolName(name_v.string);
    if (mapped.len == 0) return null;
    const id_copy = alloc.dupe(u8, id_v.string) catch return null;
    const name_copy = alloc.dupe(u8, mapped) catch return null;
    const args_copy = std.json.Stringify.valueAlloc(alloc, args_v, .{}) catch return null;
    return .{ .id = id_copy, .name = name_copy, .arguments = args_copy };
}

/// Builds the CLI prompt: a preamble describing whether Mac desktop tools are
/// available (and the structured MAC_TOOL format plus the catalog), followed
/// by the labelled conversation including prior MAC_TOOL calls and results.
fn cliPrompt(alloc: Allocator, messages: []const types.Message, mode: DesktopMode) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (mode == .full) {
        try out.appendSlice(alloc, "Mac desktop tools: to run one, reply with exactly one line in this form:\n");
        try out.appendSlice(alloc, "MAC_TOOL {\"id\":\"t1\",\"name\":\"screen_read\",\"arguments\":{}}\n");
        try out.appendSlice(alloc, "The Mac replies with MAC_TOOL_RESULT for that id; then continue. Only a complete MAC_TOOL line with a JSON object arguments is a tool request; ordinary text never runs a tool. Never put MAC_TOOL in progress commentary.\n");
        try out.appendSlice(alloc, "Tools:\n");
        for (catalog.tools) |tool| {
            try out.print(alloc, "- {s}: {s} {s}\n", .{ tool.name, tool.description, tool.schema });
        }
        try out.appendSlice(alloc, "\n");
    } else {
        try out.appendSlice(alloc, "Mac desktop tools are not available on this route. Reply in text only and never emit MAC_TOOL lines.\n\n");
    }
    var first = true;
    for (messages) |m| {
        if (m.role == .tool) {
            if (!first) try out.appendSlice(alloc, "\n\n");
            try out.appendSlice(alloc, "MAC_TOOL_RESULT {\"id\":");
            try json.writeJsonString(&out, alloc, m.tool_call_id);
            try out.print(alloc, ",\"ok\":{s},\"result\":", .{if (m.is_error) "false" else "true"});
            const truncated = m.text.len > max_tool_result_chars;
            try json.writeJsonString(&out, alloc, m.text[0..@min(m.text.len, max_tool_result_chars)]);
            if (truncated) try out.appendSlice(alloc, " ...");
            try out.append(alloc, '}');
            first = false;
            continue;
        }
        if (m.role == .user) {
            if (!first) try out.appendSlice(alloc, "\n\n");
            try out.appendSlice(alloc, "User: ");
            try out.appendSlice(alloc, m.text);
            first = false;
            continue;
        }
        if (m.text.len == 0 and m.tool_calls.len == 0) continue;
        if (!first) try out.appendSlice(alloc, "\n\n");
        try out.appendSlice(alloc, "Assistant: ");
        var wrote = false;
        if (m.text.len > 0) {
            try out.appendSlice(alloc, m.text);
            wrote = true;
        }
        for (m.tool_calls) |tc| {
            if (wrote) try out.append(alloc, '\n');
            wrote = true;
            try out.appendSlice(alloc, "MAC_TOOL {\"id\":");
            try json.writeJsonString(&out, alloc, tc.id);
            try out.appendSlice(alloc, ",\"name\":");
            try json.writeJsonString(&out, alloc, tc.name);
            try out.appendSlice(alloc, ",\"arguments\":");
            const args = std.mem.trim(u8, tc.arguments, " \t\r\n");
            if (args.len > 0 and args[0] == '{') {
                try out.appendSlice(alloc, args);
            } else {
                try out.appendSlice(alloc, "{}");
            }
            try out.append(alloc, '}');
        }
        first = false;
    }
    if (out.items.len == 0) try out.appendSlice(alloc, "User:");
    return out.toOwnedSlice(alloc);
}

/// Holds back only text that could still be a `MAC_TOOL ` line, emits ordinary
/// text as deltas, and collects complete structured tool requests. Progress
/// text and native CLI tool events never reach `calls`.
const Collector = struct {
    ctx: *const types.Context,
    mode: DesktopMode,
    text: *std.ArrayList(u8),
    line: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(types.ToolCall) = .empty,
    at_line_start: bool = true,

    fn init(ctx: *const types.Context, mode: DesktopMode, text: *std.ArrayList(u8)) Collector {
        return .{ .ctx = ctx, .mode = mode, .text = text };
    }

    fn deinit(self: *Collector) void {
        self.line.deinit(self.ctx.scratch);
    }

    fn hasCalls(self: *const Collector) bool {
        return self.calls.items.len > 0;
    }

    fn emit(self: *Collector, chunk: []const u8) types.Error!void {
        if (chunk.len == 0) return;
        self.text.appendSlice(self.ctx.scratch, chunk) catch return error.OutOfMemory;
        self.ctx.on_delta(self.ctx.on_delta_ctx, chunk);
    }

    fn feed(self: *Collector, delta: []const u8) types.Error!void {
        if (delta.len == 0) return;
        if (self.mode != .full or self.hasCalls()) {
            try self.emit(delta);
            return;
        }
        if (!self.at_line_start) {
            if (std.mem.indexOfScalar(u8, delta, '\n')) |nl| {
                try self.emit(delta[0 .. nl + 1]);
                self.at_line_start = true;
                const rest = delta[nl + 1 ..];
                if (rest.len > 0) {
                    self.line.appendSlice(self.ctx.scratch, rest) catch return error.OutOfMemory;
                    try self.drain(false);
                }
            } else {
                try self.emit(delta);
            }
            return;
        }
        self.line.appendSlice(self.ctx.scratch, delta) catch return error.OutOfMemory;
        try self.drain(false);
    }

    fn finish(self: *Collector) types.Error!void {
        if (self.mode != .full or self.hasCalls()) return;
        try self.drain(true);
    }

    fn couldBeSentinel(buf: []const u8) bool {
        if (buf.len > sentinel_prefix.len) return std.mem.startsWith(u8, buf, sentinel_prefix);
        return std.mem.startsWith(u8, sentinel_prefix, buf);
    }

    fn drop(self: *Collector, count: usize) void {
        const rest = self.line.items.len - count;
        std.mem.copyForwards(u8, self.line.items[0..rest], self.line.items[count..]);
        self.line.items.len = rest;
    }

    fn drain(self: *Collector, final: bool) types.Error!void {
        while (self.line.items.len > 0 and !self.hasCalls()) {
            if (std.mem.indexOfScalar(u8, self.line.items, '\n')) |nl| {
                if (self.calls.items.len < max_tool_calls_per_reply) {
                    if (parseMacToolLine(self.ctx.alloc, self.line.items[0..nl])) |call| {
                        self.calls.append(self.ctx.alloc, call) catch return error.OutOfMemory;
                        self.drop(nl + 1);
                        self.at_line_start = true;
                        continue;
                    }
                }
                try self.emit(self.line.items[0 .. nl + 1]);
                self.drop(nl + 1);
                self.at_line_start = true;
                continue;
            }
            if (final) {
                if (self.calls.items.len < max_tool_calls_per_reply) {
                    if (parseMacToolLine(self.ctx.alloc, self.line.items)) |call| {
                        self.calls.append(self.ctx.alloc, call) catch return error.OutOfMemory;
                        self.line.clearRetainingCapacity();
                        break;
                    }
                }
                try self.emit(self.line.items);
                self.line.clearRetainingCapacity();
                self.at_line_start = false;
                break;
            }
            if (self.line.items.len > 32 * 1024 or !couldBeSentinel(self.line.items)) {
                try self.emit(self.line.items);
                self.line.clearRetainingCapacity();
                self.at_line_start = false;
            }
            break;
        }
    }

    fn response(self: *Collector, ctx: *const types.Context) types.Error!types.Response {
        const out_text = ctx.alloc.dupe(u8, self.text.items) catch return error.OutOfMemory;
        const calls = ctx.alloc.dupe(types.ToolCall, self.calls.items) catch return error.OutOfMemory;
        return .{ .text = out_text, .tool_calls = calls };
    }
};

// --- route state machines ---------------------------------------------------

fn ensureCodexReady(ctx: *const types.Context, c: *Connection, link: *Conn, tracker: *StepTracker, text: *std.ArrayList(u8)) types.Error!void {
    if (c.ready) return;
    const gpa = ctx.scratch;
    const init_id = c.allocId();
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const msg = codex.encodeInitialize(arena.allocator(), init_id) catch return error.OutOfMemory;
        try link.writeLine(msg);
    }
    while (true) {
        const line = try link.readLine();
        defer gpa.free(line);
        var line_arena = std.heap.ArenaAllocator.init(gpa);
        defer line_arena.deinit();
        const la = line_arena.allocator();
        const approval = codex.parseApprovalRequest(la, line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        if (approval) |req| {
            try handleCodexApproval(ctx, link, req, la);
            continue;
        }
        const ev = codex.normalizeLine(la, line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        switch (ev) {
            .error_code => return error.ProviderError,
            .text_delta => |delta| try appendDelta(ctx, text, delta),
            .tool_call => |call| tracker.toolStarted(call.id, call.kind),
            .tool_result => |res| tracker.toolFinished(res.id, res.ok),
            else => {},
        }
        const reply = inspectReply(la, line);
        if (reply.id == init_id) {
            if (reply.is_error) return error.ProviderError;
            if (reply.has_result) break;
        }
    }

    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const msg = codex.encodeNotification(arena.allocator(), "initialized", null) catch return error.OutOfMemory;
        try link.writeLine(msg);
    }

    const thread_req = c.allocId();
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const msg = codex.encodeThreadStartWithModel(arena.allocator(), thread_req, if (c.model.len > 0) c.model else null) catch return error.OutOfMemory;
        try link.writeLine(msg);
    }
    while (true) {
        const line = try link.readLine();
        defer gpa.free(line);
        var line_arena = std.heap.ArenaAllocator.init(gpa);
        defer line_arena.deinit();
        const la = line_arena.allocator();
        const approval = codex.parseApprovalRequest(la, line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        if (approval) |req| {
            try handleCodexApproval(ctx, link, req, la);
            continue;
        }
        const ev = codex.normalizeLine(la, line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        switch (ev) {
            .error_code => return error.ProviderError,
            .text_delta => |delta| try appendDelta(ctx, text, delta),
            .tool_call => |call| tracker.toolStarted(call.id, call.kind),
            .tool_result => |res| tracker.toolFinished(res.id, res.ok),
            else => {},
        }
        const reply = inspectReply(la, line);
        if (reply.id == thread_req) {
            if (reply.is_error) return error.ProviderError;
            if (extractThreadId(la, la, line)) |tid| {
                const copy = gpa.dupe(u8, tid) catch return error.OutOfMemory;
                if (c.thread_id) |old| gpa.free(old);
                c.thread_id = copy;
            }
            break;
        }
    }
    c.ready = true;
}

fn runCodex(
    ctx: *const types.Context,
    c: *Connection,
    link: *Conn,
    tracker: *StepTracker,
    prompt: []const u8,
    text: *std.ArrayList(u8),
) types.Error!types.Response {
    try ensureCodexReady(ctx, c, link, tracker, text);
    const gpa = ctx.scratch;
    var collector = Collector.init(ctx, desktopModeFor(c.kind), text);
    defer collector.deinit();
    const turn_req = c.allocId();
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const msg = codex.encodeUserTurn(arena.allocator(), turn_req, c.thread_id, prompt) catch return error.OutOfMemory;
        try link.writeLine(msg);
    }
    while (true) {
        const line = try link.readLine();
        defer gpa.free(line);
        var line_arena = std.heap.ArenaAllocator.init(gpa);
        defer line_arena.deinit();
        const la = line_arena.allocator();
        const approval = codex.parseApprovalRequest(la, line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        if (approval) |req| {
            try handleCodexApproval(ctx, link, req, la);
            continue;
        }
        const ev = codex.normalizeLine(la, line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        switch (ev) {
            .text_delta => |delta| {
                try collector.feed(delta);
                if (collector.hasCalls()) return collector.response(ctx);
            },
            .turn_done => {
                try collector.finish();
                if (collector.hasCalls()) return collector.response(ctx);
                return finishResponse(ctx, text);
            },
            .error_code => |code| return mapErrorCode(code),
            .tool_call => |call| tracker.toolStarted(call.id, call.kind),
            .tool_result => |res| tracker.toolFinished(res.id, res.ok),
            .ignored => {},
        }
        const reply = inspectReply(la, line);
        if (reply.id == turn_req and reply.is_error) return error.ProviderError;
    }
}

fn runClaude(
    ctx: *const types.Context,
    link: *Conn,
    tracker: *StepTracker,
    prompt: []const u8,
    text: *std.ArrayList(u8),
    mode: DesktopMode,
) types.Error!types.Response {
    const gpa = ctx.scratch;
    var collector = Collector.init(ctx, mode, text);
    defer collector.deinit();
    {
        var line_arena = std.heap.ArenaAllocator.init(gpa);
        defer line_arena.deinit();
        const msg = claude.encodeUserMessage(line_arena.allocator(), prompt) catch return error.OutOfMemory;
        try link.writeLine(msg);
    }
    while (true) {
        const line = try link.readLine();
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
                .text => |t| {
                    try collector.feed(t);
                    if (collector.hasCalls()) return collector.response(ctx);
                },
                .tool_use => |call| tracker.toolStarted(call.id, call.kind),
                .tool_result => |res| tracker.toolFinished(res.id, res.ok),
                .result => |res| {
                    try collector.finish();
                    if (collector.hasCalls()) return collector.response(ctx);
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

fn ensureOpencodeReady(ctx: *const types.Context, c: *Connection, link: *Conn) types.Error![]const u8 {
    const gpa = ctx.scratch;
    if (!c.ready) {
        const init_id = c.allocId();
        {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const msg = acp.encodeInitialize(arena.allocator(), init_id) catch return error.OutOfMemory;
            try link.writeLine(msg);
        }
        while (true) {
            const line = try link.readLine();
            defer gpa.free(line);
            var line_arena = std.heap.ArenaAllocator.init(gpa);
            defer line_arena.deinit();
            const la = line_arena.allocator();
            const reply = inspectReply(la, line);
            if (reply.id == init_id) {
                if (reply.is_error) return error.ProviderError;
                if (reply.has_result) break;
            } else if (reply.is_error) {
                return error.ProviderError;
            }
        }

        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd: []const u8 = if (std.process.currentPath(ctx.io, &cwd_buf)) |n| cwd_buf[0..n] else |_| "/";
        const new_id = c.allocId();
        {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const msg = acp.encodeSessionNew(arena.allocator(), new_id, cwd) catch return error.OutOfMemory;
            try link.writeLine(msg);
        }
        while (true) {
            const line = try link.readLine();
            defer gpa.free(line);
            var line_arena = std.heap.ArenaAllocator.init(gpa);
            defer line_arena.deinit();
            const la = line_arena.allocator();
            const ev = acp.parseLine(la, line) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            switch (ev) {
                .session_id => |sid| {
                    const copy = gpa.dupe(u8, sid) catch return error.OutOfMemory;
                    if (c.session_id) |old| gpa.free(old);
                    c.session_id = copy;
                    break;
                },
                .error_code => return error.ProviderError,
                else => {},
            }
            const reply = inspectReply(la, line);
            if (reply.id == new_id and reply.is_error) return error.ProviderError;
        }
        c.ready = true;
    }
    return c.session_id orelse error.ProviderError;
}

fn runOpencode(
    ctx: *const types.Context,
    c: *Connection,
    link: *Conn,
    tracker: *StepTracker,
    prompt: []const u8,
    text: *std.ArrayList(u8),
) types.Error!types.Response {
    const session_id = try ensureOpencodeReady(ctx, c, link);
    const gpa = ctx.scratch;
    var collector = Collector.init(ctx, desktopModeFor(c.kind), text);
    defer collector.deinit();
    const prompt_id = c.allocId();
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const msg = acp.encodeSessionPrompt(arena.allocator(), prompt_id, session_id, prompt) catch return error.OutOfMemory;
        try link.writeLine(msg);
    }

    while (true) {
        const line = try link.readLine();
        defer gpa.free(line);
        var line_arena = std.heap.ArenaAllocator.init(gpa);
        defer line_arena.deinit();
        const la = line_arena.allocator();
        const ev = acp.parseLine(la, line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        switch (ev) {
            .agent_text => |t| {
                try collector.feed(t);
                if (collector.hasCalls()) return collector.response(ctx);
            },
            .permission_request => |req| try handleAcpPermission(ctx, link, req.id, req.title, req.allow_option_id, req.reject_option_id, la),
            .tool_call => |call| tracker.toolStarted(call.id, call.kind),
            .tool_call_update => |update| tracker.toolStatus(update.id, update.status),
            .done => |reason| {
                try collector.finish();
                if (collector.hasCalls()) return collector.response(ctx);
                if (reason) |r| {
                    if (std.mem.eql(u8, r, "cancelled")) {
                        if (link.should_cancel(link.cancel_ctx)) return error.Cancelled;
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

/// One streaming model call through the configured CLI route. Warm-capable
/// routes reuse the cached child when the engine provides a cache.
pub fn stream(ctx: *const types.Context) types.Error!types.Response {
    if (test_force_spawn_error) |err| return err;
    const kind = ctx.config.kind;
    if (!kind.isCli()) return error.BadConfig;
    validateConfig(ctx.config) catch |err| return err;
    const protocol = resolveProtocol(ctx.config) orelse return error.BadConfig;
    const mode = desktopModeFor(kind);
    const command = resolveCommand(ctx.config);
    const model = std.mem.trim(u8, ctx.config.model, " \t\r\n");

    var prompt_arena = std.heap.ArenaAllocator.init(ctx.scratch);
    defer prompt_arena.deinit();
    const prompt = cliPrompt(prompt_arena.allocator(), ctx.messages, mode) catch return error.OutOfMemory;
    if (prompt.len == 0) return error.ProviderError;

    const cache: ?*Cache = if (ctx.cli_cache) |p| @ptrCast(@alignCast(p)) else null;
    // Only protocols with a reusable server-side session keep a warm child;
    // stream-json runs one child per call.
    const reusable = protocol == .app_server or protocol == .acp;
    var cache_owned = false;
    var conn: *Connection = undefined;
    if (cache) |c| {
        if (reusable and c.claim()) {
            cache_owned = true;
            const epoch = c.epoch.load(.acquire);
            if (c.detachForOwner()) |old| {
                if (old.matches(kind, protocol, command, model) and old.epoch == epoch and !c.closed.load(.acquire)) {
                    conn = old;
                } else {
                    old.close();
                    conn = openConnection(ctx, kind, epoch, protocol) catch |err| {
                        c.busy.store(false, .release);
                        return err;
                    };
                }
            } else {
                conn = openConnection(ctx, kind, epoch, protocol) catch |err| {
                    c.busy.store(false, .release);
                    return err;
                };
            }
            c.install(conn);
        } else {
            conn = openConnection(ctx, kind, 0, protocol) catch |err| return err;
        }
    } else {
        conn = openConnection(ctx, kind, 0, protocol) catch |err| return err;
    }

    var tracker = StepTracker.init(ctx);
    defer tracker.deinit();
    tracker.work("running");

    var link = Conn.init(conn.transport, ctx);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(ctx.scratch);
    const result = switch (protocol) {
        .app_server => runCodex(ctx, conn, &link, &tracker, prompt, &text),
        .stream_json => runClaude(ctx, &link, &tracker, prompt, &text, mode),
        .acp => runOpencode(ctx, conn, &link, &tracker, prompt, &text),
        .none => error.BadConfig,
    };
    if (result) |resp| {
        tracker.work("done");
        // A reply carrying a Mac tool request leaves the CLI turn pending; the
        // child is closed and the next call resumes with the result appended
        // to the conversation instead of reusing a half-finished session.
        const keep = resp.tool_calls.len == 0;
        if (cache) |c| {
            if (cache_owned) c.release(conn, keep) else conn.close();
        } else {
            conn.close();
        }
        return resp;
    } else |err| {
        tracker.work("failed");
        if (cache) |c| {
            if (cache_owned) c.release(conn, false) else conn.close();
        } else {
            conn.close();
        }
        return err;
    }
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
    codex_tools: bool = false,
    codex_approval: bool = false,
    acp_tools: bool = false,
    tool_name: ?[]const u8 = null,
    tool_arguments: []const u8 = "{}",
    tool_id: []const u8 = "mt1",
    silent: bool = false,
    protocol_override: ?discovery.CliProtocol = null,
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

    fn clearQueued(self: *FakeScript) void {
        for (self.queued.items) |line| self.gpa.free(line);
        self.queued.clearRetainingCapacity();
    }

    fn effectiveProtocol(self: *const FakeScript) discovery.CliProtocol {
        if (self.protocol_override) |p| return p;
        return self.kind.cliProtocol() orelse .none;
    }

    fn recordWrite(self: *FakeScript, line: []const u8) anyerror!void {
        const copy = try self.gpa.dupe(u8, line);
        errdefer self.gpa.free(copy);
        try self.writes.append(self.gpa, copy);
    }

    /// Builds the text the fake agent says for a turn write. A prompt that
    /// carries a MAC_TOOL_RESULT gets the final reply; otherwise a configured
    /// tool request is emitted as a complete structured line.
    fn turnText(self: *FakeScript, written: []const u8, buf: *std.ArrayList(u8)) void {
        if (self.tool_name) |name| {
            if (std.mem.indexOf(u8, written, "MAC_TOOL_RESULT {") == null) {
                buf.print(self.gpa, "MAC_TOOL {{\"id\":\"{s}\",\"name\":\"{s}\",\"arguments\":{s}}}\n", .{ self.tool_id, name, self.tool_arguments }) catch {};
                return;
            }
            buf.appendSlice(self.gpa, "After tool result") catch {};
            return;
        }
        buf.appendSlice(self.gpa, "Hello ") catch {};
    }

    fn jsonStringFor(self: *FakeScript, buf: *std.ArrayList(u8), text: []const u8) void {
        var b = json.Builder.init(self.gpa);
        defer b.deinit();
        b.str(text) catch return;
        buf.appendSlice(self.gpa, b.list.items) catch {};
    }

    fn assistantLine(self: *FakeScript, text: []const u8) []u8 {
        var own: std.ArrayList(u8) = .empty;
        defer own.deinit(self.gpa);
        self.jsonStringFor(&own, text);
        const line = std.fmt.allocPrint(self.gpa, "{{\"type\":\"assistant\",\"message\":{{\"content\":[{{\"type\":\"text\",\"text\":{s}}}]}}}}", .{own.items}) catch @panic("out of memory");
        return line;
    }

    fn write(ctx: *anyopaque, line: []const u8) anyerror!void {
        const self: *FakeScript = @ptrCast(@alignCast(ctx));
        try self.recordWrite(line);
        if (self.silent) return;

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), line, .{}) catch return error.BadTestLine;
        const root = switch (value) {
            .object => |o| o,
            else => return error.BadTestLine,
        };
        const proto = self.effectiveProtocol();
        if (proto == .stream_json) {
            self.clearQueued();
            self.push("{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"sess_1\"}");
            if (self.tool_name != null) {
                var text: std.ArrayList(u8) = .empty;
                defer text.deinit(self.gpa);
                self.turnText(line, &text);
                const assistant = self.assistantLine(text.items);
                defer self.gpa.free(assistant);
                self.push(assistant);
                self.push("{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"done\"}");
                return;
            }
            self.push("{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"Hello \"},{\"type\":\"text\",\"text\":\"world\"}]}}");
            self.push("{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"Hello world\"}");
            return;
        }
        const method = jsonStringField(root, "method") orelse return;

        switch (proto) {
            .app_server => {
                if (std.mem.eql(u8, method, "initialize")) {
                    self.clearQueued();
                    self.push("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"userAgent\":\"test\"}}");
                } else if (std.mem.eql(u8, method, "thread/start")) {
                    self.push("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"thread\":{\"id\":\"thr_test\"}}}");
                } else if (std.mem.eql(u8, method, "turn/start")) {
                    self.push("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"turn\":{\"id\":\"turn_1\"}}}");
                    if (self.codex_approval) {
                        self.push("{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":\"item/commandExecution/requestApproval\",\"params\":{\"threadId\":\"thr_test\",\"turnId\":\"turn_1\",\"itemId\":\"item_1\"}}");
                    }
                    if (self.codex_tools) {
                        self.push("{\"method\":\"item/started\",\"params\":{\"item\":{\"type\":\"commandExecution\",\"id\":\"item_1\",\"command\":\"ls -la\",\"status\":\"inProgress\"}}}");
                        self.push("{\"method\":\"item/completed\",\"params\":{\"item\":{\"type\":\"commandExecution\",\"id\":\"item_1\",\"command\":\"ls -la\",\"status\":\"completed\",\"aggregatedOutput\":\"secret-output\",\"exitCode\":0}}}");
                    }
                    if (self.tool_name != null) {
                        var text: std.ArrayList(u8) = .empty;
                        defer text.deinit(self.gpa);
                        self.turnText(line, &text);
                        var delta: std.ArrayList(u8) = .empty;
                        defer delta.deinit(self.gpa);
                        delta.appendSlice(self.gpa, "{\"method\":\"item/agentMessage/delta\",\"params\":{\"delta\":") catch {};
                        self.jsonStringFor(&delta, text.items);
                        delta.appendSlice(self.gpa, "}}") catch {};
                        self.push(delta.items);
                    } else {
                        self.push("{\"method\":\"item/agentMessage/delta\",\"params\":{\"delta\":\"Done \"}}");
                        self.push("{\"method\":\"item/agentMessage/delta\",\"params\":{\"delta\":\"in codex\"}}");
                    }
                    self.push("{\"method\":\"turn/completed\",\"params\":{\"turn\":{\"status\":\"completed\"}}}");
                }
            },
            .acp => {
                if (std.mem.eql(u8, method, "initialize")) {
                    self.clearQueued();
                    self.push("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1,\"agentCapabilities\":{}}}");
                } else if (std.mem.eql(u8, method, "session/new")) {
                    self.push("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"sess_1\"}}");
                } else if (std.mem.eql(u8, method, "session/prompt")) {
                    self.push("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"sess_1\",\"toolCall\":{\"toolCallId\":\"tc_1\",\"title\":\"Run shell\"},\"options\":[{\"optionId\":\"opt_yes\",\"kind\":\"allow_once\"},{\"optionId\":\"opt_no\",\"kind\":\"reject_once\"}]}}");
                    if (self.acp_tools) {
                        self.push("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess_1\",\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"tc_1\",\"title\":\"Run shell\",\"kind\":\"execute\",\"rawInput\":{\"command\":\"ls -la\"}}}}");
                        self.push("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess_1\",\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"tc_1\",\"status\":\"completed\",\"content\":{\"type\":\"text\",\"text\":\"secret-output\"}}}}");
                    }
                    if (self.tool_name != null) {
                        var text: std.ArrayList(u8) = .empty;
                        defer text.deinit(self.gpa);
                        self.turnText(line, &text);
                        var chunk: std.ArrayList(u8) = .empty;
                        defer chunk.deinit(self.gpa);
                        chunk.appendSlice(self.gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess_1\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":") catch {};
                        self.jsonStringFor(&chunk, text.items);
                        chunk.appendSlice(self.gpa, "}}}}") catch {};
                        self.push(chunk.items);
                    } else {
                        self.push("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess_1\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"Hi from acp\"}}}}");
                    }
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

fn countWrites(script: *const FakeScript, needle: []const u8) usize {
    var count: usize = 0;
    for (script.writes.items) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) count += 1;
    }
    return count;
}

const StepLog = struct {
    gpa: Allocator,
    items: std.ArrayList([]u8) = .empty,

    fn deinit(self: *StepLog) void {
        for (self.items.items) |item| self.gpa.free(item);
        self.items.deinit(self.gpa);
        self.* = undefined;
    }

    fn on(ctx: ?*anyopaque, id: []const u8, label: []const u8, status: []const u8) void {
        const self: *StepLog = @ptrCast(@alignCast(ctx.?));
        const line = std.fmt.allocPrint(self.gpa, "{s}|{s}|{s}", .{ id, label, status }) catch return;
        self.items.append(self.gpa, line) catch self.gpa.free(line);
    }

    fn has(self: *const StepLog, needle: []const u8) bool {
        for (self.items.items) |item| {
            if (std.mem.eql(u8, item, needle)) return true;
        }
        return false;
    }

    fn containsAnywhere(self: *const StepLog, needle: []const u8) bool {
        for (self.items.items) |item| {
            if (std.mem.indexOf(u8, item, needle) != null) return true;
        }
        return false;
    }
};

const ConfirmLog = struct {
    allow: bool,
    calls: usize = 0,
    last_reason_buf: [128]u8 = undefined,
    last_reason_len: usize = 0,

    fn on(ctx: ?*anyopaque, reason: []const u8) bool {
        const self: *ConfirmLog = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        const n = @min(reason.len, self.last_reason_buf.len);
        @memcpy(self.last_reason_buf[0..n], reason[0..n]);
        self.last_reason_len = n;
        return self.allow;
    }

    fn lastReason(self: *const ConfirmLog) []const u8 {
        return self.last_reason_buf[0..self.last_reason_len];
    }
};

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

test "codex route emits generic steps for CLI tool activity" {
    var fake = FakeScript{ .gpa = testing.allocator, .kind = .codex, .codex_tools = true };
    defer fake.deinit();
    test_transport = fake.transport();
    defer test_transport = null;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    const messages = [_]types.Message{.{ .role = .user, .text = "list files" }};
    var ctx = testContext(arena.allocator(), .codex, &messages, &deltas);
    var log = StepLog{ .gpa = testing.allocator };
    defer log.deinit();
    ctx.on_step = StepLog.on;
    ctx.on_step_ctx = &log;

    const resp = try stream(&ctx);
    try testing.expectEqualStrings("Done in codex", resp.text);
    try testing.expect(log.has("cli_work|Working in the CLI|running"));
    try testing.expect(log.has("cli_step_1|Running a command|running"));
    try testing.expect(log.has("cli_step_1|Running a command|done"));
    try testing.expect(log.has("cli_work|Working in the CLI|done"));
    try testing.expect(!log.containsAnywhere("ls -la"));
    try testing.expect(!log.containsAnywhere("secret-output"));
}

test "opencode acp tool updates emit running and done steps with generic labels" {
    var fake = FakeScript{ .gpa = testing.allocator, .kind = .opencode, .acp_tools = true };
    defer fake.deinit();
    test_transport = fake.transport();
    defer test_transport = null;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    const messages = [_]types.Message{.{ .role = .user, .text = "run it" }};
    var ctx = testContext(arena.allocator(), .opencode, &messages, &deltas);
    var log = StepLog{ .gpa = testing.allocator };
    defer log.deinit();
    ctx.on_step = StepLog.on;
    ctx.on_step_ctx = &log;

    const resp = try stream(&ctx);
    try testing.expectEqualStrings("Hi from acp", resp.text);
    try testing.expect(log.has("cli_work|Working in the CLI|running"));
    try testing.expect(log.has("cli_step_1|Running a command|running"));
    try testing.expect(log.has("cli_step_1|Running a command|done"));
    try testing.expect(log.has("cli_work|Working in the CLI|done"));
    try testing.expect(!log.containsAnywhere("Run shell"));
    try testing.expect(!log.containsAnywhere("secret-output"));
}

test "opencode acp permission requests use confirm and honor allow and deny" {
    for ([_]bool{ true, false }) |allow| {
        var fake = FakeScript{ .gpa = testing.allocator, .kind = .opencode };
        defer fake.deinit();
        test_transport = fake.transport();
        defer test_transport = null;

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var deltas: std.ArrayList(u8) = .empty;
        defer deltas.deinit(testing.allocator);
        const messages = [_]types.Message{.{ .role = .user, .text = "do it" }};
        var ctx = testContext(arena.allocator(), .opencode, &messages, &deltas);
        var confirm_log = ConfirmLog{ .allow = allow };
        ctx.confirm = ConfirmLog.on;
        ctx.confirm_ctx = &confirm_log;

        const resp = try stream(&ctx);
        try testing.expectEqualStrings("Hi from acp", resp.text);
        try testing.expectEqual(@as(usize, 1), confirm_log.calls);
        try testing.expectEqualStrings("Allow the CLI to use \"Run shell\"?", confirm_log.lastReason());
        if (allow) {
            try testing.expect(writeContains(&fake, "\"optionId\":\"opt_yes\""));
        } else {
            try testing.expect(writeContains(&fake, "\"optionId\":\"opt_no\""));
        }
        try testing.expect(writeContains(&fake, "\"outcome\":\"selected\""));
        try testing.expect(!writeContains(&fake, "\"outcome\":\"cancelled\""));
    }
}

test "codex approval requests use confirm and send accept or decline" {
    for ([_]bool{ true, false }) |allow| {
        var fake = FakeScript{ .gpa = testing.allocator, .kind = .codex, .codex_approval = true };
        defer fake.deinit();
        test_transport = fake.transport();
        defer test_transport = null;

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var deltas: std.ArrayList(u8) = .empty;
        defer deltas.deinit(testing.allocator);
        const messages = [_]types.Message{.{ .role = .user, .text = "do it" }};
        var ctx = testContext(arena.allocator(), .codex, &messages, &deltas);
        var confirm_log = ConfirmLog{ .allow = allow };
        ctx.confirm = ConfirmLog.on;
        ctx.confirm_ctx = &confirm_log;

        const resp = try stream(&ctx);
        try testing.expectEqualStrings("Done in codex", resp.text);
        try testing.expectEqual(@as(usize, 1), confirm_log.calls);
        try testing.expectEqualStrings("Allow the CLI to run a command?", confirm_log.lastReason());
        try testing.expect(writeContains(&fake, "\"id\":77"));
        if (allow) {
            try testing.expect(writeContains(&fake, "\"decision\":\"accept\""));
        } else {
            try testing.expect(writeContains(&fake, "\"decision\":\"decline\""));
        }
    }
}

test "opencode acp route reuses one child and session across turns" {
    var fake = FakeScript{ .gpa = testing.allocator, .kind = .opencode };
    defer fake.deinit();
    test_transport = fake.transport();
    defer test_transport = null;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    const messages = [_]types.Message{.{ .role = .user, .text = "turn one" }};
    var ctx = testContext(arena.allocator(), .opencode, &messages, &deltas);
    var cache = Cache.init(testing.io);
    defer cache.deinit();
    ctx.cli_cache = @ptrCast(&cache);

    const first = try stream(&ctx);
    try testing.expectEqualStrings("Hi from acp", first.text);
    const second = try stream(&ctx);
    try testing.expectEqualStrings("Hi from acp", second.text);
    try testing.expectEqual(@as(usize, 1), countWrites(&fake, "\"method\":\"initialize\""));
    try testing.expectEqual(@as(usize, 1), countWrites(&fake, "\"method\":\"session/new\""));
    try testing.expectEqual(@as(usize, 2), countWrites(&fake, "\"method\":\"session/prompt\""));
    try testing.expectEqual(@as(usize, 2), countWrites(&fake, "\"sessionId\":\"sess_1\""));
}

test "codex route reuses one child and thread across turns" {
    var fake = FakeScript{ .gpa = testing.allocator, .kind = .codex };
    defer fake.deinit();
    test_transport = fake.transport();
    defer test_transport = null;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    const messages = [_]types.Message{.{ .role = .user, .text = "turn one" }};
    var ctx = testContext(arena.allocator(), .codex, &messages, &deltas);
    var cache = Cache.init(testing.io);
    defer cache.deinit();
    ctx.cli_cache = @ptrCast(&cache);

    const first = try stream(&ctx);
    try testing.expectEqualStrings("Done in codex", first.text);
    const second = try stream(&ctx);
    try testing.expectEqualStrings("Done in codex", second.text);
    try testing.expectEqual(@as(usize, 1), countWrites(&fake, "\"method\":\"initialize\""));
    try testing.expectEqual(@as(usize, 1), countWrites(&fake, "\"method\":\"thread/start\""));
    try testing.expectEqual(@as(usize, 2), countWrites(&fake, "\"method\":\"turn/start\""));
    try testing.expectEqual(@as(usize, 2), countWrites(&fake, "\"threadId\":\"thr_test\""));
}

// --- structured Mac tool round-trip tests -----------------------------------

test "MAC_TOOL parser accepts complete requests and rejects malformed lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ok = parseMacToolLine(a, "MAC_TOOL {\"id\":\"t1\",\"name\":\"screen_read\",\"arguments\":{\"app\":\"Notes\"}}");
    try testing.expect(ok != null);
    try testing.expectEqualStrings("t1", ok.?.id);
    try testing.expectEqualStrings("screen_read", ok.?.name);
    try testing.expectEqualStrings("{\"app\":\"Notes\"}", ok.?.arguments);

    // Provider prefixes map onto the engine catalog action id.
    const aliased = parseMacToolLine(a, "MAC_TOOL {\"id\":\"t2\",\"name\":\"functions.ui_press\",\"arguments\":{\"target\":\"#3\"}}");
    try testing.expectEqualStrings("ui_press", aliased.?.name);
    const prefixed = parseMacToolLine(a, "MAC_TOOL {\"id\":\"t3\",\"name\":\"mac__shell_run\",\"arguments\":{\"command\":\"ls\"}}");
    try testing.expectEqualStrings("shell_run", prefixed.?.name);

    // Missing/negative cases are ordinary text, never a tool call.
    try testing.expect(parseMacToolLine(a, "MAC_TOOL {\"id\":\"t4\",\"name\":\"screen_read\"}") == null);
    try testing.expect(parseMacToolLine(a, "MAC_TOOL {\"id\":\"t5\",\"name\":\"screen_read\",\"arguments\":[]}") == null);
    try testing.expect(parseMacToolLine(a, "MAC_TOOL {\"name\":\"screen_read\",\"arguments\":{}}") == null);
    try testing.expect(parseMacToolLine(a, "MAC_TOOL {\"id\":\"\",\"name\":\"screen_read\",\"arguments\":{}}") == null);
    try testing.expect(parseMacToolLine(a, "MAC_TOOL {\"id\":\"t6\",\"name\":\"screen_read\",\"arguments\":{") == null);
    try testing.expect(parseMacToolLine(a, "MAC_TOOL not json") == null);
    try testing.expect(parseMacToolLine(a, "Progress: MAC_TOOL {\"id\":\"t7\",\"name\":\"screen_read\",\"arguments\":{}}") == null);
    try testing.expect(parseMacToolLine(a, "MAC_TOOL_RESULT {\"id\":\"t1\",\"ok\":true}") == null);
    try testing.expect(parseMacToolLine(a, "MAC_TOOLX {\"id\":\"t8\",\"name\":\"screen_read\",\"arguments\":{}}") == null);

    // Unknown but well-formed names pass through so the session can return
    // unknown_tool to the CLI instead of silently dropping the call.
    const unknown = parseMacToolLine(a, "MAC_TOOL {\"id\":\"t9\",\"name\":\"not_a_tool\",\"arguments\":{}}");
    try testing.expectEqualStrings("not_a_tool", unknown.?.name);
    try testing.expectEqualStrings("{}", unknown.?.arguments);
    try testing.expectEqualStrings("screen_read", mapToolName("mac.screen_read"));
    try testing.expectEqualStrings("screen_read", mapToolName("screen_read"));
}

test "cli prompt carries the catalog and prior tool results only in full mode" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const messages = [_]types.Message{
        .{ .role = .user, .text = "open Notes" },
        .{ .role = .assistant, .text = "reading", .tool_calls = &.{.{ .id = "mt1", .name = "screen_read", .arguments = "{}" }} },
        .{ .role = .tool, .tool_call_id = "mt1", .tool_name = "screen_read", .text = "Screen: Notes", .is_error = false },
    };
    const full = try cliPrompt(a, &messages, .full);
    try testing.expect(std.mem.indexOf(u8, full, "MAC_TOOL {\"id\":\"t1\",\"name\":\"screen_read\",\"arguments\":{}}") != null);
    try testing.expect(std.mem.indexOf(u8, full, "- screen_read:") != null);
    try testing.expect(std.mem.indexOf(u8, full, "MAC_TOOL_RESULT {\"id\":\"mt1\",\"ok\":true,\"result\":\"Screen: Notes\"}") != null);
    try testing.expect(std.mem.indexOf(u8, full, "Assistant: reading\nMAC_TOOL {\"id\":\"mt1\",\"name\":\"screen_read\",\"arguments\":{}}") != null);

    const limited = try cliPrompt(a, &messages, .text_only);
    try testing.expect(std.mem.indexOf(u8, limited, "not available") != null);
    try testing.expect(std.mem.indexOf(u8, limited, "Tools:\n") == null);
    try testing.expect(std.mem.indexOf(u8, limited, "- screen_read:") == null);
    try testing.expect(std.mem.indexOf(u8, limited, "available on this route") != null);
    try testing.expect(std.mem.indexOf(u8, limited, "MAC_TOOL_RESULT") != null);

    // Oversized tool results are bounded.
    var big: [30000]u8 = undefined;
    @memset(&big, 'x');
    const long_msgs = [_]types.Message{
        .{ .role = .tool, .tool_call_id = "m", .tool_name = "screen_read", .text = &big },
    };
    const bounded = try cliPrompt(a, &long_msgs, .full);
    const empty_base = try cliPrompt(a, &.{}, .full);
    try testing.expect(bounded.len < empty_base.len + max_tool_result_chars + 500);
}

fn cliTestConfig(kind: types.ProviderKind) types.Config {
    return .{ .kind = kind };
}

fn testContextWith(
    arena: Allocator,
    config: types.Config,
    messages: []const types.Message,
    deltas: *std.ArrayList(u8),
    cancel_flag: ?*bool,
) types.Context {
    const Cancel = struct {
        fn f(ctx: ?*anyopaque) bool {
            const flag: *bool = @ptrCast(@alignCast(ctx.?));
            return flag.*;
        }
    };
    return .{
        .alloc = arena,
        .io = testing.io,
        .client = undefined,
        .config = config,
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
        .should_cancel = if (cancel_flag != null) Cancel.f else struct {
            fn f(_: ?*anyopaque) bool {
                return false;
            }
        }.f,
        .cancel_ctx = cancel_flag,
        .scratch = testing.allocator,
    };
}

test "cli argv builds defaults, model override and generic route overrides" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const codex_argv = try argvFor(a, cliTestConfig(.codex));
    try testing.expectEqual(@as(usize, 2), codex_argv.len);
    try testing.expectEqualStrings("codex", codex_argv[0]);
    try testing.expectEqualStrings("app-server", codex_argv[1]);

    const claude_argv = try argvFor(a, cliTestConfig(.claude));
    try testing.expectEqualStrings("claude", claude_argv[0]);
    try testing.expectEqualStrings("-p", claude_argv[1]);
    try testing.expectEqualStrings("stream-json", claude_argv[3]);

    const opencode = try argvFor(a, cliTestConfig(.opencode));
    try testing.expectEqualStrings("opencode", opencode[0]);
    try testing.expectEqualStrings("acp", opencode[1]);

    const generic = try argvFor(a, .{ .kind = .cursor, .cli_command = "/opt/tools/cursor-agent", .cli_protocol = "acp", .model = "m" });
    try testing.expectEqual(@as(usize, 2), generic.len);
    try testing.expectEqualStrings("/opt/tools/cursor-agent", generic[0]);
    try testing.expectEqualStrings("acp", generic[1]);

    const with_model = try argvFor(a, .{ .kind = .claude, .model = "sonnet" });
    try testing.expectEqualStrings("--model", with_model[with_model.len - 2]);
    try testing.expectEqualStrings("sonnet", with_model[with_model.len - 1]);

    // Validation rejects unsafe commands and unknown protocol overrides.
    try validateConfig(cliTestConfig(.codex));
    try validateConfig(.{ .kind = .kiro, .cli_command = "my-cli", .cli_protocol = "stream-json" });
    try testing.expectError(error.BadConfig, validateConfig(.{ .kind = .codex, .cli_command = "codex --flag" }));
    try testing.expectError(error.BadConfig, validateConfig(.{ .kind = .codex, .cli_command = "bad\ncmd" }));
    try testing.expectError(error.BadConfig, validateConfig(.{ .kind = .codex, .cli_protocol = "bogus" }));
}

fn runRoundTrip(kind: types.ProviderKind) !void {
    var fake = FakeScript{ .gpa = testing.allocator, .kind = kind, .tool_name = "screen_read", .tool_arguments = "{\"app\":\"Notes\"}" };
    defer fake.deinit();
    test_transport = fake.transport();
    defer test_transport = null;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    const messages = [_]types.Message{.{ .role = .user, .text = "look at the screen" }};
    const ctx1 = testContextWith(arena.allocator(), cliTestConfig(kind), &messages, &deltas, null);
    const first = try stream(&ctx1);
    try testing.expectEqual(@as(usize, 1), first.tool_calls.len);
    try testing.expectEqualStrings("mt1", first.tool_calls[0].id);
    try testing.expectEqualStrings("screen_read", first.tool_calls[0].name);
    try testing.expectEqualStrings("{\"app\":\"Notes\"}", first.tool_calls[0].arguments);
    // The sentinel line itself is never shown as reply text.
    try testing.expect(std.mem.indexOf(u8, first.text, "MAC_TOOL") == null);

    // Continue in the same Mac turn with the structured tool result.
    var continuation = std.ArrayList(types.Message).empty;
    defer continuation.deinit(testing.allocator);
    try continuation.append(testing.allocator, messages[0]);
    try continuation.append(testing.allocator, .{ .role = .assistant, .text = first.text, .tool_calls = first.tool_calls });
    try continuation.append(testing.allocator, .{
        .role = .tool,
        .tool_call_id = "mt1",
        .tool_name = "screen_read",
        .text = "Screen: Notes — Draft",
    });
    const ctx2 = testContextWith(arena.allocator(), cliTestConfig(kind), continuation.items, &deltas, null);
    const second = try stream(&ctx2);
    try testing.expectEqual(@as(usize, 0), second.tool_calls.len);
    try testing.expectEqualStrings("After tool result", second.text);
    try testing.expect(writeContains(&fake, "MAC_TOOL_RESULT"));
    try testing.expect(writeContains(&fake, "Screen: Notes"));
}

test "codex, claude and opencode complete a Mac tool round trip in one turn" {
    try runRoundTrip(.codex);
    try runRoundTrip(.claude);
    try runRoundTrip(.opencode);
}

test "a Mac tool request closes the warm child so tool results resume cleanly" {
    var fake = FakeScript{ .gpa = testing.allocator, .kind = .codex, .tool_name = "screen_read" };
    defer fake.deinit();
    test_transport = fake.transport();
    defer test_transport = null;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    var cache = Cache.init(testing.io);
    defer cache.deinit();

    const messages = [_]types.Message{.{ .role = .user, .text = "look" }};
    var ctx = testContextWith(arena.allocator(), cliTestConfig(.codex), &messages, &deltas, null);
    ctx.cli_cache = @ptrCast(&cache);
    const first = try stream(&ctx);
    try testing.expectEqual(@as(usize, 1), first.tool_calls.len);
    try testing.expect(cache.conn == null);

    const continuation = [_]types.Message{
        messages[0],
        .{ .role = .assistant, .tool_calls = first.tool_calls },
        .{ .role = .tool, .tool_call_id = "mt1", .tool_name = "screen_read", .text = "Screen: Notes" },
    };
    var ctx2 = testContextWith(arena.allocator(), cliTestConfig(.codex), &continuation, &deltas, null);
    ctx2.cli_cache = @ptrCast(&cache);
    const second = try stream(&ctx2);
    try testing.expectEqualStrings("After tool result", second.text);
    // A fresh handshake was required for the resumed turn.
    try testing.expectEqual(@as(usize, 2), countWrites(&fake, "\"method\":\"initialize\""));
}

test "progress and malformed sentinel text never execute a Mac tool" {
    // Progress steps plus a malformed MAC_TOOL line in the same reply.
    var fake = FakeScript{ .gpa = testing.allocator, .kind = .codex, .codex_tools = true };
    defer fake.deinit();
    // Append a malformed sentinel delta by scripting a text reply.
    const messages = [_]types.Message{.{ .role = .user, .text = "look" }};
    test_transport = fake.transport();
    defer test_transport = null;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    const ctx = testContextWith(arena.allocator(), cliTestConfig(.codex), &messages, &deltas, null);
    const resp = try stream(&ctx);
    // codex_tools only produces native tool progress items, no Mac tool call.
    try testing.expectEqual(@as(usize, 0), resp.tool_calls.len);
    try testing.expectEqualStrings("Done in codex", resp.text);

    // A malformed MAC_TOOL line from a claude-style stream stays text.
    var arena2 = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena2.deinit();
    var parser = Collector.init(&ctx, .full, &deltas);
    defer parser.deinit();
    try parser.feed("MAC_TOOL {\"id\":\"x\",\"name\":\"screen_read\"}\n");
    try parser.finish();
    try testing.expect(!parser.hasCalls());
    try testing.expectEqual(@as(usize, 0), parser.calls.items.len);
    try testing.expect(std.mem.indexOf(u8, parser.text.items, "MAC_TOOL") != null);
}

test "generic CLI profiles are text-only and never delegate Mac tools" {
    const cases = [_]types.ProviderKind{ .cursor, .kiro };
    for (cases) |kind| {
        var fake = FakeScript{ .gpa = testing.allocator, .kind = kind, .tool_name = "screen_read" };
        defer fake.deinit();
        test_transport = fake.transport();
        defer test_transport = null;

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var deltas: std.ArrayList(u8) = .empty;
        defer deltas.deinit(testing.allocator);
        const messages = [_]types.Message{.{ .role = .user, .text = "hi" }};
        const ctx = testContextWith(arena.allocator(), cliTestConfig(kind), &messages, &deltas, null);
        const resp = try stream(&ctx);
        try testing.expectEqual(@as(usize, 0), resp.tool_calls.len);
        // The sentinel appears only as ordinary text on a text-only route.
        try testing.expect(writeContains(&fake, "not available on this route"));
        try testing.expect(std.mem.indexOf(u8, resp.text, "MAC_TOOL") != null);
    }
}

test "cli cancellation stops before reading and child exit maps to provider error" {
    var fake = FakeScript{ .gpa = testing.allocator, .kind = .codex };
    defer fake.deinit();
    test_transport = fake.transport();
    defer test_transport = null;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    const messages = [_]types.Message{.{ .role = .user, .text = "hi" }};

    // Cancellation before any read returns Cancelled.
    var cancelled = true;
    const ctx_cancel = testContextWith(arena.allocator(), cliTestConfig(.claude), &messages, &deltas, &cancelled);
    try testing.expectError(error.Cancelled, stream(&ctx_cancel));

    // Child exits immediately without writing protocol lines.
    var silent_fake = FakeScript{ .gpa = testing.allocator, .kind = .codex, .silent = true };
    defer silent_fake.deinit();
    test_transport = silent_fake.transport();
    const ctx_exit = testContextWith(arena.allocator(), cliTestConfig(.codex), &messages, &deltas, null);
    try testing.expectError(error.ProviderError, stream(&ctx_exit));
}

test "cli_command and cli_protocol overrides reach the fake child" {
    var fake = FakeScript{ .gpa = testing.allocator, .kind = .cursor, .protocol_override = .acp };
    defer fake.deinit();
    test_transport = fake.transport();
    defer test_transport = null;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    const messages = [_]types.Message{.{ .role = .user, .text = "hi" }};
    const config = types.Config{ .kind = .cursor, .cli_protocol = "acp", .cli_command = "cursor-agent" };
    const ctx = testContextWith(arena.allocator(), config, &messages, &deltas, null);
    const resp = try stream(&ctx);
    try testing.expectEqualStrings("Hi from acp", resp.text);
    try testing.expect(writeContains(&fake, "\"method\":\"initialize\""));
}
