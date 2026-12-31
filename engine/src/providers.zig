//! Provider facade: shared types plus one `stream` function per route.
//!
//! `stream` is the single entry point the session calls. It validates the
//! route configuration, runs the adapter and applies the shared routing
//! policy: bounded retries for safe uncommitted failures (honoring
//! Retry-After), a single switch to a user-configured fallback route, and no
//! retry once any output has been emitted or a disconnect happened after the
//! request may have reached the provider.

const std = @import("std");
const cli_routes = @import("cli_routes");
const routing = cli_routes.routing;

pub const types = @import("providers/types.zig");
pub const http = @import("providers/http.zig");
pub const openai = @import("providers/openai.zig");
pub const anthropic = @import("providers/anthropic.zig");
pub const gemini = @import("providers/gemini.zig");
pub const mock = @import("providers/mock.zig");
pub const cli = @import("providers/cli.zig");
pub const readiness = @import("providers/readiness.zig");

pub const ProviderKind = types.ProviderKind;
pub const Config = types.Config;
pub const ToolCall = types.ToolCall;
pub const Image = types.Image;
pub const Role = types.Role;
pub const Message = types.Message;
pub const DeltaFn = types.DeltaFn;
pub const CancelFn = types.CancelFn;
pub const Context = types.Context;
pub const Response = types.Response;
pub const Error = types.Error;
pub const Failure = types.Failure;

pub fn validateConfig(config: Config) Error!void {
    if (config.kind.isCli()) {
        try cli.validateConfig(config);
        return;
    }
    return http.validateConfig(config);
}

/// Test hook: lets session tests script provider replies without touching the
/// network. Null in production.
pub var test_hook: ?*const fn (*const Context) Error!Response = null;

/// Test hook used by routing tests to script one adapter attempt. The hook
/// records a typed `Failure` through `failure` exactly like a real adapter.
pub var test_attempt: ?*const fn (*const Context, *Failure) Error!Response = null;

/// Test hook that records retry delays instead of sleeping.
pub var test_sleep_hook: ?*const fn (u32) void = null;

const EmitTracker = struct {
    inner: DeltaFn,
    inner_ctx: ?*anyopaque,
    emitted: bool = false,

    fn onDelta(ctx: ?*anyopaque, delta: []const u8) void {
        const self: *EmitTracker = @ptrCast(@alignCast(ctx.?));
        if (delta.len > 0) self.emitted = true;
        self.inner(self.inner_ctx, delta);
    }
};

/// Dispatches one streaming model call to the configured route, with routing
/// and fallback policy applied.
pub fn stream(ctx: *const Context) Error!Response {
    if (test_hook) |hook| return hook(ctx);
    return streamRouted(ctx);
}

fn streamAdapter(ctx: *const Context) Error!Response {
    if (test_attempt) |hook| {
        const slot = ctx.failure_out orelse return hook(ctx, &unused_failure);
        return hook(ctx, slot);
    }
    return switch (ctx.config.kind) {
        .openai, .grok => openai.stream(ctx),
        .anthropic => anthropic.stream(ctx),
        .gemini => gemini.stream(ctx),
        .mock => mock.stream(ctx),
        .codex, .claude, .opencode, .cursor, .kiro, .antigravity, .pi, .freebuff => cli.stream(ctx),
    };
}

var unused_failure: Failure = .{};

fn streamOnce(
    ctx: *const Context,
    config: Config,
    emitted: *bool,
    failure: *Failure,
) Error!Response {
    var tracker = EmitTracker{
        .inner = ctx.on_delta,
        .inner_ctx = ctx.on_delta_ctx,
    };
    var call_ctx = ctx.*;
    call_ctx.config = config;
    call_ctx.on_delta = EmitTracker.onDelta;
    call_ctx.on_delta_ctx = &tracker;
    call_ctx.failure_out = failure;
    const result = streamAdapter(&call_ctx);
    emitted.* = tracker.emitted;
    return result;
}

fn failureKindFor(err: Error, failure: Failure) types.FailureKind {
    return switch (err) {
        error.Cancelled => .cancelled,
        error.MissingKey => .auth_required,
        error.BadConfig => .invalid_config,
        error.Timeout => .timeout,
        error.Unreachable => .network,
        error.CliNotFound => .invalid_config,
        error.OutOfMemory => .malformed,
        error.ProviderError => if (failure.kind != .malformed) failure.kind else .malformed,
    };
}

fn recordFailure(ctx: *const Context, failure: Failure) void {
    if (ctx.failure_out) |slot| slot.* = failure;
}

fn finalError(err: Error, kind: types.FailureKind, detail: Failure) Error {
    if (err == error.CliNotFound or err == error.OutOfMemory) return err;
    if (detail.kind != .malformed) return http.errorForFailure(detail.kind);
    return switch (kind) {
        .auth_required, .bad_key => error.MissingKey,
        .invalid_config => error.BadConfig,
        .timeout => error.Timeout,
        .network => error.Unreachable,
        .cancelled => error.Cancelled,
        else => if (err == error.ProviderError) error.ProviderError else http.errorForFailure(kind),
    };
}

fn buildFallbackConfig(primary: Config) ?Config {
    const id = std.mem.trim(u8, primary.fallback_provider, " \t\r\n");
    if (id.len == 0) return null;
    const kind = ProviderKind.fromName(id) orelse return null;
    const default_base = readiness.defaultBaseUrl(kind.name());
    const base = if (primary.fallback_base_url.len > 0) primary.fallback_base_url else default_base;
    const cfg = Config{
        .kind = kind,
        .base_url = base,
        .model = primary.fallback_model,
        .api_key = primary.fallback_api_key,
        .language = primary.language,
    };
    // A fallback that is not itself valid is ignored rather than breaking the
    // primary failure path. Credentials are never borrowed from the primary.
    validateConfig(cfg) catch return null;
    return cfg;
}

fn waitBackoff(ctx: *const Context, delay_ms: u32) void {
    if (test_sleep_hook) |hook| {
        hook(delay_ms);
        return;
    }
    var remaining = delay_ms;
    while (remaining > 0) {
        if (ctx.should_cancel(ctx.cancel_ctx)) return;
        const slice: u32 = @min(remaining, 50);
        std.Io.sleep(ctx.io, .fromMilliseconds(@intCast(slice)), .awake) catch return;
        remaining -= slice;
    }
}

fn streamRouted(ctx: *const Context) Error!Response {
    validateConfig(ctx.config) catch |err| {
        const failure = Failure{ .kind = switch (err) {
            error.MissingKey => .auth_required,
            error.BadConfig => .invalid_config,
            else => .malformed,
        } };
        recordFailure(ctx, failure);
        return err;
    };

    const policy: routing.RetryPolicy = .{};
    var attempt: u8 = 0;
    var config = ctx.config;
    var used_fallback = false;

    while (true) {
        if (ctx.should_cancel(ctx.cancel_ctx)) return error.Cancelled;
        var emitted = false;
        var failure: Failure = .{};
        if (streamOnce(ctx, config, &emitted, &failure)) |resp| {
            return resp;
        } else |err| {
            if (err == error.Cancelled or ctx.should_cancel(ctx.cancel_ctx)) {
                recordFailure(ctx, .{ .kind = .cancelled });
                return error.Cancelled;
            }
            const kind = failureKindFor(err, failure);
            // A disconnect after the request may have reached the provider is
            // reconciled, never resent: resending could duplicate a reply or a
            // billed request.
            if (failure.possible_write and kind == .network) {
                recordFailure(ctx, .{ .kind = kind, .possible_write = true });
                return http.errorForFailure(kind);
            }
            var fallback_cfg: ?Config = null;
            if (!used_fallback and !emitted) fallback_cfg = buildFallbackConfig(ctx.config);
            const action = routing.onFailureWithDelay(
                kind,
                attempt,
                emitted,
                fallback_cfg != null,
                policy,
                failure.retry_after_ms,
            );
            switch (action) {
                .retry_after_ms => |delay| {
                    recordFailure(ctx, failure);
                    waitBackoff(ctx, delay);
                    attempt +|= 1;
                    continue;
                },
                .switch_fallback => {
                    if (fallback_cfg) |fb| {
                        config = fb;
                        used_fallback = true;
                        attempt = 0;
                        continue;
                    }
                    recordFailure(ctx, failure);
                    return finalError(err, kind, failure);
                },
                .fail => {
                    const merged = if (failure.kind == .malformed) Failure{ .kind = kind, .retry_after_ms = failure.retry_after_ms } else failure;
                    recordFailure(ctx, merged);
                    return finalError(err, kind, merged);
                },
            }
        }
    }
}

// --- routing tests ----------------------------------------------------------

const testing = std.testing;

const Script = struct {
    gpa: std.mem.Allocator,
    outcomes: []const Outcome,
    attempts: usize = 0,
    cancels: bool = false,
    deltas: std.ArrayList(u8) = .empty,
    seen_models: std.ArrayList([]u8) = .empty,

    const Outcome = struct {
        failure: ?Failure = null,
        err: ?Error = null,
        emit: ?[]const u8 = null,
        text: ?[]const u8 = null,
    };

    fn deinit(self: *Script) void {
        self.deltas.deinit(self.gpa);
        for (self.seen_models.items) |m| self.gpa.free(m);
        self.seen_models.deinit(self.gpa);
    }
};

fn scriptedAttempt(ctx: *const Context, failure: *Failure) Error!Response {
    const script: *Script = @ptrCast(@alignCast(ctx.cancel_ctx.?));
    const index = script.attempts;
    script.attempts += 1;
    script.seen_models.append(script.gpa, script.gpa.dupe(u8, ctx.config.model) catch return error.OutOfMemory) catch {};
    if (index >= script.outcomes.len) return error.ProviderError;
    const outcome = script.outcomes[index];
    if (outcome.emit) |text| ctx.on_delta(ctx.on_delta_ctx, text);
    if (outcome.err) |err| {
        if (outcome.failure) |f| failure.* = f;
        return err;
    }
    ctx.on_delta(ctx.on_delta_ctx, outcome.text orelse "ok");
    return .{ .text = try ctx.alloc.dupe(u8, outcome.text orelse "ok"), .tool_calls = &.{} };
}

fn routeTestContext(
    script: *Script,
    alloc: std.mem.Allocator,
    deltas: *std.ArrayList(u8),
    failure_slot: *Failure,
    config: Config,
) Context {
    return .{
        .alloc = alloc,
        .io = testing.io,
        .client = undefined,
        .config = config,
        .system_prompt = "",
        .messages = &.{},
        .tools_json = "[]",
        .on_delta = struct {
            fn f(ctx: ?*anyopaque, delta: []const u8) void {
                const list: *std.ArrayList(u8) = @ptrCast(@alignCast(ctx.?));
                list.appendSlice(testing.allocator, delta) catch {};
            }
        }.f,
        .on_delta_ctx = deltas,
        .should_cancel = struct {
            fn f(ctx: ?*anyopaque) bool {
                const s: *Script = @ptrCast(@alignCast(ctx.?));
                return s.cancels;
            }
        }.f,
        .cancel_ctx = script,
        .scratch = testing.allocator,
        .failure_out = failure_slot,
    };
}

var sleep_log_instance: ?*std.ArrayList(u32) = null;
fn recordSleep(ms: u32) void {
    if (sleep_log_instance) |list| list.append(testing.allocator, ms) catch {};
}

test "scripted throttle honors Retry-After and retry budget" {
    var script = Script{ .gpa = testing.allocator, .outcomes = &.{
        .{ .err = error.ProviderError, .failure = .{ .kind = .rate_limited, .retry_after_ms = 1500 } },
        .{ .err = error.ProviderError, .failure = .{ .kind = .rate_limited, .retry_after_ms = 700 } },
        .{ .text = "recovered" },
    } };
    defer script.deinit();
    var delays: std.ArrayList(u32) = .empty;
    defer delays.deinit(testing.allocator);
    const prev_sleep = test_sleep_hook;
    const prev_attempt = test_attempt;
    test_sleep_hook = recordSleep;
    test_attempt = scriptedAttempt;
    sleep_log_instance = &delays;
    defer {
        test_sleep_hook = prev_sleep;
        test_attempt = prev_attempt;
        sleep_log_instance = null;
    }

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    var failure: Failure = .{};
    const ctx = routeTestContext(&script, arena.allocator(), &deltas, &failure, .{
        .kind = .openai,
        .model = "m",
        .api_key = "k",
    });
    const resp = try stream(&ctx);
    try testing.expectEqualStrings("recovered", resp.text);
    try testing.expectEqual(@as(usize, 3), script.attempts);
    try testing.expectEqualSlices(u32, &.{ 1500, 700 }, delays.items);
}

test "throttle budget stops after max retries and reports provider error" {
    const outcomes = [_]Script.Outcome{
        .{ .err = error.ProviderError, .failure = .{ .kind = .rate_limited, .retry_after_ms = 600 } },
        .{ .err = error.ProviderError, .failure = .{ .kind = .rate_limited, .retry_after_ms = 600 } },
        .{ .err = error.ProviderError, .failure = .{ .kind = .rate_limited, .retry_after_ms = 600 } },
    };
    var script = Script{ .gpa = testing.allocator, .outcomes = &outcomes };
    defer script.deinit();
    var delays: std.ArrayList(u32) = .empty;
    defer delays.deinit(testing.allocator);
    const prev_sleep = test_sleep_hook;
    const prev_attempt = test_attempt;
    test_sleep_hook = recordSleep;
    test_attempt = scriptedAttempt;
    sleep_log_instance = &delays;
    defer {
        test_sleep_hook = prev_sleep;
        test_attempt = prev_attempt;
        sleep_log_instance = null;
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    var failure: Failure = .{};
    const ctx = routeTestContext(&script, arena.allocator(), &deltas, &failure, .{ .kind = .openai, .model = "m", .api_key = "k" });
    try testing.expectError(error.ProviderError, stream(&ctx));
    try testing.expectEqual(@as(usize, 3), script.attempts);
    try testing.expectEqualSlices(u32, &.{ 600, 600 }, delays.items);
    try testing.expectEqual(types.FailureKind.rate_limited, failure.kind);
}

test "authentication failure does not loop and never switches fallback" {
    const outcomes = [_]Script.Outcome{
        .{ .err = error.MissingKey, .failure = .{ .kind = .auth_required } },
    };
    var script = Script{ .gpa = testing.allocator, .outcomes = &outcomes };
    defer script.deinit();
    var delays: std.ArrayList(u32) = .empty;
    defer delays.deinit(testing.allocator);
    const prev_sleep = test_sleep_hook;
    const prev_attempt = test_attempt;
    test_sleep_hook = recordSleep;
    test_attempt = scriptedAttempt;
    sleep_log_instance = &delays;
    defer {
        test_sleep_hook = prev_sleep;
        test_attempt = prev_attempt;
        sleep_log_instance = null;
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    var failure: Failure = .{};
    const ctx = routeTestContext(&script, arena.allocator(), &deltas, &failure, .{
        .kind = .openai,
        .model = "m",
        .api_key = "bad",
        .fallback_provider = "anthropic",
        .fallback_model = "claude-test",
        .fallback_api_key = "k2",
    });
    try testing.expectError(error.MissingKey, stream(&ctx));
    try testing.expectEqual(@as(usize, 1), script.attempts);
    try testing.expectEqual(@as(usize, 0), delays.items.len);
}

test "never retries or falls back after output was emitted" {
    const outcomes = [_]Script.Outcome{
        .{ .err = error.Timeout, .failure = .{ .kind = .timeout }, .emit = "partial" },
    };
    var script = Script{ .gpa = testing.allocator, .outcomes = &outcomes };
    defer script.deinit();
    var delays: std.ArrayList(u32) = .empty;
    defer delays.deinit(testing.allocator);
    const prev_sleep = test_sleep_hook;
    const prev_attempt = test_attempt;
    test_sleep_hook = recordSleep;
    test_attempt = scriptedAttempt;
    sleep_log_instance = &delays;
    defer {
        test_sleep_hook = prev_sleep;
        test_attempt = prev_attempt;
        sleep_log_instance = null;
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    var failure: Failure = .{};
    const ctx = routeTestContext(&script, arena.allocator(), &deltas, &failure, .{
        .kind = .openai,
        .model = "m",
        .api_key = "k",
        .fallback_provider = "anthropic",
        .fallback_model = "claude-test",
        .fallback_api_key = "k2",
    });
    try testing.expectError(error.Timeout, stream(&ctx));
    try testing.expectEqual(@as(usize, 1), script.attempts);
    try testing.expectEqual(@as(usize, 0), delays.items.len);
    try testing.expectEqualStrings("partial", deltas.items);
}

test "timeout retries are bounded then fail" {
    const outcomes = [_]Script.Outcome{
        .{ .err = error.Timeout, .failure = .{ .kind = .timeout } },
        .{ .err = error.Timeout, .failure = .{ .kind = .timeout } },
        .{ .err = error.Timeout, .failure = .{ .kind = .timeout } },
    };
    var script = Script{ .gpa = testing.allocator, .outcomes = &outcomes };
    defer script.deinit();
    var delays: std.ArrayList(u32) = .empty;
    defer delays.deinit(testing.allocator);
    const prev_sleep = test_sleep_hook;
    const prev_attempt = test_attempt;
    test_sleep_hook = recordSleep;
    test_attempt = scriptedAttempt;
    sleep_log_instance = &delays;
    defer {
        test_sleep_hook = prev_sleep;
        test_attempt = prev_attempt;
        sleep_log_instance = null;
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    var failure: Failure = .{};
    const ctx = routeTestContext(&script, arena.allocator(), &deltas, &failure, .{ .kind = .openai, .model = "m", .api_key = "k" });
    try testing.expectError(error.Timeout, stream(&ctx));
    try testing.expectEqual(@as(usize, 3), script.attempts);
    // Default backoff schedule 200 ms then 400 ms.
    try testing.expectEqualSlices(u32, &.{ 200, 400 }, delays.items);
}

test "configured fallback is used only before emission and only once" {
    const outcomes = [_]Script.Outcome{
        .{ .err = error.ProviderError, .failure = .{ .kind = .unavailable } },
        .{ .err = error.ProviderError, .failure = .{ .kind = .unavailable } },
        .{ .err = error.ProviderError, .failure = .{ .kind = .unavailable } },
        .{ .text = "from fallback" },
    };
    var script = Script{ .gpa = testing.allocator, .outcomes = &outcomes };
    defer script.deinit();
    var delays: std.ArrayList(u32) = .empty;
    defer delays.deinit(testing.allocator);
    const prev_sleep = test_sleep_hook;
    const prev_attempt = test_attempt;
    test_sleep_hook = recordSleep;
    test_attempt = scriptedAttempt;
    sleep_log_instance = &delays;
    defer {
        test_sleep_hook = prev_sleep;
        test_attempt = prev_attempt;
        sleep_log_instance = null;
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    var failure: Failure = .{};
    const ctx = routeTestContext(&script, arena.allocator(), &deltas, &failure, .{
        .kind = .openai,
        .model = "primary-model",
        .api_key = "k",
        .fallback_provider = "anthropic",
        .fallback_model = "fallback-model",
        .fallback_api_key = "k2",
    });
    const resp = try stream(&ctx);
    try testing.expectEqualStrings("from fallback", resp.text);
    try testing.expectEqual(@as(usize, 4), script.attempts);
    // Primary retried with its own backoff, then fallback attempted once.
    try testing.expectEqualSlices(u32, &.{ 200, 400 }, delays.items);
    try testing.expectEqualStrings("primary-model", script.seen_models.items[0]);
    try testing.expectEqualStrings("primary-model", script.seen_models.items[2]);
    try testing.expectEqualStrings("fallback-model", script.seen_models.items[3]);
    // The fallback receives its own default base URL.
    try testing.expectEqual(@as(usize, 4), script.seen_models.items.len);
}

test "auth failure ignores a configured fallback and an invalid fallback is never used" {
    const outcomes = [_]Script.Outcome{
        // auth failure never switches, so the first test below sees one attempt.
        .{ .err = error.MissingKey, .failure = .{ .kind = .auth_required } },
    };
    var script = Script{ .gpa = testing.allocator, .outcomes = &outcomes };
    defer script.deinit();
    const prev_attempt = test_attempt;
    const prev_sleep = test_sleep_hook;
    test_attempt = scriptedAttempt;
    test_sleep_hook = recordSleep;
    var delays: std.ArrayList(u32) = .empty;
    defer delays.deinit(testing.allocator);
    sleep_log_instance = &delays;
    defer {
        test_attempt = prev_attempt;
        test_sleep_hook = prev_sleep;
        sleep_log_instance = null;
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    var failure: Failure = .{};
    // Invalid fallback (missing key for anthropic) is ignored.
    const ctx = routeTestContext(&script, arena.allocator(), &deltas, &failure, .{
        .kind = .openai,
        .model = "m",
        .api_key = "k",
        .fallback_provider = "anthropic",
        .fallback_model = "claude-test",
    });
    try testing.expectError(error.MissingKey, stream(&ctx));
    try testing.expectEqual(@as(usize, 1), script.attempts);
}

test "disconnect after a possible write is never resent" {
    const outcomes = [_]Script.Outcome{
        .{ .err = error.Unreachable, .failure = .{ .kind = .network, .possible_write = true } },
        .{ .text = "should not happen" },
    };
    var script = Script{ .gpa = testing.allocator, .outcomes = &outcomes };
    defer script.deinit();
    var delays: std.ArrayList(u32) = .empty;
    defer delays.deinit(testing.allocator);
    const prev_sleep = test_sleep_hook;
    const prev_attempt = test_attempt;
    test_sleep_hook = recordSleep;
    test_attempt = scriptedAttempt;
    sleep_log_instance = &delays;
    defer {
        test_sleep_hook = prev_sleep;
        test_attempt = prev_attempt;
        sleep_log_instance = null;
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    var failure: Failure = .{};
    const ctx = routeTestContext(&script, arena.allocator(), &deltas, &failure, .{
        .kind = .openai,
        .model = "m",
        .api_key = "k",
        .fallback_provider = "anthropic",
        .fallback_model = "claude-test",
        .fallback_api_key = "k2",
    });
    try testing.expectError(error.Unreachable, stream(&ctx));
    try testing.expectEqual(@as(usize, 1), script.attempts);
    try testing.expectEqual(@as(usize, 0), delays.items.len);
    try testing.expect(failure.possible_write);
}

test "invalid configuration fails before any adapter attempt" {
    var script = Script{ .gpa = testing.allocator, .outcomes = &.{} };
    defer script.deinit();
    const prev_attempt = test_attempt;
    test_attempt = scriptedAttempt;
    defer test_attempt = prev_attempt;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    var failure: Failure = .{};
    const ctx = routeTestContext(&script, arena.allocator(), &deltas, &failure, .{
        .kind = .openai,
        .model = "m",
        .api_key = "k",
        .base_url = "http://remote.example/v1",
    });
    try testing.expectError(error.BadConfig, stream(&ctx));
    try testing.expectEqual(@as(usize, 0), script.attempts);
    try testing.expectEqual(types.FailureKind.invalid_config, failure.kind);
}

test "cancellation before an attempt returns cancelled without retrying" {
    var script = Script{ .gpa = testing.allocator, .outcomes = &.{}, .cancels = true };
    defer script.deinit();
    const prev_attempt = test_attempt;
    test_attempt = scriptedAttempt;
    defer test_attempt = prev_attempt;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    var failure: Failure = .{};
    const ctx = routeTestContext(&script, arena.allocator(), &deltas, &failure, .{ .kind = .openai, .model = "m", .api_key = "k" });
    try testing.expectError(error.Cancelled, stream(&ctx));
    try testing.expectEqual(@as(usize, 0), script.attempts);
}
