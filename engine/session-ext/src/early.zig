//! Early actions and steering from partial transcripts.
//!
//! All functions are pure: text in, decisions out. No I/O, no timers, no
//! model calls. The engine decides whether an action is allowed and the app
//! performs it.
//!
//! Ownership: every string in an `EarlyAction` and every slice returned by
//! `nextSteer` / `queueFollowUp` borrows from the `text` / `partial` argument.
//! The caller must keep that input alive for as long as it uses the result.
//! `parseEarlyActions` allocates only a short-lived token list from `alloc`
//! and frees it before returning; the action strings themselves are not
//! copied.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Window placement understood by `window_arrange`.
pub const Position = enum { left, right, top, bottom, maximize, minimize, center, fullscreen };

/// Payload for `EarlyAction.arrange_window`. `app == null` means the
/// frontmost window ("it", "this window", "the window").
pub const ArrangeWindow = struct {
    position: Position,
    app: ?[]const u8 = null,
};

/// An action the engine may run before the user finishes speaking.
pub const EarlyAction = union(enum) {
    open_app: []const u8,
    arrange_window: ArrangeWindow,
};

/// Minimum gap between steering updates for one turn.
pub const steer_min_ms: u64 = 250;
/// Number of fresh words that justifies a steering update before punctuation.
pub const steer_min_words: usize = 3;
/// A one-word name at the very end of a partial needs at least this many
/// bytes before we trust it as complete; shorter endings may be prefixes.
const lone_word_min_bytes: usize = 5;
/// For a multi-word name at the end of a partial, the last word must be at
/// least this long (so "open System Set" waits for the rest of "Settings").
const last_word_min_bytes: usize = 4;
/// Open/launch names are capped so a sentence without a connector does not
/// swallow a whole paragraph.
const max_name_words: usize = 4;

const TokKind = enum { word, comma, stop };

const Token = struct {
    kind: TokKind,
    text: []const u8,
    start: usize,
    end: usize,
};

const connectors = [_][]const u8{ "and", "then", "to", "so", "with", "in", "on" };

// Words that make a following word a description rather than an app name.
// Keeping this list generous is deliberate: a missed early action costs
// nothing, while opening the wrong app is disruptive.
const stopwords = [_][]const u8{
    // articles, determiners, pronouns
    "a",        "an",       "the",        "this",     "that",        "these",    "those",   "it",
    "its",      "my",       "your",       "our",      "their",       "his",      "her",     "something",
    "anything", "nothing",  "everything", "someone",  "anyone",      "everyone", "here",    "there",
    "what",     "whatever", "which",      "who",
    // connectors, prepositions, particles
         "and",         "then",     "to",      "so",
    "with",     "in",       "on",         "for",      "of",          "at",       "from",    "by",
    "into",     "onto",     "about",      "as",       "or",          "but",      "if",      "when",
    "up",       "down",     "back",       "over",     "off",         "out",
    // request framing, verbs and auxiliaries
         "please",  "kindly",
    "now",      "open",     "launch",     "start",    "bring",       "switch",   "go",      "move",
    "maximize", "maximise", "minimize",   "minimise", "center",      "centre",   "full",    "fullscreen",
    "screen",   "put",      "take",       "get",      "set",         "make",     "do",      "does",
    "did",      "can",      "could",      "would",    "should",      "will",     "shall",   "may",
    "might",    "must",     "you",        "we",       "me",          "us",       "is",      "are",
    "was",      "were",     "be",         "been",     "being",       "have",     "has",     "had",
    "not",      "no",       "never",      "all",      "again",       "too",      "really",  "just",
    "quickly",  "first",
    // generic nouns that are never an app name on their own
       "app",        "apps",     "application", "window",   "windows", "file",
    "files",    "folder",   "folders",    "left",     "right",       "top",      "bottom",  "half",
    "side",     "corner",   "desktop",    "display",
};

// Stopwords that may legitimately be part of a name ("open System Set" while
// the user is still saying "Settings"). When one appears inside a name the
// parser declines to guess instead of treating it as a boundary.
const soft_name_words = [_][]const u8{
    "set",  "get",   "make", "put", "take", "go",    "up",      "down",
    "back", "over",  "off",  "out", "full", "first", "quickly", "really",
    "just", "again", "too",  "all",
};

const polite_words = [_][]const u8{ "please", "kindly", "ok", "okay", "hey" };
const polite_leads = [_][]const u8{ "can", "could", "would", "will" };
const generic_target_words = [_][]const u8{ "it", "this", "that", "the", "a", "an", "my", "your", "its", "these", "those" };
const generic_target_nouns = [_][]const u8{ "window", "windows", "app", "application", "browser", "screen", "one", "tab", "video", "page" };

// Questions and hypotheticals never trigger an early action.
const hypothetical_prefixes = [_][]const u8{
    "if ",
    "if,",
    "when ",
    "when,",
    "can you tell me how to ",
    "could you tell me how to ",
    "would you tell me how to ",
    "do you know how to ",
    "what does ",
    "what's ",
    "what is ",
    "how do i ",
    "how do you ",
    "how can i ",
    "how can you ",
    "how to ",
    "is it possible to ",
    "would it be possible to ",
};

fn isSpace(c: u8) bool {
    return std.ascii.isWhitespace(c);
}

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn isSentencePunct(c: u8) bool {
    return c == '.' or c == '!' or c == '?' or c == ';' or c == ':';
}

fn wordIs(w: []const u8, comptime s: []const u8) bool {
    return std.ascii.eqlIgnoreCase(w, s);
}

fn inList(w: []const u8, list: []const []const u8) bool {
    for (list) |item| {
        if (std.ascii.eqlIgnoreCase(w, item)) return true;
    }
    return false;
}

fn isConnector(w: []const u8) bool {
    return inList(w, connectors[0..]);
}

fn isStopword(w: []const u8) bool {
    return inList(w, stopwords[0..]);
}

/// A stopword that ends a name when it follows one (connectors, fillers,
/// determiners, trigger verbs, directions, generic nouns).
fn isTerminator(w: []const u8) bool {
    return isStopword(w) and !inList(w, soft_name_words[0..]);
}

fn isGenericTargetWord(w: []const u8) bool {
    return inList(w, generic_target_words[0..]);
}

fn isGenericTargetNoun(w: []const u8) bool {
    return inList(w, generic_target_nouns[0..]);
}

fn isAndThen(w: []const u8) bool {
    return wordIs(w, "and") or wordIs(w, "then");
}

fn isHypothetical(text: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, text, " \t\r\n\"'(");
    for (hypothetical_prefixes) |prefix| {
        if (std.ascii.startsWithIgnoreCase(trimmed, prefix)) return true;
    }
    return false;
}

fn tokenize(text: []const u8, alloc: Allocator, out: *std.ArrayList(Token)) !void {
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (isSpace(c)) {
            i += 1;
            continue;
        }
        if (c == ',') {
            try out.append(alloc, .{ .kind = .comma, .text = text[i .. i + 1], .start = i, .end = i + 1 });
            i += 1;
            continue;
        }
        if (isSentencePunct(c)) {
            const start = i;
            while (i < text.len and isSentencePunct(text[i])) i += 1;
            try out.append(alloc, .{ .kind = .stop, .text = text[start..i], .start = start, .end = i });
            continue;
        }
        if (isWordByte(c)) {
            const start = i;
            while (i < text.len and isWordByte(text[i])) i += 1;
            try out.append(alloc, .{ .kind = .word, .text = text[start..i], .start = start, .end = i });
            continue;
        }
        // Quotes, brackets and dashes carry no name or clause meaning here.
        i += 1;
    }
}

const NameEnd = enum { boundary, end_of_text, trailing_space };

const ScannedName = struct {
    slice: []const u8,
    next: usize,
    end: NameEnd,
    word_count: usize,
    last_word_len: usize,
};

fn trailingEnd(text: []const u8) NameEnd {
    if (text.len > 0 and isSpace(text[text.len - 1])) return .trailing_space;
    return .end_of_text;
}

/// Scans 1..4 non-stopword words after a verb. Stops at a comma, sentence
/// punctuation, a connector or a stopword; a stopword or connector after at
/// least one name word proves the name ended there.
fn scanName(toks: []const Token, start: usize, text: []const u8) ?ScannedName {
    if (start >= toks.len) return null;
    var words: usize = 0;
    var first_start: usize = 0;
    var last_end: usize = 0;
    var last_word_len: usize = 0;
    var j = start;
    while (j < toks.len) : (j += 1) {
        const t = toks[j];
        switch (t.kind) {
            .comma, .stop => {
                if (words == 0) return null;
                return .{
                    .slice = text[first_start..last_end],
                    .next = j,
                    .end = .boundary,
                    .word_count = words,
                    .last_word_len = last_word_len,
                };
            },
            .word => {
                const w = t.text;
                if (words == 0) {
                    if (isConnector(w) or isStopword(w)) return null;
                } else if (isConnector(w) or isTerminator(w)) {
                    return .{
                        .slice = text[first_start..last_end],
                        .next = j,
                        .end = .boundary,
                        .word_count = words,
                        .last_word_len = last_word_len,
                    };
                } else if (isStopword(w)) {
                    // Ambiguous soft stopword inside a name: do not guess.
                    return null;
                }
                if (words == 0) first_start = t.start;
                words += 1;
                last_end = t.end;
                last_word_len = t.end - t.start;
                if (words == max_name_words) {
                    const k = j + 1;
                    if (k >= toks.len) {
                        return .{
                            .slice = text[first_start..last_end],
                            .next = k,
                            .end = trailingEnd(text),
                            .word_count = words,
                            .last_word_len = last_word_len,
                        };
                    }
                    const nt = toks[k];
                    switch (nt.kind) {
                        .comma, .stop => return .{
                            .slice = text[first_start..last_end],
                            .next = k,
                            .end = .boundary,
                            .word_count = words,
                            .last_word_len = last_word_len,
                        },
                        .word => {
                            if (isConnector(nt.text) or isTerminator(nt.text)) {
                                return .{
                                    .slice = text[first_start..last_end],
                                    .next = k,
                                    .end = .boundary,
                                    .word_count = words,
                                    .last_word_len = last_word_len,
                                };
                            }
                            // Soft stopword or more than four name-like
                            // words: not a name we are willing to guess.
                            return null;
                        },
                    }
                }
            },
        }
    }
    if (words == 0) return null;
    return .{
        .slice = text[first_start..last_end],
        .next = toks.len,
        .end = trailingEnd(text),
        .word_count = words,
        .last_word_len = last_word_len,
    };
}

/// A name proven only by end-of-text (no connector, punctuation or following
/// stopword) has to clear a small length bar so mid-word partials such as
/// "open Safa" wait for the final transcript. A trailing space always waits:
/// the user may still be typing the rest of the name.
fn nameAcceptable(name: ScannedName) bool {
    switch (name.end) {
        .boundary => return true,
        .trailing_space => return false,
        .end_of_text => {
            if (name.word_count <= 1) return name.last_word_len >= lone_word_min_bytes;
            return name.last_word_len >= last_word_min_bytes;
        },
    }
}

fn parseOpen(toks: []const Token, start: usize, text: []const u8, out: *std.ArrayList(EarlyAction), alloc: Allocator) !?usize {
    const name = scanName(toks, start, text) orelse return null;
    if (!nameAcceptable(name)) return null;
    try out.append(alloc, .{ .open_app = name.slice });
    return name.next;
}

fn parseBareArrange(
    toks: []const Token,
    start: usize,
    text: []const u8,
    out: *std.ArrayList(EarlyAction),
    alloc: Allocator,
    position: Position,
) !usize {
    var app: ?[]const u8 = null;
    var next = start;
    if (start < toks.len and toks[start].kind == .word) {
        const w = toks[start].text;
        if (isGenericTargetWord(w)) {
            var j = start + 1;
            if (j < toks.len and toks[j].kind == .word and isGenericTargetNoun(toks[j].text)) j += 1;
            next = j;
        } else if (!isConnector(w) and !isStopword(w)) {
            if (scanName(toks, start, text)) |name| {
                if (nameAcceptable(name)) {
                    app = name.slice;
                    next = name.next;
                }
            }
        }
    }
    try out.append(alloc, .{ .arrange_window = .{ .position = position, .app = app } });
    return next;
}

fn parseMove(toks: []const Token, start: usize, text: []const u8, out: *std.ArrayList(EarlyAction), alloc: Allocator) !?usize {
    var j = start;
    var app: ?[]const u8 = null;
    if (j < toks.len and toks[j].kind == .word) {
        const w = toks[j].text;
        if (isGenericTargetWord(w)) {
            j += 1;
            if (j < toks.len and toks[j].kind == .word and isGenericTargetNoun(toks[j].text)) j += 1;
        } else if (!isConnector(w) and !isStopword(w)) {
            const name_first = j;
            var k = j;
            var count: usize = 0;
            var name_ok = true;
            while (k < toks.len and toks[k].kind == .word and count < max_name_words) {
                const tw = toks[k].text;
                if (isConnector(tw) or isTerminator(tw)) break;
                if (isStopword(tw)) {
                    name_ok = false;
                    break;
                }
                count += 1;
                k += 1;
            }
            if (name_ok and count > 0 and k < toks.len and toks[k].kind == .word and wordIs(toks[k].text, "to")) {
                app = text[toks[name_first].start..toks[k - 1].end];
                j = k;
            }
        }
    }
    if (j + 1 >= toks.len) return null;
    if (!(toks[j].kind == .word and wordIs(toks[j].text, "to"))) return null;
    if (!(toks[j + 1].kind == .word and wordIs(toks[j + 1].text, "the"))) return null;
    j += 2;
    if (j >= toks.len or toks[j].kind != .word) return null;
    const dir = toks[j].text;
    const pos: Position = if (wordIs(dir, "left"))
        .left
    else if (wordIs(dir, "right"))
        .right
    else if (wordIs(dir, "top"))
        .top
    else if (wordIs(dir, "bottom"))
        .bottom
    else if (wordIs(dir, "center") or wordIs(dir, "centre"))
        .center
    else
        return null;
    j += 1;
    if (j < toks.len and toks[j].kind == .word and (wordIs(toks[j].text, "half") or wordIs(toks[j].text, "side") or wordIs(toks[j].text, "corner"))) {
        j += 1;
    }
    try out.append(alloc, .{ .arrange_window = .{ .position = pos, .app = app } });
    return j;
}

/// Matches "<app> to the left|right|top|bottom half|side|corner".
fn parseAppToArrange(toks: []const Token, i: usize, text: []const u8, out: *std.ArrayList(EarlyAction), alloc: Allocator) !?usize {
    var k = i;
    var count: usize = 0;
    while (k < toks.len and toks[k].kind == .word and count < max_name_words) {
        const w = toks[k].text;
        if (isConnector(w) or isTerminator(w)) break;
        if (isStopword(w)) return null;
        count += 1;
        k += 1;
    }
    if (count == 0) return null;
    if (k + 3 >= toks.len) return null;
    if (!(toks[k].kind == .word and wordIs(toks[k].text, "to"))) return null;
    if (!(toks[k + 1].kind == .word and wordIs(toks[k + 1].text, "the"))) return null;
    if (toks[k + 2].kind != .word or toks[k + 3].kind != .word) return null;
    const dir = toks[k + 2].text;
    const pos: Position = if (wordIs(dir, "left"))
        .left
    else if (wordIs(dir, "right"))
        .right
    else if (wordIs(dir, "top"))
        .top
    else if (wordIs(dir, "bottom"))
        .bottom
    else
        return null;
    const qualifier = toks[k + 3].text;
    if (!(wordIs(qualifier, "half") or wordIs(qualifier, "side") or wordIs(qualifier, "corner"))) return null;
    const app = text[toks[i].start..toks[k - 1].end];
    try out.append(alloc, .{ .arrange_window = .{ .position = pos, .app = app } });
    return k + 4;
}

/// Returns the next token index when the trigger was recognised (with or
/// without an emitted action), or null when the token is not a trigger.
fn parseTrigger(
    toks: []const Token,
    i: usize,
    text: []const u8,
    out: *std.ArrayList(EarlyAction),
    alloc: Allocator,
) !?usize {
    const w = toks[i].text;
    if (wordIs(w, "open") or wordIs(w, "launch") or wordIs(w, "start")) {
        return parseOpen(toks, i + 1, text, out, alloc);
    }
    if (wordIs(w, "bring") and i + 1 < toks.len and toks[i + 1].kind == .word and wordIs(toks[i + 1].text, "up")) {
        return parseOpen(toks, i + 2, text, out, alloc);
    }
    if ((wordIs(w, "switch") or wordIs(w, "go")) and i + 1 < toks.len and toks[i + 1].kind == .word and wordIs(toks[i + 1].text, "to")) {
        return parseOpen(toks, i + 2, text, out, alloc);
    }
    if (wordIs(w, "maximize") or wordIs(w, "maximise")) {
        return try parseBareArrange(toks, i + 1, text, out, alloc, .maximize);
    }
    if (wordIs(w, "minimize") or wordIs(w, "minimise")) {
        return try parseBareArrange(toks, i + 1, text, out, alloc, .minimize);
    }
    if (wordIs(w, "center") or wordIs(w, "centre")) {
        return try parseBareArrange(toks, i + 1, text, out, alloc, .center);
    }
    if (wordIs(w, "fullscreen")) {
        return try parseBareArrange(toks, i + 1, text, out, alloc, .fullscreen);
    }
    if (wordIs(w, "full") and i + 1 < toks.len and toks[i + 1].kind == .word and wordIs(toks[i + 1].text, "screen")) {
        return try parseBareArrange(toks, i + 2, text, out, alloc, .fullscreen);
    }
    if (wordIs(w, "move")) {
        return parseMove(toks, i + 1, text, out, alloc);
    }
    if (!isStopword(w)) {
        return parseAppToArrange(toks, i, text, out, alloc);
    }
    return null;
}

/// Returns the remainder after a correction cue at the start of `text`, or
/// null when the phrase is not a correction. Early actions are suppressed on
/// corrections so an utterance like "actually open the other window" never
/// launches an app before the correction is interpreted.
pub fn correctionCue(text: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n\"'(");
    if (trimmed.len == 0) return null;
    const cues = [_][]const u8{
        "actually",          "instead", "wait, actually", "wait actually", "no, actually",
        "on second thought", "i meant", "make that",      "change that",
    };
    for (cues) |cue| {
        if (!std.ascii.startsWithIgnoreCase(trimmed, cue)) continue;
        if (trimmed.len > cue.len) {
            const next = trimmed[cue.len];
            if (isWordByte(next)) continue;
        }
        return std.mem.trim(u8, trimmed[cue.len..], " \t\r\n,.;:!?");
    }
    return null;
}

/// Appends early actions parsed from `text` to `out`. Strings borrow `text`.
/// `alloc` is used only for temporary token storage and any growth of `out`;
/// the caller owns `out` and must call `out.deinit(alloc)`.
pub fn parseEarlyActions(text: []const u8, out: *std.ArrayList(EarlyAction), alloc: Allocator) !void {
    if (text.len == 0) return;
    if (isHypothetical(text)) return;
    if (correctionCue(text) != null) return;

    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(alloc);
    try tokenize(text, alloc, &tokens);
    const toks = tokens.items;
    if (toks.len == 0) return;

    var i: usize = 0;
    var clause_start = true;
    while (i < toks.len) {
        const tok = toks[i];
        if (tok.kind != .word) {
            clause_start = true;
            i += 1;
            continue;
        }
        const w = tok.text;
        if (isAndThen(w)) {
            clause_start = true;
            i += 1;
            continue;
        }
        if (clause_start) {
            // Polite lead-ins keep the next word at a clause start.
            if (inList(w, polite_words[0..])) {
                i += 1;
                continue;
            }
            if (inList(w, polite_leads[0..]) and i + 1 < toks.len and toks[i + 1].kind == .word and wordIs(toks[i + 1].text, "you")) {
                i += 2;
                continue;
            }
            if (try parseTrigger(toks, i, text, out, alloc)) |next| {
                i = next;
                clause_start = false;
                continue;
            }
            clause_start = false;
        }
        i += 1;
    }
}

/// Returns the trimmed partial sentence to steer into the active turn, or
/// null. The caller tracks `new_words` (words added since the last steer
/// emit) and `ms_since_emit`; `last_sent` is the slice returned last time.
pub fn nextSteer(partial: []const u8, last_sent: []const u8, new_words: usize, ms_since_emit: u64) ?[]const u8 {
    const trimmed = std.mem.trim(u8, partial, " \t\r\n");
    if (trimmed.len < 2) return null;
    const previous = std.mem.trim(u8, last_sent, " \t\r\n");
    if (std.mem.eql(u8, trimmed, previous)) return null;
    if (ms_since_emit < steer_min_ms) return null;
    const last = trimmed[trimmed.len - 1];
    const punctuated = last == '.' or last == '?' or last == '!' or last == ',';
    if (!(new_words >= steer_min_words or punctuated)) return null;
    return trimmed;
}

const follow_up_prefixes = [_][]const u8{ "after that", "then", "queue", "also" };

/// Detects a queued follow-up ("after that, X", "then X", "queue X",
/// "also X") and returns the trimmed remainder `X`, which borrows `text`.
pub fn queueFollowUp(text: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return null;
    for (follow_up_prefixes) |prefix| {
        if (trimmed.len < prefix.len) continue;
        if (!std.ascii.eqlIgnoreCase(trimmed[0..prefix.len], prefix)) continue;
        if (trimmed.len > prefix.len) {
            const c = trimmed[prefix.len];
            if (!(std.ascii.isWhitespace(c) or c == ',' or c == ':' or c == ';' or c == '-' or c == '.' or c == '!')) continue;
        }
        var rest = std.mem.trim(u8, trimmed[prefix.len..], " \t\r\n");
        rest = std.mem.trimStart(u8, rest, ",:;-");
        rest = std.mem.trim(u8, rest, " \t\r\n");
        if (rest.len == 0) return null;
        var has_content = false;
        for (rest) |c| {
            if (std.ascii.isAlphanumeric(c) or c >= 0x80) {
                has_content = true;
                break;
            }
        }
        if (!has_content) return null;
        return rest;
    }
    return null;
}

/// Monotonic turn generation. Any in-flight provider read or pending tool
/// result compares its captured generation with the current one and exits
/// when it no longer matches.
pub const TurnGeneration = struct {
    value: u64 = 0,

    pub fn bump(self: TurnGeneration) TurnGeneration {
        return .{ .value = self.value +% 1 };
    }

    pub fn isCurrent(self: TurnGeneration, seen: u64) bool {
        return self.value == seen;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectActionEqual(expected: EarlyAction, actual: EarlyAction) !void {
    switch (expected) {
        .open_app => |e| switch (actual) {
            .open_app => |a| try testing.expectEqualStrings(e, a),
            else => return error.TestUnexpectedResult,
        },
        .arrange_window => |e| switch (actual) {
            .arrange_window => |a| {
                try testing.expectEqual(e.position, a.position);
                if (e.app) |ea| {
                    const aa = a.app orelse return error.TestUnexpectedResult;
                    try testing.expectEqualStrings(ea, aa);
                } else {
                    try testing.expect(a.app == null);
                }
            },
            else => return error.TestUnexpectedResult,
        },
    }
}

fn expectActions(text: []const u8, expected: []const EarlyAction) !void {
    var list: std.ArrayList(EarlyAction) = .empty;
    defer list.deinit(testing.allocator);
    try parseEarlyActions(text, &list, testing.allocator);
    try testing.expectEqual(expected.len, list.items.len);
    for (expected, list.items) |e, a| try expectActionEqual(e, a);
}

test "early: open app mid-phrase waits" {
    const empty: []const EarlyAction = &.{};
    try expectActions("", empty);
    try expectActions("   ", empty);
    try expectActions("open", empty);
    try expectActions("open ", empty);
    try expectActions("open Saf", empty);
    try expectActions("open Safa", empty);
    try expectActions("open Safari ", empty);
    try expectActions("launch ", empty);
    try expectActions("bring up", empty);
    try expectActions("switch to", empty);
    try expectActions("go to", empty);
    try expectActions("open Visual Studio ", empty);
    try expectActions("open Visual Studio C", empty);
    try expectActions("open System Set", empty);
    try expectActions("!!! ??? ,,,", empty);
}

test "early: complete open app" {
    try expectActions("open Safari", &.{.{ .open_app = "Safari" }});
    try expectActions("open Notes.", &.{.{ .open_app = "Notes" }});
    try expectActions("open Safari and write hello", &.{.{ .open_app = "Safari" }});
    try expectActions("launch Notes.", &.{.{ .open_app = "Notes" }});
    try expectActions("start Terminal then move it to the left half", &.{
        .{ .open_app = "Terminal" },
        .{ .arrange_window = .{ .position = .left, .app = null } },
    });
    try expectActions("bring up Activity Monitor and center it", &.{
        .{ .open_app = "Activity Monitor" },
        .{ .arrange_window = .{ .position = .center, .app = null } },
    });
    try expectActions("switch to Slack, then open Calendar", &.{
        .{ .open_app = "Slack" },
        .{ .open_app = "Calendar" },
    });
    try expectActions("go to Notes and maximize this window", &.{
        .{ .open_app = "Notes" },
        .{ .arrange_window = .{ .position = .maximize, .app = null } },
    });
    try expectActions("open Visual Studio Code and write hello", &.{.{ .open_app = "Visual Studio Code" }});
    try expectActions("open Visual Studio Code", &.{.{ .open_app = "Visual Studio Code" }});
    try expectActions("and open Notes", &.{.{ .open_app = "Notes" }});
    try expectActions("Sure, open Safari.", &.{.{ .open_app = "Safari" }});
    try expectActions("open Safari , and open Notes", &.{
        .{ .open_app = "Safari" },
        .{ .open_app = "Notes" },
    });
}

test "early: polite lead-in and connector boundaries" {
    try expectActions("can you open Safari and write hello", &.{.{ .open_app = "Safari" }});
    try expectActions("could you please open Safari", &.{.{ .open_app = "Safari" }});
    try expectActions("please open Safari", &.{.{ .open_app = "Safari" }});
    try expectActions("open Safari then open Notes", &.{
        .{ .open_app = "Safari" },
        .{ .open_app = "Notes" },
    });
    try expectActions("open Safari and Notes", &.{.{ .open_app = "Safari" }});
    try expectActions("write hello and open Safari", &.{.{ .open_app = "Safari" }});
}

test "early: stopwords and descriptions are rejected" {
    const empty: []const EarlyAction = &.{};
    try expectActions("open the file", empty);
    try expectActions("open the file and maximize it", &.{.{ .arrange_window = .{ .position = .maximize, .app = null } }});
    try expectActions("open it", empty);
    try expectActions("open that", empty);
    try expectActions("open something", empty);
    try expectActions("open this", empty);
    try expectActions("open a", empty);
    try expectActions("open app", empty);
    try expectActions("launch the window", empty);
    try expectActions("open something and open Notes", &.{.{ .open_app = "Notes" }});
    try expectActions("open the", empty);
    try expectActions("I want to open Safari", empty);
    try expectActions("don't open Safari", empty);
    try expectActions("and don't open Safari", empty);
    try expectActions("never open Safari", empty);
    try expectActions("do not open Safari", empty);
}

test "early: hypothetical and question prefixes are ignored" {
    const empty: []const EarlyAction = &.{};
    try expectActions("if I open Safari", empty);
    try expectActions("if you open Safari and maximize it", empty);
    try expectActions("when I open Safari", empty);
    try expectActions("can you tell me how to open Safari", empty);
    try expectActions("could you tell me how to maximize this window", empty);
    try expectActions("what does open Safari do", empty);
    try expectActions("how do I move it to the left half", empty);
    try expectActions("open Safari if you can", &.{.{ .open_app = "Safari" }});
}

test "early: maximize, minimize, center and full screen" {
    try expectActions("maximize this window", &.{.{ .arrange_window = .{ .position = .maximize, .app = null } }});
    try expectActions("maximize", &.{.{ .arrange_window = .{ .position = .maximize, .app = null } }});
    try expectActions("maximize it", &.{.{ .arrange_window = .{ .position = .maximize, .app = null } }});
    try expectActions("maximize the window", &.{.{ .arrange_window = .{ .position = .maximize, .app = null } }});
    try expectActions("maximize now", &.{.{ .arrange_window = .{ .position = .maximize, .app = null } }});
    try expectActions("minimize this window", &.{.{ .arrange_window = .{ .position = .minimize, .app = null } }});
    try expectActions("centre the window", &.{.{ .arrange_window = .{ .position = .center, .app = null } }});
    try expectActions("center it", &.{.{ .arrange_window = .{ .position = .center, .app = null } }});
    try expectActions("full screen this window", &.{.{ .arrange_window = .{ .position = .fullscreen, .app = null } }});
    try expectActions("fullscreen it", &.{.{ .arrange_window = .{ .position = .fullscreen, .app = null } }});
    try expectActions("maximize Safari", &.{.{ .arrange_window = .{ .position = .maximize, .app = "Safari" } }});
    try expectActions("maximize Safari and open Notes", &.{
        .{ .arrange_window = .{ .position = .maximize, .app = "Safari" } },
        .{ .open_app = "Notes" },
    });
    try expectActions("full screen Safari and then minimize it", &.{
        .{ .arrange_window = .{ .position = .fullscreen, .app = "Safari" } },
        .{ .arrange_window = .{ .position = .minimize, .app = null } },
    });
}

test "early: move and app-to-half arrangements" {
    try expectActions("move it to the left half", &.{.{ .arrange_window = .{ .position = .left, .app = null } }});
    try expectActions("move this window to the right side", &.{.{ .arrange_window = .{ .position = .right, .app = null } }});
    try expectActions("move the window to the bottom half", &.{.{ .arrange_window = .{ .position = .bottom, .app = null } }});
    try expectActions("move it to the top corner", &.{.{ .arrange_window = .{ .position = .top, .app = null } }});
    try expectActions("move it to the left", &.{.{ .arrange_window = .{ .position = .left, .app = null } }});
    try expectActions("move to the right half", &.{.{ .arrange_window = .{ .position = .right, .app = null } }});
    try expectActions("move it to the center", &.{.{ .arrange_window = .{ .position = .center, .app = null } }});
    try expectActions("move Safari to the left half", &.{.{ .arrange_window = .{ .position = .left, .app = "Safari" } }});
    try expectActions("move Visual Studio Code to the right half", &.{.{ .arrange_window = .{ .position = .right, .app = "Visual Studio Code" } }});
    try expectActions("Safari to the left half", &.{.{ .arrange_window = .{ .position = .left, .app = "Safari" } }});
    try expectActions("Safari to the right side", &.{.{ .arrange_window = .{ .position = .right, .app = "Safari" } }});
    try expectActions("open Safari and move it to the left half", &.{
        .{ .open_app = "Safari" },
        .{ .arrange_window = .{ .position = .left, .app = null } },
    });
    try expectActions("open Safari and maximize this window, then move it to the left half", &.{
        .{ .open_app = "Safari" },
        .{ .arrange_window = .{ .position = .maximize, .app = null } },
        .{ .arrange_window = .{ .position = .left, .app = null } },
    });
    try expectActions("move it left", &.{});
    try expectActions("Safari to the left", &.{});
}

test "early: strings borrow the input text" {
    const text = "open Safari and maximize this window";
    var list: std.ArrayList(EarlyAction) = .empty;
    defer list.deinit(testing.allocator);
    try parseEarlyActions(text, &list, testing.allocator);
    try testing.expectEqual(@as(usize, 2), list.items.len);
    const app = list.items[0].open_app;
    try testing.expect(@intFromPtr(app.ptr) >= @intFromPtr(text.ptr));
    try testing.expect(@intFromPtr(app.ptr) + app.len <= @intFromPtr(text.ptr) + text.len);
}

test "early: untrusted input does not panic" {
    var list: std.ArrayList(EarlyAction) = .empty;
    defer list.deinit(testing.allocator);
    try parseEarlyActions("open \xff\xfe\xfd and move \x80\x81 to the left half", &list, testing.allocator);
    try parseEarlyActions(",,,,....!!!! open and then and ,,,", &list, testing.allocator);
    var big: [2048]u8 = undefined;
    @memset(&big, 'a');
    try parseEarlyActions(&big, &list, testing.allocator);
    try parseEarlyActions("open aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", &list, testing.allocator);
}

test "early: nextSteer thresholds, throttle, punctuation and duplicates" {
    // Minimum length and word count.
    try testing.expect(nextSteer("", "", 0, 1000) == null);
    try testing.expect(nextSteer("  a ", "", 5, 1000) == null);
    try testing.expect(nextSteer("open Saf", "", 2, 1000) == null);

    // Three new words and enough elapsed time.
    try testing.expect(nextSteer("open Safari now", "", 3, 250) != null);
    try testing.expectEqualStrings("open Safari now", nextSteer("open Safari now", "", 3, 250).?);
    try testing.expect(nextSteer("open Safari now", "", 3, 249) == null);
    try testing.expect(nextSteer("open Safari now", "", 4, 100) == null);

    // Punctuation ends a phrase even with one new word.
    try testing.expectEqualStrings("open Safari.", nextSteer("open Safari.", "", 1, 300).?);
    try testing.expectEqualStrings("open Safari?", nextSteer("open Safari?", "", 1, 300).?);
    try testing.expectEqualStrings("open Safari!", nextSteer("open Safari!", "", 1, 300).?);
    try testing.expectEqualStrings("one, two,", nextSteer("one, two,", "", 2, 300).?);
    try testing.expect(nextSteer("open Safari.", "", 1, 200) == null);

    // Duplicates are suppressed, including trailing-space variants.
    try testing.expect(nextSteer("open Safari", "open Safari", 3, 500) == null);
    try testing.expect(nextSteer("  open Safari  ", "open Safari", 3, 500) == null);
    try testing.expectEqualStrings("open Safari and", nextSteer("open Safari and", "open Safari", 4, 500).?);

    // Trimmed slice points into the partial.
    const partial = "  go there  ";
    const steer = nextSteer(partial, "", 3, 250).?;
    try testing.expect(steer.ptr == partial.ptr + 2);
    try testing.expectEqualStrings("go there", steer);
}

test "early: queueFollowUp prefixes" {
    try testing.expectEqualStrings("open Notes", queueFollowUp("after that, open Notes").?);
    try testing.expectEqualStrings("open Notes", queueFollowUp("After that open Notes").?);
    try testing.expectEqualStrings("maximize it", queueFollowUp("then maximize it").?);
    try testing.expectEqualStrings("open Notes.", queueFollowUp("Then, open Notes.").?);
    try testing.expectEqualStrings("open Notes", queueFollowUp("queue open Notes").?);
    try testing.expectEqualStrings("close the window", queueFollowUp("queue: close the window").?);
    try testing.expectEqualStrings("write hello", queueFollowUp("also write hello").?);
    try testing.expectEqualStrings("open Notes", queueFollowUp("ALSO open Notes").?);
    try testing.expectEqualStrings("also open Notes", queueFollowUp("also, also open Notes").?);

    try testing.expect(queueFollowUp("") == null);
    try testing.expect(queueFollowUp("   ") == null);
    try testing.expect(queueFollowUp("open Notes") == null);
    try testing.expect(queueFollowUp("then") == null);
    try testing.expect(queueFollowUp("then,") == null);
    try testing.expect(queueFollowUp("then ...") == null);
    try testing.expect(queueFollowUp("also   ") == null);
    try testing.expect(queueFollowUp("after that") == null);
    try testing.expect(queueFollowUp("after that,") == null);
    try testing.expect(queueFollowUp("queued task") == null);
    try testing.expect(queueFollowUp("thence open Notes") == null);
    try testing.expect(queueFollowUp("after thatx open Notes") == null);
}

test "early: correction cues suppress early actions" {
    try testing.expectEqualStrings("the other window", correctionCue("actually the other window").?);
    try testing.expectEqualStrings("open Notes", correctionCue("Instead, open Notes").?);
    try testing.expect(correctionCue("actually").? != null);
    try testing.expect(correctionCue("open the file actually") == null);
    try testing.expect(correctionCue("actuallyplay") == null);

    const empty: []const EarlyAction = &.{};
    try expectActions("actually open Safari", empty);
    try expectActions("instead open Notes", empty);
    try expectActions("wait, actually open Safari", empty);
    try expectActions("actually the other window", empty);
}

test "early: TurnGeneration" {
    const start = TurnGeneration{};
    try testing.expectEqual(@as(u64, 0), start.value);
    try testing.expect(start.isCurrent(0));
    try testing.expect(!start.isCurrent(1));

    const next = start.bump();
    try testing.expectEqual(@as(u64, 1), next.value);
    try testing.expect(!next.isCurrent(0));
    try testing.expect(next.isCurrent(1));

    const later = next.bump().bump();
    try testing.expectEqual(@as(u64, 3), later.value);
    try testing.expect(!later.isCurrent(1));
    try testing.expect(later.isCurrent(3));
}
