//! LIFO task agenda for nested requests and voice interruptions.
//!
//! The agenda is a bounded stack. The newest task is active; every earlier
//! task is paused. Pushing a goal pauses the current active task, completing
//! or cancelling the active task resumes the most recently paused one.
//! Goals are copied into the agenda's allocator, so callers may reuse or
//! release their input text immediately.
//!
//! Invariant: `tasks.items` is oldest-to-newest; when non-empty, the last
//! entry is the single active task and all earlier entries are paused.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const TaskState = enum { active, paused };

pub const Task = struct {
    id: u64,
    goal: []const u8,
    state: TaskState,
};

/// Maximum number of tasks (active plus paused) the agenda holds.
pub const max_tasks: usize = 16;

pub const AgendaError = error{TooManyTasks};

pub const TaskAgenda = struct {
    alloc: Allocator,
    tasks: std.ArrayList(Task) = .empty,
    next_id: u64 = 1,

    pub fn init(alloc: Allocator) TaskAgenda {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *TaskAgenda) void {
        self.freeGoals();
        self.tasks.deinit(self.alloc);
        self.tasks = .empty;
        self.next_id = 1;
    }

    fn freeGoals(self: *TaskAgenda) void {
        for (self.tasks.items) |task| self.alloc.free(task.goal);
    }

    /// Pushes a new active goal. The previous active task, if any, becomes
    /// paused. Returns `error.TooManyTasks` without changing any state when
    /// `max_tasks` are already on the agenda.
    pub fn pushGoal(self: *TaskAgenda, text: []const u8) (AgendaError || Allocator.Error)!u64 {
        if (self.tasks.items.len >= max_tasks) return error.TooManyTasks;
        const goal = try self.alloc.dupe(u8, text);
        errdefer self.alloc.free(goal);
        const id = self.next_id;
        try self.tasks.append(self.alloc, .{ .id = id, .goal = goal, .state = .active });
        if (self.tasks.items.len >= 2) {
            self.tasks.items[self.tasks.items.len - 2].state = .paused;
        }
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        return id;
    }

    /// The active task, or null when the agenda is empty. The returned goal
    /// string is owned by the agenda and is valid until the next mutation.
    pub fn active(self: *const TaskAgenda) ?Task {
        const items = self.tasks.items;
        if (items.len == 0) return null;
        return items[items.len - 1];
    }

    pub fn pausedCount(self: *const TaskAgenda) usize {
        var count: usize = 0;
        for (self.tasks.items) |task| {
            if (task.state == .paused) count += 1;
        }
        return count;
    }

    fn popActive(self: *TaskAgenda) void {
        const items = self.tasks.items;
        if (items.len == 0) return;
        const last = items[items.len - 1];
        self.alloc.free(last.goal);
        _ = self.tasks.pop();
        if (self.tasks.items.len > 0) {
            self.tasks.items[self.tasks.items.len - 1].state = .active;
        }
    }

    /// Removes the active task as finished and resumes the most recently
    /// paused task. No-op on an empty agenda.
    pub fn completeActive(self: *TaskAgenda) void {
        self.popActive();
    }

    /// Drops the active task and resumes the most recently paused task,
    /// as when the user says "stop" or "cancel that". No-op when empty.
    pub fn cancelActive(self: *TaskAgenda) void {
        self.popActive();
    }

    /// Voice-command alias for `cancelActive`: "scratch that" drops the
    /// current task and returns to the previous one.
    pub fn scratchThat(self: *TaskAgenda) void {
        self.popActive();
    }

    /// Removes the most recently paused task, leaving the active task in
    /// place. Returns false when there is no paused task.
    pub fn dropMostRecentPaused(self: *TaskAgenda) bool {
        const items = self.tasks.items;
        if (items.len < 2) return false;
        var idx: usize = items.len - 1;
        while (idx > 0) {
            idx -= 1;
            if (items[idx].state == .paused) {
                const removed = self.tasks.orderedRemove(idx);
                self.alloc.free(removed.goal);
                return true;
            }
        }
        return false;
    }

    /// Drops every task and frees its goal. Task ids keep increasing for the
    /// lifetime of the agenda, even after `clear`.
    pub fn clear(self: *TaskAgenda) void {
        self.freeGoals();
        self.tasks.clearRetainingCapacity();
    }

    /// Returns a snapshot of every task, oldest first with the active task
    /// last, using the caller's allocator for the slice. The caller owns the
    /// returned slice (`alloc.free(snapshot)`) but the goal strings still
    /// belong to the agenda and are valid only until its next mutation.
    pub fn allActiveAndPaused(self: *const TaskAgenda, alloc: Allocator) ![]Task {
        const items = self.tasks.items;
        const out = try alloc.alloc(Task, items.len);
        @memcpy(out, items);
        return out;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "agenda: push pauses previous active" {
    var agenda = TaskAgenda.init(testing.allocator);
    defer agenda.deinit();

    try testing.expect(agenda.active() == null);
    try testing.expectEqual(@as(usize, 0), agenda.pausedCount());

    const a_id = try agenda.pushGoal("open Safari");
    try testing.expectEqual(@as(u64, 1), a_id);
    const a = agenda.active().?;
    try testing.expectEqual(a_id, a.id);
    try testing.expectEqualStrings("open Safari", a.goal);
    try testing.expectEqual(TaskState.active, a.state);
    try testing.expectEqual(@as(usize, 0), agenda.pausedCount());

    const b_id = try agenda.pushGoal("write hello");
    try testing.expectEqual(@as(u64, 2), b_id);
    try testing.expectEqual(@as(usize, 1), agenda.pausedCount());
    try testing.expectEqual(b_id, agenda.active().?.id);
    try testing.expectEqualStrings("write hello", agenda.active().?.goal);

    const snapshot = try agenda.allActiveAndPaused(testing.allocator);
    defer testing.allocator.free(snapshot);
    try testing.expectEqual(@as(usize, 2), snapshot.len);
    try testing.expectEqual(a_id, snapshot[0].id);
    try testing.expectEqual(TaskState.paused, snapshot[0].state);
    try testing.expectEqualStrings("open Safari", snapshot[0].goal);
    try testing.expectEqual(b_id, snapshot[1].id);
    try testing.expectEqual(TaskState.active, snapshot[1].state);
}

test "agenda: nested interruptions resume most recent first" {
    var agenda = TaskAgenda.init(testing.allocator);
    defer agenda.deinit();

    const a = try agenda.pushGoal("task a");
    const b = try agenda.pushGoal("task b");
    const c = try agenda.pushGoal("task c");
    try testing.expectEqual(@as(usize, 2), agenda.pausedCount());
    try testing.expectEqual(c, agenda.active().?.id);

    agenda.completeActive();
    try testing.expectEqual(b, agenda.active().?.id);
    try testing.expectEqualStrings("task b", agenda.active().?.goal);
    try testing.expectEqual(TaskState.active, agenda.active().?.state);
    try testing.expectEqual(@as(usize, 1), agenda.pausedCount());

    agenda.completeActive();
    try testing.expectEqual(a, agenda.active().?.id);
    try testing.expectEqual(@as(usize, 0), agenda.pausedCount());

    agenda.completeActive();
    try testing.expect(agenda.active() == null);
    try testing.expectEqual(@as(usize, 0), agenda.pausedCount());

    // Completing an empty agenda is harmless.
    agenda.completeActive();
    try testing.expect(agenda.active() == null);
}

test "agenda: completion chain across four nested goals" {
    var agenda = TaskAgenda.init(testing.allocator);
    defer agenda.deinit();

    const ids = [_]u64{
        try agenda.pushGoal("one"),
        try agenda.pushGoal("two"),
        try agenda.pushGoal("three"),
        try agenda.pushGoal("four"),
    };
    try testing.expectEqual(@as(usize, 3), agenda.pausedCount());
    var expected_idx: usize = 3;
    while (true) {
        const active = agenda.active() orelse break;
        try testing.expectEqual(ids[expected_idx], active.id);
        try testing.expectEqual(TaskState.active, active.state);
        try testing.expectEqual(expected_idx, agenda.pausedCount());
        agenda.completeActive();
        if (expected_idx == 0) break;
        expected_idx -= 1;
    }
    try testing.expect(agenda.active() == null);
}

test "agenda: scratchThat and cancelActive drop active and resume previous" {
    var agenda = TaskAgenda.init(testing.allocator);
    defer agenda.deinit();

    const a = try agenda.pushGoal("original");
    const b = try agenda.pushGoal("interruption");
    try testing.expectEqual(b, agenda.active().?.id);

    agenda.scratchThat();
    try testing.expectEqual(a, agenda.active().?.id);
    try testing.expectEqualStrings("original", agenda.active().?.goal);
    try testing.expectEqual(@as(usize, 0), agenda.pausedCount());

    // Scratch with nothing to return to leaves the agenda empty.
    agenda.scratchThat();
    try testing.expect(agenda.active() == null);
    agenda.scratchThat();
    try testing.expect(agenda.active() == null);

    const c = try agenda.pushGoal("first");
    const d = try agenda.pushGoal("second");
    try testing.expect(d > c);
    agenda.cancelActive();
    try testing.expectEqual(c, agenda.active().?.id);
    try testing.expectEqual(@as(usize, 0), agenda.pausedCount());
}

test "agenda: dropMostRecentPaused" {
    var agenda = TaskAgenda.init(testing.allocator);
    defer agenda.deinit();

    try testing.expect(!agenda.dropMostRecentPaused());

    const a = try agenda.pushGoal("a");
    try testing.expect(!agenda.dropMostRecentPaused());
    try testing.expectEqual(a, agenda.active().?.id);

    _ = try agenda.pushGoal("b");
    const c = try agenda.pushGoal("c");
    try testing.expectEqual(@as(usize, 2), agenda.pausedCount());

    // Drops the newest paused task (b), keeping c active and a paused.
    try testing.expect(agenda.dropMostRecentPaused());
    try testing.expectEqual(@as(usize, 1), agenda.pausedCount());
    try testing.expectEqual(c, agenda.active().?.id);
    try testing.expectEqualStrings("c", agenda.active().?.goal);

    try testing.expect(agenda.dropMostRecentPaused());
    try testing.expectEqual(@as(usize, 0), agenda.pausedCount());
    try testing.expectEqual(c, agenda.active().?.id);
    try testing.expect(!agenda.dropMostRecentPaused());
    try testing.expectEqual(c, agenda.active().?.id);

    // After dropping both paused tasks, completion empties the agenda.
    agenda.completeActive();
    try testing.expect(agenda.active() == null);
    try testing.expectEqual(@as(usize, 0), agenda.pausedCount());
}

test "agenda: full snapshot and ids survive drops" {
    var agenda = TaskAgenda.init(testing.allocator);
    defer agenda.deinit();

    const a = try agenda.pushGoal("a");
    const b = try agenda.pushGoal("b");
    const c = try agenda.pushGoal("c");
    _ = agenda.dropMostRecentPaused(); // drops b
    try testing.expect(agenda.dropMostRecentPaused()); // drops a

    const snapshot = try agenda.allActiveAndPaused(testing.allocator);
    defer testing.allocator.free(snapshot);
    try testing.expectEqual(@as(usize, 1), snapshot.len);
    try testing.expectEqual(c, snapshot[0].id);
    try testing.expectEqual(TaskState.active, snapshot[0].state);
    _ = a;
    _ = b;
}

test "agenda: clear frees tasks and keeps ids monotonic" {
    var agenda = TaskAgenda.init(testing.allocator);
    defer agenda.deinit();

    const a = try agenda.pushGoal("a");
    const b = try agenda.pushGoal("b");
    agenda.clear();
    try testing.expect(agenda.active() == null);
    try testing.expectEqual(@as(usize, 0), agenda.pausedCount());
    const snapshot = try agenda.allActiveAndPaused(testing.allocator);
    defer testing.allocator.free(snapshot);
    try testing.expectEqual(@as(usize, 0), snapshot.len);

    const c = try agenda.pushGoal("c");
    try testing.expect(c > b);
    try testing.expect(c > a);
    try testing.expectEqualStrings("c", agenda.active().?.goal);
}

test "agenda: bounded at max_tasks" {
    var agenda = TaskAgenda.init(testing.allocator);
    defer agenda.deinit();

    var i: usize = 0;
    while (i < max_tasks) : (i += 1) {
        _ = try agenda.pushGoal("task");
    }
    try testing.expectEqual(@as(usize, max_tasks), agenda.pausedCount() + 1);

    const active_before = agenda.active().?;
    try testing.expectError(error.TooManyTasks, agenda.pushGoal("overflow"));
    // The failed push left the agenda untouched.
    try testing.expectEqual(active_before.id, agenda.active().?.id);
    try testing.expectEqual(TaskState.active, agenda.active().?.state);
    try testing.expectEqual(@as(usize, max_tasks - 1), agenda.pausedCount());

    // Freeing a slot allows another push.
    _ = agenda.dropMostRecentPaused();
    const id = try agenda.pushGoal("after drop");
    try testing.expect(id > active_before.id);
    try testing.expectEqualStrings("after drop", agenda.active().?.goal);
}

test "agenda: goal strings are copied" {
    var agenda = TaskAgenda.init(testing.allocator);
    defer agenda.deinit();

    var buf = [_]u8{ 'h', 'e', 'y', ' ', 'y', 'o', 'u' };
    _ = try agenda.pushGoal(&buf);
    @memset(&buf, 'x');
    try testing.expectEqualStrings("hey you", agenda.active().?.goal);
}
