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
