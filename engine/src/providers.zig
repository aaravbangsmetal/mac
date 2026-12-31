//! Provider facade: shared types plus one `stream` function per route.

const std = @import("std");

pub const types = @import("providers/types.zig");
pub const http = @import("providers/http.zig");
pub const openai = @import("providers/openai.zig");
pub const anthropic = @import("providers/anthropic.zig");
pub const mock = @import("providers/mock.zig");
pub const cli = @import("providers/cli.zig");

pub const ProviderKind = types.ProviderKind;
pub const Config = types.Config;
pub const ToolCall = types.ToolCall;
pub const Image = types.Image;
pub const Role = types.Role;
pub const Message = types.Message;
pub const DeltaFn = types.DeltaFn;
pub const CancelFn = types.CancelFn;
pub const Context = types.Context;
pub const Response = types.Response;
pub const Error = types.Error;

pub fn validateConfig(config: Config) Error!void {
    return http.validateConfig(config);
}

/// Test hook: lets session tests script provider replies without touching the
/// network. Null in production.
pub var test_hook: ?*const fn (*const Context) Error!Response = null;

/// Dispatches one streaming model call to the configured route.
pub fn stream(ctx: *const Context) Error!Response {
    if (test_hook) |hook| return hook(ctx);
    return switch (ctx.config.kind) {
        .openai => openai.stream(ctx),
        .anthropic => anthropic.stream(ctx),
        .mock => mock.stream(ctx),
        .codex, .claude, .opencode => cli.stream(ctx),
    };
}
