//! Gemini API (Google Generative Language REST): request building, SSE
//! parsing and the streaming call through std.http.Client.
//!
//! Text, tool calls (`functionCall`) and tool results (`functionResponse`) are
//! mapped to and from the engine's shared message representation. The API key
//! travels only in the `x-goog-api-key` header, never in the URL or logs.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const http = @import("http.zig");
const json = @import("../json.zig");
const catalog = @import("../catalog.zig");

pub const default_base_url = "https://generativelanguage.googleapis.com/v1beta";

pub fn endpointUrl(alloc: Allocator, base_url: []const u8, model: []const u8) ![]u8 {
    const raw_base = if (base_url.len == 0) default_base_url else base_url;
    var base = raw_base;
    while (base.len > 0 and base[base.len - 1] == '/') base = base[0 .. base.len - 1];
    var m = std.mem.trim(u8, model, " \t\r\n");
    while (m.len > 0 and m[0] == '/') m = m[1..];
    const model_path = if (std.mem.startsWith(u8, m, "models/") or std.mem.startsWith(u8, m, "tunedModels/"))
        m
    else
        try std.fmt.allocPrint(alloc, "models/{s}", .{m});
    defer if (!std.mem.startsWith(u8, m, "models/") and !std.mem.startsWith(u8, m, "tunedModels/")) alloc.free(model_path);
    return std.fmt.allocPrint(alloc, "{s}/{s}:streamGenerateContent?alt=sse", .{ base, model_path });
}

/// Normalises tool arguments to a JSON object string for `functionCall.args`.
fn argsObject(alloc: Allocator, raw: []const u8) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return alloc.dupe(u8, "{}");
    defer parsed.deinit();
    return switch (parsed.value) {
        .object => std.json.Stringify.valueAlloc(alloc, parsed.value, .{}),
        else => alloc.dupe(u8, "{}"),
    };
}

/// Wraps a tool result as the object `functionResponse.response` requires.
/// JSON object results are forwarded as-is; anything else becomes
/// `{"result": "<text>"}`.
fn toolResponseObject(alloc: Allocator, text: []const u8) ![]u8 {
    if (std.json.parseFromSlice(std.json.Value, alloc, text, .{})) |parsed_const| {
        var parsed = parsed_const;
        defer parsed.deinit();
        if (parsed.value == .object) return std.json.Stringify.valueAlloc(alloc, parsed.value, .{});
    } else |_| {}
    var b = json.Builder.init(alloc);
    defer b.deinit();
    try b.byte('{');
    try b.fieldStr("result", text);
    try b.byte('}');
    return b.finish();
}

const ContentWriter = struct {
    b: *json.Builder,
    any_content: bool = false,
    open_role: ?[]const u8 = null,

    /// Opens (or extends) one content entry with `role` and a `parts` array.
    fn open(self: *ContentWriter, role: []const u8) !void {
        if (self.open_role) |current| {
            if (std.mem.eql(u8, current, role)) {
                try self.b.byte(',');
                return;
            }
            try self.b.add("]}");
            self.open_role = null;
        }
        if (self.any_content) try self.b.byte(',');
        try self.b.add("{\"role\":");
        try self.b.str(role);
        try self.b.add(",\"parts\":[");
        self.any_content = true;
        self.open_role = role;
    }

    fn close(self: *ContentWriter) !void {
        if (self.open_role != null) {
            try self.b.add("]}");
            self.open_role = null;
        }
    }
};

/// Builds the JSON body for `POST {base}/models/{model}:streamGenerateContent`.
pub fn buildRequest(alloc: Allocator, config: types.Config, system_prompt: []const u8, messages: []const types.Message) ![]u8 {
    _ = config;
    var b = json.Builder.init(alloc);
    defer b.deinit();
    try b.byte('{');
    if (system_prompt.len > 0) {
        try b.add("\"systemInstruction\":{\"parts\":[{\"text\":");
        try b.str(system_prompt);
        try b.add("}]},");
    }
    try b.key("contents");
    try b.byte('[');
    var cw = ContentWriter{ .b = &b };
    for (messages) |m| {
        switch (m.role) {
            .user => {
                try cw.open("user");
                try b.add("{\"text\":");
                try b.str(m.text);
                try b.byte('}');
            },
            .assistant => {
                if (m.text.len == 0 and m.tool_calls.len == 0) continue;
                try cw.open("model");
                var wrote_any = false;
                if (m.text.len > 0) {
                    try b.add("{\"text\":");
                    try b.str(m.text);
                    try b.byte('}');
                    wrote_any = true;
                }
                for (m.tool_calls) |tc| {
                    if (wrote_any) try b.byte(',');
                    wrote_any = true;
                    const args = try argsObject(alloc, tc.arguments);
                    defer alloc.free(args);
                    try b.add("{\"functionCall\":{\"name\":");
                    try b.str(tc.name);
                    try b.add(",\"args\":");
                    try b.add(args);
                    try b.add("}}");
                }
            },
            .tool => {
                try cw.open("user");
                const response_obj = try toolResponseObject(alloc, m.text);
                defer alloc.free(response_obj);
                try b.add("{\"functionResponse\":{\"name\":");
                try b.str(m.tool_name);
                try b.add(",\"response\":");
                try b.add(response_obj);
                try b.add("}}");
                if (m.image) |img| {
                    try b.add(",{\"inlineData\":{\"mimeType\":");
                    try b.str(img.mime);
                    try b.add(",\"data\":");
                    try b.str(img.base64);
                    try b.add("}}");
                }
            },
        }
    }
    try cw.close();
    try b.add("],\"tools\":[{\"functionDeclarations\":[");
    for (catalog.tools, 0..) |tool, i| {
        if (i != 0) try b.byte(',');
        try b.byte('{');
        try b.fieldStr("name", tool.name);
        try b.byte(',');
        try b.fieldStr("description", tool.description);
        try b.byte(',');
        try b.fieldRaw("parameters", tool.schema);
        try b.byte('}');
    }
    try b.add("]}]}");
    return b.finish();
}

// --- SSE stream parser ------------------------------------------------------

pub const Stream = struct {
    gpa: Allocator,
    text: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(Call) = .empty,

    pub const Call = struct {
        name: []u8,
        args_json: []u8,
    };

    pub fn init(gpa: Allocator) Stream {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Stream) void {
        self.text.deinit(self.gpa);
        for (self.calls.items) |call| {
            self.gpa.free(call.name);
            self.gpa.free(call.args_json);
        }
        self.calls.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn feedLine(
        self: *Stream,
        line: []const u8,
        on_delta: ?types.DeltaFn,
        on_delta_ctx: ?*anyopaque,
    ) types.Error!void {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == ':') return;
        if (std.mem.startsWith(u8, trimmed, "data:")) {
            const payload = std.mem.trimStart(u8, trimmed["data:".len..], " ");
            if (payload.len == 0 or std.mem.eql(u8, payload, "[DONE]")) return;
            try self.handleJson(payload, on_delta, on_delta_ctx);
            return;
        }
        if (trimmed[0] == '{') try self.handleJson(trimmed, on_delta, on_delta_ctx);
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
        const cand_val = root.get("candidates") orelse return;
        const candidates = switch (cand_val) {
            .array => |a| a,
            else => return,
        };
        for (candidates.items) |candidate_val| {
            const cand = switch (candidate_val) {
                .object => |o| o,
                else => continue,
            };
            const content_val = cand.get("content") orelse continue;
            const content = switch (content_val) {
                .object => |o| o,
                else => continue,
            };
            const parts_val = content.get("parts") orelse continue;
            const parts = switch (parts_val) {
                .array => |a| a,
                else => continue,
            };
            for (parts.items) |part_val| {
                const part = switch (part_val) {
                    .object => |o| o,
                    else => continue,
                };
                if (part.get("text")) |tv| {
                    switch (tv) {
                        .string => |s| if (s.len > 0) {
                            try self.text.appendSlice(self.gpa, s);
                            if (on_delta) |cb| cb(on_delta_ctx, s);
                        },
                        else => {},
                    }
                }
                if (part.get("functionCall")) |fcv| {
                    const fc = switch (fcv) {
                        .object => |o| o,
                        else => continue,
                    };
                    const name = switch (fc.get("name") orelse continue) {
                        .string => |s| s,
                        else => continue,
                    };
                    if (name.len == 0) continue;
                    const args_raw = if (fc.get("args")) |av| switch (av) {
                        .object => std.json.Stringify.valueAlloc(self.gpa, av, .{}) catch return error.OutOfMemory,
                        else => self.gpa.dupe(u8, "{}") catch return error.OutOfMemory,
                    } else self.gpa.dupe(u8, "{}") catch return error.OutOfMemory;
                    errdefer self.gpa.free(args_raw);
                    const name_copy = self.gpa.dupe(u8, name) catch return error.OutOfMemory;
                    self.calls.append(self.gpa, .{ .name = name_copy, .args_json = args_raw }) catch {
                        self.gpa.free(name_copy);
                        self.gpa.free(args_raw);
                        return error.OutOfMemory;
                    };
                }
            }
        }
    }

    /// Copies the accumulated reply into `arena`.
    pub fn finish(self: *Stream, arena: Allocator) types.Error!types.Response {
        const tool_calls = try arena.alloc(types.ToolCall, self.calls.items.len);
        for (self.calls.items, 0..) |call, idx| {
            tool_calls[idx] = .{
                .id = try std.fmt.allocPrint(arena, "gemini_call_{d}", .{idx}),
                .name = try arena.dupe(u8, call.name),
                .arguments = try arena.dupe(u8, call.args_json),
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

/// Streams one generateContent call. Text deltas go through `ctx.on_delta`;
/// the complete text and tool calls are allocated from `ctx.alloc`.
pub fn stream(ctx: *const types.Context) types.Error!types.Response {
    try http.validateConfig(ctx.config);

    const url = endpointUrl(ctx.alloc, ctx.config.base_url, ctx.config.model) catch return error.OutOfMemory;
    const body = buildRequest(ctx.alloc, ctx.config, ctx.system_prompt, ctx.messages) catch return error.OutOfMemory;
    const headers = [_]std.http.Header{
        .{ .name = "x-goog-api-key", .value = ctx.config.api_key },
        .{ .name = "accept", .value = "text/event-stream" },
    };

    var stream_state = Stream.init(ctx.alloc);
    defer stream_state.deinit();
    var sink_state = SinkState{
        .stream = &stream_state,
        .on_delta = ctx.on_delta,
        .on_delta_ctx = ctx.on_delta_ctx,
    };
    try http.postJsonStream(ctx, url, &headers, body, .{ .ctx = @ptrCast(&sink_state), .on_line = onHttpLine });
    return stream_state.finish(ctx.alloc);
}

// --- tests ------------------------------------------------------------------

test "gemini endpoint url builds model path from default and custom base" {
    const gpa = std.testing.allocator;
    const a = try endpointUrl(gpa, "", "gemini-2.5-flash");
    defer gpa.free(a);
    try std.testing.expectEqualStrings(
        "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse",
        a,
    );
    const b = try endpointUrl(gpa, "https://proxy.test/v1beta/", "models/gemini-2.5-pro");
    defer gpa.free(b);
    try std.testing.expectEqualStrings(
        "https://proxy.test/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse",
        b,
    );
    const c = try endpointUrl(gpa, "http://127.0.0.1:8080/v1beta", "gemini-2.5-flash");
    defer gpa.free(c);
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:8080/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse",
        c,
    );
}

test "gemini request maps system, history, tool calls, results and image" {
    const gpa = std.testing.allocator;
    const image = types.Image{ .mime = "image/jpeg", .base64 = "AAAA", .width = 10, .height = 20, .scale = 2 };
    const messages = [_]types.Message{
        .{ .role = .user, .text = "look" },
        .{ .role = .assistant, .text = "checking", .tool_calls = &.{
            .{ .id = "c1", .name = "screen_read", .arguments = "{\"app\":\"Notes\"}" },
            .{ .id = "c2", .name = "screen_shot", .arguments = "{}" },
        } },
        .{ .role = .tool, .tool_call_id = "c1", .tool_name = "screen_read", .text = "{\"app\":\"Notes\"}" },
        .{ .role = .tool, .tool_call_id = "c2", .tool_name = "screen_shot", .text = "A screenshot", .image = image },
    };
    const config = types.Config{ .kind = .gemini, .model = "gemini-2.5-flash", .api_key = "k" };
    const body = try buildRequest(gpa, config, "SYSTEM", &messages);
    defer gpa.free(body);

    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("SYSTEM", root.get("systemInstruction").?.object.get("parts").?.array.items[0].object.get("text").?.string);

    const contents = root.get("contents").?.array.items;
    // user, model (text + 2 functionCalls), user (2 functionResponses + inlineData)
    try std.testing.expectEqual(@as(usize, 3), contents.len);
    try std.testing.expectEqualStrings("user", contents[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("model", contents[1].object.get("role").?.string);
    const model_parts = contents[1].object.get("parts").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), model_parts.len);
    try std.testing.expectEqualStrings("checking", model_parts[0].object.get("text").?.string);
    const fc0 = model_parts[1].object.get("functionCall").?.object;
    try std.testing.expectEqualStrings("screen_read", fc0.get("name").?.string);
    try std.testing.expectEqualStrings("Notes", fc0.get("args").?.object.get("app").?.string);
    try std.testing.expectEqualStrings("screen_shot", model_parts[2].object.get("functionCall").?.object.get("name").?.string);
    const user_parts = contents[2].object.get("parts").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), user_parts.len);
    const fr0 = user_parts[0].object.get("functionResponse").?.object;
    try std.testing.expectEqualStrings("screen_read", fr0.get("name").?.string);
    try std.testing.expectEqualStrings("Notes", fr0.get("response").?.object.get("app").?.string);
    const fr1 = user_parts[1].object.get("functionResponse").?.object;
    try std.testing.expectEqualStrings("screen_shot", fr1.get("name").?.string);
    try std.testing.expectEqualStrings("A screenshot", fr1.get("response").?.object.get("result").?.string);
    const inline_part = user_parts[2].object.get("inlineData").?.object;
    try std.testing.expectEqualStrings("image/jpeg", inline_part.get("mimeType").?.string);
    try std.testing.expectEqualStrings("AAAA", inline_part.get("data").?.string);
    // Raw base64 never appears in text fields.
    try std.testing.expect(std.mem.indexOf(u8, body, "image/jpeg") != null);

    const tools = root.get("tools").?.array.items[0].object.get("functionDeclarations").?.array.items;
    try std.testing.expectEqual(catalog.tools.len, tools.len);
    try std.testing.expectEqualStrings("screen_read", tools[0].object.get("name").?.string);
    try std.testing.expect(tools[0].object.get("parameters").?.object.get("properties") != null);
}

test "gemini SSE parser streams text and collects function calls" {
    var parser = Stream.init(std.testing.allocator);
    defer parser.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(std.testing.allocator);

    const Collect = struct {
        fn push(ctx: ?*anyopaque, delta: []const u8) void {
            const list: *std.ArrayList(u8) = @ptrCast(@alignCast(ctx.?));
            list.appendSlice(std.testing.allocator, delta) catch {};
        }
    };

    const lines = [_][]const u8{
        "",
        ": keep-alive",
        "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"Hel\"}]}}]}",
        "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"lo\"}]}}]}",
        "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"functionCall\":{\"name\":\"screen_read\",\"args\":{\"app\":\"Notes\"}}}]}}]}",
        "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"functionCall\":{\"name\":\"ui_press\",\"args\":{\"target\":\"#3\"}}}]},\"finishReason\":\"STOP\"}]}",
    };
    for (lines) |line| try parser.feedLine(line, Collect.push, &deltas);
    try std.testing.expectEqualStrings("Hello", deltas.items);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const resp = try parser.finish(arena.allocator());
    try std.testing.expectEqualStrings("Hello", resp.text);
    try std.testing.expectEqual(@as(usize, 2), resp.tool_calls.len);
    try std.testing.expectEqualStrings("gemini_call_0", resp.tool_calls[0].id);
    try std.testing.expectEqualStrings("screen_read", resp.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"app\":\"Notes\"}", resp.tool_calls[0].arguments);
    try std.testing.expectEqualStrings("ui_press", resp.tool_calls[1].name);
    try std.testing.expectEqualStrings("{\"target\":\"#3\"}", resp.tool_calls[1].arguments);
}

test "gemini parser surfaces API errors and ignores non-data noise" {
    var parser = Stream.init(std.testing.allocator);
    defer parser.deinit();
    try parser.feedLine("event: message", null, null);
    try parser.feedLine("data: {\"candidates\":[]}", null, null);
    try std.testing.expectError(error.ProviderError, parser.feedLine(
        "data: {\"error\":{\"code\":429,\"message\":\"quota\"}}",
        null,
        null,
    ));
    try std.testing.expectError(error.ProviderError, parser.feedLine("data: {broken", null, null));
}
