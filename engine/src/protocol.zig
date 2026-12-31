//! JSON protocol: inbound messages from the app and outbound events to the app.
//! See docs/protocol.md. Every encoded event is one JSON object with a trailing
//! newline; the caller owns the returned buffer.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const State = enum {
    idle,
    listening,
    thinking,
    acting,
    speaking,
    failed,

    pub fn name(self: State) []const u8 {
        return switch (self) {
            .idle => "idle",
            .listening => "listening",
            .thinking => "thinking",
            .acting => "acting",
            .speaking => "speaking",
            .failed => "failed",
        };
    }
};

pub const Configure = struct {
    provider: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    model: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    language: ?[]const u8 = null,
    speak: ?bool = null,
};

pub const UserFinal = struct {
    text: []const u8,
    source: []const u8 = "typed",
};

pub const ToolResult = struct {
    id: []const u8,
    ok: bool,
    /// The `output` value serialised as compact JSON. `{}` when absent.
    output_json: []const u8 = "{}",
    @"error": ?[]const u8 = null,
};

pub const PermissionDecision = struct {
    id: []const u8,
    allow: bool,
};

pub const Inbound = union(enum) {
    configure: Configure,
    session_start,
    session_stop,
    user_partial: []const u8,
    user_final: UserFinal,
    user_interrupt,
    tool_result: ToolResult,
    permission_decision: PermissionDecision,
};

/// Parses one inbound message. Returns null for malformed JSON, unknown types
/// or messages missing required fields; those are ignored per the protocol.
/// Strings in the result live in `arena`.
pub fn parseInbound(arena: Allocator, bytes: []const u8) error{OutOfMemory}!?Inbound {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    const typ = switch (obj.get("type") orelse return null) {
        .string => |s| s,
        else => return null,
    };

    if (std.mem.eql(u8, typ, "configure")) {
        var out: Configure = .{};
        out.provider = stringField(obj, "provider");
        out.base_url = stringField(obj, "base_url");
        out.model = stringField(obj, "model");
        out.api_key = stringField(obj, "api_key");
        out.language = stringField(obj, "language");
        out.speak = boolField(obj, "speak");
        return .{ .configure = out };
    }
    if (std.mem.eql(u8, typ, "session.start")) return .session_start;
    if (std.mem.eql(u8, typ, "session.stop")) return .session_stop;
    if (std.mem.eql(u8, typ, "user.partial")) {
        const text = stringField(obj, "text") orelse return null;
        return .{ .user_partial = text };
    }
    if (std.mem.eql(u8, typ, "user.final")) {
        const text = stringField(obj, "text") orelse return null;
        const source = stringField(obj, "source") orelse "typed";
        return .{ .user_final = .{ .text = text, .source = source } };
    }
    if (std.mem.eql(u8, typ, "user.interrupt")) return .user_interrupt;
    if (std.mem.eql(u8, typ, "tool.result")) {
        const id = stringField(obj, "id") orelse return null;
        const ok = boolField(obj, "ok") orelse false;
        var output_json: []const u8 = "{}";
        if (obj.get("output")) |raw| {
            if (raw != .null) {
                output_json = std.json.Stringify.valueAlloc(arena, raw, .{}) catch return error.OutOfMemory;
            }
        }
        return .{ .tool_result = .{
            .id = id,
            .ok = ok,
            .output_json = output_json,
            .@"error" = stringField(obj, "error"),
        } };
    }
    if (std.mem.eql(u8, typ, "permission.decision")) {
        const id = stringField(obj, "id") orelse return null;
        const allow = boolField(obj, "allow") orelse return null;
        return .{ .permission_decision = .{ .id = id, .allow = allow } };
    }
    return null;
}

fn stringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn boolField(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

/// A small builder so events use a predictable key order and one escaping
/// implementation. The trailing newline is added by `finish`.
const Buf = struct {
    gpa: Allocator,
    list: std.ArrayList(u8) = .empty,
    has_item: bool = false,

    fn init(gpa: Allocator) Buf {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *Buf) void {
        self.list.deinit(self.gpa);
    }

    fn add(self: *Buf, s: []const u8) !void {
        try self.list.appendSlice(self.gpa, s);
    }

    fn byte(self: *Buf, c: u8) !void {
        try self.list.append(self.gpa, c);
    }

    fn str(self: *Buf, s: []const u8) !void {
        try writeJsonString(&self.list, self.gpa, s);
    }

    fn key(self: *Buf, k: []const u8) !void {
        if (self.has_item) try self.byte(',');
        try self.str(k);
        try self.byte(':');
        self.has_item = true;
    }

    fn fieldStr(self: *Buf, k: []const u8, v: []const u8) !void {
        try self.key(k);
        try self.str(v);
    }

    fn fieldRaw(self: *Buf, k: []const u8, raw: []const u8) !void {
        try self.key(k);
        try self.add(raw);
    }

    fn fieldBool(self: *Buf, k: []const u8, v: bool) !void {
        try self.key(k);
        try self.add(if (v) "true" else "false");
    }

    fn finish(self: *Buf) ![]u8 {
        try self.byte('\n');
        return self.list.toOwnedSlice(self.gpa);
    }
};

/// Appends a JSON string literal (with quotes) to `list`.
pub fn writeJsonString(list: *std.ArrayList(u8), gpa: Allocator, s: []const u8) !void {
    const hex = "0123456789abcdef";
    try list.append(gpa, '"');
    for (s) |c| {
        switch (c) {
            '"' => try list.appendSlice(gpa, "\\\""),
            '\\' => try list.appendSlice(gpa, "\\\\"),
            '\n' => try list.appendSlice(gpa, "\\n"),
            '\r' => try list.appendSlice(gpa, "\\r"),
            '\t' => try list.appendSlice(gpa, "\\t"),
            0x08 => try list.appendSlice(gpa, "\\b"),
            0x0c => try list.appendSlice(gpa, "\\f"),
            else => {
                if (c < 0x20) {
                    try list.appendSlice(gpa, &.{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0x0f] });
                } else {
                    try list.append(gpa, c);
                }
            },
        }
    }
    try list.append(gpa, '"');
}

fn begin(gpa: Allocator, typ: []const u8) !Buf {
    var b = Buf.init(gpa);
    errdefer b.deinit();
    try b.add("{\"type\":");
    try b.str(typ);
    b.has_item = true;
    return b;
}

pub fn encodeConfigured(gpa: Allocator, provider: []const u8, model: []const u8, has_key: bool) ![]u8 {
    var b = try begin(gpa, "configured");
    errdefer b.deinit();
    try b.fieldStr("provider", provider);
    try b.fieldStr("model", model);
    try b.fieldBool("has_key", has_key);
    try b.byte('}');
    return b.finish();
}

pub fn encodeState(gpa: Allocator, state: State) ![]u8 {
    var b = try begin(gpa, "state");
    errdefer b.deinit();
    try b.fieldStr("state", state.name());
    try b.byte('}');
    return b.finish();
}

pub fn encodeStep(gpa: Allocator, id: []const u8, label: []const u8, status: []const u8) ![]u8 {
    var b = try begin(gpa, "step");
    errdefer b.deinit();
    try b.fieldStr("id", id);
    try b.fieldStr("label", label);
    try b.fieldStr("status", status);
    try b.byte('}');
    return b.finish();
}

pub fn encodeSayDelta(gpa: Allocator, text: []const u8) ![]u8 {
    var b = try begin(gpa, "say.delta");
    errdefer b.deinit();
    try b.fieldStr("text", text);
    try b.byte('}');
    return b.finish();
}

pub fn encodeSay(gpa: Allocator, text: []const u8, done: bool) ![]u8 {
    var b = try begin(gpa, "say");
    errdefer b.deinit();
    try b.fieldStr("text", text);
    try b.fieldBool("done", done);
    try b.byte('}');
    return b.finish();
}

pub fn encodeToolCall(gpa: Allocator, id: []const u8, name: []const u8, arguments_json: []const u8) ![]u8 {
    var b = try begin(gpa, "tool.call");
    errdefer b.deinit();
    try b.fieldStr("id", id);
    try b.fieldStr("name", name);
    try b.fieldRaw("arguments", arguments_json);
    try b.byte('}');
    return b.finish();
}

pub fn encodeConfirm(gpa: Allocator, id: []const u8, name: []const u8, arguments_json: []const u8, reason: []const u8) ![]u8 {
    var b = try begin(gpa, "confirm");
    errdefer b.deinit();
    try b.fieldStr("id", id);
    try b.fieldStr("name", name);
    try b.fieldRaw("arguments", arguments_json);
    try b.fieldStr("reason", reason);
    try b.byte('}');
    return b.finish();
}

pub fn encodeNotice(gpa: Allocator, code: []const u8, message: []const u8, open: ?[]const u8) ![]u8 {
    var b = try begin(gpa, "notice");
    errdefer b.deinit();
    try b.fieldStr("code", code);
    try b.fieldStr("message", message);
    if (open) |o| try b.fieldStr("open", o);
    try b.byte('}');
    return b.finish();
}

pub fn encodeTurnDone(gpa: Allocator, status: []const u8) ![]u8 {
    var b = try begin(gpa, "turn.done");
    errdefer b.deinit();
    try b.fieldStr("status", status);
    try b.byte('}');
    return b.finish();
}

test "parse configure keeps omissions and ignores wrong types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const msg = try parseInbound(arena.allocator(),
        \\{"type":"configure","provider":"openai","model":"gpt-4.1-mini","api_key":"sk-test","speak":true,"extra":1}
    );
    try std.testing.expect(msg != null);
    const cfg = msg.?.configure;
    try std.testing.expectEqualStrings("openai", cfg.provider.?);
    try std.testing.expectEqualStrings("gpt-4.1-mini", cfg.model.?);
    try std.testing.expectEqualStrings("sk-test", cfg.api_key.?);
    try std.testing.expectEqual(true, cfg.speak.?);
    try std.testing.expect(cfg.base_url == null);
    try std.testing.expect(cfg.language == null);

    const partial = try parseInbound(arena.allocator(),
        \\{"type":"configure","provider":5,"base_url":"https://x.test","speak":"yes"}
    );
    try std.testing.expect(partial != null);
    try std.testing.expect(partial.?.configure.provider == null);
    try std.testing.expectEqualStrings("https://x.test", partial.?.configure.base_url.?);
    try std.testing.expect(partial.?.configure.speak == null);
}

test "parse user.final, partial, interrupt, session and unknown" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fin = (try parseInbound(a, "{\"type\":\"user.final\",\"text\":\"open Notes\",\"source\":\"voice\"}")).?;
    try std.testing.expectEqualStrings("open Notes", fin.user_final.text);
    try std.testing.expectEqualStrings("voice", fin.user_final.source);

    const typed = (try parseInbound(a, "{\"type\":\"user.final\",\"text\":\"hi\"}")).?;
    try std.testing.expectEqualStrings("typed", typed.user_final.source);

    const partial = (try parseInbound(a, "{\"type\":\"user.partial\",\"text\":\"open the\"}")).?;
    try std.testing.expectEqualStrings("open the", partial.user_partial);

    const intr = (try parseInbound(a, "{\"type\":\"user.interrupt\"}")).?;
    try std.testing.expect(intr == .user_interrupt);

    const start = (try parseInbound(a, "{\"type\":\"session.start\"}")).?;
    try std.testing.expect(start == .session_start);

    const stop = (try parseInbound(a, "{\"type\":\"session.stop\"}")).?;
    try std.testing.expect(stop == .session_stop);

    try std.testing.expect((try parseInbound(a, "{\"type\":\"something.else\"}")) == null);
    try std.testing.expect((try parseInbound(a, "not json")) == null);
    try std.testing.expect((try parseInbound(a, "[]")) == null);
    try std.testing.expect((try parseInbound(a, "{\"type\":\"user.final\"}")) == null);
}

test "parse tool.result and permission.decision" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const tr = (try parseInbound(a,
        \\{"type":"tool.result","id":"call_1","ok":true,"output":{"text":"hi","n":2},"error":null}
    )).?.tool_result;
    try std.testing.expectEqualStrings("call_1", tr.id);
    try std.testing.expect(tr.ok);
    try std.testing.expect(tr.@"error" == null);
    try std.testing.expectEqualStrings("{\"text\":\"hi\",\"n\":2}", tr.output_json);

    const failed = (try parseInbound(a,
        \\{"type":"tool.result","id":"call_2","ok":false,"output":null,"error":"not_found"}
    )).?.tool_result;
    try std.testing.expect(!failed.ok);
    try std.testing.expectEqualStrings("not_found", failed.@"error".?);
    try std.testing.expectEqualStrings("{}", failed.output_json);

    const pd = (try parseInbound(a, "{\"type\":\"permission.decision\",\"id\":\"call_2\",\"allow\":true}")).?.permission_decision;
    try std.testing.expectEqualStrings("call_2", pd.id);
    try std.testing.expect(pd.allow);
}

fn expectEvent(expected_json: []const u8, actual: []u8, gpa: Allocator) !void {
    defer gpa.free(actual);
    try std.testing.expectEqual(@as(u8, '\n'), actual[actual.len - 1]);
    try std.testing.expectEqualStrings(expected_json, actual[0 .. actual.len - 1]);
    // Must be valid JSON.
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, actual, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
}

test "encode events match docs/protocol.md" {
    const gpa = std.testing.allocator;
    try expectEvent(
        "{\"type\":\"configured\",\"provider\":\"openai\",\"model\":\"gpt-4.1-mini\",\"has_key\":true}",
        try encodeConfigured(gpa, "openai", "gpt-4.1-mini", true),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"state\",\"state\":\"thinking\"}",
        try encodeState(gpa, .thinking),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"step\",\"id\":\"call_1\",\"label\":\"Read the screen\",\"status\":\"running\"}",
        try encodeStep(gpa, "call_1", "Read the screen", "running"),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"say.delta\",\"text\":\"Done. \"}",
        try encodeSayDelta(gpa, "Done. "),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"say\",\"text\":\"Done. I opened Notes.\",\"done\":true}",
        try encodeSay(gpa, "Done. I opened Notes.", true),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"tool.call\",\"id\":\"call_1\",\"name\":\"screen_read\",\"arguments\":{}}",
        try encodeToolCall(gpa, "call_1", "screen_read", "{}"),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"confirm\",\"id\":\"call_2\",\"name\":\"ui_press\",\"arguments\":{\"target\":\"#4\"},\"reason\":\"Press \\\"Send\\\"?\"}",
        try encodeConfirm(gpa, "call_2", "ui_press", "{\"target\":\"#4\"}", "Press \"Send\"?"),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"notice\",\"code\":\"missing_key\",\"message\":\"Add an API key in Settings › Brains.\",\"open\":\"brains\"}",
        try encodeNotice(gpa, "missing_key", "Add an API key in Settings › Brains.", "brains"),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"notice\",\"code\":\"provider_error\",\"message\":\"The model provider returned an error.\"}",
        try encodeNotice(gpa, "provider_error", "The model provider returned an error.", null),
        gpa,
    );
    try expectEvent(
        "{\"type\":\"turn.done\",\"status\":\"ok\"}",
        try encodeTurnDone(gpa, "ok"),
        gpa,
    );
}

test "encode escapes control characters and quotes" {
    const gpa = std.testing.allocator;
    const ev = try encodeSayDelta(gpa, "a\"b\\c\nd\te\x01f");
    defer gpa.free(ev);
    try std.testing.expectEqualStrings("{\"type\":\"say.delta\",\"text\":\"a\\\"b\\\\c\\nd\\te\\u0001f\"}\n", ev);
}
