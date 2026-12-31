//! Pure parsers for provider model-list responses.
//!
//! Both supported shapes are `{"data":[{...}]}`:
//! - OpenAI-compatible: `{"data":[{"id":"...","owned_by":"..."}]}`
//! - Anthropic: `{"data":[{"id":"...","display_name":"...","created_at":"..."}]}`
//!
//! Returned `ModelInfo` values own their strings with the allocator passed to
//! the parser; `freeModels` releases them. Entries without a non-empty `id`
//! are skipped, results are sorted by `id`, duplicates are merged, and the
//! list is capped at `max_models`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json_util = @import("json_util.zig");

pub const ProviderKind = enum { openai_compatible, anthropic };

pub const ModelInfo = struct {
    id: []const u8,
    display_name: ?[]const u8 = null,
    owned_by: ?[]const u8 = null,
};

/// Upper bound on models returned for one discovery call.
pub const max_models: usize = 500;

pub const ParseError = error{InvalidJson} || Allocator.Error;

pub fn parseModels(kind: ProviderKind, alloc: Allocator, body: []const u8) ParseError![]ModelInfo {
    return switch (kind) {
        .openai_compatible => parseOpenAiModels(alloc, body),
        .anthropic => parseAnthropicModels(alloc, body),
    };
}

pub fn parseOpenAiModels(alloc: Allocator, body: []const u8) ParseError![]ModelInfo {
    return parseModelList(alloc, body);
}

pub fn parseAnthropicModels(alloc: Allocator, body: []const u8) ParseError![]ModelInfo {
    return parseModelList(alloc, body);
}

fn freeModel(alloc: Allocator, info: ModelInfo) void {
    alloc.free(info.id);
    if (info.display_name) |name| alloc.free(name);
    if (info.owned_by) |owner| alloc.free(owner);
}

/// Frees a list returned by `parseModels` and its strings.
pub fn freeModels(alloc: Allocator, models: []ModelInfo) void {
    for (models) |info| freeModel(alloc, info);
    alloc.free(models);
}

fn lessById(_: void, a: ModelInfo, b: ModelInfo) bool {
    return std.mem.order(u8, a.id, b.id) == .lt;
}

// Both shapes share the data[].id envelope; optional metadata fields
// (`display_name`, `owned_by`) are read whenever present, whichever provider
// produced the list.
fn parseModelList(alloc: Allocator, body: []const u8) ParseError![]ModelInfo {
    var parsed = try json_util.parse(alloc, body);
    defer parsed.deinit();

    const root = json_util.asObject(parsed.value) orelse return error.InvalidJson;
    const data_value = root.get("data") orelse return alloc.alloc(ModelInfo, 0);
    const data = switch (data_value) {
        .array => |arr| arr.items,
        else => return error.InvalidJson,
    };

    var list: std.ArrayList(ModelInfo) = .empty;
    errdefer {
        for (list.items) |info| freeModel(alloc, info);
        list.deinit(alloc);
    }

    for (data) |entry| {
        const obj = json_util.asObject(entry) orelse continue;
        const id = json_util.getNonEmptyString(obj, "id") orelse continue;

        var info = ModelInfo{ .id = try alloc.dupe(u8, id) };
        errdefer alloc.free(info.id);
        if (try json_util.dupeNonEmpty(alloc, json_util.getString(obj, "display_name"))) |name| {
            info.display_name = name;
        }
        errdefer if (info.display_name) |name| alloc.free(name);
        if (try json_util.dupeNonEmpty(alloc, json_util.getString(obj, "owned_by"))) |owner| {
            info.owned_by = owner;
        }
        errdefer if (info.owned_by) |owner| alloc.free(owner);
        try list.append(alloc, info);
    }

    std.mem.sort(ModelInfo, list.items, {}, lessById);

    // Merge duplicates in place; the first (arbitrary among equals) entry is
    // kept and pulls in optional metadata the others carry.
    if (list.items.len > 1) {
        var write: usize = 1;
        for (list.items[1..]) |cur| {
            const prev = &list.items[write - 1];
            if (std.mem.eql(u8, prev.id, cur.id)) {
                if (prev.display_name == null and cur.display_name != null) {
                    prev.display_name = cur.display_name;
                } else if (cur.display_name) |name| {
                    alloc.free(name);
                }
                if (prev.owned_by == null and cur.owned_by != null) {
                    prev.owned_by = cur.owned_by;
                } else if (cur.owned_by) |owner| {
                    alloc.free(owner);
                }
                alloc.free(cur.id);
            } else {
                list.items[write] = cur;
                write += 1;
            }
        }
        list.items.len = write;
    }

    if (list.items.len > max_models) {
        for (list.items[max_models..]) |info| freeModel(alloc, info);
        list.items.len = max_models;
    }

    return list.toOwnedSlice(alloc);
}

/// First model whose id starts with `prefix`, or null. With an empty prefix
/// this is the lexicographically first model.
pub fn findByPrefix(models: []const ModelInfo, prefix: []const u8) ?ModelInfo {
    for (models) |info| {
        if (std.mem.startsWith(u8, info.id, prefix)) return info;
    }
    return null;
}

/// Returns a freshly allocated, id-sorted slice with `preferred` moved to the
/// front when present. The `ModelInfo` entries borrow their strings from
/// `models`; free only the returned slice.
pub fn defaultSorted(alloc: Allocator, models: []const ModelInfo, preferred: ?[]const u8) Allocator.Error![]ModelInfo {
    const out = try alloc.dupe(ModelInfo, models);
    std.mem.sort(ModelInfo, out, {}, lessById);
    if (preferred) |want| {
        for (out, 0..) |info, i| {
            if (std.mem.eql(u8, info.id, want)) {
                const chosen = out[i];
                if (i > 0) {
                    std.mem.copyBackwards(ModelInfo, out[1 .. i + 1], out[0..i]);
                    out[0] = chosen;
                }
                break;
            }
        }
    }
    return out;
}

const openai_sample =
    \\{"object":"list","data":[
    \\  {"id":"gpt-4o-mini","object":"model","owned_by":"system"},
    \\  {"id":"gpt-4.1","object":"model","owned_by":"openai"},
    \\  {"id":"gpt-4o-mini","object":"model"},
    \\  {"id":"","object":"model"},
    \\  {"object":"model"},
    \\  "not-an-object",
    \\  {"id":"o3","owned_by":"openai"}
    \\]}
;

test "parseOpenAiModels sorts, dedupes, ignores junk and keeps metadata" {
    const alloc = std.testing.allocator;
    const models = try parseOpenAiModels(alloc, openai_sample);
    defer freeModels(alloc, models);

    try std.testing.expectEqual(@as(usize, 3), models.len);
    try std.testing.expectEqualStrings("gpt-4.1", models[0].id);
    try std.testing.expectEqualStrings("openai", models[0].owned_by.?);
    try std.testing.expect(models[0].display_name == null);
    try std.testing.expectEqualStrings("gpt-4o-mini", models[1].id);
    try std.testing.expectEqualStrings("system", models[1].owned_by.?);
    try std.testing.expectEqualStrings("o3", models[2].id);
}

const anthropic_sample =
    \\{"data":[
    \\  {"type":"model","id":"claude-sonnet-4","display_name":"Sonnet 4","created_at":"2025-05-14T00:00:00Z"},
    \\  {"type":"model","id":"claude-haiku-4","display_name":"Haiku 4","created_at":"2025-10-01T00:00:00Z"},
    \\  {"type":"model","id":"claude-sonnet-4"}
    \\],"has_more":false,"first_id":"claude-haiku-4","last_id":"claude-sonnet-4"}
;

test "parseAnthropicModels reads display_name and tolerates missing fields" {
    const alloc = std.testing.allocator;
    const models = try parseAnthropicModels(alloc, anthropic_sample);
    defer freeModels(alloc, models);

    try std.testing.expectEqual(@as(usize, 2), models.len);
    try std.testing.expectEqualStrings("claude-haiku-4", models[0].id);
    try std.testing.expectEqualStrings("Haiku 4", models[0].display_name.?);
    try std.testing.expectEqualStrings("claude-sonnet-4", models[1].id);
    try std.testing.expectEqualStrings("Sonnet 4", models[1].display_name.?);

    const missing = try parseAnthropicModels(alloc, "{\"data\":[{\"id\":\"m1\"},{\"id\":\"m2\",\"display_name\":\"\"},{\"id\":\"m0\",\"display_name\":\"Zero\"}]}");
    defer freeModels(alloc, missing);
    try std.testing.expectEqual(@as(usize, 3), missing.len);
    try std.testing.expectEqualStrings("m0", missing[0].id);
    try std.testing.expectEqualStrings("Zero", missing[0].display_name.?);
    try std.testing.expect(missing[1].display_name == null);
    try std.testing.expect(missing[2].display_name == null);
}

test "parseModels dispatches by provider kind" {
    const alloc = std.testing.allocator;
    const openai = try parseModels(.openai_compatible, alloc, "{\"data\":[{\"id\":\"b\"},{\"id\":\"a\"}]}");
    defer freeModels(alloc, openai);
    try std.testing.expectEqualStrings("a", openai[0].id);

    const anthropic = try parseModels(.anthropic, alloc, "{\"data\":[{\"id\":\"c\",\"display_name\":\"C\"}]}");
    defer freeModels(alloc, anthropic);
    try std.testing.expectEqualStrings("C", anthropic[0].display_name.?);
}

test "invalid JSON and bad envelopes return InvalidJson" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidJson, parseOpenAiModels(alloc, "not json"));
    try std.testing.expectError(error.InvalidJson, parseOpenAiModels(alloc, ""));
    try std.testing.expectError(error.InvalidJson, parseOpenAiModels(alloc, "[1,2,3]"));
    try std.testing.expectError(error.InvalidJson, parseOpenAiModels(alloc, "{\"data\":\"nope\"}"));
    try std.testing.expectError(error.InvalidJson, parseAnthropicModels(alloc, "{\"data\":{}}"));
}

test "missing or empty data yields an empty owned list" {
    const alloc = std.testing.allocator;
    const no_data = try parseOpenAiModels(alloc, "{\"object\":\"list\"}");
    defer freeModels(alloc, no_data);
    try std.testing.expectEqual(@as(usize, 0), no_data.len);

    const empty = try parseOpenAiModels(alloc, "{\"data\":[]}");
    defer freeModels(alloc, empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "model list is capped at 500 after sorting and deduping" {
    const alloc = std.testing.allocator;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    try body.appendSlice(alloc, "{\"data\":[");
    var i: usize = 0;
    var buf: [64]u8 = undefined;
    while (i < 620) : (i += 1) {
        if (i > 0) try body.append(alloc, ',');
        const piece = try std.fmt.bufPrint(&buf, "{{\"id\":\"m-{d:0>4}\"}}", .{i});
        try body.appendSlice(alloc, piece);
    }
    try body.appendSlice(alloc, "]}");

    const models = try parseOpenAiModels(alloc, body.items);
    defer freeModels(alloc, models);
    try std.testing.expectEqual(max_models, models.len);
    try std.testing.expectEqualStrings("m-0000", models[0].id);
    try std.testing.expectEqualStrings("m-0499", models[499].id);
}

test "findByPrefix and defaultSorted" {
    const alloc = std.testing.allocator;
    const models = try parseOpenAiModels(alloc, openai_sample);
    defer freeModels(alloc, models);

    const mini = findByPrefix(models, "gpt-4o").?;
    try std.testing.expectEqualStrings("gpt-4o-mini", mini.id);
    try std.testing.expect(findByPrefix(models, "nope") == null);
    try std.testing.expectEqualStrings("gpt-4.1", findByPrefix(models, "").?.id);

    const sorted = try defaultSorted(alloc, models, "o3");
    defer alloc.free(sorted);
    try std.testing.expectEqualStrings("o3", sorted[0].id);
    try std.testing.expectEqualStrings("gpt-4.1", sorted[1].id);
    try std.testing.expectEqualStrings("gpt-4o-mini", sorted[2].id);

    const unchanged = try defaultSorted(alloc, models, "does-not-exist");
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings("gpt-4.1", unchanged[0].id);

    const unsorted = try defaultSorted(alloc, models, null);
    defer alloc.free(unsorted);
    try std.testing.expectEqualStrings("gpt-4.1", unsorted[0].id);
}
