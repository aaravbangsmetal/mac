//! Small helpers shared by the CLI-route codecs.
//!
//! Everything here works on `std.json.Value` and never panics on parsed input:
//! malformed JSON is reported as `error.InvalidJson` and missing or wrongly
//! typed fields are reported as `null`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const ParseError = error{InvalidJson} || Allocator.Error;

pub fn trimmed(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

/// Parses a JSON document into a dynamic value. Syntax errors (including
/// trailing garbage) collapse to `error.InvalidJson`; allocation failures
/// propagate unchanged.
pub fn parse(alloc: Allocator, text: []const u8) ParseError!std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, alloc, text, .{
        .duplicate_field_behavior = .use_last,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
}

/// Like `parse`, but blank input yields `null` so callers can treat empty
/// stream lines as ignorable instead of malformed.
pub fn parseTrimmed(alloc: Allocator, text: []const u8) ParseError!?std.json.Parsed(std.json.Value) {
    const t = trimmed(text);
    if (t.len == 0) return null;
    return try parse(alloc, t);
}

pub fn asObject(value: std.json.Value) ?std.json.ObjectMap {
    return switch (value) {
        .object => |obj| obj,
        else => null,
    };
}

pub fn isNull(value: std.json.Value) bool {
    return switch (value) {
        .null => true,
        else => false,
    };
}

pub fn getObject(obj: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const value = obj.get(key) orelse return null;
    return asObject(value);
}

pub fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

pub fn getNonEmptyString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const s = getString(obj, key) orelse return null;
    return if (s.len == 0) null else s;
}

pub fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .bool => |b| b,
        else => null,
    };
}

pub fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .integer => |i| i,
        else => null,
    };
}

pub fn getArray(obj: std.json.ObjectMap, key: []const u8) ?[]const std.json.Value {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .array => |a| a.items,
        else => null,
    };
}

pub fn hasNonNull(obj: std.json.ObjectMap, key: []const u8) bool {
    const value = obj.get(key) orelse return false;
    return !isNull(value);
}

pub fn dupe(alloc: Allocator, s: []const u8) Allocator.Error![]u8 {
    return alloc.dupe(u8, s);
}

pub fn dupeOrEmpty(alloc: Allocator, s: ?[]const u8) Allocator.Error![]u8 {
    return alloc.dupe(u8, s orelse "");
}

/// Duplicates an optional string; an empty string is treated as absent so
/// callers do not carry meaningless empty metadata around.
pub fn dupeNonEmpty(alloc: Allocator, s: ?[]const u8) Allocator.Error!?[]u8 {
    const str = s orelse return null;
    if (str.len == 0) return null;
    return try alloc.dupe(u8, str);
}

/// Serialises a dynamic JSON value back to compact JSON.
pub fn stringify(alloc: Allocator, value: std.json.Value) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(alloc, value, .{});
}

/// Normalises a tool-argument field into a JSON text.
///
/// Protocol fields disagree on the shape: some carry an object, some carry a
/// JSON-encoded string. A string that is already valid JSON is kept verbatim;
/// any other value is encoded as JSON. Missing and `null` inputs become `{}`.
pub fn argumentsFromValue(alloc: Allocator, value: ?std.json.Value) Allocator.Error![]u8 {
    const v = value orelse return alloc.dupe(u8, "{}");
    switch (v) {
        .null => return alloc.dupe(u8, "{}"),
        .string => |s| {
            const t = trimmed(s);
            if (t.len > 0) {
                const valid = std.json.validate(alloc, t) catch return error.OutOfMemory;
                if (valid) return alloc.dupe(u8, t);
            }
            return std.json.Stringify.valueAlloc(alloc, v, .{});
        },
        else => return std.json.Stringify.valueAlloc(alloc, v, .{}),
    }
}

/// Extracts a safe, content-free error code from a JSON-RPC `error` value.
/// Provider messages are deliberately not propagated as codes.
pub fn errorCode(alloc: Allocator, err_value: std.json.Value) Allocator.Error![]u8 {
    switch (err_value) {
        .object => |obj| {
            if (obj.get("code")) |code_value| {
                switch (code_value) {
                    .string => |s| if (s.len > 0) return alloc.dupe(u8, s),
                    .integer => |i| return std.fmt.allocPrint(alloc, "{d}", .{i}),
                    .number_string => |s| if (s.len > 0) return alloc.dupe(u8, s),
                    else => {},
                }
            }
            if (getNonEmptyString(obj, "error_code")) |s| return alloc.dupe(u8, s);
        },
        .string => |s| if (s.len > 0) return alloc.dupe(u8, s),
        else => {},
    }
    return alloc.dupe(u8, "provider_error");
}

/// Formats a JSON-RPC request id (number or string) as an opaque string.
/// Returns null for ids that cannot be represented (objects, arrays, null).
pub fn formatJsonId(alloc: Allocator, value: std.json.Value) Allocator.Error!?[]u8 {
    return switch (value) {
        .string => |s| try alloc.dupe(u8, s),
        .integer => |i| try std.fmt.allocPrint(alloc, "{d}", .{i}),
        .number_string => |s| try alloc.dupe(u8, s),
        .float => |f| try std.fmt.allocPrint(alloc, "{d}", .{f}),
        else => null,
    };
}

test "parse maps syntax errors to InvalidJson" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidJson, parse(alloc, "{not json"));
    try std.testing.expectError(error.InvalidJson, parse(alloc, ""));
    try std.testing.expectError(error.InvalidJson, parse(alloc, "{} trailing"));

    var parsed = (try parseTrimmed(alloc, "  {}  ")).?;
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    try std.testing.expect((try parseTrimmed(alloc, " \r\n")) == null);
}

test "argumentsFromValue normalises objects, encoded strings and junk" {
    const alloc = std.testing.allocator;

    const from_missing = try argumentsFromValue(alloc, null);
    defer alloc.free(from_missing);
    try std.testing.expectEqualStrings("{}", from_missing);

    const from_number = try argumentsFromValue(alloc, .{ .integer = 7 });
    defer alloc.free(from_number);
    try std.testing.expectEqualStrings("7", from_number);

    const from_encoded = try argumentsFromValue(alloc, .{ .string = " {\"x\":1} " });
    defer alloc.free(from_encoded);
    try std.testing.expectEqualStrings("{\"x\":1}", from_encoded);

    const from_plain = try argumentsFromValue(alloc, .{ .string = "ls -la" });
    defer alloc.free(from_plain);
    try std.testing.expectEqualStrings("\"ls -la\"", from_plain);
}

test "errorCode returns codes only, never provider messages" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"message\":\"provider said something private\"}", .{});
    defer parsed.deinit();
    const code = try errorCode(alloc, parsed.value);
    defer alloc.free(code);
    try std.testing.expectEqualStrings("provider_error", code);

    var coded = try std.json.parseFromSlice(std.json.Value, alloc, "{\"code\":-32601,\"message\":\"nope\"}", .{});
    defer coded.deinit();
    const numeric = try errorCode(alloc, coded.value);
    defer alloc.free(numeric);
    try std.testing.expectEqualStrings("-32601", numeric);

    const label = try errorCode(alloc, .{ .string = "rate_limited" });
    defer alloc.free(label);
    try std.testing.expectEqualStrings("rate_limited", label);
}
