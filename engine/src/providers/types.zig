//! Shared provider types: configuration, conversation messages, streaming
//! callback signature and the protocol error codes a provider can produce.

const std = @import("std");

pub const ProviderKind = enum {
    openai,
    anthropic,
    mock,
    codex,
    claude,
    opencode,

    pub fn name(self: ProviderKind) []const u8 {
        return switch (self) {
            .openai => "openai",
            .anthropic => "anthropic",
            .mock => "mock",
            .codex => "codex",
            .claude => "claude",
            .opencode => "opencode",
        };
    }

    pub fn fromName(text: []const u8) ?ProviderKind {
        if (std.mem.eql(u8, text, "openai")) return .openai;
        if (std.mem.eql(u8, text, "anthropic")) return .anthropic;
        if (std.mem.eql(u8, text, "mock")) return .mock;
        if (std.mem.eql(u8, text, "codex")) return .codex;
        if (std.mem.eql(u8, text, "claude")) return .claude;
        if (std.mem.eql(u8, text, "opencode")) return .opencode;
        return null;
    }
};

pub const Config = struct {
    kind: ProviderKind = .openai,
    base_url: []const u8 = "",
    model: []const u8 = "",
    api_key: []const u8 = "",
    language: []const u8 = "",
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
