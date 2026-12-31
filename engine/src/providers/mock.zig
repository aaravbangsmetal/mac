//! Deterministic in-engine provider for tests and trying the UI with no
//! account. Never touches the network or the gate.

const std = @import("std");
const types = @import("types.zig");

pub const screen_read_call_id = "mock_screen_read";

const reply_with_screen = "Done — I can see the screen.";
const reply_plain = "Done.";

fn reply(alloc: std.mem.Allocator, ctx: *const types.Context, text: []const u8) types.Error!types.Response {
    if (text.len > 0) ctx.on_delta(ctx.on_delta_ctx, text);
    return .{
        .text = alloc.dupe(u8, text) catch return error.OutOfMemory,
        .tool_calls = &.{},
    };
}

/// Reads the app name out of the compact screen text produced by the session:
/// the first line is `Screen: App — Title`.
fn screenHasApp(result_text: []const u8) bool {
    const prefix = "Screen: ";
    if (!std.mem.startsWith(u8, result_text, prefix)) return false;
    const rest = result_text[prefix.len..];
    const line_end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    const first_line = rest[0..line_end];
    const dash = "\xe2\x80\x94"; // em dash
    const app_part = if (std.mem.indexOf(u8, first_line, dash)) |idx| first_line[0..idx] else first_line;
    const trimmed = std.mem.trim(u8, app_part, " \t\r");
    return trimmed.len > 0;
}

pub fn stream(ctx: *const types.Context) types.Error!types.Response {
    const alloc = ctx.alloc;
    const messages = ctx.messages;

    // Locate the start of the current user turn.
    var last_user: ?usize = null;
    var i: usize = messages.len;
    while (i > 0) {
        i -= 1;
        if (messages[i].role == .user) {
            last_user = i;
            break;
        }
    }
    const user_index = last_user orelse return reply(alloc, ctx, reply_plain);
    const user_text = messages[user_index].text;

    if (std.mem.startsWith(u8, user_text, "echo ")) {
        return reply(alloc, ctx, user_text["echo ".len..]);
    }

    // Look for a tool result returned since this user turn started.
    var tool_result: ?[]const u8 = null;
    for (messages[user_index + 1 ..]) |m| {
        if (m.role == .tool) {
            if (m.tool_name.len == 0 or std.mem.eql(u8, m.tool_name, "screen_read")) {
                tool_result = m.text;
                break;
            }
        }
    }

    if (tool_result) |result_text| {
        if (screenHasApp(result_text)) {
            return reply(alloc, ctx, reply_with_screen);
        }
        return reply(alloc, ctx, reply_plain);
    }

    const calls = alloc.alloc(types.ToolCall, 1) catch return error.OutOfMemory;
    calls[0] = .{
        .id = alloc.dupe(u8, screen_read_call_id) catch return error.OutOfMemory,
        .name = alloc.dupe(u8, "screen_read") catch return error.OutOfMemory,
        .arguments = alloc.dupe(u8, "{}") catch return error.OutOfMemory,
    };
    return .{ .text = alloc.dupe(u8, "") catch return error.OutOfMemory, .tool_calls = calls };
}

// --- tests ------------------------------------------------------------------

fn testContext(arena: std.mem.Allocator, messages: []const types.Message, sink: *std.ArrayList(u8)) types.Context {
    return .{
        .alloc = arena,
        .io = undefined,
        .client = undefined,
        .config = .{ .kind = .mock },
        .system_prompt = "",
        .messages = messages,
        .tools_json = "[]",
        .on_delta = struct {
            fn f(ctx: ?*anyopaque, delta: []const u8) void {
                const list: *std.ArrayList(u8) = @ptrCast(@alignCast(ctx.?));
                list.appendSlice(std.testing.allocator, delta) catch {};
            }
        }.f,
        .on_delta_ctx = sink,
        .should_cancel = struct {
            fn f(_: ?*anyopaque) bool {
                return false;
            }
        }.f,
        .cancel_ctx = null,
    };
}

test "mock asks for screen_read then answers Done" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(std.testing.allocator);

    const first = [_]types.Message{.{ .role = .user, .text = "open things" }};
    const ctx1 = testContext(arena.allocator(), &first, &deltas);
    const r1 = try stream(&ctx1);
    try std.testing.expectEqualStrings("", r1.text);
    try std.testing.expectEqual(@as(usize, 1), r1.tool_calls.len);
    try std.testing.expectEqualStrings("screen_read", r1.tool_calls[0].name);
    try std.testing.expectEqualStrings("{}", r1.tool_calls[0].arguments);
    try std.testing.expectEqual(@as(usize, 0), deltas.items.len);

    const second = [_]types.Message{
        .{ .role = .user, .text = "open things" },
        .{ .role = .assistant, .tool_calls = r1.tool_calls },
        .{ .role = .tool, .tool_call_id = r1.tool_calls[0].id, .tool_name = "screen_read", .text = "Screen: Demo — Main\n#1 button \"Send\" @ 1,2 3x4" },
    };
    const ctx2 = testContext(arena.allocator(), &second, &deltas);
    const r2 = try stream(&ctx2);
    try std.testing.expectEqualStrings("Done — I can see the screen.", r2.text);
    try std.testing.expectEqual(@as(usize, 0), r2.tool_calls.len);
    try std.testing.expectEqualStrings("Done — I can see the screen.", deltas.items);
}

test "mock plain Done without app and echo replies immediately" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(std.testing.allocator);

    const messages = [_]types.Message{
        .{ .role = .user, .text = "x" },
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "a", .name = "screen_read", .arguments = "{}" }} },
        .{ .role = .tool, .tool_call_id = "a", .tool_name = "screen_read", .text = "Screen: — Untitled\nVisible text:\n" },
    };
    const ctx = testContext(arena.allocator(), &messages, &deltas);
    const r = try stream(&ctx);
    try std.testing.expectEqualStrings("Done.", r.text);

    const echo_msgs = [_]types.Message{.{ .role = .user, .text = "echo hello world" }};
    const ectx = testContext(arena.allocator(), &echo_msgs, &deltas);
    const er = try stream(&ectx);
    try std.testing.expectEqualStrings("hello world", er.text);
    try std.testing.expectEqual(@as(usize, 0), er.tool_calls.len);
    try std.testing.expectEqualStrings("Done.hello world", deltas.items);
}
