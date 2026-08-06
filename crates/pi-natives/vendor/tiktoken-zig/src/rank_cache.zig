//! L1d-resident front cache for BPE merge-rank lookups.
//!
//! Ported from ztok (`ztok/src/bpe.zig`, the 1.15 "hot table" design).
//! The BPE merge loop fires a `StringHashMap` lookup on every candidate
//! pair, every iteration — the 100K-entry cl100k map has a ~644 KB
//! working set that thrashes L1d/L2. This module puts a small
//! direct-mapped front cache in front of that map: on lookup, hash the
//! key, index the slot, compare a fingerprint plus the INLINE key
//! bytes, return on hit; on miss fall through to the map.
//!
//! Entries store the key bytes inline (no pointer chase), so a hot-path
//! hit is `hash -> index -> compare -> return` touching one cache line.
//! Pieces longer than `HOT_KEY_INLINE_MAX` skip the hot table; in
//! practice the merge loop's hot pairs are 2-8 bytes, so the long tail
//! naturally lives on the cold map.
//!
//! Default sizing: 2048 entries x 16 B = 32 KB — the L1d budget of a
//! Zen 3/4 core (32 KB), sized so the table and the live merge scratch
//! arrays can share L1d without evicting each other. Tune via
//! `HOT_CAPACITY`; the bench (`zig build bench`) is the arbiter.

const std = @import("std");

/// Direct-mapped slot count. Must be a power of two.
pub const HOT_CAPACITY: u32 = 2048;
pub const HOT_MASK: u32 = HOT_CAPACITY - 1;
/// Max inlined key length. Picked so the entry is exactly 16 bytes
/// (`hash:u32 + key_len:u8 + key_bytes:[7]u8 + rank:u32`). Pieces longer
/// than this stay on the cold map only.
pub const HOT_KEY_INLINE_MAX: u8 = 7;
/// Reserved fingerprint that marks an empty slot. The chance a real key
/// hashes to exactly 0 is 1 in 2^32; on collision we just lose that
/// entry to the cold path — correctness still holds.
const HOT_EMPTY: u32 = 0;

comptime {
    if ((HOT_CAPACITY & (HOT_CAPACITY - 1)) != 0) {
        @compileError("HOT_CAPACITY must be a power of two");
    }
}

pub const HotEntry = extern struct {
    /// Non-zero on a populated slot; `HOT_EMPTY` (0) means empty.
    hash: u32 align(4),
    /// Number of valid bytes in `key_bytes`.
    key_len: u8,
    /// Inline storage for the merge-pair key bytes.
    key_bytes: [HOT_KEY_INLINE_MAX]u8,
    /// Merge rank (== token id for tiktoken vocabs).
    rank: u32,

    comptime {
        if (@sizeOf(HotEntry) != 16) {
            @compileError("HotEntry must be exactly 16 bytes");
        }
    }
};

/// 64-bit multiplicative hash specialized for short byte spans. Packs
/// up to 8 bytes into a u64 (zero-padded at the high end), folds in the
/// length, then runs a single multiplication step. ~6 instructions on
/// x86_64, branchless on the hot path.
pub inline fn hotHash(key: []const u8) u32 {
    var w: u64 = @as(u64, key.len);
    switch (key.len) {
        0 => {},
        1 => w = (w << 8) | key[0],
        2 => w = (w << 16) | (@as(u64, key[0]) << 8) | key[1],
        3 => w = (w << 24) | (@as(u64, key[0]) << 16) | (@as(u64, key[1]) << 8) | key[2],
        4 => w = (w << 32) | (@as(u64, key[0]) << 24) | (@as(u64, key[1]) << 16) | (@as(u64, key[2]) << 8) | key[3],
        5 => w = (w << 40) | (@as(u64, key[0]) << 32) | (@as(u64, key[1]) << 24) | (@as(u64, key[2]) << 16) | (@as(u64, key[3]) << 8) | key[4],
        6 => w = (w << 48) | (@as(u64, key[0]) << 40) | (@as(u64, key[1]) << 32) | (@as(u64, key[2]) << 24) | (@as(u64, key[3]) << 16) | (@as(u64, key[4]) << 8) | key[5],
        else => w = (w << 56) | (@as(u64, key[0]) << 48) | (@as(u64, key[1]) << 40) | (@as(u64, key[2]) << 32) | (@as(u64, key[3]) << 24) | (@as(u64, key[4]) << 16) | (@as(u64, key[5]) << 8) | key[6],
    }
    const mix: u64 = w *% 0x9E3779B97F4A7C15;
    var h: u32 = @truncate(mix ^ (mix >> 32));
    // Force non-zero — 0 is our empty-slot sentinel.
    if (h == 0) h = 1;
    return h;
}

/// A (key, rank) pair fed to `buildTable`. Rank is u32 (== CoreBPE's
/// `Rank`); callers cast implicitly.
pub const RankPair = struct { key: []const u8, rank: u32 };

/// Build the hot table from `(key, rank)` pairs. The caller should
/// order the pairs by rank ascending (tiktoken ranks ARE merge
/// frequency), so the most frequent merges win slot collisions.
/// Keys longer than `HOT_KEY_INLINE_MAX` (or empty) are skipped.
/// Returns an owned slice; caller frees it.
pub fn buildTable(
    allocator: std.mem.Allocator,
    pairs: []const RankPair,
) ![]HotEntry {
    const table = try allocator.alloc(HotEntry, HOT_CAPACITY);
    errdefer allocator.free(table);
    @memset(table, .{
        .hash = HOT_EMPTY,
        .key_len = 0,
        .key_bytes = [_]u8{0} ** HOT_KEY_INLINE_MAX,
        .rank = 0,
    });

    for (pairs) |p| {
        if (p.key.len == 0 or p.key.len > HOT_KEY_INLINE_MAX) continue;
        const h = hotHash(p.key);
        const slot = h & HOT_MASK;
        if (table[slot].hash != HOT_EMPTY) continue; // first-wins
        var e = HotEntry{
            .hash = h,
            .key_len = @intCast(p.key.len),
            .key_bytes = [_]u8{0} ** HOT_KEY_INLINE_MAX,
            .rank = p.rank,
        };
        for (p.key, 0..) |b, i| e.key_bytes[i] = b;
        table[slot] = e;
    }
    return table;
}

// --- tests ------------------------------------------------------------

test "hotHash differs across lengths and bytes" {
    // Same bytes, different length -> different hash (length is folded in).
    try std.testing.expect(hotHash("ab") != hotHash("a"));
    try std.testing.expect(hotHash("ab") != hotHash("abc"));
    // Different bytes, same length.
    try std.testing.expect(hotHash("ab") != hotHash("ac"));
    // Deterministic.
    try std.testing.expectEqual(hotHash("hello"), hotHash("hello"));
    // Never the empty sentinel.
    try std.testing.expect(hotHash("a") != 0);
    try std.testing.expect(hotHash("") != 0);
}

test "buildTable skips long and empty keys" {
    const a = std.testing.allocator;
    const pairs = [_]RankPair{
        .{ .key = "ab", .rank = 1 },
        .{ .key = "", .rank = 2 },
        .{ .key = "this key is way too long", .rank = 3 },
        .{ .key = "cd", .rank = 4 },
    };
    const table = try buildTable(a, &pairs);
    defer a.free(table);

    const e_ab = table[hotHash("ab") & HOT_MASK];
    try std.testing.expectEqual(hotHash("ab"), e_ab.hash);
    try std.testing.expectEqual(@as(u8, 2), e_ab.key_len);
    try std.testing.expectEqual(@as(u32, 1), e_ab.rank);

    const e_cd = table[hotHash("cd") & HOT_MASK];
    try std.testing.expectEqual(@as(u32, 4), e_cd.rank);
}

test "buildTable round-trips every entry that won its slot" {
    const a = std.testing.allocator;
    // 300 short keys of varied lengths (1..7 bytes).
    var keys: [300][7]u8 = undefined;
    var pairs: [300]RankPair = undefined;
    var prng = std.Random.DefaultPrng.init(0x1234);
    const rng = prng.random();
    for (&keys, 0..) |*k, i| {
        const len = 1 + rng.uintLessThan(u8, 7);
        rng.bytes(k[0..len]);
        pairs[i] = .{ .key = k[0..len], .rank = @intCast(i) };
    }
    const table = try buildTable(a, &pairs);
    defer a.free(table);

    var stored: usize = 0;
    for (pairs, 0..) |p, pi| {
        // Skip keys that duplicate an earlier entry: with random 1-7 byte
        // keys, short duplicates (e.g. two "a" keys) are common, and the
        // second one lost its slot to the first by first-wins.
        var dup = false;
        for (pairs[0..pi]) |q| {
            if (std.mem.eql(u8, q.key, p.key)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        const h = hotHash(p.key);
        const slot = h & HOT_MASK;
        const e = table[slot];
        if (e.hash != h) continue; // lost the slot to an earlier pair
        try std.testing.expectEqual(h, e.hash);
        try std.testing.expectEqual(@as(u8, @intCast(p.key.len)), e.key_len);
        try std.testing.expectEqualSlices(u8, p.key, e.key_bytes[0..p.key.len]);
        try std.testing.expectEqual(p.rank, e.rank);
        stored += 1;
    }
    // With 300 keys into 2048 slots, collisions are rare; most should land.
    try std.testing.expect(stored > 250);
}
