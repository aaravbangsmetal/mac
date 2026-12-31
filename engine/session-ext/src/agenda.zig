//! Bounded, in-memory agenda for interrupted turns. The newest task is at
//! the end of the list. It may be active; all other tasks are paused.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Intent = enum { cancel, resume_task };

/// Match whole final requests only. A question or a command with additional
/// words still belongs to the ordinary conversation.
pub fn parseIntent(text: []const u8) ?Intent {
    var command = std.mem.trim(u8, text, " \t\r\n");
    if (command.len == 0) return null;
    if (command[command.len - 1] == '.' or command[command.len - 1] == '!') {
        command = std.mem.trimEnd(u8, command[0 .. command.len - 1], " \t");
    }
    const Command = struct { intent: Intent, phrases: []const []const u8 };
    const commands = [_]Command{
        .{ .intent = .cancel, .phrases = &.{ "stop", "cancel", "cancel that", "cancel task", "never mind", "scratch that" } },
        .{ .intent = .resume_task, .phrases = &.{ "resume", "resume that", "resume task", "resume previous task", "resume the previous task" } },
    };
    for (commands) |entry| {
        for (entry.phrases) |phrase| {
            if (std.ascii.eqlIgnoreCase(command, phrase)) return entry.intent;
        }
    }
    return null;
}

pub const TaskState = enum { active, paused };

pub const Task = struct {
    id: u64,
    goal: []const u8,
    state: TaskState,
    restart_blocked: bool = false,
};

pub const max_tasks: usize = 16;

pub const TaskAgenda = struct {
    alloc: Allocator,
    tasks: std.ArrayList(Task) = .empty,
    next_id: u64 = 1,

    pub fn init(alloc: Allocator) TaskAgenda {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *TaskAgenda) void {
        self.clear();
        self.tasks.deinit(self.alloc);
    }

    /// Copy the new goal before changing the stack. At capacity the oldest
    /// paused goal is dropped so ordinary new requests can still run.
    pub fn pushGoal(self: *TaskAgenda, text: []const u8) Allocator.Error!u64 {
        const goal = try self.alloc.dupe(u8, text);
        errdefer self.alloc.free(goal);
        const full = self.tasks.items.len == max_tasks;
        if (!full) try self.tasks.ensureUnusedCapacity(self.alloc, 1);
        self.pauseActive();
        if (full) self.alloc.free(self.tasks.orderedRemove(0).goal);
        const id = self.next_id;
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        self.tasks.appendAssumeCapacity(.{ .id = id, .goal = goal, .state = .active });
        return id;
    }

    /// A returned goal borrows storage from the agenda until its next mutation.
    pub fn active(self: *const TaskAgenda) ?Task {
        const last = self.tasks.getLastOrNull() orelse return null;
        return if (last.state == .active) last else null;
    }

    pub fn pauseActive(self: *TaskAgenda) void {
        if (self.active() == null) return;
        self.tasks.items[self.tasks.items.len - 1].state = .paused;
    }

    /// Mark before any action can reach the app, or after a permission denial.
    pub fn blockActiveRestart(self: *TaskAgenda) void {
        if (self.active() == null) return;
        self.tasks.items[self.tasks.items.len - 1].restart_blocked = true;
    }

    pub fn resumeMostRecent(self: *TaskAgenda) error{ Busy, Empty, UnsafeToRestart }!Task {
        if (self.active() != null) return error.Busy;
        if (self.tasks.items.len == 0) return error.Empty;
        const last = &self.tasks.items[self.tasks.items.len - 1];
        if (last.restart_blocked) return error.UnsafeToRestart;
        last.state = .active;
        return last.*;
    }

    /// Retire the completed, failed, or explicitly cancelled active goal.
    /// Older goals stay paused until the user requests resume.
    pub fn removeActive(self: *TaskAgenda) void {
        if (self.active() == null) return;
        self.dropLatest();
    }

    /// Cancel the active task, or discard the newest paused one while idle.
    pub fn cancelLatest(self: *TaskAgenda) bool {
        if (self.tasks.items.len == 0) return false;
        self.dropLatest();
        return true;
    }

    fn dropLatest(self: *TaskAgenda) void {
        if (self.tasks.pop()) |removed| self.alloc.free(removed.goal);
    }

    pub fn clear(self: *TaskAgenda) void {
        for (self.tasks.items) |entry| self.alloc.free(entry.goal);
        self.tasks.clearRetainingCapacity();
    }
};

const testing = std.testing;

test "agenda recognizes only explicit whole-request controls" {
    try testing.expectEqual(Intent.cancel, parseIntent("  Scratch That. \n"));
    try testing.expectEqual(Intent.resume_task, parseIntent("RESUME the previous task!"));
    for ([_][]const u8{
        "",                    "resume?",       "cancel my subscription", "open my resume", "resume playback",
        "please write cancel", "if I say stop", "stop, then open Notes",  "\"cancel\"",
    }) |text| try testing.expectEqual(null, parseIntent(text));
}

test "agenda retains LIFO goals until explicit resume or discard" {
    var agenda = TaskAgenda.init(testing.allocator);
    defer agenda.deinit();

    var goal = [_]u8{ 'o', 'n', 'e' };
    const first = try agenda.pushGoal(&goal);
    @memset(&goal, 'x');
    const second = try agenda.pushGoal("two");
    _ = try agenda.pushGoal("three");
    try testing.expectError(error.Busy, agenda.resumeMostRecent());

    agenda.removeActive();
    try testing.expectEqual(null, agenda.active());
    try testing.expectEqual(second, (try agenda.resumeMostRecent()).id);
    agenda.pauseActive();
    try testing.expect(agenda.cancelLatest());
    const resumed = try agenda.resumeMostRecent();
    try testing.expectEqual(first, resumed.id);
    try testing.expectEqualStrings("one", resumed.goal);
    try testing.expect(agenda.cancelLatest());
    try testing.expectError(error.Empty, agenda.resumeMostRecent());
}

test "agenda will not restart or skip an unsafe latest goal" {
    var agenda = TaskAgenda.init(testing.allocator);
    defer agenda.deinit();

    const first = try agenda.pushGoal("earlier goal");
    _ = try agenda.pushGoal("goal with a tool dispatch");
    agenda.blockActiveRestart();
    agenda.pauseActive();
    try testing.expectError(error.UnsafeToRestart, agenda.resumeMostRecent());
    try testing.expectEqual(null, agenda.active());
    try testing.expect(agenda.cancelLatest());
    try testing.expectEqual(first, (try agenda.resumeMostRecent()).id);
}

test "agenda evicts the oldest paused goal at capacity and clears all goals" {
    var agenda = TaskAgenda.init(testing.allocator);
    defer agenda.deinit();

    const oldest = try agenda.pushGoal("oldest");
    for (1..max_tasks) |_| _ = try agenda.pushGoal("retained");
    const newest = try agenda.pushGoal("newest");
    for (0..max_tasks) |_| try testing.expect(agenda.cancelLatest());
    try testing.expect(!agenda.cancelLatest());

    _ = try agenda.pushGoal("paused");
    _ = try agenda.pushGoal("active");
    agenda.clear();
    try testing.expectError(error.Empty, agenda.resumeMostRecent());
    try testing.expect((try agenda.pushGoal("after clear")) > newest);
    try testing.expect(oldest < newest);
}
