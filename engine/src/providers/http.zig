//! HTTPS JSON POST with a streamed line-by-line response body, built on
//! std.http.Client. Remote endpoints must be HTTPS; loopback may be HTTP.

const std = @import("std");
const types = @import("types.zig");

/// Returns true when `base_url` is something the engine may send requests to:
/// empty (provider default), https:// anywhere, or http:// on loopback.
pub fn validateBaseUrl(base_url: []const u8) bool {
    if (base_url.len == 0) return true;
    for (base_url) |c| {
        if (c <= 0x20 or c == 0x7f) return false;
    }
    const uri = std.Uri.parse(base_url) catch return false;
    if (uri.host == null) return false;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return true;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
        var host_buf: [256]u8 = undefined;
        const host = uriHost(uri, &host_buf) orelse return false;
        return isLoopbackHost(host);
    }
    return false;
}

fn uriHost(uri: std.Uri, buf: []u8) ?[]const u8 {
    const host = uri.host orelse return null;
    return switch (host) {
        .raw => |raw| raw,
        .percent_encoded => host.toRaw(buf) catch null,
    };
}

pub fn isLoopbackHost(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (std.mem.eql(u8, host, "127.0.0.1")) return true;
    if (std.mem.eql(u8, host, "::1")) return true;
    if (std.mem.eql(u8, host, "[::1]")) return true;
    return false;
}

/// Checks the route-specific configuration rules before any request is made.
/// The mock route never needs a key, model or URL.
pub fn validateConfig(config: types.Config) types.Error!void {
    switch (config.kind) {
        .mock, .codex, .claude, .opencode => return,
        .openai, .anthropic => {},
    }
    if (!validateBaseUrl(config.base_url)) return error.BadConfig;
    if (config.api_key.len == 0) return error.MissingKey;
    for (config.api_key) |c| {
        if (c == '\r' or c == '\n' or c == 0) return error.BadConfig;
    }
    if (std.mem.trim(u8, config.model, " \t\r\n").len == 0) return error.BadConfig;
}

fn mapError(err: anyerror) types.Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (err == error.Canceled) return error.Cancelled;
    if (err == error.Timeout) return error.Timeout;
    return error.Unreachable;
}

/// POSTs `body` to `url` and passes each response line (without the trailing
/// newline or CR) to `sink.on_line`. Cancellation is checked between lines.
pub fn postJsonStream(
    client: *std.http.Client,
    url: []const u8,
    headers: []const std.http.Header,
    body: []const u8,
    cancel_ctx: ?*anyopaque,
    should_cancel: types.CancelFn,
    sink: types.Sink,
) types.Error!void {
    if (should_cancel(cancel_ctx)) return error.Cancelled;

    const uri = std.Uri.parse(url) catch return error.BadConfig;

    var req = client.request(.POST, uri, .{
        .redirect_behavior = .not_allowed,
        .keep_alive = false,
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = headers,
    }) catch |err| return mapError(err);
    defer req.deinit();

    req.transfer_encoding = .{ .content_length = body.len };
    var body_buf: [4096]u8 = undefined;
    var bw = req.sendBodyUnflushed(&body_buf) catch |err| return mapError(err);
    bw.writer.writeAll(body) catch return error.Unreachable;
    bw.end() catch return error.Unreachable;
    req.connection.?.flush() catch return error.Unreachable;

    if (should_cancel(cancel_ctx)) return error.Cancelled;

    var redirect_buf: [0]u8 = .{};
    var resp = req.receiveHead(&redirect_buf) catch |err| return mapError(err);
    if (resp.head.status.class() != .success) {
        return switch (resp.head.status.class()) {
            .client_error => if (resp.head.status == .too_many_requests or resp.head.status == .request_timeout) error.Timeout else error.ProviderError,
            else => error.ProviderError,
        };
    }
    if (resp.head.content_encoding != .identity) return error.ProviderError;

    var transfer_buf: [64]u8 = undefined;
    const reader = resp.reader(&transfer_buf);
    while (true) {
        if (should_cancel(cancel_ctx)) return error.Cancelled;
        const raw = reader.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => return error.ProviderError,
            error.ReadFailed => return error.Unreachable,
        } orelse break;
        const line = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
        try sink.on_line(sink.ctx, line);
    }
    if (should_cancel(cancel_ctx)) return error.Cancelled;
}

test "base url validation allows https and loopback http only" {
    try std.testing.expect(validateBaseUrl(""));
    try std.testing.expect(validateBaseUrl("https://api.openai.com/v1"));
    try std.testing.expect(validateBaseUrl("https://example.test:8443/v1"));
    try std.testing.expect(validateBaseUrl("http://127.0.0.1:11434/v1"));
    try std.testing.expect(validateBaseUrl("http://localhost:1234/v1"));
    try std.testing.expect(validateBaseUrl("http://[::1]:8080/v1"));
    try std.testing.expect(validateBaseUrl("http://LOCALHOST:1234"));

    try std.testing.expect(!validateBaseUrl("http://api.openai.com/v1"));
    try std.testing.expect(!validateBaseUrl("http://192.168.1.10:8000/v1"));
    try std.testing.expect(!validateBaseUrl("ftp://example.com"));
    try std.testing.expect(!validateBaseUrl("api.openai.com/v1"));
    try std.testing.expect(!validateBaseUrl("https://"));
    try std.testing.expect(!validateBaseUrl("https://example.com/v1\r\nX: y"));
}

test "config validation enforces key, model and url per route" {
    const base: types.Config = .{ .kind = .openai };
    try std.testing.expectError(error.MissingKey, validateConfig(base));
    try std.testing.expectError(error.MissingKey, validateConfig(.{ .kind = .anthropic, .model = "m" }));
    try std.testing.expectError(error.BadConfig, validateConfig(.{ .kind = .openai, .api_key = "k", .model = "  " }));
    try std.testing.expectError(error.BadConfig, validateConfig(.{ .kind = .openai, .api_key = "k", .model = "m", .base_url = "http://remote.example/v1" }));
    try std.testing.expectError(error.BadConfig, validateConfig(.{ .kind = .openai, .api_key = "k\r\nx", .model = "m" }));
    try validateConfig(.{ .kind = .openai, .api_key = "k", .model = "m" });
    try validateConfig(.{ .kind = .openai, .api_key = "k", .model = "m", .base_url = "http://127.0.0.1:1234/v1" });
    try validateConfig(.{ .kind = .mock });
}
