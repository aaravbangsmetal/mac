//! Semantic wait policy for the `wait` tool.
//!
//! Turns the model's wait arguments into a bounded specification, computes
//! the polling backoff (1x then 2x the poll interval, capped at 2x) and
//! classifies how a finished wait ended. The engine owns the actual sleeping
//! and screen reads; these functions are pure.

const std = @import("std");

pub const WaitOutcome = enum { satisfied, timed_out, cancelled };

pub const WaitKind = enum { text_present, text_absent, settle, fixed };

pub const WaitSpec = struct {
    kind: WaitKind,
    text: ?[]const u8 = null,
    timeout_ms: u32 = default_timeout_ms,
    poll_ms: u32 = default_poll_ms,
};

pub const default_timeout_ms: u32 = 3000;
pub const min_timeout_ms: u32 = 100;
pub const max_timeout_ms: u32 = 15000;
pub const default_poll_ms: u32 = 200;
pub const min_poll_ms: u32 = 50;
pub const max_poll_ms: u32 = 1000;
/// The poll backoff never exceeds this multiple of the base poll interval.
pub const max_backoff_multiplier: u32 = 2;

fn clampU32(value: u32, low: u32, high: u32) u32 {
    if (value < low) return low;
    if (value > high) return high;
    return value;
}

/// Builds a wait specification from tool arguments.
///
/// - `expect_text` (trimmed) non-empty selects `.text_present` and keeps the
///   original slice as `text`; otherwise the wait is `.fixed` with no text.
/// - `timeout_ms` is clamped to 100..15000 ms. When omitted it defaults to
///   3000 ms, except a fixed wait without `timeout_ms` uses `waited_ms` (the
///   requested `ms` delay) clamped the same way so `wait(ms: 500)` waits
///   about 500 ms.
/// - `waited_ms` is the requested base delay/poll interval (`ms` in the tool
///   arguments). It seeds `poll_ms`, clamped to 50..1000 ms; when omitted the
///   poll interval defaults to 200 ms.
pub fn parseSpec(expect_text: ?[]const u8, timeout_ms: ?u32, waited_ms: ?u32) WaitSpec {
    const expected: ?[]const u8 = if (expect_text) |raw|
        (if (std.mem.trim(u8, raw, " \t\r\n").len > 0) raw else null)
    else
        null;

    const poll_source = waited_ms orelse default_poll_ms;
    const poll_ms = clampU32(poll_source, min_poll_ms, max_poll_ms);

    const timeout: u32 = if (timeout_ms) |explicit|
        clampU32(explicit, min_timeout_ms, max_timeout_ms)
    else if (expected == null)
        (if (waited_ms) |base| clampU32(base, min_timeout_ms, max_timeout_ms) else default_timeout_ms)
    else
        default_timeout_ms;

    return .{
        .kind = if (expected != null) .text_present else .fixed,
        .text = expected,
        .timeout_ms = timeout,
        .poll_ms = poll_ms,
    };
}

/// Delay before the next poll: `poll_ms` until the first poll interval has
/// elapsed, then double (`2 * poll_ms`) for every later poll. Saturates on
/// overflow so no input can trap.
pub fn nextDelay(elapsed_ms: u32, poll_ms: u32) u32 {
    if (elapsed_ms < poll_ms) return poll_ms;
    return poll_ms *| max_backoff_multiplier;
}

/// Classifies a wait once it stops.
///
/// - `matched == true`: `.satisfied` (a match wins even after the timeout).
/// - `matched == false`: `.timed_out` at or after the timeout, otherwise
///   `.cancelled` (stopped early without a match).
/// - `matched == null` (fixed wait or no condition yet): `.satisfied` when
///   the full timeout elapsed, otherwise `.cancelled`.
pub fn outcome(elapsed_ms: u32, timeout_ms: u32, matched: ?bool) WaitOutcome {
    if (matched) |m| {
        if (m) return .satisfied;
        return if (elapsed_ms >= timeout_ms) .timed_out else .cancelled;
    }
    return if (elapsed_ms >= timeout_ms) .satisfied else .cancelled;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "wait: parseSpec defaults and kind selection" {
    const fixed_default = parseSpec(null, null, null);
    try testing.expectEqual(WaitKind.fixed, fixed_default.kind);
    try testing.expect(fixed_default.text == null);
    try testing.expectEqual(@as(u32, 3000), fixed_default.timeout_ms);
    try testing.expectEqual(@as(u32, 200), fixed_default.poll_ms);

    const present = parseSpec("Done", null, null);
    try testing.expectEqual(WaitKind.text_present, present.kind);
    try testing.expectEqualStrings("Done", present.text.?);
    try testing.expectEqual(@as(u32, 3000), present.timeout_ms);
    try testing.expectEqual(@as(u32, 200), present.poll_ms);

    // Blank or empty expectation is a fixed wait.
    const empty = parseSpec("", null, null);
    try testing.expectEqual(WaitKind.fixed, empty.kind);
    try testing.expect(empty.text == null);
    const blank = parseSpec("   \t\n", 400, 250);
    try testing.expectEqual(WaitKind.fixed, blank.kind);
    try testing.expect(blank.text == null);
    try testing.expectEqual(@as(u32, 400), blank.timeout_ms);
    try testing.expectEqual(@as(u32, 250), blank.poll_ms);

    // Expectation text is preserved verbatim.
    const padded = parseSpec("  hi  ", 500, 100);
    try testing.expectEqual(WaitKind.text_present, padded.kind);
    try testing.expectEqualStrings("  hi  ", padded.text.?);
    try testing.expectEqual(@as(u32, 500), padded.timeout_ms);
    try testing.expectEqual(@as(u32, 100), padded.poll_ms);
}

test "wait: parseSpec clamps timeout and poll" {
    const low = parseSpec(null, 10, 10);
    try testing.expectEqual(@as(u32, 100), low.timeout_ms);
    try testing.expectEqual(@as(u32, 50), low.poll_ms);

    const high = parseSpec(null, 999_999, 999_999);
    try testing.expectEqual(@as(u32, 15000), high.timeout_ms);
    try testing.expectEqual(@as(u32, 1000), high.poll_ms);

    const zero = parseSpec(null, 0, 0);
    try testing.expectEqual(@as(u32, 100), zero.timeout_ms);
    try testing.expectEqual(@as(u32, 50), zero.poll_ms);

    const max = parseSpec("ok", std.math.maxInt(u32), std.math.maxInt(u32));
    try testing.expectEqual(@as(u32, 15000), max.timeout_ms);
    try testing.expectEqual(@as(u32, 1000), max.poll_ms);
    try testing.expectEqual(WaitKind.text_present, max.kind);

    // Exact bounds are preserved.
    const bounds = parseSpec(null, 100, 50);
    try testing.expectEqual(@as(u32, 100), bounds.timeout_ms);
    try testing.expectEqual(@as(u32, 50), bounds.poll_ms);
    const bounds_hi = parseSpec("x", 15000, 1000);
    try testing.expectEqual(@as(u32, 15000), bounds_hi.timeout_ms);
    try testing.expectEqual(@as(u32, 1000), bounds_hi.poll_ms);
}

test "wait: parseSpec uses waited_ms as fixed delay and poll seed" {
    // wait(ms: 750) with no expectation: waits ~750 ms, polls every 750 ms.
    const fixed = parseSpec(null, null, 750);
    try testing.expectEqual(WaitKind.fixed, fixed.kind);
    try testing.expectEqual(@as(u32, 750), fixed.timeout_ms);
    try testing.expectEqual(@as(u32, 750), fixed.poll_ms);

    // An explicit timeout overrides the fixed delay.
    const explicit = parseSpec(null, 4000, 750);
    try testing.expectEqual(@as(u32, 4000), explicit.timeout_ms);
    try testing.expectEqual(@as(u32, 750), explicit.poll_ms);

    // With an expectation the timeout stays at its own default.
    const text_wait = parseSpec("Saved", null, 500);
    try testing.expectEqual(WaitKind.text_present, text_wait.kind);
    try testing.expectEqual(@as(u32, 3000), text_wait.timeout_ms);
    try testing.expectEqual(@as(u32, 500), text_wait.poll_ms);

    // Short base delay still gets a usable timeout.
    const tiny = parseSpec(null, null, 30);
    try testing.expectEqual(@as(u32, 100), tiny.timeout_ms);
    try testing.expectEqual(@as(u32, 50), tiny.poll_ms);
}

test "wait: nextDelay backoff 1x then 2x capped at 2x poll" {
    try testing.expectEqual(@as(u32, 200), nextDelay(0, 200));
    try testing.expectEqual(@as(u32, 200), nextDelay(199, 200));
    try testing.expectEqual(@as(u32, 400), nextDelay(200, 200));
    try testing.expectEqual(@as(u32, 400), nextDelay(5000, 200));

    try testing.expectEqual(@as(u32, 50), nextDelay(0, 50));
    try testing.expectEqual(@as(u32, 50), nextDelay(49, 50));
    try testing.expectEqual(@as(u32, 100), nextDelay(50, 50));
    try testing.expectEqual(@as(u32, 100), nextDelay(999, 50));

    try testing.expectEqual(@as(u32, 1000), nextDelay(0, 1000));
    try testing.expectEqual(@as(u32, 1000), nextDelay(999, 1000));
    try testing.expectEqual(@as(u32, 2000), nextDelay(1000, 1000));
    try testing.expectEqual(@as(u32, 2000), nextDelay(14_000, 1000));

    // Never exceeds 2x the base poll, and saturates instead of trapping.
    const huge = std.math.maxInt(u32);
    try testing.expectEqual(huge, nextDelay(500, huge));
    try testing.expectEqual(@as(u32, 4), nextDelay(300, 2));
}

test "wait: outcome classification" {
    // Condition met.
    try testing.expectEqual(WaitOutcome.satisfied, outcome(0, 3000, true));
    try testing.expectEqual(WaitOutcome.satisfied, outcome(2999, 3000, true));
    try testing.expectEqual(WaitOutcome.satisfied, outcome(5000, 3000, true));

    // Condition explicitly not met.
    try testing.expectEqual(WaitOutcome.cancelled, outcome(0, 3000, false));
    try testing.expectEqual(WaitOutcome.cancelled, outcome(2999, 3000, false));
    try testing.expectEqual(WaitOutcome.timed_out, outcome(3000, 3000, false));
    try testing.expectEqual(WaitOutcome.timed_out, outcome(3001, 3000, false));
    try testing.expectEqual(WaitOutcome.timed_out, outcome(0, 0, false));

    // No judgement available (fixed wait or no observation yet).
    try testing.expectEqual(WaitOutcome.cancelled, outcome(100, 3000, null));
    try testing.expectEqual(WaitOutcome.satisfied, outcome(3000, 3000, null));
    try testing.expectEqual(WaitOutcome.satisfied, outcome(3500, 3000, null));
}
