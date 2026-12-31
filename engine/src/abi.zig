//! C ABI exports matching include/mac_core.h. The engine is opaque to the app;
//! messages cross only as JSON bytes.

const std = @import("std");
const session = @import("session.zig");
const providers = @import("providers.zig");

pub const version = "0.1.0";

export fn mac_core_create() ?*session.Engine {
    return session.Engine.create(std.heap.c_allocator) catch null;
}

export fn mac_core_destroy(core: ?*session.Engine) void {
    const engine = core orelse return;
    engine.destroy();
}

export fn mac_core_send(core: ?*session.Engine, bytes: ?[*]const u8, len: usize) i32 {
    const engine = core orelse return -1;
    if (len > 0 and bytes == null) return -1;
    const slice: []const u8 = if (len == 0) "" else bytes.?[0..len];
    return if (engine.enqueueInbox(slice)) 0 else -1;
}

export fn mac_core_poll(core: ?*session.Engine, out_len: ?*usize) ?[*:0]u8 {
    const engine = core orelse return null;
    const ev = engine.pollEvent() orelse return null;
    if (out_len) |p| p.* = ev.len;
    return ev.ptr;
}

export fn mac_core_wait(core: ?*session.Engine, timeout_ms: i32, out_len: ?*usize) ?[*:0]u8 {
    const engine = core orelse return null;
    const ev = engine.waitEvent(timeout_ms) orelse return null;
    if (out_len) |p| p.* = ev.len;
    return ev.ptr;
}

export fn mac_core_free(ptr: ?[*:0]u8) void {
    if (ptr) |p| std.c.free(@ptrCast(p));
}

export fn mac_core_version() [*:0]const u8 {
    return version;
}

const testing = std.testing;

fn send(core: *session.Engine, msg: []const u8) bool {
    return mac_core_send(core, msg.ptr, msg.len) == 0;
}

fn nextEvent(core: *session.Engine, timeout_ms: i32) ?[:0]u8 {
    var len: usize = 0;
    const ptr = mac_core_wait(core, timeout_ms, &len) orelse return null;
    defer mac_core_free(ptr);
    const bytes = std.heap.c_allocator.dupe(u8, ptr[0..len]) catch return null;
    const z = std.heap.c_allocator.allocSentinel(u8, bytes.len, 0) catch {
        std.heap.c_allocator.free(bytes);
        return null;
    };
    @memcpy(z[0..bytes.len], bytes);
    std.heap.c_allocator.free(bytes);
    return z;
}

fn freeEvent(ev: [:0]u8) void {
    std.heap.c_allocator.free(ev);
}

const ParsedEvent = struct {
    typ: []const u8,
    root: std.json.ObjectMap,
    parsed: std.json.Parsed(std.json.Value),
};

fn parseEvent(gpa: std.mem.Allocator, ev: []const u8) !ParsedEvent {
    const trimmed = std.mem.trim(u8, ev, "\r\n");
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, trimmed, .{});
    errdefer parsed.deinit();
    const root = parsed.value.object;
    return .{
        .typ = root.get("type").?.string,
        .root = root,
        .parsed = parsed,
    };
}

/// Waits for an event of the given type, ignoring others (e.g. deltas).
fn waitForType(core: *session.Engine, gpa: std.mem.Allocator, typ: []const u8, timeout_ms: i32) !?ParsedEvent {
    const remaining = timeout_ms;
    while (true) {
        const ev = nextEvent(core, @max(remaining, 0)) orelse return null;
        defer freeEvent(ev);
        const pe = try parseEvent(gpa, ev);
        if (std.mem.eql(u8, pe.typ, typ)) return pe;
        pe.parsed.deinit();
        if (remaining == 0) return null;
    }
}

test "c abi version and null safety" {
    const v = std.mem.span(mac_core_version());
    try testing.expectEqualStrings("0.1.0", v);
    try testing.expect(mac_core_create() != null);
    // Destroying NULL and polling NULL are safe.
    mac_core_destroy(null);
    mac_core_free(null);
    try testing.expect(mac_core_poll(null, null) == null);
    try testing.expect(mac_core_send(null, "{}", 2) == -1);
}

test "c abi mock turn: screen_read tool call then Done" {
    const gpa = testing.allocator;
    const core = mac_core_create() orelse return error.CreateFailed;
    defer mac_core_destroy(core);

    try testing.expect(send(core, "{\"type\":\"configure\",\"provider\":\"mock\"}"));
    {
        const configured = (try waitForType(core, gpa, "configured", 2000)) orelse return error.Timeout;
        defer configured.parsed.deinit();
        try testing.expectEqualStrings("mock", configured.root.get("provider").?.string);
        try testing.expect(!configured.root.get("has_key").?.bool);
    }

    try testing.expect(send(core, "{\"type\":\"session.start\"}"));
    {
        const st = (try waitForType(core, gpa, "state", 2000)) orelse return error.Timeout;
        defer st.parsed.deinit();
        try testing.expectEqualStrings("listening", st.root.get("state").?.string);
    }

    try testing.expect(send(core, "{\"type\":\"user.final\",\"text\":\"what is on screen?\",\"source\":\"typed\"}"));
    // thinking state
    {
        const st = (try waitForType(core, gpa, "state", 2000)) orelse return error.Timeout;
        defer st.parsed.deinit();
        try testing.expectEqualStrings("thinking", st.root.get("state").?.string);
    }
    // mock asks for screen_read
    const call = (try waitForType(core, gpa, "tool.call", 2000)) orelse return error.Timeout;
    defer call.parsed.deinit();
    try testing.expectEqualStrings("screen_read", call.root.get("name").?.string);
    const call_id = try gpa.dupe(u8, call.root.get("id").?.string);
    defer gpa.free(call_id);
    try testing.expect(call.root.get("arguments").?.object.count() == 0);

    // Answer with a screen that has an app.
    const result = try std.fmt.allocPrint(gpa, "{{\"type\":\"tool.result\",\"id\":\"{s}\",\"ok\":true,\"output\":{{\"app\":\"Demo\",\"title\":\"Main\",\"elements\":[{{\"id\":1,\"role\":\"AXButton\",\"title\":\"Send\",\"value\":\"\",\"x\":10,\"y\":20,\"w\":80,\"h\":24}}],\"text\":\"hello\"}}}}", .{call_id});
    defer gpa.free(result);
    try testing.expect(send(core, result));

    // Expect say with the screen-aware reply, then turn.done ok, then listening.
    var saw_say = false;
    var saw_turn_done = false;
    var saw_listening = false;
    var guard: usize = 0;
    while (guard < 20 and !(saw_turn_done and saw_listening)) : (guard += 1) {
        const ev = nextEvent(core, 2000) orelse break;
        defer freeEvent(ev);
        const pe = try parseEvent(gpa, ev);
        defer pe.parsed.deinit();
        if (std.mem.eql(u8, pe.typ, "say")) {
            try testing.expectEqualStrings("Done \xe2\x80\x94 I can see the screen.", pe.root.get("text").?.string);
            try testing.expect(pe.root.get("done").?.bool);
            saw_say = true;
        } else if (std.mem.eql(u8, pe.typ, "turn.done")) {
            try testing.expectEqualStrings("ok", pe.root.get("status").?.string);
            saw_turn_done = true;
        } else if (std.mem.eql(u8, pe.typ, "state")) {
            if (std.mem.eql(u8, pe.root.get("state").?.string, "listening")) saw_listening = true;
        }
    }
    try testing.expect(saw_say);
    try testing.expect(saw_turn_done);
    try testing.expect(saw_listening);
}

test "c abi interrupt during pending tool call cancels and ignores late result" {
    const gpa = testing.allocator;
    const core = mac_core_create() orelse return error.CreateFailed;
    defer mac_core_destroy(core);

    try testing.expect(send(core, "{\"type\":\"configure\",\"provider\":\"mock\"}"));
    try testing.expect(send(core, "{\"type\":\"session.start\"}"));
    // Drain configured + listening.
    {
        const cfg = (try waitForType(core, gpa, "configured", 2000)) orelse return error.Timeout;
        cfg.parsed.deinit();
        const st = (try waitForType(core, gpa, "state", 2000)) orelse return error.Timeout;
        st.parsed.deinit();
    }
    try testing.expect(send(core, "{\"type\":\"user.final\",\"text\":\"look\"}"));
    const call = (try waitForType(core, gpa, "tool.call", 2000)) orelse return error.Timeout;
    defer call.parsed.deinit();
    const call_id = try gpa.dupe(u8, call.root.get("id").?.string);
    defer gpa.free(call_id);

    try testing.expect(send(core, "{\"type\":\"user.interrupt\"}"));
    const done = (try waitForType(core, gpa, "turn.done", 2000)) orelse return error.Timeout;
    defer done.parsed.deinit();
    try testing.expectEqualStrings("cancelled", done.root.get("status").?.string);
    const st = (try waitForType(core, gpa, "state", 2000)) orelse return error.Timeout;
    defer st.parsed.deinit();
    try testing.expectEqualStrings("listening", st.root.get("state").?.string);

    // Late tool.result for the cancelled call must be ignored: no say/turn.done.
    const result = try std.fmt.allocPrint(gpa, "{{\"type\":\"tool.result\",\"id\":\"{s}\",\"ok\":true,\"output\":{{\"app\":\"Demo\"}}}}", .{call_id});
    defer gpa.free(result);
    try testing.expect(send(core, result));
    try testing.expect(nextEvent(core, 150) == null);
}

test "c abi new user.final while a turn is active cancels it and starts a new turn" {
    const gpa = testing.allocator;
    const core = mac_core_create() orelse return error.CreateFailed;
    defer mac_core_destroy(core);

    try testing.expect(send(core, "{\"type\":\"configure\",\"provider\":\"mock\"}"));
    try testing.expect(send(core, "{\"type\":\"session.start\"}"));
    {
        const cfg = (try waitForType(core, gpa, "configured", 2000)) orelse return error.Timeout;
        cfg.parsed.deinit();
        const st = (try waitForType(core, gpa, "state", 2000)) orelse return error.Timeout;
        st.parsed.deinit();
    }
    try testing.expect(send(core, "{\"type\":\"user.final\",\"text\":\"first\"}"));
    const first_call = (try waitForType(core, gpa, "tool.call", 2000)) orelse return error.Timeout;
    first_call.parsed.deinit();

    // New request while waiting on the tool: cancelled then a fresh echo turn.
    try testing.expect(send(core, "{\"type\":\"user.final\",\"text\":\"echo second\"}"));
    const done = (try waitForType(core, gpa, "turn.done", 2000)) orelse return error.Timeout;
    defer done.parsed.deinit();
    try testing.expectEqualStrings("cancelled", done.root.get("status").?.string);

    var saw_echo = false;
    var saw_ok = false;
    var guard: usize = 0;
    while (guard < 20 and !(saw_echo and saw_ok)) : (guard += 1) {
        const ev = nextEvent(core, 2000) orelse break;
        defer freeEvent(ev);
        const pe = try parseEvent(gpa, ev);
        defer pe.parsed.deinit();
        if (std.mem.eql(u8, pe.typ, "say")) {
            try testing.expectEqualStrings("second", pe.root.get("text").?.string);
            saw_echo = true;
        } else if (std.mem.eql(u8, pe.typ, "turn.done")) {
            try testing.expectEqualStrings("ok", pe.root.get("status").?.string);
            saw_ok = true;
        }
    }
    try testing.expect(saw_echo);
    try testing.expect(saw_ok);
}

test "c abi missing key and bad config produce safe notices" {
    const gpa = testing.allocator;
    const core = mac_core_create() orelse return error.CreateFailed;
    defer mac_core_destroy(core);

    try testing.expect(send(core, "{\"type\":\"configure\",\"provider\":\"openai\",\"model\":\"m\",\"api_key\":\"\"}"));
    try testing.expect(send(core, "{\"type\":\"session.start\"}"));
    try testing.expect(send(core, "{\"type\":\"user.final\",\"text\":\"hi\"}"));

    const notice = (try waitForType(core, gpa, "notice", 2000)) orelse return error.Timeout;
    defer notice.parsed.deinit();
    try testing.expectEqualStrings("missing_key", notice.root.get("code").?.string);
    try testing.expect(notice.root.get("message").?.string.len > 0);

    const done = (try waitForType(core, gpa, "turn.done", 2000)) orelse return error.Timeout;
    defer done.parsed.deinit();
    try testing.expectEqualStrings("failed", done.root.get("status").?.string);
    const st = (try waitForType(core, gpa, "state", 2000)) orelse return error.Timeout;
    defer st.parsed.deinit();
    try testing.expectEqualStrings("listening", st.root.get("state").?.string);

    // Remote plain HTTP base URL is rejected as bad_config.
    try testing.expect(send(core, "{\"type\":\"configure\",\"provider\":\"openai\",\"model\":\"m\",\"api_key\":\"k\",\"base_url\":\"http://remote.example/v1\"}"));
    try testing.expect(send(core, "{\"type\":\"user.final\",\"text\":\"hi\"}"));
    var saw_bad_config = false;
    var guard: usize = 0;
    while (guard < 30 and !saw_bad_config) : (guard += 1) {
        const ev = nextEvent(core, 2000) orelse break;
        defer freeEvent(ev);
        const pe = try parseEvent(gpa, ev);
        defer pe.parsed.deinit();
        if (std.mem.eql(u8, pe.typ, "notice") and std.mem.eql(u8, pe.root.get("code").?.string, "bad_config")) {
            saw_bad_config = true;
        }
    }
    try testing.expect(saw_bad_config);
}

test "c abi session.stop clears state and returns idle" {
    const gpa = testing.allocator;
    const core = mac_core_create() orelse return error.CreateFailed;
    defer mac_core_destroy(core);

    try testing.expect(send(core, "{\"type\":\"configure\",\"provider\":\"mock\"}"));
    try testing.expect(send(core, "{\"type\":\"session.start\"}"));
    try testing.expect(send(core, "{\"type\":\"user.final\",\"text\":\"echo hi\"}"));

    var got_say = false;
    var guard: usize = 0;
    while (guard < 20 and !got_say) : (guard += 1) {
        const ev = nextEvent(core, 2000) orelse break;
        defer freeEvent(ev);
        const pe = try parseEvent(gpa, ev);
        defer pe.parsed.deinit();
        if (std.mem.eql(u8, pe.typ, "say") and std.mem.eql(u8, pe.root.get("text").?.string, "hi")) got_say = true;
    }
    try testing.expect(got_say);

    try testing.expect(send(core, "{\"type\":\"session.stop\"}"));
    var saw_idle = false;
    guard = 0;
    while (guard < 30 and !saw_idle) : (guard += 1) {
        const ev = nextEvent(core, 2000) orelse break;
        defer freeEvent(ev);
        const pe = try parseEvent(gpa, ev);
        defer pe.parsed.deinit();
        if (std.mem.eql(u8, pe.typ, "state") and std.mem.eql(u8, pe.root.get("state").?.string, "idle")) saw_idle = true;
    }
    try testing.expect(saw_idle);
}

// --- scripted provider tests (no network) -----------------------------------

const ScriptMode = enum { confirm_deny, confirm_allow, catastrophic, repeat, unique_tools };
var script_mode: ScriptMode = .confirm_deny;
var script_calls: usize = 0;
var script_last_tool: [1024]u8 = undefined;
var script_last_tool_len: usize = 0;
var script_last_tool_is_error: bool = false;

fn scriptReply(ctx: *const providers.Context, text: []const u8) providers.Error!providers.Response {
    ctx.on_delta(ctx.on_delta_ctx, text);
    return .{ .text = try ctx.alloc.dupe(u8, text), .tool_calls = &.{} };
}

fn scriptToolCall(alloc: std.mem.Allocator, id: []const u8, name: []const u8, arguments: []const u8) providers.Error!providers.Response {
    const calls = try alloc.alloc(providers.ToolCall, 1);
    calls[0] = .{
        .id = try alloc.dupe(u8, id),
        .name = try alloc.dupe(u8, name),
        .arguments = try alloc.dupe(u8, arguments),
    };
    return .{ .text = "", .tool_calls = calls };
}

fn scriptedProvider(ctx: *const providers.Context) providers.Error!providers.Response {
    const msgs = ctx.messages;
    if (msgs.len > 0) {
        const last = msgs[msgs.len - 1];
        if (last.role == .tool) {
            const n = @min(last.text.len, script_last_tool.len);
            @memcpy(script_last_tool[0..n], last.text[0..n]);
            script_last_tool_len = n;
            script_last_tool_is_error = last.is_error;
        }
    }
    script_calls += 1;
    const alloc = ctx.alloc;
    switch (script_mode) {
        .confirm_deny, .confirm_allow => {
            if (script_calls == 1) {
                return scriptToolCall(alloc, "call_shell", "shell_run", "{\"command\":\"ls -la\"}");
            }
            return scriptReply(ctx, if (script_mode == .confirm_deny) "Okay." else "Ran.");
        },
        .catastrophic => {
            if (script_calls == 1) {
                return scriptToolCall(alloc, "call_bad", "shell_run", "{\"command\":\"rm -rf /\"}");
            }
            return scriptReply(ctx, "Blocked.");
        },
        .repeat => {
            const id = try std.fmt.allocPrint(alloc, "call_{d}", .{script_calls});
            return scriptToolCall(alloc, id, "screen_read", "{}");
        },
        .unique_tools => {
            const id = try std.fmt.allocPrint(alloc, "call_{d}", .{script_calls});
            const args = try std.fmt.allocPrint(alloc, "{{\"text\":\"item_{d}\"}}", .{script_calls});
            return scriptToolCall(alloc, id, "clipboard_set", args);
        },
    }
}

fn drainUntilListening(core: *session.Engine, gpa: std.mem.Allocator) !void {
    const cfg = (try waitForType(core, gpa, "configured", 2000)) orelse return error.Timeout;
    cfg.parsed.deinit();
    const st = (try waitForType(core, gpa, "state", 2000)) orelse return error.Timeout;
    defer st.parsed.deinit();
    try testing.expectEqualStrings("listening", st.root.get("state").?.string);
}

test "c abi confirm deny: shell_run asks and denial returns declined_by_user to model" {
    const gpa = testing.allocator;
    providers.test_hook = scriptedProvider;
    defer providers.test_hook = null;
    script_mode = .confirm_deny;
    script_calls = 0;
    script_last_tool_len = 0;
    script_last_tool_is_error = false;

    const core = mac_core_create() orelse return error.CreateFailed;
    defer mac_core_destroy(core);
    try testing.expect(send(core, "{\"type\":\"configure\",\"provider\":\"mock\"}"));
    try testing.expect(send(core, "{\"type\":\"session.start\"}"));
    try drainUntilListening(core, gpa);
    try testing.expect(send(core, "{\"type\":\"user.final\",\"text\":\"run a command\"}"));

    const confirm = (try waitForType(core, gpa, "confirm", 2000)) orelse return error.Timeout;
    defer confirm.parsed.deinit();
    const confirm_id = confirm.root.get("id").?.string;
    try testing.expect(std.mem.startsWith(u8, confirm_id, "call_"));
    try testing.expect(!std.mem.eql(u8, "call_shell", confirm_id));
    try testing.expectEqualStrings("shell_run", confirm.root.get("name").?.string);
    try testing.expect(confirm.root.get("reason").?.string.len > 0);
    try testing.expectEqualStrings("ls -la", confirm.root.get("arguments").?.object.get("command").?.string);
    try testing.expectEqual(@as(usize, 1), script_calls);

    const decision = try std.fmt.allocPrint(gpa, "{{\"type\":\"permission.decision\",\"id\":\"{s}\",\"allow\":false}}", .{confirm.root.get("id").?.string});
    defer gpa.free(decision);
    try testing.expect(send(core, decision));

    var saw_say = false;
    var saw_done = false;
    var saw_listening = false;
    var guard: usize = 0;
    while (guard < 30 and !(saw_done and saw_listening)) : (guard += 1) {
        const ev = nextEvent(core, 2000) orelse break;
        defer freeEvent(ev);
        const pe = try parseEvent(gpa, ev);
        defer pe.parsed.deinit();
        if (std.mem.eql(u8, pe.typ, "say")) {
            try testing.expectEqualStrings("Okay.", pe.root.get("text").?.string);
            saw_say = true;
        } else if (std.mem.eql(u8, pe.typ, "turn.done")) {
            try testing.expectEqualStrings("ok", pe.root.get("status").?.string);
            saw_done = true;
        } else if (std.mem.eql(u8, pe.typ, "state")) {
            if (std.mem.eql(u8, pe.root.get("state").?.string, "listening")) saw_listening = true;
        }
    }
    try testing.expect(saw_say);
    try testing.expect(saw_done);
    try testing.expect(saw_listening);
    try testing.expect(script_last_tool_is_error);
    try testing.expect(std.mem.indexOf(u8, script_last_tool[0..script_last_tool_len], "declined_by_user") != null);
}

test "c abi confirm allow: shell_run runs after approval and result reaches model" {
    const gpa = testing.allocator;
    providers.test_hook = scriptedProvider;
    defer providers.test_hook = null;
    script_mode = .confirm_allow;
    script_calls = 0;
    script_last_tool_len = 0;
    script_last_tool_is_error = false;

    const core = mac_core_create() orelse return error.CreateFailed;
    defer mac_core_destroy(core);
    try testing.expect(send(core, "{\"type\":\"configure\",\"provider\":\"mock\"}"));
    try testing.expect(send(core, "{\"type\":\"session.start\"}"));
    try drainUntilListening(core, gpa);
    try testing.expect(send(core, "{\"type\":\"user.final\",\"text\":\"list files\"}"));

    const confirm = (try waitForType(core, gpa, "confirm", 2000)) orelse return error.Timeout;
    defer confirm.parsed.deinit();
    const decision = try std.fmt.allocPrint(gpa, "{{\"type\":\"permission.decision\",\"id\":\"{s}\",\"allow\":true}}", .{confirm.root.get("id").?.string});
    defer gpa.free(decision);
    try testing.expect(send(core, decision));

    const call = (try waitForType(core, gpa, "tool.call", 2000)) orelse return error.Timeout;
    defer call.parsed.deinit();
    try testing.expectEqualStrings("shell_run", call.root.get("name").?.string);
    const result = try std.fmt.allocPrint(gpa, "{{\"type\":\"tool.result\",\"id\":\"{s}\",\"ok\":true,\"output\":{{\"exit_code\":0,\"output\":\"file.txt\",\"timed_out\":false}}}}", .{call.root.get("id").?.string});
    defer gpa.free(result);
    try testing.expect(send(core, result));

    var saw_say = false;
    var saw_done = false;
    var guard: usize = 0;
    while (guard < 30 and !saw_done) : (guard += 1) {
        const ev = nextEvent(core, 2000) orelse break;
        defer freeEvent(ev);
        const pe = try parseEvent(gpa, ev);
        defer pe.parsed.deinit();
        if (std.mem.eql(u8, pe.typ, "say")) {
            try testing.expectEqualStrings("Ran.", pe.root.get("text").?.string);
            saw_say = true;
        } else if (std.mem.eql(u8, pe.typ, "turn.done")) {
            try testing.expectEqualStrings("ok", pe.root.get("status").?.string);
            saw_done = true;
        }
    }
    try testing.expect(saw_say);
    try testing.expect(saw_done);
    try testing.expect(!script_last_tool_is_error);
    try testing.expect(std.mem.indexOf(u8, script_last_tool[0..script_last_tool_len], "file.txt") != null);
}

test "c abi catastrophic shell command is denied without confirm" {
    const gpa = testing.allocator;
    providers.test_hook = scriptedProvider;
    defer providers.test_hook = null;
    script_mode = .catastrophic;
    script_calls = 0;
    script_last_tool_len = 0;
    script_last_tool_is_error = false;

    const core = mac_core_create() orelse return error.CreateFailed;
    defer mac_core_destroy(core);
    try testing.expect(send(core, "{\"type\":\"configure\",\"provider\":\"mock\"}"));
    try testing.expect(send(core, "{\"type\":\"session.start\"}"));
    try drainUntilListening(core, gpa);
    try testing.expect(send(core, "{\"type\":\"user.final\",\"text\":\"danger\"}"));

    var saw_confirm = false;
    var saw_call = false;
    var saw_say = false;
    var saw_done = false;
    var guard: usize = 0;
    while (guard < 30 and !saw_done) : (guard += 1) {
        const ev = nextEvent(core, 2000) orelse break;
        defer freeEvent(ev);
        const pe = try parseEvent(gpa, ev);
        defer pe.parsed.deinit();
        if (std.mem.eql(u8, pe.typ, "confirm")) saw_confirm = true;
        if (std.mem.eql(u8, pe.typ, "tool.call")) saw_call = true;
        if (std.mem.eql(u8, pe.typ, "say")) {
            try testing.expectEqualStrings("Blocked.", pe.root.get("text").?.string);
            saw_say = true;
        } else if (std.mem.eql(u8, pe.typ, "turn.done")) {
            try testing.expectEqualStrings("ok", pe.root.get("status").?.string);
            saw_done = true;
        }
    }
    try testing.expect(saw_say);
    try testing.expect(saw_done);
    try testing.expect(!saw_confirm);
    try testing.expect(!saw_call);
    try testing.expect(script_last_tool_is_error);
    try testing.expect(std.mem.indexOf(u8, script_last_tool[0..script_last_tool_len], "Denied") != null);
}

test "c abi repeated identical call is blocked then fails turn with max_steps" {
    const gpa = testing.allocator;
    providers.test_hook = scriptedProvider;
    defer providers.test_hook = null;
    script_mode = .repeat;
    script_calls = 0;
    script_last_tool_len = 0;

    const core = mac_core_create() orelse return error.CreateFailed;
    defer mac_core_destroy(core);
    try testing.expect(send(core, "{\"type\":\"configure\",\"provider\":\"mock\"}"));
    try testing.expect(send(core, "{\"type\":\"session.start\"}"));
    try drainUntilListening(core, gpa);
    try testing.expect(send(core, "{\"type\":\"user.final\",\"text\":\"read\"}"));

    const call = (try waitForType(core, gpa, "tool.call", 2000)) orelse return error.Timeout;
    defer call.parsed.deinit();
    try testing.expectEqualStrings("screen_read", call.root.get("name").?.string);
    const result = try std.fmt.allocPrint(gpa, "{{\"type\":\"tool.result\",\"id\":\"{s}\",\"ok\":true,\"output\":{{\"app\":\"Demo\",\"title\":\"Main\",\"elements\":[],\"text\":\"\"}}}}", .{call.root.get("id").?.string});
    defer gpa.free(result);
    try testing.expect(send(core, result));

    var extra_calls: usize = 0;
    var saw_notice = false;
    var saw_failed = false;
    var guard: usize = 0;
    while (guard < 30 and !saw_failed) : (guard += 1) {
        const ev = nextEvent(core, 2000) orelse break;
        defer freeEvent(ev);
        const pe = try parseEvent(gpa, ev);
        defer pe.parsed.deinit();
        if (std.mem.eql(u8, pe.typ, "tool.call")) extra_calls += 1;
        if (std.mem.eql(u8, pe.typ, "notice") and std.mem.eql(u8, pe.root.get("code").?.string, "max_steps")) saw_notice = true;
        if (std.mem.eql(u8, pe.typ, "turn.done")) {
            try testing.expectEqualStrings("failed", pe.root.get("status").?.string);
            saw_failed = true;
        }
    }
    try testing.expectEqual(@as(usize, 0), extra_calls);
    try testing.expect(saw_notice);
    try testing.expect(saw_failed);
    try testing.expect(script_last_tool_is_error);
    try testing.expect(std.mem.indexOf(u8, script_last_tool[0..script_last_tool_len], "repeated_call") != null);
}

test "c abi turn stops after 12 model calls with max_steps" {
    const gpa = testing.allocator;
    providers.test_hook = scriptedProvider;
    defer providers.test_hook = null;
    script_mode = .unique_tools;
    script_calls = 0;

    const core = mac_core_create() orelse return error.CreateFailed;
    defer mac_core_destroy(core);
    try testing.expect(send(core, "{\"type\":\"configure\",\"provider\":\"mock\"}"));
    try testing.expect(send(core, "{\"type\":\"session.start\"}"));
    try drainUntilListening(core, gpa);
    try testing.expect(send(core, "{\"type\":\"user.final\",\"text\":\"loop\"}"));

    var tool_calls: usize = 0;
    var saw_notice = false;
    var saw_failed = false;
    var guard: usize = 0;
    while (guard < 200 and !saw_failed) : (guard += 1) {
        const ev = nextEvent(core, 2000) orelse break;
        defer freeEvent(ev);
        const pe = try parseEvent(gpa, ev);
        defer pe.parsed.deinit();
        if (std.mem.eql(u8, pe.typ, "tool.call")) {
            tool_calls += 1;
            const result = try std.fmt.allocPrint(gpa, "{{\"type\":\"tool.result\",\"id\":\"{s}\",\"ok\":true,\"output\":{{\"changed\":true}}}}", .{pe.root.get("id").?.string});
            defer gpa.free(result);
            try testing.expect(send(core, result));
        } else if (std.mem.eql(u8, pe.typ, "notice") and std.mem.eql(u8, pe.root.get("code").?.string, "max_steps")) {
            saw_notice = true;
        } else if (std.mem.eql(u8, pe.typ, "turn.done")) {
            try testing.expectEqualStrings("failed", pe.root.get("status").?.string);
            saw_failed = true;
        }
    }
    try testing.expectEqual(@as(usize, 12), tool_calls);
    try testing.expect(saw_notice);
    try testing.expect(saw_failed);
}
