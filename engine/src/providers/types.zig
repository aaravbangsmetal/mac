//! Shared provider types: configuration, conversation messages, streaming
//! callback signature and the protocol error codes a provider can produce.

const std = @import("std");
const cli_routes = @import("cli_routes");

pub const FailureKind = cli_routes.routing.FailureKind;
pub const CliProtocol = cli_routes.discovery.CliProtocol;

pub const ProviderKind = enum {
    openai,
    anthropic,
    gemini,
    grok,
    mock,
    codex,
    claude,
    opencode,
    cursor,
    kiro,
    antigravity,
    pi,
    freebuff,

    pub fn name(self: ProviderKind) []const u8 {
        return switch (self) {
            .openai => "openai",
            .anthropic => "anthropic",
            .gemini => "gemini",
            .grok => "grok",
            .mock => "mock",
            .codex => "codex",
            .claude => "claude",
            .opencode => "opencode",
            .cursor => "cursor",
            .kiro => "kiro",
            .antigravity => "antigravity",
            .pi => "pi",
            .freebuff => "freebuff",
        };
    }

    pub fn fromName(text: []const u8) ?ProviderKind {
        return std.meta.stringToEnum(ProviderKind, text);
    }

    /// True for routes that run a CLI child process instead of an HTTP API.
    pub fn isCli(self: ProviderKind) bool {
        return switch (self) {
            .codex, .claude, .opencode, .cursor, .kiro, .antigravity, .pi, .freebuff => true,
            else => false,
        };
    }

    /// Default protocol for a CLI route (null for API and local routes).
    pub fn cliProtocol(self: ProviderKind) ?CliProtocol {
        const info = cli_routes.discovery.findRoute(self.name()) orelse return null;
        return if (info.kind == .cli) info.cli_protocol else null;
    }

    pub fn isHttpApi(self: ProviderKind) bool {
        return switch (self) {
            .openai, .anthropic, .gemini, .grok => true,
            else => false,
        };
    }
};

pub const Config = struct {
    kind: ProviderKind = .openai,
    base_url: []const u8 = "",
    model: []const u8 = "",
    api_key: []const u8 = "",
    language: []const u8 = "",
    /// Optional CLI executable override for CLI routes (single token).
    cli_command: []const u8 = "",
    /// Optional CLI protocol override: "app-server", "stream-json" or "acp".
    cli_protocol: []const u8 = "",
    /// Optional user-configured fallback route. Used only when the primary
    /// fails before emitting any output. Empty means no fallback.
    fallback_provider: []const u8 = "",
    fallback_base_url: []const u8 = "",
    fallback_model: []const u8 = "",
    fallback_api_key: []const u8 = "",
};

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    /// Raw JSON object text; always a valid object when it comes from the
    /// session after normalisation.
    arguments: []const u8 = "{}",
};

pub const Image = struct {
    mime: []const u8,
    base64: []const u8,
    width: f64,
    height: f64,
    scale: f64,
};

pub const Role = enum { user, assistant, tool };

pub const Message = struct {
    role: Role,
    text: []const u8 = "",
    tool_calls: []const ToolCall = &.{},
    tool_call_id: []const u8 = "",
    tool_name: []const u8 = "",
    is_error: bool = false,
    image: ?Image = null,
};

pub const DeltaFn = *const fn (ctx: ?*anyopaque, delta: []const u8) void;
pub const CancelFn = *const fn (ctx: ?*anyopaque) bool;
/// Progress hook for provider-side work (for example CLI tool activity). The
/// id is stable across the running and finished events of one step.
pub const StepFn = *const fn (ctx: ?*anyopaque, id: []const u8, label: []const u8, status: []const u8) void;
/// Asks the engine to obtain the user's permission for a provider-side action.
/// Blocks until the user decides or the turn is cancelled; false means no.
pub const ConfirmFn = *const fn (ctx: ?*anyopaque, reason: []const u8) bool;

/// Structured failure detail recorded by a transport so the routing wrapper
/// can classify it without logging any provider content.
pub const Failure = struct {
    kind: FailureKind = .malformed,
    /// Server-supplied Retry-After converted to milliseconds, when present.
    retry_after_ms: ?u32 = null,
    /// True when a request may already have reached the remote side (body was
    /// written) and the connection then dropped. Such attempts are not resent.
    possible_write: bool = false,
};

/// Bounded time budget for one provider attempt. Defaults keep a stalled
/// route from holding a turn open forever.
pub const Timeouts = struct {
    /// Maximum time from attempt start until the request body is on the wire.
    connect_ms: u32 = 10_000,
    /// Maximum time from attempt start until response headers arrive.
    first_response_ms: u32 = 30_000,
    /// Maximum silence between streamed lines once the response is open.
    idle_ms: u32 = 15_000,
    /// Hard cap for one attempt, including streaming the whole reply.
    whole_turn_ms: u32 = 120_000,
};

pub const Context = struct {
    /// Arena allocator for the returned Response; all returned strings are
    /// allocated from it.
    alloc: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    config: Config,
    system_prompt: []const u8,
    messages: []const Message,
    tools_json: []const u8,
    on_delta: DeltaFn,
    on_delta_ctx: ?*anyopaque,
    should_cancel: CancelFn,
    cancel_ctx: ?*anyopaque,
    /// Plain allocator for transport bookkeeping (not the response arena).
    scratch: std.mem.Allocator = std.heap.page_allocator,
    /// Optional progress callback; provider routes without progress ignore it.
    on_step: ?StepFn = null,
    on_step_ctx: ?*anyopaque = null,
    /// Optional confirmation callback; null keeps the route's conservative
    /// fallback (decline/cancel provider-side permission requests).
    confirm: ?ConfirmFn = null,
    confirm_ctx: ?*anyopaque = null,
    /// Opaque per-engine warm CLI session store (`cli.Cache`). Null keeps the
    /// process-per-call behaviour.
    cli_cache: ?*anyopaque = null,
    /// Optional slot where a transport records a classified failure.
    failure_out: ?*Failure = null,
    /// Per-attempt time budget.
    timeouts: Timeouts = .{},
};

pub const Response = struct {
    text: []const u8,
    tool_calls: []const ToolCall,
};

pub const Error = error{
    MissingKey,
    BadConfig,
    ProviderError,
    Timeout,
    Unreachable,
    Cancelled,
    CliNotFound,
    OutOfMemory,
};

pub const Sink = struct {
    ctx: *anyopaque,
    on_line: *const fn (ctx: *anyopaque, line: []const u8) Error!void,
};

test "provider kind names round-trip and classify transports" {
    const enum_info = @typeInfo(ProviderKind).@"enum";
    inline for (enum_info.field_names, enum_info.field_values) |field_name, field_value| {
        const kind: ProviderKind = @fromBackingInt(@intCast(field_value));
        try std.testing.expectEqual(kind, ProviderKind.fromName(kind.name()).?);
        try std.testing.expectEqualStrings(field_name, kind.name());
    }
    try std.testing.expect(ProviderKind.fromName("nope") == null);
    try std.testing.expect(ProviderKind.codex.isCli());
    try std.testing.expect(ProviderKind.freebuff.isCli());
    try std.testing.expect(!ProviderKind.gemini.isCli());
    try std.testing.expect(ProviderKind.grok.isHttpApi());
    try std.testing.expectEqual(CliProtocol.app_server, ProviderKind.codex.cliProtocol().?);
    try std.testing.expectEqual(CliProtocol.stream_json, ProviderKind.cursor.cliProtocol().?);
    try std.testing.expect(ProviderKind.openai.cliProtocol() == null);
}
