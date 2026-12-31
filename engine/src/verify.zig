//! Action effect classification, verification and navigation-loop detection.
//!
//! Pure policy: no I/O, no timers and no logging of screen or argument text.
//! The engine calls these helpers before and after each mutating tool call and
//! records whether the expected effect was verified.

const std = @import("std");
const Allocator = std.mem.Allocator;
const gate = @import("gate.zig");

pub const EffectClass = enum { read, reversible_change, consequential_change, prohibited_interaction };

pub fn effectClassName(class: EffectClass) []const u8 {
    return switch (class) {
        .read => "read",
        .reversible_change => "reversible_change",
        .consequential_change => "consequential_change",
        .prohibited_interaction => "prohibited_interaction",
    };
}

pub const DispatchStatus = enum { not_sent, sent, uncertain };

pub fn dispatchName(status: DispatchStatus) []const u8 {
    return switch (status) {
        .not_sent => "not_sent",
        .sent => "sent",
        .uncertain => "uncertain",
    };
}

pub const EffectStatus = enum { none, verified, contradicted, unknown };

pub fn statusName(status: EffectStatus) []const u8 {
    return switch (status) {
        .none => "none",
        .verified => "verified",
        .contradicted => "contradicted",
        .unknown => "unknown",
    };
}

pub const Evidence = enum { none, ax_value, selection, window, visual };

pub fn evidenceName(evidence: Evidence) []const u8 {
    return switch (evidence) {
        .none => "none",
        .ax_value => "ax_value",
        .selection => "selection",
        .window => "window",
        .visual => "visual",
    };
}

/// What kind of change a validated tool call is expected to make.
pub const Expectation = struct {
    class: EffectClass,
    mutating: bool,
    /// True when the action could submit, send or otherwise commit something.
    submission: bool = false,
    prefers: Evidence = .none,
};

pub const Outcome = struct {
    expectation: Expectation,
    dispatch: DispatchStatus = .sent,
    status: EffectStatus = .none,
    evidence: Evidence = .none,
    changed: ?bool = null,
    note: []const u8 = "",
    /// True when the result supplied an explicit `effect` object.
    explicit: bool = false,
};

fn parseObject(buf: *[8192]u8, args_json: []const u8) ?std.json.ObjectMap {
    // Small fixed buffer matches the gate so untrusted argument bytes can
    // never allocate unbounded memory.
    var fba = std.heap.FixedBufferAllocator.init(buf);
    const value = std.json.parseFromSliceLeaky(std.json.Value, fba.allocator(), args_json, .{}) catch return null;
    return switch (value) {
        .object => |o| o,
        else => null,
    };
}

fn objString(obj: ?std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const o = obj orelse return null;
    const value = o.get(key) orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

fn objBool(obj: ?std.json.ObjectMap, key: []const u8) ?bool {
    const o = obj orelse return null;
    const value = o.get(key) orelse return null;
    return switch (value) {
        .bool => |b| b,
        else => null,
    };
}

fn objInt(obj: ?std.json.ObjectMap, key: []const u8) ?i64 {
    const o = obj orelse return null;
    const value = o.get(key) orelse return null;
    return switch (value) {
        .integer => |i| i,
        .float => |f| if (f == @trunc(f)) @intFromFloat(f) else null,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

fn objHasNumber(obj: ?std.json.ObjectMap, key: []const u8) bool {
    const o = obj orelse return false;
    const value = o.get(key) orelse return false;
    return switch (value) {
        .integer, .float, .number_string => true,
        else => false,
    };
}

fn keysAreSubmit(keys_raw: []const u8) bool {
    var i: usize = 0;
    while (i < keys_raw.len) {
        while (i < keys_raw.len and (keys_raw[i] == ' ' or keys_raw[i] == '+')) i += 1;
        const start = i;
        while (i < keys_raw.len and keys_raw[i] != '+' and keys_raw[i] != ' ') i += 1;
        const token = keys_raw[start..i];
        if (std.ascii.eqlIgnoreCase(token, "return") or
            std.ascii.eqlIgnoreCase(token, "enter") or
            std.ascii.eqlIgnoreCase(token, "kp_enter") or
            std.ascii.eqlIgnoreCase(token, "keypadenter"))
        {
            return true;
        }
    }
    return false;
}

pub fn safeToRestartAfter(name: []const u8) bool {
    // Local observations alone cannot have modified external state.
    for ([_][]const u8{ "screen_read", "screen_shot", "screen_zoom", "context_digest", "wait", "window_list", "app_list", "browser_snapshot", "browser_tabs", "browser_wait", "file_list", "file_read" }) |read| {
        if (std.mem.eql(u8, name, read)) return true;
    }
    return false;
}

fn isReadTool(name: []const u8) bool {
    const read_tools = [_][]const u8{
        "screen_read",     "screen_shot",      "screen_zoom",    "context_digest",  "window_list",
        "clipboard_get",   "browser_snapshot", "browser_tabs",   "skills_list",     "skills_get",
        "notes_get",       "wait",             "cursor_point",   "draw_text",       "draw_mark",
        "screen_recall",   "app_list",         "file_list",      "file_read",       "browser_status",
        "browser_wait",    "mcp_servers",      "mcp_list_tools", "checkpoints_get", "checkpoints_list",
        "overlay_numbers", "overlay_annotate", "clear_marks",    "draw_stroke",
    };
    for (read_tools) |tool| {
        if (std.mem.eql(u8, name, tool)) return true;
    }
    return false;
}

fn isKnownMutating(name: []const u8) bool {
    const tools = [_][]const u8{
        "app_open",         "open_url",           "window_focus",   "window_arrange",
        "ui_click",         "ui_press",           "ui_type",        "ui_keys",
        "ui_focus",         "ui_set_value",       "ui_scroll",      "ui_move",
        "clipboard_set",    "shell_run",          "browser_click",  "browser_focus",
        "browser_type",     "browser_select",     "browser_scroll", "browser_tab_select",
        "skills_run",       "mcp_call",           "ui_toggle",      "ui_select",
        "ui_expand",        "ui_collapse",        "ui_drag",        "ui_hold",
        "ui_move_relative", "ui_select_region",   "file_open",      "file_copy",
        "file_scope_set",   "file_clipboard_set", "app_close",      "window_close",
        "window_restore",
    };
    for (tools) |tool| {
        if (std.mem.eql(u8, name, tool)) return true;
    }
    return false;
}

/// Effect class for a tool call. Unknown or unclassified actions are
/// prohibited so they can never be treated as harmless reads.
pub fn classify(name: []const u8, args_json: []const u8, target_title: ?[]const u8) EffectClass {
    if (isReadTool(name)) return .read;
    if (!isKnownMutating(name)) return .prohibited_interaction;
    var storage: [8192]u8 = undefined;
    const obj = parseObject(&storage, args_json);
    if (std.mem.eql(u8, name, "shell_run") or std.mem.eql(u8, name, "mcp_call")) return .consequential_change;
    if (std.mem.eql(u8, name, "skills_run")) return .reversible_change;
    if (std.mem.eql(u8, name, "ui_click") or std.mem.eql(u8, name, "ui_press")) {
        if (target_title) |title| {
            if (gate.clickNeedsConfirm(title)) return .consequential_change;
        }
    }
    if (std.mem.eql(u8, name, "ui_type") or std.mem.eql(u8, name, "ui_set_value")) {
        if (target_title) |title| {
            if (gate.fieldNeedsConfirm(title)) return .consequential_change;
        }
        if (std.mem.eql(u8, name, "ui_type") and (objBool(obj, "enter") orelse false)) {
            return .consequential_change;
        }
    }
    if (std.mem.eql(u8, name, "ui_keys")) {
        if (objString(obj, "keys")) |keys| {
            if (keysAreSubmit(keys)) return .consequential_change;
        }
    }
    return .reversible_change;
}

pub fn expectation(name: []const u8, args_json: []const u8, target_title: ?[]const u8) Expectation {
    const class = classify(name, args_json, target_title);
    if (class == .read or class == .prohibited_interaction) {
        return .{ .class = class, .mutating = false, .prefers = .none };
    }
    var storage: [8192]u8 = undefined;
    const obj = parseObject(&storage, args_json);
    var submission = false;
    if (std.mem.eql(u8, name, "ui_type")) {
        // Typing into a body field is reversible; only pressing Return submits.
        submission = objBool(obj, "enter") orelse false;
    } else if (std.mem.eql(u8, name, "ui_click") or std.mem.eql(u8, name, "ui_press")) {
        submission = target_title != null and gate.clickNeedsConfirm(target_title.?);
    } else if (std.mem.eql(u8, name, "ui_keys")) {
        if (objString(obj, "keys")) |keys| submission = keysAreSubmit(keys);
    }
    var prefers: Evidence = .ax_value;
    if (std.mem.eql(u8, name, "app_open") or std.mem.eql(u8, name, "open_url") or
        std.mem.eql(u8, name, "window_focus") or std.mem.eql(u8, name, "window_arrange") or
        std.mem.eql(u8, name, "ui_scroll") or std.mem.eql(u8, name, "ui_move"))
    {
        prefers = .window;
    }
    if (std.mem.startsWith(u8, name, "browser_")) prefers = .window;
    if (std.mem.eql(u8, name, "ui_focus")) prefers = .selection;
    if (std.mem.eql(u8, name, "shell_run") or std.mem.eql(u8, name, "mcp_call")) prefers = .none;
    if (std.mem.eql(u8, name, "clipboard_set")) prefers = .none;
    if (submission) prefers = .ax_value;
    return .{
        .class = class,
        .mutating = true,
        .submission = submission,
        .prefers = prefers,
    };
}

pub const EffectFields = struct {
    dispatch: ?DispatchStatus = null,
    status: ?EffectStatus = null,
    evidence: ?Evidence = null,
    changed: ?bool = null,
};

pub fn parseDispatch(raw: ?[]const u8) ?DispatchStatus {
    const text = raw orelse return null;
    if (std.mem.eql(u8, text, "not_sent")) return .not_sent;
    if (std.mem.eql(u8, text, "sent")) return .sent;
    if (std.mem.eql(u8, text, "uncertain")) return .uncertain;
    return null;
}

pub fn parseStatus(raw: ?[]const u8) ?EffectStatus {
    const text = raw orelse return null;
    if (std.mem.eql(u8, text, "none")) return .none;
    if (std.mem.eql(u8, text, "verified")) return .verified;
    if (std.mem.eql(u8, text, "contradicted")) return .contradicted;
    if (std.mem.eql(u8, text, "unknown")) return .unknown;
    return null;
}

pub fn parseEvidence(raw: ?[]const u8) ?Evidence {
    const text = raw orelse return null;
    if (std.mem.eql(u8, text, "none")) return .none;
    if (std.mem.eql(u8, text, "ax_value")) return .ax_value;
    if (std.mem.eql(u8, text, "selection")) return .selection;
    if (std.mem.eql(u8, text, "window")) return .window;
    if (std.mem.eql(u8, text, "visual")) return .visual;
    return null;
}

/// Reads the optional `effect` object and top-level `evidence`/`changed`
/// fields from a tool result output. Unknown enum strings are ignored.
pub fn parseEffectFields(arena: Allocator, output_json: []const u8) EffectFields {
    var fields = EffectFields{};
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, output_json, .{}) catch return fields;
    const obj = switch (value) {
        .object => |o| o,
        else => return fields,
    };
    if (obj.get("effect")) |effect_value| {
        if (effect_value == .object) {
            const e = effect_value.object;
            fields.dispatch = parseDispatch(objString(e, "dispatch"));
            fields.status = parseStatus(objString(e, "status"));
            fields.evidence = parseEvidence(objString(e, "evidence"));
            fields.changed = objBool(e, "changed");
        }
    }
    if (fields.evidence == null) fields.evidence = parseEvidence(objString(obj, "evidence"));
    if (fields.changed == null) fields.changed = objBool(obj, "changed");
    return fields;
}

fn evidenceIsStructured(evidence: Evidence) bool {
    return evidence == .ax_value or evidence == .selection or evidence == .window;
}

fn statusFromOutput(name: []const u8, obj: ?std.json.ObjectMap) EffectStatus {
    if (std.mem.eql(u8, name, "shell_run")) {
        if (objBool(obj, "timed_out") orelse false) return .contradicted;
        const code = objInt(obj, "exit_code") orelse return .unknown;
        return if (code == 0) .verified else .contradicted;
    }
    if (std.mem.eql(u8, name, "mcp_call")) {
        const ok = objBool(obj, "ok") orelse return .unknown;
        return if (ok) .verified else .contradicted;
    }
    if (std.mem.eql(u8, name, "app_open") or std.mem.eql(u8, name, "window_focus")) {
        const front = objBool(obj, "frontmost") orelse return .unknown;
        return if (front) .verified else .contradicted;
    }
    if (std.mem.eql(u8, name, "open_url")) {
        const opened = objBool(obj, "opened") orelse return .unknown;
        return if (opened) .verified else .contradicted;
    }
    if (std.mem.eql(u8, name, "window_arrange")) {
        if (objHasNumber(obj, "w") and objHasNumber(obj, "h") and objHasNumber(obj, "x") and objHasNumber(obj, "y")) return .verified;
        return .unknown;
    }
    if (std.mem.eql(u8, name, "ui_focus")) {
        const focused = objBool(obj, "focused") orelse return .unknown;
        return if (focused) .verified else .contradicted;
    }
    if (std.mem.eql(u8, name, "ui_move")) {
        const moved = objBool(obj, "moved") orelse return .unknown;
        return if (moved) .verified else .contradicted;
    }
    if (std.mem.eql(u8, name, "clipboard_set")) {
        const set = objBool(obj, "set") orelse return .unknown;
        return if (set) .verified else .contradicted;
    }
    if (std.mem.eql(u8, name, "browser_tab_select")) {
        const selected = objBool(obj, "selected") orelse return .unknown;
        return if (selected) .verified else .contradicted;
    }
    if (std.mem.startsWith(u8, name, "browser_")) {
        const ok = objBool(obj, "ok") orelse return .unknown;
        return if (ok) .verified else .contradicted;
    }
    // ui_click, ui_press, ui_type, ui_keys, ui_set_value, ui_scroll and
    // skills steps all report a `changed` flag, handled by the caller.
    return .unknown;
}

/// Evaluates a tool result against the expected effect. Structured evidence
/// wins; a visual change alone can never prove a submission.
pub fn evaluate(
    arena: Allocator,
    name: []const u8,
    args_json: []const u8,
    ok: bool,
    output_json: []const u8,
    target_title: ?[]const u8,
) Allocator.Error!Outcome {
    const exp = expectation(name, args_json, target_title);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, output_json, .{}) catch null;
    const obj: ?std.json.ObjectMap = if (parsed) |v| switch (v) {
        .object => |o| o,
        else => null,
    } else null;
    const fields = parseEffectFields(arena, output_json);
    const changed = fields.changed orelse objBool(obj, "changed");
    var outcome = Outcome{
        .expectation = exp,
        .changed = changed,
        .evidence = fields.evidence orelse .none,
        .explicit = fields.status != null or fields.evidence != null or fields.dispatch != null,
    };
    if (!exp.mutating) {
        outcome.dispatch = if (ok) .sent else .not_sent;
        outcome.status = .none;
        outcome.note = "read only";
        return outcome;
    }
    outcome.dispatch = fields.dispatch orelse .sent;
    if (!ok) {
        outcome.status = .contradicted;
        outcome.note = "the tool returned an error";
        return outcome;
    }
    if (fields.status) |explicit_status| {
        outcome.status = explicit_status;
        if (explicit_status == .verified and exp.submission and !evidenceIsStructured(outcome.evidence)) {
            outcome.status = .unknown;
            outcome.note = "a visual change alone cannot prove submission";
            return outcome;
        }
        if (explicit_status == .verified and outcome.evidence == .visual and exp.submission) {
            outcome.status = .unknown;
            outcome.note = "a visual change alone cannot prove submission";
            return outcome;
        }
        outcome.note = switch (outcome.status) {
            .verified => "verified by structured result",
            .contradicted => "the result contradicted the expected effect",
            .unknown => "the result could not be verified",
            .none => "no effect was expected",
        };
        return outcome;
    }
    if (exp.submission) {
        if (changed == false) {
            outcome.status = .contradicted;
            outcome.note = "the action did not change anything";
        } else if (changed == true and evidenceIsStructured(outcome.evidence)) {
            outcome.status = .verified;
            outcome.note = "verified by structured evidence";
        } else if (changed == true) {
            outcome.status = .unknown;
            outcome.note = "a changed frame alone cannot prove submission";
        } else {
            outcome.status = .unknown;
            outcome.note = "no evidence that the submission took effect";
        }
        return outcome;
    }
    if (changed) |c| {
        if (!c) {
            outcome.status = .contradicted;
            outcome.note = "the action did not change anything";
        } else if ((std.mem.startsWith(u8, name, "ui_") or std.mem.startsWith(u8, name, "browser_")) and
            !evidenceIsStructured(outcome.evidence))
        {
            outcome.status = .unknown;
            outcome.note = "dispatch needs a fresh observation of the expected outcome";
        } else {
            outcome.status = .verified;
            outcome.note = if (outcome.evidence == .visual) "verified by a bounded visual change" else "verified by the change result";
        }
        return outcome;
    }
    outcome.status = statusFromOutput(name, obj);
    outcome.note = switch (outcome.status) {
        .verified => "verified by the tool result",
        .contradicted => "the tool result contradicted the expected effect",
        .unknown => "no structured evidence that the action took effect",
        .none => "no effect was expected",
    };
    if (outcome.status == .verified and exp.prefers == .window) outcome.evidence = .window;
    return outcome;
}

/// Short safe feedback appended to tool results for the model. Contains only
/// generated status words, never screen or argument text.
pub fn formatNote(outcome: Outcome, buf: []u8) []const u8 {
    return switch (outcome.status) {
        .verified => std.fmt.bufPrint(buf, "Effect: verified ({s}).", .{evidenceName(outcome.evidence)}) catch "Effect: verified.",
        .contradicted => std.fmt.bufPrint(buf, "Effect: contradicted ({s}).", .{evidenceName(outcome.evidence)}) catch "Effect: contradicted.",
        .unknown => std.fmt.bufPrint(buf, "Effect: unverified ({s}).", .{evidenceName(outcome.evidence)}) catch "Effect: unverified.",
        .none => "",
    };
}

/// Semantic digest of an observation. Element ids, coordinates and layout are
/// excluded so two reads of the same semantic screen compare equal even when
/// the app assigned different `#N` ids or positions.
pub fn semanticDigest(arena: Allocator, output_json: []const u8) ?u64 {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, output_json, .{}) catch return null;
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    var h = std.hash.Wyhash.init(0);
    const sep = [_]u8{0};
    const addString = struct {
        fn f(hasher: *std.hash.Wyhash, s: []const u8) void {
            hasher.update(s);
            hasher.update(&sep);
        }
    }.f;
    if (objString(obj, "app")) |s| addString(&h, s);
    if (objString(obj, "title")) |s| addString(&h, s);
    if (objString(obj, "url")) |s| addString(&h, s);
    if (objString(obj, "text")) |s| addString(&h, s);
    if (obj.get("elements")) |els| {
        if (els == .array) {
            for (els.array.items) |item| {
                const el = switch (item) {
                    .object => |o| o,
                    else => continue,
                };
                if (objString(el, "role")) |s| addString(&h, s);
                if (objString(el, "title")) |s| addString(&h, s);
                if (objString(el, "name")) |s| addString(&h, s);
                if (objString(el, "value")) |s| addString(&h, s);
                addString(&h, "\n");
            }
        }
    }
    return h.final();
}

pub const LoopDetector = struct {
    history: [6]u64 = undefined,
    len: usize = 0,

    pub fn init() LoopDetector {
        return .{};
    }

    fn push(self: *LoopDetector, digest: u64) void {
        if (self.len < self.history.len) {
            self.history[self.len] = digest;
            self.len += 1;
            return;
        }
        var i: usize = 1;
        while (i < self.history.len) : (i += 1) {
            self.history[i - 1] = self.history[i];
        }
        self.history[self.history.len - 1] = digest;
    }

    /// Feeds one semantic state digest. Returns true when a navigation loop
    /// is detected: an A B A B alternation, or the same semantic state seen
    /// three times in the recent window.
    pub fn observe(self: *LoopDetector, digest: u64) bool {
        self.push(digest);
        const h = self.history[0..self.len];
        if (h.len >= 4) {
            const n = h.len;
            if (h[n - 1] == h[n - 3] and h[n - 2] == h[n - 4] and h[n - 1] != h[n - 2]) return true;
        }
        var count: usize = 0;
        for (h) |item| {
            if (item == digest) count += 1;
        }
        return count >= 3;
    }
};

pub const ActionState = enum { pending, verified, contradicted, unknown, none };

pub fn actionStateName(state: ActionState) []const u8 {
    return switch (state) {
        .pending => "pending",
        .verified => "verified",
        .contradicted => "contradicted",
        .unknown => "unknown",
        .none => "none",
    };
}

pub const TrackedAction = struct {
    name: []u8,
    signature: []u8,
    expectation: Expectation,
    state: ActionState = .pending,
    evidence: Evidence = .none,
    dispatch: DispatchStatus = .sent,
    baseline_digest: ?u64 = null,
    obs_at_begin: usize = 0,
    reobserve_used: bool = false,
};

/// Per-turn record of mutating actions and their effect states.
pub const Tracker = struct {
    gpa: Allocator,
    screen: ?[]u8 = null,
    actions: std.ArrayList(TrackedAction) = .empty,
    observations: usize = 0,
    reobserve_used: bool = false,

    pub fn init(gpa: Allocator) Tracker {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Tracker) void {
        for (self.actions.items) |action| {
            self.gpa.free(action.name);
            self.gpa.free(action.signature);
        }
        if (self.screen) |old| self.gpa.free(old);
        self.actions.deinit(self.gpa);
        self.* = undefined;
    }

    fn makeSignature(gpa: Allocator, name: []const u8, args_json: []const u8) Allocator.Error![]u8 {
        const need = name.len + 1 + args_json.len;
        const out = try gpa.alloc(u8, need);
        @memcpy(out[0..name.len], name);
        out[name.len] = 0;
        @memcpy(out[name.len + 1 ..], args_json);
        return out;
    }

    pub fn begin(
        self: *Tracker,
        name: []const u8,
        args_json: []const u8,
        expectation_value: Expectation,
        baseline_digest: ?u64,
    ) Allocator.Error!usize {
        const name_copy = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(name_copy);
        const sig = try makeSignature(self.gpa, name, args_json);
        errdefer self.gpa.free(sig);
        try self.actions.append(self.gpa, .{
            .name = name_copy,
            .signature = sig,
            .expectation = expectation_value,
            .state = .pending,
            .baseline_digest = baseline_digest,
            .obs_at_begin = self.observations,
        });
        return self.actions.items.len - 1;
    }

    pub fn resolve(self: *Tracker, index: usize, outcome: Outcome) void {
        if (index >= self.actions.items.len) return;
        const action = &self.actions.items[index];
        action.dispatch = outcome.dispatch;
        action.evidence = outcome.evidence;
        action.state = switch (outcome.status) {
            .verified => .verified,
            .contradicted => .contradicted,
            .unknown => .unknown,
            .none => .none,
        };
    }

    /// True when replaying this call would repeat a write whose effect is not
    /// known (or a contradicted write before a fresh observation).
    pub fn blocksReplay(self: *const Tracker, name: []const u8, args_json: []const u8) bool {
        var i = self.actions.items.len;
        while (i > 0) {
            i -= 1;
            const action = self.actions.items[i];
            if (!std.mem.eql(u8, action.name, name)) continue;
            if (action.signature.len != name.len + 1 + args_json.len) continue;
            if (!std.mem.eql(u8, action.signature[name.len + 1 ..], args_json)) continue;
            return switch (action.state) {
                .pending => true,
                .unknown => true,
                .contradicted => self.observations <= action.obs_at_begin,
                .verified, .none => false,
            };
        }
        return false;
    }

    /// A digest can detect a loop, but cannot attest to any specific effect.
    pub fn observe(self: *Tracker, _: u64) ?usize {
        self.observations += 1;
        return null;
    }

    pub fn readScreen(self: *Tracker, data: []const u8) void {
        const previous = self.screen;
        defer if (previous) |old| self.gpa.free(old);
        self.screen = if (data.len <= 1024 * 1024) self.gpa.dupe(u8, data) catch null else null;
        const before = previous orelse return;
        if (self.actions.items.len == 0) return;
        const action = &self.actions.items[self.actions.items.len - 1];
        if (action.expectation.submission or action.expectation.class == .consequential_change or
            (action.state != .unknown and action.state != .contradicted) or self.observations != action.obs_at_begin) return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        if (@import("discovery.zig").confirmed(arena.allocator(), before, data, action.name, action.signature[action.name.len + 1 ..])) {
            action.state = .verified;
            action.evidence = .ax_value;
        }
    }

    pub fn lastMutating(self: *const Tracker) ?*const TrackedAction {
        if (self.actions.items.len == 0) return null;
        return &self.actions.items[self.actions.items.len - 1];
    }

    /// Last mutating action that is still contradicted or unknown.
    pub fn lastUnresolved(self: *const Tracker) ?*const TrackedAction {
        const last = self.lastMutating() orelse return null;
        return switch (last.state) {
            .contradicted, .unknown, .pending => last,
            .verified, .none => null,
        };
    }

    /// Allows one bounded verification read or replan per turn.
    pub fn takeReobserve(self: *Tracker) bool {
        if (self.reobserve_used) return false;
        self.reobserve_used = true;
        return true;
    }

    pub fn verifiedCount(self: *const Tracker) usize {
        var n: usize = 0;
        for (self.actions.items) |action| {
            if (action.state == .verified) n += 1;
        }
        return n;
    }
};

// --- tests -----------------------------------------------------------------

fn expectStatus(expected: EffectStatus, actual: Outcome) !void {
    try std.testing.expectEqual(expected, actual.status);
}

test "read tools need no desktop evidence and mutating tools classify" {
    try std.testing.expectEqual(EffectClass.read, classify("screen_read", "{}", null));
    try std.testing.expectEqual(EffectClass.read, classify("notes_get", "{}", null));
    try std.testing.expectEqual(EffectClass.read, classify("cursor_point", "{\"x\":1,\"y\":2}", null));
    try std.testing.expectEqual(EffectClass.reversible_change, classify("app_open", "{\"name\":\"Notes\"}", null));
    try std.testing.expectEqual(EffectClass.prohibited_interaction, classify("unknown_tool", "{}", null));
    try std.testing.expectEqual(EffectClass.consequential_change, classify("shell_run", "{\"command\":\"ls\"}", null));
    try std.testing.expectEqual(EffectClass.consequential_change, classify("ui_click", "{\"target\":\"#1\"}", "Send"));
    try std.testing.expectEqual(EffectClass.reversible_change, classify("ui_click", "{\"target\":\"#2\"}", "Cancel"));
    try std.testing.expect(expectation("ui_type", "{\"text\":\"hi\",\"enter\":true}", null).submission);
    try std.testing.expect(!expectation("ui_type", "{\"text\":\"hi\"}", null).submission);
    try std.testing.expect(expectation("ui_keys", "{\"keys\":\"cmd+return\"}", null).submission);
    try std.testing.expect(!expectation("ui_keys", "{\"keys\":\"cmd+s\"}", null).submission);
}

test "evaluation: unchanged field fails, visual cannot prove submission" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const unchanged = try evaluate(a, "ui_type", "{\"text\":\"hi\",\"target\":\"#1\"}", true, "{\"changed\":false}", "Draft");
    try expectStatus(.contradicted, unchanged);
    try std.testing.expect(unchanged.changed == false);

    const changed = try evaluate(a, "ui_type", "{\"text\":\"hi\",\"target\":\"#1\"}", true, "{\"changed\":true}", "Draft");
    try expectStatus(.unknown, changed);

    // Pressing Return is a submission: a changed frame alone is unverified.
    const visual_submit = try evaluate(a, "ui_type", "{\"text\":\"hi\",\"enter\":true}", true, "{\"changed\":true,\"evidence\":\"visual\"}", "Draft");
    try expectStatus(.unknown, visual_submit);

    // Structured AX evidence proves the submission.
    const ax_submit = try evaluate(
        a,
        "ui_type",
        "{\"text\":\"hi\",\"enter\":true}",
        true,
        "{\"changed\":true,\"effect\":{\"dispatch\":\"sent\",\"status\":\"verified\",\"evidence\":\"ax_value\",\"changed\":true}}",
        "Draft",
    );
    try expectStatus(.verified, ax_submit);
    try std.testing.expectEqual(Evidence.ax_value, ax_submit.evidence);

    // Explicit verified with visual evidence on a submit is downgraded.
    const explicit_visual = try evaluate(
        a,
        "ui_keys",
        "{\"keys\":\"return\"}",
        true,
        "{\"effect\":{\"status\":\"verified\",\"evidence\":\"visual\"}}",
        null,
    );
    try expectStatus(.unknown, explicit_visual);

    // Read tools never create an effect requirement.
    const read = try evaluate(a, "screen_read", "{}", true, "{\"changed\":true}", null);
    try expectStatus(.none, read);
    try std.testing.expect(!read.expectation.mutating);

    // Shell exit code is structured evidence.
    const shell_ok = try evaluate(a, "shell_run", "{\"command\":\"ls\"}", true, "{\"exit_code\":0,\"output\":\"x\",\"timed_out\":false}", null);
    try expectStatus(.verified, shell_ok);
    const shell_bad = try evaluate(a, "shell_run", "{\"command\":\"ls\"}", true, "{\"exit_code\":2,\"timed_out\":false}", null);
    try expectStatus(.contradicted, shell_bad);
    const shell_timeout = try evaluate(a, "shell_run", "{\"command\":\"sleep\"}", true, "{\"exit_code\":0,\"timed_out\":true}", null);
    try expectStatus(.contradicted, shell_timeout);

    // Missing changed flag on a UI action is unknown, not verified.
    const missing = try evaluate(a, "ui_scroll", "{\"direction\":\"down\"}", true, "{}", null);
    try expectStatus(.unknown, missing);
}

test "semantic digest ignores ids and coordinates but sees state changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one =
        \\{"app":"Editor","title":"Draft A","elements":[{"id":1,"role":"AXTextField","title":"Draft","value":"old","x":10,"y":20,"w":100,"h":20}],"text":"hello"}
    ;
    const renumbered =
        \\{"app":"Editor","title":"Draft A","elements":[{"id":9,"role":"AXTextField","title":"Draft","value":"old","x":50,"y":70,"w":120,"h":20}],"text":"hello"}
    ;
    const changed =
        \\{"app":"Editor","title":"Draft A","elements":[{"id":1,"role":"AXTextField","title":"Draft","value":"new","x":10,"y":20,"w":100,"h":20}],"text":"hello"}
    ;
    const d1 = semanticDigest(a, one).?;
    try std.testing.expectEqual(d1, semanticDigest(a, renumbered).?);
    try std.testing.expect(d1 != semanticDigest(a, changed).?);
    try std.testing.expect(semanticDigest(a, "not json") == null);
}

test "loop detector stops alternating and repeated semantic states" {
    var detector = LoopDetector.init();
    try std.testing.expect(!detector.observe(1));
    try std.testing.expect(!detector.observe(2));
    try std.testing.expect(!detector.observe(1));
    try std.testing.expect(detector.observe(2)); // A B A B

    var repeated = LoopDetector.init();
    try std.testing.expect(!repeated.observe(5));
    try std.testing.expect(!repeated.observe(5));
    try std.testing.expect(repeated.observe(5));

    var distinct = LoopDetector.init();
    for (0..10) |i| try std.testing.expect(!distinct.observe(@intCast(i + 1)));
}

test "tracker never replays an uncertain write and verifies slow change once" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tracker = Tracker.init(gpa);
    defer tracker.deinit();

    const exp_attr = expectation("ui_set_value", "{\"target\":\"#1\",\"value\":\"x\"}", "Draft");
    const idx = try tracker.begin("ui_set_value", "{\"target\":\"#1\",\"value\":\"x\"}", exp_attr, 100);
    try std.testing.expect(tracker.blocksReplay("ui_set_value", "{\"target\":\"#1\",\"value\":\"x\"}"));
    const unknown = try evaluate(a, "ui_set_value", "{\"target\":\"#1\",\"value\":\"x\"}", true, "{\"effect\":{\"dispatch\":\"sent\",\"status\":\"unknown\"}}", "Draft");
    tracker.resolve(idx, unknown);
    try std.testing.expectEqual(ActionState.unknown, tracker.lastMutating().?.state);
    // Unknown writes stay blocked even after an observation until resolved.
    try std.testing.expect(tracker.blocksReplay("ui_set_value", "{\"target\":\"#1\",\"value\":\"x\"}"));
    _ = tracker.observe(100);
    try std.testing.expect(tracker.blocksReplay("ui_set_value", "{\"target\":\"#1\",\"value\":\"x\"}"));

    // A slow change seen on a later observation verifies the action once.
    tracker.readScreen(try @import("fixtures.zig").editorScreen(a, .{ .draft_b = "old" }));
    const idx2 = try tracker.begin("ui_set_value", "{\"target\":\"#2\",\"value\":\"y\"}", exp_attr, 100);
    const slow = try evaluate(a, "ui_set_value", "{\"target\":\"#2\",\"value\":\"y\"}", true, "{\"changed\":false}", "Draft");
    tracker.resolve(idx2, slow);
    try std.testing.expectEqual(ActionState.contradicted, tracker.lastMutating().?.state);
    try std.testing.expect(tracker.blocksReplay("ui_set_value", "{\"target\":\"#2\",\"value\":\"y\"}"));
    tracker.readScreen(try @import("fixtures.zig").editorScreen(a, .{ .draft_b = "y", .id_base = 12 }));
    _ = tracker.observe(200);
    try std.testing.expectEqual(ActionState.verified, tracker.lastMutating().?.state);
    try std.testing.expectEqual(ActionState.verified, tracker.lastMutating().?.state);
    try std.testing.expect(tracker.observe(200) == null); // recognized once
    try std.testing.expect(!tracker.blocksReplay("ui_set_value", "{\"target\":\"#2\",\"value\":\"y\"}"));
    try std.testing.expectEqual(@as(usize, 1), tracker.verifiedCount());
    try std.testing.expect(tracker.takeReobserve());
    try std.testing.expect(!tracker.takeReobserve());
}

test "tracker does not verify submission from a changed frame" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tracker = Tracker.init(gpa);
    defer tracker.deinit();
    const args = "{\"text\":\"send\",\"enter\":true}";
    const exp_submit = expectation("ui_type", args, "Body");
    const idx = try tracker.begin("ui_type", args, exp_submit, 10);
    const outcome = try evaluate(a, "ui_type", args, true, "{\"changed\":true,\"evidence\":\"visual\"}", "Body");
    tracker.resolve(idx, outcome);
    try std.testing.expectEqual(ActionState.unknown, tracker.lastMutating().?.state);
    try std.testing.expect(tracker.observe(99) == null);
    try std.testing.expectEqual(ActionState.unknown, tracker.lastMutating().?.state);
}
