//! Pure session-extension state machines for the Mac engine.
//!
//! Every module here is pure: no I/O, no timers, no threads, no model calls
//! and no global state. The engine worker calls these helpers from
//! `session.zig` and owns all I/O, scheduling and persistence.

pub const early = @import("early.zig");
pub const agenda = @import("agenda.zig");
pub const compaction = @import("compaction.zig");
pub const wait = @import("wait.zig");
pub const context = @import("context.zig");

test {
    _ = early;
    _ = agenda;
    _ = compaction;
    _ = wait;
    _ = context;
}
