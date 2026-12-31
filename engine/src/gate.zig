//! Deterministic local safety gate. The gate can only allow, ask or deny; the
//! model cannot weaken the rules. The asking-first list lives here.

const std = @import("std");
const Allocator = std.mem.Allocator;
const catalog = @import("catalog.zig");

pub const Action = enum { allow, ask, deny };

pub const Decision = struct {
    action: Action = .allow,
    /// Short static reason for `confirm` or `notice`; never contains secrets.
    reason: []const u8 = "",
};

pub const allow_decision: Decision = .{ .action = .allow };

/// Element titles from the most recent successful `screen_read`, keyed by the
/// protocol's `#N` element id.
pub const ScreenMap = struct {
    gpa: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    /// Optional short-lived opaque target token from the last screen read.
    target_token: ?[]u8 = null,
    browser_entries: std.ArrayList(BrowserEntry) = .empty,

    pub const Entry = struct {
        id: i64,
        title: []u8,
        role: []u8,
        value: []u8 = &.{},
        x: f64 = 0,
        y: f64 = 0,
        w: f64 = 0,
        h: f64 = 0,
    };

    /// One actionable element from the most recent `browser_snapshot`, keyed by
    /// its snapshot-scoped ref. Cleared after any browser action or failed read.
    pub const BrowserEntry = struct {
        ref: i64,
        name: []u8,
        role: []u8,
        protected: bool,
    };

    pub fn init(gpa: Allocator) ScreenMap {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *ScreenMap) void {
        self.clear();
        self.entries.deinit(self.gpa);
        self.browser_entries.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn clear(self: *ScreenMap) void {
        for (self.entries.items) |entry| {
            self.gpa.free(entry.title);
            self.gpa.free(entry.role);
            if (entry.value.len > 0) self.gpa.free(entry.value);
        }
        self.entries.clearRetainingCapacity();
        if (self.target_token) |token| self.gpa.free(token);
        self.target_token = null;
        self.clearBrowser();
    }

    pub fn clearBrowser(self: *ScreenMap) void {
        for (self.browser_entries.items) |entry| {
            self.gpa.free(entry.name);
            self.gpa.free(entry.role);
        }
        self.browser_entries.clearRetainingCapacity();
    }

    pub fn clone(self: *const ScreenMap, gpa: Allocator) Allocator.Error!ScreenMap {
        var copy = ScreenMap.init(gpa);
        errdefer copy.deinit();
        if (self.target_token) |token| copy.target_token = try gpa.dupe(u8, token);
        try copy.entries.ensureTotalCapacity(gpa, self.entries.items.len);
        for (self.entries.items) |entry| {
            const title = try gpa.dupe(u8, entry.title);
            errdefer gpa.free(title);
            const role = try gpa.dupe(u8, entry.role);
            errdefer gpa.free(role);
            const value = try gpa.dupe(u8, entry.value);
            copy.entries.appendAssumeCapacity(.{
                .id = entry.id,
                .title = title,
                .role = role,
                .value = value,
                .x = entry.x,
                .y = entry.y,
                .w = entry.w,
                .h = entry.h,
            });
        }
        try copy.browser_entries.ensureTotalCapacity(gpa, self.browser_entries.items.len);
        for (self.browser_entries.items) |entry| {
            const name = try gpa.dupe(u8, entry.name);
            errdefer gpa.free(name);
            const role = try gpa.dupe(u8, entry.role);
            copy.browser_entries.appendAssumeCapacity(.{
                .ref = entry.ref,
                .name = name,
                .role = role,
                .protected = entry.protected,
            });
        }
        return copy;
    }

    /// Replaces the map with the elements in a `screen_read` result. On a
    /// malformed result the map is left empty so old `#N` references can't be
    /// reused. Returns false only when the JSON could not be parsed.
    pub fn updateFromOutput(self: *ScreenMap, output_json: []const u8) bool {
        self.clear();
        const gpa = self.gpa;
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, output_json, .{}) catch return false;
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => return false,
        };
        if (obj.get("target_token")) |token_value| {
            if (jsonString(token_value)) |token| {
                if (token.len > 0 and token.len <= 200) {
                    self.target_token = gpa.dupe(u8, token) catch null;
                }
            }
        }
        const elements = obj.get("elements") orelse return true;
        const array = switch (elements) {
            .array => |a| a,
            else => return true,
        };
        for (array.items) |item| {
            const el = switch (item) {
                .object => |o| o,
                else => continue,
            };
            const id = jsonInt(el.get("id")) orelse continue;
            const title_src = jsonString(el.get("title")) orelse "";
            const role_src = jsonString(el.get("role")) orelse "";
            const value_src = jsonString(el.get("value")) orelse "";
            const title = gpa.dupe(u8, title_src) catch return false;
            errdefer gpa.free(title);
            const role = gpa.dupe(u8, role_src) catch return false;
            errdefer gpa.free(role);
            const value = gpa.dupe(u8, value_src) catch return false;
            self.entries.append(gpa, .{
                .id = id,
                .title = title,
                .role = role,
                .value = value,
                .x = jsonNumber(el.get("x")) orelse 0,
                .y = jsonNumber(el.get("y")) orelse 0,
                .w = jsonNumber(el.get("w")) orelse 0,
                .h = jsonNumber(el.get("h")) orelse 0,
            }) catch {
                gpa.free(title);
                gpa.free(role);
                gpa.free(value);
                return false;
            };
        }
        return true;
    }

    pub fn titleForTarget(self: *const ScreenMap, target: []const u8) ?[]const u8 {
        const id = parseTarget(target) orelse return null;
        for (self.entries.items) |entry| {
            if (entry.id == id) {
                if (entry.title.len == 0) return null;
                return entry.title;
            }
        }
        return null;
    }

    /// Replaces browser element names from a successful `browser_snapshot`
    /// result. On a malformed result the browser map is left empty so old refs
    /// cannot be reused. Returns false only when the JSON could not be parsed.
    pub fn updateFromBrowserOutput(self: *ScreenMap, output_json: []const u8) bool {
        self.clearBrowser();
        const gpa = self.gpa;
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, output_json, .{}) catch return false;
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => return false,
        };
        const elements = obj.get("elements") orelse return true;
        const array = switch (elements) {
            .array => |a| a,
            else => return true,
        };
        for (array.items) |item| {
            const el = switch (item) {
                .object => |o| o,
                else => continue,
            };
            const ref = jsonInt(el.get("ref")) orelse continue;
            if (ref < 1) continue;
            const name_src = jsonString(el.get("name")) orelse "";
            const role_src = jsonString(el.get("role")) orelse "";
            const secure = jsonBool(el.get("secure")) orelse false;
            const protected_src = jsonBool(el.get("protected")) orelse false;
            const name = gpa.dupe(u8, name_src) catch return false;
            const role = gpa.dupe(u8, role_src) catch {
                gpa.free(name);
                return false;
            };
            self.browser_entries.append(gpa, .{
                .ref = ref,
                .name = name,
                .role = role,
                .protected = secure or protected_src,
            }) catch {
                gpa.free(name);
                gpa.free(role);
                return false;
            };
        }
        return true;
    }

    pub fn browserEntryForRef(self: *const ScreenMap, ref: i64) ?BrowserEntry {
        for (self.browser_entries.items) |entry| {
            if (entry.ref == ref) return entry;
        }
        return null;
    }
};

fn jsonBool(v: ?std.json.Value) ?bool {
    const value = v orelse return null;
    return switch (value) {
        .bool => |b| b,
        else => null,
    };
}

fn jsonString(v: ?std.json.Value) ?[]const u8 {
    const value = v orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

fn jsonInt(v: ?std.json.Value) ?i64 {
    const value = v orelse return null;
    return switch (value) {
        .integer => |i| i,
        .float => |f| if (f == @trunc(f) and f >= @as(f64, @floatFromInt(std.math.minInt(i64))) and f <= @as(f64, @floatFromInt(std.math.maxInt(i64)))) @intFromFloat(f) else null,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

fn jsonNumber(v: ?std.json.Value) ?f64 {
    const value = v orelse return null;
    return switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

/// Parses "#12" into 12. Anything else is not a target reference.
pub fn parseTarget(target: []const u8) ?i64 {
    if (target.len < 2 or target[0] != '#') return null;
    for (target[1..]) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    return std.fmt.parseInt(i64, target[1..], 10) catch null;
}

const ask_click_keywords = [_][]const u8{
    "send", "delete", "remove", "buy", "purchase", "pay", "confirm", "allow", "continue", "submit",
};

const ask_field_keywords = [_][]const u8{
    "password", "passcode", "secret", "token", "key", "apikey",
};

/// True when `title` contains one of `keywords` as a whole word, ignoring
/// case and punctuation. Words are ASCII alphanumeric runs.
pub fn titleHasKeyword(title: []const u8, keywords: []const []const u8) bool {
    var i: usize = 0;
    while (i < title.len) {
        if (!isWordChar(title[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < title.len and isWordChar(title[i])) : (i += 1) {}
        const word = title[start..i];
        for (keywords) |keyword| {
            if (std.ascii.eqlIgnoreCase(word, keyword)) return true;
        }
    }
    return false;
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c);
}

/// True when clicking a control with this title must ask first.
pub fn clickNeedsConfirm(title: []const u8) bool {
    return titleHasKeyword(title, &ask_click_keywords);
}

/// True when writing into a field with this title must ask first.
pub fn fieldNeedsConfirm(title: []const u8) bool {
    return titleHasKeyword(title, &ask_field_keywords);
}

const deny_reason = "This command could destroy files or the system.";

/// Formatted confirm reason for the most recent `mcp_call` evaluation on this
/// thread. The engine reads the reason immediately after `evaluate`, so a
/// thread-local buffer keeps the returned slice valid until the next call.
threadlocal var mcp_ask_reason_buf: [256]u8 = undefined;

fn sanitizeReasonLabel(out: []u8, raw: []const u8, max: usize) []const u8 {
    var n: usize = 0;
    var pending_space = false;
    const limit = @min(max, out.len);
    for (raw) |c| {
        if (n >= limit) break;
        if (c < 0x20 or c == 0x7F) {
            if (n > 0) pending_space = true;
            continue;
        }
        if (pending_space) {
            if (n >= limit) break;
            out[n] = ' ';
            n += 1;
            pending_space = false;
        }
        out[n] = c;
        n += 1;
    }
    return out[0..n];
}

fn mcpAskReason(server_raw: []const u8, tool_raw: []const u8) []const u8 {
    var server_buf: [64]u8 = undefined;
    var tool_buf: [64]u8 = undefined;
    const server = sanitizeReasonLabel(&server_buf, server_raw, 60);
    const tool = sanitizeReasonLabel(&tool_buf, tool_raw, 60);
    if (server.len == 0 and tool.len == 0) return "Run an MCP tool?";
    if (server.len == 0) {
        return std.fmt.bufPrint(&mcp_ask_reason_buf, "Run MCP tool \"{s}\"?", .{tool}) catch "Run an MCP tool?";
    }
    if (tool.len == 0) {
        return std.fmt.bufPrint(&mcp_ask_reason_buf, "Run an MCP tool on \"{s}\"?", .{server}) catch "Run an MCP tool?";
    }
    return std.fmt.bufPrint(
        &mcp_ask_reason_buf,
        "Run MCP tool \"{s}\" on \"{s}\"?",
        .{ tool, server },
    ) catch "Run an MCP tool?";
}

pub fn evaluate(name: []const u8, arguments_json: []const u8, screen: *const ScreenMap) Decision {
    var buf: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const root: ?std.json.Value = std.json.parseFromSliceLeaky(std.json.Value, fba.allocator(), arguments_json, .{}) catch null;
    const obj: ?std.json.ObjectMap = if (root) |v| switch (v) {
        .object => |o| o,
        else => null,
    } else null;

    if (std.mem.eql(u8, name, "overlay_annotate")) {
        const invalid: Decision = .{ .action = .deny, .reason = "Check the annotation and target before editing." };
        const args = obj orelse return invalid;
        const op = jsonString(args.get("action")) orelse return invalid;
        var known_action = false;
        for ([_][]const u8{
            "add_text", "add_ink", "update", "remove", "select",
            "copy",     "cut",     "move",   "list",
        }) |allowed| {
            if (std.mem.eql(u8, op, allowed)) {
                known_action = true;
                break;
            }
        }
        if (!known_action) return invalid;
        if (jsonString(args.get("target"))) |ref| {
            const title = screen.titleForTarget(ref) orelse return invalid;
            if (std.mem.trim(u8, title, &std.ascii.whitespace).len == 0) return invalid;
        }
        if (std.mem.eql(u8, op, "cut") or std.mem.eql(u8, op, "remove") or std.mem.eql(u8, op, "copy")) {
            return .{ .action = .ask, .reason = "Remove annotations or replace the clipboard?" };
        }
        return allow_decision;
    }

    if (std.mem.eql(u8, name, "shell_run")) {
        if (obj) |o| {
            if (jsonString(o.get("command"))) |command| {
                if (isCatastrophicCommand(command)) {
                    return .{ .action = .deny, .reason = deny_reason };
                }
            }
        }
        return .{ .action = .ask, .reason = "Run a shell command" };
    }

    // State-aware controls press the same kind of labeled elements as
    // ui_click/ui_press and carry the same asking-first rules.
    const is_click = std.mem.eql(u8, name, "ui_click") or std.mem.eql(u8, name, "ui_press") or
        std.mem.eql(u8, name, "ui_toggle") or std.mem.eql(u8, name, "ui_select") or
        std.mem.eql(u8, name, "ui_expand") or std.mem.eql(u8, name, "ui_collapse");
    if (is_click) {
        // A coordinate or unclassified target could activate a control that
        // requires confirmation or belongs to protected system UI.
        const unverified: Decision = .{ .action = .deny, .reason = "Read the screen and choose a labeled control by number." };
        const click_args = obj orelse return unverified;
        const target = jsonString(click_args.get("target")) orelse return unverified;
        const title = screen.titleForTarget(target) orelse return unverified;
        if (std.mem.trim(u8, title, &std.ascii.whitespace).len == 0) return unverified;
        if (titleHasKeyword(title, &ask_click_keywords)) {
            return .{ .action = .ask, .reason = "Press a button that may send, delete or pay" };
        }
        // Choosing a menu/popup option can be consequential even when the
        // control's own label is ordinary, so inspect the option text too.
        if (std.mem.eql(u8, name, "ui_select")) {
            if (jsonString(click_args.get("option"))) |option| {
                if (titleHasKeyword(option, &ask_click_keywords)) {
                    return .{ .action = .ask, .reason = "Select an option that may send, delete or pay" };
                }
            }
        }
        return allow_decision;
    }

    const is_field_write = std.mem.eql(u8, name, "ui_type") or std.mem.eql(u8, name, "ui_set_value");
    if (is_field_write) {
        if (obj == null) return .{ .action = .ask, .reason = "Type into a password or secret field" };
        if (jsonString(obj.?.get("target"))) |target| {
            if (screen.titleForTarget(target)) |title| {
                if (titleHasKeyword(title, &ask_field_keywords)) {
                    return .{ .action = .ask, .reason = "Type into a password or secret field" };
                }
            }
        }
        // Sending via Return is consequential: typing and submitting need an
        // independent decision even without a labeled send button.
        if (std.mem.eql(u8, name, "ui_type") and (jsonBool(obj.?.get("enter")) orelse false)) {
            return .{ .action = .ask, .reason = "Press Return after typing, which may send or submit" };
        }
        return allow_decision;
    }

    if (std.mem.eql(u8, name, "file_copy")) {
        const reason = if (obj) |o| blk: {
            if (jsonString(o.get("mode"))) |mode| {
                if (std.ascii.eqlIgnoreCase(mode, "move")) break :blk "Move files";
            }
            break :blk "Copy files";
        } else "Copy or move files";
        return .{ .action = .ask, .reason = reason };
    }

    const is_browser_target = std.mem.eql(u8, name, "browser_click") or
        std.mem.eql(u8, name, "browser_select") or
        std.mem.eql(u8, name, "browser_focus");
    if (is_browser_target) {
        const fresh: Decision = .{
            .action = .deny,
            .reason = "Read the browser page and choose a labeled control by ref.",
        };
        const browser_args = obj orelse return fresh;
        const ref = jsonInt(browser_args.get("ref")) orelse return fresh;
        if (ref < 1) return fresh;
        const entry = screen.browserEntryForRef(ref) orelse return fresh;
        if (entry.protected) {
            return .{ .action = .ask, .reason = "Interact with a protected browser field" };
        }
        if (!std.mem.eql(u8, name, "browser_focus") and titleHasKeyword(entry.name, &ask_click_keywords)) {
            return .{ .action = .ask, .reason = "Press a browser control that may send, delete or pay" };
        }
        return allow_decision;
    }

    if (std.mem.eql(u8, name, "browser_type")) {
        const browser_args = obj orelse return .{
            .action = .deny,
            .reason = "Read the browser page before typing.",
        };
        if (browser_args.get("ref")) |raw_ref| {
            if (raw_ref != .null) {
                const fresh: Decision = .{
                    .action = .deny,
                    .reason = "Read the browser page and choose a labeled field by ref.",
                };
                const ref = jsonInt(raw_ref) orelse return fresh;
                if (ref < 1) return fresh;
                const entry = screen.browserEntryForRef(ref) orelse return fresh;
                if (entry.protected or titleHasKeyword(entry.name, &ask_field_keywords)) {
                    return .{ .action = .ask, .reason = "Type into a password or secret field" };
                }
            }
        }
        return allow_decision;
    }

    if (std.mem.eql(u8, name, "mcp_call")) {
        var server: []const u8 = "";
        var tool: []const u8 = "";
        if (obj) |o| {
            server = jsonString(o.get("server")) orelse "";
            tool = jsonString(o.get("tool")) orelse "";
        }
        return .{ .action = .ask, .reason = mcpAskReason(server, tool) };
    }

    // Deterministic local tools and saved notes are read/run through the
    // normal gate; each step of skills_run is evaluated again when it runs.
    if (std.mem.eql(u8, name, "skills_get") or
        std.mem.eql(u8, name, "notes_get") or
        std.mem.eql(u8, name, "skills_run"))
    {
        return allow_decision;
    }

    // An action the gate does not know can never be treated as safe.
    if (catalog.find(name) == null) {
        return .{ .action = .deny, .reason = "Unknown actions are not allowed." };
    }

    return allow_decision;
}

// --- catastrophic shell detection -----------------------------------------

fn isCommandSeparator(c: u8) bool {
    return switch (c) {
        ';', '|', '&', '\n', '\r', '(', ')', '`', '{', '}' => true,
        else => false,
    };
}

fn lowerInto(buf: []u8, input: []const u8) []const u8 {
    const n = @min(buf.len, input.len);
    for (input[0..n], 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return buf[0..n];
}

/// Checks the catastrophic patterns from docs/protocol.md#safety-gate.
pub fn isCatastrophicCommand(command: []const u8) bool {
    var lower_buf: [4096]u8 = undefined;
    const lowered = lowerInto(&lower_buf, command);
    if (isForkBomb(lowered)) return true;

    var words: [64][]const u8 = undefined;
    var word_count: usize = 0;
    var i: usize = 0;
    while (i < lowered.len) {
        const c = lowered[i];
        if (isCommandSeparator(c)) {
            if (analyzeSegment(words[0..word_count])) return true;
            word_count = 0;
            i += 1;
            continue;
        }
        if (c == ' ' or c == '\t' or c == '\r') {
            i += 1;
            continue;
        }
        const start = i;
        while (i < lowered.len) : (i += 1) {
            const d = lowered[i];
            if (d == ' ' or d == '\t' or d == '\r' or isCommandSeparator(d)) break;
        }
        if (word_count < words.len) {
            words[word_count] = lowered[start..i];
            word_count += 1;
        }
    }
    if (analyzeSegment(words[0..word_count])) return true;
    return false;
}

fn commandBase(word: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, word, '/')) |idx| return word[idx + 1 ..];
    return word;
}

fn wordIs(word: []const u8, expected: []const u8) bool {
    return std.mem.eql(u8, commandBase(word), expected);
}

fn analyzeSegment(words: []const []const u8) bool {
    if (words.len == 0) return false;

    // sudo rm ... is always denied.
    var has_sudo = false;
    for (words) |word| {
        if (wordIs(word, "sudo")) has_sudo = true;
    }
    if (has_sudo) {
        for (words) |word| {
            if (wordIs(word, "rm")) return true;
        }
    }

    for (words) |word| {
        if (std.mem.startsWith(u8, commandBase(word), "mkfs")) return true;
    }

    // dd ... of=/dev/...
    var has_dd = false;
    var has_dev_out = false;
    for (words) |word| {
        if (wordIs(word, "dd")) has_dd = true;
        if (std.mem.startsWith(u8, word, "of=/dev/")) has_dev_out = true;
    }
    if (has_dd and has_dev_out) return true;

    // diskutil eraseDisk
    var has_diskutil = false;
    var has_erasedisk = false;
    for (words) |word| {
        if (wordIs(word, "diskutil")) has_diskutil = true;
        if (wordIs(word, "erasedisk")) has_erasedisk = true;
    }
    if (has_diskutil and has_erasedisk) return true;

    // rm -rf / or rm -rf ~ (recursive + force into root or home).
    for (words, 0..) |word, rm_index| {
        if (!wordIs(word, "rm")) continue;
        var recursive = false;
        var force = false;
        var destructive_target = false;
        for (words[rm_index + 1 ..]) |arg| {
            if (std.mem.eql(u8, arg, "--recursive")) {
                recursive = true;
            } else if (std.mem.eql(u8, arg, "--force")) {
                force = true;
            } else if (arg.len > 1 and arg[0] == '-' and arg[1] != '-') {
                if (std.mem.indexOfScalar(u8, arg[1..], 'r') != null) recursive = true;
                if (std.mem.indexOfScalar(u8, arg[1..], 'f') != null) force = true;
            } else if (arg.len > 0 and arg[0] != '-') {
                if (isDestructiveTarget(arg)) destructive_target = true;
            }
        }
        if (recursive and force and destructive_target) return true;
    }
    return false;
}

fn isDestructiveTarget(arg: []const u8) bool {
    const targets = [_][]const u8{
        "/",     "/*",      "~",       "~/",        "~/*",
        "$home", "${home}", "$home/*", "${home}/*",
    };
    for (targets) |target| {
        if (std.mem.eql(u8, arg, target)) return true;
    }
    return false;
}

/// Detects `:(){ :|:& };:` style recursive pipe-and-background functions.
fn isForkBomb(lowered: []const u8) bool {
    var stripped_buf: [4096]u8 = undefined;
    var n: usize = 0;
    for (lowered) |c| {
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') continue;
        if (n >= stripped_buf.len) break;
        stripped_buf[n] = c;
        n += 1;
    }
    const s = stripped_buf[0..n];
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, s, pos, "(){")) |p| {
        defer pos = p + 3;
        var start = p;
        while (start > 0 and !isCommandSeparator(s[start - 1]) and s[start - 1] != ' ') start -= 1;
        const name = s[start..p];
        if (name.len == 0 or name.len > 64) continue;
        const close = std.mem.indexOfPos(u8, s, p + 3, "}") orelse continue;
        if (close <= p + 3) continue;
        const body = s[p + 3 .. close];
        if (std.mem.indexOfScalar(u8, body, '|') == null) continue;
        if (std.mem.indexOfScalar(u8, body, '&') == null) continue;
        var count: usize = 0;
        var j: usize = 0;
        while (std.mem.indexOfPos(u8, body, j, name)) |k| {
            count += 1;
            j = k + name.len;
        }
        if (count >= 2) return true;
    }
    return false;
}

// --- tests -----------------------------------------------------------------

fn testMap() !ScreenMap {
    var map = ScreenMap.init(std.testing.allocator);
    errdefer map.deinit();
    const ok = map.updateFromOutput(
        \\{"app":"Demo","title":"Main","elements":[
        \\ {"id":1,"role":"AXButton","title":"Send","value":"","x":10,"y":20,"w":80,"h":24},
        \\ {"id":2,"role":"AXButton","title":"Cancel","value":"","x":10,"y":50,"w":80,"h":24},
        \\ {"id":3,"role":"AXButton","title":"Delete all","value":"","x":10,"y":80,"w":80,"h":24},
        \\ {"id":4,"role":"AXTextField","title":"Search","value":"","x":10,"y":110,"w":80,"h":24},
        \\ {"id":5,"role":"AXSecureTextField","title":"Password","value":"","x":10,"y":140,"w":80,"h":24},
        \\ {"id":6,"role":"AXTextField","title":"API Key","value":"","x":10,"y":170,"w":80,"h":24},
        \\ {"id":7,"role":"AXButton","title":"Sender","value":"","x":10,"y":200,"w":80,"h":24},
        \\ {"id":8,"role":"AXButton","title":"","value":"","x":10,"y":230,"w":80,"h":24},
        \\ {"id":9,"role":"AXButton","title":"  ","value":"","x":10,"y":260,"w":80,"h":24}
        \\]}
    );
    try std.testing.expect(ok);
    return map;
}

fn browserElements() []const u8 {
    return
    \\{"url":"https://example.com","title":"Example","tabId":7,"documentId":"doc-1","snapshotId":2,"elements":[
    \\ {"ref":1,"role":"button","name":"Send"},
    \\ {"ref":2,"role":"button","name":"Cancel"},
    \\ {"ref":3,"role":"select","name":"Categories"},
    \\ {"ref":4,"role":"password field","name":"Password","secure":true,"protected":true},
    \\ {"ref":5,"role":"text field","name":"API Key"},
    \\ {"ref":6,"role":"text field","name":"One-time code","protected":true},
    \\ {"ref":7,"role":"button","name":"Sender"}
    \\]}
    ;
}

test "gate allows ordinary actions" {
    var map = try testMap();
    defer map.deinit();
    try std.testing.expectEqual(Action.allow, evaluate("screen_read", "{}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("screen_shot", "{}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("app_open", "{\"name\":\"Notes\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("ui_click", "{\"target\":\"#2\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("ui_click", "{\"target\":\"#7\"}", &map).action); // Sender is not Send
    try std.testing.expectEqual(Action.allow, evaluate("ui_press", "{\"target\":\"#4\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("ui_type", "{\"text\":\"hi\",\"target\":\"#4\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("ui_type", "{\"text\":\"hi\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("ui_set_value", "{\"target\":\"#4\",\"value\":\"cats\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("clipboard_set", "{\"text\":\"x\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("screen_recall", "{\"query\":\"error\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("screen_zoom", "{\"x\":0,\"y\":0,\"w\":10,\"h\":10}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("context_digest", "{}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("browser_snapshot", "{}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("browser_wait", "{\"expect_text\":\"Done\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("browser_status", "{}", &map).action);
    try std.testing.expect(map.updateFromBrowserOutput(browserElements()));
    try std.testing.expectEqual(Action.allow, evaluate("browser_click", "{\"ref\":2}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("browser_focus", "{\"ref\":2}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("browser_type", "{\"ref\":2,\"text\":\"hi\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("browser_type", "{\"text\":\"hi\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("browser_select", "{\"ref\":3,\"option\":\"x\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("browser_scroll", "{}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("browser_tabs", "{}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("browser_tab_select", "{\"title\":\"x\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("skills_list", "{}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("mcp_servers", "{}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("mcp_list_tools", "{\"server\":\"calendar\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("checkpoints_list", "{}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("checkpoints_get", "{\"id\":\"x\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("skills_get", "{\"name\":\"x\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("notes_get", "{}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("skills_run", "{\"name\":\"x\"}", &map).action);
}

test "gate denies actions it does not know" {
    var map = try testMap();
    defer map.deinit();
    const decision = evaluate("not_a_tool", "{}", &map);
    try std.testing.expectEqual(Action.deny, decision.action);
    try std.testing.expect(decision.reason.len > 0);
    try std.testing.expectEqual(Action.deny, evaluate("", "{}", &map).action);
}

test "gate covers native controls, files and gestures" {
    var map = try testMap();
    defer map.deinit();

    // New control tools follow the labeled-target rules of ui_click/ui_press.
    try std.testing.expectEqual(Action.allow, evaluate("ui_toggle", "{\"target\":\"#2\",\"on\":true}", &map).action);
    try std.testing.expectEqual(Action.ask, evaluate("ui_toggle", "{\"target\":\"#1\"}", &map).action);
    try std.testing.expectEqual(Action.deny, evaluate("ui_toggle", "{}", &map).action);
    try std.testing.expectEqual(Action.ask, evaluate("ui_toggle", "{\"target\":\"#3\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("ui_select", "{\"target\":\"#2\",\"option\":\"Blue\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("ui_select", "{\"target\":\"#2\",\"option\":\"Payment history\"}", &map).action);
    try std.testing.expectEqual(Action.deny, evaluate("ui_select", "{\"option\":\"Blue\"}", &map).action);
    try std.testing.expectEqual(Action.ask, evaluate("ui_select", "{\"target\":\"#1\",\"option\":\"Blue\"}", &map).action);
    const delete_option = evaluate("ui_select", "{\"target\":\"#2\",\"option\":\"Delete all\"}", &map);
    try std.testing.expectEqual(Action.ask, delete_option.action);
    try std.testing.expectEqualStrings("Select an option that may send, delete or pay", delete_option.reason);
    try std.testing.expectEqual(Action.ask, evaluate("ui_select", "{\"target\":\"#2\",\"option\":\"Confirm and pay\"}", &map).action);
    try std.testing.expectEqual(Action.ask, evaluate("ui_select", "{\"target\":\"#2\",\"option\":\"SEND\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("ui_expand", "{\"target\":\"#2\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("ui_collapse", "{\"target\":\"#2\"}", &map).action);
    try std.testing.expectEqual(Action.deny, evaluate("ui_expand", "{\"target\":\"#99\"}", &map).action);

    // Every state-aware control needs the same grounded, labeled target as
    // ui_click/ui_press: coordinates, stale refs and blank labels are denied.
    for ([_][]const u8{ "ui_toggle", "ui_select", "ui_expand", "ui_collapse" }) |name| {
        try std.testing.expectEqual(Action.allow, evaluate(name, "{\"target\":\"#2\"}", &map).action);
        try std.testing.expectEqual(Action.ask, evaluate(name, "{\"target\":\"#1\"}", &map).action);
        try std.testing.expectEqual(Action.ask, evaluate(name, "{\"target\":\"#3\"}", &map).action);
        for ([_][]const u8{
            "{}",
            "[]",
            "{\"x\":100,\"y\":200}",
            "{\"target\":\"#8\"}",
            "{\"target\":\"#9\"}",
            "{\"target\":\"#99\"}",
            "{\"target\":\"2\"}",
            "{\"target\":2}",
        }) |args| {
            try std.testing.expectEqual(Action.deny, evaluate(name, args, &map).action);
        }
    }
    var stale = try testMap();
    defer stale.deinit();
    stale.clear();
    for ([_][]const u8{ "ui_toggle", "ui_select", "ui_expand", "ui_collapse" }) |name| {
        try std.testing.expectEqual(Action.deny, evaluate(name, "{\"target\":\"#2\"}", &stale).action);
    }

    // ui_type with enter=true needs an independent decision; draft-only does not.
    try std.testing.expectEqual(Action.allow, evaluate("ui_type", "{\"text\":\"hi\",\"target\":\"#4\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("ui_type", "{\"text\":\"hi\",\"target\":\"#4\",\"enter\":false}", &map).action);
    try std.testing.expectEqual(Action.ask, evaluate("ui_type", "{\"text\":\"hi\",\"target\":\"#4\",\"enter\":true}", &map).action);
    try std.testing.expectEqual(Action.ask, evaluate("ui_type", "{\"text\":\"hi\",\"enter\":true}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("ui_set_value", "{\"target\":\"#4\",\"value\":\"x\"}", &map).action);

    // File copy/move always asks; read-only and scope tools are allowed.
    const copy = evaluate("file_copy", "{\"sources\":[\"/tmp/a\"],\"destination\":\"/tmp/b\",\"mode\":\"copy\"}", &map);
    try std.testing.expectEqual(Action.ask, copy.action);
    try std.testing.expectEqualStrings("Copy files", copy.reason);
    const move = evaluate("file_copy", "{\"sources\":[\"/tmp/a\"],\"destination\":\"/tmp/b\",\"mode\":\"move\"}", &map);
    try std.testing.expectEqual(Action.ask, move.action);
    try std.testing.expectEqualStrings("Move files", move.reason);
    try std.testing.expectEqual(Action.ask, evaluate("file_copy", "{}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("file_scope_set", "{}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("file_list", "{\"path\":\"/tmp\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("file_read", "{\"path\":\"/tmp/a\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("file_open", "{\"path\":\"/tmp/a\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("file_clipboard_set", "{\"paths\":[\"/tmp/a\"]}", &map).action);

    // Apps, windows, gestures and overlay tools are allowed by default.
    for ([_][]const u8{
        "app_list",         "app_close",       "window_close",     "window_restore",
        "ui_drag",          "ui_hold",         "ui_move_relative", "draw_stroke",
        "ui_select_region", "overlay_numbers", "clear_marks",
    }) |name| {
        try std.testing.expectEqual(Action.allow, evaluate(name, "{}", &map).action);
    }
    try std.testing.expectEqual(Action.allow, evaluate("app_close", "{\"name\":\"Notes\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("window_close", "{\"title\":\"Main\"}", &map).action);
}

test "gate grounds overlay annotations and asks before removing or copying" {
    var map = try testMap();
    defer map.deinit();

    for ([_][]const u8{
        "{}",
        "[]",
        "not json",
        "{\"action\":5}",
        "{\"action\":\"\"}",
        "{\"action\":\"erase\"}",
        "{\"action\":\"add_text\",\"target\":\"#99\",\"text\":\"hi\"}",
        "{\"action\":\"add_text\",\"target\":\"#8\",\"text\":\"hi\"}",
        "{\"action\":\"add_text\",\"target\":\"#9\",\"text\":\"hi\"}",
        "{\"action\":\"list\",\"target\":\"#99\"}",
    }) |args| {
        const denied = evaluate("overlay_annotate", args, &map);
        try std.testing.expectEqual(Action.deny, denied.action);
        try std.testing.expect(denied.reason.len > 0);
    }

    try std.testing.expectEqual(Action.allow, evaluate("overlay_annotate", "{\"action\":\"add_text\",\"target\":\"#2\",\"text\":\"hi\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("overlay_annotate", "{\"action\":\"update\",\"id\":\"x\",\"text\":\"hi\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("overlay_annotate", "{\"action\":\"select\",\"target\":\"#1\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("overlay_annotate", "{\"action\":\"move\",\"ids\":[\"x\"],\"dx\":4,\"dy\":2}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("overlay_annotate", "{\"action\":\"list\"}", &map).action);

    for ([_][]const u8{ "remove", "cut", "copy" }) |op| {
        const args = try std.fmt.allocPrint(std.testing.allocator, "{{\"action\":\"{s}\",\"target\":\"#1\"}}", .{op});
        defer std.testing.allocator.free(args);
        const asked = evaluate("overlay_annotate", args, &map);
        try std.testing.expectEqual(Action.ask, asked.action);
        try std.testing.expectEqualStrings("Remove annotations or replace the clipboard?", asked.reason);
    }

    map.clear();
    try std.testing.expectEqual(Action.deny, evaluate("overlay_annotate", "{\"action\":\"add_text\",\"target\":\"#2\",\"text\":\"hi\"}", &map).action);
}

test "gate asks for every mcp_call with a bounded reason" {
    var map = try testMap();
    defer map.deinit();

    const decision = evaluate("mcp_call", "{\"server\":\"calendar\",\"tool\":\"create_event\"}", &map);
    try std.testing.expectEqual(Action.ask, decision.action);
    try std.testing.expectEqualStrings("Run MCP tool \"create_event\" on \"calendar\"?", decision.reason);

    for ([_][]const u8{ "{}", "not json", "[]", "{\"server\":5}", "{\"tool\":\"ping\"}", "{\"server\":\"cal\"}" }) |args| {
        const fallback = evaluate("mcp_call", args, &map);
        try std.testing.expectEqual(Action.ask, fallback.action);
        try std.testing.expect(fallback.reason.len > 0);
    }
    try std.testing.expectEqualStrings("Run an MCP tool?", evaluate("mcp_call", "{}", &map).reason);
    try std.testing.expectEqualStrings(
        "Run MCP tool \"ping\"?",
        evaluate("mcp_call", "{\"tool\":\"ping\"}", &map).reason,
    );
    try std.testing.expectEqualStrings(
        "Run an MCP tool on \"cal\"?",
        evaluate("mcp_call", "{\"server\":\"cal\"}", &map).reason,
    );

    const sanitized = evaluate("mcp_call", "{\"server\":\"cal\\nendar\",\"tool\":\"add\"}", &map);
    try std.testing.expectEqual(Action.ask, sanitized.action);
    try std.testing.expectEqualStrings("Run MCP tool \"add\" on \"cal endar\"?", sanitized.reason);
}

test "gate asks for dangerous buttons and protected fields" {
    var map = try testMap();
    defer map.deinit();
    try std.testing.expectEqual(Action.ask, evaluate("ui_click", "{\"target\":\"#1\"}", &map).action); // Send
    try std.testing.expectEqual(Action.ask, evaluate("ui_press", "{\"target\":\"#1\"}", &map).action);
    try std.testing.expectEqual(Action.ask, evaluate("ui_click", "{\"target\":\"#3\"}", &map).action); // Delete all
    try std.testing.expectEqual(Action.ask, evaluate("ui_press", "{\"target\":\"#3\"}", &map).action);
    try std.testing.expectEqual(Action.ask, evaluate("ui_set_value", "{\"target\":\"#5\",\"value\":\"x\"}", &map).action); // Password
    try std.testing.expectEqual(Action.ask, evaluate("ui_type", "{\"target\":\"#5\",\"text\":\"x\"}", &map).action);
    try std.testing.expectEqual(Action.ask, evaluate("ui_type", "{\"target\":\"#6\",\"text\":\"x\"}", &map).action); // API Key
    try std.testing.expectEqual(Action.ask, evaluate("ui_set_value", "{\"target\":\"#6\",\"value\":\"x\"}", &map).action);

    // Whole-word matching is case-insensitive.
    try std.testing.expect(titleHasKeyword("CONFIRM PURCHASE", &ask_click_keywords));
    try std.testing.expect(titleHasKeyword("Pay now", &ask_click_keywords));
    try std.testing.expect(!titleHasKeyword("Payment history", &ask_click_keywords));
    try std.testing.expect(!titleHasKeyword("Senders", &ask_click_keywords));
    try std.testing.expect(titleHasKeyword("Passcode", &ask_field_keywords));
    try std.testing.expect(titleHasKeyword("Secret token", &ask_field_keywords));
}

test "gate asks for dangerous browser controls and protected fields" {
    var map = try testMap();
    defer map.deinit();
    try std.testing.expect(map.updateFromBrowserOutput(browserElements()));

    try std.testing.expectEqual(Action.ask, evaluate("browser_click", "{\"ref\":1}", &map).action); // Send
    try std.testing.expectEqual(Action.ask, evaluate("browser_select", "{\"ref\":1,\"option\":\"x\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("browser_click", "{\"ref\":7}", &map).action); // Sender
    try std.testing.expectEqual(Action.allow, evaluate("browser_focus", "{\"ref\":1}", &map).action); // focus is not activation
    try std.testing.expectEqual(Action.ask, evaluate("browser_focus", "{\"ref\":4}", &map).action); // protected field
    try std.testing.expectEqual(Action.ask, evaluate("browser_click", "{\"ref\":4}", &map).action);
    try std.testing.expectEqual(Action.ask, evaluate("browser_type", "{\"ref\":4,\"text\":\"x\"}", &map).action);
    try std.testing.expectEqual(Action.ask, evaluate("browser_type", "{\"ref\":5,\"text\":\"x\"}", &map).action); // API Key by name
    try std.testing.expectEqual(Action.ask, evaluate("browser_type", "{\"ref\":6,\"text\":\"x\"}", &map).action); // protected flag
    try std.testing.expectEqual(Action.allow, evaluate("browser_type", "{\"ref\":2,\"text\":\"x\"}", &map).action);
    try std.testing.expectEqualStrings(
        "Press a browser control that may send, delete or pay",
        evaluate("browser_click", "{\"ref\":1}", &map).reason,
    );
    try std.testing.expectEqualStrings(
        "Type into a password or secret field",
        evaluate("browser_type", "{\"ref\":6,\"text\":\"x\"}", &map).reason,
    );
}

test "gate denies browser target actions without a fresh snapshot" {
    var map = try testMap();
    defer map.deinit();
    const denied_arguments = [_][]const u8{
        "{}",
        "[]",
        "{\"ref\":0}",
        "{\"ref\":\"2\"}",
        "{\"ref\":2}",
    };
    for ([_][]const u8{ "browser_click", "browser_focus", "browser_select" }) |name| {
        for (denied_arguments) |args| {
            const decision = evaluate(name, args, &map);
            try std.testing.expectEqual(Action.deny, decision.action);
            try std.testing.expect(decision.reason.len > 0);
        }
    }
    for ([_][]const u8{
        "browser_type", "browser_scroll", "browser_wait", "browser_status",
    }) |name| {
        try std.testing.expectEqual(Action.allow, evaluate(name, "{\"text\":\"hi\"}", &map).action);
    }

    try std.testing.expect(map.updateFromBrowserOutput(browserElements()));
    try std.testing.expectEqual(Action.allow, evaluate("browser_click", "{\"ref\":2}", &map).action);
    // Any successful browser action invalidates old refs until the next snapshot.
    map.clearBrowser();
    try std.testing.expectEqual(Action.deny, evaluate("browser_click", "{\"ref\":2}", &map).action);
    try std.testing.expectEqual(Action.deny, evaluate("browser_type", "{\"ref\":2,\"text\":\"x\"}", &map).action);
    try std.testing.expectEqual(Action.allow, evaluate("browser_type", "{\"text\":\"x\"}", &map).action);
}

test "browser map updates, clones and clears with screen map" {
    const gpa = std.testing.allocator;
    var map = try testMap();
    defer map.deinit();
    try std.testing.expect(map.updateFromBrowserOutput(browserElements()));
    try std.testing.expectEqualStrings("Send", map.browserEntryForRef(1).?.name);
    try std.testing.expect(map.browserEntryForRef(4).?.protected);
    try std.testing.expect(map.browserEntryForRef(99) == null);

    var copy = try map.clone(gpa);
    defer copy.deinit();
    try std.testing.expectEqualStrings("API Key", copy.browserEntryForRef(5).?.name);
    try std.testing.expectEqualStrings("Send", copy.titleForTarget("#1").?);

    try std.testing.expect(!map.updateFromBrowserOutput("not json"));
    try std.testing.expect(map.browserEntryForRef(1) == null);
    try std.testing.expectEqual(@as(usize, 0), map.browser_entries.items.len);
    // A malformed browser read must not erase native screen refs.
    try std.testing.expectEqualStrings("Send", map.titleForTarget("#1").?);

    try std.testing.expect(map.updateFromBrowserOutput(browserElements()));
    map.clear();
    try std.testing.expect(map.browserEntryForRef(1) == null);
    try std.testing.expect(map.titleForTarget("#1") == null);
}

test "gate denies clicks and presses without a labeled numbered target" {
    var map = try testMap();
    defer map.deinit();

    try std.testing.expectEqual(Action.deny, evaluate("ui_click", "{\"x\":100,\"y\":200}", &map).action);
    for ([_][]const u8{ "ui_click", "ui_press" }) |name| {
        const unverified_arguments = [_][]const u8{
            "{}",
            "[]",
            "{\"target\":2}",
            "{\"target\":\"2\"}",
            "{\"target\":\"#99\"}",
            "{\"target\":\"#8\"}",
            "{\"target\":\"#9\"}",
        };
        for (unverified_arguments) |args| {
            try std.testing.expectEqual(Action.deny, evaluate(name, args, &map).action);
        }
    }

    map.clear();
    try std.testing.expectEqual(Action.deny, evaluate("ui_click", "{\"target\":\"#2\"}", &map).action);
}

test "gate denies catastrophic shell commands" {
    var map = try testMap();
    defer map.deinit();
    const denied = [_][]const u8{
        "rm -rf /",
        "rm -fr /",
        "rm -r -f /",
        "rm -rf /*",
        "rm -rf ~",
        "rm -rf ~/",
        "sudo rm file.txt",
        "sudo -u root rm -rf /var/tmp",
        "mkfs.ext4 /dev/disk2",
        "sudo mkfs -t apfs /dev/disk2",
        "dd if=/dev/zero of=/dev/disk0 bs=1m",
        "diskutil eraseDisk APFS Empty /dev/disk2",
        ":(){ :|:& };:",
        ":() { :|: & }; :",
        "bomb(){ bomb|bomb& };bomb",
        "echo hi; rm -rf /",
        "/sbin/mkfs.ext4 /dev/disk2",
        "/usr/bin/sudo /bin/rm /tmp/x",
    };
    for (denied) |cmd| {
        const args = try std.fmt.allocPrint(std.testing.allocator, "{{\"command\":\"{s}\"}}", .{cmd});
        defer std.testing.allocator.free(args);
        const decision = evaluate("shell_run", args, &map);
        try std.testing.expectEqual(Action.deny, decision.action);
        try std.testing.expect(decision.reason.len > 0);
    }

    const asked = [_][]const u8{
        "ls -la",
        "rm -rf ./build",
        "rm -rf ~/project/build",
        "rm /tmp/one-file",
        "echo hello",
        "dd if=/dev/zero of=/tmp/out bs=1k count=1",
        "diskutil list",
        "git status",
    };
    for (asked) |cmd| {
        const args = try std.fmt.allocPrint(std.testing.allocator, "{{\"command\":\"{s}\"}}", .{cmd});
        defer std.testing.allocator.free(args);
        const decision = evaluate("shell_run", args, &map);
        try std.testing.expectEqual(Action.ask, decision.action);
    }
}

test "screen map updates, clones and clears on bad reads" {
    const gpa = std.testing.allocator;
    var map = try testMap();
    defer map.deinit();
    try std.testing.expectEqualStrings("Send", map.titleForTarget("#1").?);
    try std.testing.expect(map.titleForTarget("#0") == null);

    var copy = try map.clone(gpa);
    defer copy.deinit();
    try std.testing.expectEqualStrings("Password", copy.titleForTarget("#5").?);

    try std.testing.expect(!map.updateFromOutput("not json"));
    try std.testing.expect(map.titleForTarget("#1") == null);
    try std.testing.expectEqual(@as(usize, 0), map.entries.items.len);
}
