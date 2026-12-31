//! JSON-RPC codec for the Agent Client Protocol (ACP) (pure).
//!
//! Builders emit one JSON object per line for `initialize`, `session/new`,
//! `session/prompt`, permission responses and `session/cancel`.
//! `parseLine` accepts one line from the agent and maps it into an `AcpEvent`:
//! - response with `result.sessionId` -> `.session_id`
//! - notification `session/update` with `params.update.sessionUpdate`:
//!   `agent_message_chunk` -> `.agent_text`, `agent_thought_chunk` ->
//!   `.thought`, `tool_call` -> `.tool_call`, `tool_call_update` ->
//!   `.tool_call_update`, `plan` and unknown kinds -> `.ignored`
//! - request `session/request_permission` -> `.permission_request`
//! - response with `result.stopReason` -> `.done`
//! - response with `error` -> `.error_code`
//!
//! Returned strings are allocated with the parser's allocator; free with
//! `AcpEvent.free` or use an arena. Malformed JSON returns `error.InvalidJson`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json_util = @import("json_util.zig");
const cli_event = @import("cli_event.zig");

pub const CliEvent = cli_event.CliEvent;
pub const ParseError = json_util.ParseError;

pub const ACP_PROTOCOL_VERSION: u32 = 1;

/// ACP permission outcome. `allow_once`/`reject_once` select the canonical
/// option id; servers that generate their own option ids can use
/// `encodePermissionSelected`.
pub const PermissionDecision = enum { allow_once, reject_once, cancel };

/// `initialize` with protocol version 1, read-only file-system access for the
/// agent, no terminal, and client name `mac`.
pub fn encodeInitialize(alloc: Allocator, id: u64) Allocator.Error![]u8 {
    const FsCaps = struct { readTextFile: bool, writeTextFile: bool };
    const ClientCaps = struct { fs: FsCaps, terminal: bool };
    const ClientInfo = struct { name: []const u8 };
    const Params = struct {
        protocolVersion: u32,
        clientCapabilities: ClientCaps,
        clientInfo: ClientInfo,
    };
    const Request = struct {
        jsonrpc: []const u8,
        id: u64,
        method: []const u8,
        params: Params,
    };
    return std.json.Stringify.valueAlloc(alloc, Request{
        .jsonrpc = "2.0",
        .id = id,
        .method = "initialize",
        .params = .{
            .protocolVersion = ACP_PROTOCOL_VERSION,
            .clientCapabilities = .{
                .fs = .{ .readTextFile = true, .writeTextFile = false },
                .terminal = false,
            },
            .clientInfo = .{ .name = "mac" },
        },
    }, .{});
}

/// `session/new` with an empty `mcpServers` list.
pub fn encodeSessionNew(alloc: Allocator, id: u64, cwd: []const u8) Allocator.Error![]u8 {
    const Params = struct {
        cwd: []const u8,
        mcpServers: []const []const u8,
    };
    const Request = struct {
        jsonrpc: []const u8,
        id: u64,
        method: []const u8,
        params: Params,
    };
    return std.json.Stringify.valueAlloc(alloc, Request{
        .jsonrpc = "2.0",
        .id = id,
        .method = "session/new",
        .params = .{ .cwd = cwd, .mcpServers = &.{} },
    }, .{});
}

/// `session/prompt` with a single text block.
pub fn encodeSessionPrompt(alloc: Allocator, id: u64, session_id: []const u8, text: []const u8) Allocator.Error![]u8 {
    const PromptBlock = struct {
        type: []const u8,
        text: []const u8,
    };
    const Params = struct {
        sessionId: []const u8,
        prompt: []const PromptBlock,
    };
    const Request = struct {
        jsonrpc: []const u8,
        id: u64,
        method: []const u8,
        params: Params,
    };
    return std.json.Stringify.valueAlloc(alloc, Request{
        .jsonrpc = "2.0",
        .id = id,
        .method = "session/prompt",
        .params = .{
            .sessionId = session_id,
            .prompt = &.{.{ .type = "text", .text = text }},
        },
    }, .{});
}

/// JSON-RPC response to a `session/request_permission` request.
pub fn encodePermissionResponse(alloc: Allocator, id: u64, decision: PermissionDecision) Allocator.Error![]u8 {
    return switch (decision) {
        .allow_once => std.fmt.allocPrint(
            alloc,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"outcome\":{{\"outcome\":\"selected\",\"optionId\":\"allow_once\"}}}}}}",
            .{id},
        ),
        .reject_once => std.fmt.allocPrint(
            alloc,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"outcome\":{{\"outcome\":\"selected\",\"optionId\":\"reject_once\"}}}}}}",
            .{id},
        ),
        .cancel => std.fmt.allocPrint(
            alloc,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"outcome\":{{\"outcome\":\"cancelled\"}}}}}}",
            .{id},
        ),
    };
}

/// Response selecting an explicit option id supplied by the server's
/// permission request.
pub fn encodePermissionSelected(alloc: Allocator, id: u64, option_id: []const u8) Allocator.Error![]u8 {
    const option_json = try std.json.Stringify.valueAlloc(alloc, option_id, .{});
    defer alloc.free(option_json);
    return std.fmt.allocPrint(
        alloc,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"outcome\":{{\"outcome\":\"selected\",\"optionId\":{s}}}}}}}",
        .{ id, option_json },
    );
}

/// `session/cancel` notification (no id): asks the agent to stop the turn.
pub fn encodeCancel(alloc: Allocator, session_id: []const u8) Allocator.Error![]u8 {
    const Params = struct { sessionId: []const u8 };
    const Notification = struct {
        jsonrpc: []const u8,
        method: []const u8,
        params: Params,
    };
    return std.json.Stringify.valueAlloc(alloc, Notification{
        .jsonrpc = "2.0",
        .method = "session/cancel",
        .params = .{ .sessionId = session_id },
    }, .{});
}

pub const AcpEvent = union(enum) {
    session_id: []const u8,
    agent_text: []const u8,
    thought: []const u8,
    tool_call: struct {
        id: []const u8,
        name: []const u8,
        args_json: []const u8,
        kind: cli_event.ToolKind,
    },
    tool_call_update: struct {
        id: []const u8,
        status: []const u8,
        text: ?[]const u8,
    },
    permission_request: struct {
        /// JSON-RPC request id formatted as a string.
        id: []const u8,
        title: []const u8,
        /// Option ids advertised by the server for allowing and rejecting the
        /// request, when present in `params.options`.
        allow_option_id: ?[]const u8,
        reject_option_id: ?[]const u8,
    },
    done: ?[]const u8,
    error_code: []const u8,
    ignored,

    pub fn free(self: AcpEvent, alloc: Allocator) void {
        switch (self) {
            .session_id => |sid| alloc.free(sid),
            .agent_text => |text| alloc.free(text),
            .thought => |text| alloc.free(text),
            .tool_call => |call| {
                alloc.free(call.id);
                alloc.free(call.name);
                alloc.free(call.args_json);
            },
            // kind is a coarse enum and owns no allocation.
            .tool_call_update => |update| {
                alloc.free(update.id);
                alloc.free(update.status);
                if (update.text) |text| alloc.free(text);
            },
            .permission_request => |req| {
                alloc.free(req.id);
                alloc.free(req.title);
                if (req.allow_option_id) |id| alloc.free(id);
                if (req.reject_option_id) |id| alloc.free(id);
            },
            .done => |reason| if (reason) |r| alloc.free(r),
            .error_code => |code| alloc.free(code),
            .ignored => {},
        }
    }
};

/// Maps an ACP event onto the shared event vocabulary. Slices are borrowed
/// from `e` (no allocation). Thought chunks, session ids, permission requests
/// and plan-updates map to `.ignored`; a finished tool-call update maps to
/// `.tool_result`.
pub fn toCliEvent(e: AcpEvent) CliEvent {
    return switch (e) {
        .agent_text => |text| .{ .text_delta = text },
        .tool_call => |call| .{ .tool_call = .{
            .id = call.id,
            .name = call.name,
            .arguments_json = call.args_json,
            .kind = call.kind,
        } },
        .tool_call_update => |update| blk: {
            if (std.mem.eql(u8, update.status, "completed")) {
                break :blk .{ .tool_result = .{ .id = update.id, .ok = true, .text = update.text orelse "" } };
            }
            if (std.mem.eql(u8, update.status, "failed")) {
                break :blk .{ .tool_result = .{ .id = update.id, .ok = false, .text = update.text orelse "" } };
            }
            break :blk .ignored;
        },
        .error_code => |code| .{ .error_code = code },
        .done => .turn_done,
        .session_id, .thought, .permission_request, .ignored => .ignored,
    };
}

fn contentTextDepth(value: ?std.json.Value, depth: usize) ?[]const u8 {
    if (depth > 16) return null;
    const v = value orelse return null;
    return switch (v) {
        .string => |s| if (s.len > 0) s else null,
        .object => |obj| blk: {
            if (json_util.getNonEmptyString(obj, "text")) |text| break :blk text;
            // Tool-call updates wrap text blocks as {"type":"content",
            // "content":{"type":"text","text":"..."}}.
            if (obj.get("content")) |inner| break :blk contentTextDepth(inner, depth + 1);
            break :blk null;
        },
        .array => |arr| blk: {
            for (arr.items) |part| {
                if (contentTextDepth(part, depth + 1)) |text| break :blk text;
            }
            break :blk null;
        },
        else => null,
    };
}

fn contentText(value: ?std.json.Value) ?[]const u8 {
    return contentTextDepth(value, 0);
}

fn updateText(update: std.json.ObjectMap) ?[]const u8 {
    if (contentText(update.get("content"))) |text| return text;
    if (update.get("rawOutput")) |raw| {
        if (contentText(raw)) |text| return text;
    }
    return json_util.getNonEmptyString(update, "text");
}

fn classifyToolKind(kind: ?[]const u8) cli_event.ToolKind {
    const k = kind orelse return .tool;
    if (std.mem.eql(u8, k, "execute") or std.mem.eql(u8, k, "exec") or std.mem.eql(u8, k, "command")) return .command;
    if (std.mem.eql(u8, k, "edit") or std.mem.eql(u8, k, "write") or std.mem.eql(u8, k, "patch")) return .edit;
    return .tool;
}

fn parseUpdate(alloc: Allocator, update: std.json.ObjectMap) ParseError!AcpEvent {
    const kind = json_util.getNonEmptyString(update, "sessionUpdate") orelse return .ignored;

    if (std.mem.eql(u8, kind, "agent_message_chunk")) {
        const text = contentText(update.get("content")) orelse return .ignored;
        return .{ .agent_text = try alloc.dupe(u8, text) };
    }
    if (std.mem.eql(u8, kind, "agent_thought_chunk")) {
        const text = contentText(update.get("content")) orelse return .ignored;
        return .{ .thought = try alloc.dupe(u8, text) };
    }
    if (std.mem.eql(u8, kind, "tool_call")) {
        const id = json_util.getNonEmptyString(update, "toolCallId") orelse "";
        const name = json_util.getNonEmptyString(update, "title") orelse
            json_util.getNonEmptyString(update, "name") orelse
            json_util.getNonEmptyString(update, "kind") orelse
            "tool";
        const args = try json_util.argumentsFromValue(alloc, update.get("rawInput"));
        errdefer alloc.free(args);
        const id_owned = try alloc.dupe(u8, id);
        errdefer alloc.free(id_owned);
        const name_owned = try alloc.dupe(u8, name);
        return .{ .tool_call = .{
            .id = id_owned,
            .name = name_owned,
            .args_json = args,
            .kind = classifyToolKind(json_util.getNonEmptyString(update, "kind")),
        } };
    }
    if (std.mem.eql(u8, kind, "tool_call_update")) {
        const id = json_util.getNonEmptyString(update, "toolCallId") orelse "";
        const status = json_util.getNonEmptyString(update, "status") orelse "";
        const text = try json_util.dupeNonEmpty(alloc, updateText(update));
        errdefer if (text) |t| alloc.free(t);
        const id_owned = try alloc.dupe(u8, id);
        errdefer alloc.free(id_owned);
        const status_owned = try alloc.dupe(u8, status);
        return .{ .tool_call_update = .{
            .id = id_owned,
            .status = status_owned,
            .text = text,
        } };
    }
    // "plan" and future update kinds carry nothing the engine acts on.
    return .ignored;
}

const PermissionOptions = struct {
    allow: ?[]u8 = null,
    reject: ?[]u8 = null,
};

fn parsePermissionOptions(alloc: Allocator, params: ?std.json.ObjectMap) Allocator.Error!PermissionOptions {
    var allow_once: ?[]u8 = null;
    var allow_always: ?[]u8 = null;
    var reject_once: ?[]u8 = null;
    var reject_always: ?[]u8 = null;
    errdefer {
        if (allow_once) |v| alloc.free(v);
        if (allow_always) |v| alloc.free(v);
        if (reject_once) |v| alloc.free(v);
        if (reject_always) |v| alloc.free(v);
    }
    if (params) |p| {
        if (json_util.getArray(p, "options")) |options| {
            for (options) |item| {
                const obj = json_util.asObject(item) orelse continue;
                const option_id = json_util.getNonEmptyString(obj, "optionId") orelse continue;
                const kind = json_util.getNonEmptyString(obj, "kind") orelse option_id;
                if (std.mem.eql(u8, kind, "allow_once") or std.mem.eql(u8, option_id, "allow_once")) {
                    if (allow_once == null) allow_once = try alloc.dupe(u8, option_id);
                } else if (std.mem.eql(u8, kind, "allow_always")) {
                    if (allow_always == null) allow_always = try alloc.dupe(u8, option_id);
                } else if (std.mem.eql(u8, kind, "reject_once") or std.mem.eql(u8, option_id, "reject_once")) {
                    if (reject_once == null) reject_once = try alloc.dupe(u8, option_id);
                } else if (std.mem.eql(u8, kind, "reject_always")) {
                    if (reject_always == null) reject_always = try alloc.dupe(u8, option_id);
                }
            }
        }
    }
    const allow = allow_once orelse allow_always;
    if (allow_once != null and allow_always != null) alloc.free(allow_always.?);
    const reject = reject_once orelse reject_always;
    if (reject_once != null and reject_always != null) alloc.free(reject_always.?);
    return .{ .allow = allow, .reject = reject };
}

/// Parses one ACP line. Returned strings are allocated with `alloc`; free
/// with `AcpEvent.free` or use an arena. Blank lines and unrecognised
/// messages become `.ignored`; malformed JSON returns `error.InvalidJson`.
pub fn parseLine(alloc: Allocator, line: []const u8) ParseError!AcpEvent {
    var parsed = (try json_util.parseTrimmed(alloc, line)) orelse return .ignored;
    defer parsed.deinit();

    const root = json_util.asObject(parsed.value) orelse return .ignored;

    if (json_util.getString(root, "method")) |method| {
        const params = json_util.getObject(root, "params");

        if (std.mem.eql(u8, method, "session/update")) {
            const p = params orelse return .ignored;
            const update = json_util.getObject(p, "update") orelse return .ignored;
            return parseUpdate(alloc, update);
        }

        if (std.mem.eql(u8, method, "session/request_permission")) {
            const id_value = root.get("id") orelse return .ignored;
            const id = (try json_util.formatJsonId(alloc, id_value)) orelse return .ignored;
            errdefer alloc.free(id);
            var title_src: ?[]const u8 = null;
            if (params) |p| {
                if (json_util.getObject(p, "toolCall")) |tool_call| {
                    title_src = json_util.getNonEmptyString(tool_call, "title") orelse
                        json_util.getNonEmptyString(tool_call, "name");
                }
                if (title_src == null) title_src = json_util.getNonEmptyString(p, "title");
            }
            const title = try json_util.dupeOrEmpty(alloc, title_src);
            errdefer alloc.free(title);
            const options = try parsePermissionOptions(alloc, params);
            errdefer {
                if (options.allow) |option| alloc.free(option);
                if (options.reject) |option| alloc.free(option);
            }
            return .{ .permission_request = .{
                .id = id,
                .title = title,
                .allow_option_id = options.allow,
                .reject_option_id = options.reject,
            } };
        }

        return .ignored;
    }

    if (root.get("error")) |err_value| {
        if (!json_util.isNull(err_value)) {
            return .{ .error_code = try json_util.errorCode(alloc, err_value) };
        }
    }

    if (root.get("result")) |result| {
        const robj = json_util.asObject(result) orelse return .ignored;
        if (json_util.getNonEmptyString(robj, "sessionId")) |sid| {
            return .{ .session_id = try alloc.dupe(u8, sid) };
        }
        if (json_util.getString(robj, "stopReason")) |reason| {
            if (reason.len > 0) {
                return .{ .done = try alloc.dupe(u8, reason) };
            }
            return .{ .done = null };
        }
        return .ignored;
    }

    return .ignored;
}

test "encodeInitialize has protocol version, read-only fs, no terminal and mac client" {
    const alloc = std.testing.allocator;
    const out = try encodeInitialize(alloc, 1);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{\"fs\":{\"readTextFile\":true,\"writeTextFile\":false},\"terminal\":false},\"clientInfo\":{\"name\":\"mac\"}}}",
        out,
    );
}

test "encodeSessionNew, encodeSessionPrompt and encodeCancel escape strings" {
    const alloc = std.testing.allocator;

    const new_out = try encodeSessionNew(alloc, 2, "/Users/me/Pro\"ject");
    defer alloc.free(new_out);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{\"cwd\":\"/Users/me/Pro\\\"ject\",\"mcpServers\":[]}}",
        new_out,
    );

    const prompt_out = try encodeSessionPrompt(alloc, 3, "sess_1", "open \"Notes\"");
    defer alloc.free(prompt_out);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"sess_1\",\"prompt\":[{\"type\":\"text\",\"text\":\"open \\\"Notes\\\"\"}]}}",
        prompt_out,
    );

    const cancel_out = try encodeCancel(alloc, "sess_1");
    defer alloc.free(cancel_out);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"sess_1\"}}",
        cancel_out,
    );
}

test "encodePermissionResponse covers allow, reject and cancel" {
    const alloc = std.testing.allocator;

    const allow = try encodePermissionResponse(alloc, 7, .allow_once);
    defer alloc.free(allow);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_once\"}}}",
        allow,
    );

    const reject = try encodePermissionResponse(alloc, 8, .reject_once);
    defer alloc.free(reject);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"reject_once\"}}}",
        reject,
    );

    const cancel = try encodePermissionResponse(alloc, 9, .cancel);
    defer alloc.free(cancel);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"outcome\":{\"outcome\":\"cancelled\"}}}",
        cancel,
    );

    const selected = try encodePermissionSelected(alloc, 10, "opt\"1");
    defer alloc.free(selected);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"opt\\\"1\"}}}",
        selected,
    );
}

test "parseLine handles session/new response and prompt completion" {
    const alloc = std.testing.allocator;

    const new_resp = try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"sess_abc\"}}");
    defer new_resp.free(alloc);
    try std.testing.expect(new_resp == .session_id);
    try std.testing.expectEqualStrings("sess_abc", new_resp.session_id);

    const done = try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"stopReason\":\"end_turn\"}}");
    defer done.free(alloc);
    try std.testing.expect(done == .done);
    try std.testing.expectEqualStrings("end_turn", done.done.?);
    try std.testing.expect(toCliEvent(done) == .turn_done);

    const cancelled = try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"stopReason\":\"cancelled\"}}");
    defer cancelled.free(alloc);
    try std.testing.expectEqualStrings("cancelled", cancelled.done.?);

    const init_resp = try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1,\"agentCapabilities\":{}}}");
    try std.testing.expect(init_resp == .ignored);
}

test "parseLine handles session/update chunks, thoughts and tools" {
    const alloc = std.testing.allocator;

    const text_ev = try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"Hel\"}}}}");
    defer text_ev.free(alloc);
    try std.testing.expect(text_ev == .agent_text);
    try std.testing.expectEqualStrings("Hel", text_ev.agent_text);
    const mapped_text = toCliEvent(text_ev);
    try std.testing.expect(mapped_text == .text_delta);
    try std.testing.expectEqualStrings("Hel", mapped_text.text_delta);

    const thought = try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\",\"update\":{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":\"thinking\"}}}}");
    defer thought.free(alloc);
    try std.testing.expect(thought == .thought);
    try std.testing.expectEqualStrings("thinking", thought.thought);
    try std.testing.expect(toCliEvent(thought) == .ignored);

    const call = try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\",\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"tc_1\",\"title\":\"Read screen\",\"kind\":\"read\",\"rawInput\":{\"app\":\"Notes\"},\"status\":\"pending\"}}}");
    defer call.free(alloc);
    try std.testing.expect(call == .tool_call);
    try std.testing.expectEqualStrings("tc_1", call.tool_call.id);
    try std.testing.expectEqualStrings("Read screen", call.tool_call.name);
    try std.testing.expectEqualStrings("{\"app\":\"Notes\"}", call.tool_call.args_json);
    try std.testing.expectEqual(cli_event.ToolKind.tool, call.tool_call.kind);
    const mapped_call = toCliEvent(call);
    try std.testing.expect(mapped_call == .tool_call);
    try std.testing.expectEqual(cli_event.ToolKind.tool, mapped_call.tool_call.kind);

    // Missing rawInput becomes an empty object; missing title falls back to kind.
    const bare_call = try parseLine(alloc, "{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"tc_2\",\"kind\":\"execute\"}}}");
    defer bare_call.free(alloc);
    try std.testing.expect(bare_call == .tool_call);
    try std.testing.expectEqualStrings("execute", bare_call.tool_call.name);
    try std.testing.expectEqualStrings("{}", bare_call.tool_call.args_json);
    try std.testing.expectEqual(cli_event.ToolKind.command, bare_call.tool_call.kind);
}

test "parseLine handles tool_call_update with content and maps finished ones" {
    const alloc = std.testing.allocator;

    const running = try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"tc_1\",\"status\":\"in_progress\"}}}");
    defer running.free(alloc);
    try std.testing.expect(running == .tool_call_update);
    try std.testing.expectEqualStrings("tc_1", running.tool_call_update.id);
    try std.testing.expectEqualStrings("in_progress", running.tool_call_update.status);
    try std.testing.expect(running.tool_call_update.text == null);
    try std.testing.expect(toCliEvent(running) == .ignored);

    const completed = try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"tc_1\",\"status\":\"completed\",\"content\":[{\"type\":\"diff\",\"path\":\"a.txt\"},{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":\"Screen: Notes\"}}]}}}");
    defer completed.free(alloc);
    try std.testing.expect(completed == .tool_call_update);
    try std.testing.expectEqualStrings("Screen: Notes", completed.tool_call_update.text.?);
    const mapped = toCliEvent(completed);
    try std.testing.expect(mapped == .tool_result);
    try std.testing.expect(mapped.tool_result.ok);
    try std.testing.expectEqualStrings("Screen: Notes", mapped.tool_result.text);

    const failed = try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"tc_1\",\"status\":\"failed\",\"content\":{\"type\":\"text\",\"text\":\"no access\"}}}}");
    defer failed.free(alloc);
    const mapped_failed = toCliEvent(failed);
    try std.testing.expect(mapped_failed == .tool_result);
    try std.testing.expect(!mapped_failed.tool_result.ok);
    try std.testing.expectEqualStrings("no access", mapped_failed.tool_result.text);

    const plan = try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"plan\",\"entries\":[]}}}");
    try std.testing.expect(plan == .ignored);
}

test "parseLine handles permission requests and errors" {
    const alloc = std.testing.allocator;

    const perm = try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"id\":17,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"s1\",\"toolCall\":{\"toolCallId\":\"tc_9\",\"title\":\"Run shell command\",\"status\":\"pending\"},\"options\":[]}}");
    defer perm.free(alloc);
    try std.testing.expect(perm == .permission_request);
    try std.testing.expectEqualStrings("17", perm.permission_request.id);
    try std.testing.expectEqualStrings("Run shell command", perm.permission_request.title);
    try std.testing.expect(perm.permission_request.allow_option_id == null);
    try std.testing.expect(perm.permission_request.reject_option_id == null);
    try std.testing.expect(toCliEvent(perm) == .ignored);

    const with_options = try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"id\":18,\"method\":\"session/request_permission\",\"params\":{\"toolCall\":{\"title\":\"Run shell command\"},\"options\":[{\"optionId\":\"opt_allow\",\"name\":\"Allow\",\"kind\":\"allow_once\"},{\"optionId\":\"opt_reject\",\"name\":\"Reject\",\"kind\":\"reject_once\"}]}}");
    defer with_options.free(alloc);
    try std.testing.expect(with_options == .permission_request);
    try std.testing.expectEqualStrings("opt_allow", with_options.permission_request.allow_option_id.?);
    try std.testing.expectEqualStrings("opt_reject", with_options.permission_request.reject_option_id.?);

    const string_id = try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"id\":\"perm_1\",\"method\":\"session/request_permission\",\"params\":{\"toolCall\":{\"title\":\"Open link\"}}}");
    defer string_id.free(alloc);
    try std.testing.expectEqualStrings("perm_1", string_id.permission_request.id);
    try std.testing.expectEqualStrings("Open link", string_id.permission_request.title);

    const err_ev = try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32000,\"message\":\"agent failed\"}}");
    defer err_ev.free(alloc);
    try std.testing.expect(err_ev == .error_code);
    try std.testing.expectEqualStrings("-32000", err_ev.error_code);
    const mapped_err = toCliEvent(err_ev);
    try std.testing.expect(mapped_err == .error_code);
}

test "parseLine tolerates unknown methods, bad shapes and junk" {
    const alloc = std.testing.allocator;

    try std.testing.expect((try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"future_kind\"}}}")) == .ignored);
    try std.testing.expect((try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\"}")) == .ignored);
    try std.testing.expect((try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"update\":\"nope\"}}")) == .ignored);
    try std.testing.expect((try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"fs/read_text_file\",\"id\":5,\"params\":{}}")) == .ignored);
    try std.testing.expect((try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}")) == .ignored);
    try std.testing.expect((try parseLine(alloc, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[1]}")) == .ignored);
    try std.testing.expect((try parseLine(alloc, "{\"method\":\"session/request_permission\"}")) == .ignored);
    try std.testing.expect((try parseLine(alloc, "null")) == .ignored);
    try std.testing.expect((try parseLine(alloc, "   ")) == .ignored);

    try std.testing.expectError(error.InvalidJson, parseLine(alloc, "not-json"));
    try std.testing.expectError(error.InvalidJson, parseLine(alloc, "{\"jsonrpc\":"));
}
