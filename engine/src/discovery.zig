//! Match postconditions using the observed control rather than the screen's
//! overall motion or the numerical position of a row in a later AX traversal.
const std = @import("std");
const gate = @import("gate.zig");
const Obj = std.json.ObjectMap;

fn object(a: std.mem.Allocator, data: []const u8) ?Obj {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, data, .{}) catch return null;
    return if (v == .object) v.object else null;
}
fn str(o: Obj, k: []const u8) ?[]const u8 {
    const v = o.get(k) orelse return null;
    return if (v == .string) v.string else null;
}
fn flag(o: Obj, k: []const u8) ?bool {
    const v = o.get(k) orelse return null;
    return if (v == .bool) v.bool else null;
}
fn rows(o: Obj) ?[]const std.json.Value {
    const v = o.get("elements") orelse return null;
    return if (v == .array) v.array.items else null;
}
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn unique(screen: Obj, label: []const u8, role: []const u8) ?Obj {
    var match: ?Obj = null;
    for (rows(screen) orelse return null) |v| {
        if (v != .object) continue;
        if (!eq(str(v.object, "title") orelse continue, label) or !eq(str(v.object, "role") orelse continue, role)) continue;
        if (match != null) return null;
        match = v.object;
    }
    return match;
}

pub fn confirmed(a: std.mem.Allocator, before: []const u8, after: []const u8, name: []const u8, args: []const u8) bool {
    const prior = object(a, before) orelse return false;
    const now = object(a, after) orelse return false;
    for ([_][]const u8{ "app", "title" }) |key| {
        const prev = str(prior, key) orelse return false;
        if (prev.len == 0 or !eq(prev, str(now, key) orelse return false)) return false;
    }
    if (str(prior, "window_identity")) |window| {
        if (!eq(window, str(now, "window_identity") orelse return false)) return false;
    }
    const params = object(a, args) orelse return false;
    const target = gate.parseTarget(str(params, "target") orelse return false) orelse return false;
    for (rows(prior) orelse return false) |v| {
        if (v != .object) continue;
        const id = v.object.get("id") orelse continue;
        if (id != .integer or id.integer != target) continue;
        const label = str(v.object, "title") orelse return false;
        const role = str(v.object, "role") orelse return false;
        if (label.len == 0 or role.len == 0) return false;
        const old = unique(prior, label, role) orelse return false;
        const new = unique(now, label, role) orelse return false;
        if (eq(name, "ui_set_value") or eq(name, "ui_select")) {
            const desired = str(params, if (eq(name, "ui_select")) "option" else "value") orelse return false;
            return eq(desired, str(new, "value") orelse return false);
        }
        if (eq(name, "ui_toggle")) return (flag(params, "on") orelse return false) == (flag(new, "checked") orelse return false);
        if (eq(name, "ui_expand") or eq(name, "ui_collapse")) return eq(name, "ui_expand") == (flag(new, "expanded") orelse return false);
        if (eq(name, "ui_press") or eq(name, "ui_click")) {
            for ([_][]const u8{ "expanded", "selected", "checked" }) |key| {
                const was = flag(old, key) orelse continue;
                if ((flag(new, key) orelse continue) != was) return true;
            }
        }
        return false;
    }
    return false;
}

test "discovery requires a unique bound control and its requested value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before =
        \\{"app":"V","title":"Y","elements":[{"id":53,"title":"Ω","role":"picker","value":"a"}]}
    ;
    const args =
        \\{"target":"#53","option":"b"}
    ;
    const after =
        \\{"app":"V","title":"Y","elements":[{"id":7,"title":"Ω","role":"picker","value":"b"}]}
    ;
    try std.testing.expect(confirmed(a, before, after, "ui_select", args));
    for ([_][]const u8{
        \\{"app":"V","title":"Y","text":"updated","elements":[{"id":53,"title":"Ω","role":"picker","value":"a"},{"id":8,"title":"Other","role":"picker","value":"b"}]}
        ,
        \\{"app":"V","title":"Z","elements":[{"id":53,"title":"Ω","role":"picker","value":"b"}]}
        ,
        \\{"app":"V","title":"Y","elements":[{"id":53,"title":"Ω","role":"picker","value":"b"},{"id":1,"title":"Ω","role":"picker","value":"a"}]}
        ,
    }) |different| try std.testing.expect(!confirmed(a, before, different, "ui_select", args));
}
