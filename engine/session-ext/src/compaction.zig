//! Context compaction policy.
//!
//! Pure bookkeeping that decides when a conversation must be compacted and
//! where the summarize/keep boundary goes. It never produces summary text:
//! the engine asks the provider (or its local fallback) to summarize the
//! prefix reported by `Plan.summarize_prefix` and keeps the tail reported by
//! `Plan.keep_tail` verbatim.
//!
//! Boundary rules:
//! - leading system messages are always kept and never summarized;
//! - at least the last 2 non-system messages and the latest user message are
//!   always kept in the tail;
//! - an assistant tool-call message is never separated from the tool-result
//!   message(s) that immediately follow it;
//! - conversations with 4 or fewer non-system messages are treated as tiny
//!   and kept whole even when over the watermark.

const std = @import("std");

pub const Role = enum { system, user, assistant, tool };

pub const MessageMeta = struct {
    role: Role,
    approx_tokens: usize,
    has_tool_call: bool = false,
    has_tool_result: bool = false,
    has_image: bool = false,
};

pub const Plan = struct {
    should_compact: bool,
    keep_tail: usize,
    summarize_prefix: usize,
    estimated_tokens: usize,
};

pub const default_watermark_percent: u8 = 70;
/// Number of most recent non-system messages a compacting plan tries to keep
/// verbatim, before extending the tail for the latest user message and tool
/// exchange groups.
pub const default_keep_tail: usize = 4;
/// At least this many trailing non-system messages are always kept.
pub const min_keep_tail: usize = 2;
/// Image-bearing messages are counted as this many times their token estimate.
pub const image_token_multiplier: usize = 2;

const max_usize: usize = std.math.maxInt(usize);

/// Token weight of one message for budget accounting.
pub fn effectiveTokens(meta: MessageMeta) usize {
    if (meta.has_image) return meta.approx_tokens *| image_token_multiplier;
    return meta.approx_tokens;
}

fn isToolLike(meta: MessageMeta) bool {
    return meta.role == .tool or meta.has_tool_result;
}

fn isAssistantToolCall(meta: MessageMeta) bool {
    return meta.role == .assistant and meta.has_tool_call;
}

/// If `messages[b]` sits inside (or at a later call of) an assistant
/// tool-call / tool-result exchange, returns the index of the first message
/// of that exchange so the whole exchange stays in the tail. Otherwise
/// returns `b`.
fn blockStartAtBoundary(messages: []const MessageMeta, sys: usize, b: usize) usize {
    if (b >= messages.len) return b;
    var p = b;
    if (isToolLike(messages[p])) {
        while (p > sys and isToolLike(messages[p - 1])) p -= 1;
        while (p > sys and isAssistantToolCall(messages[p - 1])) p -= 1;
        return p;
    }
    if (isAssistantToolCall(messages[p])) {
        // A boundary at a later call of consecutive calls would leave the
        // earlier call summarized while its results stay in the tail.
        while (p > sys and isAssistantToolCall(messages[p - 1])) p -= 1;
        return p;
    }
    return b;
}

fn toolSafeBoundary(messages: []const MessageMeta, sys: usize, boundary_in: usize) usize {
    var b = boundary_in;
    var guard: usize = 0;
    while (b > sys and guard <= messages.len) : (guard += 1) {
        const moved = blockStartAtBoundary(messages, sys, b);
        if (moved == b) break;
        b = moved;
    }
    return b;
}

fn lastUserIndex(messages: []const MessageMeta, sys: usize) ?usize {
    var i = messages.len;
    while (i > sys) {
        i -= 1;
        if (messages[i].role == .user) return i;
    }
    return null;
}

/// Decides whether to compact and where to cut.
///
/// `watermark_percent == 0` selects the default 70%; values above 100 are
/// clamped to 100. Compaction triggers when the weighted token estimate is
/// greater than or equal to `budget_tokens * watermark / 100`.
///
/// When `should_compact` is false the whole conversation is kept:
/// `keep_tail` equals the number of non-system messages and `summarize_prefix`
/// is 0. When it is true, `summarize_prefix` counts non-system messages from
/// the start of the conversation to summarize, and `keep_tail` counts the
/// messages kept verbatim at the end, so
/// `summarize_prefix + keep_tail == non_system_message_count`.
pub fn plan(messages: []const MessageMeta, budget_tokens: usize, watermark_percent: u8) Plan {
    var total: usize = 0;
    for (messages) |meta| {
        total +|= effectiveTokens(meta);
    }

    const n = messages.len;
    var sys: usize = 0;
    while (sys < n and messages[sys].role == .system) sys += 1;
    const m = n - sys;

    const keep_all = Plan{
        .should_compact = false,
        .keep_tail = m,
        .summarize_prefix = 0,
        .estimated_tokens = total,
    };
    if (m == 0) return keep_all;

    const watermark: u128 = if (watermark_percent == 0)
        default_watermark_percent
    else
        @min(@as(u128, watermark_percent), 100);
    const threshold_wide: u128 = (@as(u128, budget_tokens) * watermark) / 100;
    const threshold: usize = if (threshold_wide > max_usize) max_usize else @intCast(threshold_wide);
    if (total < threshold) return keep_all;

    // Nothing beyond the mandatory tail exists in a tiny conversation.
    if (m <= default_keep_tail) return keep_all;

    var boundary: usize = n - default_keep_tail;
    if (lastUserIndex(messages, sys)) |user_idx| {
        if (user_idx < boundary) boundary = user_idx;
    }

    // Never summarize a system message, including one that appears after
    // the leading run: move the boundary before it so it stays in the tail.
    var k = sys;
    while (k < boundary) : (k += 1) {
        if (messages[k].role == .system) {
            boundary = k;
            break;
        }
    }

    boundary = toolSafeBoundary(messages, sys, boundary);
    if (boundary <= sys) return keep_all;

    return .{
        .should_compact = true,
        .keep_tail = n - boundary,
        .summarize_prefix = boundary - sys,
        .estimated_tokens = total,
    };
}

/// Number of messages from the end of `messages` a provider request keeps
/// verbatim: `keep_tail` when compacting, or all messages when not.
pub fn messageCountToKeep(messages: []const MessageMeta, plan_value: Plan) usize {
    if (!plan_value.should_compact) return messages.len;
    return @min(plan_value.keep_tail, messages.len);
}

/// True when the engine should produce a summary now: the plan wants
/// compaction, there is a prefix to summarize, and no summary is ready yet.
pub fn shouldPrepare(summary_ready: bool, plan_value: Plan) bool {
    return !summary_ready and plan_value.should_compact and plan_value.summarize_prefix > 0;
}

/// Describes a background context summary: which intent revision it was built
/// for and which event range it covers. A summary with an older revision is
/// stale and must never be adopted into a newer goal.
pub const SummaryTag = struct {
    intent_revision: u64 = 0,
    covered_from: u64 = 0,
    covered_to: u64 = 0,
};

pub const Adoption = struct {
    adopt: bool,
    /// Events with a sequence greater than this are newer and stay verbatim.
    keep_after_event: u64 = 0,
};

/// Decides whether a prepared summary may be adopted. Summaries from an older
/// intent revision, covering an invalid or future range, are rejected; an
/// adopted summary keeps every newer event after `covered_to`.
pub fn adoptSummary(tag: SummaryTag, current_revision: u64, events_seen: u64) Adoption {
    if (tag.intent_revision != current_revision) return .{ .adopt = false };
    if (tag.covered_from > tag.covered_to) return .{ .adopt = false };
    if (tag.covered_to > events_seen) return .{ .adopt = false };
    return .{ .adopt = true, .keep_after_event = tag.covered_to };
}

/// Counters for a rolling summary kept in engine memory. The summary text
/// itself belongs to the session; these counters only bound and describe it.
pub const RollingSummary = struct {
    turns_folded: usize = 0,
    user_chars_folded: usize = 0,
    tools_folded: usize = 0,

    pub fn noteTurn(self: *RollingSummary, user_chars: usize, tools_used: usize) void {
        self.turns_folded +|= 1;
        self.user_chars_folded +|= user_chars;
        self.tools_folded +|= tools_used;
    }

    pub fn clear(self: *RollingSummary) void {
        self.* = .{};
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn mk(role: Role, tokens: usize) MessageMeta {
    return .{ .role = role, .approx_tokens = tokens };
}

fn toolCall(tokens: usize) MessageMeta {
    return .{ .role = .assistant, .approx_tokens = tokens, .has_tool_call = true };
}

fn toolResult(tokens: usize) MessageMeta {
    return .{ .role = .tool, .approx_tokens = tokens, .has_tool_result = true };
}

fn expectInvariants(messages: []const MessageMeta, p: Plan) !void {
    var sys: usize = 0;
    while (sys < messages.len and messages[sys].role == .system) sys += 1;
    const m = messages.len - sys;
    if (!p.should_compact) {
        try testing.expectEqual(@as(usize, 0), p.summarize_prefix);
        try testing.expectEqual(m, p.keep_tail);
        return;
    }
    try testing.expect(p.summarize_prefix > 0);
    try testing.expectEqual(m, p.summarize_prefix + p.keep_tail);
    try testing.expect(p.keep_tail >= min_keep_tail);
    const boundary = sys + p.summarize_prefix;
    // Nothing in the summarized prefix may be a system message.
    for (messages[sys..boundary]) |item| try testing.expect(item.role != .system);
    // The latest user message is in the tail.
    if (lastUserIndex(messages, sys)) |user_idx| try testing.expect(user_idx >= boundary);
    // No assistant tool-call message is separated from its results.
    for (messages, 0..) |item, idx| {
        if (idx >= sys and seqStart(messages, sys, idx) < boundary and idx >= boundary) {
            return error.TestUnexpectedResult;
        }
        _ = item;
    }
}

// Start index of the tool exchange group containing `idx`, or `idx` itself
// when it is not inside one.
fn seqStart(messages: []const MessageMeta, sys: usize, idx: usize) usize {
    if (idx < sys) return idx;
    var p = idx;
    if (isToolLike(messages[p])) {
        while (p > sys and isToolLike(messages[p - 1])) p -= 1;
        while (p > sys and isAssistantToolCall(messages[p - 1])) p -= 1;
        return p;
    }
    if (isAssistantToolCall(messages[p])) {
        while (p > sys and isAssistantToolCall(messages[p - 1])) p -= 1;
        return p;
    }
    return idx;
}

test "compaction: below watermark does not compact" {
    const messages = [_]MessageMeta{
        mk(.system, 100),
        mk(.user, 120),
        mk(.assistant, 120),
        mk(.user, 120),
        mk(.assistant, 120),
        mk(.user, 119),
    };
    const p = plan(&messages, 1000, 70);
    try testing.expect(!p.should_compact);
    try testing.expectEqual(@as(usize, 5), p.keep_tail);
    try testing.expectEqual(@as(usize, 0), p.summarize_prefix);
    try testing.expectEqual(@as(usize, 699), p.estimated_tokens);
}

test "compaction: at watermark compacts" {
    const messages = [_]MessageMeta{
        mk(.system, 100),
        mk(.user, 120),
        mk(.assistant, 120),
        mk(.user, 120),
        mk(.assistant, 120),
        mk(.user, 120),
    };
    const p = plan(&messages, 1000, 70);
    try testing.expectEqual(@as(usize, 700), p.estimated_tokens);
    try testing.expect(p.should_compact);
    try testing.expectEqual(@as(usize, 1), p.summarize_prefix);
    try testing.expectEqual(@as(usize, 4), p.keep_tail);
    try expectInvariants(&messages, p);
}

test "compaction: watermark default and clamping" {
    const messages = [_]MessageMeta{
        mk(.user, 140),
        mk(.assistant, 140),
        mk(.user, 140),
        mk(.assistant, 140),
        mk(.user, 139),
    };
    // Total 699: below the default 70% of 1000.
    try testing.expect(!plan(&messages, 1000, 0).should_compact);
    try testing.expect(!plan(&messages, 1000, 70).should_compact);

    // Total 699 against a 69% watermark of 1000 does compact.
    const p = plan(&messages, 1000, 69);
    try testing.expect(p.should_compact);
    try expectInvariants(&messages, p);

    // A 0 watermark means the default 70, not "always".
    const over = [_]MessageMeta{
        mk(.user, 140),
        mk(.assistant, 140),
        mk(.user, 140),
        mk(.assistant, 140),
        mk(.user, 140),
    };
    try testing.expect(plan(&over, 1000, 0).should_compact);
    try testing.expect(plan(&over, 1000, 70).should_compact);
    try testing.expect(!plan(&over, 1000, 71).should_compact);

    // Watermarks above 100 clamp to 100.
    try testing.expect(plan(&over, 700, 250).should_compact);
    try testing.expect(!plan(&over, 701, 250).should_compact);
}

test "compaction: tiny conversations are not compacted" {
    const empty = [_]MessageMeta{};
    const p0 = plan(&empty, 10, 70);
    try testing.expect(!p0.should_compact);
    try testing.expectEqual(@as(usize, 0), p0.keep_tail);
    try testing.expectEqual(@as(usize, 0), p0.estimated_tokens);

    const only_system = [_]MessageMeta{ mk(.system, 10_000), mk(.system, 10_000) };
    const p1 = plan(&only_system, 10, 70);
    try testing.expect(!p1.should_compact);
    try testing.expectEqual(@as(usize, 0), p1.keep_tail);
    try testing.expectEqual(@as(usize, 20_000), p1.estimated_tokens);

    const two = [_]MessageMeta{ mk(.system, 100), mk(.user, 5000) };
    try testing.expect(!plan(&two, 100, 70).should_compact);

    const three = [_]MessageMeta{ mk(.user, 5000), mk(.assistant, 5000), mk(.user, 5000) };
    const p3 = plan(&three, 100, 70);
    try testing.expect(!p3.should_compact);
    try testing.expectEqual(@as(usize, 3), p3.keep_tail);

    const four = [_]MessageMeta{ mk(.user, 5000), mk(.assistant, 5000), mk(.user, 5000), mk(.assistant, 5000) };
    const p4 = plan(&four, 100, 70);
    try testing.expect(!p4.should_compact);
    try testing.expectEqual(@as(usize, 4), p4.keep_tail);

    const five = [_]MessageMeta{ mk(.user, 5000), mk(.assistant, 5000), mk(.user, 5000), mk(.assistant, 5000), mk(.user, 5000) };
    const p5 = plan(&five, 100, 70);
    try testing.expect(p5.should_compact);
    try expectInvariants(&five, p5);
}

test "compaction: tool call and result are never split" {
    // Boundary at 4 (keep last 4) would land on the tool result.
    const messages = [_]MessageMeta{
        mk(.system, 10),
        mk(.user, 30), // 0 -> abs 1
        toolCall(30), // 1 -> abs 2
        toolResult(30), // 2 -> abs 3
        mk(.user, 30), // 3 -> abs 4
        mk(.assistant, 30), // 4 -> abs 5
        mk(.user, 30), // 5 -> abs 6
    };
    const p = plan(&messages, 200, 70);
    try testing.expect(p.should_compact);
    try testing.expectEqual(@as(usize, 1), p.summarize_prefix);
    try testing.expectEqual(@as(usize, 5), p.keep_tail);
    try testing.expectEqual(@as(usize, 2), messages.len - p.keep_tail); // abs 2 = toolCall
    try testing.expect(isAssistantToolCall(messages[2]));
    try expectInvariants(&messages, p);
}

test "compaction: multiple tool results move the boundary to the call" {
    const messages = [_]MessageMeta{
        mk(.user, 30), // 0
        toolCall(30), // 1
        toolResult(30), // 2
        toolResult(30), // 3
        mk(.user, 30), // 4
        mk(.assistant, 30), // 5
        mk(.user, 30), // 6
    };
    // n = 7, default boundary = 3 (second tool result).
    const p = plan(&messages, 200, 70);
    try testing.expect(p.should_compact);
    try testing.expectEqual(@as(usize, 1), p.summarize_prefix);
    try testing.expectEqual(@as(usize, 6), p.keep_tail);
    try testing.expectEqual(@as(usize, 1), messages.len - p.keep_tail);
    try expectInvariants(&messages, p);
}

test "compaction: consecutive assistant tool calls stay with their results" {
    const messages = [_]MessageMeta{
        mk(.user, 30), // 0
        toolCall(30), // 1
        toolCall(30), // 2
        toolResult(30), // 3
        mk(.user, 30), // 4
        mk(.assistant, 30), // 5
        mk(.user, 30), // 6
    };
    const p = plan(&messages, 200, 70);
    try testing.expect(p.should_compact);
    try testing.expectEqual(@as(usize, 1), p.summarize_prefix);
    try testing.expectEqual(@as(usize, 6), p.keep_tail);
    try testing.expectEqual(@as(usize, 1), messages.len - p.keep_tail);
    try expectInvariants(&messages, p);
}

test "compaction: tool exchange covering everything prevents compaction" {
    const messages = [_]MessageMeta{
        toolCall(30),
        toolResult(30),
        toolResult(30),
        mk(.assistant, 30),
        mk(.user, 30),
    };
    // Boundary at 1 lands on a tool result; the whole exchange is one group
    // starting at index 0, so there is nothing that may be summarized.
    const p = plan(&messages, 100, 70);
    try testing.expect(!p.should_compact);
    try testing.expectEqual(@as(usize, 5), p.keep_tail);
    try testing.expectEqual(@as(usize, 0), p.summarize_prefix);
    try testing.expectEqual(@as(usize, 150), p.estimated_tokens);
}

test "compaction: latest user message stays in the tail" {
    const messages = [_]MessageMeta{
        mk(.system, 10),
        mk(.user, 30), // 1
        mk(.assistant, 30), // 2
        mk(.assistant, 30), // 3
        mk(.assistant, 30), // 4
        mk(.user, 30), // 5 (latest user)
        mk(.assistant, 30), // 6
        mk(.assistant, 30), // 7
        mk(.assistant, 30), // 8
        mk(.assistant, 30), // 9
    };
    const p = plan(&messages, 200, 70);
    try testing.expect(p.should_compact);
    // Naive tail starts at abs 6; latest user at abs 5 extends the tail.
    try testing.expectEqual(@as(usize, 4), p.summarize_prefix);
    try testing.expectEqual(@as(usize, 5), p.keep_tail);
    try testing.expectEqual(@as(usize, 5), messages.len - p.keep_tail);
    try expectInvariants(&messages, p);
}

test "compaction: latest user at the start prevents splitting the active turn" {
    const messages = [_]MessageMeta{
        mk(.system, 10),
        mk(.user, 100),
        mk(.assistant, 100),
        mk(.assistant, 100),
        mk(.assistant, 100),
        mk(.assistant, 100),
        mk(.assistant, 100),
    };
    const p = plan(&messages, 100, 70);
    try testing.expect(!p.should_compact);
    try testing.expectEqual(@as(usize, 6), p.keep_tail);
    try testing.expectEqual(@as(usize, 0), p.summarize_prefix);
}

test "compaction: system messages are never summarized" {
    const messages = [_]MessageMeta{
        mk(.system, 10),
        mk(.system, 10),
        mk(.user, 30), // 2
        mk(.assistant, 30), // 3
        mk(.user, 30), // 4
        mk(.assistant, 30), // 5
        mk(.user, 30), // 6
    };
    // n = 7, boundary = 3 (assistant), prefix = conversation index 2 only.
    const p = plan(&messages, 100, 70);
    try testing.expect(p.should_compact);
    try testing.expectEqual(@as(usize, 1), p.summarize_prefix);
    try testing.expectEqual(@as(usize, 4), p.keep_tail);
    try expectInvariants(&messages, p);

    // A later system message is kept by moving the boundary before it.
    const later_system = [_]MessageMeta{
        mk(.system, 10),
        mk(.user, 30), // 1
        mk(.assistant, 30), // 2
        mk(.system, 30), // 3
        mk(.user, 30), // 4
        mk(.assistant, 30), // 5
        mk(.user, 30), // 6
    };
    const p2 = plan(&later_system, 100, 70);
    try testing.expect(p2.should_compact);
    try testing.expectEqual(@as(usize, 2), p2.summarize_prefix);
    try testing.expectEqual(@as(usize, 4), p2.keep_tail);
    try testing.expectEqual(@as(usize, 3), later_system.len - p2.keep_tail);
    try testing.expectEqual(Role.system, later_system[later_system.len - p2.keep_tail].role);
    try expectInvariants(&later_system, p2);

    // A later system message that falls inside the candidate prefix moves
    // the boundary before it.
    const mid_prefix_system = [_]MessageMeta{
        mk(.system, 10),
        mk(.user, 30), // 1
        mk(.system, 30), // 2
        mk(.user, 30), // 3
        mk(.assistant, 30), // 4
        mk(.user, 30), // 5
        mk(.assistant, 30), // 6
        mk(.user, 30), // 7
    };
    // n = 8, naive boundary = 4, latest user = 7; system at 2 moves it to 2.
    const p3 = plan(&mid_prefix_system, 100, 70);
    try testing.expect(p3.should_compact);
    try testing.expectEqual(@as(usize, 1), p3.summarize_prefix);
    try testing.expectEqual(@as(usize, 6), p3.keep_tail);
    try testing.expectEqual(Role.system, mid_prefix_system[0].role);
    try testing.expectEqual(Role.user, mid_prefix_system[1].role);
    try testing.expectEqual(Role.system, mid_prefix_system[1 + p3.summarize_prefix].role);
    try expectInvariants(&mid_prefix_system, p3);
}

test "compaction: image messages weigh twice" {
    try testing.expectEqual(@as(usize, 600), effectiveTokens(.{ .role = .tool, .approx_tokens = 300, .has_image = true }));
    try testing.expectEqual(@as(usize, 300), effectiveTokens(.{ .role = .tool, .approx_tokens = 300 }));

    const below = [_]MessageMeta{
        mk(.user, 140),
        mk(.assistant, 140),
        mk(.user, 140),
        mk(.assistant, 140),
        .{ .role = .tool, .approx_tokens = 90 }, // 180 weighted
    };
    // 560 + 180 = 740? Use exact accounting instead of hand sums.
    var expected: usize = 0;
    for (below) |item| expected +|= effectiveTokens(item);
    const p = plan(&below, expected * 2, 70); // threshold ~1.4x total: below
    try testing.expect(!p.should_compact);
    try testing.expectEqual(expected, p.estimated_tokens);

    const over = [_]MessageMeta{
        mk(.user, 200),
        mk(.assistant, 200),
        mk(.user, 200), // latest user before 2 trailing messages? keep in tail
        mk(.assistant, 200),
        .{ .role = .tool, .approx_tokens = 200, .has_image = true }, // 400 weighted
    };
    // Weighted total = 1200; unweighted would be 1000.
    const p_over = plan(&over, 1600, 70); // threshold 1120: only image weighting crosses it
    try testing.expectEqual(@as(usize, 1200), p_over.estimated_tokens);
    try testing.expect(p_over.should_compact);
    try expectInvariants(&over, p_over);

    // Without the image flag the same messages stay below the watermark.
    var plain = over;
    plain[4].has_image = false;
    try testing.expect(!plan(&plain, 1600, 70).should_compact);
}

test "compaction: no overflow on huge estimates" {
    const huge = [_]MessageMeta{
        .{ .role = .user, .approx_tokens = max_usize, .has_image = true },
        .{ .role = .assistant, .approx_tokens = max_usize },
        .{ .role = .user, .approx_tokens = max_usize },
        .{ .role = .assistant, .approx_tokens = max_usize },
        .{ .role = .user, .approx_tokens = max_usize },
    };
    const p = plan(&huge, max_usize, 70);
    try testing.expectEqual(max_usize, p.estimated_tokens);
    try testing.expect(p.should_compact);
    try expectInvariants(&huge, p);

    // Zero budget always crosses the watermark, but tiny conversations stay.
    try testing.expect(!plan(huge[0..2], 0, 70).should_compact);
    try testing.expect(plan(&huge, 0, 70).should_compact);
}

test "compaction: malformed tool results do not panic" {
    const messages = [_]MessageMeta{
        mk(.user, 50),
        .{ .role = .tool, .approx_tokens = 50, .has_tool_result = true },
        mk(.user, 50),
        mk(.assistant, 50),
        mk(.user, 50),
    };
    const p = plan(&messages, 100, 70);
    try testing.expect(p.should_compact);
    try expectInvariants(&messages, p);
}

test "compaction: messageCountToKeep and shouldPrepare" {
    const messages = [_]MessageMeta{
        mk(.system, 10),
        mk(.user, 60),
        mk(.assistant, 60),
        mk(.user, 60),
        mk(.assistant, 60),
        mk(.user, 60),
        mk(.assistant, 60),
    };
    const compacting = plan(&messages, 200, 70);
    try testing.expect(compacting.should_compact);
    try testing.expectEqual(@as(usize, 4), messageCountToKeep(&messages, compacting));
    try testing.expectEqual(compacting.keep_tail, messageCountToKeep(&messages, compacting));
    try testing.expect(shouldPrepare(false, compacting));
    try testing.expect(!shouldPrepare(true, compacting));

    const below = plan(&messages, 100_000, 70);
    try testing.expect(!below.should_compact);
    try testing.expectEqual(messages.len, messageCountToKeep(&messages, below));
    try testing.expect(!shouldPrepare(false, below));

    const manual = Plan{ .should_compact = true, .keep_tail = 99, .summarize_prefix = 0, .estimated_tokens = 0 };
    try testing.expectEqual(messages.len, messageCountToKeep(&messages, manual));
    try testing.expect(!shouldPrepare(false, manual));
}

test "compaction: summary tags reject stale revisions and keep newer events" {
    const current = adoptSummary(.{ .intent_revision = 2, .covered_from = 1, .covered_to = 5 }, 2, 8);
    try testing.expect(current.adopt);
    try testing.expectEqual(@as(u64, 5), current.keep_after_event);

    // Late summary prepared for an older intent revision.
    const stale = adoptSummary(.{ .intent_revision = 1, .covered_from = 1, .covered_to = 5 }, 2, 8);
    try testing.expect(!stale.adopt);
    // Summary claiming to cover events that have not happened yet.
    const future = adoptSummary(.{ .intent_revision = 2, .covered_from = 1, .covered_to = 9 }, 2, 8);
    try testing.expect(!future.adopt);
    // Invalid range.
    const invalid = adoptSummary(.{ .intent_revision = 2, .covered_from = 6, .covered_to = 5 }, 2, 8);
    try testing.expect(!invalid.adopt);
    // Exact range and zero-length range at the start are fine.
    try testing.expect(adoptSummary(.{ .intent_revision = 0, .covered_from = 0, .covered_to = 0 }, 0, 0).adopt);
}

test "compaction: RollingSummary counters saturate and clear" {
    var summary = RollingSummary{};
    summary.noteTurn(120, 3);
    summary.noteTurn(80, 1);
    try testing.expectEqual(@as(usize, 2), summary.turns_folded);
    try testing.expectEqual(@as(usize, 200), summary.user_chars_folded);
    try testing.expectEqual(@as(usize, 4), summary.tools_folded);
    summary.noteTurn(max_usize, max_usize);
    try testing.expectEqual(max_usize, summary.user_chars_folded);
    try testing.expectEqual(max_usize, summary.tools_folded);
    summary.clear();
    try testing.expectEqual(@as(usize, 0), summary.turns_folded);
    try testing.expectEqual(@as(usize, 0), summary.user_chars_folded);
    try testing.expectEqual(@as(usize, 0), summary.tools_folded);
}
