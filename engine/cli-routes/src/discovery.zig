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

pub const ProviderKind = enum { openai_compatible, anthropic, gemini };

/// Transport a route speaks. The CLI profiles share one adapter per protocol.
pub const CliProtocol = enum {
    none,
    app_server,
    stream_json,
    acp,

    pub fn name(self: CliProtocol) []const u8 {
        return switch (self) {
            .none => "",
            .app_server => "app-server",
            .stream_json => "stream-json",
            .acp => "acp",
        };
    }

    pub fn fromName(text: []const u8) ?CliProtocol {
        if (std.mem.eql(u8, text, "app-server")) return .app_server;
        if (std.mem.eql(u8, text, "stream-json")) return .stream_json;
        if (std.mem.eql(u8, text, "acp")) return .acp;
        if (std.mem.eql(u8, text, "none")) return .none;
        return null;
    }
};

pub const RouteKind = enum { api, cli, local };

/// How a route can take part in Mac desktop-tool calls.
/// - `full`: the adapter can carry a complete structured tool request from the
///   model back through the engine gate and return the result in the same turn.
/// - `text_only`: the route runs the CLI's own tools, but cannot delegate a
///   Mac catalog action; no tool request is interpreted from its output.
/// - `none`: no tool use at all.
pub const DesktopTools = enum { full, text_only, none };

pub const Capabilities = struct {
    /// Image input to the model.
    images: bool,
    /// Function/tool calling in general.
    tools: bool,
    /// Mac desktop catalog delegation.
    desktop_tools: DesktopTools,
};

/// How much evidence exists for a route. `tested_adapter` means the adapter
/// (request/streaming or CLI protocol) is covered by automated tests against
/// local fixtures; live services and CLIs remain unverified until exercised.
pub const Verification = enum { tested_adapter, local_mock, generic_unverified };

/// Static, pure route metadata. The engine and the app both derive readiness
/// from this table; nothing here touches the network or spawns a process.
pub const RouteInfo = struct {
    id: []const u8,
    kind: RouteKind,
    /// Default CLI executable name for CLI routes (also the command to look up).
    command: []const u8 = "",
    cli_protocol: CliProtocol = .none,
    requires_key: bool,
    requires_model: bool,
    default_base_url: []const u8 = "",
    model_placeholder: []const u8 = "",
    verification: Verification,
    capabilities: Capabilities,
};

pub const routes = [_]RouteInfo{
    .{
        .id = "openai",
        .kind = .api,
        .requires_key = true,
        .requires_model = true,
        .default_base_url = "https://api.openai.com/v1",
        .model_placeholder = "gpt-4.1-mini",
        .verification = .tested_adapter,
        .capabilities = .{ .images = true, .tools = true, .desktop_tools = .full },
    },
    .{
        .id = "anthropic",
        .kind = .api,
        .requires_key = true,
        .requires_model = true,
        .default_base_url = "https://api.anthropic.com",
        .model_placeholder = "claude-sonnet-4",
        .verification = .tested_adapter,
        .capabilities = .{ .images = true, .tools = true, .desktop_tools = .full },
    },
    .{
        .id = "gemini",
        .kind = .api,
        .requires_key = true,
        .requires_model = true,
        .default_base_url = "https://generativelanguage.googleapis.com/v1beta",
        .model_placeholder = "gemini-2.5-flash",
        .verification = .tested_adapter,
        .capabilities = .{ .images = true, .tools = true, .desktop_tools = .full },
    },
    .{
        .id = "grok",
        .kind = .api,
        .requires_key = true,
        .requires_model = true,
        .default_base_url = "https://api.x.ai/v1",
        .model_placeholder = "grok-4",
        .verification = .tested_adapter,
        .capabilities = .{ .images = true, .tools = true, .desktop_tools = .full },
    },
    .{
        .id = "mock",
        .kind = .local,
        .requires_key = false,
        .requires_model = false,
        .verification = .local_mock,
        .capabilities = .{ .images = false, .tools = true, .desktop_tools = .full },
    },
    .{
        .id = "codex",
        .kind = .cli,
        .command = "codex",
        .cli_protocol = .app_server,
        .requires_key = false,
        .requires_model = false,
        .model_placeholder = "CLI default",
        .verification = .tested_adapter,
        .capabilities = .{ .images = false, .tools = true, .desktop_tools = .full },
    },
    .{
        .id = "claude",
        .kind = .cli,
        .command = "claude",
        .cli_protocol = .stream_json,
        .requires_key = false,
        .requires_model = false,
        .model_placeholder = "CLI default",
        .verification = .tested_adapter,
        .capabilities = .{ .images = false, .tools = true, .desktop_tools = .full },
    },
    .{
        .id = "opencode",
        .kind = .cli,
        .command = "opencode",
        .cli_protocol = .acp,
        .requires_key = false,
        .requires_model = false,
        .model_placeholder = "CLI default",
        .verification = .tested_adapter,
        .capabilities = .{ .images = false, .tools = true, .desktop_tools = .full },
    },
    .{
        .id = "cursor",
        .kind = .cli,
        .command = "cursor-agent",
        .cli_protocol = .stream_json,
        .requires_key = false,
        .requires_model = false,
        .model_placeholder = "CLI default",
        .verification = .generic_unverified,
        .capabilities = .{ .images = false, .tools = false, .desktop_tools = .text_only },
    },
    .{
        .id = "kiro",
        .kind = .cli,
        .command = "kiro-cli",
        .cli_protocol = .acp,
        .requires_key = false,
        .requires_model = false,
        .model_placeholder = "CLI default",
        .verification = .generic_unverified,
        .capabilities = .{ .images = false, .tools = false, .desktop_tools = .text_only },
    },
    .{
        .id = "antigravity",
        .kind = .cli,
        .command = "antigravity",
        .cli_protocol = .acp,
        .requires_key = false,
        .requires_model = false,
        .model_placeholder = "CLI default",
        .verification = .generic_unverified,
        .capabilities = .{ .images = false, .tools = false, .desktop_tools = .text_only },
    },
    .{
        .id = "pi",
        .kind = .cli,
        .command = "pi",
        .cli_protocol = .stream_json,
        .requires_key = false,
        .requires_model = false,
        .model_placeholder = "CLI default",
        .verification = .generic_unverified,
        .capabilities = .{ .images = false, .tools = false, .desktop_tools = .text_only },
    },
    .{
        .id = "freebuff",
        .kind = .cli,
        .command = "freebuff",
        .cli_protocol = .stream_json,
        .requires_key = false,
        .requires_model = false,
        .model_placeholder = "CLI default",
        .verification = .generic_unverified,
        .capabilities = .{ .images = false, .tools = false, .desktop_tools = .text_only },
    },
};

pub fn findRoute(id: []const u8) ?*const RouteInfo {
    for (&routes) |*route| {
        if (std.mem.eql(u8, route.id, id)) return route;
    }
    return null;
}

/// Argument tail passed to a CLI child for a protocol. The executable itself
/// is the route command (or the user's command override).
pub fn defaultCliArgs(protocol: CliProtocol) []const []const u8 {
    return switch (protocol) {
        .app_server => &.{"app-server"},
        .acp => &.{"acp"},
        .stream_json => &.{ "-p", "--input-format", "stream-json", "--output-format", "stream-json" },
        .none => &.{},
    };
}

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
        .gemini => parseGeminiModels(alloc, body),
    };
}

pub fn parseOpenAiModels(alloc: Allocator, body: []const u8) ParseError![]ModelInfo {
    return parseModelList(alloc, body);
}

pub fn parseAnthropicModels(alloc: Allocator, body: []const u8) ParseError![]ModelInfo {
    return parseModelList(alloc, body);
}

/// Gemini `models.list` shape: `{"models":[{"name":"models/gemini-2.5-pro",
/// "displayName":"Gemini 2.5 Pro", ...}]}`. The `models/` prefix is stripped
/// from the id so it can be used directly in a model field.
pub fn parseGeminiModels(alloc: Allocator, body: []const u8) ParseError![]ModelInfo {
    var parsed = try json_util.parse(alloc, body);
    defer parsed.deinit();

    const root = json_util.asObject(parsed.value) orelse return error.InvalidJson;
    const data_value = root.get("models") orelse return alloc.alloc(ModelInfo, 0);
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
        const raw_name = json_util.getNonEmptyString(obj, "name") orelse continue;
        const id = if (std.mem.startsWith(u8, raw_name, "models/")) raw_name["models/".len..] else raw_name;
        if (id.len == 0) continue;
        var info = ModelInfo{ .id = try alloc.dupe(u8, id) };
        errdefer alloc.free(info.id);
        if (try json_util.dupeNonEmpty(alloc, json_util.getString(obj, "displayName"))) |name| {
            info.display_name = name;
        }
        errdefer if (info.display_name) |name| alloc.free(name);
        try list.append(alloc, info);
    }

    std.mem.sort(ModelInfo, list.items, {}, lessById);
    if (list.items.len > max_models) {
        for (list.items[max_models..]) |info| freeModel(alloc, info);
        list.items.len = max_models;
    }
    return list.toOwnedSlice(alloc);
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

test "parseGeminiModels strips the models prefix and reads displayName" {
    const alloc = std.testing.allocator;
    const body =
        \\{"models":[
        \\  {"name":"models/gemini-2.5-pro","displayName":"Gemini 2.5 Pro"},
        \\  {"name":"models/gemini-2.5-flash","displayName":"Gemini 2.5 Flash"},
        \\  {"name":"models/zeta"},
        \\  {"name":"models/"}
        \\]}
    ;
    const models = try parseGeminiModels(alloc, body);
    defer freeModels(alloc, models);
    try std.testing.expectEqual(@as(usize, 3), models.len);
    try std.testing.expectEqualStrings("gemini-2.5-flash", models[0].id);
    try std.testing.expectEqualStrings("Gemini 2.5 Flash", models[0].display_name.?);
    try std.testing.expectEqualStrings("gemini-2.5-pro", models[1].id);
    try std.testing.expectEqualStrings("zeta", models[2].id);
    try std.testing.expect(models[2].display_name == null);

    try std.testing.expectError(error.InvalidJson, parseGeminiModels(alloc, "nope"));
    try std.testing.expectError(error.InvalidJson, parseGeminiModels(alloc, "{\"models\":{}}"));
    const none = try parseGeminiModels(alloc, "{}");
    defer freeModels(alloc, none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "route catalog exposes every supported route with truthful capabilities" {
    const expected_ids = [_][]const u8{
        "openai",      "anthropic", "gemini",   "grok",   "mock",
        "codex",       "claude",    "opencode", "cursor", "kiro",
        "antigravity", "pi",        "freebuff",
    };
    try std.testing.expectEqual(expected_ids.len, routes.len);
    for (expected_ids) |id| {
        const info = findRoute(id) orelse return error.MissingRoute;
        try std.testing.expectEqualStrings(id, info.id);
        if (info.kind == .cli) {
            try std.testing.expect(!info.requires_key);
            try std.testing.expect(info.command.len > 0);
            try std.testing.expect(info.cli_protocol != .none);
        }
        if (info.requires_key) try std.testing.expect(info.default_base_url.len > 0);
    }
    try std.testing.expect(findRoute("nope") == null);

    // Tool delegation is only claimed for tested adapters.
    for (routes) |info| {
        if (info.capabilities.desktop_tools == .full) {
            try std.testing.expect(info.verification == .tested_adapter or info.verification == .local_mock);
            try std.testing.expect(info.capabilities.tools);
        }
        if (info.verification == .generic_unverified) {
            try std.testing.expect(info.capabilities.desktop_tools == .text_only);
            try std.testing.expect(!info.capabilities.tools);
        }
    }
    // Explicit values the app mirrors.
    try std.testing.expectEqualStrings("https://api.x.ai/v1", findRoute("grok").?.default_base_url);
    try std.testing.expectEqualStrings("https://generativelanguage.googleapis.com/v1beta", findRoute("gemini").?.default_base_url);
    try std.testing.expectEqual(CliProtocol.app_server, findRoute("codex").?.cli_protocol);
    try std.testing.expectEqual(CliProtocol.stream_json, findRoute("claude").?.cli_protocol);
    try std.testing.expectEqual(CliProtocol.acp, findRoute("opencode").?.cli_protocol);
    try std.testing.expectEqual(CliProtocol.stream_json, findRoute("cursor").?.cli_protocol);
    try std.testing.expectEqual(CliProtocol.acp, findRoute("kiro").?.cli_protocol);
    try std.testing.expectEqual(CliProtocol.acp, findRoute("antigravity").?.cli_protocol);
    try std.testing.expectEqual(CliProtocol.stream_json, findRoute("pi").?.cli_protocol);
    try std.testing.expectEqual(CliProtocol.stream_json, findRoute("freebuff").?.cli_protocol);

    try std.testing.expectEqualStrings("acp", CliProtocol.acp.name());
    try std.testing.expectEqual(CliProtocol.stream_json, CliProtocol.fromName("stream-json").?);
    try std.testing.expect(CliProtocol.fromName("bogus") == null);
    try std.testing.expectEqualStrings("app-server", defaultCliArgs(.app_server)[0]);
    try std.testing.expectEqual(@as(usize, 5), defaultCliArgs(.stream_json).len);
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
