//! Specialized pre-tokenizers for the three tiktoken patterns.
//!
//! Ported from ztok (`ztok/src/cl100k.zig`, `ztok/src/o200k.zig`), which
//! replace the general backtracking regex VM with hand-rolled leftmost-
//! first scanners for the exact tiktoken patterns. Each alternative of
//! the pattern is a small direct-coded matcher; ASCII runs are scanned
//! with the SIMD byte scanners in `simd_bytes.zig`, and non-ASCII
//! codepoints fall back to the same `unicode.zig` predicates the regex
//! engine uses, so the produced spans are bit-identical to the VM.
//!
//! Pattern coverage invariant: on any input, exactly one alternative
//! matches at every byte position, so the scanners partition the input
//! (defensively, a zero-length result advances by one byte).
//!
//! The three canonical patterns (single source of truth, shared with
//! `encodings.zig` and the regex-equivalence tests):

/// GPT-3 / code / edit models (r50k_base, p50k_base, p50k_edit).
pub const GPT2_PAT =
    "'(?:[sdmt]|ll|ve|re)| ?\\p{L}++| ?\\p{N}++| ?[^\\s\\p{L}\\p{N}]++|\\s++$|\\s+(?!\\S)|\\s";

/// ChatGPT / gpt-4 / ada-002 models (cl100k_base). NOTE: this is the
/// pattern used by the reference tiktoken-rs golden vectors, which adds
/// the GPT-2 `\s++$` alternative before `\s*[\r\n]` (the upstream
/// tiktoken cl100k pat_str omits it).
pub const CL100K_PAT =
    "'(?i:[sdmt]|ll|ve|re)|[^\\r\\n\\p{L}\\p{N}]?+\\p{L}++|\\p{N}{1,3}+| ?[^\\s\\p{L}\\p{N}]++[\\r\\n]*+|\\s++$|\\s*[\\r\\n]|\\s+(?!\\S)|\\s";

/// GPT-5 / GPT-4.1 / GPT-4o / o-series models (o200k_base, o200k_harmony).
pub const O200K_PAT =
    "[^\\r\\n\\p{L}\\p{N}]?[\\p{Lu}\\p{Lt}\\p{Lm}\\p{Lo}\\p{M}]*[\\p{Ll}\\p{Lm}\\p{Lo}\\p{M}]+(?i:'s|'t|'re|'ve|'m|'ll|'d)?" ++
    "|[^\\r\\n\\p{L}\\p{N}]?[\\p{Lu}\\p{Lt}\\p{Lm}\\p{Lo}\\p{M}]+[\\p{Ll}\\p{Lm}\\p{Lo}\\p{M}]*(?i:'s|'t|'re|'ve|'m|'ll|'d)?" ++
    "|\\p{N}{1,3}| ?[^\\s\\p{L}\\p{N}]+[\\r\\n/]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+";

const std = @import("std");
const unicode = @import("unicode.zig");
const simd_bytes = @import("simd_bytes.zig");

/// Which strategy to use for the base pre-tokenization pattern:
/// a specialized scanner, or the backtracking regex VM (for arbitrary
/// user-supplied patterns).
pub const Pretok = enum { regex, gpt2, cl100k, o200k };

pub const Match = struct { start: usize, end: usize };

/// Incremental scanner: `next()` returns the non-overlapping leftmost
/// matches, one pass over `text`. Allocation-free.
pub const Scanner = struct {
    text: []const u8,
    pos: usize = 0,
    pretok: Pretok,

    pub fn next(self: *Scanner) ?Match {
        if (self.pos >= self.text.len) return null;
        const consumed = matchOne(self.pretok, self.text, self.pos);
        const took = if (consumed == 0) 1 else consumed;
        const m = Match{ .start = self.pos, .end = self.pos + took };
        self.pos += took;
        return m;
    }
};

pub fn scanner(pretok: Pretok, text: []const u8) Scanner {
    return .{ .text = text, .pretok = pretok };
}

// ---------------------------------------------------------------------------
// Codepoint decoding + Unicode predicates (same semantics as regex.zig)
// ---------------------------------------------------------------------------

const Decoded = struct { cp: u21, len: usize };

/// Lenient UTF-8 decode at `i`: valid sequences decode normally; invalid
/// leading bytes degrade to a 1-byte "codepoint" so the scan always
/// makes progress (matches the reference's byte-oriented behavior on
/// non-UTF-8 input).
fn decodeAt(s: []const u8, i: usize) ?Decoded {
    if (i >= s.len) return null;
    const b0 = s[i];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const seq_len = std.unicode.utf8ByteSequenceLength(b0) catch return .{ .cp = b0, .len = 1 };
    if (i + seq_len > s.len) return .{ .cp = b0, .len = 1 };
    const cp = std.unicode.utf8Decode(s[i .. i + seq_len]) catch return .{ .cp = b0, .len = 1 };
    return .{ .cp = cp, .len = seq_len };
}

fn isLetter(cp: u21) bool {
    return unicode.hasCategory(cp, .l);
}

fn isNumber(cp: u21) bool {
    return unicode.hasCategory(cp, .n);
}

fn isWhitespace(cp: u21) bool {
    return unicode.isWhiteSpace(cp);
}

// ---------------------------------------------------------------------------
// Dispatch
// ---------------------------------------------------------------------------

fn matchOne(pretok: Pretok, s: []const u8, i: usize) usize {
    return switch (pretok) {
        .regex => unreachable, // the VM handles this case; never dispatched here
        .gpt2 => matchGpt2(s, i),
        .cl100k => matchCl100k(s, i),
        .o200k => matchO200k(s, i),
    };
}

// ---------------------------------------------------------------------------
// GPT-2 pattern
// ---------------------------------------------------------------------------
// '(?:[sdmt]|ll|ve|re)| ?\p{L}++| ?\p{N}++| ?[^\s\p{L}\p{N}]++|\s++$|\s+(?!\S)|\s

fn matchGpt2(s: []const u8, i: usize) usize {
    if (matchGpt2Contraction(s, i)) |len| return len;
    if (matchGpt2Word(s, i)) |len| return len;
    if (matchGpt2Digits(s, i)) |len| return len;
    if (matchGpt2Punct(s, i)) |len| return len;
    if (matchGpt2WsEnd(s, i)) |len| return len;
    if (matchGpt2WsNotNonWs(s, i)) |len| return len;
    if (matchGpt2Ws(s, i)) |len| return len;
    return 0;
}

fn matchGpt2Contraction(s: []const u8, i: usize) ?usize {
    // Case-SENSITIVE: `'(?:[sdmt]|ll|ve|re)` (gpt2 has no (?i:)).
    if (i >= s.len or s[i] != '\'') return null;
    if (i + 1 >= s.len) return null;
    const c1 = s[i + 1];
    if (i + 2 < s.len) {
        const c2 = s[i + 2];
        if (c1 == 'l' and c2 == 'l') return 3;
        if (c1 == 'v' and c2 == 'e') return 3;
        if (c1 == 'r' and c2 == 'e') return 3;
    }
    if (c1 == 's' or c1 == 't' or c1 == 'm' or c1 == 'd') return 2;
    return null;
}

fn matchGpt2Word(s: []const u8, i: usize) ?usize {
    var p = i;
    if (p < s.len and s[p] == ' ') {
        const d = decodeAt(s, p + 1) orelse return null;
        if (!isLetter(d.cp)) return null; // backtrack ` ?` would fail too (i is a space)
        p += 1;
    }
    const start = p;
    while (true) {
        p += simd_bytes.scanAsciiLetter(s[p..]);
        const d = decodeAt(s, p) orelse break;
        if (d.len == 1) break; // ASCII non-letter — terminal
        if (!isLetter(d.cp)) break;
        p += d.len;
    }
    if (p == start) return null;
    return p - i;
}

fn matchGpt2Digits(s: []const u8, i: usize) ?usize {
    var p = i;
    if (p < s.len and s[p] == ' ') {
        const d = decodeAt(s, p + 1) orelse return null;
        if (!isNumber(d.cp)) return null;
        p += 1;
    }
    const start = p;
    while (true) {
        p += simd_bytes.scanAsciiDigit(s[p..]);
        const d = decodeAt(s, p) orelse break;
        if (d.len == 1) break;
        if (!isNumber(d.cp)) break;
        p += d.len;
    }
    if (p == start) return null;
    return p - i;
}

fn matchGpt2Punct(s: []const u8, i: usize) ?usize {
    var p = i;
    const had_space = p < s.len and s[p] == ' ';
    if (had_space) p += 1;
    const body_start = p;
    while (true) {
        p += simd_bytes.scanAsciiPunct(s[p..]);
        const d = decodeAt(s, p) orelse break;
        if (d.len == 1) break;
        if (isWhitespace(d.cp) or isLetter(d.cp) or isNumber(d.cp)) break;
        p += d.len;
    }
    if (p == body_start) return null; // ` ?` requires a body
    return p - i;
}

fn matchGpt2WsEnd(s: []const u8, i: usize) ?usize {
    var p = i;
    while (true) {
        p += simd_bytes.scanAsciiWs(s[p..]);
        const d = decodeAt(s, p) orelse break;
        if (d.len == 1) break;
        if (!isWhitespace(d.cp)) break;
        p += d.len;
    }
    if (p == i) return null;
    if (p != s.len) return null; // `$` requires end of input
    return p - i;
}

fn matchGpt2WsNotNonWs(s: []const u8, i: usize) ?usize {
    var p = i;
    var last_w: usize = 0;
    while (true) {
        const n = simd_bytes.scanAsciiWs(s[p..]);
        if (n > 0) {
            last_w = 1;
            p += n;
        }
        const d = decodeAt(s, p) orelse break;
        if (d.len == 1) break;
        if (!isWhitespace(d.cp)) break;
        last_w = d.len;
        p += d.len;
    }
    if (p == i) return null;
    // (?!\S): the char after the greedy run is end-of-input or a
    // whitespace; otherwise backtrack one codepoint so the lookahead
    // sees whitespace (the first backtrack step always suffices).
    if (p == s.len) return p - i;
    if (p - last_w == i) return null;
    return (p - last_w) - i;
}

fn matchGpt2Ws(s: []const u8, i: usize) ?usize {
    const d = decodeAt(s, i) orelse return null;
    if (!isWhitespace(d.cp)) return null;
    return d.len;
}

// ---------------------------------------------------------------------------
// cl100k pattern
// ---------------------------------------------------------------------------
// '(?i:[sdmt]|ll|ve|re)|[^\r\n\p{L}\p{N}]?+\p{L}++|\p{N}{1,3}+| ?[^\s\p{L}\p{N}]++[\r\n]*+|\s++$|\s*[\r\n]|\s+(?!\S)|\s

fn matchCl100k(s: []const u8, i: usize) usize {
    if (matchCl100kContraction(s, i)) |len| return len;
    if (matchCl100kWord(s, i)) |len| return len;
    if (matchCl100kDigits(s, i)) |len| return len;
    if (matchCl100kPunct(s, i)) |len| return len;
    if (matchCl100kWsEnd(s, i)) |len| return len;
    if (matchCl100kWsNewline(s, i)) |len| return len;
    if (matchCl100kTrailingWs(s, i)) |len| return len;
    if (matchCl100kWs(s, i)) |len| return len;
    return 0;
}

/// `\s++$` — possessive whitespace run at end of input.
fn matchCl100kWsEnd(s: []const u8, i: usize) ?usize {
    var p = i;
    while (true) {
        p += simd_bytes.scanAsciiWs(s[p..]);
        const d = decodeAt(s, p) orelse break;
        if (d.len == 1) break;
        if (!isWhitespace(d.cp)) break;
        p += d.len;
    }
    if (p == i) return null;
    if (p != s.len) return null; // `$` requires end of input
    return p - i;
}

fn matchCl100kContraction(s: []const u8, i: usize) ?usize {
    // Case-insensitive: `'(?i:[sdmt]|ll|ve|re)`.
    if (i >= s.len or s[i] != '\'') return null;
    if (i + 1 >= s.len) return null;
    const c1 = s[i + 1] | 0x20;
    if (i + 2 < s.len) {
        const c2 = s[i + 2] | 0x20;
        if (c1 == 'r' and c2 == 'e') return 3;
        if (c1 == 'v' and c2 == 'e') return 3;
        if (c1 == 'l' and c2 == 'l') return 3;
    }
    if (c1 == 's' or c1 == 't' or c1 == 'm' or c1 == 'd') return 2;
    return null;
}

fn matchCl100kWord(s: []const u8, i: usize) ?usize {
    var p = i;
    // `[^\r\n\p{L}\p{N}]?+` — possessive optional; take it only if the
    // following codepoint is a letter (else the letter run is empty and
    // the alternative fails without backtracking).
    if (decodeAt(s, p)) |d| {
        if (d.cp != '\r' and d.cp != '\n' and !isLetter(d.cp) and !isNumber(d.cp)) {
            if (decodeAt(s, p + d.len)) |d2| {
                if (isLetter(d2.cp)) p += d.len;
            }
        }
    }
    const letters_start = p;
    while (true) {
        p += simd_bytes.scanAsciiLetter(s[p..]);
        const d = decodeAt(s, p) orelse break;
        if (d.len == 1) break;
        if (!isLetter(d.cp)) break;
        p += d.len;
    }
    if (p == letters_start) return null;
    return p - i;
}

fn matchCl100kDigits(s: []const u8, i: usize) ?usize {
    var p = i;
    var count: usize = 0;
    while (count < 3) : (count += 1) {
        const d = decodeAt(s, p) orelse break;
        if (!isNumber(d.cp)) break;
        p += d.len;
    }
    if (p == i) return null;
    return p - i;
}

fn matchCl100kPunct(s: []const u8, i: usize) ?usize {
    var p = i;
    const had_space = p < s.len and s[p] == ' ';
    if (had_space) p += 1;
    const body_start = p;
    while (true) {
        p += simd_bytes.scanAsciiPunct(s[p..]);
        const d = decodeAt(s, p) orelse break;
        if (d.len == 1) break;
        if (isWhitespace(d.cp) or isLetter(d.cp) or isNumber(d.cp)) break;
        p += d.len;
    }
    if (p == body_start) return null;
    // `[\r\n]*+` possessive trailing.
    while (p < s.len and (s[p] == '\r' or s[p] == '\n')) p += 1;
    return p - i;
}

fn matchCl100kWsNewline(s: []const u8, i: usize) ?usize {
    // `\s*[\r\n]`: greedy ws, then ONE line break. Greedy `\s*` eats the
    // whole ws run; the trailing `[\r\n]` forces a backtrack so the match
    // is the ws run truncated at its LAST \r or \n (the run's own tail of
    // \r\n chars plus the ws before the last one).
    var p = i;
    while (true) {
        p += simd_bytes.scanAsciiWs(s[p..]);
        const d = decodeAt(s, p) orelse break;
        if (d.len == 1) break;
        if (!isWhitespace(d.cp)) break;
        p += d.len;
    }
    // Walk back to the rightmost \r or \n at or before p.
    var nl_end = p;
    while (nl_end > i and (nl_end >= s.len or (s[nl_end] != '\r' and s[nl_end] != '\n'))) {
        nl_end -= 1;
    }
    if (nl_end >= s.len or (s[nl_end] != '\r' and s[nl_end] != '\n')) return null;
    var q = nl_end;
    while (q < s.len and (s[q] == '\r' or s[q] == '\n')) q += 1;
    return q - i;
}

fn matchCl100kTrailingWs(s: []const u8, i: usize) ?usize {
    var p = i;
    var last_w: usize = 0;
    while (true) {
        const n = simd_bytes.scanAsciiWs(s[p..]);
        if (n > 0) {
            last_w = 1;
            p += n;
        }
        const d = decodeAt(s, p) orelse break;
        if (d.len == 1) break;
        if (!isWhitespace(d.cp)) break;
        last_w = d.len;
        p += d.len;
    }
    if (p == i) return null;
    if (p == s.len) return p - i;
    if (p - last_w == i) return null;
    return (p - last_w) - i;
}

fn matchCl100kWs(s: []const u8, i: usize) ?usize {
    const d = decodeAt(s, i) orelse return null;
    if (!isWhitespace(d.cp)) return null;
    return d.len;
}

// ---------------------------------------------------------------------------
// o200k pattern
// ---------------------------------------------------------------------------
// Two case-aware letter alternatives (see the matchAlt1/matchAlt2 docs),
// then \p{N}{1,3},  ?[^\s\p{L}\p{N}]+[\r\n/]*, \s*[\r\n]+, \s+(?!\S), \s+.

fn matchO200k(s: []const u8, i: usize) usize {
    if (matchO200kLetters(s, i)) |len| return len;
    if (matchO200kDigits(s, i)) |len| return len;
    if (matchO200kPunct(s, i)) |len| return len;
    if (matchO200kWsNewline(s, i)) |len| return len;
    if (matchO200kTrailingWs(s, i)) |len| return len;
    if (matchO200kWs(s, i)) |len| return len;
    return 0;
}

fn isUpperClass(cp: u21) bool {
    // [\p{Lu}\p{Lt}\p{Lm}\p{Lo}\p{M}]
    return unicode.hasCategory(cp, .lu) or unicode.hasCategory(cp, .lt) or
        unicode.hasCategory(cp, .lm) or unicode.hasCategory(cp, .lo) or
        unicode.hasCategory(cp, .m);
}

fn isLowerClass(cp: u21) bool {
    // [\p{Ll}\p{Lm}\p{Lo}\p{M}]
    return unicode.hasCategory(cp, .ll) or unicode.hasCategory(cp, .lm) or
        unicode.hasCategory(cp, .lo) or unicode.hasCategory(cp, .m);
}

// Alts 1 & 2: the two case-aware letter runs.
//
// Alt 1: pfx? U* L+ contr?   (run must contain >=1 lower-ish letter)
// Alt 2: pfx? U+ L* contr?   (run must contain >=1 upper-ish letter)
//
// U = [\p{Lu}\p{Lt}\p{Lm}\p{Lo}\p{M}], L = [\p{Ll}\p{Lm}\p{Lo}\p{M}].
// Lm/Lo/M are in BOTH; Lu/Lt only in U; Ll only in L.
//
// The regex's alt 1 is `P? U* L+` with full backtracking: the optional
// prefix P is taken greedily and retried without; U* is greedy and
// backtracks to expose an L+ start. The match that wins is: prefix
// taken (if the U*L+ after it succeeds), U* as long as possible such
// that the remainder starts with an L-class codepoint, then the greedy
// L-run from there. Since any U-class char before the boundary is
// consumed by U*, the span is `[start, end of L-run)` where the
// boundary is the LAST L-class codepoint at or before the end of the
// maximal U-run (the char after the U-run, if any, is either a pure-Ll
// letter — L-class — or a non-letter).

fn matchO200kContraction(s: []const u8, p: usize) usize {
    if (p >= s.len or s[p] != '\'') return 0;
    if (p + 1 >= s.len) return 0;
    const c1 = s[p + 1] | 0x20;
    if (p + 2 < s.len) {
        const c2 = s[p + 2] | 0x20;
        if (c1 == 'r' and c2 == 'e') return 3;
        if (c1 == 'v' and c2 == 'e') return 3;
        if (c1 == 'l' and c2 == 'l') return 3;
    }
    if (c1 == 's' or c1 == 't' or c1 == 'm' or c1 == 'd') return 2;
    return 0;
}

fn matchO200kLetters(s: []const u8, i: usize) ?usize {
    if (matchO200kAlt1(s, i)) |len| return len;
    if (matchO200kAlt2(s, i)) |len| return len;
    return null;
}

fn matchO200kOptionalPrefix(s: []const u8, i: usize) ?usize {
    const d = decodeAt(s, i) orelse return null;
    if (d.cp == '\r' or d.cp == '\n' or isLetter(d.cp) or isNumber(d.cp)) return null;
    return d.len;
}

fn matchO200kAlt1(s: []const u8, i: usize) ?usize {
    // Try with the optional prefix first, then without (regex backtrack
    // order for the greedy `?`).
    if (matchO200kAlt1Body(s, i, true)) |len| return len;
    return matchO200kAlt1Body(s, i, false);
}

fn matchO200kAlt1Body(s: []const u8, i: usize, take_pfx: bool) ?usize {
    var p = i;
    if (take_pfx) {
        p += matchO200kOptionalPrefix(s, p) orelse return null;
    }

    // Greedy U*: consume the maximal U-class run, remembering the last
    // L-class position within it.
    var boundary: ?usize = null;
    while (decodeAt(s, p)) |d| {
        if (!isUpperClass(d.cp)) break;
        if (isLowerClass(d.cp)) boundary = p;
        p += d.len;
    }
    // The first codepoint after the U-run is not U-class; if it is a
    // letter it must be pure-Ll, which is L-class and starts L+ (with
    // U* at its greedy maximum).
    if (decodeAt(s, p)) |d| {
        if (isLowerClass(d.cp)) boundary = p;
    }

    const l_start = boundary orelse return null; // no L-class -> alt 1 fails
    p = l_start;
    // Greedy L+.
    while (decodeAt(s, p)) |d| {
        if (!isLowerClass(d.cp)) break;
        p += d.len;
    }

    p += matchO200kContraction(s, p);
    return p - i;
}

fn matchO200kAlt2(s: []const u8, i: usize) ?usize {
    if (matchO200kAlt2Body(s, i, true)) |len| return len;
    return matchO200kAlt2Body(s, i, false);
}

fn matchO200kAlt2Body(s: []const u8, i: usize, take_pfx: bool) ?usize {
    var p = i;
    if (take_pfx) {
        p += matchO200kOptionalPrefix(s, p) orelse return null;
    }

    // U+ : at least one U-class codepoint, greedily (no backtracking
    // needed: L* always succeeds after any U-run).
    var saw_upper = false;
    while (decodeAt(s, p)) |d| {
        if (!isUpperClass(d.cp)) break;
        p += d.len;
        saw_upper = true;
    }
    if (!saw_upper) return null;

    // L* : greedy L-class run.
    while (decodeAt(s, p)) |d| {
        if (!isLowerClass(d.cp)) break;
        p += d.len;
    }

    p += matchO200kContraction(s, p);
    return p - i;
}

fn matchO200kDigits(s: []const u8, i: usize) ?usize {
    var p = i;
    var count: usize = 0;
    while (count < 3) : (count += 1) {
        const d = decodeAt(s, p) orelse break;
        if (!isNumber(d.cp)) break;
        p += d.len;
    }
    if (p == i) return null;
    return p - i;
}

fn matchO200kPunct(s: []const u8, i: usize) ?usize {
    var p = i;
    const had_space = p < s.len and s[p] == ' ';
    if (had_space) p += 1;
    const body_start = p;
    while (true) {
        p += simd_bytes.scanAsciiPunct(s[p..]);
        const d = decodeAt(s, p) orelse break;
        if (d.len == 1) break;
        if (isWhitespace(d.cp) or isLetter(d.cp) or isNumber(d.cp)) break;
        p += d.len;
    }
    if (p == body_start) return null;
    // `[\r\n/]*` trailing (note the '/').
    while (p < s.len and (s[p] == '\r' or s[p] == '\n' or s[p] == '/')) p += 1;
    return p - i;
}

fn matchO200kWsNewline(s: []const u8, i: usize) ?usize {
    // `\s*[\r\n]+`: greedy ws run truncated at its last \r/\n, then the
    // whole \r\n tail (same backtrack reasoning as cl100k's pattern).
    var p = i;
    while (true) {
        p += simd_bytes.scanAsciiWs(s[p..]);
        const d = decodeAt(s, p) orelse break;
        if (d.len == 1) break;
        if (!isWhitespace(d.cp)) break;
        p += d.len;
    }
    var nl_end = p;
    while (nl_end > i and (nl_end >= s.len or (s[nl_end] != '\r' and s[nl_end] != '\n'))) {
        nl_end -= 1;
    }
    if (nl_end >= s.len or (s[nl_end] != '\r' and s[nl_end] != '\n')) return null;
    var q = nl_end;
    while (q < s.len and (s[q] == '\r' or s[q] == '\n')) q += 1;
    return q - i;
}

fn matchO200kTrailingWs(s: []const u8, i: usize) ?usize {
    var p = i;
    var last_w: usize = 0;
    while (true) {
        const n = simd_bytes.scanAsciiWs(s[p..]);
        if (n > 0) {
            last_w = 1;
            p += n;
        }
        const d = decodeAt(s, p) orelse break;
        if (d.len == 1) break;
        if (!isWhitespace(d.cp)) break;
        last_w = d.len;
        p += d.len;
    }
    if (p == i) return null;
    if (p == s.len) return p - i;
    if (p - last_w == i) return null;
    return (p - last_w) - i;
}

fn matchO200kWs(s: []const u8, i: usize) ?usize {
    var p = i;
    while (true) {
        p += simd_bytes.scanAsciiWs(s[p..]);
        const d = decodeAt(s, p) orelse break;
        if (d.len == 1) break;
        if (!isWhitespace(d.cp)) break;
        p += d.len;
    }
    if (p == i) return null;
    return p - i;
}

// ---------------------------------------------------------------------------
// Tests: scanner-vs-regex equivalence
// ---------------------------------------------------------------------------

const regex = @import("regex.zig");

fn splitWithRegex(allocator: std.mem.Allocator, pattern: []const u8, text: []const u8) !std.ArrayList([]const u8) {
    var re = try regex.Regex.init(allocator, pattern);
    defer re.deinit();
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);
    var it = re.findIter(text);
    while (it.next()) |m| try out.append(allocator, text[m.start..m.end]);
    return out;
}

fn splitWithScanner(allocator: std.mem.Allocator, pretok: Pretok, text: []const u8) !std.ArrayList([]const u8) {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);
    var sc = scanner(pretok, text);
    while (sc.next()) |m| try out.append(allocator, text[m.start..m.end]);
    return out;
}

fn expectEquivalent(allocator: std.mem.Allocator, pattern: []const u8, pretok: Pretok, text: []const u8) !void {
    var a = try splitWithRegex(allocator, pattern, text);
    defer a.deinit(allocator);
    var b = try splitWithScanner(allocator, pretok, text);
    defer b.deinit(allocator);
    if (a.items.len != b.items.len) {
        std.debug.print("MISMATCH {s} on '{s}': regex {d} pieces, scanner {d}\n", .{ @tagName(pretok), text, a.items.len, b.items.len });
        for (a.items, 0..) |p, i| std.debug.print("  regex[{d}] = '{s}'\n", .{ i, p });
        for (b.items, 0..) |p, i| std.debug.print("  scan [{d}] = '{s}'\n", .{ i, p });
        return error.TestUnexpectedResult;
    }
    for (a.items, b.items) |pa, pb| {
        if (!std.mem.eql(u8, pa, pb)) {
            std.debug.print("MISMATCH {s} on '{s}': regex '{s}' vs scanner '{s}'\n", .{ @tagName(pretok), text, pa, pb });
            return error.TestUnexpectedResult;
        }
    }
}

test "scanner matches regex on golden regex vectors" {
    const allocator = std.testing.allocator;
    const content = @embedFile("regex_golden.txt");
    var lines = std.mem.splitScalar(u8, content, '\n');
    var current_pat: ?[]const u8 = null;
    var current_text: ?[]u8 = null;
    defer if (current_text) |t| allocator.free(t);

    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "# pat ")) {
            current_pat = line[6..];
        } else if (std.mem.startsWith(u8, line, "# text ")) {
            const encoded = line[7..];
            if (current_text) |t| allocator.free(t);
            current_text = null;
            const size = try std.base64.standard.Decoder.calcSizeForSlice(encoded);
            const buf = try allocator.alloc(u8, size);
            try std.base64.standard.Decoder.decode(buf, encoded);
            current_text = buf;
        } else if (std.mem.startsWith(u8, line, "pieces ")) {
            // Drive the equivalence check against the regex engine on this
            // text; the regex engine itself is already golden-verified.
            // `# pat` lines carry the pattern NAME; map it to the canonical
            // pattern string.
            const name = current_pat.?;
            const pat: []const u8 = if (std.mem.eql(u8, name, "gpt2"))
                GPT2_PAT
            else if (std.mem.eql(u8, name, "cl100k"))
                CL100K_PAT
            else
                O200K_PAT;
            const pretok_sel: Pretok = if (std.mem.eql(u8, name, "gpt2"))
                .gpt2
            else if (std.mem.eql(u8, name, "cl100k"))
                .cl100k
            else
                .o200k;
            try expectEquivalent(allocator, pat, pretok_sel, current_text.?);
        }
    }
}

test "scanner matches regex on fuzzed Unicode text" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xFEED);
    const rng = prng.random();

    // A palette biased toward ASCII with a healthy Unicode tail:
    // letters, digits, punctuation, whitespace, CJK, combining marks,
    // emoji, case-flipping letters.
    const palette =
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 .,!?;:'\"()[]{}/\\-_+=*&^%$#@~`|<> \t\n\r\x0b\x0c" ++
        "éüñçßøåæœĐŽčšťŘğİıŁłŐŰ" ++
        "αβγδεζηθικλμνξοπρστυφχψωΑΒΓΔΕΖΗΘΙΚΛΜΝΞΟΠΡΣΤΥΦΧΨΩ" ++
        "中文测试文本日本語テスト한국어테스트" ++
        "\u{0300}\u{0301}\u{0323}\u{20dd}" ++
        "\u{1F600}\u{1F680}\u{2764}\u{00A0}\u{2009}\u{2003}\u{2028}\u{3000}" ++
        "'s 't 're 've 'm 'll 'd 'S 'T 'R ";

    var buf: [400]u8 = undefined;
    // Decode the palette into codepoints once, so picking by index always
    // lands on a codepoint boundary and the generated text is valid UTF-8.
    var cps: [512]u21 = undefined;
    var cp_count: usize = 0;
    {
        var pi: usize = 0;
        while (pi < palette.len) : (pi += decodeAt(palette, pi).?.len) {
            cps[cp_count] = decodeAt(palette, pi).?.cp;
            cp_count += 1;
        }
    }
    var encbuf: [4]u8 = undefined;
    var trials: usize = 0;
    while (trials < 2000) : (trials += 1) {
        var chars: [150]u8 = undefined;
        var n: usize = 0;
        const clen: usize = 1 + rng.uintLessThan(usize, 150);
        while (n < clen) {
            const cp = cps[rng.uintLessThan(usize, cp_count)];
            const len = std.unicode.utf8Encode(cp, &encbuf) catch continue;
            if (n + len > chars.len) break;
            @memcpy(chars[n .. n + len], encbuf[0..len]);
            n += len;
        }
        @memcpy(buf[0..n], chars[0..n]);
        const text = buf[0..n];

        try expectEquivalent(allocator, GPT2_PAT, .gpt2, text);
        try expectEquivalent(allocator, CL100K_PAT, .cl100k, text);
        try expectEquivalent(allocator, O200K_PAT, .o200k, text);
    }
}

test "scanner matches regex on a real-text sample" {
    const allocator = std.testing.allocator;
    // An excerpt of the bench corpus (Alice's Adventures in Wonderland,
    // public domain) with the punctuation/whitespace/contraction mix that
    // real English text exercises.
    const text =
        \\Alice was beginning to get very tired of sitting by her sister on the
        \\bank, and of having nothing to do: once or twice she had peeped into
        \\the book her sister was reading, but it had no pictures or
        \\conversations in it, "and what is the use of a book," thought Alice,
        \\"without pictures or conversations?"
        \\
        \\So she was considering in her own mind (as well as she could, for the
        \\hot day made her feel very sleepy and stupid), whether the pleasure of
        \\making a daisy-chain would be worth the trouble of getting up and
        \\picking the daisies, when suddenly a White Rabbit with pink eyes ran
        \\close by her.
        \\
        \\'Oh dear! Oh dear! I shall be too late!' -- it's 12345, "quoted"
        \\text with (parens), [brackets], {braces}, <angle>, /slashes/ and
        \\trailing spaces  \n
        \\multi\n\nline\r\nbreak\t\ttabs
        \\a'b c'd e'f g'h i'j k'l m'n o'p q'r s't u'v w'x y'z
    ;
    try expectEquivalent(allocator, GPT2_PAT, .gpt2, text);
    try expectEquivalent(allocator, CL100K_PAT, .cl100k, text);
    try expectEquivalent(allocator, O200K_PAT, .o200k, text);
}

test "scanner partitions the input (no gaps or overlaps)" {
    var prng = std.Random.DefaultPrng.init(0xABBA);
    const rng = prng.random();
    const pretoks = [_]Pretok{ .gpt2, .cl100k, .o200k };
    for (pretoks) |p| {
        var pos: usize = 0;
        var sc = scanner(p, "hello world 123! foo\nbar's\t");
        while (sc.next()) |m| {
            try std.testing.expectEqual(pos, m.start);
            pos = m.end;
        }
        try std.testing.expectEqual(@as(usize, "hello world 123! foo\nbar's\t".len), pos);
    }
    _ = rng;
}
