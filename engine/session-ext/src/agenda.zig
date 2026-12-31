//! Bounded, in-memory agenda for interrupted turns. The newest task is at
//! the end of the list. It may be active; all other tasks are paused.
//! Goals keep verified progress, stale pending work, denials and irreversible
//! effects so corrections and resumes do not repeat or lose work.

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

pub const InstructionKind = enum { correction, continuation, independent, pause, resume_task, abandonment };

pub const Instruction = struct {
    kind: InstructionKind,
    /// Remainder after a leading cue; borrows the input text.
    rest: []const u8 = "",
    /// The matched leading cue; borrows the input text.
    cue: []const u8 = "",
};

fn isPunct(c: u8) bool {
    return c == ',' or c == '.' or c == '!' or c == '?' or c == ';' or c == ':';
}

fn isBoundary(c: u8) bool {
    return std.ascii.isWhitespace(c) or isPunct(c);
}

/// Matches `phrase` at the start of `text`. Returns the trimmed remainder
/// when the match is allowed. A space-separated remainder is accepted only
/// when `allow_space_rest` is set; punctuation always separates a cue.
fn matchCue(text: []const u8, phrase: []const u8, allow_space_rest: bool) ?[]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len < phrase.len) return null;
    if (!std.ascii.eqlIgnoreCase(trimmed[0..phrase.len], phrase)) return null;
    if (trimmed.len == phrase.len) return "";
    const after = trimmed[phrase.len..];
    if (!isBoundary(after[0])) return null;
    if (isPunct(after[0])) {
        return std.mem.trim(u8, after, " \t\r\n,.;:!?");
    }
    if (!allow_space_rest) {
        // Trailing whitespace with nothing after the phrase still matches.
        const rest = std.mem.trim(u8, after, " \t\r\n");
        if (rest.len == 0) return "";
        return null;
    }
    return std.mem.trim(u8, after, " \t\r\n,.;:!?");
}

const Cue = struct { phrase: []const u8, allow_space_rest: bool };

const correction_cues = [_]Cue{
    .{ .phrase = "actually", .allow_space_rest = true },
    .{ .phrase = "instead", .allow_space_rest = true },
    .{ .phrase = "rather", .allow_space_rest = true },
    .{ .phrase = "on second thought", .allow_space_rest = true },
    .{ .phrase = "no actually", .allow_space_rest = true },
    .{ .phrase = "no, actually", .allow_space_rest = true },
    .{ .phrase = "i meant", .allow_space_rest = true },
    .{ .phrase = "make that", .allow_space_rest = true },
    .{ .phrase = "change that", .allow_space_rest = true },
    .{ .phrase = "not that", .allow_space_rest = true },
    .{ .phrase = "wait actually", .allow_space_rest = true },
    .{ .phrase = "wait, actually", .allow_space_rest = true },
};

const abandonment_cues = [_]Cue{
    .{ .phrase = "scratch that", .allow_space_rest = true },
    .{ .phrase = "never mind", .allow_space_rest = true },
    .{ .phrase = "nevermind", .allow_space_rest = true },
    .{ .phrase = "forget it", .allow_space_rest = true },
    .{ .phrase = "cancel that", .allow_space_rest = true },
    .{ .phrase = "cancel this", .allow_space_rest = true },
    .{ .phrase = "drop that", .allow_space_rest = true },
    .{ .phrase = "cancel task", .allow_space_rest = true },
    .{ .phrase = "cancel", .allow_space_rest = false },
    .{ .phrase = "stop", .allow_space_rest = false },
};

const pause_cues = [_]Cue{
    .{ .phrase = "wait a second", .allow_space_rest = false },
    .{ .phrase = "wait a moment", .allow_space_rest = false },
    .{ .phrase = "wait a minute", .allow_space_rest = false },
    .{ .phrase = "give me a second", .allow_space_rest = false },
    .{ .phrase = "give me a moment", .allow_space_rest = false },
    .{ .phrase = "hold on", .allow_space_rest = false },
    .{ .phrase = "hang on", .allow_space_rest = false },
    .{ .phrase = "one moment", .allow_space_rest = false },
    .{ .phrase = "pause", .allow_space_rest = false },
    .{ .phrase = "wait", .allow_space_rest = false },
};

const resume_cues = [_]Cue{
    .{ .phrase = "pick up where you left off", .allow_space_rest = false },
    .{ .phrase = "resume the previous task", .allow_space_rest = false },
    .{ .phrase = "resume previous task", .allow_space_rest = false },
    .{ .phrase = "resume the task", .allow_space_rest = false },
    .{ .phrase = "resume task", .allow_space_rest = false },
    .{ .phrase = "resume that", .allow_space_rest = false },
    .{ .phrase = "continue the task", .allow_space_rest = false },
    .{ .phrase = "continue that", .allow_space_rest = false },
    .{ .phrase = "carry on", .allow_space_rest = false },
    .{ .phrase = "keep going", .allow_space_rest = false },
    .{ .phrase = "go back", .allow_space_rest = false },
    .{ .phrase = "go on", .allow_space_rest = false },
    .{ .phrase = "continue", .allow_space_rest = false },
    .{ .phrase = "resume", .allow_space_rest = false },
};

const continuation_cues = [_]Cue{
    .{ .phrase = "after that", .allow_space_rest = true },
    .{ .phrase = "and then", .allow_space_rest = true },
    .{ .phrase = "also", .allow_space_rest = true },
    .{ .phrase = "then", .allow_space_rest = true },
    .{ .phrase = "next", .allow_space_rest = true },
};

/// Classifies a new user instruction relative to the current goal. Cues only
/// match at the start of the request; ordinary sentences stay independent.
pub fn classifyInstruction(text: []const u8) Instruction {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return .{ .kind = .independent };
    for (correction_cues) |cue| {
        if (matchCue(trimmed, cue.phrase, cue.allow_space_rest)) |rest| {
            return .{ .kind = .correction, .rest = rest, .cue = cue.phrase };
        }
    }
    for (abandonment_cues) |cue| {
        if (matchCue(trimmed, cue.phrase, cue.allow_space_rest)) |rest| {
            return .{ .kind = .abandonment, .rest = rest, .cue = cue.phrase };
        }
    }
    for (pause_cues) |cue| {
        if (matchCue(trimmed, cue.phrase, cue.allow_space_rest)) |rest| {
            return .{ .kind = .pause, .rest = rest, .cue = cue.phrase };
        }
    }
    for (resume_cues) |cue| {
        if (matchCue(trimmed, cue.phrase, cue.allow_space_rest)) |rest| {
            return .{ .kind = .resume_task, .rest = rest, .cue = cue.phrase };
        }
    }
    for (continuation_cues) |cue| {
        if (matchCue(trimmed, cue.phrase, cue.allow_space_rest)) |rest| {
            return .{ .kind = .continuation, .rest = rest, .cue = cue.phrase };
        }
    }
    return .{ .kind = .independent };
}

pub const TaskState = enum { active, paused };

pub const Task = struct {
    id: u64,
    goal: []const u8,
    state: TaskState,
    restart_blocked: bool = false,
    return_after_detour: bool = false,
    intent_revision: u64 = 0,
    verified_steps: usize = 0,
    outstanding_steps: usize = 0,
    pending_stale: bool = false,
    corrections: usize = 0,
    denials: usize = 0,
    irreversible_effects: usize = 0,
    target_binding: ?[]const u8 = null,
    draft_open: bool = false,
};

pub const max_tasks: usize = 16;

pub const TaskAgenda = struct {
    alloc: Allocator,
    tasks: std.ArrayList(Task) = .empty,
    next_id: u64 = 1,
    /// Monotonic revision of the current intent. New goals and corrections
    /// bump it; summaries tagged with an older revision are stale.
    intent_revision: u64 = 0,
    /// Monotonic count of observed events used to bound summary coverage.
    event_seq: u64 = 0,
    last_summary_covered_to: u64 = 0,

    pub fn init(alloc: Allocator) TaskAgenda {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *TaskAgenda) void {
        self.clear();
        self.tasks.deinit(self.alloc);
    }

    fn freeTask(self: *TaskAgenda, task: Task) void {
        self.alloc.free(task.goal);
        if (task.target_binding) |target| self.alloc.free(target);
    }

    fn bumpRevision(self: *TaskAgenda) u64 {
        self.intent_revision +%= 1;
        if (self.intent_revision == 0) self.intent_revision = 1;
        return self.intent_revision;
    }

    /// Copy the new goal before changing the stack. At capacity the oldest
    /// paused goal is dropped so ordinary new requests can still run.
    pub fn pushGoal(self: *TaskAgenda, text: []const u8) Allocator.Error!u64 {
        const goal = try self.alloc.dupe(u8, text);
        errdefer self.alloc.free(goal);
        const full = self.tasks.items.len == max_tasks;
        if (!full) try self.tasks.ensureUnusedCapacity(self.alloc, 1);
        self.pauseActive();
        if (full) self.freeTask(self.tasks.orderedRemove(0));
        const id = self.next_id;
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        const revision = self.bumpRevision();
        self.tasks.appendAssumeCapacity(.{
            .id = id,
            .goal = goal,
            .state = .active,
            .intent_revision = revision,
        });
        return id;
    }

    /// A returned goal borrows storage from the agenda until its next mutation.
    pub fn active(self: *const TaskAgenda) ?Task {
        const last = self.tasks.getLastOrNull() orelse return null;
        return if (last.state == .active) last else null;
    }

    /// Latest goal whether active or paused.
    pub fn latest(self: *TaskAgenda) ?*Task {
        if (self.tasks.items.len == 0) return null;
        return &self.tasks.items[self.tasks.items.len - 1];
    }

    pub fn pauseActive(self: *TaskAgenda) void {
        if (self.active() == null) return;
        self.tasks.items[self.tasks.items.len - 1].state = .paused;
    }

    pub fn activateLatest(self: *TaskAgenda) void {
        if (self.latest()) |task| task.state = .active;
    }

    /// Mark before any action can reach the app, or after a permission denial.
    pub fn blockActiveRestart(self: *TaskAgenda) void {
        if (self.active() == null) return;
        self.tasks.items[self.tasks.items.len - 1].restart_blocked = true;
    }

    /// Marks pending/unstarted steps stale while keeping verified progress.
    /// Returns the latest goal, active or paused.
    pub fn applyCorrection(self: *TaskAgenda) ?*Task {
        const task = self.latest() orelse return null;
        task.pending_stale = true;
        task.corrections +%= 1;
        task.outstanding_steps = 0;
        task.intent_revision = self.bumpRevision();
        return task;
    }

    pub fn noteVerifiedStep(self: *TaskAgenda) void {
        const task = self.latest() orelse return;
        task.verified_steps +%= 1;
        if (task.outstanding_steps > 0) task.outstanding_steps -= 1;
    }

    pub fn noteDenial(self: *TaskAgenda) void {
        const task = self.latest() orelse return;
        task.denials +%= 1;
        task.restart_blocked = true;
    }

    pub fn noteIrreversibleEffect(self: *TaskAgenda) void {
        const task = self.latest() orelse return;
        task.irreversible_effects +%= 1;
        task.restart_blocked = true;
    }

    pub fn noteEvent(self: *TaskAgenda) void {
        self.event_seq +%= 1;
    }

    /// Adopts a tagged background summary only when it belongs to the current
    /// intent revision and covers an observed event range. A late summary
    /// from an older goal is rejected and cannot revive it.
    pub fn acceptSummary(self: *TaskAgenda, intent_revision: u64, covered_from: u64, covered_to: u64) bool {
        if (intent_revision != self.intent_revision) return false;
        if (covered_from > covered_to) return false;
        if (covered_to > self.event_seq) return false;
        if (covered_to < self.last_summary_covered_to) return false;
        self.last_summary_covered_to = covered_to;
        return true;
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
    /// The session decides whether a read-only detour can return.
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
        if (self.tasks.pop()) |removed| self.freeTask(removed);
    }

    pub fn clear(self: *TaskAgenda) void {
        for (self.tasks.items) |entry| self.freeTask(entry);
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

test "agenda classifies corrections, continuations, pauses, resumes and abandonment" {
    const correction = classifyInstruction("Actually the other window");
    try testing.expectEqual(InstructionKind.correction, correction.kind);
    try testing.expectEqualStrings("the other window", correction.rest);
    try testing.expectEqual(InstructionKind.correction, classifyInstruction("instead, open the draft").kind);
    try testing.expectEqual(InstructionKind.correction, classifyInstruction("wait, actually the second draft").kind);
    try testing.expectEqual(InstructionKind.correction, classifyInstruction("i meant the left window").kind);

    try testing.expectEqual(InstructionKind.abandonment, classifyInstruction("scratch that").kind);
    try testing.expectEqual(InstructionKind.abandonment, classifyInstruction("Never mind.").kind);
    const combo = classifyInstruction("scratch that, open Notes");
    try testing.expectEqual(InstructionKind.abandonment, combo.kind);
    try testing.expectEqualStrings("open Notes", combo.rest);
    try testing.expectEqual(InstructionKind.abandonment, classifyInstruction("stop").kind);

    try testing.expectEqual(InstructionKind.pause, classifyInstruction("wait").kind);
    try testing.expectEqual(InstructionKind.pause, classifyInstruction("wait a second").kind);
    try testing.expectEqual(InstructionKind.pause, classifyInstruction("hold on").kind);
    try testing.expectEqual(InstructionKind.pause, classifyInstruction("pause").kind);
    // "wait for the import" is not a pause command.
    try testing.expectEqual(InstructionKind.independent, classifyInstruction("wait for the import to finish").kind);

    try testing.expectEqual(InstructionKind.resume_task, classifyInstruction("resume").kind);
    try testing.expectEqual(InstructionKind.resume_task, classifyInstruction("continue").kind);
    try testing.expectEqual(InstructionKind.resume_task, classifyInstruction("go back").kind);
    try testing.expectEqual(InstructionKind.resume_task, classifyInstruction("carry on").kind);
    try testing.expectEqual(InstructionKind.independent, classifyInstruction("resume playback").kind);

    try testing.expectEqual(InstructionKind.continuation, classifyInstruction("also open Notes").kind);
    try testing.expectEqual(InstructionKind.continuation, classifyInstruction("then maximize it").kind);
    try testing.expectEqual(InstructionKind.independent, classifyInstruction("open Notes").kind);
    try testing.expectEqual(InstructionKind.independent, classifyInstruction("cancel my subscription").kind);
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

test "agenda keeps verified progress and metadata across corrections" {
    var agenda = TaskAgenda.init(testing.allocator);
    defer agenda.deinit();

    _ = try agenda.pushGoal("edit the draft");
    agenda.noteVerifiedStep();
    agenda.noteVerifiedStep();
    const target = try agenda.alloc.dupe(u8, "Draft A");
    const latest = agenda.latest().?;
    latest.target_binding = target;
    latest.draft_open = true;
    latest.outstanding_steps = 2;
    const before_revision = latest.intent_revision;

    const corrected = agenda.applyCorrection().?;
    try testing.expectEqual(before_revision + 1, corrected.intent_revision);
    try testing.expect(corrected.pending_stale);
    try testing.expectEqual(@as(usize, 1), corrected.corrections);
    try testing.expectEqual(@as(usize, 2), corrected.verified_steps);
    try testing.expectEqual(@as(usize, 0), corrected.outstanding_steps);
    try testing.expectEqualStrings("Draft A", corrected.target_binding.?);
    try testing.expect(corrected.draft_open);

    agenda.noteDenial();
    try testing.expectEqual(@as(usize, 1), corrected.denials);
    try testing.expect(corrected.restart_blocked);
}

test "agenda rejects a late summary from an old intent revision" {
    var agenda = TaskAgenda.init(testing.allocator);
    defer agenda.deinit();

    _ = try agenda.pushGoal("first goal");
    for (0..10) |_| agenda.noteEvent();
    const old_revision = agenda.intent_revision;
    // A summary for the old goal covering events 0..5 is valid now.
    try testing.expect(agenda.acceptSummary(old_revision, 0, 5));

    // A correction advances the revision; the old summary is now stale.
    _ = agenda.applyCorrection();
    const new_revision = agenda.intent_revision;
    try testing.expect(new_revision > old_revision);
    try testing.expect(!agenda.acceptSummary(old_revision, 0, 5));
    // A summary claiming to cover future events is rejected as late/invalid.
    try testing.expect(!agenda.acceptSummary(new_revision, 0, 11));
    // A current summary covering an observed range is adopted, keeping newer events.
    try testing.expect(agenda.acceptSummary(new_revision, 6, 9));
    try testing.expectEqual(@as(u64, 9), agenda.last_summary_covered_to);
    // One newer event (event 10) remains after the adopted coverage.
    try testing.expectEqual(@as(u64, 1), agenda.event_seq - agenda.last_summary_covered_to);
    // Coverage going backwards is not adopted.
    try testing.expect(!agenda.acceptSummary(new_revision, 0, 4));
}
