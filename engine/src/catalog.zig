//! Tool catalog sent to providers (and implemented by the app). The schemas
//! are plain JSON Schema objects; providers wrap them in their own function
//! calling format.

const std = @import("std");
const json = @import("json.zig");
const Allocator = std.mem.Allocator;

pub const Tool = struct {
    name: []const u8,
    label: []const u8,
    description: []const u8,
    schema: []const u8,
};

pub const tools = [_]Tool{
    .{
        .name = "screen_read",
        .label = "Read the screen",
        .description = "Read the focused window's Accessibility elements (as #N references) and visible text. Read the screen before acting.",
        .schema = "{\"type\":\"object\",\"properties\":{\"app\":{\"type\":\"string\",\"description\":\"App to read; defaults to the frontmost app.\"},\"title\":{\"type\":\"string\",\"description\":\"Only read a window whose title contains this text.\"}}}",
    },
    .{
        .name = "screen_shot",
        .label = "Look at the screen",
        .description = "Capture a screenshot as an image for you to inspect. Pixels are screen points times scale. Use to verify visual or terminal state.",
        .schema = "{\"type\":\"object\",\"properties\":{\"region\":{\"type\":\"object\",\"description\":\"Optional screen-point region to capture.\",\"properties\":{\"x\":{\"type\":\"number\"},\"y\":{\"type\":\"number\"},\"w\":{\"type\":\"number\"},\"h\":{\"type\":\"number\"}},\"required\":[\"x\",\"y\",\"w\",\"h\"]}}}",
    },
    .{
        .name = "app_open",
        .label = "Open app",
        .description = "Open an app or bring it to the front.",
        .schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\",\"description\":\"App name.\"}},\"required\":[\"name\"]}",
    },
    .{
        .name = "open_url",
        .label = "Open link",
        .description = "Open a URL in the default handler.",
        .schema = "{\"type\":\"object\",\"properties\":{\"url\":{\"type\":\"string\",\"description\":\"URL to open.\"}},\"required\":[\"url\"]}",
    },
    .{
        .name = "window_list",
        .label = "List windows",
        .description = "List open windows with their app, title, position, size and frontmost state.",
        .schema = "{\"type\":\"object\",\"properties\":{}}",
    },
    .{
        .name = "window_focus",
        .label = "Focus window",
        .description = "Bring a matching window to the front.",
        .schema = "{\"type\":\"object\",\"properties\":{\"app\":{\"type\":\"string\",\"description\":\"App name.\"},\"title\":{\"type\":\"string\",\"description\":\"Window title substring.\"}}}",
    },
    .{
        .name = "window_arrange",
        .label = "Arrange window",
        .description = "Move or resize a window to a screen position.",
        .schema = "{\"type\":\"object\",\"properties\":{\"position\":{\"type\":\"string\",\"enum\":[\"left\",\"right\",\"top\",\"bottom\",\"maximize\",\"minimize\",\"center\",\"fullscreen\"],\"description\":\"Target position.\"},\"app\":{\"type\":\"string\"},\"title\":{\"type\":\"string\"}},\"required\":[\"position\"]}",
    },
    .{
        .name = "ui_click",
        .label = "Click",
        .description = "Click a labeled element by #N target from the most recent screen_read.",
        .schema = "{\"type\":\"object\",\"properties\":{\"target\":{\"type\":\"string\",\"description\":\"Labeled element reference such as #3 from the last screen_read.\"}},\"required\":[\"target\"]}",
    },
    .{
        .name = "ui_press",
        .label = "Press",
        .description = "Press an element by #N target.",
        .schema = "{\"type\":\"object\",\"properties\":{\"target\":{\"type\":\"string\",\"description\":\"Element reference such as #3 from the last screen_read.\"}},\"required\":[\"target\"]}",
    },
    .{
        .name = "ui_type",
        .label = "Type",
        .description = "Type text with the keyboard, optionally into a #N target first and optionally pressing Return.",
        .schema = "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\",\"description\":\"Text to type.\"},\"target\":{\"type\":\"string\",\"description\":\"Optional #N element to focus first.\"},\"replace\":{\"type\":\"boolean\",\"description\":\"Replace existing field contents.\"},\"enter\":{\"type\":\"boolean\",\"description\":\"Press Return after typing.\"}},\"required\":[\"text\"]}",
    },
    .{
        .name = "ui_keys",
        .label = "Press keys",
        .description = "Send a key chord such as cmd+s, return, escape, up or down. Use for terminal and TUI surfaces, which ignore clicks.",
        .schema = "{\"type\":\"object\",\"properties\":{\"keys\":{\"type\":\"string\",\"description\":\"Key or chord, for example cmd+s.\"}},\"required\":[\"keys\"]}",
    },
    .{
        .name = "ui_focus",
        .label = "Focus element",
        .description = "Give keyboard focus to an element by #N target.",
        .schema = "{\"type\":\"object\",\"properties\":{\"target\":{\"type\":\"string\",\"description\":\"Element reference such as #3.\"}},\"required\":[\"target\"]}",
    },
    .{
        .name = "ui_set_value",
        .label = "Set value",
        .description = "Set the value of a text field or control by #N target.",
        .schema = "{\"type\":\"object\",\"properties\":{\"target\":{\"type\":\"string\",\"description\":\"Element reference such as #3.\"},\"value\":{\"type\":\"string\",\"description\":\"New value.\"}},\"required\":[\"target\",\"value\"]}",
    },
    .{
        .name = "ui_scroll",
        .label = "Scroll",
        .description = "Scroll up, down, left or right.",
        .schema = "{\"type\":\"object\",\"properties\":{\"direction\":{\"type\":\"string\",\"enum\":[\"up\",\"down\",\"left\",\"right\"],\"description\":\"Scroll direction.\"},\"amount\":{\"type\":\"number\",\"description\":\"Optional amount.\"}},\"required\":[\"direction\"]}",
    },
    .{
        .name = "ui_move",
        .label = "Move pointer",
        .description = "Move the pointer to a global screen point.",
        .schema = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\"},\"y\":{\"type\":\"number\"}},\"required\":[\"x\",\"y\"]}",
    },
    .{
        .name = "wait",
        .label = "Wait",
        .description = "Wait for a while, optionally until expected text appears on screen.",
        .schema = "{\"type\":\"object\",\"properties\":{\"ms\":{\"type\":\"number\",\"description\":\"How long to wait in milliseconds.\"},\"expect_text\":{\"type\":\"string\",\"description\":\"Optional text to wait for.\"},\"timeout_ms\":{\"type\":\"number\",\"description\":\"Maximum wait when expect_text is given.\"}},\"required\":[\"ms\"]}",
    },
    .{
        .name = "cursor_point",
        .label = "Point",
        .description = "Move the visible overlay cursor to a global screen point, with an optional label.",
        .schema = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\"},\"y\":{\"type\":\"number\"},\"label\":{\"type\":\"string\"}},\"required\":[\"x\",\"y\"]}",
    },
    .{
        .name = "draw_text",
        .label = "Draw text",
        .description = "Draw a short annotation on the overlay at an optional screen point.",
        .schema = "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"},\"x\":{\"type\":\"number\"},\"y\":{\"type\":\"number\"}},\"required\":[\"text\"]}",
    },
    .{
        .name = "draw_mark",
        .label = "Mark",
        .description = "Draw a mark on the overlay around a #N target or at a screen point.",
        .schema = "{\"type\":\"object\",\"properties\":{\"shape\":{\"type\":\"string\",\"enum\":[\"circle\",\"box\",\"arrow\",\"highlight\",\"underline\"],\"description\":\"Mark shape.\"},\"target\":{\"type\":\"string\",\"description\":\"Optional element reference such as #3.\"},\"x\":{\"type\":\"number\"},\"y\":{\"type\":\"number\"},\"label\":{\"type\":\"string\"}},\"required\":[\"shape\"]}",
    },
    .{
        .name = "clipboard_get",
        .label = "Read clipboard",
        .description = "Read the clipboard text.",
        .schema = "{\"type\":\"object\",\"properties\":{}}",
    },
    .{
        .name = "clipboard_set",
        .label = "Copy to clipboard",
        .description = "Put text on the clipboard.",
        .schema = "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}},\"required\":[\"text\"]}",
    },
    .{
        .name = "shell_run",
        .label = "Run command",
        .description = "Run a shell command and return its exit code and output. Always asks the user first.",
        .schema = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\",\"description\":\"Shell command to run.\"},\"timeout_ms\":{\"type\":\"number\",\"description\":\"Optional timeout in milliseconds.\"}},\"required\":[\"command\"]}",
    },
    .{
        .name = "screen_recall",
        .label = "Recall screen memory",
        .description = "Search recent local screen memory for text the user saw earlier. Returns bounded matching excerpts.",
        .schema = "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\",\"description\":\"Text or phrase to look for in recent screen memory.\"}},\"required\":[\"query\"]}",
    },
    .{
        .name = "screen_zoom",
        .label = "Zoom screen region",
        .description = "Capture and enlarge a screen region as a JPEG image. Pixels are screen points times scale times zoom. Use to read small text or verify detail.",
        .schema = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"description\":\"Region left in global screen points.\"},\"y\":{\"type\":\"number\",\"description\":\"Region top in global screen points.\"},\"w\":{\"type\":\"number\",\"description\":\"Region width in screen points.\"},\"h\":{\"type\":\"number\",\"description\":\"Region height in screen points.\"},\"zoom\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":4,\"description\":\"Zoom factor from 1 to 4; defaults to 2.\"}},\"required\":[\"x\",\"y\",\"w\",\"h\"]}",
    },
    .{
        .name = "context_digest",
        .label = "Context digest",
        .description = "Get a short structural summary of the frontmost app, window, focused element and open browser tabs.",
        .schema = "{\"type\":\"object\",\"properties\":{}}",
    },
    .{
        .name = "browser_snapshot",
        .label = "Read browser page",
        .description = "Read the active browser tab through the browser bridge extension. Returns formatted text, URL, title, tab/document/snapshot identity and numbered element refs. Take a fresh snapshot before each browser action.",
        .schema = "{\"type\":\"object\",\"properties\":{}}",
    },
    .{
        .name = "browser_click",
        .label = "Click browser element",
        .description = "Click an element by ref from the most recent browser_snapshot. The ref is bound to that snapshot; take a fresh snapshot after any browser action.",
        .schema = "{\"type\":\"object\",\"properties\":{\"ref\":{\"type\":\"integer\",\"description\":\"Element ref from the latest browser_snapshot.\"}},\"required\":[\"ref\"]}",
    },
    .{
        .name = "browser_focus",
        .label = "Focus browser element",
        .description = "Focus an element by ref from the most recent browser_snapshot. Take a fresh snapshot after the action.",
        .schema = "{\"type\":\"object\",\"properties\":{\"ref\":{\"type\":\"integer\",\"description\":\"Element ref from the latest browser_snapshot.\"}},\"required\":[\"ref\"]}",
    },
    .{
        .name = "browser_type",
        .label = "Type in browser",
        .description = "Type text into the focused editable element or a browser element ref from the most recent snapshot. Protected fields are refused.",
        .schema = "{\"type\":\"object\",\"properties\":{\"ref\":{\"type\":\"integer\",\"description\":\"Optional element ref to focus first.\"},\"text\":{\"type\":\"string\",\"description\":\"Text to type.\"},\"replace\":{\"type\":\"boolean\",\"description\":\"Replace existing text instead of inserting at the caret.\"}},\"required\":[\"text\"]}",
    },
    .{
        .name = "browser_select",
        .label = "Select browser option",
        .description = "Choose an option in a browser select element by ref from the most recent browser_snapshot.",
        .schema = "{\"type\":\"object\",\"properties\":{\"ref\":{\"type\":\"integer\",\"description\":\"Element ref from the latest browser_snapshot.\"},\"option\":{\"type\":\"string\",\"description\":\"Option value or label to select.\"}},\"required\":[\"ref\",\"option\"]}",
    },
    .{
        .name = "browser_scroll",
        .label = "Scroll browser page",
        .description = "Scroll the active browser page by a pixel delta through the browser bridge extension. Requires a fresh snapshot; take another snapshot before the next action.",
        .schema = "{\"type\":\"object\",\"properties\":{\"dx\":{\"type\":\"number\",\"description\":\"Horizontal scroll delta in pixels.\"},\"dy\":{\"type\":\"number\",\"description\":\"Vertical scroll delta in pixels; defaults to 400.\"}}}",
    },
    .{
        .name = "browser_wait",
        .label = "Wait for browser page",
        .description = "Wait for the active browser page to show text, lose text, change URL or settle. Returns satisfied, timed_out, page_changed or cancelled; take a fresh snapshot after a timeout or page change.",
        .schema = "{\"type\":\"object\",\"properties\":{\"timeout_ms\":{\"type\":\"number\",\"description\":\"Maximum wait in milliseconds from 1 to 10000; defaults to 5000.\"},\"expect_text\":{\"type\":\"string\",\"description\":\"Text that should appear, matched case-insensitively.\"},\"gone_text\":{\"type\":\"string\",\"description\":\"Text that should disappear, matched case-insensitively.\"},\"expect_url_contains\":{\"type\":\"string\",\"description\":\"URL substring to wait for.\"},\"stable_ms\":{\"type\":\"number\",\"description\":\"Require the condition or page text to stay unchanged for this many milliseconds.\"}}}",
    },
    .{
        .name = "browser_status",
        .label = "Check browser bridge status",
        .description = "Report separately whether the native host manifest is installed, the host is reachable, the extension is connected and the active page accepts commands.",
        .schema = "{\"type\":\"object\",\"properties\":{}}",
    },
    .{
        .name = "browser_tabs",
        .label = "List browser tabs",
        .description = "List browser tabs discovered through Accessibility with their app, window, title and selected state.",
        .schema = "{\"type\":\"object\",\"properties\":{}}",
    },
    .{
        .name = "browser_tab_select",
        .label = "Select browser tab",
        .description = "Select a browser tab by title substring, optionally limited to an app. Prefer an existing matching tab over opening a new one; refreshes the page identity after selecting.",
        .schema = "{\"type\":\"object\",\"properties\":{\"app\":{\"type\":\"string\",\"description\":\"Optional browser app name.\"},\"title\":{\"type\":\"string\",\"description\":\"Tab title substring.\"}},\"required\":[\"title\"]}",
    },
    .{
        .name = "skills_list",
        .label = "List skills",
        .description = "List saved skills (recorded routines) with their steps and arguments so you can replay or adapt them.",
        .schema = "{\"type\":\"object\",\"properties\":{}}",
    },
    .{
        .name = "mcp_call",
        .label = "Call MCP tool",
        .description = "Call a tool on a user-configured MCP server. Always asks the user first.",
        .schema = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\",\"description\":\"Configured MCP server name.\"},\"tool\":{\"type\":\"string\",\"description\":\"Tool name advertised by that server.\"},\"arguments\":{\"type\":\"object\",\"description\":\"Arguments object for the MCP tool.\"}},\"required\":[\"server\",\"tool\"]}",
    },
};

pub fn find(name: []const u8) ?*const Tool {
    for (&tools) |*tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool;
    }
    return null;
}

pub fn labelFor(name: []const u8) []const u8 {
    if (find(name)) |tool| return tool.label;
    return "Working";
}

/// OpenAI-compatible `tools` array.
pub fn openaiToolsJson(gpa: Allocator) ![]u8 {
    var b = json.Builder.init(gpa);
    errdefer b.deinit();
    try b.byte('[');
    for (tools, 0..) |tool, i| {
        if (i != 0) try b.byte(',');
        try b.add("{\"type\":\"function\",\"function\":{");
        try b.fieldStr("name", tool.name);
        try b.byte(',');
        try b.fieldStr("description", tool.description);
        try b.byte(',');
        try b.fieldRaw("parameters", tool.schema);
        try b.add("}}");
    }
    try b.byte(']');
    return b.finish();
}

/// Anthropic Messages API `tools` array.
pub fn anthropicToolsJson(gpa: Allocator) ![]u8 {
    var b = json.Builder.init(gpa);
    errdefer b.deinit();
    try b.byte('[');
    for (tools, 0..) |tool, i| {
        if (i != 0) try b.byte(',');
        try b.byte('{');
        try b.fieldStr("name", tool.name);
        try b.byte(',');
        try b.fieldStr("description", tool.description);
        try b.byte(',');
        try b.fieldRaw("input_schema", tool.schema);
        try b.byte('}');
    }
    try b.byte(']');
    return b.finish();
}

fn countToolsJson(gpa: Allocator, bytes: []const u8) !usize {
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bytes, .{});
    defer parsed.deinit();
    return switch (parsed.value) {
        .array => |a| a.items.len,
        else => error.NotArray,
    };
}

test "catalog contains every protocol tool with a valid schema" {
    try std.testing.expectEqual(@as(usize, 37), tools.len);
    for (tools) |tool| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, tool.schema, .{});
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => return error.SchemaNotObject,
        };
        const typ = obj.get("type") orelse return error.MissingType;
        try std.testing.expect(typ == .string and std.mem.eql(u8, typ.string, "object"));
        try std.testing.expect(obj.get("properties") != null);
    }
    for ([_][]const u8{
        "screen_read",    "screen_shot",      "app_open",       "open_url",      "window_list",        "window_focus",
        "window_arrange", "ui_click",         "ui_press",       "ui_type",       "ui_keys",            "ui_focus",
        "ui_set_value",   "ui_scroll",        "ui_move",        "wait",          "cursor_point",       "draw_text",
        "draw_mark",      "clipboard_get",    "clipboard_set",  "shell_run",     "screen_recall",      "screen_zoom",
        "context_digest", "browser_snapshot", "browser_click",  "browser_focus", "browser_type",       "browser_select",
        "browser_scroll", "browser_wait",     "browser_status", "browser_tabs",  "browser_tab_select", "skills_list",
        "mcp_call",
    }) |name| {
        try std.testing.expect(find(name) != null);
    }
    try std.testing.expect(find("nope") == null);
}

test "catalog exports openai and anthropic tool arrays" {
    const gpa = std.testing.allocator;
    const openai = try openaiToolsJson(gpa);
    defer gpa.free(openai);
    try std.testing.expectEqual(@as(usize, tools.len), try countToolsJson(gpa, openai));
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, openai, .{});
    defer parsed.deinit();
    const first = parsed.value.array.items[0].object;
    try std.testing.expectEqualStrings("function", first.get("type").?.string);
    try std.testing.expectEqualStrings("screen_read", first.get("function").?.object.get("name").?.string);

    const anthropic = try anthropicToolsJson(gpa);
    defer gpa.free(anthropic);
    try std.testing.expectEqual(@as(usize, tools.len), try countToolsJson(gpa, anthropic));
    const aparsed = try std.json.parseFromSlice(std.json.Value, gpa, anthropic, .{});
    defer aparsed.deinit();
    const afirst = aparsed.value.array.items[0].object;
    try std.testing.expectEqualStrings("screen_read", afirst.get("name").?.string);
    try std.testing.expect(afirst.get("input_schema") != null);
}
