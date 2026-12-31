//! Pure route readiness model and the `route.ready` event emitted after
//! `configure`. Readiness describes what the route needs and what it can do;
//! executable presence, version and sign-in are probed by the app on demand
//! (the engine never spawns a CLI just to answer configure). No secrets ever
//! appear here: only a `has_key` boolean.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("../json.zig");
const http = @import("http.zig");
const cli_routes = @import("cli_routes");
const discovery = cli_routes.discovery;

pub const Configured = struct {
    base_url: []const u8 = "",
    model: []const u8 = "",
    has_key: bool = false,
};

pub const Readiness = struct {
    id: []const u8,
    kind: discovery.RouteKind,
    command: ?[]const u8,
    cli_protocol: ?[]const u8,
    requires_key: bool,
    requires_model: bool,
    default_base_url: []const u8,
    model_placeholder: []const u8,
    verification: discovery.Verification,
    capabilities: discovery.Capabilities,
    configured: struct {
        base_url_valid: bool,
        has_key: bool,
        has_model: bool,
    },
    ready: bool,
    reason: ?[]const u8,
};

fn kindName(kind: discovery.RouteKind) []const u8 {
    return switch (kind) {
        .api => "api",
        .cli => "cli",
        .local => "local",
    };
}

fn desktopToolsName(value: discovery.DesktopTools) []const u8 {
    return switch (value) {
        .full => "full",
        .text_only => "text_only",
        .none => "none",
    };
}

fn verificationName(value: discovery.Verification) []const u8 {
    return switch (value) {
        .tested_adapter => "tested_adapter",
        .local_mock => "local_mock",
        .generic_unverified => "generic_unverified",
    };
}

fn cliCommandValid(command: []const u8) bool {
    if (command.len == 0) return false;
    for (command) |c| {
        if (c <= 0x20 or c == 0x7f) return false;
    }
    return true;
}

/// Computes readiness for `provider`. Unknown provider ids yield a result
/// with `ready = false` and reason `unknown_provider`.
pub fn compute(provider: []const u8, cfg: Configured) Readiness {
    const info_opt = discovery.findRoute(provider);
    if (info_opt == null) {
        return .{
            .id = provider,
            .kind = .api,
            .command = null,
            .cli_protocol = null,
            .requires_key = false,
            .requires_model = false,
            .default_base_url = "",
            .model_placeholder = "",
            .verification = .generic_unverified,
            .capabilities = .{ .images = false, .tools = false, .desktop_tools = .none },
            .configured = .{
                .base_url_valid = http.validateBaseUrl(cfg.base_url),
                .has_key = cfg.has_key,
                .has_model = std.mem.trim(u8, cfg.model, " \t\r\n").len > 0,
            },
            .ready = false,
            .reason = "unknown_provider",
        };
    }
    const info = info_opt.?;
    const base_url_valid = http.validateBaseUrl(cfg.base_url);
    const has_model = std.mem.trim(u8, cfg.model, " \t\r\n").len > 0;
    const reason: ?[]const u8 = if (!base_url_valid)
        "invalid_base_url"
    else if (info.requires_key and !cfg.has_key)
        "missing_key"
    else if (info.requires_model and !has_model)
        "missing_model"
    else
        null;
    return .{
        .id = info.id,
        .kind = info.kind,
        .command = if (info.kind == .cli) info.command else null,
        .cli_protocol = if (info.kind == .cli) info.cli_protocol.name() else null,
        .requires_key = info.requires_key,
        .requires_model = info.requires_model,
        .default_base_url = info.default_base_url,
        .model_placeholder = info.model_placeholder,
        .verification = info.verification,
        .capabilities = info.capabilities,
        .configured = .{
            .base_url_valid = base_url_valid,
            .has_key = cfg.has_key,
            .has_model = has_model,
        },
        .ready = reason == null,
        .reason = reason,
    };
}

fn writeReadiness(b: *json.Builder, r: Readiness) !void {
    try b.byte('{');
    try b.key("id");
    try b.str(r.id);
    try b.byte(',');
    try b.key("kind");
    try b.str(kindName(r.kind));
    try b.byte(',');
    try b.key("command");
    if (r.command) |c| try b.str(c) else try b.add("null");
    try b.byte(',');
    try b.key("cli_protocol");
    if (r.cli_protocol) |p| {
        if (p.len == 0) try b.add("null") else try b.str(p);
    } else try b.add("null");
    try b.byte(',');
    try b.fieldBool("requires_key", r.requires_key);
    try b.byte(',');
    try b.fieldBool("requires_model", r.requires_model);
    try b.byte(',');
    try b.fieldStr("default_base_url", r.default_base_url);
    try b.byte(',');
    try b.fieldStr("model_placeholder", r.model_placeholder);
    try b.byte(',');
    try b.fieldStr("verification", verificationName(r.verification));
    try b.add(",\"capabilities\":{");
    try b.fieldBool("images", r.capabilities.images);
    try b.byte(',');
    try b.fieldBool("tools", r.capabilities.tools);
    try b.byte(',');
    try b.fieldStr("desktop_tools", desktopToolsName(r.capabilities.desktop_tools));
    try b.add("},\"configured\":{");
    try b.fieldBool("base_url_valid", r.configured.base_url_valid);
    try b.byte(',');
    try b.fieldBool("has_key", r.configured.has_key);
    try b.byte(',');
    try b.fieldBool("has_model", r.configured.has_model);
    try b.byte('}');
    try b.byte(',');
    try b.fieldBool("ready", r.ready);
    try b.byte(',');
    try b.key("reason");
    if (r.reason) |reason| try b.str(reason) else try b.add("null");
    try b.byte('}');
}

/// The readiness object on its own, for protocol consumers and checks.
pub fn encodeReadiness(alloc: Allocator, provider: []const u8, cfg: Configured) ![]u8 {
    var b = json.Builder.init(alloc);
    defer b.deinit();
    try writeReadiness(&b, compute(provider, cfg));
    return b.finish();
}

/// Engine -> app event emitted right after `configured`:
/// `{"type":"route.ready","provider":"...","readiness":{...}}`.
pub fn encodeRouteReady(alloc: Allocator, provider: []const u8, cfg: Configured) ![]u8 {
    var b = json.Builder.init(alloc);
    defer b.deinit();
    try b.add("{\"type\":\"route.ready\",\"provider\":");
    try b.str(provider);
    try b.add(",\"readiness\":");
    try writeReadiness(&b, compute(provider, cfg));
    try b.add("}\n");
    return b.finish();
}

/// Default base URL for an API route id (used by the routing wrapper when a
/// fallback has no explicit endpoint). Empty for non-API routes.
pub fn defaultBaseUrl(provider: []const u8) []const u8 {
    const info = discovery.findRoute(provider) orelse return "";
    return info.default_base_url;
}

// --- tests ------------------------------------------------------------------

test "readiness reports configured API routes and missing fields" {
    const gpa = std.testing.allocator;

    const missing = try encodeReadiness(gpa, "openai", .{ .model = "gpt-4.1-mini" });
    defer gpa.free(missing);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, missing, .{});
    defer parsed.deinit();
    var root = parsed.value.object;
    try std.testing.expectEqualStrings("openai", root.get("id").?.string);
    try std.testing.expectEqualStrings("api", root.get("kind").?.string);
    try std.testing.expect(root.get("command").? == .null);
    try std.testing.expect(root.get("cli_protocol").? == .null);
    try std.testing.expect(root.get("requires_key").?.bool);
    try std.testing.expect(root.get("requires_model").?.bool);
    try std.testing.expectEqualStrings("https://api.openai.com/v1", root.get("default_base_url").?.string);
    try std.testing.expectEqualStrings("gpt-4.1-mini", root.get("model_placeholder").?.string);
    try std.testing.expect(!root.get("ready").?.bool);
    try std.testing.expectEqualStrings("missing_key", root.get("reason").?.string);
    const caps = root.get("capabilities").?.object;
    try std.testing.expect(caps.get("images").?.bool);
    try std.testing.expect(caps.get("tools").?.bool);
    try std.testing.expectEqualStrings("full", caps.get("desktop_tools").?.string);
    try std.testing.expect(root.get("configured").?.object.get("base_url_valid").?.bool);
    try std.testing.expect(!root.get("configured").?.object.get("has_key").?.bool);

    const ready = try encodeReadiness(gpa, "gemini", .{ .model = "gemini-2.5-flash", .has_key = true });
    defer gpa.free(ready);
    var parsed_ready = try std.json.parseFromSlice(std.json.Value, gpa, ready, .{});
    defer parsed_ready.deinit();
    try std.testing.expect(parsed_ready.value.object.get("ready").?.bool);
    try std.testing.expect(parsed_ready.value.object.get("reason").? == .null);
    try std.testing.expectEqualStrings(
        "https://generativelanguage.googleapis.com/v1beta",
        parsed_ready.value.object.get("default_base_url").?.string,
    );

    const bad_url = try encodeReadiness(gpa, "grok", .{ .model = "grok-4", .has_key = true, .base_url = "http://remote.example/v1" });
    defer gpa.free(bad_url);
    var parsed_bad = try std.json.parseFromSlice(std.json.Value, gpa, bad_url, .{});
    defer parsed_bad.deinit();
    try std.testing.expectEqualStrings("invalid_base_url", parsed_bad.value.object.get("reason").?.string);

    const no_model = try encodeReadiness(gpa, "anthropic", .{ .has_key = true });
    defer gpa.free(no_model);
    var parsed_model = try std.json.parseFromSlice(std.json.Value, gpa, no_model, .{});
    defer parsed_model.deinit();
    try std.testing.expectEqualStrings("missing_model", parsed_model.value.object.get("reason").?.string);
}

test "readiness covers CLI, mock and unknown routes truthfully" {
    const gpa = std.testing.allocator;

    const codex = try encodeReadiness(gpa, "codex", .{});
    defer gpa.free(codex);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, codex, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("cli", root.get("kind").?.string);
    try std.testing.expectEqualStrings("codex", root.get("command").?.string);
    try std.testing.expectEqualStrings("app-server", root.get("cli_protocol").?.string);
    try std.testing.expect(!root.get("requires_key").?.bool);
    try std.testing.expect(!root.get("requires_model").?.bool);
    try std.testing.expect(root.get("ready").?.bool);
    try std.testing.expect(root.get("reason").? == .null);
    try std.testing.expectEqualStrings("full", root.get("capabilities").?.object.get("desktop_tools").?.string);
    try std.testing.expectEqualStrings("tested_adapter", root.get("verification").?.string);

    // Generic CLI profiles are explicitly text-only for Mac tools.
    const cursor = try encodeReadiness(gpa, "cursor", .{});
    defer gpa.free(cursor);
    var parsed_cursor = try std.json.parseFromSlice(std.json.Value, gpa, cursor, .{});
    defer parsed_cursor.deinit();
    const cursor_root = parsed_cursor.value.object;
    try std.testing.expectEqualStrings("cursor-agent", cursor_root.get("command").?.string);
    try std.testing.expectEqualStrings("stream-json", cursor_root.get("cli_protocol").?.string);
    try std.testing.expectEqualStrings("text_only", cursor_root.get("capabilities").?.object.get("desktop_tools").?.string);
    try std.testing.expect(!cursor_root.get("capabilities").?.object.get("tools").?.bool);
    try std.testing.expectEqualStrings("generic_unverified", cursor_root.get("verification").?.string);
    try std.testing.expect(cursor_root.get("ready").?.bool);

    const mock = try encodeReadiness(gpa, "mock", .{});
    defer gpa.free(mock);
    var parsed_mock = try std.json.parseFromSlice(std.json.Value, gpa, mock, .{});
    defer parsed_mock.deinit();
    try std.testing.expectEqualStrings("local", parsed_mock.value.object.get("kind").?.string);
    try std.testing.expect(parsed_mock.value.object.get("ready").?.bool);

    const unknown = try encodeReadiness(gpa, "nope", .{});
    defer gpa.free(unknown);
    var parsed_unknown = try std.json.parseFromSlice(std.json.Value, gpa, unknown, .{});
    defer parsed_unknown.deinit();
    try std.testing.expect(!parsed_unknown.value.object.get("ready").?.bool);
    try std.testing.expectEqualStrings("unknown_provider", parsed_unknown.value.object.get("reason").?.string);
}

test "route.ready event wraps readiness and carries no secret" {
    const gpa = std.testing.allocator;
    const event = try encodeRouteReady(gpa, "grok", .{ .model = "grok-4", .has_key = true });
    defer gpa.free(event);
    try std.testing.expect(std.mem.endsWith(u8, event, "\n"));
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, std.mem.trim(u8, event, "\n"), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("route.ready", root.get("type").?.string);
    try std.testing.expectEqualStrings("grok", root.get("provider").?.string);
    const readiness = root.get("readiness").?.object;
    try std.testing.expect(readiness.get("ready").?.bool);
    try std.testing.expectEqualStrings("https://api.x.ai/v1", readiness.get("default_base_url").?.string);
    try std.testing.expect(std.mem.indexOf(u8, event, "api_key") == null);
    try std.testing.expectEqualStrings("https://api.x.ai/v1", defaultBaseUrl("grok"));
    try std.testing.expectEqualStrings("", defaultBaseUrl("codex"));
}
