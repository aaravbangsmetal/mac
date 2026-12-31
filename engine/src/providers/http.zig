//! HTTPS JSON POST with a streamed line-by-line response body, built on
//! std.http.Client. Remote endpoints must be HTTPS; loopback may be HTTP.
//!
//! The request runs on an Io task while the caller enforces bounded timeouts
//! (connect, first response, idle between lines, whole turn) and cancellation.
//! A timeout or Stop cancels the task, which interrupts blocked socket reads.
//! Failures are classified structurally so the routing wrapper can retry only
//! safe, uncommitted attempts. Connections are kept alive for pooled reuse.

const std = @import("std");
const types = @import("types.zig");
const cli_routes = @import("cli_routes");
const routing = cli_routes.routing;

/// Returns true when `base_url` is something the engine may send requests to:
/// empty (provider default), https:// anywhere, or http:// on loopback.
pub fn validateBaseUrl(base_url: []const u8) bool {
    if (base_url.len == 0) return true;
    for (base_url) |c| {
        if (c <= 0x20 or c == 0x7f) return false;
    }
    const uri = std.Uri.parse(base_url) catch return false;
    if (uri.host == null) return false;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return true;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
        var host_buf: [256]u8 = undefined;
        const host = uriHost(uri, &host_buf) orelse return false;
        return isLoopbackHost(host);
    }
    return false;
}

fn uriHost(uri: std.Uri, buf: []u8) ?[]const u8 {
    const host = uri.host orelse return null;
    return switch (host) {
        .raw => |raw| raw,
        .percent_encoded => host.toRaw(buf) catch null,
    };
}

pub fn isLoopbackHost(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (std.mem.eql(u8, host, "127.0.0.1")) return true;
    if (std.mem.eql(u8, host, "::1")) return true;
    if (std.mem.eql(u8, host, "[::1]")) return true;
    return false;
}

/// Checks the route-specific configuration rules before any request is made.
/// The mock route never needs a key, model or URL; CLI routes need neither.
pub fn validateConfig(config: types.Config) types.Error!void {
    if (config.kind == .mock or config.kind.isCli()) return;
    if (!validateBaseUrl(config.base_url)) return error.BadConfig;
    if (config.api_key.len == 0) return error.MissingKey;
    for (config.api_key) |c| {
        if (c == '\r' or c == '\n' or c == 0) return error.BadConfig;
    }
    if (std.mem.trim(u8, config.model, " \t\r\n").len == 0) return error.BadConfig;
}

/// Maps a classified failure onto the engine's protocol error codes.
pub fn errorForFailure(kind: types.FailureKind) types.Error {
    return switch (kind) {
        .invalid_config => error.BadConfig,
        .auth_required, .bad_key => error.MissingKey,
        .rate_limited, .server_error, .unsupported, .unavailable, .malformed, .context_overflow => error.ProviderError,
        .timeout => error.Timeout,
        .network => error.Unreachable,
        .cancelled => error.Cancelled,
    };
}

fn recordFailure(ctx: *const types.Context, failure: types.Failure) void {
    if (ctx.failure_out) |slot| slot.* = failure;
}

/// True when an error body looks like a context/token limit rejection.
fn snippetMentionsContext(snippet: []const u8) bool {
    const needles = [_][]const u8{
        "context_length",
        "context length",
        "context window",
        "maximum context",
        "too many tokens",
        "token limit",
        "prompt is too long",
    };
    for (needles) |needle| {
        if (containsIgnoreCase(snippet, needle)) return true;
    }
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Classifies a non-success HTTP status into a structural failure.
pub fn classifyHttpFailure(status: u16, retry_after_ms: ?u32, snippet: []const u8) types.Failure {
    if (status == 400) return .{
        .kind = if (snippetMentionsContext(snippet)) .context_overflow else .invalid_config,
    };
    if (status == 401 or status == 403) return .{ .kind = .auth_required };
    if (status == 404 or status == 405 or status == 501) return .{ .kind = .unsupported };
    if (status == 408 or status == 504) return .{ .kind = .timeout };
    if (status == 429) return .{ .kind = .rate_limited, .retry_after_ms = retry_after_ms };
    if (status == 500 or status == 502 or status == 503) return .{ .kind = .unavailable, .retry_after_ms = retry_after_ms };
    if (status == 529) return .{ .kind = .rate_limited, .retry_after_ms = retry_after_ms };
    if (status > 400 and status < 500) return .{ .kind = .invalid_config };
    return .{ .kind = .server_error, .retry_after_ms = retry_after_ms };
}

fn retryAfterFromHead(head: std.http.Client.Response.Head) ?u32 {
    var it = head.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "retry-after")) {
            return routing.parseRetryAfter(header.value);
        }
    }
    return null;
}

fn mapTransportError(err: anyerror) types.FailureKind {
    if (err == error.Canceled) return .cancelled;
    if (err == error.Timeout) return .timeout;
    if (err == error.OutOfMemory) return .malformed;
    return .network;
}

const Phase = enum(u8) { connecting, sent, streaming };

const Monitor = struct {
    io: std.Io,
    start_ms: i64,
    phase: std.atomic.Value(u8) = .init(@backingInt(Phase.connecting)),
    last_line_ms: std.atomic.Value(i64),
    body_sent: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),

    fn init(io: std.Io) Monitor {
        const now = nowMs(io);
        return .{
            .io = io,
            .start_ms = now,
            .last_line_ms = .init(now),
        };
    }

    fn setPhase(self: *Monitor, phase: Phase) void {
        self.phase.store(@backingInt(phase), .release);
    }

    fn phaseNow(self: *Monitor) Phase {
        return @fromBackingInt(@intCast(self.phase.load(.acquire)));
    }

    fn markActivity(self: *Monitor) void {
        self.last_line_ms.store(nowMs(self.io), .release);
    }
};

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds, std.time.ns_per_ms));
}

const NetworkState = struct {
    ctx: *const types.Context,
    url: []const u8,
    headers: []const std.http.Header,
    body: []const u8,
    sink: types.Sink,
};

const RawCall = struct {
    state: *anyopaque,
    run: *const fn (state: *anyopaque, monitor: *Monitor, failure: *types.Failure) types.Error!void,
};

const WorkerArgs = struct {
    call: RawCall,
    monitor: *Monitor,
    failure: *types.Failure,
};

fn workerEntry(args: *WorkerArgs) types.Error!void {
    defer args.monitor.done.store(true, .release);
    return args.call.run(args.call.state, args.monitor, args.failure);
}

/// Sends `body` to `url` and passes each response line (without the trailing
/// newline or CR) to `sink.on_line`. Uses the context's timeouts and
/// cancellation callback. Failure classification is written to
/// `ctx.failure_out` when provided.
pub fn postJsonStream(
    ctx: *const types.Context,
    url: []const u8,
    headers: []const std.http.Header,
    body: []const u8,
    sink: types.Sink,
) types.Error!void {
    var state = NetworkState{
        .ctx = ctx,
        .url = url,
        .headers = headers,
        .body = body,
        .sink = sink,
    };
    return postWithRaw(ctx, .{ .state = @ptrCast(&state), .run = networkRun });
}

/// Runs `call` with the context's timeout/cancellation budget. Exposed so
/// tests can script a stalled or disconnecting transport without sockets.
pub fn postWithRaw(ctx: *const types.Context, call: RawCall) types.Error!void {
    if (ctx.should_cancel(ctx.cancel_ctx)) {
        recordFailure(ctx, .{ .kind = .cancelled });
        return error.Cancelled;
    }
    var monitor = Monitor.init(ctx.io);
    var failure: types.Failure = .{};
    var args = WorkerArgs{ .call = call, .monitor = &monitor, .failure = &failure };
    var future = ctx.io.async(workerEntry, .{&args});

    const t = ctx.timeouts;
    while (!monitor.done.load(.acquire)) {
        if (ctx.should_cancel(ctx.cancel_ctx)) {
            _ = future.cancel(ctx.io) catch {};
            recordFailure(ctx, .{ .kind = .cancelled });
            return error.Cancelled;
        }
        const now = nowMs(ctx.io);
        const elapsed = now - monitor.start_ms;
        const phase = monitor.phaseNow();
        var timed_out = false;
        if (elapsed >= t.whole_turn_ms) {
            timed_out = true;
        } else if (phase == .connecting and elapsed >= t.connect_ms) {
            timed_out = true;
        } else if (phase == .sent and elapsed >= t.first_response_ms) {
            timed_out = true;
        } else if (phase == .streaming and now - monitor.last_line_ms.load(.acquire) >= t.idle_ms) {
            timed_out = true;
        }
        if (timed_out) {
            _ = future.cancel(ctx.io) catch {};
            recordFailure(ctx, .{
                .kind = .timeout,
                .possible_write = monitor.body_sent.load(.acquire),
            });
            return error.Timeout;
        }
        std.Io.sleep(ctx.io, .fromMilliseconds(10), .awake) catch {};
    }
    const result = future.await(ctx.io);
    if (result) |_| {
        return;
    } else |err| {
        if (err == error.Cancelled and failure.kind == .malformed) failure.kind = .cancelled;
        recordFailure(ctx, failure);
        return err;
    }
}

fn transportFailure(err: anyerror, monitor: *Monitor, failure: *types.Failure, sent: bool) types.Error {
    const kind = mapTransportError(err);
    failure.* = .{
        .kind = kind,
        .possible_write = sent and monitor.body_sent.load(.acquire),
    };
    return switch (kind) {
        .cancelled => error.Cancelled,
        .timeout => error.Timeout,
        .network => error.Unreachable,
        else => error.ProviderError,
    };
}

fn networkRun(raw: *anyopaque, monitor: *Monitor, failure: *types.Failure) types.Error!void {
    const n: *NetworkState = @ptrCast(@alignCast(raw));
    const ctx = n.ctx;
    if (ctx.should_cancel(ctx.cancel_ctx)) {
        failure.* = .{ .kind = .cancelled };
        return error.Cancelled;
    }
    const uri = std.Uri.parse(n.url) catch {
        failure.* = .{ .kind = .invalid_config };
        return error.BadConfig;
    };

    // Connecting and sending happen before any streamed line; keep_alive lets
    // the client pool reuse compatible connections between calls.
    var req = ctx.client.request(.POST, uri, .{
        .redirect_behavior = .not_allowed,
        .keep_alive = true,
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = n.headers,
    }) catch |err| {
        return transportFailure(err, monitor, failure, false);
    };
    defer req.deinit();

    req.transfer_encoding = .{ .content_length = n.body.len };
    var body_buf: [4096]u8 = undefined;
    var bw = req.sendBodyUnflushed(&body_buf) catch |err| {
        return transportFailure(err, monitor, failure, false);
    };
    bw.writer.writeAll(n.body) catch |err| {
        return transportFailure(err, monitor, failure, true);
    };
    bw.end() catch |err| {
        return transportFailure(err, monitor, failure, true);
    };
    req.connection.?.flush() catch |err| {
        return transportFailure(err, monitor, failure, true);
    };
    monitor.body_sent.store(true, .release);
    monitor.setPhase(.sent);

    if (ctx.should_cancel(ctx.cancel_ctx)) {
        failure.* = .{ .kind = .cancelled };
        return error.Cancelled;
    }

    var redirect_buf: [0]u8 = .{};
    var resp = req.receiveHead(&redirect_buf) catch |err| {
        return transportFailure(err, monitor, failure, true);
    };
    if (resp.head.status.class() != .success) {
        const retry_after = retryAfterFromHead(resp.head);
        var snippet_buf: [4096]u8 = undefined;
        var snippet: []const u8 = "";
        if (resp.head.content_encoding == .identity) {
            var transfer_buf: [64]u8 = undefined;
            const reader = resp.reader(&transfer_buf);
            const got = reader.readSliceShort(&snippet_buf) catch 0;
            snippet = snippet_buf[0..got];
        }
        const status_code = @backingInt(resp.head.status);
        failure.* = classifyHttpFailure(status_code, retry_after, snippet);
        return errorForFailure(failure.kind);
    }
    if (resp.head.content_encoding != .identity) {
        failure.* = .{ .kind = .unsupported };
        return error.ProviderError;
    }

    monitor.setPhase(.streaming);
    monitor.markActivity();

    var transfer_buf: [64]u8 = undefined;
    const reader = resp.reader(&transfer_buf);
    while (true) {
        if (ctx.should_cancel(ctx.cancel_ctx)) {
            failure.* = .{ .kind = .cancelled };
            return error.Cancelled;
        }
        const raw_line = reader.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                failure.* = .{ .kind = .malformed };
                return error.ProviderError;
            },
            error.ReadFailed => {
                if (resp.bodyErr()) |body_err| {
                    if (body_err == error.Canceled) {
                        failure.* = .{ .kind = .cancelled };
                        return error.Cancelled;
                    }
                }
                // A dropped connection after the request was written is not
                // resent; callers reconcile rather than risk a second write.
                return transportFailure(error.ConnectionResetByPeer, monitor, failure, true);
            },
        } orelse break;
        monitor.markActivity();
        const line = if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r') raw_line[0 .. raw_line.len - 1] else raw_line;
        try n.sink.on_line(n.sink.ctx, line);
    }
    if (ctx.should_cancel(ctx.cancel_ctx)) {
        failure.* = .{ .kind = .cancelled };
        return error.Cancelled;
    }
}

test "base url validation allows https and loopback http only" {
    try std.testing.expect(validateBaseUrl(""));
    try std.testing.expect(validateBaseUrl("https://api.openai.com/v1"));
    try std.testing.expect(validateBaseUrl("https://example.test:8443/v1"));
    try std.testing.expect(validateBaseUrl("http://127.0.0.1:11434/v1"));
    try std.testing.expect(validateBaseUrl("http://localhost:1234/v1"));
    try std.testing.expect(validateBaseUrl("http://[::1]:8080/v1"));
    try std.testing.expect(validateBaseUrl("http://LOCALHOST:1234"));

    try std.testing.expect(!validateBaseUrl("http://api.openai.com/v1"));
    try std.testing.expect(!validateBaseUrl("http://192.168.1.10:8000/v1"));
    try std.testing.expect(!validateBaseUrl("ftp://example.com"));
    try std.testing.expect(!validateBaseUrl("api.openai.com/v1"));
    try std.testing.expect(!validateBaseUrl("https://"));
    try std.testing.expect(!validateBaseUrl("https://example.com/v1\r\nX: y"));
}

test "config validation enforces key, model and url per route" {
    const base: types.Config = .{ .kind = .openai };
    try std.testing.expectError(error.MissingKey, validateConfig(base));
    try std.testing.expectError(error.MissingKey, validateConfig(.{ .kind = .anthropic, .model = "m" }));
    try std.testing.expectError(error.MissingKey, validateConfig(.{ .kind = .gemini, .model = "m" }));
    try std.testing.expectError(error.MissingKey, validateConfig(.{ .kind = .grok, .model = "m" }));
    try std.testing.expectError(error.BadConfig, validateConfig(.{ .kind = .openai, .api_key = "k", .model = "  " }));
    try std.testing.expectError(error.BadConfig, validateConfig(.{ .kind = .openai, .api_key = "k", .model = "m", .base_url = "http://remote.example/v1" }));
    try std.testing.expectError(error.BadConfig, validateConfig(.{ .kind = .openai, .api_key = "k\r\nx", .model = "m" }));
    try validateConfig(.{ .kind = .openai, .api_key = "k", .model = "m" });
    try validateConfig(.{ .kind = .openai, .api_key = "k", .model = "m", .base_url = "http://127.0.0.1:1234/v1" });
    try validateConfig(.{ .kind = .gemini, .api_key = "k", .model = "gemini-2.5-flash" });
    try validateConfig(.{ .kind = .grok, .api_key = "k", .model = "grok-4" });
    try validateConfig(.{ .kind = .mock });
    // CLI routes need no key, model or URL.
    try validateConfig(.{ .kind = .codex });
    try validateConfig(.{ .kind = .cursor });
}

test "http status classification separates auth, config, throttle and outage" {
    try std.testing.expectEqual(types.FailureKind.auth_required, classifyHttpFailure(401, null, "").kind);
    try std.testing.expectEqual(types.FailureKind.auth_required, classifyHttpFailure(403, null, "").kind);
    const limited = classifyHttpFailure(429, 2500, "");
    try std.testing.expectEqual(types.FailureKind.rate_limited, limited.kind);
    try std.testing.expectEqual(@as(?u32, 2500), limited.retry_after_ms);
    try std.testing.expectEqual(types.FailureKind.unavailable, classifyHttpFailure(503, null, "").kind);
    try std.testing.expectEqual(types.FailureKind.rate_limited, classifyHttpFailure(529, null, "").kind);
    try std.testing.expectEqual(types.FailureKind.unsupported, classifyHttpFailure(404, null, "").kind);
    try std.testing.expectEqual(types.FailureKind.timeout, classifyHttpFailure(504, null, "").kind);
    try std.testing.expectEqual(types.FailureKind.invalid_config, classifyHttpFailure(400, null, "bad request").kind);
    try std.testing.expectEqual(types.FailureKind.context_overflow, classifyHttpFailure(400, null, "{\"error\":\"context_length_exceeded\"}").kind);

    try std.testing.expectEqual(error.BadConfig, errorForFailure(.invalid_config));
    try std.testing.expectEqual(error.MissingKey, errorForFailure(.auth_required));
    try std.testing.expectEqual(error.ProviderError, errorForFailure(.unsupported));
    try std.testing.expectEqual(error.ProviderError, errorForFailure(.unavailable));
    try std.testing.expectEqual(error.Timeout, errorForFailure(.timeout));
    try std.testing.expectEqual(error.Unreachable, errorForFailure(.network));
    try std.testing.expectEqual(error.Cancelled, errorForFailure(.cancelled));
}

const TestCtx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    should_cancel: bool = false,
    failure: types.Failure = .{},
    timeouts: types.Timeouts = .{},

    fn context(self: *TestCtx) types.Context {
        return .{
            .alloc = self.gpa,
            .io = self.io,
            .client = undefined,
            .config = .{ .kind = .mock },
            .system_prompt = "",
            .messages = &.{},
            .tools_json = "[]",
            .on_delta = struct {
                fn f(_: ?*anyopaque, _: []const u8) void {}
            }.f,
            .on_delta_ctx = null,
            .should_cancel = struct {
                fn f(ctx: ?*anyopaque) bool {
                    const c: *TestCtx = @ptrCast(@alignCast(ctx.?));
                    return c.should_cancel;
                }
            }.f,
            .cancel_ctx = self,
            .scratch = self.gpa,
            .failure_out = &self.failure,
            .timeouts = self.timeouts,
        };
    }
};

const StuckState = struct {
    io: std.Io,
    started: std.atomic.Value(bool) = .init(false),
};

fn stuckRaw(raw: *anyopaque, monitor: *Monitor, failure: *types.Failure) types.Error!void {
    const s: *StuckState = @ptrCast(@alignCast(raw));
    monitor.body_sent.store(true, .release);
    monitor.setPhase(.sent);
    s.started.store(true, .release);
    std.Io.sleep(s.io, .fromSeconds(30), .awake) catch {
        failure.* = .{ .kind = .cancelled };
        return error.Cancelled;
    };
    return;
}

test "stalled response is cancelled at the timeout bound" {
    var ctx_state = TestCtx{ .gpa = std.testing.allocator, .io = std.testing.io, .timeouts = .{
        .connect_ms = 5000,
        .first_response_ms = 40,
        .idle_ms = 40,
        .whole_turn_ms = 2000,
    } };
    const ctx = ctx_state.context();
    var state = StuckState{ .io = ctx.io };
    const started = nowMs(ctx.io);
    try std.testing.expectError(error.Timeout, postWithRaw(&ctx, .{ .state = @ptrCast(&state), .run = stuckRaw }));
    const elapsed = nowMs(ctx.io) - started;
    try std.testing.expect(elapsed < 1500);
    try std.testing.expect(state.started.load(.acquire));
    try std.testing.expectEqual(types.FailureKind.timeout, ctx_state.failure.kind);
    try std.testing.expect(ctx_state.failure.possible_write);
}

test "cancellation stops a stalled request promptly" {
    var ctx_state = TestCtx{ .gpa = std.testing.allocator, .io = std.testing.io, .timeouts = .{
        .connect_ms = 5000,
        .first_response_ms = 5000,
        .idle_ms = 5000,
        .whole_turn_ms = 10_000,
    } };
    const ctx = ctx_state.context();
    var state = StuckState{ .io = ctx.io };
    const CancelState = struct {
        flag: std.atomic.Value(bool) = .init(false),
        fn check(raw: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return self.flag.load(.acquire);
        }
    };
    var cancel = CancelState{};
    var ctx2 = ctx;
    ctx2.should_cancel = CancelState.check;
    ctx2.cancel_ctx = &cancel;
    // Flip cancellation from a timer task so the poll loop observes it.
    const Timer = struct {
        io: std.Io,
        flag: *std.atomic.Value(bool),
        fn run(self: *@This()) void {
            std.Io.sleep(self.io, .fromMilliseconds(30), .awake) catch {};
            self.flag.store(true, .release);
        }
    };
    var timer = Timer{ .io = ctx.io, .flag = &cancel.flag };
    var fut = ctx.io.async(Timer.run, .{&timer});
    const started = nowMs(ctx.io);
    try std.testing.expectError(error.Cancelled, postWithRaw(&ctx2, .{ .state = @ptrCast(&state), .run = stuckRaw }));
    _ = fut.await(ctx.io);
    try std.testing.expect(nowMs(ctx.io) - started < 1500);
    try std.testing.expectEqual(types.FailureKind.cancelled, ctx_state.failure.kind);
}

test "worker error classification is preserved" {
    const Failing = struct {
        fn run(_: *anyopaque, monitor: *Monitor, failure: *types.Failure) types.Error!void {
            monitor.body_sent.store(true, .release);
            failure.* = .{ .kind = .network, .possible_write = true };
            return error.Unreachable;
        }
    };
    var dummy: u8 = 0;
    var ctx_state = TestCtx{ .gpa = std.testing.allocator, .io = std.testing.io, .timeouts = .{
        .connect_ms = 5000,
        .first_response_ms = 5000,
        .idle_ms = 5000,
        .whole_turn_ms = 5000,
    } };
    const ctx = ctx_state.context();
    try std.testing.expectError(error.Unreachable, postWithRaw(&ctx, .{ .state = @ptrCast(&dummy), .run = Failing.run }));
    try std.testing.expectEqual(types.FailureKind.network, ctx_state.failure.kind);
    try std.testing.expect(ctx_state.failure.possible_write);
}
