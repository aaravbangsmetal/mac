//! Test entry point: pulls in all module tests and the C ABI integration tests.

test {
    _ = @import("protocol.zig");
    _ = @import("json.zig");
    _ = @import("gate.zig");
    _ = @import("catalog.zig");
    _ = @import("prompt.zig");
    _ = @import("task.zig");
<<<<<<< HEAD
    _ = @import("verify.zig");
    _ = @import("local_router.zig");
    _ = @import("fixtures.zig");
=======
    _ = @import("providers.zig");
>>>>>>> 26ee096adea5f236f8f3858040a606b851d3ac1e
    _ = @import("providers/http.zig");
    _ = @import("providers/openai.zig");
    _ = @import("providers/anthropic.zig");
    _ = @import("providers/gemini.zig");
    _ = @import("providers/readiness.zig");
    _ = @import("providers/mock.zig");
    _ = @import("providers/cli.zig");
    _ = @import("providers/types.zig");
    _ = @import("session.zig");
    _ = @import("abi.zig");
}
