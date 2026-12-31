//! Pure local command resolver. Handles only unambiguous, fully consumed
//! commands; anything mixed, unknown or ambiguous is left to the model or a
//! clarification question. No provider call, no I/O, no hardcoded app names.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("json.zig");

pub const Control = struct {
    id: i64,
    role: []const u8 = "",
    title: []const u8,
    value: []const u8 = "",
    x: f64 = 0,
    y: f64 = 0,
    w: f64 = 0,
    h: f64 = 0,
};

pub const ScrollTarget = struct {
    direction: []const u8,
    amount: ?f64 = null,
};

pub const Input = struct {
    text: []const u8,
    apps: []const []const u8 = &.{},
    controls: []const Control = &.{},
    recent_scroll: ?ScrollTarget = null,
    early_opened: []const []const u8 = &.{},
};

pub const Action = struct {
    tool: []const u8,
    args_json: []const u8,
};

pub const Plan = struct {
    actions: []const Action,
    reply: []const u8,
};

pub const Result = union(enum) {
    plan: Plan,
    clarification: []const u8,
    needs_model,
    none,
};

fn isSpace(c: u8) bool {
    return std.ascii.isWhitespace(c);
}

fn isTrimPunct(c: u8) bool {
    return c == '.' or c == '!' or c == '?' or c == ',' or c == ';' or c == ':' or c == '"' or c == '\'';
}

fn trimAll(text: []const u8) []const u8 {
    var slice = std.mem.trim(u8, text, " \t\r\n");
    while (slice.len > 0 and isTrimPunct(slice[slice.len - 1])) {
        slice = std.mem.trimEnd(u8, slice[0 .. slice.len - 1], " \t\r\n");
    }
    while (slice.len > 0 and isTrimPunct(slice[0])) {
        slice = std.mem.trimStart(u8, slice[1..], " \t\r\n");
    }
    return slice;
}

/// Lowercases ASCII, collapses whitespace and trims punctuation.
fn normalize(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const trimmed = trimAll(text);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    var pending_space = false;
    for (trimmed) |c| {
        if (isSpace(c)) {
            if (out.items.len > 0) pending_space = true;
            continue;
        }
        if (pending_space) {
            try out.append(arena, ' ');
            pending_space = false;
        }
        if (c == '\'' or c == '"' or c == ',') continue;
        try out.append(arena, std.ascii.toLower(c));
    }
    while (out.items.len > 0 and isTrimPunct(out.items[out.items.len - 1])) _ = out.pop();
    return out.toOwnedSlice(arena);
}

fn splitWords(arena: Allocator, normalized: []const u8) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(arena);
    var it = std.mem.tokenizeScalar(u8, normalized, ' ');
    while (it.next()) |word| try list.append(arena, word);
    return list.toOwnedSlice(arena);
}

/// Removes polite lead-ins so "please open Notes" resolves like "open Notes".
fn stripPolite(normalized: []const u8) []const u8 {
    var s = std.mem.trim(u8, normalized, " ");
    const leads = [_][]const u8{ "please ", "hey ", "ok ", "okay ", "kindly " };
    var changed = true;
    while (changed) {
        changed = false;
        for (leads) |lead| {
            if (std.mem.startsWith(u8, s, lead)) {
                s = std.mem.trim(u8, s[lead.len..], " ");
                changed = true;
            }
        }
        const polite_leads = [_][]const u8{ "can you ", "could you ", "would you ", "will you " };
        for (polite_leads) |lead| {
            if (std.mem.startsWith(u8, s, lead)) {
                s = std.mem.trim(u8, s[lead.len..], " ");
                changed = true;
            }
        }
    }
    return s;
}

fn clipUtf8(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var n = max_bytes;
    while (n > 0 and (text[n] & 0xc0) == 0x80) n -= 1;
    return text[0..n];
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn inList(w: []const u8, list: []const []const u8) bool {
    for (list) |item| {
        if (eqlIgnoreCase(w, item)) return true;
    }
    return false;
}

fn wasEarlyOpened(input: Input, app: []const u8) bool {
    for (input.early_opened) |name| {
        if (eqlIgnoreCase(name, app)) return true;
    }
    return false;
}

const AppMatch = union(enum) {
    found: []const u8,
    ambiguous: []const []const u8,
    none,
};

fn matchApp(arena: Allocator, apps: []const []const u8, query: []const u8) Allocator.Error!AppMatch {
    if (query.len == 0) return .none;
    var exact: std.ArrayList([]const u8) = .empty;
    for (apps) |app| {
        const trimmed = std.mem.trim(u8, app, " \t\r\n");
        if (trimmed.len == 0) continue;
        if (eqlIgnoreCase(trimmed, query)) {
            try appendUnique(arena, &exact, trimmed, true);
        }
    }
    if (exact.items.len == 1) return .{ .found = exact.items[0] };
    if (exact.items.len > 1) return .{ .ambiguous = try exact.toOwnedSlice(arena) };

    if (query.len < 2) return .none;
    var prefix: std.ArrayList([]const u8) = .empty;
    for (apps) |app| {
        const trimmed = std.mem.trim(u8, app, " \t\r\n");
        if (trimmed.len < query.len) continue;
        if (std.ascii.eqlIgnoreCase(trimmed[0..query.len], query)) {
            try appendUnique(arena, &prefix, trimmed, false);
        }
    }
    if (prefix.items.len == 1) return .{ .found = prefix.items[0] };
    if (prefix.items.len > 1) return .{ .ambiguous = try prefix.toOwnedSlice(arena) };
    return .none;
}

fn appendUnique(arena: Allocator, list: *std.ArrayList([]const u8), value: []const u8, ignore_case: bool) Allocator.Error!void {
    for (list.items) |existing| {
        if (ignore_case and eqlIgnoreCase(existing, value)) return;
        if (!ignore_case and std.mem.eql(u8, existing, value)) return;
    }
    try list.append(arena, value);
}

fn ambiguityQuestion(arena: Allocator, kind: []const u8, names: []const []const u8) Allocator.Error![]const u8 {
    if (names.len == 0) return std.fmt.allocPrint(arena, "Which {s} did you mean?", .{kind});
    if (names.len == 1) return std.fmt.allocPrint(arena, "Did you mean {s}?", .{clipUtf8(names[0], 60)});
    return std.fmt.allocPrint(arena, "Which {s} did you mean: {s} or {s}?", .{
        kind,
        clipUtf8(names[0], 60),
        clipUtf8(names[1], 60),
    });
}

fn makeOpenArgs(arena: Allocator, app: []const u8) Allocator.Error![]const u8 {
    var b = json.Builder.init(arena);
    try b.byte('{');
    try b.fieldStr("name", app);
    try b.byte('}');
    return b.finish();
}

fn makeFocusArgs(arena: Allocator, app: []const u8) Allocator.Error![]const u8 {
    var b = json.Builder.init(arena);
    try b.byte('{');
    try b.fieldStr("app", app);
    try b.byte('}');
    return b.finish();
}

fn makeKeysArgs(arena: Allocator, keys: []const u8) Allocator.Error![]const u8 {
    var b = json.Builder.init(arena);
    try b.byte('{');
    try b.fieldStr("keys", keys);
    try b.byte('}');
    return b.finish();
}

fn makePressArgs(arena: Allocator, id: i64) Allocator.Error![]const u8 {
    var b = json.Builder.init(arena);
    try b.byte('{');
    try b.fieldStr("target", try std.fmt.allocPrint(arena, "#{d}", .{id}));
    try b.byte('}');
    return b.finish();
}

fn appendNumberField(b: *json.Builder, arena: Allocator, key: []const u8, value: f64) Allocator.Error!void {
    if (value == @trunc(value) and value >= -1_000_000 and value <= 1_000_000) {
        try b.fieldInt(key, @as(i64, @intFromFloat(value)));
    } else {
        try b.fieldStr(key, try std.fmt.allocPrint(arena, "{d}", .{value}));
    }
}

fn makeScrollArgs(arena: Allocator, direction: []const u8, amount: ?f64) Allocator.Error![]const u8 {
    var b = json.Builder.init(arena);
    try b.byte('{');
    try b.fieldStr("direction", direction);
    if (amount) |a| {
        try b.byte(',');
        try appendNumberField(&b, arena, "amount", a);
    }
    try b.byte('}');
    return b.finish();
}

fn makePointArgs(arena: Allocator, x: f64, y: f64, label: []const u8) Allocator.Error![]const u8 {
    var b = json.Builder.init(arena);
    try b.byte('{');
    try appendNumberField(&b, arena, "x", x);
    try b.byte(',');
    try appendNumberField(&b, arena, "y", y);
    try b.byte(',');
    try b.fieldStr("label", clipUtf8(label, 120));
    try b.byte('}');
    return b.finish();
}

fn parsePositiveNumber(text: []const u8) ?f64 {
    const value = std.fmt.parseFloat(f64, text) catch return null;
    if (!(value > 0) or value > 100000) return null;
    return value;
}

fn stripLabelLead(query: []const u8) []const u8 {
    var q = std.mem.trim(u8, query, " ");
    const leads = [_][]const u8{ "the ", "this ", "that ", "a ", "an ", "my " };
    var changed = true;
    while (changed) {
        changed = false;
        for (leads) |lead| {
            if (std.mem.startsWith(u8, q, lead)) {
                q = std.mem.trim(u8, q[lead.len..], " ");
                changed = true;
            }
        }
    }
    return q;
}

fn stripControlSuffix(query: []const u8) []const u8 {
    var q = std.mem.trim(u8, query, " ");
    const suffixes = [_][]const u8{
        " text field", " search field", " menu item", " checkbox", " button",
        " control",    " field",        " switch",    " toggle",   " option",
        " link",       " tab",          " icon",      " box",      " item",
        " entry",      " input",
    };
    var changed = true;
    while (changed) {
        changed = false;
        for (suffixes) |suffix| {
            if (q.len > suffix.len and std.mem.endsWith(u8, q, suffix)) {
                q = std.mem.trim(u8, q[0 .. q.len - suffix.len], " ");
                changed = true;
            }
        }
    }
    return q;
}

fn titleIs(query: []const u8, title: []const u8) bool {
    const t = trimAll(title);
    if (t.len != query.len) return false;
    return std.ascii.eqlIgnoreCase(t, query);
}

fn titleStartsWith(query: []const u8, title: []const u8) bool {
    const t = trimAll(title);
    if (t.len < query.len or query.len == 0) return false;
    return std.ascii.eqlIgnoreCase(t[0..query.len], query);
}

fn titleContains(query: []const u8, title: []const u8) bool {
    if (query.len < 2) return false;
    const t = trimAll(title);
    if (t.len < query.len) return false;
    var i: usize = 0;
    while (i + query.len <= t.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(t[i .. i + query.len], query)) return true;
    }
    return false;
}

const ControlMatch = union(enum) {
    found: Control,
    ambiguous: []const []const u8,
    none,
};

fn matchControl(arena: Allocator, controls: []const Control, raw_query: []const u8, allow_fuzzy: bool) Allocator.Error!ControlMatch {
    const query = stripControlSuffix(stripLabelLead(raw_query));
    if (query.len == 0) return .none;
    var exact: std.ArrayList([]const u8) = .empty;
    var found: ?Control = null;
    for (controls) |control| {
        if (control.title.len == 0) continue;
        if (titleIs(query, control.title)) {
            try exact.append(arena, trimAll(control.title));
            if (found == null) found = control;
        }
    }
    if (exact.items.len == 1) return .{ .found = found.? };
    if (exact.items.len > 1) return .{ .ambiguous = try exact.toOwnedSlice(arena) };
    if (!allow_fuzzy) return .none;
    var fuzzy: std.ArrayList([]const u8) = .empty;
    var fuzzy_found: ?Control = null;
    for (controls) |control| {
        if (control.title.len == 0) continue;
        if (titleStartsWith(query, control.title) or titleContains(query, control.title)) {
            try appendUnique(arena, &fuzzy, trimAll(control.title), true);
            if (fuzzy_found == null) fuzzy_found = control;
        }
    }
    if (fuzzy.items.len == 1) return .{ .found = fuzzy_found.? };
    if (fuzzy.items.len > 1) return .{ .ambiguous = try fuzzy.toOwnedSlice(arena) };
    return .none;
}

fn controlPoint(control: Control) struct { x: f64, y: f64 } {
    if (control.w > 0 and control.h > 0) {
        return .{ .x = control.x + control.w / 2, .y = control.y + control.h / 2 };
    }
    return .{ .x = control.x, .y = control.y };
}

/// Resolves one user request. All returned strings live in `arena`.
pub fn resolve(arena: Allocator, input: Input) Allocator.Error!Result {
    const normalized_full = try normalize(arena, input.text);
    if (normalized_full.len == 0) return .none;
    const normalized = stripPolite(normalized_full);
    if (normalized.len == 0) return .none;
    const words = try splitWords(arena, normalized);

    if (try tryScroll(arena, input, words)) |result| return result;
    if (try tryPoint(arena, input, normalized)) |result| return result;
    if (try tryNavigation(arena, normalized)) |result| return result;
    if (try tryOpen(arena, input, normalized)) |result| return result;
    if (try tryFocus(arena, input, normalized)) |result| return result;
    if (try tryControl(arena, input, normalized)) |result| return result;
    return .needs_model;
}

fn prefixRemainder(normalized: []const u8, prefix: []const u8) ?[]const u8 {
    if (normalized.len <= prefix.len) return null;
    if (!std.mem.startsWith(u8, normalized, prefix)) return null;
    return std.mem.trim(u8, normalized[prefix.len..], " ");
}

fn makePlan(arena: Allocator, actions: []const Action, reply: []const u8) Allocator.Error!Result {
    _ = arena;
    return .{ .plan = .{ .actions = actions, .reply = reply } };
}

fn tryOpen(arena: Allocator, input: Input, normalized: []const u8) Allocator.Error!?Result {
    const prefixes = [_][]const u8{ "open ", "launch ", "start ", "switch to ", "go to ", "bring up ", "bring " };
    for (prefixes) |prefix| {
        const rest = prefixRemainder(normalized, prefix) orelse continue;
        if (rest.len == 0) continue;
        const query = stripLabelLead(rest);
        if (query.len == 0) continue;
        switch (try matchApp(arena, input.apps, query)) {
            .found => |app| {
                if (wasEarlyOpened(input, app)) {
                    const reply = try std.fmt.allocPrint(arena, "Opened {s}.", .{clipUtf8(app, 80)});
                    const empty = try arena.alloc(Action, 0);
                    return try makePlan(arena, empty, reply);
                }
                const actions = try arena.alloc(Action, 1);
                actions[0] = .{ .tool = "app_open", .args_json = try makeOpenArgs(arena, app) };
                return try makePlan(arena, actions, try std.fmt.allocPrint(arena, "Opened {s}.", .{clipUtf8(app, 80)}));
            },
            .ambiguous => |names| return .{ .clarification = try ambiguityQuestion(arena, "app", names) },
            .none => continue,
        }
    }
    return null;
}

fn tryFocus(arena: Allocator, input: Input, normalized: []const u8) Allocator.Error!?Result {
    const prefixes = [_][]const u8{ "focus on ", "focus " };
    for (prefixes) |prefix| {
        const rest = prefixRemainder(normalized, prefix) orelse continue;
        const query = stripLabelLead(rest);
        if (query.len == 0 or std.mem.eql(u8, query, "window") or std.mem.eql(u8, query, "the window")) continue;
        switch (try matchApp(arena, input.apps, query)) {
            .found => |app| {
                const actions = try arena.alloc(Action, 1);
                actions[0] = .{ .tool = "window_focus", .args_json = try makeFocusArgs(arena, app) };
                return try makePlan(arena, actions, try std.fmt.allocPrint(arena, "Focused {s}.", .{clipUtf8(app, 80)}));
            },
            .ambiguous => |names| return .{ .clarification = try ambiguityQuestion(arena, "window", names) },
            .none => continue,
        }
    }
    return null;
}

fn tryPoint(arena: Allocator, input: Input, normalized: []const u8) Allocator.Error!?Result {
    const prefixes = [_][]const u8{
        "point out ", "point to ",  "point at ", "point ", "show me ",
        "where is ",  "highlight ", "indicate ", "mark ",
    };
    for (prefixes) |prefix| {
        const rest = prefixRemainder(normalized, prefix) orelse continue;
        if (rest.len == 0) continue;
        switch (try matchControl(arena, input.controls, rest, true)) {
            .found => |control| {
                const point = controlPoint(control);
                const actions = try arena.alloc(Action, 1);
                actions[0] = .{ .tool = "cursor_point", .args_json = try makePointArgs(arena, point.x, point.y, control.title) };
                return try makePlan(arena, actions, try std.fmt.allocPrint(arena, "Pointed to {s}.", .{clipUtf8(trimAll(control.title), 80)}));
            },
            .ambiguous => |names| return .{ .clarification = try ambiguityQuestion(arena, "control", names) },
            .none => continue,
        }
    }
    return null;
}

fn tryNavigation(arena: Allocator, normalized: []const u8) Allocator.Error!?Result {
    const Entry = struct { phrase: []const u8, keys: []const u8, reply: []const u8 };
    const entries = [_]Entry{
        .{ .phrase = "go back", .keys = "cmd+[", .reply = "Went back." },
        .{ .phrase = "go forward", .keys = "cmd+]", .reply = "Went forward." },
        .{ .phrase = "reload", .keys = "cmd+r", .reply = "Reloaded." },
        .{ .phrase = "reload the page", .keys = "cmd+r", .reply = "Reloaded." },
        .{ .phrase = "reload page", .keys = "cmd+r", .reply = "Reloaded." },
        .{ .phrase = "refresh", .keys = "cmd+r", .reply = "Reloaded." },
        .{ .phrase = "next tab", .keys = "ctrl+tab", .reply = "Switched tabs." },
        .{ .phrase = "previous tab", .keys = "ctrl+shift+tab", .reply = "Switched tabs." },
    };
    for (entries) |entry| {
        if (std.mem.eql(u8, normalized, entry.phrase)) {
            const actions = try arena.alloc(Action, 1);
            actions[0] = .{ .tool = "ui_keys", .args_json = try makeKeysArgs(arena, entry.keys) };
            return try makePlan(arena, actions, entry.reply);
        }
    }
    return null;
}

fn directionName(token: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, token, "up") or std.mem.eql(u8, token, "down") or
        std.mem.eql(u8, token, "left") or std.mem.eql(u8, token, "right")) return token;
    return null;
}

fn scrollReply(arena: Allocator, direction: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "Scrolled {s}.", .{direction});
}

fn tryScroll(arena: Allocator, input: Input, words: []const []const u8) Allocator.Error!?Result {
    if (words.len == 0 or !std.mem.eql(u8, words[0], "scroll")) return null;
    if (words.len == 2 and (std.mem.eql(u8, words[1], "again") or std.mem.eql(u8, words[1], "more"))) {
        const recent = input.recent_scroll orelse return .needs_model;
        const dir = directionName(recent.direction) orelse return .needs_model;
        const actions = try arena.alloc(Action, 1);
        actions[0] = .{ .tool = "ui_scroll", .args_json = try makeScrollArgs(arena, dir, recent.amount) };
        return try makePlan(arena, actions, try scrollReply(arena, dir));
    }
    if (words.len < 2) return .needs_model;
    const dir = directionName(words[1]) orelse return .needs_model;
    var amount: ?f64 = null;
    if (words.len == 2) {
        amount = null;
    } else if (words.len == 4 and std.mem.eql(u8, words[2], "a") and
        (std.mem.eql(u8, words[3], "bit") or std.mem.eql(u8, words[3], "little")))
    {
        amount = 3;
    } else if (words.len == 4 and std.mem.eql(u8, words[2], "a") and std.mem.eql(u8, words[3], "lot")) {
        amount = 10;
    } else if (words.len == 3) {
        amount = parsePositiveNumber(words[2]) orelse return .needs_model;
    } else if (words.len == 4 and (std.mem.eql(u8, words[3], "lines") or std.mem.eql(u8, words[3], "rows"))) {
        amount = parsePositiveNumber(words[2]) orelse return .needs_model;
    } else {
        return .needs_model;
    }
    const actions = try arena.alloc(Action, 1);
    actions[0] = .{ .tool = "ui_scroll", .args_json = try makeScrollArgs(arena, dir, amount) };
    return try makePlan(arena, actions, try scrollReply(arena, dir));
}

fn tryControl(arena: Allocator, input: Input, normalized: []const u8) Allocator.Error!?Result {
    const prefixes = [_][]const u8{
        "turn on ", "turn off ", "click ",  "press ",  "tap ",     "push ",
        "select ",  "choose ",   "toggle ", "enable ", "disable ", "check ",
        "uncheck ",
    };
    for (prefixes) |prefix| {
        const rest = prefixRemainder(normalized, prefix) orelse continue;
        if (rest.len == 0) continue;
        switch (try matchControl(arena, input.controls, rest, false)) {
            .found => |control| {
                const actions = try arena.alloc(Action, 1);
                actions[0] = .{ .tool = "ui_press", .args_json = try makePressArgs(arena, control.id) };
                return try makePlan(arena, actions, try std.fmt.allocPrint(arena, "Pressed {s}.", .{clipUtf8(trimAll(control.title), 80)}));
            },
            .ambiguous => |names| return .{ .clarification = try ambiguityQuestion(arena, "control", names) },
            .none => continue,
        }
    }
    return null;
}

// --- tests -----------------------------------------------------------------

const testing = std.testing;

fn resolveTest(arena: Allocator, text: []const u8, apps: []const []const u8, controls: []const Control) !Result {
    return resolve(arena, .{ .text = text, .apps = apps, .controls = controls });
}

test "local router opens an installed app without ambiguity" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const apps = [_][]const u8{ "Notes", "Safari", "Visual Studio Code" };
    const r = try resolveTest(a, "Open Notes.", &apps, &.{});
    switch (r) {
        .plan => |plan| {
            try testing.expectEqual(@as(usize, 1), plan.actions.len);
            try testing.expectEqualStrings("app_open", plan.actions[0].tool);
            try testing.expectEqualStrings("{\"name\":\"Notes\"}", plan.actions[0].args_json);
            try testing.expectEqualStrings("Opened Notes.", plan.reply);
        },
        else => return error.UnexpectedResult,
    }
    const polite = try resolveTest(a, "please can you open visual studio code", &apps, &.{});
    switch (polite) {
        .plan => |plan| try testing.expectEqualStrings("{\"name\":\"Visual Studio Code\"}", plan.actions[0].args_json),
        else => return error.UnexpectedResult,
    }
}

test "local router asks for clarification between similar apps and controls" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const apps = [_][]const u8{ "Calendar", "Calendar Beta" };
    const r = try resolveTest(a, "open Calend", &apps, &.{});
    switch (r) {
        .clarification => |q| try testing.expect(std.mem.indexOf(u8, q, "Calendar") != null and std.mem.indexOf(u8, q, "Calendar Beta") != null),
        else => return error.UnexpectedResult,
    }

    const controls = [_]Control{
        .{ .id = 4, .title = "Export CSV", .x = 10, .y = 10, .w = 40, .h = 20 },
        .{ .id = 5, .title = "Export PDF", .x = 60, .y = 10, .w = 40, .h = 20 },
    };
    const p = try resolveTest(a, "point to export", &apps, &controls);
    switch (p) {
        .clarification => |q| try testing.expect(std.mem.indexOf(u8, q, "Export CSV") != null),
        else => return error.UnexpectedResult,
    }
}

test "local router point-only never focuses or opens and ignores mixed text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const apps = [_][]const u8{ "Notes", "Safari" };
    const controls = [_]Control{
        .{ .id = 3, .role = "AXButton", .title = "Export", .x = 100, .y = 40, .w = 80, .h = 24 },
    };
    const r = try resolve(a, .{ .text = "point out the export button", .apps = &apps, .controls = &controls });
    switch (r) {
        .plan => |plan| {
            try testing.expectEqual(@as(usize, 1), plan.actions.len);
            try testing.expectEqualStrings("cursor_point", plan.actions[0].tool);
            try testing.expectEqualStrings("{\"x\":140,\"y\":52,\"label\":\"Export\"}", plan.actions[0].args_json);
            try testing.expect(std.mem.indexOf(u8, plan.actions[0].args_json, "app_open") == null);
        },
        else => return error.UnexpectedResult,
    }
    // Pointing with no visible control must not activate anything.
    const no_control = try resolve(a, .{ .text = "point to Safari", .apps = &apps });
    try testing.expect(no_control == .needs_model);

    // Mixed instructions never partially resolve.
    const mixed = try resolve(a, .{ .text = "open Notes and type hello", .apps = &apps, .controls = &controls });
    try testing.expect(mixed == .needs_model);
    const mixed_click = try resolve(a, .{ .text = "click Export and close the window", .apps = &apps, .controls = &controls });
    try testing.expect(mixed_click == .needs_model);
}

test "local router scroll, navigation, focus and dedupe" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const apps = [_][]const u8{ "Notes", "Safari" };
    const controls = [_]Control{
        .{ .id = 7, .role = "AXButton", .title = "Dark Mode", .x = 0, .y = 0, .w = 0, .h = 0 },
    };
    const scroll = try resolve(a, .{ .text = "scroll down", .apps = &apps });
    switch (scroll) {
        .plan => |plan| {
            try testing.expectEqualStrings("ui_scroll", plan.actions[0].tool);
            try testing.expectEqualStrings("{\"direction\":\"down\"}", plan.actions[0].args_json);
        },
        else => return error.UnexpectedResult,
    }
    const scroll_more = try resolve(a, .{ .text = "scroll again", .apps = &apps, .recent_scroll = .{ .direction = "up", .amount = 4 } });
    switch (scroll_more) {
        .plan => |plan| try testing.expectEqualStrings("{\"direction\":\"up\",\"amount\":4}", plan.actions[0].args_json),
        else => return error.UnexpectedResult,
    }
    const nav = try resolve(a, .{ .text = "go back", .apps = &apps });
    switch (nav) {
        .plan => |plan| {
            try testing.expectEqualStrings("ui_keys", plan.actions[0].tool);
            try testing.expectEqualStrings("{\"keys\":\"cmd+[\"}", plan.actions[0].args_json);
        },
        else => return error.UnexpectedResult,
    }
    const focus = try resolve(a, .{ .text = "focus Notes", .apps = &apps });
    switch (focus) {
        .plan => |plan| {
            try testing.expectEqualStrings("window_focus", plan.actions[0].tool);
            try testing.expectEqualStrings("{\"app\":\"Notes\"}", plan.actions[0].args_json);
        },
        else => return error.UnexpectedResult,
    }
    const control = try resolve(a, .{ .text = "turn on dark mode", .apps = &apps, .controls = &controls });
    switch (control) {
        .plan => |plan| {
            try testing.expectEqualStrings("ui_press", plan.actions[0].tool);
            try testing.expectEqualStrings("{\"target\":\"#7\"}", plan.actions[0].args_json);
        },
        else => return error.UnexpectedResult,
    }
    const dedupe = try resolve(a, .{ .text = "open Notes", .apps = &apps, .early_opened = &.{"notes"} });
    switch (dedupe) {
        .plan => |plan| {
            try testing.expectEqual(@as(usize, 0), plan.actions.len);
            try testing.expectEqualStrings("Opened Notes.", plan.reply);
        },
        else => return error.UnexpectedResult,
    }
    const unknown = try resolve(a, .{ .text = "write a poem about the sea", .apps = &apps });
    try testing.expect(unknown == .needs_model);
    const empty = try resolve(a, .{ .text = "   ", .apps = &apps });
    try testing.expect(empty == .none);
}
