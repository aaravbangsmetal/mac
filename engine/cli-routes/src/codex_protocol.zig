//! JSON-RPC codec for the codex app-server protocol (pure).
//!
//! Builders emit one JSON object per line. `normalizeLine` accepts one line
//! from the app-server (a response, a notification or an error) and maps it
//! onto the shared `CliEvent` vocabulary. The codec is deliberately tolerant:
//! unknown methods, unknown item types and odd field shapes become `.ignored`
//! rather than errors, and malformed JSON becomes `error.InvalidJson`.
//!
//! Expected request/notification shapes:
//! - initialize: `{"jsonrpc":"2.0","id":N,"method":"initialize","params":{
//!     "clientInfo":{"name":"mac","version":"0.1.0"},
//!     "capabilities":{"experimentalApi":true}}}`
//! - turn start: `{"jsonrpc":"2.0","id":N,"method":"turn/start","params":{
//!     "threadId":"..."?,"input":[{"type":"text","text":"..."}]}}`
//! - thread start (convenience): `{"jsonrpc":"2.0","id":N,"method":"thread/start","params":{}}`
//!
//! Notifications understood by `normalizeLine`:
//! - streaming text: any method containing `delta`, `output` or `message`
//!   carrying text in `params.text`, `params.delta` (string or `.text`),
//!   `params.item.text`, `params.content` or `params.msg.*`
//! - tool items: `params.item` with `type` in `commandExecution`,
//!   `mcpToolCall`, `tool_call`, `function_call`; incomplete items become
//!   `tool_call` (a `command` field is wrapped as `{"command": ...}`),
//!   finished items carrying a result/output/error become `tool_result`;
//!   tool-output streams such as `item/commandExecution/outputDelta` are
//!   ignored rather than mistaken for reply text
//! - turn end: `turn/completed` with the final status in `params.turn.status`.
//!   A successful response to `turn/start` only acknowledges the request.
//! - errors: a response with `error`, or methods `error`, `*/error`,
//!   `*/failed`
//! - responses to other requests are `.ignored`

const std = @import("std");
const Allocator = std.mem.Allocator;
const json_util = @import("json_util.zig");
const cli_event = @import("cli_event.zig");

pub const CliEvent = cli_event.CliEvent;
pub const ParseError = json_util.ParseError;
pub const EncodeError = error{InvalidJson} || Allocator.Error;

fn writeEnvelope(alloc: Allocator, id: ?u64, method: []const u8, params: ?[]const u8) EncodeError![]u8 {
    // Validate raw params so a caller bug cannot put malformed JSON on the
    // wire; an empty params string is treated as absent.
    var raw: ?[]const u8 = null;
    if (params) |p| {
        const t = json_util.trimmed(p);
        if (t.len > 0) {
            const ok = std.json.validate(alloc, t) catch return error.OutOfMemory;
            if (!ok) return error.InvalidJson;
            raw = t;
        }
    }

    const method_json = try std.json.Stringify.valueAlloc(alloc, method, .{});
    defer alloc.free(method_json);

    if (id) |request_id| {
        if (raw) |p| {
            return std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":{s},\"params\":{s}}}", .{ request_id, method_json, p });
        }
        return std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":{s}}}", .{ request_id, method_json });
    }
    if (raw) |p| {
        return std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"method\":{s},\"params\":{s}}}", .{ method_json, p });
    }
    return std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"method\":{s}}}", .{method_json});
}

/// Builds a JSON-RPC request. `params` is raw JSON text (for example
/// `{"threadId":"t1"}`) embedded verbatim after validation; pass null or an
/// empty string to omit `params`. Caller owns the returned slice.
pub fn encodeRequest(alloc: Allocator, id: u64, method: []const u8, params: ?[]const u8) EncodeError![]u8 {
    return writeEnvelope(alloc, id, method, params);
}

/// Builds a JSON-RPC notification (no `id`). Caller owns the returned slice.
pub fn encodeNotification(alloc: Allocator, method: []const u8, params: ?[]const u8) EncodeError![]u8 {
    return writeEnvelope(alloc, null, method, params);
}

/// Session handshake. `clientInfo.name` is `mac`, `version` is `0.1.0` and
/// `capabilities.experimentalApi` is enabled.
pub fn encodeInitialize(alloc: Allocator, id: u64) EncodeError![]u8 {
    return encodeRequest(
        alloc,
        id,
        "initialize",
        "{\"clientInfo\":{\"name\":\"mac\",\"version\":\"0.1.0\"},\"capabilities\":{\"experimentalApi\":true}}",
    );
}

/// Convenience request to begin a conversation thread.
pub fn encodeThreadStart(alloc: Allocator, id: u64) EncodeError![]u8 {
    return encodeThreadStartWithModel(alloc, id, null);
}

/// Begins a thread, optionally requesting a specific model. An empty model is
/// omitted so the CLI keeps its own configured default.
pub fn encodeThreadStartWithModel(alloc: Allocator, id: u64, model: ?[]const u8) EncodeError![]u8 {
    const trimmed = if (model) |m| std.mem.trim(u8, m, " \t\r\n") else "";
    if (trimmed.len == 0) return encodeRequest(alloc, id, "thread/start", "{}");
    const model_json = try std.json.Stringify.valueAlloc(alloc, trimmed, .{});
    defer alloc.free(model_json);
    const params = try std.fmt.allocPrint(alloc, "{{\"model\":{s}}}", .{model_json});
    defer alloc.free(params);
    return encodeRequest(alloc, id, "thread/start", params);
}

/// Builds a `turn/start` request with one text input. When `thread_id` is
/// non-null it is sent as `params.threadId`; when null the field is omitted.
pub fn encodeUserTurn(alloc: Allocator, id: u64, thread_id: ?[]const u8, text: []const u8) EncodeError![]u8 {
    const TextInput = struct {
        type: []const u8 = "text",
        text: []const u8,
    };
    const Params = struct {
        threadId: ?[]const u8 = null,
        input: []const TextInput,
    };
    const params_json = try std.json.Stringify.valueAlloc(alloc, Params{
        .threadId = thread_id,
        .input = &.{.{ .text = text }},
    }, .{ .emit_null_optional_fields = false });
    defer alloc.free(params_json);
    return encodeRequest(alloc, id, "turn/start", params_json);
}

fn hasNonNull(obj: std.json.ObjectMap, key: []const u8) bool {
    return json_util.hasNonNull(obj, key);
}

fn extractTextFromObject(obj: std.json.ObjectMap, depth: usize) ?[]const u8 {
    if (depth > 8) return null;
    if (json_util.getNonEmptyString(obj, "text")) |s| return s;
    if (obj.get("delta")) |delta| {
        switch (delta) {
            .string => |s| if (s.len > 0) return s,
            .object => |inner| if (json_util.getNonEmptyString(inner, "text")) |s| return s,
            else => {},
        }
    }
    if (json_util.getObject(obj, "item")) |item| {
        if (json_util.getNonEmptyString(item, "text")) |s| return s;
    }
    if (obj.get("content")) |content| {
        switch (content) {
            .string => |s| if (s.len > 0) return s,
            .object => |inner| if (json_util.getNonEmptyString(inner, "text")) |s| return s,
            .array => |arr| {
                for (arr.items) |part| {
                    const part_obj = json_util.asObject(part) orelse continue;
                    if (json_util.getNonEmptyString(part_obj, "text")) |s| return s;
                }
            },
            else => {},
        }
    }
    if (json_util.getObject(obj, "msg")) |msg| {
        if (extractTextFromObject(msg, depth + 1)) |s| return s;
    }
    return null;
}

/// Tool-output streams (command output, MCP tool output) can carry `delta` or
/// `output` in their method names too; they are results, not reply text, and
/// must not be mistaken for assistant deltas.
fn methodLooksLikeToolOutput(method: []const u8) bool {
    return std.mem.indexOf(u8, method, "commandExecution") != null or
        std.mem.indexOf(u8, method, "mcpToolCall") != null or
        std.mem.indexOf(u8, method, "tool") != null or
        std.mem.indexOf(u8, method, "Tool") != null or
        std.mem.indexOf(u8, method, "exec") != null;
}

fn methodLooksLikeError(method: []const u8) bool {
    return std.mem.eql(u8, method, "error") or
        std.mem.endsWith(u8, method, "/error") or
        std.mem.endsWith(u8, method, "/failed");
}

fn errorCodeFromParams(alloc: Allocator, params: ?std.json.ObjectMap) Allocator.Error![]u8 {
    if (params) |p| {
        if (p.get("error")) |err_value| {
            if (!json_util.isNull(err_value)) return json_util.errorCode(alloc, err_value);
        }
        if (p.get("code")) |code_value| {
            switch (code_value) {
                .string => |s| if (s.len > 0) return alloc.dupe(u8, s),
                .integer => |i| return std.fmt.allocPrint(alloc, "{d}", .{i}),
                else => {},
            }
        }
        if (json_util.getNonEmptyString(p, "error_code")) |s| return alloc.dupe(u8, s);
    }
    return alloc.dupe(u8, "provider_error");
}

fn isToolItemType(item_type: []const u8) bool {
    return std.mem.eql(u8, item_type, "commandExecution") or
        std.mem.eql(u8, item_type, "fileChange") or
        std.mem.eql(u8, item_type, "file_change") or
        std.mem.eql(u8, item_type, "mcpToolCall") or
        std.mem.eql(u8, item_type, "tool_call") or
        std.mem.eql(u8, item_type, "function_call");
}

fn toolKindForItemType(item_type: []const u8) cli_event.ToolKind {
    if (std.mem.eql(u8, item_type, "commandExecution")) return .command;
    if (std.mem.eql(u8, item_type, "fileChange") or std.mem.eql(u8, item_type, "file_change")) return .edit;
    return .tool;
}

fn resultText(alloc: Allocator, value: std.json.Value) Allocator.Error![]u8 {
    return switch (value) {
        .string => |s| alloc.dupe(u8, s),
        .null => alloc.dupe(u8, ""),
        else => json_util.stringify(alloc, value),
    };
}

fn toolResultText(alloc: Allocator, item: std.json.ObjectMap) Allocator.Error![]u8 {
    if (item.get("result")) |v| {
        if (!json_util.isNull(v)) return resultText(alloc, v);
    }
    const output_keys = [_][]const u8{ "output", "aggregatedOutput" };
    for (output_keys) |key| {
        if (item.get(key)) |v| {
            if (!json_util.isNull(v)) return resultText(alloc, v);
        }
    }
    if (item.get("error")) |v| {
        if (!json_util.isNull(v)) {
            if (json_util.asObject(v)) |eobj| {
                if (json_util.getNonEmptyString(eobj, "message")) |msg| return alloc.dupe(u8, msg);
            }
            return resultText(alloc, v);
        }
    }
    if (json_util.getString(item, "text")) |s| return alloc.dupe(u8, s);
    return alloc.dupe(u8, "");
}

fn normalizeToolItem(alloc: Allocator, method: []const u8, item: std.json.ObjectMap, item_type: []const u8) ParseError!?CliEvent {
    const id = json_util.getNonEmptyString(item, "id") orelse
        json_util.getNonEmptyString(item, "itemId") orelse
        json_util.getNonEmptyString(item, "callId") orelse
        json_util.getNonEmptyString(item, "toolCallId") orelse
        return null;

    const status = json_util.getString(item, "status");
    const status_failed = if (status) |s|
        std.mem.eql(u8, s, "failed") or std.mem.eql(u8, s, "error") or std.mem.eql(u8, s, "errored")
    else
        false;
    const status_finished = if (status) |s|
        std.mem.eql(u8, s, "completed") or std.mem.eql(u8, s, "finished") or status_failed
    else
        false;
    const method_finished = std.mem.endsWith(u8, method, "/completed") or
        std.mem.endsWith(u8, method, "/finished");
    const finished = status_finished or method_finished;

    const has_exit_code = item.get("exitCode") != null or item.get("exit_code") != null;
    const has_result_field = hasNonNull(item, "result") or
        hasNonNull(item, "output") or
        hasNonNull(item, "aggregatedOutput") or
        has_exit_code or
        hasNonNull(item, "error");

    if (finished and (has_result_field or status_failed)) {
        var ok = !status_failed and !hasNonNull(item, "error");
        if (json_util.getInt(item, "exitCode")) |code| {
            ok = ok and code == 0;
        } else if (json_util.getInt(item, "exit_code")) |code| {
            ok = ok and code == 0;
        }
        const id_owned = try alloc.dupe(u8, id);
        errdefer alloc.free(id_owned);
        const text = try toolResultText(alloc, item);
        return .{ .tool_result = .{ .id = id_owned, .ok = ok, .text = text } };
    }

    const name = json_util.getNonEmptyString(item, "name") orelse
        json_util.getNonEmptyString(item, "tool") orelse
        json_util.getNonEmptyString(item, "toolName") orelse
        item_type;

    const args = if (item.get("arguments")) |v|
        try json_util.argumentsFromValue(alloc, v)
    else if (item.get("arguments_json")) |v|
        try json_util.argumentsFromValue(alloc, v)
    else if (item.get("input")) |v|
        try json_util.argumentsFromValue(alloc, v)
    else if (item.get("command")) |command|
        try std.json.Stringify.valueAlloc(alloc, .{ .command = command }, .{})
    else
        try alloc.dupe(u8, "{}");
    errdefer alloc.free(args);

    const id_owned = try alloc.dupe(u8, id);
    errdefer alloc.free(id_owned);
    const name_owned = try alloc.dupe(u8, name);
    errdefer alloc.free(name_owned);
    return .{ .tool_call = .{
        .id = id_owned,
        .name = name_owned,
        .arguments_json = args,
        .kind = toolKindForItemType(item_type),
    } };
}

fn normalizeMethod(alloc: Allocator, method: []const u8, params: ?std.json.ObjectMap) ParseError!CliEvent {
    if (params) |p| {
        if (json_util.getObject(p, "item")) |item| {
            if (json_util.getNonEmptyString(item, "type")) |item_type| {
                if (isToolItemType(item_type)) {
                    if (try normalizeToolItem(alloc, method, item, item_type)) |event| return event;
                }
            }
        }
    }

    if (std.mem.eql(u8, method, "turn/completed")) {
        const p = params orelse return .ignored;
        const turn = json_util.getObject(p, "turn") orelse return .ignored;
        const status = json_util.getString(turn, "status") orelse return .ignored;
        if (std.mem.eql(u8, status, "completed")) return .turn_done;
        if (std.mem.eql(u8, status, "interrupted")) {
            return .{ .error_code = try alloc.dupe(u8, "cancelled") };
        }
        if (std.mem.eql(u8, status, "failed")) {
            return .{ .error_code = try alloc.dupe(u8, "provider_error") };
        }
        return .ignored;
    }

    if (methodLooksLikeError(method)) {
        return .{ .error_code = try errorCodeFromParams(alloc, params) };
    }

    const text_method = std.mem.indexOf(u8, method, "delta") != null or
        std.mem.indexOf(u8, method, "output") != null or
        std.mem.indexOf(u8, method, "message") != null;
    if (text_method and !methodLooksLikeToolOutput(method)) {
        if (params) |p| {
            if (extractTextFromObject(p, 0)) |text| {
                return .{ .text_delta = try alloc.dupe(u8, text) };
            }
        }
    }

    return .ignored;
}

/// A server-initiated approval request that must be answered before the turn
/// can continue. `id_json` is the raw validated JSON of the request id so the
/// response can echo either a numeric or a string id.
pub const ApprovalRequest = struct {
    id_json: []u8,
    kind: cli_event.ToolKind,
    legacy: bool,

    pub fn free(self: ApprovalRequest, alloc: Allocator) void {
        alloc.free(self.id_json);
    }
};

const ApprovalMethod = struct {
    kind: cli_event.ToolKind,
    legacy: bool,
};

fn classifyApprovalMethod(method: []const u8) ?ApprovalMethod {
    if (std.mem.eql(u8, method, "execCommandApproval") or
        std.mem.eql(u8, method, "applyPatchApproval"))
    {
        const edit = std.mem.eql(u8, method, "applyPatchApproval");
        return .{ .kind = if (edit) .edit else .command, .legacy = true };
    }
    if (std.mem.endsWith(u8, method, "requestApproval")) {
        if (std.mem.indexOf(u8, method, "commandExecution") != null or
            std.mem.indexOf(u8, method, "execCommand") != null)
        {
            return .{ .kind = .command, .legacy = false };
        }
        if (std.mem.indexOf(u8, method, "fileChange") != null) {
            return .{ .kind = .edit, .legacy = false };
        }
    }
    return null;
}

/// Detects a server-to-client approval request in one app-server line.
/// Returns null for responses, notifications and unrelated requests.
pub fn parseApprovalRequest(alloc: Allocator, line: []const u8) ParseError!?ApprovalRequest {
    var parsed = (try json_util.parseTrimmed(alloc, line)) orelse return null;
    defer parsed.deinit();
    const root = json_util.asObject(parsed.value) orelse return null;
    const method = json_util.getNonEmptyString(root, "method") orelse return null;
    const info = classifyApprovalMethod(method) orelse return null;
    const id_value = root.get("id") orelse return null;
    if (json_util.isNull(id_value)) return null;
    const id_json = try json_util.stringify(alloc, id_value);
    return .{ .id_json = id_json, .kind = info.kind, .legacy = info.legacy };
}

/// Builds the JSON-RPC response for an approval request. Newer app-server
/// methods expect `accept`/`decline`; the legacy v1 approvals expect
/// `approved`/`denied`.
pub fn encodeApprovalResponse(alloc: Allocator, id_json: []const u8, accept: bool, legacy: bool) Allocator.Error![]u8 {
    const decision: []const u8 = if (legacy)
        (if (accept) "approved" else "denied")
    else
        (if (accept) "accept" else "decline");
    return std.fmt.allocPrint(
        alloc,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"decision\":\"{s}\"}}}}",
        .{ id_json, decision },
    );
}

/// Normalises one line from the app-server into a `CliEvent`. Returned
/// strings are allocated with `alloc`; free with `CliEvent.free` or use an
/// arena. Blank lines and valid JSON that is not a recognised message become
/// `.ignored`; malformed JSON returns `error.InvalidJson`.
pub fn normalizeLine(alloc: Allocator, line: []const u8) ParseError!CliEvent {
    var parsed = (try json_util.parseTrimmed(alloc, line)) orelse return .ignored;
    defer parsed.deinit();

    const root = json_util.asObject(parsed.value) orelse return .ignored;

    if (json_util.getString(root, "method")) |method| {
        return normalizeMethod(alloc, method, json_util.getObject(root, "params"));
    }

    if (root.get("error")) |err_value| {
        if (!json_util.isNull(err_value)) {
            return .{ .error_code = try json_util.errorCode(alloc, err_value) };
        }
    }

    return .ignored;
}

test "encodeInitialize emits handshake with mac client info" {
    const alloc = std.testing.allocator;
    const out = try encodeInitialize(alloc, 1);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"mac\",\"version\":\"0.1.0\"},\"capabilities\":{\"experimentalApi\":true}}}",
        out,
    );
}

test "encodeRequest embeds raw params and escapes method; invalid params rejected" {
    const alloc = std.testing.allocator;
    const out = try encodeRequest(alloc, 42, "session/\"x\"", "{\"a\":1}");
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":42,\"method\":\"session/\\\"x\\\"\",\"params\":{\"a\":1}}",
        out,
    );

    const no_params = try encodeRequest(alloc, 7, "ping", null);
    defer alloc.free(no_params);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ping\"}", no_params);

    try std.testing.expectError(error.InvalidJson, encodeRequest(alloc, 1, "x", "{oops"));
    try std.testing.expectError(error.InvalidJson, encodeNotification(alloc, "x", "[1,"));
}

test "encodeNotification omits id" {
    const alloc = std.testing.allocator;
    const out = try encodeNotification(alloc, "initialized", "{}");
    defer alloc.free(out);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}", out);
}

test "encodeUserTurn includes threadId only when known and escapes text" {
    const alloc = std.testing.allocator;

    const with_thread = try encodeUserTurn(alloc, 2, "thr_1", "open \"Notes\"");
    defer alloc.free(with_thread);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{\"threadId\":\"thr_1\",\"input\":[{\"type\":\"text\",\"text\":\"open \\\"Notes\\\"\"}]}}",
        with_thread,
    );

    const without_thread = try encodeUserTurn(alloc, 3, null, "hi\n");
    defer alloc.free(without_thread);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/start\",\"params\":{\"input\":[{\"type\":\"text\",\"text\":\"hi\\n\"}]}}",
        without_thread,
    );

    // Both outputs parse as JSON objects.
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, without_thread, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
}

test "normalizeLine maps turn completion and responses" {
    const alloc = std.testing.allocator;

    const done = try normalizeLine(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"turn/completed\",\"params\":{\"turn\":{\"status\":\"completed\"}}}");
    try std.testing.expect(done == .turn_done);

    const result_turn = try normalizeLine(alloc, "{\"id\":9,\"result\":{\"turn\":{\"id\":\"t1\",\"status\":\"inProgress\"}}}");
    try std.testing.expect(result_turn == .ignored);

    const failed = try normalizeLine(alloc, "{\"method\":\"turn/completed\",\"params\":{\"turn\":{\"status\":\"failed\"}}}");
    defer failed.free(alloc);
    try std.testing.expect(failed == .error_code);
    try std.testing.expectEqualStrings("provider_error", failed.error_code);

    const interrupted = try normalizeLine(alloc, "{\"method\":\"turn/completed\",\"params\":{\"turn\":{\"status\":\"interrupted\"}}}");
    defer interrupted.free(alloc);
    try std.testing.expect(interrupted == .error_code);
    try std.testing.expectEqualStrings("cancelled", interrupted.error_code);

    const missing_status = try normalizeLine(alloc, "{\"method\":\"turn/completed\",\"params\":{\"turn\":{}}}");
    try std.testing.expect(missing_status == .ignored);

    const init_result = try normalizeLine(alloc, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"userAgent\":\"x\"}}");
    try std.testing.expect(init_result == .ignored);
}

test "normalizeLine extracts text deltas from several shapes" {
    const alloc = std.testing.allocator;

    const cases = [_]struct { line: []const u8, want: []const u8 }{
        .{ .line = "{\"method\":\"item/agentMessage/delta\",\"params\":{\"delta\":\"Hel\"}}", .want = "Hel" },
        .{ .line = "{\"method\":\"item/outputText/delta\",\"params\":{\"delta\":{\"text\":\"lo\"}}}", .want = "lo" },
        .{ .line = "{\"method\":\"message\",\"params\":{\"text\":\" world\"}}", .want = " world" },
        .{ .line = "{\"method\":\"item/message\",\"params\":{\"item\":{\"text\":\"!\"}}}", .want = "!" },
        .{ .line = "{\"method\":\"codex/event/agent_message_delta\",\"params\":{\"msg\":{\"delta\":\"ok\"}}}", .want = "ok" },
        .{ .line = "{\"method\":\"output\",\"params\":{\"text\":\"out\"}}", .want = "out" },
    };
    for (cases) |case| {
        const ev = try normalizeLine(alloc, case.line);
        defer ev.free(alloc);
        try std.testing.expect(ev == .text_delta);
        try std.testing.expectEqualStrings(case.want, ev.text_delta);
    }

    const empty_delta = try normalizeLine(alloc, "{\"method\":\"item/agentMessage/delta\",\"params\":{\"delta\":\"\"}}");
    try std.testing.expect(empty_delta == .ignored);
}

test "normalizeLine maps tool calls and tool results" {
    const alloc = std.testing.allocator;

    const call_line = "{\"method\":\"item/started\",\"params\":{\"item\":{\"type\":\"mcpToolCall\",\"id\":\"call_1\",\"name\":\"screen_read\",\"arguments\":{\"app\":\"Notes\"},\"status\":\"inProgress\"}}}";
    const call = try normalizeLine(alloc, call_line);
    defer call.free(alloc);
    try std.testing.expect(call == .tool_call);
    try std.testing.expectEqualStrings("call_1", call.tool_call.id);
    try std.testing.expectEqualStrings("screen_read", call.tool_call.name);
    try std.testing.expectEqualStrings("{\"app\":\"Notes\"}", call.tool_call.arguments_json);

    // Arguments supplied as an already-encoded JSON string are kept verbatim.
    const string_args = try normalizeLine(alloc, "{\"method\":\"item/started\",\"params\":{\"item\":{\"type\":\"tool_call\",\"id\":\"call_2\",\"name\":\"wait\",\"arguments\":\"{\\\"ms\\\":10}\"}}}");
    defer string_args.free(alloc);
    try std.testing.expect(string_args == .tool_call);
    try std.testing.expectEqualStrings("{\"ms\":10}", string_args.tool_call.arguments_json);

    // A function_call completed item without output is still the call itself.
    const fn_call = try normalizeLine(alloc, "{\"method\":\"item/completed\",\"params\":{\"item\":{\"type\":\"function_call\",\"id\":\"call_3\",\"name\":\"app_open\"}}}");
    defer fn_call.free(alloc);
    try std.testing.expect(fn_call == .tool_call);
    try std.testing.expectEqualStrings("app_open", fn_call.tool_call.name);
    try std.testing.expectEqualStrings("{}", fn_call.tool_call.arguments_json);

    // A commandExecution still in progress: its command field becomes the
    // arguments object and the item type stands in for the tool name.
    const cmd_call = try normalizeLine(alloc, "{\"method\":\"item/started\",\"params\":{\"item\":{\"type\":\"commandExecution\",\"id\":\"call_6\",\"command\":\"ls -la\",\"status\":\"inProgress\"}}}");
    defer cmd_call.free(alloc);
    try std.testing.expect(cmd_call == .tool_call);
    try std.testing.expectEqualStrings("commandExecution", cmd_call.tool_call.name);
    try std.testing.expectEqualStrings("{\"command\":\"ls -la\"}", cmd_call.tool_call.arguments_json);
    try std.testing.expectEqual(cli_event.ToolKind.command, cmd_call.tool_call.kind);

    const edit_call = try normalizeLine(alloc, "{\"method\":\"item/started\",\"params\":{\"item\":{\"type\":\"fileChange\",\"id\":\"call_ed\",\"changes\":[]}}}");
    defer edit_call.free(alloc);
    try std.testing.expect(edit_call == .tool_call);
    try std.testing.expectEqual(cli_event.ToolKind.edit, edit_call.tool_call.kind);

    // Command output deltas are not assistant reply text.
    const cmd_output = try normalizeLine(alloc, "{\"method\":\"item/commandExecution/outputDelta\",\"params\":{\"itemId\":\"call_6\",\"delta\":\"total 0\\n\"}}");
    try std.testing.expect(cmd_output == .ignored);

    // A commandExecution completed item with output becomes a tool result.
    const result_line = "{\"method\":\"item/completed\",\"params\":{\"item\":{\"type\":\"commandExecution\",\"id\":\"call_4\",\"command\":\"ls\",\"status\":\"completed\",\"aggregatedOutput\":\"a.txt\\n\",\"exitCode\":0}}}";
    const result_ev = try normalizeLine(alloc, result_line);
    defer result_ev.free(alloc);
    try std.testing.expect(result_ev == .tool_result);
    try std.testing.expectEqualStrings("call_4", result_ev.tool_result.id);
    try std.testing.expect(result_ev.tool_result.ok);
    try std.testing.expectEqualStrings("a.txt\n", result_ev.tool_result.text);

    const failed_line = "{\"method\":\"item/completed\",\"params\":{\"item\":{\"type\":\"commandExecution\",\"id\":\"call_5\",\"command\":\"false\",\"status\":\"failed\",\"aggregatedOutput\":\"boom\",\"exitCode\":1}}}";
    const failed = try normalizeLine(alloc, failed_line);
    defer failed.free(alloc);
    try std.testing.expect(failed == .tool_result);
    try std.testing.expect(!failed.tool_result.ok);
    try std.testing.expectEqualStrings("boom", failed.tool_result.text);

    // A failed item without output still finishes the call as an error result.
    const bare_failed = try normalizeLine(alloc, "{\"method\":\"item/completed\",\"params\":{\"item\":{\"type\":\"mcpToolCall\",\"id\":\"call_7\",\"name\":\"x\",\"status\":\"failed\"}}}");
    defer bare_failed.free(alloc);
    try std.testing.expect(bare_failed == .tool_result);
    try std.testing.expect(!bare_failed.tool_result.ok);
    try std.testing.expectEqualStrings("", bare_failed.tool_result.text);
}

test "normalizeLine maps errors and tolerates junk" {
    const alloc = std.testing.allocator;

    const rpc_err = try normalizeLine(alloc, "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":-32601,\"message\":\"method not found: secret\"}}");
    defer rpc_err.free(alloc);
    try std.testing.expect(rpc_err == .error_code);
    try std.testing.expectEqualStrings("-32601", rpc_err.error_code);

    const notif_err = try normalizeLine(alloc, "{\"method\":\"turn/failed\",\"params\":{\"code\":\"rate_limited\",\"message\":\"slow down\"}}");
    defer notif_err.free(alloc);
    try std.testing.expect(notif_err == .error_code);
    try std.testing.expectEqualStrings("rate_limited", notif_err.error_code);

    const unknown = try normalizeLine(alloc, "{\"method\":\"thread/started\",\"params\":{\"thread\":{\"id\":\"t\"}}}");
    try std.testing.expect(unknown == .ignored);

    const bare_string = try normalizeLine(alloc, "\"hello\"");
    try std.testing.expect(bare_string == .ignored);

    const empty_line = try normalizeLine(alloc, "   \r\n");
    try std.testing.expect(empty_line == .ignored);

    const odd_item = try normalizeLine(alloc, "{\"method\":\"item/started\",\"params\":{\"item\":{\"type\":\"mcpToolCall\",\"status\":\"inProgress\"}}}");
    try std.testing.expect(odd_item == .ignored);

    try std.testing.expectError(error.InvalidJson, normalizeLine(alloc, "this is not json"));
    try std.testing.expectError(error.InvalidJson, normalizeLine(alloc, "{\"method\":"));
    try std.testing.expectError(error.InvalidJson, normalizeLine(alloc, "[1,2,3] trailing"));
}

test "normalizeLine ignores agentMessage item completions to avoid duplicate text" {
    const alloc = std.testing.allocator;
    const ev = try normalizeLine(alloc, "{\"method\":\"item/completed\",\"params\":{\"item\":{\"type\":\"agentMessage\",\"id\":\"m1\",\"text\":\"full reply\"}}}");
    try std.testing.expect(ev == .ignored);
}

test "CliEvent free releases strings from normalizeLine" {
    const alloc = std.testing.allocator;
    const ev = try normalizeLine(alloc, "{\"method\":\"item/agentMessage/delta\",\"params\":{\"delta\":\"bye\"}}");
    defer ev.free(alloc);
    try std.testing.expectEqualStrings("bye", ev.text_delta);
}

test "parseApprovalRequest detects new and legacy approval methods and encodes decisions" {
    const alloc = std.testing.allocator;

    const command = (try parseApprovalRequest(alloc, "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"item/commandExecution/requestApproval\",\"params\":{\"threadId\":\"t\",\"turnId\":\"u\",\"itemId\":\"i\"}}")).?;
    defer command.free(alloc);
    try std.testing.expectEqualStrings("11", command.id_json);
    try std.testing.expectEqual(cli_event.ToolKind.command, command.kind);
    try std.testing.expect(!command.legacy);
    const accept = try encodeApprovalResponse(alloc, command.id_json, true, command.legacy);
    defer alloc.free(accept);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":{\"decision\":\"accept\"}}", accept);
    const decline = try encodeApprovalResponse(alloc, command.id_json, false, command.legacy);
    defer alloc.free(decline);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":{\"decision\":\"decline\"}}", decline);

    const file_change = (try parseApprovalRequest(alloc, "{\"id\":\"req_2\",\"method\":\"item/fileChange/requestApproval\",\"params\":{}}")).?;
    defer file_change.free(alloc);
    try std.testing.expectEqualStrings("\"req_2\"", file_change.id_json);
    try std.testing.expectEqual(cli_event.ToolKind.edit, file_change.kind);

    const legacy = (try parseApprovalRequest(alloc, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"execCommandApproval\",\"params\":{}}")).?;
    defer legacy.free(alloc);
    try std.testing.expect(legacy.legacy);
    try std.testing.expectEqual(cli_event.ToolKind.command, legacy.kind);
    const approved = try encodeApprovalResponse(alloc, legacy.id_json, true, legacy.legacy);
    defer alloc.free(approved);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"decision\":\"approved\"}}", approved);
    const denied = try encodeApprovalResponse(alloc, legacy.id_json, false, legacy.legacy);
    defer alloc.free(denied);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"decision\":\"denied\"}}", denied);

    // Ordinary responses and notifications are not approval requests.
    try std.testing.expect((try parseApprovalRequest(alloc, "{\"id\":1,\"result\":{}}")) == null);
    try std.testing.expect((try parseApprovalRequest(alloc, "{\"method\":\"turn/completed\",\"params\":{}}")) == null);
    try std.testing.expect((try parseApprovalRequest(alloc, "{\"method\":\"item/commandExecution/requestApproval\"}")) == null);
}
