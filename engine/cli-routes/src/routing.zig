//! Pure routing, retry and fallback policy for CLI-provider routes.
//!
//! The caller owns the loop: it runs a request, classifies the failure into a
//! `FailureKind`, and calls `onFailure` with the number of retries already
//! made (`attempt`, starting at 0), whether any output was already emitted to
//! the app, and whether another route is configured. The returned `Action`
//! says whether to wait and retry, switch to the fallback route once, or stop
//! with a stable protocol error code.

const std = @import("std");

pub const Effort = enum { low, medium, high };

pub const RequestKind = enum {
    /// Direct reactions such as "open Notes": latency matters most.
    quick_action,
    /// Normal multi-step work.
    standard,
    /// Planning-heavy requests that benefit from the strongest model.
    complex_plan,
};

pub const FailureKind = enum {
    rate_limited,
    server_error,
    timeout,
    bad_key,
    context_overflow,
    network,
    cancelled,
    malformed,
    /// Local configuration is invalid (bad URL, bad arguments, malformed body).
    invalid_config,
    /// The service rejected the credential or the account is not signed in.
    auth_required,
    /// The route or endpoint does not offer the requested feature.
    unsupported,
    /// The service is reachable but temporarily unavailable (5xx / overloaded).
    unavailable,
};

pub const Action = union(enum) {
    /// Wait this long, then retry the same route.
    retry_after_ms: u32,
    /// Move to the configured fallback route (at most once per request; the
    /// caller must not call `onFailure` again with `fallback_available = true`
    /// for the same request).
    switch_fallback,
    /// Stop and surface this protocol error code.
    fail: []const u8,
};

pub const RetryPolicy = struct {
    /// Number of retries allowed after the initial attempt (0 disables retry).
    max_retries: u8 = 2,
    /// Delay before retry 0 and retry 1. Later retries (when `max_retries`
    /// is raised above 2) reuse the last entry.
    backoff_ms: [2]u32 = .{ 200, 400 },
    /// Upper bound applied to a server-supplied Retry-After delay so a
    /// hostile or mistaken header cannot stall a turn indefinitely.
    max_retry_after_ms: u32 = 30_000,
};

/// Token budget for a single turn before escalating to the smarter model.
pub const turn_token_budget: usize = 12_000;

/// Failed tool calls in one turn at which the standard route escalates.
pub const failed_tools_threshold: u8 = 2;

/// Map a failure onto the engine's protocol notice codes
/// (`missing_key`, `provider_error`, `timeout`, `unreachable`, `cancelled`;
/// `context_overflow` is a route-level code the caller may surface as
/// `provider_error` with its own message).
pub fn failureCode(kind: FailureKind) []const u8 {
    return switch (kind) {
        .rate_limited, .server_error, .malformed => "provider_error",
        .timeout => "timeout",
        .bad_key, .auth_required => "missing_key",
        .context_overflow => "context_overflow",
        .network => "unreachable",
        .cancelled => "cancelled",
        .invalid_config => "bad_config",
        .unsupported, .unavailable => "provider_error",
    };
}

/// Parses a Retry-After header value expressed in whole seconds (`120`).
/// HTTP-date values and junk return null; the caller keeps its own backoff.
/// The result is in milliseconds and is clamped to 24 hours so it fits u32.
pub fn parseRetryAfter(value: []const u8) ?u32 {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 9) return null;
    var seconds: u64 = 0;
    for (trimmed) |c| {
        if (c < '0' or c > '9') return null;
        seconds = seconds * 10 + (c - '0');
    }
    const ms = std.math.mul(u64, seconds, 1000) catch return 24 * 60 * 60 * 1000;
    return @intCast(@min(ms, 24 * 60 * 60 * 1000));
}

/// Decides what to do after a failed attempt, honoring a server supplied
/// Retry-After delay when the action is a retry. The delay is clamped to
/// `policy.max_retry_after_ms`.
pub fn onFailureWithDelay(
    kind: FailureKind,
    attempt: u8,
    emitted_any: bool,
    fallback_available: bool,
    policy: RetryPolicy,
    retry_after_ms: ?u32,
) Action {
    const action = onFailure(kind, attempt, emitted_any, fallback_available, policy);
    if (action == .retry_after_ms) {
        if (retry_after_ms) |server_ms| {
            return .{ .retry_after_ms = @min(server_ms, policy.max_retry_after_ms) };
        }
    }
    return action;
}

fn backoffFor(attempt: u8, policy: RetryPolicy) u32 {
    const index: usize = @min(@as(usize, attempt), policy.backoff_ms.len - 1);
    return policy.backoff_ms[index];
}

fn afterRetries(fallback_available: bool, code: []const u8) Action {
    if (fallback_available) return .switch_fallback;
    return .{ .fail = code };
}

/// Decides what to do after a failed attempt.
///
/// Rules:
/// - Once any output has been emitted (`emitted_any`), the request fails: a
///   retry or fallback would duplicate a reply the user has already seen.
/// - `rate_limited` and `server_error` retry with backoff while
///   `attempt < policy.max_retries`, then fall back or fail with
///   `provider_error`.
/// - `timeout` and `network` follow the same retry schedule, then fall back
///   or fail with `timeout` / `unreachable`.
/// - `bad_key` never retries and never switches route: it is a configuration
///   error the user must see (`missing_key`).
/// - `context_overflow` never retries; it switches to the fallback route when
///   one exists, otherwise fails with `context_overflow`.
/// - `cancelled` and `malformed` fail immediately.
pub fn onFailure(
    kind: FailureKind,
    attempt: u8,
    emitted_any: bool,
    fallback_available: bool,
    policy: RetryPolicy,
) Action {
    if (emitted_any) return .{ .fail = failureCode(kind) };

    return switch (kind) {
        .rate_limited, .server_error, .unavailable => blk: {
            if (attempt < policy.max_retries) {
                break :blk .{ .retry_after_ms = backoffFor(attempt, policy) };
            }
            break :blk afterRetries(fallback_available, failureCode(kind));
        },
        .timeout, .network => blk: {
            if (attempt < policy.max_retries) {
                break :blk .{ .retry_after_ms = backoffFor(attempt, policy) };
            }
            break :blk afterRetries(fallback_available, failureCode(kind));
        },
        .bad_key => .{ .fail = "missing_key" },
        .auth_required => .{ .fail = "missing_key" },
        .invalid_config => .{ .fail = "bad_config" },
        .unsupported => .{ .fail = "provider_error" },
        .context_overflow => if (fallback_available)
            .switch_fallback
        else
            .{ .fail = "context_overflow" },
        .cancelled => .{ .fail = "cancelled" },
        .malformed => .{ .fail = "provider_error" },
    };
}

/// Picks the model for the next model call. Empty strings mean "not set" and
/// fall back to the other slot; callers should still validate the result is
/// non-empty before starting a request.
pub fn selectModel(
    kind: RequestKind,
    fast: []const u8,
    smart: []const u8,
    failed_tools_in_turn: u8,
) []const u8 {
    return switch (kind) {
        .quick_action => if (fast.len > 0) fast else smart,
        .complex_plan => if (smart.len > 0) smart else fast,
        .standard => blk: {
            if (failed_tools_in_turn >= failed_tools_threshold and smart.len > 0) break :blk smart;
            if (fast.len > 0) break :blk fast;
            break :blk smart;
        },
    };
}

pub const Route = struct {
    provider: []const u8,
    base_url: []const u8,
    model: []const u8,
    has_key: bool,
};

/// True when a turn should move from the fast model to the smarter one:
/// repeated tool failures, a repeated identical call, or a turn that has
/// outgrown the token budget.
pub fn shouldEscalate(failed_tools: u8, repeated_calls: u8, turn_tokens: usize) bool {
    return failed_tools >= failed_tools_threshold or
        repeated_calls >= 1 or
        turn_tokens > turn_token_budget;
}

/// Reasoning/effort hint suggested for a request kind.
pub fn effortFor(kind: RequestKind) Effort {
    return switch (kind) {
        .quick_action => .low,
        .standard => .medium,
        .complex_plan => .high,
    };
}

test "rate limit and server errors back off then fall back" {
    const policy: RetryPolicy = .{};
    try std.testing.expectEqual(Action{ .retry_after_ms = 200 }, onFailure(.rate_limited, 0, false, false, policy));
    try std.testing.expectEqual(Action{ .retry_after_ms = 400 }, onFailure(.rate_limited, 1, false, false, policy));
    try std.testing.expectEqual(Action{ .fail = "provider_error" }, onFailure(.rate_limited, 2, false, false, policy));
    try std.testing.expectEqual(Action.switch_fallback, onFailure(.rate_limited, 2, false, true, policy));

    try std.testing.expectEqual(Action{ .retry_after_ms = 200 }, onFailure(.server_error, 0, false, true, policy));
    try std.testing.expectEqual(Action{ .retry_after_ms = 400 }, onFailure(.server_error, 1, false, true, policy));
    try std.testing.expectEqual(Action.switch_fallback, onFailure(.server_error, 2, false, true, policy));
    try std.testing.expectEqual(Action{ .fail = "provider_error" }, onFailure(.server_error, 2, false, false, policy));
}

test "timeout and network follow the retry schedule with their own codes" {
    const policy: RetryPolicy = .{};
    try std.testing.expectEqual(Action{ .retry_after_ms = 200 }, onFailure(.timeout, 0, false, false, policy));
    try std.testing.expectEqual(Action{ .retry_after_ms = 400 }, onFailure(.timeout, 1, false, false, policy));
    try std.testing.expectEqual(Action{ .fail = "timeout" }, onFailure(.timeout, 2, false, false, policy));
    try std.testing.expectEqual(Action.switch_fallback, onFailure(.timeout, 2, false, true, policy));

    try std.testing.expectEqual(Action{ .retry_after_ms = 200 }, onFailure(.network, 0, false, false, policy));
    try std.testing.expectEqual(Action{ .retry_after_ms = 400 }, onFailure(.network, 1, false, false, policy));
    try std.testing.expectEqual(Action{ .fail = "unreachable" }, onFailure(.network, 2, false, false, policy));
    try std.testing.expectEqual(Action.switch_fallback, onFailure(.network, 3, false, true, policy));
}

test "backoff clamps to the last entry when max_retries exceeds the schedule" {
    const policy: RetryPolicy = .{ .max_retries = 4, .backoff_ms = .{ 100, 250 } };
    try std.testing.expectEqual(Action{ .retry_after_ms = 100 }, onFailure(.rate_limited, 0, false, false, policy));
    try std.testing.expectEqual(Action{ .retry_after_ms = 250 }, onFailure(.rate_limited, 1, false, false, policy));
    try std.testing.expectEqual(Action{ .retry_after_ms = 250 }, onFailure(.rate_limited, 2, false, false, policy));
    try std.testing.expectEqual(Action{ .retry_after_ms = 250 }, onFailure(.rate_limited, 3, false, false, policy));
    try std.testing.expectEqual(Action{ .fail = "provider_error" }, onFailure(.rate_limited, 4, false, false, policy));
}

test "zero retries goes straight to fallback or failure" {
    const policy: RetryPolicy = .{ .max_retries = 0 };
    try std.testing.expectEqual(Action{ .fail = "provider_error" }, onFailure(.server_error, 0, false, false, policy));
    try std.testing.expectEqual(Action.switch_fallback, onFailure(.server_error, 0, false, true, policy));
    try std.testing.expectEqual(Action{ .fail = "timeout" }, onFailure(.timeout, 0, false, false, policy));
}

test "emitted output is never retried or duplicated" {
    const policy: RetryPolicy = .{};
    const kinds = [_]FailureKind{
        .rate_limited,     .server_error, .timeout,   .bad_key,
        .context_overflow, .network,      .cancelled, .malformed,
    };
    for (kinds) |kind| {
        const action = onFailure(kind, 0, true, true, policy);
        try std.testing.expect(action == .fail);
        try std.testing.expectEqualStrings(failureCode(kind), action.fail);
    }
}

test "bad key never retries and never silently switches route" {
    const policy: RetryPolicy = .{};
    try std.testing.expectEqual(Action{ .fail = "missing_key" }, onFailure(.bad_key, 0, false, false, policy));
    try std.testing.expectEqual(Action{ .fail = "missing_key" }, onFailure(.bad_key, 0, false, true, policy));
    try std.testing.expectEqual(Action{ .fail = "missing_key" }, onFailure(.bad_key, 5, false, true, policy));
}

test "context overflow switches fallback once without retrying" {
    const policy: RetryPolicy = .{};
    try std.testing.expectEqual(Action.switch_fallback, onFailure(.context_overflow, 0, false, true, policy));
    try std.testing.expectEqual(Action{ .fail = "context_overflow" }, onFailure(.context_overflow, 0, false, false, policy));
}

test "cancelled and malformed fail immediately" {
    const policy: RetryPolicy = .{};
    try std.testing.expectEqual(Action{ .fail = "cancelled" }, onFailure(.cancelled, 0, false, true, policy));
    try std.testing.expectEqual(Action{ .fail = "provider_error" }, onFailure(.malformed, 0, false, true, policy));
    try std.testing.expectEqual(Action{ .fail = "provider_error" }, onFailure(.malformed, 0, true, true, policy));
}

test "model selection by request kind and failed tools" {
    try std.testing.expectEqualStrings("fast", selectModel(.quick_action, "fast", "smart", 0));
    try std.testing.expectEqualStrings("fast", selectModel(.quick_action, "fast", "smart", 9));
    try std.testing.expectEqualStrings("smart", selectModel(.quick_action, "", "smart", 0));
    try std.testing.expectEqualStrings("", selectModel(.quick_action, "", "", 0));

    try std.testing.expectEqualStrings("smart", selectModel(.complex_plan, "fast", "smart", 0));
    try std.testing.expectEqualStrings("fast", selectModel(.complex_plan, "fast", "", 0));
    try std.testing.expectEqualStrings("", selectModel(.complex_plan, "", "", 0));

    try std.testing.expectEqualStrings("fast", selectModel(.standard, "fast", "smart", 0));
    try std.testing.expectEqualStrings("fast", selectModel(.standard, "fast", "smart", 1));
    try std.testing.expectEqualStrings("smart", selectModel(.standard, "fast", "smart", 2));
    try std.testing.expectEqualStrings("smart", selectModel(.standard, "fast", "smart", 8));
    try std.testing.expectEqualStrings("fast", selectModel(.standard, "fast", "", 4));
    try std.testing.expectEqualStrings("smart", selectModel(.standard, "", "smart", 0));
}

test "escalation triggers on failures, repeats or budget overrun" {
    try std.testing.expect(!shouldEscalate(0, 0, 0));
    try std.testing.expect(!shouldEscalate(1, 0, turn_token_budget));
    try std.testing.expect(shouldEscalate(failed_tools_threshold, 0, 0));
    try std.testing.expect(shouldEscalate(0, 1, 0));
    try std.testing.expect(shouldEscalate(0, 0, turn_token_budget + 1));
    try std.testing.expect(shouldEscalate(3, 2, 50_000));
}

test "effort hint follows request kind" {
    try std.testing.expectEqual(Effort.low, effortFor(.quick_action));
    try std.testing.expectEqual(Effort.medium, effortFor(.standard));
    try std.testing.expectEqual(Effort.high, effortFor(.complex_plan));
}

test "invalid config, auth, unsupported and unavailable classify distinctly" {
    const policy: RetryPolicy = .{};
    try std.testing.expectEqualStrings("bad_config", failureCode(.invalid_config));
    try std.testing.expectEqualStrings("missing_key", failureCode(.auth_required));
    try std.testing.expectEqualStrings("provider_error", failureCode(.unsupported));
    try std.testing.expectEqualStrings("provider_error", failureCode(.unavailable));

    try std.testing.expectEqual(Action{ .fail = "bad_config" }, onFailure(.invalid_config, 0, false, true, policy));
    try std.testing.expectEqual(Action{ .fail = "missing_key" }, onFailure(.auth_required, 0, false, true, policy));
    try std.testing.expectEqual(Action{ .fail = "provider_error" }, onFailure(.unsupported, 0, false, true, policy));
    // Unavailable is retryable like a server error, and honors the budget.
    try std.testing.expectEqual(Action{ .retry_after_ms = 200 }, onFailure(.unavailable, 0, false, true, policy));
    try std.testing.expectEqual(Action{ .retry_after_ms = 400 }, onFailure(.unavailable, 1, false, true, policy));
    try std.testing.expectEqual(Action.switch_fallback, onFailure(.unavailable, 2, false, true, policy));
    try std.testing.expectEqual(Action{ .fail = "provider_error" }, onFailure(.unavailable, 2, false, false, policy));
    // Once output was emitted nothing retries or switches.
    try std.testing.expectEqual(Action{ .fail = "provider_error" }, onFailure(.unavailable, 0, true, true, policy));
    try std.testing.expectEqual(Action{ .fail = "bad_config" }, onFailure(.invalid_config, 0, true, true, policy));
}

test "retry-after header parsing and delay clamping" {
    try std.testing.expectEqual(@as(?u32, 1000), parseRetryAfter("1"));
    try std.testing.expectEqual(@as(?u32, 0), parseRetryAfter(" 0 "));
    try std.testing.expectEqual(@as(?u32, 120_000), parseRetryAfter("120"));
    try std.testing.expect(parseRetryAfter("Wed, 21 Oct 2015 07:28:00 GMT") == null);
    try std.testing.expect(parseRetryAfter("-1") == null);
    try std.testing.expect(parseRetryAfter("") == null);
    try std.testing.expect(parseRetryAfter("1.5") == null);

    const policy: RetryPolicy = .{};
    try std.testing.expectEqual(
        Action{ .retry_after_ms = 3000 },
        onFailureWithDelay(.rate_limited, 0, false, false, policy, 3000),
    );
    // A hostile Retry-After is clamped to the policy ceiling.
    try std.testing.expectEqual(
        Action{ .retry_after_ms = policy.max_retry_after_ms },
        onFailureWithDelay(.rate_limited, 0, false, false, policy, 600_000),
    );
    // With no header the normal backoff applies.
    try std.testing.expectEqual(
        Action{ .retry_after_ms = 200 },
        onFailureWithDelay(.rate_limited, 0, false, false, policy, null),
    );
    // Non-retry actions ignore Retry-After.
    try std.testing.expectEqual(
        Action{ .fail = "missing_key" },
        onFailureWithDelay(.auth_required, 0, false, true, policy, 5000),
    );
    try std.testing.expectEqual(
        Action.switch_fallback,
        onFailureWithDelay(.rate_limited, 2, false, true, policy, 5000),
    );
}
