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

    fn close(self: *Connection) void {
        const gpa = self.gpa;
        self.transport.close(self.transport.ctx);
        if (self.thread_id) |thread_id| gpa.free(thread_id);
        if (self.session_id) |session_id| gpa.free(session_id);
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

fn openConnection(ctx: *const types.Context, kind: types.ProviderKind, epoch: u64) types.Error!*Connection {
    var transport: Transport = undefined;
    if (test_transport) |t| {
        transport = t;
    } else {
        const proc = ProcessTransport.start(ctx, kind) catch |err| return err;
        transport = proc.transport();
    }
    const conn = ctx.scratch.create(Connection) catch {
        transport.close(transport.ctx);
        return error.OutOfMemory;
    };
    conn.* = .{ .gpa = ctx.scratch, .kind = kind, .epoch = epoch, .transport = transport };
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
        const msg = codex.encodeThreadStart(arena.allocator(), thread_req) catch return error.OutOfMemory;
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
            .text_delta => |delta| try appendDelta(ctx, text, delta),
            .turn_done => return finishResponse(ctx, text),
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
) types.Error!types.Response {
    const gpa = ctx.scratch;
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
                .text => |t| try appendDelta(ctx, text, t),
                .tool_use => |call| tracker.toolStarted(call.id, call.kind),
                .tool_result => |res| tracker.toolFinished(res.id, res.ok),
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
            .agent_text => |t| try appendDelta(ctx, text, t),
            .permission_request => |req| try handleAcpPermission(ctx, link, req.id, req.title, req.allow_option_id, req.reject_option_id, la),
            .tool_call => |call| tracker.toolStarted(call.id, call.kind),
            .tool_call_update => |update| tracker.toolStatus(update.id, update.status),
            .done => |reason| {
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
    switch (kind) {
        .codex, .claude, .opencode => {},
        else => return error.BadConfig,
    }

    var prompt_arena = std.heap.ArenaAllocator.init(ctx.scratch);
    defer prompt_arena.deinit();
    const prompt = promptText(prompt_arena.allocator(), ctx.messages) catch return error.OutOfMemory;
    if (prompt.len == 0) return error.ProviderError;

    const cache: ?*Cache = if (ctx.cli_cache) |p| @ptrCast(@alignCast(p)) else null;
    const reusable = kind == .codex or kind == .opencode;
    var cache_owned = false;
    var conn: *Connection = undefined;
    if (cache) |c| {
        if (reusable and c.claim()) {
            cache_owned = true;
            const epoch = c.epoch.load(.acquire);
            if (c.detachForOwner()) |old| {
                if (old.kind == kind and old.epoch == epoch and !c.closed.load(.acquire)) {
                    conn = old;
                } else {
                    old.close();
                    conn = openConnection(ctx, kind, epoch) catch |err| {
                        c.busy.store(false, .release);
                        return err;
                    };
                }
            } else {
                conn = openConnection(ctx, kind, epoch) catch |err| {
                    c.busy.store(false, .release);
                    return err;
                };
            }
            c.install(conn);
        } else {
            conn = openConnection(ctx, kind, 0) catch |err| return err;
        }
    } else {
        conn = openConnection(ctx, kind, 0) catch |err| return err;
    }

    var tracker = StepTracker.init(ctx);
    defer tracker.deinit();
    tracker.work("running");

    var link = Conn.init(conn.transport, ctx);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(ctx.scratch);
    const result = switch (kind) {
        .codex => runCodex(ctx, conn, &link, &tracker, prompt, &text),
        .claude => runClaude(ctx, &link, &tracker, prompt, &text),
        .opencode => runOpencode(ctx, conn, &link, &tracker, prompt, &text),
        else => error.BadConfig,
    };
    if (result) |resp| {
        tracker.work("done");
        if (cache) |c| {
            if (cache_owned) c.release(conn, true) else conn.close();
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
                    if (self.codex_approval) {
                        self.push("{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":\"item/commandExecution/requestApproval\",\"params\":{\"threadId\":\"thr_test\",\"turnId\":\"turn_1\",\"itemId\":\"item_1\"}}");
                    }
                    if (self.codex_tools) {
                        self.push("{\"method\":\"item/started\",\"params\":{\"item\":{\"type\":\"commandExecution\",\"id\":\"item_1\",\"command\":\"ls -la\",\"status\":\"inProgress\"}}}");
                        self.push("{\"method\":\"item/completed\",\"params\":{\"item\":{\"type\":\"commandExecution\",\"id\":\"item_1\",\"command\":\"ls -la\",\"status\":\"completed\",\"aggregatedOutput\":\"secret-output\",\"exitCode\":0}}}");
                    }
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
                    self.push("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"sess_1\",\"toolCall\":{\"toolCallId\":\"tc_1\",\"title\":\"Run shell\"},\"options\":[{\"optionId\":\"opt_yes\",\"kind\":\"allow_once\"},{\"optionId\":\"opt_no\",\"kind\":\"reject_once\"}]}}");
                    if (self.acp_tools) {
                        self.push("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess_1\",\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"tc_1\",\"title\":\"Run shell\",\"kind\":\"execute\",\"rawInput\":{\"command\":\"ls -la\"}}}}");
                        self.push("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess_1\",\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"tc_1\",\"status\":\"completed\",\"content\":{\"type\":\"text\",\"text\":\"secret-output\"}}}}");
                    }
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
