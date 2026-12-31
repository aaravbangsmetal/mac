//! Bounded, in-memory context notes.
//!
//! A fixed-capacity store keyed by `(kind, key)` that lives only in engine
//! memory for the duration of a session. Keys are ASCII-case-insensitive.
//! Putting an existing key overwrites its text and refreshes its recency.
//! When full, the least recently used entry is evicted. Nothing here reads
//! or writes disk and nothing allocates: keys and texts are copied into
//! inline buffers (truncated at a UTF-8 boundary when too long).

const std = @import("std");

pub const NoteKind = enum { app, window, fact };

pub const Note = struct {
    kind: NoteKind,
    text: []const u8,
};

pub const ContextNotes = struct {
    pub const capacity: usize = 32;
    pub const max_key_bytes: usize = 64;
    pub const max_text_bytes: usize = 192;

    const Entry = struct {
        kind: NoteKind = .fact,
        key_buf: [max_key_bytes]u8 = undefined,
        key_len: usize = 0,
        text_buf: [max_text_bytes]u8 = undefined,
        text_len: usize = 0,
        used: u64 = 0,

        fn key(self: *const Entry) []const u8 {
            return self.key_buf[0..self.key_len];
        }

        fn text(self: *const Entry) []const u8 {
            return self.text_buf[0..self.text_len];
        }
    };

    entries: [capacity]Entry = undefined,
    len: usize = 0,
    clock: u64 = 0,

    pub fn init() ContextNotes {
        return .{};
    }

    /// Number of stored notes.
    pub fn count(self: *const ContextNotes) usize {
        return self.len;
    }

    /// Copies a note. The key is trimmed and lowercased for ASCII letters;
    /// an empty key is ignored. Existing keys are overwritten in place.
    pub fn put(self: *ContextNotes, kind: NoteKind, key: []const u8, text: []const u8) void {
        const trimmed_key = std.mem.trim(u8, key, " \t\r\n");
        if (trimmed_key.len == 0) return;

        self.clock +%= 1;
        if (self.find(kind, trimmed_key)) |idx| {
            const entry = &self.entries[idx];
            writeKey(entry, trimmed_key);
            writeText(entry, text);
            entry.used = self.clock;
            return;
        }

        var slot: usize = undefined;
        if (self.len < capacity) {
            slot = self.len;
            self.len += 1;
        } else {
            slot = self.evictIndex();
        }
        const entry = &self.entries[slot];
        entry.kind = kind;
        writeKey(entry, trimmed_key);
        writeText(entry, text);
        entry.used = self.clock;
    }

    /// Looks up a note and refreshes its recency. The returned slice points
    /// into the store and is valid until the next mutation of `self`.
    pub fn get(self: *ContextNotes, kind: NoteKind, key: []const u8) ?[]const u8 {
        const idx = self.find(kind, key) orelse return null;
        self.clock +%= 1;
        self.entries[idx].used = self.clock;
        return self.entries[idx].text();
    }

    /// Looks up a note without affecting recency.
    pub fn peek(self: *const ContextNotes, kind: NoteKind, key: []const u8) ?[]const u8 {
        const idx = self.find(kind, key) orelse return null;
        return self.entries[idx].text();
    }

    /// Removes a note. Returns true when one was removed.
    pub fn remove(self: *ContextNotes, kind: NoteKind, key: []const u8) bool {
        const idx = self.find(kind, key) orelse return false;
        const last = self.len - 1;
        if (idx != last) self.entries[idx] = self.entries[last];
        self.len = last;
        return true;
    }

    /// Drops every note.
    pub fn clear(self: *ContextNotes) void {
        self.len = 0;
        self.clock = 0;
    }

    fn find(self: *const ContextNotes, kind: NoteKind, key: []const u8) ?usize {
        const trimmed_key = std.mem.trim(u8, key, " \t\r\n");
        if (trimmed_key.len == 0) return null;
        for (self.entries[0..self.len], 0..) |*entry, idx| {
            if (entry.kind != kind) continue;
            if (keyMatches(entry.key(), trimmed_key)) return idx;
        }
        return null;
    }

    fn evictIndex(self: *const ContextNotes) usize {
        var oldest: usize = 0;
        var oldest_used: u64 = self.entries[0].used;
        for (self.entries[1..self.len], 1..) |entry, idx| {
            if (entry.used < oldest_used) {
                oldest = idx;
                oldest_used = entry.used;
            }
        }
        return oldest;
    }
};

/// Length of the longest prefix of `src` that fits in `max_bytes` bytes
/// without cutting a UTF-8 sequence in half.
fn fitPrefix(src: []const u8, max_bytes: usize) usize {
    if (src.len <= max_bytes) return src.len;
    var n = max_bytes;
    // If the first dropped byte continues a character, drop that character's
    // leading bytes too.
    while (n > 0 and (src[n] & 0xC0) == 0x80) n -= 1;
    return n;
}

fn keyMatches(stored_lower: []const u8, query: []const u8) bool {
    const n = fitPrefix(query, ContextNotes.max_key_bytes);
    if (stored_lower.len != n) return false;
    for (stored_lower, query[0..n]) |a, b| {
        if (a != std.ascii.toLower(b)) return false;
    }
    return true;
}

fn writeKey(entry: *ContextNotes.Entry, key: []const u8) void {
    // Copy through a temporary so `key` may alias a slice of this store.
    const n = fitPrefix(key, ContextNotes.max_key_bytes);
    var tmp: [ContextNotes.max_key_bytes]u8 = undefined;
    for (0..n) |i| tmp[i] = std.ascii.toLower(key[i]);
    @memcpy(entry.key_buf[0..n], tmp[0..n]);
    entry.key_len = n;
}

fn writeText(entry: *ContextNotes.Entry, text: []const u8) void {
    const n = fitPrefix(text, ContextNotes.max_text_bytes);
    var tmp: [ContextNotes.max_text_bytes]u8 = undefined;
    @memcpy(tmp[0..n], text[0..n]);
    @memcpy(entry.text_buf[0..n], tmp[0..n]);
    entry.text_len = n;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "context: put, get, count and kinds are independent" {
    var notes = ContextNotes.init();
    try testing.expectEqual(@as(usize, 0), notes.count());
    try testing.expect(notes.get(.app, "Safari") == null);
    try testing.expect(notes.peek(.app, "Safari") == null);
    try testing.expect(!notes.remove(.app, "Safari"));

    notes.put(.app, "Safari", "frontmost");
    notes.put(.window, "Safari", "Example");
    notes.put(.fact, "safari", "a browser");
    try testing.expectEqual(@as(usize, 3), notes.count());

    try testing.expectEqualStrings("frontmost", notes.get(.app, "Safari").?);
    try testing.expectEqualStrings("Example", notes.get(.window, "Safari").?);
    try testing.expectEqualStrings("a browser", notes.get(.fact, "safari").?);
    try testing.expect(notes.get(.app, "window") == null);
}

test "context: keys are case-insensitive and overwrite in place" {
    var notes = ContextNotes.init();
    notes.put(.app, "Safari", "first");
    try testing.expectEqualStrings("first", notes.get(.app, "safari").?);
    try testing.expectEqualStrings("first", notes.get(.app, "SAFARI").?);
    try testing.expectEqualStrings("first", notes.peek(.app, "SaFaRi").?);

    notes.put(.app, "  safari  ", "second");
    try testing.expectEqual(@as(usize, 1), notes.count());
    try testing.expectEqualStrings("second", notes.get(.app, "Safari").?);

    // Empty or whitespace keys are ignored.
    notes.put(.fact, "", "nothing");
    notes.put(.fact, "   ", "nothing");
    try testing.expectEqual(@as(usize, 1), notes.count());
    try testing.expect(notes.get(.fact, "") == null);
    try testing.expect(notes.get(.fact, "   ") == null);
}

test "context: remove and clear" {
    var notes = ContextNotes.init();
    notes.put(.app, "Safari", "a");
    notes.put(.app, "Notes", "b");
    notes.put(.window, "Notes", "c");

    try testing.expect(notes.remove(.app, "safari"));
    try testing.expect(!notes.remove(.app, "safari"));
    try testing.expect(notes.get(.app, "Safari") == null);
    try testing.expectEqual(@as(usize, 2), notes.count());
    // The swapped-in entry survives.
    try testing.expectEqualStrings("b", notes.get(.app, "Notes").?);
    try testing.expectEqualStrings("c", notes.get(.window, "Notes").?);

    notes.clear();
    try testing.expectEqual(@as(usize, 0), notes.count());
    try testing.expect(notes.get(.window, "Notes") == null);

    // Usable again after clear.
    notes.put(.fact, "lang", "en");
    try testing.expectEqual(@as(usize, 1), notes.count());
    try testing.expectEqualStrings("en", notes.get(.fact, "lang").?);
}

test "context: LRU eviction drops the least recently used entry" {
    var notes = ContextNotes.init();
    var keys: [ContextNotes.capacity][4]u8 = undefined;
    for (0..ContextNotes.capacity) |i| {
        const key = std.fmt.bufPrint(keys[i][0..], "k{d}", .{i}) catch unreachable;
        notes.put(.fact, key, "v");
    }
    try testing.expectEqual(ContextNotes.capacity, notes.count());

    // Refresh k0 so k1 becomes the oldest.
    _ = notes.get(.fact, "k0");
    // Peek must not refresh: k2 is peeked and should still be evicted later.
    _ = notes.peek(.fact, "k2");
    notes.put(.fact, "k32", "new");
    try testing.expectEqual(ContextNotes.capacity, notes.count());
    try testing.expect(notes.get(.fact, "k1") == null);
    try testing.expectEqualStrings("v", notes.get(.fact, "k0").?);
    try testing.expectEqualStrings("new", notes.get(.fact, "k32").?);
    _ = notes.get(.fact, "k2");

    // Overwriting refreshes recency and never grows the store.
    notes.put(.fact, "k0", "updated");
    try testing.expectEqual(ContextNotes.capacity, notes.count());
    notes.put(.fact, "k33", "newest");
    try testing.expect(notes.get(.fact, "k3") == null);
    try testing.expectEqualStrings("updated", notes.get(.fact, "k0").?);
    try testing.expectEqualStrings("newest", notes.get(.fact, "k33").?);
}

test "context: long keys and texts are truncated safely" {
    var notes = ContextNotes.init();

    var long_key_buf: [120]u8 = undefined;
    @memset(&long_key_buf, 'A');
    const long_key = long_key_buf[0..120];
    notes.put(.app, long_key, "value");
    try testing.expectEqual(@as(usize, 1), notes.count());
    // The same long key and its 64-byte prefix both find the entry.
    try testing.expectEqualStrings("value", notes.get(.app, long_key).?);
    const prefix = long_key_buf[0..ContextNotes.max_key_bytes];
    try testing.expectEqualStrings("value", notes.get(.app, prefix).?);
    // Different beyond the capped prefix is the same stored key.
    long_key_buf[119] = 'Z';
    notes.put(.app, long_key, "replaced");
    try testing.expectEqual(@as(usize, 1), notes.count());
    try testing.expectEqualStrings("replaced", notes.get(.app, prefix).?);

    // Text longer than the buffer is cut at max_text_bytes.
    var long_text: [400]u8 = undefined;
    @memset(&long_text, 'x');
    notes.put(.fact, "big", &long_text);
    try testing.expectEqual(@as(usize, ContextNotes.max_text_bytes), notes.get(.fact, "big").?.len);

    // A multi-byte character straddling the limit is dropped whole.
    var utf8_text: [ContextNotes.max_text_bytes + 4]u8 = undefined;
    @memset(utf8_text[0..ContextNotes.max_text_bytes], 'a');
    utf8_text[ContextNotes.max_text_bytes - 1] = 0xC3; // lead byte of "é"
    utf8_text[ContextNotes.max_text_bytes] = 0xA9; // continuation byte
    utf8_text[ContextNotes.max_text_bytes + 1] = 'b';
    utf8_text[ContextNotes.max_text_bytes + 2] = 'c';
    notes.put(.fact, "utf8", utf8_text[0 .. ContextNotes.max_text_bytes + 3]);
    const stored = notes.get(.fact, "utf8").?;
    try testing.expectEqual(@as(usize, ContextNotes.max_text_bytes - 1), stored.len);
    try testing.expect(std.unicode.utf8ValidateSlice(stored));
}

test "context: empty text is stored and returned" {
    var notes = ContextNotes.init();
    notes.put(.window, "Title", "");
    try testing.expectEqual(@as(usize, 1), notes.count());
    try testing.expectEqualStrings("", notes.get(.window, "title").?);
}

test "context: fill, clear and refill" {
    var notes = ContextNotes.init();
    for (0..ContextNotes.capacity + 5) |i| {
        var buf: [16]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "item{d}", .{i}) catch unreachable;
        notes.put(.fact, key, "x");
    }
    try testing.expectEqual(ContextNotes.capacity, notes.count());
    // The five oldest (item0..item4) were evicted.
    try testing.expect(notes.get(.fact, "item0") == null);
    try testing.expect(notes.get(.fact, "item4") == null);
    try testing.expectEqualStrings("x", notes.get(.fact, "item5").?);
    try testing.expectEqualStrings("x", notes.get(.fact, "item36").?);

    notes.clear();
    try testing.expectEqual(@as(usize, 0), notes.count());
    notes.put(.app, "Safari", "again");
    try testing.expectEqualStrings("again", notes.get(.app, "safari").?);
}
