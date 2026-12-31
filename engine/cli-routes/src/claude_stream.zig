//! Codec for the Claude CLI stream-json protocol (pure).
//!
//! Input lines are newline-delimited JSON objects:
//! - `{"type":"system","subtype":"init","session_id":"..."}`
//! - `{"type":"assistant","message":{"content":[{"type":"text","text":"..."},
//!   {"type":"tool_use","id":"...","name":"...","input":{...}}]}}`
//! - `{"type":"user","message":{"content":[{"type":"tool_result",
//!   "tool_use_id":"...","is_error":false,"content":...}]}}`
//! - `{"type":"result","subtype":"success"|"error_*","is_error":false,
//!   "result":"..."}`
//!
//! One assistant line can hold several content blocks. `parseLine` returns the
//! first meaningful block as a convenience; `parseLineInto` emits every block
//! in order and is the function a transport loop should use. All strings on
//! returned events are allocated with the parser's allocator; `free` releases
//! them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json_util = @import("json_util.zig");
const cli_event = @import("cli_event.zig");

pub const CliEvent = cli_event.CliEvent;
pub const ParseError = json_util.ParseError;

/// Builds a stream-json user message with proper JSON escaping.
/// Caller owns the returned slice.
pub fn encodeUserMessage(alloc: Allocator, text: []const u8) Allocator.Error![]u8 {
    const TextBlock = struct {
        type: []const u8 = "text",
        text: []const u8,
    };
    const Message = struct {
        role: []const u8 = "user",
        content: []const TextBlock,
    };
    const Envelope = struct {
        type: []const u8 = "user",
        message: Message,
    };
    return std.json.Stringify.valueAlloc(alloc, Envelope{
        .message = .{ .content = &.{.{ .text = text }} },
    }, .{});
}

pub const ClaudeEvent = union(enum) {
    init: struct { session_id: ?[]const u8 },
    text: []const u8,
    tool_use: struct {
        id: []const u8,
        name: []const u8,
        input_json: []const u8,
        kind: cli_event.ToolKind,
    },
    tool_result: struct {
        id: []const u8,
        ok: bool,
        text: []const u8,
    },
    result: struct {
        ok: bool,
        text: ?[]const u8,
        error_kind: ?[]const u8,
    },
    ignored,

    /// Frees the strings owned by this event (only for events produced by
    /// this module).
    pub fn free(self: ClaudeEvent, alloc: Allocator) void {
        switch (self) {
            .init => |info| if (info.session_id) |sid| alloc.free(sid),
            .text => |text| alloc.free(text),
            .tool_use => |call| {
                alloc.free(call.id);
                alloc.free(call.name);
                alloc.free(call.input_json);
            },
            .tool_result => |res| {
                alloc.free(res.id);
                alloc.free(res.text);
            },
            .result => |res| {
                if (res.text) |text| alloc.free(text);
                if (res.error_kind) |kind| alloc.free(kind);
            },
            .ignored => {},
        }
    }
};

/// Converts a Claude event into the shared event vocabulary. The result
/// borrows slices from `e` (no allocation); keep `e` alive while using it.
/// A successful `result` maps to `turn_done` because assistant text has
/// already been streamed as deltas; its summary `result` text is not repeated.
pub fn toCliEvent(e: ClaudeEvent) CliEvent {
    return switch (e) {
        .init => .ignored,
        .text => |text| .{ .text_delta = text },
        .tool_use => |call| .{ .tool_call = .{
            .id = call.id,
            .name = call.name,
            .arguments_json = call.input_json,
            .kind = call.kind,
        } },
        .tool_result => |res| .{ .tool_result = .{
            .id = res.id,
            .ok = res.ok,
            .text = res.text,
        } },
        .result => |res| if (res.ok) .turn_done else .{ .error_code = res.error_kind orelse "provider_error" },
        .ignored => .ignored,
    };
}

fn toolResultContent(alloc: Allocator, content: ?std.json.Value) Allocator.Error![]u8 {
    const value = content orelse return alloc.dupe(u8, "");
    switch (value) {
        .null => return alloc.dupe(u8, ""),
        .string => |s| return alloc.dupe(u8, s),
        .array => |arr| {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(alloc);
            for (arr.items) |item| {
                switch (item) {
                    .string => |s| try out.appendSlice(alloc, s),
                    .object => |obj| {
                        if (json_util.getString(obj, "text")) |text| {
                            try out.appendSlice(alloc, text);
                        } else {
                            const part = try json_util.stringify(alloc, item);
                            defer alloc.free(part);
                            try out.appendSlice(alloc, part);
                        }
                    },
                    else => {},
                }
            }
            return out.toOwnedSlice(alloc);
        },
        .object => |obj| {
            if (json_util.getString(obj, "text")) |text| return alloc.dupe(u8, text);
            return json_util.stringify(alloc, value);
        },
        else => return json_util.stringify(alloc, value),
    }
}

fn containsAny(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        if (std.mem.indexOf(u8, haystack, needle) != null) return true;
    }
    return false;
}

/// Maps a route tool name to a coarse category so progress labels stay
/// generic and never echo arguments or command text.
fn classifyToolName(name: []const u8) cli_event.ToolKind {
    var lower_buf: [64]u8 = undefined;
    const n = @min(name.len, lower_buf.len);
    for (name[0..n], 0..) |c, i| lower_buf[i] = std.ascii.toLower(c);
    const lower = lower_buf[0..n];
    if (containsAny(lower, &.{ "bash", "shell", "command", "exec", "terminal" })) return .command;
    if (containsAny(lower, &.{ "edit", "write", "patch", "create" })) return .edit;
    return .tool;
}

fn parseAssistant(alloc: Allocator, root: std.json.ObjectMap, out: *std.ArrayList(ClaudeEvent)) ParseError!void {
    const message = json_util.getObject(root, "message") orelse return;
    const content = json_util.getArray(message, "content") orelse return;

    for (content) |block_value| {
        const block = json_util.asObject(block_value) orelse continue;
        const block_type = json_util.getNonEmptyString(block, "type") orelse continue;

        if (std.mem.eql(u8, block_type, "text")) {
            const text = json_util.getNonEmptyString(block, "text") orelse continue;
            const owned = try alloc.dupe(u8, text);
            errdefer alloc.free(owned);
            try out.append(alloc, .{ .text = owned });
        } else if (std.mem.eql(u8, block_type, "tool_use")) {
            const name = json_util.getNonEmptyString(block, "name") orelse continue;
            const id = json_util.getNonEmptyString(block, "id") orelse "";
            const input_json = if (block.get("input")) |input|
                try json_util.argumentsFromValue(alloc, input)
            else
                try alloc.dupe(u8, "{}");
            errdefer alloc.free(input_json);
            const id_owned = try alloc.dupe(u8, id);
            errdefer alloc.free(id_owned);
            const name_owned = try alloc.dupe(u8, name);
            errdefer alloc.free(name_owned);
            try out.append(alloc, .{ .tool_use = .{
                .id = id_owned,
                .name = name_owned,
                .input_json = input_json,
                .kind = classifyToolName(name),
            } });
        }
        // "thinking" and other block types are ignored.
    }
}

fn parseUser(alloc: Allocator, root: std.json.ObjectMap, out: *std.ArrayList(ClaudeEvent)) ParseError!void {
    const message = json_util.getObject(root, "message") orelse return;
    const content = json_util.getArray(message, "content") orelse return;

    for (content) |block_value| {
        const block = json_util.asObject(block_value) orelse continue;
        const block_type = json_util.getNonEmptyString(block, "type") orelse continue;
        if (!std.mem.eql(u8, block_type, "tool_result")) continue;

        const id = json_util.getNonEmptyString(block, "tool_use_id") orelse
            json_util.getNonEmptyString(block, "id") orelse "";
        const ok = if (json_util.getBool(block, "is_error")) |is_error| !is_error else true;
        const text = try toolResultContent(alloc, block.get("content"));
        errdefer alloc.free(text);
        const id_owned = try alloc.dupe(u8, id);
        errdefer alloc.free(id_owned);
        try out.append(alloc, .{ .tool_result = .{
            .id = id_owned,
            .ok = ok,
            .text = text,
        } });
    }
}

fn parseResult(alloc: Allocator, root: std.json.ObjectMap, out: *std.ArrayList(ClaudeEvent)) ParseError!void {
    const subtype = json_util.getNonEmptyString(root, "subtype");
    const is_error = json_util.getBool(root, "is_error");

    const ok = if (is_error) |flag|
        !flag
    else if (subtype) |st|
        !std.mem.startsWith(u8, st, "error")
    else
        true;

    const text: ?[]u8 = if (json_util.getString(root, "result")) |s| try alloc.dupe(u8, s) else null;
    errdefer if (text) |t| alloc.free(t);

    var error_kind: ?[]u8 = null;
    errdefer if (error_kind) |k| alloc.free(k);
    if (!ok) {
        if (subtype) |st| {
            if (!std.mem.eql(u8, st, "success")) {
                error_kind = try alloc.dupe(u8, st);
            }
        }
        if (error_kind == null) {
            if (json_util.getNonEmptyString(root, "error_kind")) |kind| {
                error_kind = try alloc.dupe(u8, kind);
            }
        }
        if (error_kind == null) {
            error_kind = try alloc.dupe(u8, "provider_error");
        }
    }

    try out.append(alloc, .{ .result = .{
        .ok = ok,
        .text = text,
        .error_kind = error_kind,
    } });
}

/// Parses every meaningful event contained in one stream-json line, in order.
/// Events are appended to `out`; on error `out` is left unchanged (any events
/// appended by this call are freed). Blank lines and unknown message types
/// produce no events.
pub fn parseLineInto(alloc: Allocator, line: []const u8, out: *std.ArrayList(ClaudeEvent)) ParseError!void {
    const base_len = out.items.len;
    errdefer {
        for (out.items[base_len..]) |ev| ev.free(alloc);
        out.shrinkRetainingCapacity(base_len);
    }

    var parsed = (try json_util.parseTrimmed(alloc, line)) orelse return;
    defer parsed.deinit();

    const root = json_util.asObject(parsed.value) orelse return;
    const msg_type = json_util.getNonEmptyString(root, "type") orelse return;

    if (std.mem.eql(u8, msg_type, "system")) {
        const subtype = json_util.getString(root, "subtype") orelse return;
        if (!std.mem.eql(u8, subtype, "init")) return;
        const session_id = try json_util.dupeNonEmpty(alloc, json_util.getString(root, "session_id"));
        errdefer if (session_id) |sid| alloc.free(sid);
        try out.append(alloc, .{ .init = .{ .session_id = session_id } });
    } else if (std.mem.eql(u8, msg_type, "assistant")) {
        try parseAssistant(alloc, root, out);
    } else if (std.mem.eql(u8, msg_type, "user")) {
        try parseUser(alloc, root, out);
    } else if (std.mem.eql(u8, msg_type, "result")) {
        try parseResult(alloc, root, out);
    }
}

/// Parses one line and returns its first meaningful event, or `.ignored`.
/// When a line can contain several events (text plus a tool use), use
/// `parseLineInto` instead. Returned strings are owned by the caller;
/// free with `ClaudeEvent.free` or use an arena.
pub fn parseLine(alloc: Allocator, line: []const u8) ParseError!ClaudeEvent {
    var events: std.ArrayList(ClaudeEvent) = .empty;
    defer events.deinit(alloc);
    try parseLineInto(alloc, line, &events);
    if (events.items.len == 0) return .ignored;
    const first = events.items[0];
    for (events.items[1..]) |ev| ev.free(alloc);
    return first;
}

test "encodeUserMessage escapes text and matches the expected envelope" {
    const alloc = std.testing.allocator;
    const out = try encodeUserMessage(alloc, "open \"Notes\"\nplease");
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"open \\\"Notes\\\"\\nplease\"}]}}",
        out,
    );
}

test "parseLine handles system init" {
    const alloc = std.testing.allocator;
    const ev = try parseLine(alloc, "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"sess_1\",\"tools\":[]}");
    defer ev.free(alloc);
    try std.testing.expect(ev == .init);
    try std.testing.expectEqualStrings("sess_1", ev.init.session_id.?);
    try std.testing.expect(toCliEvent(ev) == .ignored);

    const no_session = try parseLine(alloc, "{\"type\":\"system\",\"subtype\":\"init\"}");
    defer no_session.free(alloc);
    try std.testing.expect(no_session == .init);
    try std.testing.expect(no_session.init.session_id == null);

    const other_system = try parseLine(alloc, "{\"type\":\"system\",\"subtype\":\"compact_boundary\"}");
    try std.testing.expect(other_system == .ignored);
}

test "parseLine handles assistant text and tool_use blocks" {
    const alloc = std.testing.allocator;

    const text_ev = try parseLine(alloc, "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Hello \\\"there\\\"\"}]}}");
    defer text_ev.free(alloc);
    try std.testing.expect(text_ev == .text);
    try std.testing.expectEqualStrings("Hello \"there\"", text_ev.text);
    const mapped = toCliEvent(text_ev);
    try std.testing.expect(mapped == .text_delta);
    try std.testing.expectEqualStrings("Hello \"there\"", mapped.text_delta);

    const tool_ev = try parseLine(alloc, "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"screen_read\",\"input\":{\"app\":\"Notes\"}}]}}");
    defer tool_ev.free(alloc);
    try std.testing.expect(tool_ev == .tool_use);
    try std.testing.expectEqualStrings("tu_1", tool_ev.tool_use.id);
    try std.testing.expectEqualStrings("screen_read", tool_ev.tool_use.name);
    try std.testing.expectEqualStrings("{\"app\":\"Notes\"}", tool_ev.tool_use.input_json);
    try std.testing.expect(toCliEvent(tool_ev) == .tool_call);

    const shell_ev = try parseLine(alloc, "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"tu_sh\",\"name\":\"Bash\",\"input\":{\"command\":\"ls\"}}]}}");
    defer shell_ev.free(alloc);
    try std.testing.expectEqual(cli_event.ToolKind.command, shell_ev.tool_use.kind);
    const edit_ev = try parseLine(alloc, "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"tu_ed\",\"name\":\"Edit\",\"input\":{}}]}}");
    defer edit_ev.free(alloc);
    try std.testing.expectEqual(cli_event.ToolKind.edit, edit_ev.tool_use.kind);

    // Missing input defaults to an empty object; blocks without a name are skipped.
    const no_input = try parseLine(alloc, "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"tu_2\",\"name\":\"wait\"}]}}");
    defer no_input.free(alloc);
    try std.testing.expectEqualStrings("{}", no_input.tool_use.input_json);

    const nameless = try parseLine(alloc, "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"tu_3\"}]}}");
    try std.testing.expect(nameless == .ignored);
}

test "parseLineInto emits every block of a mixed assistant message in order" {
    const alloc = std.testing.allocator;
    const line = "{\"type\":\"assistant\",\"message\":{\"content\":[" ++
        "{\"type\":\"thinking\",\"thinking\":\"...\"}," ++
        "{\"type\":\"text\",\"text\":\"Opening \"}," ++
        "{\"type\":\"text\",\"text\":\"Notes\"}," ++
        "{\"type\":\"tool_use\",\"id\":\"tu_9\",\"name\":\"app_open\",\"input\":{\"name\":\"Notes\"}}" ++
        "]}}";

    var events: std.ArrayList(ClaudeEvent) = .empty;
    defer {
        for (events.items) |ev| ev.free(alloc);
        events.deinit(alloc);
    }
    try parseLineInto(alloc, line, &events);
    try std.testing.expectEqual(@as(usize, 3), events.items.len);
    try std.testing.expectEqualStrings("Opening ", events.items[0].text);
    try std.testing.expectEqualStrings("Notes", events.items[1].text);
    try std.testing.expectEqualStrings("app_open", events.items[2].tool_use.name);

    // parseLine returns only the first block and frees the rest cleanly.
    const first = try parseLine(alloc, line);
    defer first.free(alloc);
    try std.testing.expect(first == .text);
    try std.testing.expectEqualStrings("Opening ", first.text);
}

test "parseLine handles tool_result blocks with text or block content" {
    const alloc = std.testing.allocator;

    const plain = try parseLine(alloc, "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"tu_1\",\"is_error\":false,\"content\":\"Screen: Notes\"}]}}");
    defer plain.free(alloc);
    try std.testing.expect(plain == .tool_result);
    try std.testing.expect(plain.tool_result.ok);
    try std.testing.expectEqualStrings("tu_1", plain.tool_result.id);
    try std.testing.expectEqualStrings("Screen: Notes", plain.tool_result.text);

    const blocks = try parseLine(alloc, "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"tu_2\",\"is_error\":true,\"content\":[{\"type\":\"text\",\"text\":\"first \"},{\"type\":\"text\",\"text\":\"second\"}]}]}}");
    defer blocks.free(alloc);
    try std.testing.expect(blocks == .tool_result);
    try std.testing.expect(!blocks.tool_result.ok);
    try std.testing.expectEqualStrings("first second", blocks.tool_result.text);

    const missing_content = try parseLine(alloc, "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"tu_3\"}]}}");
    defer missing_content.free(alloc);
    try std.testing.expect(missing_content == .tool_result);
    try std.testing.expect(missing_content.tool_result.ok);
    try std.testing.expectEqualStrings("", missing_content.tool_result.text);

    const mapped = toCliEvent(blocks);
    try std.testing.expect(mapped == .tool_result);
    try std.testing.expect(!mapped.tool_result.ok);
}

test "parseLine handles result success and error subtypes" {
    const alloc = std.testing.allocator;

    const ok_ev = try parseLine(alloc, "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"Done.\"}");
    defer ok_ev.free(alloc);
    try std.testing.expect(ok_ev == .result);
    try std.testing.expect(ok_ev.result.ok);
    try std.testing.expectEqualStrings("Done.", ok_ev.result.text.?);
    try std.testing.expect(ok_ev.result.error_kind == null);
    try std.testing.expect(toCliEvent(ok_ev) == .turn_done);

    const err_ev = try parseLine(alloc, "{\"type\":\"result\",\"subtype\":\"error_max_turns\",\"is_error\":true,\"result\":\"too many turns\"}");
    defer err_ev.free(alloc);
    try std.testing.expect(err_ev == .result);
    try std.testing.expect(!err_ev.result.ok);
    try std.testing.expectEqualStrings("error_max_turns", err_ev.result.error_kind.?);
    const mapped = toCliEvent(err_ev);
    try std.testing.expect(mapped == .error_code);
    try std.testing.expectEqualStrings("error_max_turns", mapped.error_code);

    // is_error true without a useful subtype still yields a code.
    const bare_err = try parseLine(alloc, "{\"type\":\"result\",\"is_error\":true}");
    defer bare_err.free(alloc);
    try std.testing.expect(!bare_err.result.ok);
    try std.testing.expectEqualStrings("provider_error", bare_err.result.error_kind.?);

    // subtype alone decides when is_error is absent.
    const subtype_err = try parseLine(alloc, "{\"type\":\"result\",\"subtype\":\"error_during_execution\"}");
    defer subtype_err.free(alloc);
    try std.testing.expect(!subtype_err.result.ok);
    try std.testing.expect(subtype_err.result.text == null);
}

test "parseLine tolerates unknown types, missing fields and junk" {
    const alloc = std.testing.allocator;

    try std.testing.expect((try parseLine(alloc, "{\"type\":\"stream_event\",\"event\":{}}")) == .ignored);
    try std.testing.expect((try parseLine(alloc, "{\"no_type\":true}")) == .ignored);
    try std.testing.expect((try parseLine(alloc, "{\"type\":\"assistant\"}")) == .ignored);
    try std.testing.expect((try parseLine(alloc, "{\"type\":\"assistant\",\"message\":{\"content\":\"plain\"}}")) == .ignored);
    try std.testing.expect((try parseLine(alloc, "[]")) == .ignored);
    try std.testing.expect((try parseLine(alloc, "  ")) == .ignored);

    try std.testing.expectError(error.InvalidJson, parseLine(alloc, "garbage"));
    try std.testing.expectError(error.InvalidJson, parseLine(alloc, "{\"type\":\"assistant\""));
}

test "parseLineInto leaves the output untouched on a parse error" {
    const alloc = std.testing.allocator;
    var events: std.ArrayList(ClaudeEvent) = .empty;
    defer events.deinit(alloc);
    try std.testing.expectError(error.InvalidJson, parseLineInto(alloc, "{broken", &events));
    try std.testing.expectEqual(@as(usize, 0), events.items.len);
}
