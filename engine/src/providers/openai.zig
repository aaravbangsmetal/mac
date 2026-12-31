//! OpenAI-compatible chat completions: request building, SSE parsing and the
//! streaming call through std.http.Client.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const http = @import("http.zig");
const json = @import("../json.zig");
const catalog = @import("../catalog.zig");

pub const default_base_url = "https://api.openai.com/v1";
pub const grok_default_base_url = "https://api.x.ai/v1";

pub fn defaultBaseUrl(kind: types.ProviderKind) []const u8 {
    return if (kind == .grok) grok_default_base_url else default_base_url;
}

pub fn endpointUrlFor(alloc: Allocator, base_url: []const u8, default_base: []const u8) ![]u8 {
    const base = if (base_url.len == 0) default_base else base_url;
    var trimmed = base;
    while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') trimmed = trimmed[0 .. trimmed.len - 1];
    if (std.mem.endsWith(u8, trimmed, "/chat/completions")) return alloc.dupe(u8, trimmed);
    return std.fmt.allocPrint(alloc, "{s}/chat/completions", .{trimmed});
}

pub fn endpointUrl(alloc: Allocator, base_url: []const u8) ![]u8 {
    return endpointUrlFor(alloc, base_url, default_base_url);
}

/// Builds the JSON body for `POST {base}/chat/completions`.
pub fn buildRequest(alloc: Allocator, config: types.Config, system_prompt: []const u8, messages: []const types.Message) ![]u8 {
    const tools_json = try catalog.openaiToolsJson(alloc);
    defer alloc.free(tools_json);

    var b = json.Builder.init(alloc);
    defer b.deinit();
    try b.byte('{');
    try b.fieldStr("model", config.model);
    try b.add(",\"stream\":true,");
    try b.key("messages");
    try b.byte('[');

    try b.add("{\"role\":\"system\",\"content\":");
    try b.str(system_prompt);
    try b.byte('}');

    for (messages) |m| {
        try b.byte(',');
        switch (m.role) {
            .user => {
                try b.add("{\"role\":\"user\",\"content\":");
                try b.str(m.text);
                try b.byte('}');
            },
            .assistant => {
                try b.add("{\"role\":\"assistant\"");
                if (m.text.len > 0 or m.tool_calls.len == 0) {
                    try b.add(",\"content\":");
                    try b.str(m.text);
                }
                if (m.tool_calls.len > 0) {
                    try b.add(",\"tool_calls\":[");
                    for (m.tool_calls, 0..) |tc, i| {
                        if (i != 0) try b.byte(',');
                        try b.add("{\"id\":");
                        try b.str(tc.id);
                        try b.add(",\"type\":\"function\",\"function\":{\"name\":");
                        try b.str(tc.name);
                        try b.add(",\"arguments\":");
                        try b.str(tc.arguments);
                        try b.add("}}");
                    }
                    try b.byte(']');
                }
                try b.byte('}');
            },
            .tool => {
                try b.add("{\"role\":\"tool\",\"tool_call_id\":");
                try b.str(m.tool_call_id);
                try b.add(",\"content\":");
                try b.str(m.text);
                try b.byte('}');
                if (m.image) |img| {
                    // OpenAI-compatible vision input: user message with a data URL.
                    try b.add(",{\"role\":\"user\",\"content\":[{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:");
                    try b.add(img.mime);
                    try b.add(";base64,");
                    try b.add(img.base64);
                    try b.add("\"}}]}");
                }
            },
        }
    }

    try b.add("],");
    try b.key("tools");
    try b.add(tools_json);
    try b.byte(',');
    try b.fieldStr("tool_choice", "auto");
    try b.byte('}');
    return b.finish();
}

// --- SSE stream parser ------------------------------------------------------

pub const Stream = struct {
    gpa: Allocator,
    text: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(PartialCall) = .empty,
    finish_reason: ?[]u8 = null,
    done: bool = false,

    pub const PartialCall = struct {
        index: usize,
        id: ?[]u8 = null,
        name: ?[]u8 = null,
        arguments: std.ArrayList(u8) = .empty,
    };

    pub fn init(gpa: Allocator) Stream {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Stream) void {
        self.text.deinit(self.gpa);
        for (self.calls.items) |*call| {
            if (call.id) |v| self.gpa.free(v);
            if (call.name) |v| self.gpa.free(v);
            call.arguments.deinit(self.gpa);
        }
        self.calls.deinit(self.gpa);
        if (self.finish_reason) |v| self.gpa.free(v);
        self.* = undefined;
    }

    /// Feeds one line from the HTTP stream. Handles `data: ...` SSE lines and
    /// (as a fallback for providers that ignore stream:true) a full JSON body.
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
            if (std.mem.eql(u8, payload, "[DONE]")) {
                self.done = true;
                return;
            }
            try self.handleJson(payload, on_delta, on_delta_ctx);
            return;
        }
        if (trimmed[0] == '{') {
            try self.handleJson(trimmed, on_delta, on_delta_ctx);
        }
        // Other SSE fields (event:, id:, retry:) are ignored.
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
        if (root.get("error")) |ev| {
            if (ev != .null) return error.ProviderError;
        }
        const choices_val = root.get("choices") orelse return;
        const choices = switch (choices_val) {
            .array => |a| a,
            else => return,
        };
        for (choices.items) |choice_val| {
            const choice = switch (choice_val) {
                .object => |o| o,
                else => continue,
            };
            if (choice.get("finish_reason")) |fr| {
                switch (fr) {
                    .string => |s| {
                        if (self.finish_reason) |old| self.gpa.free(old);
                        self.finish_reason = try self.gpa.dupe(u8, s);
                    },
                    else => {},
                }
            }
            if (choice.get("delta")) |delta| {
                if (delta == .object) try self.applyMessage(delta.object, true, on_delta, on_delta_ctx, 0);
            }
            if (choice.get("message")) |msg| {
                if (msg == .object) try self.applyMessage(msg.object, false, on_delta, on_delta_ctx, 0);
            }
        }
    }

    fn applyMessage(
        self: *Stream,
        obj: std.json.ObjectMap,
        is_delta: bool,
        on_delta: ?types.DeltaFn,
        on_delta_ctx: ?*anyopaque,
        default_call_index: usize,
    ) types.Error!void {
        _ = is_delta;
        if (obj.get("content")) |content| {
            switch (content) {
                .string => |s| {
                    if (s.len > 0) {
                        try self.text.appendSlice(self.gpa, s);
                        if (on_delta) |cb| cb(on_delta_ctx, s);
                    }
                },
                else => {},
            }
        }
        const tcs_val = obj.get("tool_calls") orelse return;
        const tcs = switch (tcs_val) {
            .array => |a| a,
            else => return,
        };
        for (tcs.items, 0..) |tc_val, pos| {
            const tc = switch (tc_val) {
                .object => |o| o,
                else => continue,
            };
            var index: usize = default_call_index + pos;
            if (tc.get("index")) |idx| {
                switch (idx) {
                    .integer => |n| if (n >= 0) {
                        index = @intCast(n);
                    },
                    .float => |f| if (f >= 0 and f == @trunc(f)) {
                        index = @intFromFloat(f);
                    },
                    else => {},
                }
            }
            const call = try self.findOrCreateCall(index);
            if (tc.get("id")) |idv| {
                switch (idv) {
                    .string => |s| if (s.len > 0) {
                        if (call.id) |old| self.gpa.free(old);
                        call.id = try self.gpa.dupe(u8, s);
                    },
                    else => {},
                }
            }
            if (tc.get("function")) |fnv| {
                const fn_obj = switch (fnv) {
                    .object => |o| o,
                    else => continue,
                };
                if (fn_obj.get("name")) |nv| {
                    switch (nv) {
                        .string => |s| if (s.len > 0) {
                            if (call.name) |old| {
                                const merged = try std.mem.concat(self.gpa, u8, &.{ old, s });
                                self.gpa.free(old);
                                call.name = merged;
                            } else {
                                call.name = try self.gpa.dupe(u8, s);
                            }
                        },
                        else => {},
                    }
                }
                if (fn_obj.get("arguments")) |av| {
                    switch (av) {
                        .string => |s| try call.arguments.appendSlice(self.gpa, s),
                        else => {},
                    }
                }
            }
        }
    }

    fn findOrCreateCall(self: *Stream, index: usize) types.Error!*PartialCall {
        for (self.calls.items) |*call| {
            if (call.index == index) return call;
        }
        try self.calls.append(self.gpa, .{ .index = index });
        return &self.calls.items[self.calls.items.len - 1];
    }

    /// Copies the accumulated reply into `arena`. The stream may be reused or
    /// deinitialised afterwards.
    pub fn finish(self: *Stream, arena: Allocator) types.Error!types.Response {
        // Keep tool calls in index order without relying on callers sending
        // them sorted.
        var i: usize = 1;
        while (i < self.calls.items.len) : (i += 1) {
            const item = self.calls.items[i];
            var j = i;
            while (j > 0 and self.calls.items[j - 1].index > item.index) : (j -= 1) {
                self.calls.items[j] = self.calls.items[j - 1];
            }
            self.calls.items[j] = item;
        }

        const tool_calls = try arena.alloc(types.ToolCall, self.calls.items.len);
        for (self.calls.items, 0..) |*call, idx| {
            const id = if (call.id) |v|
                try arena.dupe(u8, v)
            else
                try std.fmt.allocPrint(arena, "call_{d}", .{idx});
            const name = if (call.name) |v| try arena.dupe(u8, v) else "";
            const raw_args = if (call.arguments.items.len == 0) "{}" else call.arguments.items;
            tool_calls[idx] = .{
                .id = id,
                .name = name,
                .arguments = try arena.dupe(u8, raw_args),
            };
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

/// Streams one chat completion. Text deltas are forwarded through
/// `ctx.on_delta` as they arrive; the complete text and tool calls are
/// allocated from `ctx.alloc`.
pub fn stream(ctx: *const types.Context) types.Error!types.Response {
    try http.validateConfig(ctx.config);

    const default_base = defaultBaseUrl(ctx.config.kind);
    const url = endpointUrlFor(ctx.alloc, ctx.config.base_url, default_base) catch return error.OutOfMemory;
    const body = buildRequest(ctx.alloc, ctx.config, ctx.system_prompt, ctx.messages) catch return error.OutOfMemory;
    const bearer = std.fmt.allocPrint(ctx.alloc, "Bearer {s}", .{ctx.config.api_key}) catch return error.OutOfMemory;
    const headers = [_]std.http.Header{
        .{ .name = "authorization", .value = bearer },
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
        ctx,
        url,
        &headers,
        body,
        .{ .ctx = @ptrCast(&sink_state), .on_line = onHttpLine },
    );
    return stream_state.finish(ctx.alloc);
}

// --- tests ------------------------------------------------------------------

test "openai request contains system, history, tool results and image attachment" {
    const gpa = std.testing.allocator;
    const image = types.Image{ .mime = "image/jpeg", .base64 = "AAAA", .width = 10, .height = 20, .scale = 2 };
    const messages = [_]types.Message{
        .{ .role = .user, .text = "open it" },
        .{ .role = .assistant, .text = "", .tool_calls = &.{.{ .id = "call_1", .name = "screen_read", .arguments = "{}" }} },
        .{ .role = .tool, .tool_call_id = "call_1", .tool_name = "screen_read", .text = "Screen: Demo — Main" },
        .{ .role = .assistant, .text = "looking", .tool_calls = &.{.{ .id = "call_2", .name = "screen_shot", .arguments = "{}" }} },
        .{ .role = .tool, .tool_call_id = "call_2", .tool_name = "screen_shot", .text = "Screenshot attached (10 x 20 px, scale 2; divide pixels by scale for screen points.)", .image = image },
    };
    const config = types.Config{ .kind = .openai, .model = "test-model", .api_key = "k" };
    const body = try buildRequest(gpa, config, "SYSTEM", &messages);
    defer gpa.free(body);

    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("test-model", root.get("model").?.string);
    try std.testing.expect(root.get("stream").?.bool);
    try std.testing.expectEqualStrings("auto", root.get("tool_choice").?.string);
    const tools = root.get("tools").?.array;
    try std.testing.expectEqual(catalog.tools.len, tools.items.len);

    const msgs = root.get("messages").?.array;
    // system + 5 messages + 1 synthetic user image message
    try std.testing.expectEqual(@as(usize, 7), msgs.items.len);
    try std.testing.expectEqualStrings("system", msgs.items[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("SYSTEM", msgs.items[0].object.get("content").?.string);
    try std.testing.expectEqualStrings("user", msgs.items[1].object.get("role").?.string);
    const asst = msgs.items[2].object;
    try std.testing.expectEqualStrings("assistant", asst.get("role").?.string);
    try std.testing.expect(asst.get("content") == null);
    const tc = asst.get("tool_calls").?.array.items[0].object;
    try std.testing.expectEqualStrings("call_1", tc.get("id").?.string);
    try std.testing.expectEqualStrings("screen_read", tc.get("function").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("{}", tc.get("function").?.object.get("arguments").?.string);
    const tool_msg = msgs.items[3].object;
    try std.testing.expectEqualStrings("tool", tool_msg.get("role").?.string);
    try std.testing.expectEqualStrings("call_1", tool_msg.get("tool_call_id").?.string);
    const second_tool = msgs.items[5].object;
    try std.testing.expectEqualStrings("call_2", second_tool.get("tool_call_id").?.string);
    const image_msg = msgs.items[6].object;
    try std.testing.expectEqualStrings("user", image_msg.get("role").?.string);
    const part = image_msg.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("image_url", part.get("type").?.string);
    try std.testing.expectEqualStrings("data:image/jpeg;base64,AAAA", part.get("image_url").?.object.get("url").?.string);
    // Raw base64 never appears in text content.
    for (msgs.items) |m| {
        if (m.object.get("content")) |c| {
            if (c == .string) try std.testing.expect(std.mem.indexOf(u8, c.string, "AAAA") == null);
        }
    }
}

test "openai endpoint url joins paths defensively" {
    const gpa = std.testing.allocator;
    const a = try endpointUrl(gpa, "");
    defer gpa.free(a);
    try std.testing.expectEqualStrings("https://api.openai.com/v1/chat/completions", a);
    const b = try endpointUrl(gpa, "http://127.0.0.1:11434/v1/");
    defer gpa.free(b);
    try std.testing.expectEqualStrings("http://127.0.0.1:11434/v1/chat/completions", b);
    const c = try endpointUrl(gpa, "https://x.test/v1/chat/completions");
    defer gpa.free(c);
    try std.testing.expectEqualStrings("https://x.test/v1/chat/completions", c);

    // Grok preset uses the xAI OpenAI-compatible endpoint when no base is set.
    const g = try endpointUrlFor(gpa, "", defaultBaseUrl(.grok));
    defer gpa.free(g);
    try std.testing.expectEqualStrings("https://api.x.ai/v1/chat/completions", g);
    const custom = try endpointUrlFor(gpa, "http://127.0.0.1:9000/v1", defaultBaseUrl(.grok));
    defer gpa.free(custom);
    try std.testing.expectEqualStrings("http://127.0.0.1:9000/v1/chat/completions", custom);
}

test "grok route builds the same tool request against its preset endpoint" {
    const gpa = std.testing.allocator;
    const messages = [_]types.Message{.{ .role = .user, .text = "hi" }};
    const config = types.Config{ .kind = .grok, .model = "grok-4", .api_key = "k" };
    const body = try buildRequest(gpa, config, "SYSTEM", &messages);
    defer gpa.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("grok-4", parsed.value.object.get("model").?.string);
    try std.testing.expectEqual(catalog.tools.len, parsed.value.object.get("tools").?.array.items.len);
}

fn collectDelta(ctx: ?*anyopaque, delta: []const u8) void {
    const list: *std.ArrayList(u8) = @ptrCast(@alignCast(ctx.?));
    list.appendSlice(std.testing.allocator, delta) catch {};
}

test "openai SSE parser streams text and reassembles tool calls" {
    var parser = Stream.init(std.testing.allocator);
    defer parser.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(std.testing.allocator);

    const lines = [_][]const u8{
        "",
        ": keep-alive",
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"\"},\"finish_reason\":null}]}",
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hel\"},\"finish_reason\":null}]}",
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"lo\"},\"finish_reason\":null}]}",
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_a\",\"type\":\"function\",\"function\":{\"name\":\"screen_read\",\"arguments\":\"\"}}]},\"finish_reason\":null}]}",
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"app\\\":\"}}]},\"finish_reason\":null}]}",
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"Demo\\\"}\"}}]},\"finish_reason\":null}]}",
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call_b\",\"type\":\"function\",\"function\":{\"name\":\"clipboard_get\",\"arguments\":\"{}\"}}]},\"finish_reason\":null}]}",
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}",
        "data: [DONE]",
    };
    for (lines) |line| try parser.feedLine(line, collectDelta, &deltas);
    // [DONE] arrives after finish_reason; streaming used to detect the end.
    try std.testing.expect(parser.done);
    try std.testing.expectEqualStrings("Hello", deltas.items);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const resp = try parser.finish(arena.allocator());
    try std.testing.expectEqualStrings("Hello", resp.text);
    try std.testing.expectEqual(@as(usize, 2), resp.tool_calls.len);
    try std.testing.expectEqualStrings("call_a", resp.tool_calls[0].id);
    try std.testing.expectEqualStrings("screen_read", resp.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"app\":\"Demo\"}", resp.tool_calls[0].arguments);
    try std.testing.expectEqualStrings("call_b", resp.tool_calls[1].id);
    try std.testing.expectEqualStrings("clipboard_get", resp.tool_calls[1].name);
    try std.testing.expectEqualStrings("{}", resp.tool_calls[1].arguments);
}

test "openai parser handles plain JSON fallback and errors" {
    var parser = Stream.init(std.testing.allocator);
    defer parser.deinit();
    try parser.feedLine(
        "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"Done.\"},\"finish_reason\":\"stop\"}]}",
        null,
        null,
    );
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const resp = try parser.finish(arena.allocator());
    try std.testing.expectEqualStrings("Done.", resp.text);
    try std.testing.expectEqual(@as(usize, 0), resp.tool_calls.len);

    var bad = Stream.init(std.testing.allocator);
    defer bad.deinit();
    try std.testing.expectError(error.ProviderError, bad.feedLine("data: {\"error\":{\"message\":\"nope\"}}", null, null));
    try std.testing.expectError(error.ProviderError, bad.feedLine("data: not json", null, null));
}
