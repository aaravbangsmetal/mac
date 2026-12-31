//! Shared event vocabulary for CLI routes and the byte-level framing helper
//! that turns a stream of chunks into lines.
//!
//! Codecs (`codex_protocol`, `claude_stream`, `acp`) own their wire formats
//! and normalise into `CliEvent`. All strings in an event are allocated with
//! the allocator passed to the parser; `CliEvent.free` releases them. Callers
//! that parse one line at a time can use an arena instead.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Coarse tool category used for generic progress labels. Never contains
/// arguments or command text.
pub const ToolKind = enum { command, edit, tool };

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    /// Always valid JSON; `{}` when the route omitted arguments.
    arguments_json: []const u8,
    kind: ToolKind = .tool,
};

pub const ToolResult = struct {
    id: []const u8,
    ok: bool,
    text: []const u8,
};

pub const CliEvent = union(enum) {
    text_delta: []const u8,
    tool_call: ToolCall,
    tool_result: ToolResult,
    turn_done,
    error_code: []const u8,
    ignored,

    /// Frees the strings owned by this event. Only valid for events produced
    /// by the codecs (never for a literal built by hand from borrowed slices).
    pub fn free(self: CliEvent, alloc: Allocator) void {
        switch (self) {
            .text_delta => |text| alloc.free(text),
            .tool_call => |call| {
                alloc.free(call.id);
                alloc.free(call.name);
                alloc.free(call.arguments_json);
            },
            .tool_result => |res| {
                alloc.free(res.id);
                alloc.free(res.text);
            },
            .error_code => |code| alloc.free(code),
            .turn_done, .ignored => {},
        }
    }
};

/// Appends a text delta to `out`; returns true when `e` was a text event.
/// The event keeps ownership of its own strings; the bytes are copied.
pub fn mergeText(alloc: Allocator, out: *std.ArrayList(u8), e: CliEvent) Allocator.Error!bool {
    switch (e) {
        .text_delta => |text| {
            try out.appendSlice(alloc, text);
            return true;
        },
        else => return false,
    }
}

/// Incrementally collects stream bytes and yields complete lines.
///
/// Handles LF and CRLF terminators, keeps partial lines across calls, and
/// bounds memory: a line longer than `max_line_bytes` is discarded and
/// reported as `error.LineTooLong` in stream order, after which framing
/// continues with the next line. The transport is responsible for feeding
/// bytes (in any chunking) into `append` and calling `nextLine` until it
/// returns null.
pub const LineBuffer = struct {
    pub const max_line_bytes: usize = 4 * 1024 * 1024;
    const compact_threshold: usize = 64 * 1024;

    const Entry = struct {
        len: usize,
        too_long: bool = false,
    };

    /// Payload bytes of completed-but-unread lines followed by the bytes of
    /// the current incomplete line.
    bytes: std.ArrayList(u8) = .empty,
    start: usize = 0,
    /// Sum of `len` over unread completed entries; the remaining bytes in
    /// `bytes[start..]` belong to the incomplete line.
    ready_len: usize = 0,
    entries: std.ArrayList(Entry) = .empty,
    entry_head: usize = 0,
    /// Set after an overlong unterminated line was reported: incoming bytes
    /// are dropped until its terminating newline arrives.
    dropping: bool = false,

    pub fn deinit(self: *LineBuffer, alloc: Allocator) void {
        self.bytes.deinit(alloc);
        self.entries.deinit(alloc);
        self.* = .{};
    }

    pub fn reset(self: *LineBuffer) void {
        self.bytes.clearRetainingCapacity();
        self.entries.clearRetainingCapacity();
        self.start = 0;
        self.ready_len = 0;
        self.entry_head = 0;
        self.dropping = false;
    }

    /// Buffered bytes not yet handed out (complete lines plus any partial).
    pub fn pendingLen(self: *const LineBuffer) usize {
        return self.bytes.items.len - self.start;
    }

    fn partialLen(self: *const LineBuffer) usize {
        return (self.bytes.items.len - self.start) - self.ready_len;
    }

    fn dropPartial(self: *LineBuffer) void {
        self.bytes.items.len = self.start + self.ready_len;
    }

    fn maybeCompact(self: *LineBuffer) void {
        if (self.entry_head == self.entries.items.len) {
            // No ready lines: keep only the incomplete tail (if any).
            self.entries.clearRetainingCapacity();
            self.entry_head = 0;
            self.ready_len = 0;
            const remaining = self.bytes.items.len - self.start;
            if (remaining > 0) {
                std.mem.copyForwards(u8, self.bytes.items[0..remaining], self.bytes.items[self.start..]);
            }
            self.bytes.items.len = remaining;
            self.start = 0;
            return;
        }
        if (self.start >= compact_threshold and self.start * 2 >= self.bytes.items.len) {
            const remaining = self.bytes.items.len - self.start;
            std.mem.copyForwards(u8, self.bytes.items[0..remaining], self.bytes.items[self.start..]);
            self.bytes.items.len = remaining;
            self.start = 0;
        }
    }

    /// Feeds bytes from the transport. Never fails on content; only
    /// allocation can fail. Overlong lines are recorded as errors and dropped.
    pub fn append(self: *LineBuffer, alloc: Allocator, input: []const u8) Allocator.Error!void {
        self.maybeCompact();
        var rest = input;
        while (rest.len > 0) {
            if (self.dropping) {
                const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse return;
                self.dropping = false;
                rest = rest[nl + 1 ..];
                continue;
            }
            if (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
                var segment = rest[0..nl];
                if (segment.len > 0 and segment[segment.len - 1] == '\r') {
                    segment = segment[0 .. segment.len - 1];
                }
                const pending = self.partialLen();
                if (pending + segment.len > max_line_bytes) {
                    self.dropPartial();
                    try self.entries.append(alloc, .{ .len = 0, .too_long = true });
                } else {
                    try self.bytes.appendSlice(alloc, segment);
                    const total = pending + segment.len;
                    try self.entries.append(alloc, .{ .len = total });
                    self.ready_len += total;
                }
                rest = rest[nl + 1 ..];
            } else {
                if (self.partialLen() + rest.len > max_line_bytes) {
                    // The unfinished line is already too long; report it now
                    // and discard the rest until its newline shows up.
                    self.dropPartial();
                    try self.entries.append(alloc, .{ .len = 0, .too_long = true });
                    self.dropping = true;
                } else {
                    try self.bytes.appendSlice(alloc, rest);
                }
                return;
            }
        }
    }

    /// Returns the next complete line without its terminator, or null when no
    /// complete line is buffered. The caller owns the returned slice.
    pub fn nextLine(self: *LineBuffer, alloc: Allocator) (Allocator.Error || error{LineTooLong})!?[]u8 {
        if (self.entry_head >= self.entries.items.len) return null;
        const entry = self.entries.items[self.entry_head];
        if (entry.too_long) {
            self.entry_head += 1;
            self.maybeCompact();
            return error.LineTooLong;
        }
        // Duplicate before advancing so an allocation failure is retryable.
        const line = try alloc.dupe(u8, self.bytes.items[self.start .. self.start + entry.len]);
        self.start += entry.len;
        self.ready_len -= entry.len;
        self.entry_head += 1;
        self.maybeCompact();
        return line;
    }

    /// Returns a trailing unterminated line at end of stream, if any. Call
    /// only after `nextLine` returned null; any undrained complete lines are
    /// discarded.
    pub fn flush(self: *LineBuffer, alloc: Allocator) Allocator.Error!?[]u8 {
        // Only the bytes after the last complete line belong to the tail.
        const tail_start = self.start + self.ready_len;
        const was_dropping = self.dropping;
        const tail = self.bytes.items[tail_start..];
        const line: ?[]u8 = if (was_dropping or tail.len == 0)
            null
        else
            try alloc.dupe(u8, tail);
        self.entries.clearRetainingCapacity();
        self.entry_head = 0;
        self.ready_len = 0;
        self.dropping = false;
        self.bytes.clearRetainingCapacity();
        self.start = 0;
        return line;
    }
};

test "mergeText appends deltas and ignores other events" {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try std.testing.expect(try mergeText(alloc, &out, .{ .text_delta = "Hel" }));
    try std.testing.expect(!try mergeText(alloc, &out, .turn_done));
    try std.testing.expect(try mergeText(alloc, &out, .{ .text_delta = "lo" }));
    try std.testing.expectEqualStrings("Hello", out.items);
}

test "LineBuffer reassembles partial chunks" {
    const alloc = std.testing.allocator;
    var lb: LineBuffer = .{};
    defer lb.deinit(alloc);

    try lb.append(alloc, "hel");
    try std.testing.expect((try lb.nextLine(alloc)) == null);
    try std.testing.expectEqual(@as(usize, 3), lb.pendingLen());

    try lb.append(alloc, "lo\nwor");
    const first = (try lb.nextLine(alloc)).?;
    defer alloc.free(first);
    try std.testing.expectEqualStrings("hello", first);
    try std.testing.expect((try lb.nextLine(alloc)) == null);

    try lb.append(alloc, "ld\n\nend");
    const second = (try lb.nextLine(alloc)).?;
    defer alloc.free(second);
    try std.testing.expectEqualStrings("world", second);
    const empty = (try lb.nextLine(alloc)).?;
    defer alloc.free(empty);
    try std.testing.expectEqualStrings("", empty);
    try std.testing.expect((try lb.nextLine(alloc)) == null);

    const tail = (try lb.flush(alloc)).?;
    defer alloc.free(tail);
    try std.testing.expectEqualStrings("end", tail);
    try std.testing.expect((try lb.flush(alloc)) == null);
}

test "LineBuffer strips CRLF and yields multiple lines from one chunk" {
    const alloc = std.testing.allocator;
    var lb: LineBuffer = .{};
    defer lb.deinit(alloc);

    try lb.append(alloc, "one\r\ntwo\r\nthree\n");
    const expected = [_][]const u8{ "one", "two", "three" };
    for (expected) |want| {
        const line = (try lb.nextLine(alloc)).?;
        defer alloc.free(line);
        try std.testing.expectEqualStrings(want, line);
    }
    try std.testing.expect((try lb.nextLine(alloc)) == null);
    try std.testing.expectEqual(@as(usize, 0), lb.pendingLen());
}

test "LineBuffer reports overlong lines in order and recovers" {
    const alloc = std.testing.allocator;
    var lb: LineBuffer = .{};
    defer lb.deinit(alloc);

    const big = try alloc.alloc(u8, LineBuffer.max_line_bytes + 1);
    defer alloc.free(big);
    @memset(big, 'a');

    try lb.append(alloc, "first\n");
    try lb.append(alloc, big);
    try lb.append(alloc, "\nlast\n");

    const first = (try lb.nextLine(alloc)).?;
    defer alloc.free(first);
    try std.testing.expectEqualStrings("first", first);
    try std.testing.expectError(error.LineTooLong, lb.nextLine(alloc));
    const last = (try lb.nextLine(alloc)).?;
    defer alloc.free(last);
    try std.testing.expectEqualStrings("last", last);
    try std.testing.expect((try lb.nextLine(alloc)) == null);
}

test "LineBuffer drops the remainder of an overlong unterminated line" {
    const alloc = std.testing.allocator;
    var lb: LineBuffer = .{};
    defer lb.deinit(alloc);

    const big = try alloc.alloc(u8, LineBuffer.max_line_bytes + 10);
    defer alloc.free(big);
    @memset(big, 'x');

    try lb.append(alloc, big);
    try std.testing.expectError(error.LineTooLong, lb.nextLine(alloc));
    try std.testing.expect((try lb.nextLine(alloc)) == null);

    try lb.append(alloc, "tail-of-bad-line\nnext\n");
    const next = (try lb.nextLine(alloc)).?;
    defer alloc.free(next);
    try std.testing.expectEqualStrings("next", next);
    try std.testing.expect((try lb.nextLine(alloc)) == null);
}

test "LineBuffer flush returns only the unterminated tail and discards undrained lines" {
    const alloc = std.testing.allocator;
    var lb: LineBuffer = .{};
    defer lb.deinit(alloc);

    try lb.append(alloc, "complete\ntail");
    // Called without draining: the complete line is discarded, not merged
    // into the trailing partial line.
    const tail = (try lb.flush(alloc)).?;
    defer alloc.free(tail);
    try std.testing.expectEqualStrings("tail", tail);
    try std.testing.expect((try lb.nextLine(alloc)) == null);
    try std.testing.expect((try lb.flush(alloc)) == null);
}

test "LineBuffer reset clears partial state" {
    const alloc = std.testing.allocator;
    var lb: LineBuffer = .{};
    defer lb.deinit(alloc);

    try lb.append(alloc, "partial\nleftover");
    lb.reset();
    try std.testing.expect((try lb.nextLine(alloc)) == null);
    try std.testing.expect((try lb.flush(alloc)) == null);
    try lb.append(alloc, "fresh\n");
    const line = (try lb.nextLine(alloc)).?;
    defer alloc.free(line);
    try std.testing.expectEqualStrings("fresh", line);
}
