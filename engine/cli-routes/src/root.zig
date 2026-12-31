//! CLI-provider routes for the Mac engine: protocol codecs, model discovery
//! parsing, routing/fallback policy, and a bounded stdio transport.

pub const cli_event = @import("cli_event.zig");
pub const routing = @import("routing.zig");
pub const discovery = @import("discovery.zig");
pub const codex_protocol = @import("codex_protocol.zig");
pub const claude_stream = @import("claude_stream.zig");
pub const acp = @import("acp.zig");
pub const StdioTransport = @import("stdio_transport.zig").StdioTransport;

pub const CliEvent = cli_event.CliEvent;
pub const LineBuffer = cli_event.LineBuffer;

test {
    _ = cli_event;
    _ = routing;
    _ = discovery;
    _ = codex_protocol;
    _ = claude_stream;
    _ = acp;
    _ = @import("stdio_transport.zig");
}
