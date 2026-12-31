//! Small JSON string builder shared by the protocol, providers and catalog.
//! Events and request bodies use predictable key order and one escaping
//! implementation so tests can compare exact bytes where useful.

const std = @import("std");
const Allocator = std.mem.Allocator;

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

pub const Builder = struct {
    gpa: Allocator,
    list: std.ArrayList(u8) = .empty,

    pub fn init(gpa: Allocator) Builder {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Builder) void {
        self.list.deinit(self.gpa);
    }

    pub fn add(self: *Builder, s: []const u8) !void {
        try self.list.appendSlice(self.gpa, s);
    }

    pub fn byte(self: *Builder, c: u8) !void {
        try self.list.append(self.gpa, c);
    }

    pub fn str(self: *Builder, s: []const u8) !void {
        try writeJsonString(&self.list, self.gpa, s);
    }

    pub fn key(self: *Builder, k: []const u8) !void {
        try self.str(k);
        try self.byte(':');
    }

    pub fn fieldStr(self: *Builder, k: []const u8, v: []const u8) !void {
        try self.key(k);
        try self.str(v);
    }

    pub fn fieldRaw(self: *Builder, k: []const u8, raw: []const u8) !void {
        try self.key(k);
        try self.add(raw);
    }

    pub fn fieldBool(self: *Builder, k: []const u8, v: bool) !void {
        try self.key(k);
        try self.add(if (v) "true" else "false");
    }

    pub fn fieldInt(self: *Builder, k: []const u8, v: anytype) !void {
        try self.key(k);
        try self.list.print(self.gpa, "{d}", .{v});
    }

    /// The caller owns the returned slice.
    pub fn finish(self: *Builder) ![]u8 {
        return self.list.toOwnedSlice(self.gpa);
    }
};

test "builder escapes and nests raw values" {
    const gpa = std.testing.allocator;
    var b = Builder.init(gpa);
    defer b.deinit();
    try b.byte('{');
    try b.fieldStr("a", "x\"y\n");
    try b.byte(',');
    try b.fieldBool("b", true);
    try b.byte(',');
    try b.fieldRaw("c", "[1,2]");
    try b.byte('}');
    const out = try b.finish();
    defer gpa.free(out);
    try std.testing.expectEqualStrings("{\"a\":\"x\\\"y\\n\",\"b\":true,\"c\":[1,2]}", out);
}
