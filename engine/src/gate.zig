//! Deterministic local safety gate. The gate can only allow, ask or deny; the
//! model cannot weaken the rules. The asking-first list lives here.

const std = @import("std");
const Allocator = std.mem.Allocator;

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

    pub const Entry = struct {
        id: i64,
        title: []u8,
        role: []u8,
    };

    pub fn init(gpa: Allocator) ScreenMap {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *ScreenMap) void {
        self.clear();
        self.entries.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn clear(self: *ScreenMap) void {
        for (self.entries.items) |entry| {
            self.gpa.free(entry.title);
            self.gpa.free(entry.role);
        }
        self.entries.clearRetainingCapacity();
    }

    pub fn clone(self: *const ScreenMap, gpa: Allocator) Allocator.Error!ScreenMap {
        var copy = ScreenMap.init(gpa);
        errdefer copy.deinit();
        try copy.entries.ensureTotalCapacity(gpa, self.entries.items.len);
        for (self.entries.items) |entry| {
            const title = try gpa.dupe(u8, entry.title);
            errdefer gpa.free(title);
            const role = try gpa.dupe(u8, entry.role);
            copy.entries.appendAssumeCapacity(.{ .id = entry.id, .title = title, .role = role });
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
            const title = gpa.dupe(u8, title_src) catch return false;
            errdefer gpa.free(title);
            const role = gpa.dupe(u8, role_src) catch return false;
            self.entries.append(gpa, .{ .id = id, .title = title, .role = role }) catch {
                gpa.free(title);
                gpa.free(role);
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
};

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

const deny_reason = "This command could destroy files or the system.";

pub fn evaluate(name: []const u8, arguments_json: []const u8, screen: *const ScreenMap) Decision {
    var buf: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const root: ?std.json.Value = std.json.parseFromSliceLeaky(std.json.Value, fba.allocator(), arguments_json, .{}) catch null;
    const obj: ?std.json.ObjectMap = if (root) |v| switch (v) {
        .object => |o| o,
        else => null,
    } else null;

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

    const is_click = std.mem.eql(u8, name, "ui_click") or std.mem.eql(u8, name, "ui_press");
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
        return allow_decision;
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
