//! SIMD byte-class scanners for the pre-tokenizer hot loops.
//!
//! Ported from ztok (`ztok/src/simd_bytes.zig`). The tiktoken
//! pre-tokenization patterns are >95% ASCII on English / code corpora,
//! and every non-trivial pattern boils down to "scan forward while
//! byte ∈ class C", which is a textbook SIMD problem: load 16+ bytes
//! into a `@Vector`, compare against the class predicate, find the
//! first violating lane with `@ctz`.
//!
//! When the SIMD chunk contains ANY non-ASCII byte (>= 0x80) we stop
//! at that byte and let the caller fall back to the scalar UTF-8
//! decoder for that one codepoint, then resume SIMD on the next ASCII
//! run: UTF-8 leading/continuation bytes look "wrong" to the ASCII
//! tests anyway, and the boundary report stays simple.
//!
//! Vector width comes from `std.simd.suggestVectorLength`: 32 lanes on
//! AVX2, 64 on AVX-512, 16 on SSE2 / NEON / wasm128. A 16-lane stage
//! handles the 16..(V-1)-byte remainder (compiled out when V == 16),
//! then a scalar tail.

const std = @import("std");

/// Widest byte-vector the target benefits from (lanes).
pub const V: usize = std.simd.suggestVectorLength(u8) orelse 16;

fn MaskInt(comptime L: usize) type {
    return std.meta.Int(.unsigned, L);
}

/// Pack an `L`-lane bool vector into a bitmap and return the index of
/// the first false lane, or null if every lane is true.
inline fn firstFalse(comptime L: usize, mask: @Vector(L, bool)) ?usize {
    const M = MaskInt(L);
    const bits: M = @bitCast(@as(@Vector(L, u1), @intFromBool(mask)));
    if (bits == std.math.maxInt(M)) return null;
    return @ctz(~bits);
}

// ----- Class predicates (inline, comptime-foldable) -----

/// ASCII whitespace: 0x09..0x0D or 0x20. Non-ASCII bytes return false.
pub inline fn isAsciiWs(b: u8) bool {
    return (b >= 0x09 and b <= 0x0D) or b == 0x20;
}

pub inline fn isAsciiLetter(b: u8) bool {
    return (b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z');
}

pub inline fn isAsciiDigit(b: u8) bool {
    return b >= '0' and b <= '9';
}

/// ASCII AND not ws AND not letter AND not digit — the body class for
/// `[^\s\p{L}\p{N}]` on ASCII bytes. Non-ASCII returns false.
pub inline fn isAsciiPunct(b: u8) bool {
    if (b >= 0x80) return false;
    return !isAsciiWs(b) and !isAsciiLetter(b) and !isAsciiDigit(b);
}

/// ASCII whitespace excluding \r and \n (`\s` minus line breaks).
pub inline fn isAsciiWsNotNl(b: u8) bool {
    return b == 0x20 or b == 0x09 or b == 0x0B or b == 0x0C;
}

const Class = enum { ws, letter, digit, punct, ws_not_nl };

inline fn laneMatches(comptime cls: Class, comptime L: usize, vec: @Vector(L, u8)) @Vector(L, bool) {
    return switch (cls) {
        .ws => blk: {
            const lo: @Vector(L, u8) = @splat(0x09);
            const hi: @Vector(L, u8) = @splat(0x0D);
            const sp: @Vector(L, u8) = @splat(0x20);
            break :blk ((vec >= lo) & (vec <= hi)) | (vec == sp);
        },
        .letter => blk: {
            const a_lo: @Vector(L, u8) = @splat('A');
            const a_hi: @Vector(L, u8) = @splat('Z');
            const b_lo: @Vector(L, u8) = @splat('a');
            const b_hi: @Vector(L, u8) = @splat('z');
            break :blk ((vec >= a_lo) & (vec <= a_hi)) | ((vec >= b_lo) & (vec <= b_hi));
        },
        .digit => blk: {
            const lo: @Vector(L, u8) = @splat('0');
            const hi: @Vector(L, u8) = @splat('9');
            break :blk (vec >= lo) & (vec <= hi);
        },
        .punct => blk: {
            const ascii: @Vector(L, u8) = @splat(0x80);
            const is_ascii = vec < ascii;
            const non_punct = laneMatches(.ws, L, vec) | laneMatches(.letter, L, vec) | laneMatches(.digit, L, vec);
            break :blk is_ascii & ~non_punct;
        },
        .ws_not_nl => blk: {
            const cr: @Vector(L, u8) = @splat('\r');
            const nl: @Vector(L, u8) = @splat('\n');
            const is_ws = laneMatches(.ws, L, vec);
            break :blk is_ws & ~((vec == cr) | (vec == nl));
        },
    };
}

inline fn classViolation(comptime cls: Class, comptime L: usize, chunk: @Vector(L, u8)) ?usize {
    return firstFalse(L, laneMatches(cls, L, chunk));
}

inline fn scanWhileDirect(comptime cls: Class, bytes: []const u8) usize {
    var i: usize = 0;
    while (i + V <= bytes.len) : (i += V) {
        const chunk: @Vector(V, u8) = bytes[i..][0..V].*;
        if (classViolation(cls, V, chunk)) |off| return i + off;
    }
    if (comptime V > 16) {
        while (i + 16 <= bytes.len) : (i += 16) {
            const chunk: @Vector(16, u8) = bytes[i..][0..16].*;
            if (classViolation(cls, 16, chunk)) |off| return i + off;
        }
    }
    while (i < bytes.len) : (i += 1) {
        const matches = switch (cls) {
            .ws => isAsciiWs(bytes[i]),
            .letter => isAsciiLetter(bytes[i]),
            .digit => isAsciiDigit(bytes[i]),
            .punct => isAsciiPunct(bytes[i]),
            .ws_not_nl => isAsciiWsNotNl(bytes[i]),
        };
        if (!matches) return i;
    }
    return i;
}

pub fn scanAsciiWs(bytes: []const u8) usize {
    return scanWhileDirect(.ws, bytes);
}

pub fn scanAsciiLetter(bytes: []const u8) usize {
    return scanWhileDirect(.letter, bytes);
}

pub fn scanAsciiDigit(bytes: []const u8) usize {
    return scanWhileDirect(.digit, bytes);
}

pub fn scanAsciiPunct(bytes: []const u8) usize {
    return scanWhileDirect(.punct, bytes);
}

pub fn scanAsciiWsNotNl(bytes: []const u8) usize {
    return scanWhileDirect(.ws_not_nl, bytes);
}

// --- tests ------------------------------------------------------------

const testing = std.testing;

test "scanAsciiLetter consumes a long ASCII run" {
    const s = "abcdefghijklmnopqrstuvwxyz1";
    try testing.expectEqual(@as(usize, 26), scanAsciiLetter(s));
}

test "scanAsciiLetter stops at non-letter" {
    try testing.expectEqual(@as(usize, 0), scanAsciiLetter("1abc"));
    try testing.expectEqual(@as(usize, 3), scanAsciiLetter("abc def"));
    try testing.expectEqual(@as(usize, 0), scanAsciiLetter(""));
}

test "scanAsciiWs consumes whitespace run" {
    try testing.expectEqual(@as(usize, 3), scanAsciiWs("  \tabc"));
    try testing.expectEqual(@as(usize, 0), scanAsciiWs("abc"));
    try testing.expectEqual(@as(usize, 5), scanAsciiWs(" \t\r\n\x0bx"));
    // Non-ASCII stops the scan.
    const s = " \xc3\xa9";
    try testing.expectEqual(@as(usize, 1), scanAsciiWs(s));
}

test "scanAsciiDigit" {
    try testing.expectEqual(@as(usize, 4), scanAsciiDigit("1234a"));
    try testing.expectEqual(@as(usize, 0), scanAsciiDigit("a123"));
}

test "scanAsciiPunct" {
    try testing.expectEqual(@as(usize, 4), scanAsciiPunct(".,-!abc"));
    try testing.expectEqual(@as(usize, 0), scanAsciiPunct("abc"));
    try testing.expectEqual(@as(usize, 0), scanAsciiPunct(" "));
    // Non-ASCII (0xC3) stops the scan.
    const s = ".\xc3\xa9";
    try testing.expectEqual(@as(usize, 1), scanAsciiPunct(s));
}

test "scanAsciiWsNotNl" {
    try testing.expectEqual(@as(usize, 2), scanAsciiWsNotNl(" \t\r\nx"));
    try testing.expectEqual(@as(usize, 0), scanAsciiWsNotNl("\r\nx"));
}

test "scans match scalar reference on random data" {
    var prng = std.Random.DefaultPrng.init(0xBEEF);
    const rng = prng.random();
    var buf: [200]u8 = undefined;
    for (0..500) |_| {
        for (&buf) |*b| b.* = rng.int(u8);
        const n = 1 + rng.uintLessThan(usize, 200);
        const s = buf[0..n];

        var exp_l: usize = 0;
        while (exp_l < s.len and isAsciiLetter(s[exp_l])) exp_l += 1;
        try testing.expectEqual(exp_l, scanAsciiLetter(s));

        var exp_w: usize = 0;
        while (exp_w < s.len and isAsciiWs(s[exp_w])) exp_w += 1;
        try testing.expectEqual(exp_w, scanAsciiWs(s));

        var exp_p: usize = 0;
        while (exp_p < s.len and isAsciiPunct(s[exp_p])) exp_p += 1;
        try testing.expectEqual(exp_p, scanAsciiPunct(s));
    }
}
