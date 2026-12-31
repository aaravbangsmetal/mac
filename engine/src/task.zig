//! Per-turn limits: model-call budget, tool-call budget and the repeated-call
//! guard.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_model_calls: usize = 12;
pub const max_tool_calls: usize = 24;

pub const Budget = struct {
    model_calls: usize = 0,
    tool_calls: usize = 0,

    /// Reserves one model call. Returns false when the turn already used all
    /// of its model calls.
    pub fn startModelCall(self: *Budget) bool {
        if (self.model_calls >= max_model_calls) return false;
        self.model_calls += 1;
        return true;
    }

    /// Reserves one tool call. Returns false when the turn already used all
    /// of its tool calls.
    pub fn startToolCall(self: *Budget) bool {
        if (self.tool_calls >= max_tool_calls) return false;
        self.tool_calls += 1;
        return true;
    }

    pub fn modelCallsLeft(self: *const Budget) usize {
        return max_model_calls - self.model_calls;
    }

    pub fn toolCallsLeft(self: *const Budget) usize {
        return max_tool_calls - self.tool_calls;
    }
};

pub const RepeatDecision = enum {
    /// Different from the previous call, or no previous call.
    allow,
    /// Same call as the previous one: do not run it, return repeated_call.
    block,
    /// The same call was repeated again after being blocked: end the turn
    /// with max_steps.
    fail_turn,
};

/// Blocks an identical name + arguments call twice in a row. The first repeat
/// is blocked with repeated_call; the second repeat fails the turn.
pub const RepeatGuard = struct {
    gpa: Allocator,
    last_sig: ?[]u8 = null,
    repeats: usize = 0,

    pub fn init(gpa: Allocator) RepeatGuard {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *RepeatGuard) void {
        if (self.last_sig) |sig| self.gpa.free(sig);
        self.* = undefined;
    }

    pub fn check(self: *RepeatGuard, name: []const u8, arguments_json: []const u8) Allocator.Error!RepeatDecision {
        const need = name.len + 1 + arguments_json.len;
        if (self.last_sig) |sig| {
            if (sig.len == need and
                std.mem.eql(u8, sig[0..name.len], name) and
                sig[name.len] == 0 and
                std.mem.eql(u8, sig[name.len + 1 ..], arguments_json))
            {
                self.repeats += 1;
                return if (self.repeats >= 2) .fail_turn else .block;
            }
        }
        const fresh = try self.gpa.alloc(u8, need);
        @memcpy(fresh[0..name.len], name);
        fresh[name.len] = 0;
        @memcpy(fresh[name.len + 1 ..], arguments_json);
        if (self.last_sig) |sig| self.gpa.free(sig);
        self.last_sig = fresh;
        self.repeats = 0;
        return .allow;
    }
};

test "budget enforces 12 model calls and 24 tool calls" {
    var budget: Budget = .{};
    for (0..max_model_calls) |_| try std.testing.expect(budget.startModelCall());
    try std.testing.expect(!budget.startModelCall());
    try std.testing.expectEqual(@as(usize, 0), budget.modelCallsLeft());

    for (0..max_tool_calls) |_| try std.testing.expect(budget.startToolCall());
    try std.testing.expect(!budget.startToolCall());
    try std.testing.expectEqual(@as(usize, 0), budget.toolCallsLeft());
}

test "repeat guard blocks the first repeat and fails on the second" {
    var guard = RepeatGuard.init(std.testing.allocator);
    defer guard.deinit();
    try std.testing.expectEqual(RepeatDecision.allow, try guard.check("screen_read", "{}"));
    try std.testing.expectEqual(RepeatDecision.block, try guard.check("screen_read", "{}"));
    try std.testing.expectEqual(RepeatDecision.fail_turn, try guard.check("screen_read", "{}"));

    // A different call resets the streak.
    try std.testing.expectEqual(RepeatDecision.allow, try guard.check("screen_read", "{\"app\":\"Notes\"}"));
    try std.testing.expectEqual(RepeatDecision.allow, try guard.check("screen_read", "{}"));
    // Different name with same arguments is not a repeat.
    try std.testing.expectEqual(RepeatDecision.allow, try guard.check("clipboard_get", "{}"));
}
