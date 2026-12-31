//! Deterministic synthetic desktop states and scripted provider fixtures for
//! replayable engine scenarios. Structural state only; no personal data.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("json.zig");
const providers = @import("providers.zig");

pub const DraftState = struct {
    window_title: []const u8 = "Draft A",
    draft_a: []const u8 = "",
    draft_b: []const u8 = "",
    status: []const u8 = "Saved",
    /// Shifts element ids so repeated semantic states can have new ids.
    id_base: i64 = 1,
};

/// A disposable two-window editor screen: two draft fields, Save Draft and
/// Export buttons, and a changing status label.
pub fn editorScreen(arena: Allocator, spec: DraftState) Allocator.Error![]const u8 {
    var b = json.Builder.init(arena);
    try b.byte('{');
    try b.fieldStr("app", "Editor");
    try b.byte(',');
    try b.fieldStr("title", spec.window_title);
    try b.byte(',');
    try b.fieldStr("target_token", try std.fmt.allocPrint(arena, "tok_{d}", .{spec.id_base}));
    try b.byte(',');
    try b.fieldStr("text", try std.fmt.allocPrint(arena, "Draft A {s}\nDraft B {s}\n{s}", .{ spec.draft_a, spec.draft_b, spec.status }));
    try b.byte(',');
    try b.key("elements");
    try b.byte('[');
    const rows = [_]struct { role: []const u8, title: []const u8, value: []const u8, x: i64, y: i64 }{
        .{ .role = "AXTextArea", .title = "Draft A", .value = spec.draft_a, .x = 40, .y = 80 },
        .{ .role = "AXTextArea", .title = "Draft B", .value = spec.draft_b, .x = 40, .y = 180 },
        .{ .role = "AXButton", .title = "Save Draft", .value = "", .x = 300, .y = 40 },
        .{ .role = "AXButton", .title = "Export", .value = "", .x = 380, .y = 40 },
        .{ .role = "AXStaticText", .title = "Status", .value = spec.status, .x = 40, .y = 20 },
    };
    for (rows, 0..) |row, i| {
        if (i != 0) try b.byte(',');
        try b.byte('{');
        try b.fieldInt("id", spec.id_base + @as(i64, @intCast(i)));
        try b.byte(',');
        try b.fieldStr("role", row.role);
        try b.byte(',');
        try b.fieldStr("title", row.title);
        try b.byte(',');
        try b.fieldStr("value", row.value);
        try b.byte(',');
        try b.fieldInt("x", row.x);
        try b.byte(',');
        try b.fieldInt("y", row.y);
        try b.byte(',');
        try b.fieldInt("w", 120);
        try b.byte(',');
        try b.fieldInt("h", 28);
        try b.byte('}');
    }
    try b.add("]}");
    return b.finish();
}

pub const ScriptCall = struct {
    id: []const u8,
    name: []const u8,
    args: []const u8,
};

pub const ScriptReply = struct {
    text: []const u8 = "",
    calls: []const ScriptCall = &.{},
};

/// Scripted fake provider. Each model call consumes the next reply; after the
/// script ends the last reply repeats. Only structural metadata is recorded.
pub const Script = struct {
    replies: []const ScriptReply = &.{},
    index: usize = 0,
    calls: usize = 0,
    last_user_len: usize = 0,
    last_user_buf: [512]u8 = undefined,
    last_tool_len: usize = 0,
    last_tool_buf: [4096]u8 = undefined,

    pub fn reset(self: *Script, replies: []const ScriptReply) void {
        self.* = .{ .replies = replies };
    }

    pub fn lastUser(self: *const Script) []const u8 {
        return self.last_user_buf[0..self.last_user_len];
    }

    pub fn lastTool(self: *const Script) []const u8 {
        return self.last_tool_buf[0..self.last_tool_len];
    }
};

pub var active_script: ?*Script = null;

pub fn install(script: *Script) void {
    active_script = script;
    providers.test_hook = hookFn;
}

pub fn uninstall() void {
    active_script = null;
    providers.test_hook = null;
}

fn copyInto(buf: []u8, len: *usize, text: []const u8) void {
    const n = @min(buf.len, text.len);
    @memcpy(buf[0..n], text[0..n]);
    len.* = n;
}

fn hookFn(ctx: *const providers.Context) providers.Error!providers.Response {
    const script = active_script orelse return error.ProviderError;
    for (ctx.messages) |m| {
        if (m.role == .user) copyInto(&script.last_user_buf, &script.last_user_len, m.text);
    }
    if (ctx.messages.len > 0) {
        const last = ctx.messages[ctx.messages.len - 1];
        if (last.role == .tool) copyInto(&script.last_tool_buf, &script.last_tool_len, last.text);
    }
    const n = script.index;
    script.index += 1;
    script.calls += 1;
    const reply = if (script.replies.len == 0)
        ScriptReply{ .text = "Done." }
    else if (n < script.replies.len)
        script.replies[n]
    else
        script.replies[script.replies.len - 1];
    if (reply.text.len > 0) ctx.on_delta(ctx.on_delta_ctx, reply.text);
    if (reply.calls.len == 0) {
        return .{
            .text = try ctx.alloc.dupe(u8, reply.text),
            .tool_calls = &.{},
        };
    }
    const calls = try ctx.alloc.alloc(providers.ToolCall, reply.calls.len);
    for (reply.calls, 0..) |call, i| {
        calls[i] = .{
            .id = try ctx.alloc.dupe(u8, call.id),
            .name = try ctx.alloc.dupe(u8, call.name),
            .arguments = try ctx.alloc.dupe(u8, call.args),
        };
    }
    return .{
        .text = try ctx.alloc.dupe(u8, reply.text),
        .tool_calls = calls,
    };
}

test "fixture editor screen has drafts, controls and changing ids" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try editorScreen(a, .{ .window_title = "Draft A", .draft_a = "hello", .status = "Saved", .id_base = 1 });
    const two = try editorScreen(a, .{ .window_title = "Draft A", .draft_a = "hello", .status = "Saved", .id_base = 10 });
    try std.testing.expect(std.mem.indexOf(u8, one, "\"title\":\"Draft A\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, one, "\"value\":\"hello\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, one, "\"title\":\"Export\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, one, "\"target_token\":\"tok_1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, two, "\"target_token\":\"tok_10\"") != null);
    // Semantic digest ignores ids.
    const verify = @import("verify.zig");
    try std.testing.expectEqual(verify.semanticDigest(a, one).?, verify.semanticDigest(a, two).?);
    const edited = try editorScreen(a, .{ .window_title = "Draft A", .draft_a = "hello world", .status = "Saved", .id_base = 10 });
    try std.testing.expect(verify.semanticDigest(a, one).? != verify.semanticDigest(a, edited).?);
}
