//! Anthropic Messages API: request building, SSE parsing and the streaming
//! call through std.http.Client.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const http = @import("http.zig");
const json = @import("../json.zig");
const catalog = @import("../catalog.zig");

pub const default_base_url = "https://api.anthropic.com";
pub const api_version = "2023-06-01";

pub fn endpointUrl(alloc: Allocator, base_url: []const u8) ![]u8 {
    const base = if (base_url.len == 0) default_base_url else base_url;
    var trimmed = base;
    while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') trimmed = trimmed[0 .. trimmed.len - 1];
    if (std.mem.endsWith(u8, trimmed, "/messages")) return alloc.dupe(u8, trimmed);
    if (std.mem.endsWith(u8, trimmed, "/v1")) return std.fmt.allocPrint(alloc, "{s}/messages", .{trimmed});
    return std.fmt.allocPrint(alloc, "{s}/v1/messages", .{trimmed});
}

fn normalizedArguments(alloc: Allocator, raw: []const u8) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return alloc.dupe(u8, "{}");
    defer parsed.deinit();
    return switch (parsed.value) {
        .object => std.json.Stringify.valueAlloc(alloc, parsed.value, .{}),
        else => alloc.dupe(u8, "{}"),
    };
}

const MessageWriter = struct {
    b: *json.Builder,
    any_message: bool = false,
    open_role: ?[]const u8 = null,

    fn addBlock(self: *MessageWriter, role: []const u8) !void {
        if (self.open_role) |current| {
            if (std.mem.eql(u8, current, role)) {
                try self.b.byte(',');
                return;
            }
            try self.b.add("]}");
        }
        if (self.any_message) try self.b.byte(',');
        try self.b.add("{\"role\":\"");
        try self.b.add(role);
        try self.b.add("\",\"content\":[");
        self.any_message = true;
        self.open_role = role;
    }

    fn close(self: *MessageWriter) !void {
        if (self.open_role != null) {
            try self.b.add("]}");
            self.open_role = null;
        }
    }
};

/// Builds the JSON body for `POST {base}/v1/messages`. Consecutive messages
/// with the same role are merged, so every tool result in a round ends up in
/// one user message with `tool_result` blocks.
pub fn buildRequest(alloc: Allocator, config: types.Config, system_prompt: []const u8, messages: []const types.Message) ![]u8 {
    const tools_json = try catalog.anthropicToolsJson(alloc);
    defer alloc.free(tools_json);

    var b = json.Builder.init(alloc);
    defer b.deinit();
    try b.byte('{');
    try b.fieldStr("model", config.model);
    try b.byte(',');
    try b.fieldInt("max_tokens", 1024);
    try b.add(",\"stream\":true,");
    try b.key("system");
    try b.str(system_prompt);
    try b.byte(',');
    try b.key("messages");
    try b.byte('[');

    var mw = MessageWriter{ .b = &b };
    for (messages) |m| {
        switch (m.role) {
            .user => {
                try mw.addBlock("user");
                try b.add("{\"type\":\"text\",\"text\":");
                try b.str(m.text);
                try b.byte('}');
            },
            .assistant => {
                try mw.addBlock("assistant");
                var wrote_any = false;
                if (m.text.len > 0) {
                    try b.add("{\"type\":\"text\",\"text\":");
                    try b.str(m.text);
                    try b.byte('}');
                    wrote_any = true;
                }
                for (m.tool_calls) |tc| {
                    if (wrote_any) try b.byte(',');
                    wrote_any = true;
                    const input = try normalizedArguments(alloc, tc.arguments);
                    defer alloc.free(input);
                    try b.add("{\"type\":\"tool_use\",\"id\":");
                    try b.str(tc.id);
                    try b.add(",\"name\":");
                    try b.str(tc.name);
                    try b.add(",\"input\":");
                    try b.add(input);
                    try b.byte('}');
                }
                if (!wrote_any) {
                    // Anthropic rejects empty assistant content; keep a blank
                    // text block if the model sent nothing at all.
                    try b.add("{\"type\":\"text\",\"text\":\"\"}");
                }
            },
            .tool => {
                try mw.addBlock("user");
                try b.add("{\"type\":\"tool_result\",\"tool_use_id\":");
                try b.str(m.tool_call_id);
                try b.add(",\"content\":");
                if (m.image) |img| {
                    try b.add("[{\"type\":\"text\",\"text\":");
                    try b.str(m.text);
                    try b.add("},{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":");
                    try b.str(img.mime);
                    try b.add(",\"data\":");
                    try b.str(img.base64);
                    try b.add("}}]");
                } else {
                    try b.str(m.text);
                }
                if (m.is_error) try b.add(",\"is_error\":true");
                try b.byte('}');
            },
        }
    }
    try mw.close();
    try b.add("],");
    try b.key("tools");
    try b.add(tools_json);
    try b.byte('}');
    return b.finish();
}

// --- SSE stream parser ------------------------------------------------------

pub const Stream = struct {
    gpa: Allocator,
    text: std.ArrayList(u8) = .empty,
    blocks: std.ArrayList(Block) = .empty,
    done: bool = false,

    pub const BlockKind = enum { text, tool_use, other };

    pub const Block = struct {
        index: usize,
        kind: BlockKind = .other,
        id: ?[]u8 = null,
        name: ?[]u8 = null,
        input: std.ArrayList(u8) = .empty,
    };

    pub fn init(gpa: Allocator) Stream {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Stream) void {
        self.text.deinit(self.gpa);
        for (self.blocks.items) |*block| {
            if (block.id) |v| self.gpa.free(v);
            if (block.name) |v| self.gpa.free(v);
            block.input.deinit(self.gpa);
        }
        self.blocks.deinit(self.gpa);
        self.* = undefined;
    }

    fn findBlock(self: *Stream, index: usize) ?*Block {
        for (self.blocks.items) |*block| {
            if (block.index == index) return block;
        }
        return null;
    }

    fn getOrCreateBlock(self: *Stream, index: usize) types.Error!*Block {
        if (self.findBlock(index)) |block| return block;
        try self.blocks.append(self.gpa, .{ .index = index });
        return &self.blocks.items[self.blocks.items.len - 1];
    }

    pub fn feedLine(
        self: *Stream,
        line: []const u8,
        on_delta: ?types.DeltaFn,
        on_delta_ctx: ?*anyopaque,
    ) types.Error!void {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) return;
        if (trimmed[0] == ':') return;
        if (std.mem.startsWith(u8, trimmed, "data:")) {
            const payload = std.mem.trimStart(u8, trimmed["data:".len..], " ");
            if (payload.len == 0) return;
            try self.handleJson(payload, on_delta, on_delta_ctx);
            return;
        }
        if (trimmed[0] == '{') {
            try self.handleJson(trimmed, on_delta, on_delta_ctx);
        }
        // `event:` and other SSE fields are ignored; the JSON carries `type`.
    }

    fn handleJson(
        self: *Stream,
        payload: []const u8,
        on_delta: ?types.DeltaFn,
        on_delta_ctx: ?*anyopaque,
    ) types.Error!void {
        var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, payload, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ProviderError,
        };
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |o| o,
            else => return error.ProviderError,
        };

        const typ = if (root.get("type")) |tv| switch (tv) {
            .string => |s| s,
            else => "",
        } else "";

        if (std.mem.eql(u8, typ, "error")) return error.ProviderError;
        if (std.mem.eql(u8, typ, "message_stop")) {
            self.done = true;
            return;
        }
        if (std.mem.eql(u8, typ, "content_block_start")) {
            const index = intField(root, "index") orelse 0;
            const cb_val = root.get("content_block") orelse return;
            const cb = switch (cb_val) {
                .object => |o| o,
                else => return,
            };
            const block = try self.getOrCreateBlock(index);
            const btyp = if (cb.get("type")) |tv| switch (tv) {
                .string => |s| s,
                else => "",
            } else "";
            if (std.mem.eql(u8, btyp, "tool_use")) {
                block.kind = .tool_use;
                if (cb.get("id")) |iv| switch (iv) {
                    .string => |s| {
                        if (block.id) |old| self.gpa.free(old);
                        block.id = try self.gpa.dupe(u8, s);
                    },
                    else => {},
                };
                if (cb.get("name")) |nv| switch (nv) {
                    .string => |s| {
                        if (block.name) |old| self.gpa.free(old);
                        block.name = try self.gpa.dupe(u8, s);
                    },
                    else => {},
                };
                if (cb.get("input")) |inv| {
                    if (inv == .object and inv.object.count() > 0) {
                        const raw = std.json.Stringify.valueAlloc(self.gpa, inv, .{}) catch return error.OutOfMemory;
                        defer self.gpa.free(raw);
                        try block.input.appendSlice(self.gpa, raw);
                    }
                }
            } else if (std.mem.eql(u8, btyp, "text")) {
                block.kind = .text;
                if (cb.get("text")) |tv| switch (tv) {
                    .string => |s| if (s.len > 0) {
                        try self.text.appendSlice(self.gpa, s);
                        if (on_delta) |cb_fn| cb_fn(on_delta_ctx, s);
                    },
                    else => {},
                };
            } else {
                block.kind = .other;
            }
            return;
        }
        if (std.mem.eql(u8, typ, "content_block_delta")) {
            const index = intField(root, "index") orelse 0;
            const dv = root.get("delta") orelse return;
            const delta = switch (dv) {
                .object => |o| o,
                else => return,
            };
            const dtyp = if (delta.get("type")) |tv| switch (tv) {
                .string => |s| s,
                else => "",
            } else "";
            if (std.mem.eql(u8, dtyp, "text_delta")) {
                if (delta.get("text")) |tv| switch (tv) {
                    .string => |s| if (s.len > 0) {
                        try self.text.appendSlice(self.gpa, s);
                        if (on_delta) |cb_fn| cb_fn(on_delta_ctx, s);
                    },
                    else => {},
                };
            } else if (std.mem.eql(u8, dtyp, "input_json_delta")) {
                if (delta.get("partial_json")) |pv| switch (pv) {
                    .string => |s| {
                        const block = try self.getOrCreateBlock(index);
                        block.kind = .tool_use;
                        try block.input.appendSlice(self.gpa, s);
                    },
                    else => {},
                };
            }
            return;
        }
        if (typ.len == 0) {
            // Full (non-streamed) Messages response fallback.
            if (root.get("content")) |cv| {
                const blocks = switch (cv) {
                    .array => |a| a,
                    else => return,
                };
                for (blocks.items, 0..) |item, pos| {
                    const obj = switch (item) {
                        .object => |o| o,
                        else => continue,
                    };
                    const btyp = if (obj.get("type")) |tv| switch (tv) {
                        .string => |s| s,
                        else => "",
                    } else "";
                    if (std.mem.eql(u8, btyp, "text")) {
                        if (obj.get("text")) |tv| switch (tv) {
                            .string => |s| {
                                try self.text.appendSlice(self.gpa, s);
                                if (on_delta) |cb_fn| cb_fn(on_delta_ctx, s);
                            },
                            else => {},
                        };
                    } else if (std.mem.eql(u8, btyp, "tool_use")) {
                        const block = try self.getOrCreateBlock(pos);
                        block.kind = .tool_use;
                        if (obj.get("id")) |iv| switch (iv) {
                            .string => |s| block.id = try self.gpa.dupe(u8, s),
                            else => {},
                        };
                        if (obj.get("name")) |nv| switch (nv) {
                            .string => |s| block.name = try self.gpa.dupe(u8, s),
                            else => {},
                        };
                        if (obj.get("input")) |inv| {
                            if (inv == .object and inv.object.count() > 0) {
                                const raw = std.json.Stringify.valueAlloc(self.gpa, inv, .{}) catch return error.OutOfMemory;
                                defer self.gpa.free(raw);
                                try block.input.appendSlice(self.gpa, raw);
                            }
                        }
                    }
                }
                self.done = true;
            }
        }
    }

    fn intField(obj: std.json.ObjectMap, key: []const u8) ?usize {
        const v = obj.get(key) orelse return null;
        return switch (v) {
            .integer => |i| if (i >= 0) @intCast(i) else null,
            .float => |f| if (f >= 0 and f == @trunc(f)) @intFromFloat(f) else null,
            else => null,
        };
    }

    pub fn finish(self: *Stream, arena: Allocator) types.Error!types.Response {
        var i: usize = 1;
        while (i < self.blocks.items.len) : (i += 1) {
            const item = self.blocks.items[i];
            var j = i;
            while (j > 0 and self.blocks.items[j - 1].index > item.index) : (j -= 1) {
                self.blocks.items[j] = self.blocks.items[j - 1];
            }
            self.blocks.items[j] = item;
        }

        var tool_count: usize = 0;
        for (self.blocks.items) |block| {
            if (block.kind == .tool_use) tool_count += 1;
        }
        const tool_calls = try arena.alloc(types.ToolCall, tool_count);
        var out_idx: usize = 0;
        for (self.blocks.items) |block| {
            if (block.kind != .tool_use) continue;
            const id = if (block.id) |v|
                try arena.dupe(u8, v)
            else
                try std.fmt.allocPrint(arena, "call_{d}", .{out_idx});
            const name = if (block.name) |v| try arena.dupe(u8, v) else "";
            const raw_args = std.mem.trim(u8, block.input.items, " \t\r\n");
            const arguments = if (raw_args.len == 0)
                try arena.dupe(u8, "{}")
            else
                try normalizedArguments(arena, raw_args);
            tool_calls[out_idx] = .{ .id = id, .name = name, .arguments = arguments };
            out_idx += 1;
        }
        return .{
            .text = try arena.dupe(u8, self.text.items),
            .tool_calls = tool_calls,
        };
    }
};

const SinkState = struct {
    stream: *Stream,
    on_delta: ?types.DeltaFn,
    on_delta_ctx: ?*anyopaque,
};

fn onHttpLine(ctx: *anyopaque, line: []const u8) types.Error!void {
    const st: *SinkState = @ptrCast(@alignCast(ctx));
    try st.stream.feedLine(line, st.on_delta, st.on_delta_ctx);
}

pub fn stream(ctx: *const types.Context) types.Error!types.Response {
    try http.validateConfig(ctx.config);

    const url = endpointUrl(ctx.alloc, ctx.config.base_url) catch return error.OutOfMemory;
    const body = buildRequest(ctx.alloc, ctx.config, ctx.system_prompt, ctx.messages) catch return error.OutOfMemory;
    const headers = [_]std.http.Header{
        .{ .name = "x-api-key", .value = ctx.config.api_key },
        .{ .name = "anthropic-version", .value = api_version },
        .{ .name = "accept", .value = "text/event-stream" },
    };

    var stream_state = Stream.init(ctx.alloc);
    defer stream_state.deinit();
    var sink_state = SinkState{
        .stream = &stream_state,
        .on_delta = ctx.on_delta,
        .on_delta_ctx = ctx.on_delta_ctx,
    };
    try http.postJsonStream(
        ctx.client,
        url,
        &headers,
        body,
        ctx.cancel_ctx,
        ctx.should_cancel,
        .{ .ctx = @ptrCast(&sink_state), .on_line = onHttpLine },
    );
    return stream_state.finish(ctx.alloc);
}

// --- tests ------------------------------------------------------------------

test "anthropic request converts messages, tool calls, tool results and images" {
    const gpa = std.testing.allocator;
    const image = types.Image{ .mime = "image/png", .base64 = "BBBB", .width = 8, .height = 6, .scale = 1 };
    const messages = [_]types.Message{
        .{ .role = .user, .text = "do it" },
        .{ .role = .assistant, .text = "", .tool_calls = &.{
            .{ .id = "toolu_1", .name = "screen_read", .arguments = "{}" },
            .{ .id = "toolu_2", .name = "screen_shot", .arguments = "{\"region\":{\"x\":1,\"y\":2,\"w\":3,\"h\":4}}" },
        } },
        .{ .role = .tool, .tool_call_id = "toolu_1", .tool_name = "screen_read", .text = "Screen: Demo" },
        .{ .role = .tool, .tool_call_id = "toolu_2", .tool_name = "screen_shot", .text = "Screenshot attached (8 x 6 px, scale 1; divide pixels by scale for screen points.)", .image = image },
        .{ .role = .user, .text = "next" },
    };
    const config = types.Config{ .kind = .anthropic, .model = "claude-test", .api_key = "k" };
    const body = try buildRequest(gpa, config, "SYSTEM", &messages);
    defer gpa.free(body);

    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("claude-test", root.get("model").?.string);
    try std.testing.expect(root.get("stream").?.bool);
    try std.testing.expect(root.get("max_tokens").?.integer > 0);
    try std.testing.expectEqualStrings("SYSTEM", root.get("system").?.string);
    const tools = root.get("tools").?.array;
    try std.testing.expectEqual(catalog.tools.len, tools.items.len);
    const first_tool = tools.items[0].object;
    try std.testing.expect(first_tool.get("input_schema") != null);

    const msgs = root.get("messages").?.array;
    // user, assistant (text+2 tool_use), user (2 tool_result), user merged? last user merges with tool results -> 3 messages total.
    try std.testing.expectEqual(@as(usize, 3), msgs.items.len);
    try std.testing.expectEqualStrings("user", msgs.items[0].object.get("role").?.string);
    const asst = msgs.items[1].object;
    try std.testing.expectEqualStrings("assistant", asst.get("role").?.string);
    const asst_blocks = asst.get("content").?.array;
    try std.testing.expectEqual(@as(usize, 2), asst_blocks.items.len);
    const tu0 = asst_blocks.items[0].object;
    try std.testing.expectEqualStrings("tool_use", tu0.get("type").?.string);
    try std.testing.expectEqualStrings("toolu_1", tu0.get("id").?.string);
    try std.testing.expectEqualStrings("screen_read", tu0.get("name").?.string);
    const tu1 = asst_blocks.items[1].object;
    const tu1_input = try std.json.Stringify.valueAlloc(gpa, tu1.get("input").?, .{});
    defer gpa.free(tu1_input);
    try std.testing.expectEqualStrings("{\"region\":{\"x\":1,\"y\":2,\"w\":3,\"h\":4}}", tu1_input);

    const user_results = msgs.items[2].object;
    try std.testing.expectEqualStrings("user", user_results.get("role").?.string);
    const result_blocks = user_results.get("content").?.array;
    try std.testing.expectEqual(@as(usize, 3), result_blocks.items.len);
    const tr0 = result_blocks.items[0].object;
    try std.testing.expectEqualStrings("tool_result", tr0.get("type").?.string);
    try std.testing.expectEqualStrings("toolu_1", tr0.get("tool_use_id").?.string);
    try std.testing.expectEqualStrings("Screen: Demo", tr0.get("content").?.string);
    const tr1 = result_blocks.items[1].object;
    const content = tr1.get("content").?.array;
    try std.testing.expectEqualStrings("text", content.items[0].object.get("type").?.string);
    const img = content.items[1].object;
    try std.testing.expectEqualStrings("image", img.get("type").?.string);
    const source = img.get("source").?.object;
    try std.testing.expectEqualStrings("base64", source.get("type").?.string);
    try std.testing.expectEqualStrings("image/png", source.get("media_type").?.string);
    try std.testing.expectEqualStrings("BBBB", source.get("data").?.string);
    const last = result_blocks.items[2].object;
    try std.testing.expectEqualStrings("text", last.get("type").?.string);
    try std.testing.expectEqualStrings("next", last.get("text").?.string);
}

test "anthropic endpoint url" {
    const gpa = std.testing.allocator;
    const a = try endpointUrl(gpa, "");
    defer gpa.free(a);
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages", a);
    const b = try endpointUrl(gpa, "https://api.anthropic.com/");
    defer gpa.free(b);
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages", b);
    const c = try endpointUrl(gpa, "https://proxy.test/v1");
    defer gpa.free(c);
    try std.testing.expectEqualStrings("https://proxy.test/v1/messages", c);
}

fn collectDelta(ctx: ?*anyopaque, delta: []const u8) void {
    const list: *std.ArrayList(u8) = @ptrCast(@alignCast(ctx.?));
    list.appendSlice(std.testing.allocator, delta) catch {};
}

test "anthropic SSE parser handles text, tool_use json deltas and message_stop" {
    var parser = Stream.init(std.testing.allocator);
    defer parser.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(std.testing.allocator);

    const lines = [_][]const u8{
        "event: message_start",
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\"}}",
        "",
        "event: content_block_start",
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
        "event: content_block_delta",
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi \"}}",
        "event: content_block_delta",
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"there\"}}",
        "event: content_block_start",
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_9\",\"name\":\"ui_keys\",\"input\":{}}}",
        "event: content_block_delta",
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"keys\\\":\"}}",
        "event: content_block_delta",
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"return\\\"}\"}}",
        "event: content_block_stop",
        "data: {\"type\":\"content_block_stop\",\"index\":1}",
        "event: message_delta",
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}",
        "event: message_stop",
        "data: {\"type\":\"message_stop\"}",
    };
    for (lines) |line| try parser.feedLine(line, collectDelta, &deltas);
    try std.testing.expect(parser.done);
    try std.testing.expectEqualStrings("Hi there", deltas.items);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const resp = try parser.finish(arena.allocator());
    try std.testing.expectEqualStrings("Hi there", resp.text);
    try std.testing.expectEqual(@as(usize, 1), resp.tool_calls.len);
    try std.testing.expectEqualStrings("toolu_9", resp.tool_calls[0].id);
    try std.testing.expectEqualStrings("ui_keys", resp.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"keys\":\"return\"}", resp.tool_calls[0].arguments);
}

test "anthropic parser ignores ping, catches errors and handles plain json" {
    var s = Stream.init(std.testing.allocator);
    defer s.deinit();
    try s.feedLine("data: {\"type\":\"ping\"}", null, null);
    try std.testing.expectError(error.ProviderError, s.feedLine("data: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"x\"}}", null, null));
    try std.testing.expectError(error.ProviderError, s.feedLine("data: {broken", null, null));

    var plain = Stream.init(std.testing.allocator);
    defer plain.deinit();
    try plain.feedLine(
        "{\"content\":[{\"type\":\"text\",\"text\":\"Done.\"},{\"type\":\"tool_use\",\"id\":\"toolu_x\",\"name\":\"clipboard_get\",\"input\":{}}]}",
        null,
        null,
    );
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const resp = try plain.finish(arena.allocator());
    try std.testing.expectEqualStrings("Done.", resp.text);
    try std.testing.expectEqual(@as(usize, 1), resp.tool_calls.len);
    try std.testing.expectEqualStrings("toolu_x", resp.tool_calls[0].id);
    try std.testing.expectEqualStrings("{}", resp.tool_calls[0].arguments);
}
