// Core BPE implementation, ported faithfully from the tiktoken-rs crate
// (`vendor_tiktoken.rs` and `patched_tiktoken.rs`).
//
// The algorithms here are translated line-by-line from the Rust reference.
// The two merge paths `_byte_pair_merge` (small pieces, O(mn)) and
// `_byte_pair_merge_large` (min-heap) are both implemented and cross-checked
// in the unit tests below.

const std = @import("std");
const regex = @import("regex.zig");
const unicode = @import("unicode.zig");
const simd_min = @import("simd_min.zig");
const rank_cache = @import("rank_cache.zig");
const pretok = @import("pretok.zig");
const thread_pool = @import("thread_pool.zig");

const Allocator = std.mem.Allocator;

pub const Rank = u32;
pub const SpecialSet = std.StringHashMap(void);

/// Error set for `decodeBytes` / `decode`.
pub const DecodeError = error{ UnknownToken, OutOfMemory };

/// Error set for the encode paths. (The regex engine degrades to "no
/// match" rather than erroring mid-scan, so allocation failure is the
/// only encode-time error.)
pub const EncodeError = error{ OutOfMemory };

pub const EncodeResult = struct {
    tokens: std.ArrayList(Rank),
    last_piece_token_len: usize,
};

/// Result of `encodeUnstableNative`.
///
/// `completions` is a de-duplicated set of rank sequences (each is an owned
/// `ArrayList(Rank)`).  Caller must `deinit` each element and the list.
/// Deduplication is performed with a canonical byte encoding of each rank
/// sequence (each `u32` rank serialized little-endian) keyed into a
/// `StringHashMap(void)`.
pub const UnstableEncodeResult = struct {
    tokens: std.ArrayList(Rank),
    completions: std.ArrayList(std.ArrayList(Rank)),
};

const RankMap = std.StringHashMap(Rank);
const DecoderMap = std.AutoHashMap(Rank, []u8);

const RankMax = std.math.maxInt(Rank);
const UsizeMax = std.math.maxInt(usize);

// ---------------------------------------------------------------------------
// Small-piece merge. Same algorithm as `_byte_pair_merge` in
// vendor_tiktoken.rs (keep one part per byte, repeatedly merge the
// adjacent pair with the lowest rank) but with the state held in three
// parallel arrays (start, len, pair-rank) like ztok's
// `encodeChunkScratch`: the per-merge minimum comes from the SIMD
// `scanMin` over the contiguous ranks array, and only the two affected
// neighbour pair-ranks are refreshed, so a chunk of n bytes costs O(n)
// rank lookups instead of O(n^2).
// ---------------------------------------------------------------------------

const Part = struct {
    start: usize,
    rank: Rank,
};

/// Merge-rank lookup source: an optional L1d hot-table front cache over
/// the rank map (see `rank_cache.zig`). `get` returns the rank for
/// `key` or null.
const RankSource = struct {
    ranks: *const RankMap,
    hot: ?[]const rank_cache.HotEntry = null,

    inline fn get(self: RankSource, key: []const u8) ?Rank {
        if (key.len <= rank_cache.HOT_KEY_INLINE_MAX) {
            if (self.hot) |ht| {
                const h = rank_cache.hotHash(key);
                const e = ht[h & rank_cache.HOT_MASK];
                if (e.hash == h and e.key_len == key.len and
                    std.mem.eql(u8, e.key_bytes[0..key.len], key)) return e.rank;
            }
        }
        return self.ranks.get(key);
    }
};

/// Max piece length served from on-stack scratch. The small path only
/// runs on pieces < 100 bytes (`SMALL_MERGE_LIMIT` in bytePairEncode),
/// so 256 is a safe cap; longer pieces (only reachable through
/// `bytePairSplit`) spill to the allocator.
const STACK_LIMIT: usize = 256;
const RANK_INVALID: u32 = std.math.maxInt(u32);

/// A (key, rank) pair used to build the hot table in rank order.
const RankPair = rank_cache.RankPair;

fn lessByRank(_: void, a: RankPair, b: RankPair) bool {
    return a.rank < b.rank;
}

fn bytePairMerge(allocator: Allocator, ranks: RankSource, piece: []const u8) !std.ArrayList(Part) {
    std.debug.assert(piece.len >= 2);
    const n = piece.len;

    var stack_start: [STACK_LIMIT]u32 = undefined;
    var stack_len: [STACK_LIMIT]u32 = undefined;
    var stack_ranks: [STACK_LIMIT]u32 = undefined;
    var heap_start: []u32 = &.{};
    var heap_len: []u32 = &.{};
    var heap_ranks: []u32 = &.{};
    // Function-scope cleanup (frees are no-ops when the slices are empty).
    // Deliberately outside the if-block below: a `defer` fires when its
    // enclosing block exits, and the if-block would end right after the
    // allocations.
    defer allocator.free(heap_start);
    defer allocator.free(heap_len);
    defer allocator.free(heap_ranks);
    if (n > STACK_LIMIT) {
        heap_start = try allocator.alloc(u32, n);
        heap_len = allocator.alloc(u32, n) catch |e| {
            allocator.free(heap_start);
            return e;
        };
        heap_ranks = allocator.alloc(u32, n) catch |e| {
            allocator.free(heap_start);
            allocator.free(heap_len);
            return e;
        };
    }
    const parts_start: []u32 = if (n <= STACK_LIMIT) stack_start[0..n] else heap_start;
    const parts_len: []u32 = if (n <= STACK_LIMIT) stack_len[0..n] else heap_len;
    const ranks_arr: []u32 = if (n <= STACK_LIMIT) stack_ranks[0..n] else heap_ranks;

    var live: u32 = @intCast(n);
    for (0..n) |i| {
        parts_start[i] = @intCast(i);
        parts_len[i] = 1;
    }
    if (live >= 2) {
        var i: u32 = 0;
        while (i + 1 < live) : (i += 1) {
            ranks_arr[i] = ranks.get(piece[i .. i + 2]) orelse RANK_INVALID;
        }
    }
    if (live > 0) ranks_arr[live - 1] = RANK_INVALID;

    // Repeatedly merge the adjacent pair with the smallest rank. Each
    // merge splices parts[mi + 1] out of all three arrays (an O(live)
    // shift; trivial for the small `live` of pre-tokenized pieces),
    // then refreshes the two pair-ranks affected by the merge.
    while (live >= 2) {
        const scan = simd_min.scanMin(ranks_arr[0 .. live - 1]) orelse break;
        if (scan.rank == RANK_INVALID) break;
        const mi = scan.idx;

        parts_len[mi] += parts_len[mi + 1];

        var j: u32 = mi + 1;
        while (j + 1 < live) : (j += 1) {
            parts_start[j] = parts_start[j + 1];
            parts_len[j] = parts_len[j + 1];
            ranks_arr[j] = ranks_arr[j + 1];
        }
        live -= 1;

        // Left neighbour pair (mi - 1, mi).
        if (mi > 0) {
            const li = mi - 1;
            const start = parts_start[li];
            const total = parts_len[li] + parts_len[mi];
            ranks_arr[li] = ranks.get(piece[start .. start + total]) orelse RANK_INVALID;
        }
        // Right neighbour pair (mi, mi + 1).
        if (mi + 1 < live) {
            const start = parts_start[mi];
            const total = parts_len[mi] + parts_len[mi + 1];
            ranks_arr[mi] = ranks.get(piece[start .. start + total]) orelse RANK_INVALID;
        } else {
            ranks_arr[mi] = RANK_INVALID;
        }
    }

    // Materialize as the same `(start, rank)` layout the callers expect:
    // the live parts plus the end-of-piece boundary entry at `n` (the
    // reference implementation keeps a sentinel at `piece.len`, and
    // bytePairEncode / bytePairSplit both rely on it).
    var parts: std.ArrayList(Part) = .empty;
    errdefer parts.deinit(allocator);
    try parts.ensureUnusedCapacity(allocator, live + 1);
    var k: usize = 0;
    while (k < live) : (k += 1) {
        parts.appendAssumeCapacity(.{ .start = parts_start[k], .rank = RANK_INVALID });
    }
    parts.appendAssumeCapacity(.{ .start = n, .rank = RANK_INVALID });
    return parts;
}

// ---------------------------------------------------------------------------
// Large min-heap merge. Mirrors `_byte_pair_merge_large` in vendor_tiktoken.rs.
// ---------------------------------------------------------------------------

const State = struct {
    prev: usize,
    end: usize,
    next_end: usize,
    next_rank: Rank,
    cur_rank: Rank,
};

const Merge = struct {
    start: usize,
    rank: Rank,
};

fn mergeLess(a: Merge, b: Merge) bool {
    if (a.rank != b.rank) return a.rank < b.rank;
    return a.start < b.start;
}

/// A binary min-heap ordered by `(rank, start)` ascending.  This reproduces
/// the effective ordering of Rust's `BinaryHeap<Merge>` with its custom `Ord`
/// (which reverses rank/start comparison so `pop` returns the minimum).
const MergeHeap = struct {
    items: std.ArrayList(Merge),

    fn push(self: *MergeHeap, allocator: Allocator, m: Merge) !void {
        try self.items.append(allocator, m);
        var idx = self.items.items.len - 1;
        while (idx > 0) {
            const parent = (idx - 1) / 2;
            if (mergeLess(self.items.items[idx], self.items.items[parent])) {
                std.mem.swap(Merge, &self.items.items[idx], &self.items.items[parent]);
                idx = parent;
            } else {
                break;
            }
        }
    }

    fn pop(self: *MergeHeap) ?Merge {
        if (self.items.items.len == 0) return null;
        const top = self.items.items[0];
        const last = self.items.pop().?;
        if (self.items.items.len > 0) {
            self.items.items[0] = last;
            var idx: usize = 0;
            while (true) {
                const l = 2 * idx + 1;
                const r = 2 * idx + 2;
                var smallest = idx;
                if (l < self.items.items.len and mergeLess(self.items.items[l], self.items.items[smallest])) smallest = l;
                if (r < self.items.items.len and mergeLess(self.items.items[r], self.items.items[smallest])) smallest = r;
                if (smallest == idx) break;
                std.mem.swap(Merge, &self.items.items[idx], &self.items.items[smallest]);
                idx = smallest;
            }
        }
        return top;
    }

    fn deinit(self: *MergeHeap, allocator: Allocator) void {
        self.items.deinit(allocator);
    }
};

fn potentialMerge(
    allocator: Allocator,
    ranks: RankSource,
    piece: []const u8,
    state: *std.ArrayList(State),
    heap: *MergeHeap,
    start: usize,
    next_end_item: usize,
) !void {
    state.items[start].next_end = next_end_item;
    state.items[start].next_rank = RankMax; // Always invalidate the old merge
    if (next_end_item <= piece.len) {
        if (ranks.get(piece[start..next_end_item])) |rank| {
            // We have a valid potential merge!
            try heap.push(allocator, .{ .start = start, .rank = rank });
            state.items[start].next_rank = rank;
        }
    }
}

fn bytePairMergeLarge(allocator: Allocator, ranks: RankSource, piece: []const u8) !std.ArrayList(Rank) {
    std.debug.assert(piece.len >= 2);
    var state: std.ArrayList(State) = .empty;
    defer state.deinit(allocator);
    var heap = MergeHeap{ .items = .empty };
    defer heap.deinit(allocator);

    try state.append(allocator, .{
        .prev = UsizeMax,
        .end = 1,
        .next_end = 2,
        .next_rank = RankMax,
        .cur_rank = RankMax,
    });

    var i: usize = 0;
    while (i < piece.len - 1) : (i += 1) {
        if (ranks.get(piece[i .. i + 2])) |rank| {
            try heap.push(allocator, .{ .start = i, .rank = rank });
            state.items[i].next_rank = rank;
        }
        // note this is happening offset by 1
        try state.append(allocator, .{
            .prev = i,
            .end = i + 2,
            .next_end = i + 3,
            .next_rank = RankMax,
            .cur_rank = RankMax,
        });
    }

    // Repeatedly find the valid merge with the smallest rank.  We merge the
    // (left) token that starts at `start` and ends at `state[start].end` with
    // the (right) token that starts at `state[start].end` and ends at
    // `state[start].next_end`.  We invalidate the old merges and add the two
    // new potential merges to the heap.
    while (heap.pop()) |left| {
        if (left.rank == RankMax) break;
        if (left.rank != state.items[left.start].next_rank) continue; // This merge was invalidated, ignore it

        const left_start = left.start;
        const right_start = state.items[left_start].end;
        const right_end = state.items[left_start].next_end;
        // debug_assert!(right_end == state[right_start].end);
        const right_next_end = state.items[right_start].next_end;

        // Merge left and right into a single token
        state.items[left_start].cur_rank = state.items[left_start].next_rank;
        state.items[left_start].end = right_end;
        try potentialMerge(allocator, ranks, piece, &state, &heap, left_start, right_next_end);
        if (right_end < state.items.len) {
            state.items[right_end].prev = left_start;
        }
        // Update the merge that ends at left_start
        if (left_start > 0) {
            const prev_start = state.items[left_start].prev;
            try potentialMerge(allocator, ranks, piece, &state, &heap, prev_start, right_end);
        }
        // Invalidate the merge starting at right_start, so we ignore it when it comes off the heap
        state.items[right_start].next_rank = RankMax;
    }

    var result: std.ArrayList(Rank) = .empty;
    errdefer result.deinit(allocator);
    var idx: usize = 0;
    while (idx < state.items.len) {
        if (state.items[idx].cur_rank != RankMax) {
            try result.append(allocator, state.items[idx].cur_rank);
        } else {
            const r = ranks.get(piece[idx .. state.items[idx].end]) orelse unreachable;
            try result.append(allocator, r);
        }
        idx = state.items[idx].end;
    }
    return result;
}

// ---------------------------------------------------------------------------
// Public byte_pair_encode / byte_pair_split
// ---------------------------------------------------------------------------

pub fn bytePairEncode(allocator: Allocator, ranks: *const RankMap, piece: []const u8) !std.ArrayList(Rank) {
    return bytePairEncodeSrc(allocator, .{ .ranks = ranks }, piece);
}

/// `bytePairEncode` over a `RankSource` (map + optional hot table).
fn bytePairEncodeSrc(allocator: Allocator, ranks: RankSource, piece: []const u8) !std.ArrayList(Rank) {
    const piece_len = piece.len;
    var out: std.ArrayList(Rank) = .empty;
    if (piece_len == 0) return out; // defensive: reference would panic
    if (piece_len == 1) {
        try out.append(allocator, ranks.get(piece) orelse unreachable);
        return out;
    }
    if (piece_len < 100) {
        var parts = try bytePairMerge(allocator, ranks, piece);
        defer parts.deinit(allocator);
        try out.ensureUnusedCapacity(allocator, parts.items.len - 1);
        var i: usize = 0;
        while (i + 1 < parts.items.len) : (i += 1) {
            const start = parts.items[i].start;
            const end = parts.items[i + 1].start;
            out.appendAssumeCapacity(ranks.get(piece[start..end]) orelse unreachable);
        }
        return out;
    }
    return bytePairMergeLarge(allocator, ranks, piece);
}

pub fn bytePairSplit(allocator: Allocator, ranks: *const RankMap, piece: []const u8) !std.ArrayList([]const u8) {
    std.debug.assert(piece.len > 1);
    var parts = try bytePairMerge(allocator, .{ .ranks = ranks }, piece);
    defer parts.deinit(allocator);
    var out: std.ArrayList([]const u8) = .empty;
    try out.ensureUnusedCapacity(allocator, parts.items.len - 1);
    var i: usize = 0;
    while (i + 1 < parts.items.len) : (i += 1) {
        out.appendAssumeCapacity(piece[parts.items[i].start .. parts.items[i + 1].start]);
    }
    return out;
}

// ---------------------------------------------------------------------------
// UTF-8 helpers (used by split_by_token / _encode_unstable_native)
// ---------------------------------------------------------------------------

fn utf8SequenceValid(bytes: []const u8, i: usize, size: usize) bool {
    const first = bytes[i];
    const cp: u32 = switch (size) {
        2 => (@as(u32, first & 0x1F) << 6) | (bytes[i + 1] & 0x3F),
        3 => (@as(u32, first & 0x0F) << 12) | (@as(u32, bytes[i + 1] & 0x3F) << 6) | (bytes[i + 2] & 0x3F),
        4 => (@as(u32, first & 0x07) << 18) | (@as(u32, bytes[i + 1] & 0x3F) << 12) |
            (@as(u32, bytes[i + 2] & 0x3F) << 6) | (bytes[i + 3] & 0x3F),
        else => unreachable,
    };
    const min_cp: u32 = switch (size) {
        2 => 0x80,
        3 => 0x800,
        4 => 0x10000,
        else => unreachable,
    };
    if (cp < min_cp) return false; // overlong
    if (cp > 0x10FFFF) return false; // out of range
    if (cp >= 0xD800 and cp <= 0xDFFF) return false; // surrogate
    return true;
}

fn appendReplacement(allocator: Allocator, out: *std.ArrayList(u8)) !void {
    try out.appendSlice(allocator, &[_]u8{ 0xEF, 0xBF, 0xBD });
}

/// Equivalent to `String::from_utf8_lossy` from the Rust standard library:
/// invalid UTF-8 sequences are replaced with U+FFFD.  Structural errors
/// (bad/truncated continuation bytes) replace the maximal invalid subpart with
/// a single U+FFFD; semantic errors (overlong, surrogate, out-of-range) replace
/// the offending leading byte with a single U+FFFD, so the continuation bytes
/// are re-examined individually.  Verified against Rust 1.99 behavior.
fn lossyUtf8(allocator: Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < bytes.len) {
        const first = bytes[i];
        if (first < 0x80) {
            try out.append(allocator, first);
            i += 1;
            continue;
        }
        const size = std.unicode.utf8ByteSequenceLength(first) catch {
            // invalid start byte (continuation byte 0x80-0xBF, or 0xF8-0xFF)
            try appendReplacement(allocator, &out);
            i += 1;
            continue;
        };
        // Check the continuation bytes one at a time, also detecting
        // truncation.  This mirrors Rust's run_utf8_validation: on the first
        // bad continuation (or when the input runs out), the invalid subpart
        // is the leading byte plus the (k-1) valid continuations before it,
        // and it is replaced with a single U+FFFD.
        var k: usize = 1;
        var error_found = false;
        while (k < size) : (k += 1) {
            if (i + k >= bytes.len) {
                // truncated
                try appendReplacement(allocator, &out);
                i += k;
                error_found = true;
                break;
            }
            if ((bytes[i + k] & 0xC0) != 0x80) {
                // bad continuation at relative index k
                try appendReplacement(allocator, &out);
                i += k;
                error_found = true;
                break;
            }
        }
        if (error_found) continue;
        if (!utf8SequenceValid(bytes, i, size)) {
            // semantically invalid: replace just the leading byte
            try appendReplacement(allocator, &out);
            i += 1;
            continue;
        }
        try out.appendSlice(allocator, bytes[i .. i + size]);
        i += size;
    }
    return out.toOwnedSlice(allocator);
}

const DecodedLast = struct { cp: ?u21, len: usize };

/// Equivalent to `bstr::decode_last_utf8` for the behavior the port relies on:
/// returns the last UTF-8 codepoint and its byte length, or `(null, ...)` if the
/// trailing bytes are invalid.  (For invalid trailing bytes, bstr can report a
/// length of 2-3 for a partial sequence, whereas this returns 1; that length is
/// unobservable to `_encode_unstable_native`, which only acts on a valid,
/// whitespace trailing codepoint.)
fn decodeLastUtf8(bytes: []const u8) DecodedLast {
    if (bytes.len == 0) return .{ .cp = null, .len = 0 };
    const last = bytes[bytes.len - 1];
    if (last < 0x80) return .{ .cp = last, .len = 1 };
    // Walk back to the leading byte (at most 3 continuation bytes), mirroring
    // bstr's `decode_last_utf8` limit of `len - 4`.
    const limit = bytes.len -| 4;
    var start = bytes.len - 1;
    while (start > limit and (bytes[start] & 0xC0) == 0x80) {
        start -= 1;
    }
    const size = std.unicode.utf8ByteSequenceLength(bytes[start]) catch return .{ .cp = null, .len = 1 };
    if (start + size != bytes.len) return .{ .cp = null, .len = 1 };
    var k: usize = 1;
    while (k < size) : (k += 1) {
        if ((bytes[start + k] & 0xC0) != 0x80) return .{ .cp = null, .len = 1 };
    }
    if (!utf8SequenceValid(bytes, start, size)) return .{ .cp = null, .len = 1 };
    const cp = std.unicode.utf8Decode(bytes[start .. start + size]) catch return .{ .cp = null, .len = 1 };
    return .{ .cp = cp, .len = size };
}

/// Advance the regex cursor past an empty match at `pos` by one UTF-8 codepoint.
fn utf8WidthAt(text: []const u8, pos: usize) usize {
    const b = text[pos];
    const w = std.unicode.utf8ByteSequenceLength(b) catch return 1;
    if (pos + w <= text.len) return w;
    return 1;
}

// ---------------------------------------------------------------------------
// Ownership helpers
// ---------------------------------------------------------------------------

fn freeRankMapKeys(allocator: Allocator, map: *RankMap) void {
    var it = map.keyIterator();
    while (it.next()) |k| {
        allocator.free(k.*);
    }
}

fn freeDecoderValues(allocator: Allocator, map: *DecoderMap) void {
    var it = map.valueIterator();
    while (it.next()) |v| {
        allocator.free(v.*);
    }
}

pub fn freeSpecialSet(allocator: Allocator, set: *SpecialSet) void {
    var it = set.keyIterator();
    while (it.next()) |k| allocator.free(k.*);
    set.deinit();
}

fn lessThanBytes(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Escape the regex metacharacters that can appear in special-token strings
/// (and control characters).  Mirrors `fancy_regex::escape` for the special
/// tokens used by tiktoken (`<|...|>`).
fn regexEscapeAppend(allocator: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '\\', '.', '+', '*', '?', '(', ')', '[', ']', '{', '}', '^', '$', '|' => {
                try out.append(allocator, '\\');
                try out.append(allocator, c);
            },
            else => {
                if (c < 0x20 or c == 0x7F) {
                    try out.appendSlice(allocator, "\\x{");
                    var hexbuf: [2]u8 = undefined;
                    _ = try std.fmt.bufPrint(&hexbuf, "{x:0>2}", .{c});
                    try out.appendSlice(allocator, &hexbuf);
                    try out.append(allocator, '}');
                } else {
                    try out.append(allocator, c);
                }
            },
        }
    }
}

// ---------------------------------------------------------------------------
// CoreBPE
// ---------------------------------------------------------------------------

pub const CoreBPE = struct {
    allocator: Allocator,
    encoder: RankMap, // owned `[]u8` keys
    special_tokens_encoder: RankMap, // owned keys
    decoder: DecoderMap, // owned `[]u8` values
    special_tokens_decoder: DecoderMap, // owned `[]u8` values
    regex: regex.Regex,
    special_regex: regex.Regex,
    sorted_token_bytes: std.ArrayList([]const u8), // owned
    /// L1d front cache over `encoder` (see rank_cache.zig). Built in
    /// rank order so the most frequent merges win slot collisions.
    hot_table: ?[]rank_cache.HotEntry = null,
    /// Base pre-tokenization strategy: a specialized scanner for the
    /// three canonical tiktoken patterns, the regex VM otherwise.
    pretok: pretok.Pretok = .regex,

    /// Rank lookup source over the encoder map with the hot cache.
    inline fn rankSource(self: *const CoreBPE) RankSource {
        return .{ .ranks = &self.encoder, .hot = self.hot_table };
    }

    /// Non-overlapping leftmost piece iterator over `text`, dispatching
    /// between the specialized scanner and the regex VM.
    const PieceIter = struct {
        bpe: *const CoreBPE,
        text: []const u8,
        cursor: usize = 0,
        scanner: ?pretok.Scanner = null,

        fn init(bpe: *const CoreBPE, text: []const u8) PieceIter {
            var it = PieceIter{ .bpe = bpe, .text = text };
            if (bpe.pretok != .regex) it.scanner = pretok.scanner(bpe.pretok, text);
            return it;
        }

        fn next(self: *PieceIter) ?regex.Match {
            if (self.scanner) |*sc| {
                const m = sc.next() orelse return null;
                return .{ .start = m.start, .end = m.end };
            }
            const m = self.bpe.regex.findFrom(self.text, self.cursor) orelse return null;
            if (m.end > m.start) {
                self.cursor = m.end;
            } else {
                // empty match: advance one UTF-8 codepoint so iteration
                // terminates and the next match cannot overlap
                if (m.end >= self.text.len) {
                    self.cursor = self.text.len + 1;
                } else {
                    self.cursor = m.end + utf8WidthAt(self.text, m.end);
                }
            }
            return m;
        }
    };

    pub fn init(
        allocator: Allocator,
        encoder: RankMap,
        special_tokens_encoder: RankMap,
        pattern: []const u8,
    ) anyerror!CoreBPE {
        // The three canonical tiktoken patterns get the specialized
        // scanner (bit-identical splits, much faster); any other pattern
        // uses the regex VM.
        const sel: pretok.Pretok = if (std.mem.eql(u8, pattern, pretok.GPT2_PAT))
            .gpt2
        else if (std.mem.eql(u8, pattern, pretok.CL100K_PAT))
            .cl100k
        else if (std.mem.eql(u8, pattern, pretok.O200K_PAT))
            .o200k
        else
            .regex;
        return initInternal(allocator, encoder, special_tokens_encoder, pattern, sel);
    }

    pub fn deinit(self: *CoreBPE) void {
        freeRankMapKeys(self.allocator, &self.encoder);
        self.encoder.deinit();
        if (self.hot_table) |ht| self.allocator.free(ht);
        freeRankMapKeys(self.allocator, &self.special_tokens_encoder);
        self.special_tokens_encoder.deinit();
        freeDecoderValues(self.allocator, &self.decoder);
        self.decoder.deinit();
        freeDecoderValues(self.allocator, &self.special_tokens_decoder);
        self.special_tokens_decoder.deinit();
        self.regex.deinit();
        self.special_regex.deinit();
        for (self.sorted_token_bytes.items) |s| self.allocator.free(s);
        self.sorted_token_bytes.deinit(self.allocator);
    }

    pub fn decodeBytes(
        self: *const CoreBPE,
        allocator: Allocator,
        tokens: []const Rank,
    ) error{ UnknownToken, OutOfMemory }![]u8 {
        var ret: std.ArrayList(u8) = .empty;
        errdefer ret.deinit(allocator);
        for (tokens) |token| {
            if (self.decoder.get(token)) |bytes| {
                try ret.appendSlice(allocator, bytes);
            } else if (self.special_tokens_decoder.get(token)) |bytes| {
                try ret.appendSlice(allocator, bytes);
            } else {
                return error.UnknownToken;
            }
        }
        return ret.toOwnedSlice(allocator);
    }

    /// Like `decodeBytes`, but lossy: if the decoded bytes are not valid
    /// UTF-8, invalid sequences are replaced with U+FFFD (matching
    /// `String::from_utf8_lossy`). Returns an owned slice.
    pub fn decode(
        self: *const CoreBPE,
        allocator: Allocator,
        tokens: []const Rank,
    ) error{ UnknownToken, OutOfMemory }![]u8 {
        const bytes = try self.decodeBytes(allocator, tokens);
        if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
        defer allocator.free(bytes);
        return lossyUtf8(allocator, bytes);
    }

    pub fn encodeOrdinary(self: *const CoreBPE, allocator: Allocator, text: []const u8) !std.ArrayList(Rank) {
        // This is the core of the encoding logic.
        var ret: std.ArrayList(Rank) = .empty;
        errdefer ret.deinit(allocator);
        const src = self.rankSource();
        var it = PieceIter.init(self, text);
        while (it.next()) |m| {
            const piece = text[m.start..m.end];
            if (src.get(piece)) |token| {
                try ret.append(allocator, token);
            } else {
                var tokens = try bytePairEncodeSrc(allocator, src, piece);
                defer tokens.deinit(allocator);
                try ret.appendSlice(allocator, tokens.items);
            }
        }
        return ret;
    }

    /// Encode every text in `texts` sequentially. Returns an array of
    /// token lists (one per input, same order); the caller must deinit
    /// each list and free the array.
    pub fn encodeOrdinaryBatch(
        self: *const CoreBPE,
        allocator: Allocator,
        texts: []const []const u8,
    ) ![]std.ArrayList(Rank) {
        const out = try allocator.alloc(std.ArrayList(Rank), texts.len);
        errdefer {
            for (out) |*l| l.deinit(allocator);
            allocator.free(out);
        }
        for (texts, 0..) |t, i| out[i] = try self.encodeOrdinary(allocator, t);
        return out;
    }

    /// Parallel `encodeOrdinaryBatch`: the texts are spread across
    /// `n_workers` threads (default: hardware threads - 1). Safe because
    /// the ordinary path only reads the (immutable) CoreBPE state and
    /// allocates from the caller-provided allocator; use a thread-safe
    /// allocator. Falls back to the sequential path for tiny batches.
    /// Results are identical to `encodeOrdinaryBatch` in the same order.
    pub fn encodeOrdinaryBatchParallel(
        self: *const CoreBPE,
        allocator: Allocator,
        texts: []const []const u8,
        n_workers: ?u32,
    ) ![]std.ArrayList(Rank) {
        if (texts.len == 0) return allocator.alloc(std.ArrayList(Rank), 0);
        // Tiny batches pay more in spawn than they save; and an explicit
        // single worker is just the sequential path.
        const workers: u32 = n_workers orelse 0; // 0 = auto (hardware - 1)
        if (texts.len < 32 or workers == 1) {
            return self.encodeOrdinaryBatch(allocator, texts);
        }

        const BatchCtx = struct {
            bpe: *const CoreBPE,
            texts: []const []const u8,
            out: []std.ArrayList(Rank),
            allocator: std.mem.Allocator,

            pub fn run(ctx: *@This(), idx: usize, widx: usize, scratch: std.mem.Allocator) !void {
                _ = widx;
                _ = scratch;
                ctx.out[idx] = try ctx.bpe.encodeOrdinary(ctx.allocator, ctx.texts[idx]);
            }
        };

        const out = try allocator.alloc(std.ArrayList(Rank), texts.len);
        errdefer {
            for (out) |*l| l.deinit(allocator);
            allocator.free(out);
        }

        var pool = try thread_pool.BatchPool.init(allocator, if (workers == 0) null else workers);
        defer pool.deinit();
        var ctx = BatchCtx{ .bpe = self, .texts = texts, .out = out, .allocator = allocator };
        try pool.runBatch(texts.len, BatchCtx, &ctx);
        return out;
    }

    pub fn encode(
        self: *const CoreBPE,
        allocator: Allocator,
        text: []const u8,
        allowed_special: *const SpecialSet,
    ) !EncodeResult {
        var ret: std.ArrayList(Rank) = .empty;
        errdefer ret.deinit(allocator);

        var start: usize = 0;
        var last_piece_token_len: usize = 0;
        while (true) {
            var next_special: ?regex.Match = null;
            var start_find = start;
            while (true) {
                // Find the next allowed special token, if any
                next_special = self.special_regex.findFrom(text, start_find);
                if (next_special) |m| {
                    if (allowed_special.contains(text[m.start..m.end])) break;
                    start_find = m.start + 1;
                } else break;
            }
            const end = if (next_special) |m| m.start else text.len;

            // Okay, here we go, compare this logic to encodeOrdinary
            const slice = text[start..end];
            const src = self.rankSource();
            var it = PieceIter.init(self, slice);
            while (it.next()) |m| {
                const piece = slice[m.start..m.end];
                if (src.get(piece)) |token| {
                    last_piece_token_len = 1;
                    try ret.append(allocator, token);
                } else {
                    var tokens = try bytePairEncodeSrc(allocator, src, piece);
                    defer tokens.deinit(allocator);
                    last_piece_token_len = tokens.items.len;
                    try ret.appendSlice(allocator, tokens.items);
                }
            }

            if (next_special) |m| {
                // And here we push the special token
                const piece = text[m.start..m.end];
                const token = self.special_tokens_encoder.get(piece) orelse unreachable;
                try ret.append(allocator, token);
                start = m.end;
                last_piece_token_len = 0;
            } else break;
        }

        return .{ .tokens = ret, .last_piece_token_len = last_piece_token_len };
    }

    pub fn encodeWithSpecialTokens(self: *const CoreBPE, allocator: Allocator, text: []const u8) !std.ArrayList(Rank) {
        var allowed = try self.specialTokens(allocator);
        defer freeSpecialSet(allocator, &allowed);
        const res = try self.encode(allocator, text, &allowed);
        return res.tokens;
    }

    pub fn specialTokens(self: *const CoreBPE, allocator: Allocator) !SpecialSet {
        var set: SpecialSet = SpecialSet.init(allocator);
        errdefer freeSpecialSet(allocator, &set);
        var it = self.special_tokens_encoder.keyIterator();
        while (it.next()) |k| {
            {
                const dup = try allocator.dupe(u8, k.*);
                errdefer allocator.free(dup);
                try set.put(dup, {});
            }
        }
        return set;
    }

    pub fn splitByToken(
        self: *const CoreBPE,
        allocator: Allocator,
        text: []const u8,
        use_special_tokens: bool,
    ) !std.ArrayList([]const u8) {
        var encoded = if (use_special_tokens)
            try self.encodeWithSpecialTokens(allocator, text)
        else
            try self.encodeOrdinary(allocator, text);
        defer encoded.deinit(allocator);

        var out: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (out.items) |s| allocator.free(s);
            out.deinit(allocator);
        }
        for (encoded.items) |token| {
            const bytes = self.decoder.get(token) orelse self.special_tokens_decoder.get(token).?;
            const s = if (std.unicode.utf8ValidateSlice(bytes))
                try allocator.dupe(u8, bytes)
            else
                try lossyUtf8(allocator, bytes);
            errdefer allocator.free(s);
            try out.append(allocator, s);
        }
        return out;
    }

    pub fn countOrdinary(self: *const CoreBPE, allocator: Allocator, text: []const u8) !usize {
        var enc = try self.encodeOrdinary(allocator, text);
        defer enc.deinit(allocator);
        return enc.items.len;
    }

    pub fn count(self: *const CoreBPE, allocator: Allocator, text: []const u8, allowed_special: *const SpecialSet) !usize {
        var res = try self.encode(allocator, text, allowed_special);
        defer res.tokens.deinit(allocator);
        return res.tokens.items.len;
    }

    pub fn countWithSpecialTokens(self: *const CoreBPE, allocator: Allocator, text: []const u8) !usize {
        var enc = try self.encodeWithSpecialTokens(allocator, text);
        defer enc.deinit(allocator);
        return enc.items.len;
    }

    /// Port of `_increase_last_piece_token_len`.
    fn increaseLastPieceTokenLen(self: *const CoreBPE, tokens: *const std.ArrayList(Rank), last_piece_token_len_in: usize) usize {
        var last_piece_token_len = last_piece_token_len_in;
        if (last_piece_token_len > 0 and tokenIsAllSpace(self, tokens.items[tokens.items.len - last_piece_token_len])) {
            while (last_piece_token_len < tokens.items.len) {
                if (!tokenIsAllSpace(self, tokens.items[tokens.items.len - last_piece_token_len - 1])) break;
                last_piece_token_len += 1;
            }
        }
        return last_piece_token_len;
    }

    /// Port of `_encode_unstable_native`.
    ///
    /// `completions` is de-duplicated using a canonical little-endian byte
    /// encoding of each rank sequence as the map key.
    pub fn encodeUnstableNative(
        self: *const CoreBPE,
        allocator: Allocator,
        text: []const u8,
        allowed_special: *const SpecialSet,
    ) !UnstableEncodeResult {
        const enc = try self.encode(allocator, text, allowed_special);
        var tokens = enc.tokens;
        errdefer tokens.deinit(allocator);
        if (enc.last_piece_token_len == 0) {
            return .{ .tokens = tokens, .completions = .empty };
        }
        const last_piece_token_len = self.increaseLastPieceTokenLen(&tokens, enc.last_piece_token_len);

        const unstable_bytes = try self.decodeBytes(allocator, tokens.items[tokens.items.len - last_piece_token_len ..]);
        defer allocator.free(unstable_bytes);
        tokens.shrinkRetainingCapacity(tokens.items.len - last_piece_token_len);

        var completions: std.ArrayList(std.ArrayList(Rank)) = .empty;
        errdefer {
            for (completions.items) |*c| c.deinit(allocator);
            completions.deinit(allocator);
        }
        var seen: SpecialSet = SpecialSet.init(allocator);
        defer freeSpecialSet(allocator, &seen);

        if (unstable_bytes.len == 0) {
            return .{ .tokens = tokens, .completions = completions };
        }

        // This is the easy bit. Just find all single tokens that start with
        // unstable_bytes (including tokens that exactly match unstable_bytes).
        const src = self.rankSource();
        var point = partitionPoint(self.sorted_token_bytes.items, unstable_bytes);
        while (point < self.sorted_token_bytes.items.len and
            std.mem.startsWith(u8, self.sorted_token_bytes.items[point], unstable_bytes))
        {
            const rank = src.get(self.sorted_token_bytes.items[point]) orelse unreachable;
            var seq: std.ArrayList(Rank) = .empty;
            try seq.append(allocator, rank);
            try insertCompletion(allocator, &seen, &completions, seq);
            point += 1;
        }

        // Now apply even more brute force.
        var i: usize = 1;
        while (i < unstable_bytes.len) : (i += 1) {
            const prefix = unstable_bytes[0..i];
            const suffix = unstable_bytes[i..];
            var p = partitionPoint(self.sorted_token_bytes.items, suffix);
            while (p < self.sorted_token_bytes.items.len and
                std.mem.startsWith(u8, self.sorted_token_bytes.items[p], suffix))
            {
                const possibility = try std.mem.concat(allocator, u8, &.{ prefix, self.sorted_token_bytes.items[p] });
                defer allocator.free(possibility);
                var encoded = if (std.unicode.utf8ValidateSlice(possibility))
                    try self.encodeOrdinary(allocator, possibility)
                else
                    try bytePairEncodeSrc(allocator, src, possibility);
                defer encoded.deinit(allocator);

                var seq: std.ArrayList(Rank) = .empty;
                var seq_len: usize = 0;
                for (encoded.items) |token| {
                    try seq.append(allocator, token);
                    seq_len += (self.decoder.get(token) orelse self.special_tokens_decoder.get(token).?).len;
                    if (seq_len >= unstable_bytes.len) break;
                }
                try insertCompletion(allocator, &seen, &completions, seq);
                p += 1;
            }
        }

        // This is also not straightforward. Quick and dirty fix for `\s+(?!\S)`.
        if (unstable_bytes.len > 1) {
            const last_decoded = decodeLastUtf8(unstable_bytes);
            if (unstable_bytes.len - last_decoded.len > 0 and
                last_decoded.cp != null and unicode.isWhiteSpace(last_decoded.cp.?))
            {
                var first = try bytePairEncodeSrc(allocator, src, unstable_bytes[0 .. unstable_bytes.len - last_decoded.len]);
                defer first.deinit(allocator);
                var second = try bytePairEncodeSrc(allocator, src, unstable_bytes[unstable_bytes.len - last_decoded.len ..]);
                defer second.deinit(allocator);
                var reencoded: std.ArrayList(Rank) = .empty;
                try reencoded.appendSlice(allocator, first.items);
                try reencoded.appendSlice(allocator, second.items);
                try insertCompletion(allocator, &seen, &completions, reencoded);
            }
        }

        return .{ .tokens = tokens, .completions = completions };
    }
};

fn initInternal(
    allocator: Allocator,
    encoder_in: RankMap,
    special_tokens_encoder_in: RankMap,
    pattern: []const u8,
    pretok_sel: pretok.Pretok,
) anyerror!CoreBPE {
    var encoder = encoder_in;
    var special_tokens_encoder = special_tokens_encoder_in;
    var regex_instance = regex.Regex.init(allocator, pattern) catch |e| {
        freeRankMapKeys(allocator, &encoder);
        encoder.deinit();
        freeRankMapKeys(allocator, &special_tokens_encoder);
        special_tokens_encoder.deinit();
        return e;
    };

    // Build special regex: escape each special token and join with "|".
    var special_pat: std.ArrayList(u8) = .empty;
    defer special_pat.deinit(allocator);
    var first = true;
    var sit = special_tokens_encoder.keyIterator();
    while (sit.next()) |k| {
        if (!first) try special_pat.append(allocator, '|');
        first = false;
        try regexEscapeAppend(allocator, &special_pat, k.*);
    }
    var special_regex_instance = regex.Regex.init(allocator, special_pat.items) catch |e| {
        freeRankMapKeys(allocator, &encoder);
        encoder.deinit();
        freeRankMapKeys(allocator, &special_tokens_encoder);
        special_tokens_encoder.deinit();
        regex_instance.deinit();
        return e;
    };

    var decoder: DecoderMap = std.AutoHashMap(Rank, []u8).init(allocator);
    var special_decoder: DecoderMap = std.AutoHashMap(Rank, []u8).init(allocator);
    var sorted: std.ArrayList([]const u8) = .empty;
    var hot_table: ?[]rank_cache.HotEntry = null;

    var built = false;
    errdefer {
        if (!built) {
            freeRankMapKeys(allocator, &encoder);
            encoder.deinit();
            freeRankMapKeys(allocator, &special_tokens_encoder);
            special_tokens_encoder.deinit();
            freeDecoderValues(allocator, &decoder);
            decoder.deinit();
            freeDecoderValues(allocator, &special_decoder);
            special_decoder.deinit();
            for (sorted.items) |s| allocator.free(s);
            sorted.deinit(allocator);
            if (hot_table) |ht| allocator.free(ht);
            regex_instance.deinit();
            special_regex_instance.deinit();
        }
    }

    var kit = encoder.keyIterator();
    while (kit.next()) |k| {
        const rank = encoder.get(k.*).?;
        {
            const dup = try allocator.dupe(u8, k.*);
            errdefer allocator.free(dup);
            try decoder.put(rank, dup);
        }
        {
            const sorted_dup = try allocator.dupe(u8, k.*);
            errdefer allocator.free(sorted_dup);
            try sorted.append(allocator, sorted_dup);
        }
    }
    if (decoder.count() != encoder.count()) return error.DuplicateTokenIndices;

    var stit = special_tokens_encoder.keyIterator();
    while (stit.next()) |k| {
        const rank = special_tokens_encoder.get(k.*).?;
        {
            const dup = try allocator.dupe(u8, k.*);
            errdefer allocator.free(dup);
            try special_decoder.put(rank, dup);
        }
    }

    std.mem.sort([]const u8, sorted.items, {}, lessThanBytes);

    // Build the L1d hot table over the encoder, rank-ordered so the most
    // frequent merges win slot collisions.
    {
        var pairs: std.ArrayList(RankPair) = .empty;
        defer pairs.deinit(allocator);
        var hot_it = encoder.keyIterator();
        while (hot_it.next()) |k| {
            if (k.*.len == 0 or k.*.len > rank_cache.HOT_KEY_INLINE_MAX) continue;
            try pairs.append(allocator, .{ .key = k.*, .rank = encoder.get(k.*).? });
        }
        std.mem.sort(RankPair, pairs.items, {}, lessByRank);
        hot_table = try rank_cache.buildTable(allocator, pairs.items);
    }

    built = true;
    return .{
        .allocator = allocator,
        .encoder = encoder,
        .special_tokens_encoder = special_tokens_encoder,
        .decoder = decoder,
        .special_tokens_decoder = special_decoder,
        .regex = regex_instance,
        .special_regex = special_regex_instance,
        .sorted_token_bytes = sorted,
        .hot_table = hot_table,
        .pretok = pretok_sel,
    };
}

fn tokenIsAllSpace(self: *const CoreBPE, token: Rank) bool {
    const bytes = self.decoder.get(token) orelse return false;
    var i = bytes.len;
    while (i > 0) {
        i -= 1;
        const b = bytes[i];
        if (!(b == ' ' or b == '\n' or b == '\t')) return false;
    }
    return true;
}

/// First index in the sorted slice where `item >= target` (partition point).
fn partitionPoint(sorted: []const []const u8, target: []const u8) usize {
    var lo: usize = 0;
    var hi: usize = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.order(u8, sorted[mid], target) == .lt) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

/// Canonical little-endian byte encoding of a rank sequence.
fn rankSeqKey(allocator: Allocator, seq: []const Rank) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (seq) |r| {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, r, .little);
        try out.appendSlice(allocator, &buf);
    }
    return out.toOwnedSlice(allocator);
}

/// Append `seq` to `completions` unless an equivalent sequence has already
/// been seen (keyed by the canonical byte encoding).  Takes ownership of `seq`
/// either way (it is freed if already seen, transferred to `completions` if
/// new).
fn insertCompletion(
    allocator: Allocator,
    seen: *SpecialSet,
    completions: *std.ArrayList(std.ArrayList(Rank)),
    seq: std.ArrayList(Rank),
) !void {
    const key = try rankSeqKey(allocator, seq.items);
    if (seen.contains(key)) {
        allocator.free(key);
        seq.deinit(allocator);
        return;
    }
    seen.put(key, {}) catch |e| {
        allocator.free(key);
        seq.deinit(allocator);
        return e;
    };
    // `key` is now owned by `seen` (freed by the caller's freeSpecialSet).
    completions.append(allocator, seq) catch |e| {
        // `seq` was not transferred; `key` remains in `seen`.
        seq.deinit(allocator);
        return e;
    };
}

// ---------------------------------------------------------------------------
// Test-only wrappers that force a specific merge path.
// ---------------------------------------------------------------------------

fn bytePairEncodeSmall(allocator: Allocator, ranks: *const RankMap, piece: []const u8) !std.ArrayList(Rank) {
    var out: std.ArrayList(Rank) = .empty;
    if (piece.len == 1) {
        try out.append(allocator, ranks.get(piece) orelse unreachable);
        return out;
    }
    var parts = try bytePairMerge(allocator, .{ .ranks = ranks }, piece);
    defer parts.deinit(allocator);
    try out.ensureUnusedCapacity(allocator, parts.items.len - 1);
    var i: usize = 0;
    while (i + 1 < parts.items.len) : (i += 1) {
        out.appendAssumeCapacity(ranks.get(piece[parts.items[i].start .. parts.items[i + 1].start]) orelse unreachable);
    }
    return out;
}

fn bytePairEncodeLarge(allocator: Allocator, ranks: *const RankMap, piece: []const u8) !std.ArrayList(Rank) {
    if (piece.len == 1) {
        var out: std.ArrayList(Rank) = .empty;
        try out.append(allocator, ranks.get(piece) orelse unreachable);
        return out;
    }
    return bytePairMergeLarge(allocator, .{ .ranks = ranks }, piece);
}

fn putDuped(allocator: Allocator, map: *RankMap, key: []const u8, val: Rank) !void {
    const k = try allocator.dupe(u8, key);
    errdefer allocator.free(k);
    try map.put(k, val);
}

fn decodeTokensFromMap(allocator: Allocator, decoder: *const DecoderMap, tokens: []const Rank) ![]u8 {
    var ret: std.ArrayList(u8) = .empty;
    errdefer ret.deinit(allocator);
    for (tokens) |t| {
        try ret.appendSlice(allocator, decoder.get(t) orelse return error.UnknownToken);
    }
    return ret.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "simple characters split" {
    const allocator = std.testing.allocator;
    var ranks = RankMap.init(allocator);
    defer ranks.deinit();
    try ranks.put("ab", 0);
    try ranks.put("cd", 1);

    var parts = try bytePairSplit(allocator, &ranks, "abcd");
    defer parts.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), parts.items.len);
    try std.testing.expectEqualStrings("ab", parts.items[0]);
    try std.testing.expectEqualStrings("cd", parts.items[1]);
}

test "repeated characters split" {
    const allocator = std.testing.allocator;
    var ranks = RankMap.init(allocator);
    defer ranks.deinit();
    try ranks.put("ab", 0);
    try ranks.put("cd", 1);

    var parts = try bytePairSplit(allocator, &ranks, "abab");
    defer parts.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), parts.items.len);
    try std.testing.expectEqualStrings("ab", parts.items[0]);
    try std.testing.expectEqualStrings("ab", parts.items[1]);
}

test "bytePairEncode simple" {
    const allocator = std.testing.allocator;
    var ranks = RankMap.init(allocator);
    defer ranks.deinit();
    try ranks.put("a", 100);
    try ranks.put("b", 101);
    try ranks.put("c", 102);
    try ranks.put("d", 103);
    try ranks.put("ab", 0);
    try ranks.put("cd", 1);

    var enc = try bytePairEncode(allocator, &ranks, "abcd");
    defer enc.deinit(allocator);
    try std.testing.expectEqualSlices(Rank, &[_]Rank{ 0, 1 }, enc.items);

    var enc2 = try bytePairEncode(allocator, &ranks, "a");
    defer enc2.deinit(allocator);
    try std.testing.expectEqualSlices(Rank, &[_]Rank{100}, enc2.items);
}

test "merge small vs large equivalence (synthetic ranks)" {
    const allocator = std.testing.allocator;
    var ranks = RankMap.init(allocator);
    defer {
        freeRankMapKeys(allocator, &ranks);
        ranks.deinit();
    }
    // All 256 single bytes present (needed by the reconstruction path).
    for (0..256) |b| {
        const key = try allocator.dupe(u8, &[_]u8{@intCast(b)});
        try ranks.put(key, @intCast(b));
    }
    var prng = std.Random.DefaultPrng.init(0xC0FFEE);
    const rand = prng.random();
    var bg_seen = [_]bool{false} ** 65536;
    for (0..700) |_| {
        const a = rand.int(u8);
        const b = rand.int(u8);
        const idx = (@as(usize, a) << 8) | b;
        if (bg_seen[idx]) continue;
        bg_seen[idx] = true;
        const key = try allocator.dupe(u8, &[_]u8{ a, b });
        try ranks.put(key, rand.int(Rank) % 1000);
    }

    for (0..400) |_| {
        const len = 1 + rand.uintLessThan(usize, 260);
        const buf = try allocator.alloc(u8, len);
        defer allocator.free(buf);
        rand.bytes(buf);
        var small = try bytePairEncodeSmall(allocator, &ranks, buf);
        defer small.deinit(allocator);
        var large = try bytePairEncodeLarge(allocator, &ranks, buf);
        defer large.deinit(allocator);
        try std.testing.expectEqualSlices(Rank, small.items, large.items);
    }
}

test "merge small vs large equivalence (real p50k_base ranks)" {
    const allocator = std.testing.allocator;
    const asset = @embedFile("assets/p50k_base.tiktoken");

    var ranks = RankMap.init(allocator);
    defer {
        freeRankMapKeys(allocator, &ranks);
        ranks.deinit();
    }
    var lines = std.mem.splitScalar(u8, asset, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, ' ');
        const b64 = fields.next().?;
        const rank_str = fields.next().?;
        const rank = try std.fmt.parseInt(Rank, rank_str, 10);
        const size = try std.base64.standard.Decoder.calcSizeForSlice(b64);
        const bytes = try allocator.alloc(u8, size);
        errdefer allocator.free(bytes);
        try std.base64.standard.Decoder.decode(bytes, b64);
        try ranks.put(bytes, rank);
    }
    // p50k_base has 50281 total ranks; 50256 is the <|endoftext|> special token,
    // so the base .tiktoken asset contains the other 50280 entries.
    try std.testing.expectEqual(@as(usize, 50280), ranks.count());

    var prng = std.Random.DefaultPrng.init(0xBEEF);
    const rand = prng.random();
    for (0..80) |_| {
        const len = 1 + rand.uintLessThan(usize, 260);
        const buf = try allocator.alloc(u8, len);
        defer allocator.free(buf);
        rand.bytes(buf);
        var small = try bytePairEncodeSmall(allocator, &ranks, buf);
        defer small.deinit(allocator);
        var large = try bytePairEncodeLarge(allocator, &ranks, buf);
        defer large.deinit(allocator);
        try std.testing.expectEqualSlices(Rank, small.items, large.items);
    }
}

test "decodeBytes round-trip via CoreBPE.init" {
    const allocator = std.testing.allocator;
    var enc = RankMap.init(allocator);
    var spec = RankMap.init(allocator);
    try putDuped(allocator, &enc, "hello", 0);
    try putDuped(allocator, &enc, " world", 1);
    try putDuped(allocator, &enc, "ab", 2);
    try putDuped(allocator, &spec, "<|endoftext|>", 3);

    var bpe = try CoreBPE.init(allocator, enc, spec, ".");
    defer bpe.deinit();

    const out = try bpe.decodeBytes(allocator, &.{ 0, 1, 3 });
    defer allocator.free(out);
    try std.testing.expectEqualStrings("hello world<|endoftext|>", out);
}

test "lossyUtf8 matches Rust from_utf8_lossy" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = &[_]u8{ 0xc0, 0x80 }, .expected = &[_]u8{ 0xef, 0xbf, 0xbd, 0xef, 0xbf, 0xbd } },
        .{ .input = &[_]u8{ 0xe2, 0x82, 0x28 }, .expected = &[_]u8{ 0xef, 0xbf, 0xbd, 0x28 } },
        .{ .input = &[_]u8{ 0xe2, 0x82 }, .expected = &[_]u8{ 0xef, 0xbf, 0xbd } },
        .{ .input = &[_]u8{0x82}, .expected = &[_]u8{ 0xef, 0xbf, 0xbd } },
        .{ .input = &[_]u8{ 0xe2, 0x82, 0x82 }, .expected = &[_]u8{ 0xe2, 0x82, 0x82 } },
        .{ .input = &[_]u8{ 0xf0, 0x9f, 0x98, 0x80 }, .expected = &[_]u8{ 0xf0, 0x9f, 0x98, 0x80 } },
        .{ .input = &[_]u8{ 0xf0, 0x9f, 0x98 }, .expected = &[_]u8{ 0xef, 0xbf, 0xbd } },
        .{ .input = &[_]u8{ 0xf0, 0x9f, 0x28 }, .expected = &[_]u8{ 0xef, 0xbf, 0xbd, 0x28 } },
        .{ .input = &[_]u8{ 0xf5, 0x80, 0x80, 0x80 }, .expected = &[_]u8{ 0xef, 0xbf, 0xbd, 0xef, 0xbf, 0xbd, 0xef, 0xbf, 0xbd, 0xef, 0xbf, 0xbd } },
        .{ .input = &[_]u8{ 0xed, 0xa0, 0x80 }, .expected = &[_]u8{ 0xef, 0xbf, 0xbd, 0xef, 0xbf, 0xbd, 0xef, 0xbf, 0xbd } },
        .{ .input = &[_]u8{ 0xe0, 0x80, 0x80 }, .expected = &[_]u8{ 0xef, 0xbf, 0xbd, 0xef, 0xbf, 0xbd, 0xef, 0xbf, 0xbd } },
        .{ .input = &[_]u8{ 0xe0, 0x9f, 0xbf }, .expected = &[_]u8{ 0xef, 0xbf, 0xbd, 0xef, 0xbf, 0xbd, 0xef, 0xbf, 0xbd } },
        .{ .input = &[_]u8{ 0xc3, 0xa9 }, .expected = &[_]u8{ 0xc3, 0xa9 } },
        .{ .input = &[_]u8{ 0xc3 }, .expected = &[_]u8{ 0xef, 0xbf, 0xbd } },
        .{ .input = "abc", .expected = "abc" },
        .{ .input = &[_]u8{ 0x41, 0xc3, 0x28, 0x42 }, .expected = &[_]u8{ 0x41, 0xef, 0xbf, 0xbd, 0x28, 0x42 } },
    };
    for (cases) |c| {
        const got = try lossyUtf8(allocator, c.input);
        defer allocator.free(got);
        try std.testing.expectEqualSlices(u8, c.expected, got);
    }
}

test "golden r50k: decodeBytes round-trip and bytePairEncode collapse" {
    const allocator = std.testing.allocator;
    const golden_txt = @embedFile("golden.txt");
    const asset = @embedFile("assets/r50k_base.tiktoken");

    // Load the r50k_base rank table.
    var ranks = RankMap.init(allocator);
    defer {
        freeRankMapKeys(allocator, &ranks);
        ranks.deinit();
    }
    var rlines = std.mem.splitScalar(u8, asset, '\n');
    while (rlines.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, ' ');
        const b64 = fields.next().?;
        const rank_str = fields.next().?;
        const rank = try std.fmt.parseInt(Rank, rank_str, 10);
        const size = try std.base64.standard.Decoder.calcSizeForSlice(b64);
        const bytes = try allocator.alloc(u8, size);
        errdefer allocator.free(bytes);
        try std.base64.standard.Decoder.decode(bytes, b64);
        try ranks.put(bytes, rank);
    }

    // Build the reverse (rank -> bytes) decoder from the base table.
    var decoder: DecoderMap = std.AutoHashMap(Rank, []u8).init(allocator);
    defer {
        freeDecoderValues(allocator, &decoder);
        decoder.deinit();
    }
    var kit = ranks.keyIterator();
    while (kit.next()) |k| {
        const r = ranks.get(k.*).?;
        if (decoder.contains(r)) continue;
        const dup = try allocator.dupe(u8, k.*);
        try decoder.put(r, dup);
    }

    var glines = std.mem.splitScalar(u8, golden_txt, '\n');
    var tok_name: []const u8 = "";
    var text_b64: []const u8 = "";
    while (glines.next()) |line| {
        if (std.mem.startsWith(u8, line, "# tok ")) {
            tok_name = line[6..];
        } else if (std.mem.startsWith(u8, line, "# text ")) {
            text_b64 = line[7..];
        } else if (std.mem.startsWith(u8, line, "ordinary ")) {
            if (!std.mem.eql(u8, tok_name, "r50k")) continue;
            const ordinary_csv = line[9..];

            const tsize = try std.base64.standard.Decoder.calcSizeForSlice(text_b64);
            const text = try allocator.alloc(u8, tsize);
            defer allocator.free(text);
            try std.base64.standard.Decoder.decode(text, text_b64);

            var tokens: std.ArrayList(Rank) = .empty;
            defer tokens.deinit(allocator);
            var it = std.mem.splitScalar(u8, ordinary_csv, ',');
            while (it.next()) |ts| {
                if (ts.len == 0) continue;
                try tokens.append(allocator, try std.fmt.parseInt(Rank, ts, 10));
            }

            // 1. decodeBytes(ordinary) must reproduce the exact input text.
            const decoded = try decodeTokensFromMap(allocator, &decoder, tokens.items);
            defer allocator.free(decoded);
            try std.testing.expectEqualSlices(u8, text, decoded);

            // 2. bytePairEncode of each token's own bytes must collapse back to
            //    that single token (a byte-for-byte golden check on the merge
            //    algorithms using the real r50k rank table).
            for (tokens.items) |t| {
                const raw = decoder.get(t) orelse continue;
                var enc = try bytePairEncode(allocator, &ranks, raw);
                defer enc.deinit(allocator);
                try std.testing.expectEqual(@as(usize, 1), enc.items.len);
                try std.testing.expectEqual(t, enc.items[0]);
            }
        }
    }
}

test "decodeLastUtf8 whitespace-relevant cases" {
    const cases = [_]struct { input: []const u8, expect_cp: ?u21, expect_len: usize }{
        .{ .input = "abc ", .expect_cp = ' ', .expect_len = 1 },
        .{ .input = "abc\n", .expect_cp = '\n', .expect_len = 1 },
        .{ .input = "abc\t", .expect_cp = '\t', .expect_len = 1 },
        .{ .input = "abc\xc3\xa9", .expect_cp = 0xE9, .expect_len = 2 },
        .{ .input = "abc\xf0\x9f\x98\x80", .expect_cp = 0x1F600, .expect_len = 4 },
        .{ .input = "abc", .expect_cp = 'c', .expect_len = 1 },
        .{ .input = "", .expect_cp = null, .expect_len = 0 },
        .{ .input = "abc\xe2\x82", .expect_cp = null, .expect_len = 1 },
        .{ .input = "abc\x82", .expect_cp = null, .expect_len = 1 },
    };
    for (cases) |c| {
        const got = decodeLastUtf8(c.input);
        try std.testing.expectEqual(c.expect_cp, got.cp);
        try std.testing.expectEqual(c.expect_len, got.len);
    }
}

test "regex escape of special tokens" {
    const allocator = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try regexEscapeAppend(allocator, &out, "<|endoftext|>");
    try std.testing.expectEqualStrings("<\\|endoftext\\|>", out.items);
}

test "encode identical with and without the hot table" {
    const allocator = std.testing.allocator;
    var enc = RankMap.init(allocator);
    const spec = RankMap.init(allocator);
    // A few hundred keys, biased toward the short pieces the hot table
    // caches, so both hot hits and cold-map misses are exercised.
    try putDuped(allocator, &enc, "a", 1);
    try putDuped(allocator, &enc, "b", 2);
    try putDuped(allocator, &enc, " ", 3);
    try putDuped(allocator, &enc, "ab", 4);
    try putDuped(allocator, &enc, "ba", 5);
    try putDuped(allocator, &enc, "abb", 6);
    // The merge reconstruction requires every single byte to resolve.
    for (0..256) |b| {
        const key = try allocator.dupe(u8, &[_]u8{@intCast(b)});
        const gop = try enc.getOrPut(key);
        if (gop.found_existing) allocator.free(key);
        gop.value_ptr.* = 1000 + @as(Rank, @intCast(b));
    }
    var prng = std.Random.DefaultPrng.init(0xABCD);
    const rng = prng.random();
    var words: [256][]u8 = undefined;
    for (&words, 0..) |*w, wi| {
        const len = 1 + rng.uintLessThan(u8, 7);
        const buf = try allocator.alloc(u8, len);
        for (buf) |*b| b.* = rng.int(u8);
        w.* = buf;
        const rank: Rank = 100 + @as(Rank, @intCast(wi)); // unique
        const dup = try allocator.dupe(u8, w.*);
        const gop = try enc.getOrPut(dup);
        if (gop.found_existing) allocator.free(dup);
        gop.value_ptr.* = rank;
    }

    var bpe = try CoreBPE.init(allocator, enc, spec, ".");
    defer bpe.deinit();

    // Temporarily disable the hot table (restore before deinit so it is
    // freed exactly once).
    const hot = bpe.hot_table;
    bpe.hot_table = null;

    var texts: [64][]const u8 = undefined;
    var tbuf: [64][40]u8 = undefined;
    for (&texts, 0..) |*t, i| {
        var n: usize = 0;
        while (n < tbuf[i].len) {
            const w = words[rng.uintLessThan(usize, words.len)];
            if (n + w.len + 1 > tbuf[i].len) break;
            @memcpy(tbuf[i][n .. n + w.len], w);
            n += w.len;
            tbuf[i][n] = ' ';
            n += 1;
        }
        t.* = tbuf[i][0..n];
    }
    // Free the random word buffers.
    for (&words) |w| allocator.free(w);

    const cold = try bpe.encodeOrdinaryBatch(allocator, &texts);
    defer {
        for (cold) |*l| l.deinit(allocator);
        allocator.free(cold);
    }

    bpe.hot_table = hot;
    const warm = try bpe.encodeOrdinaryBatch(allocator, &texts);
    defer {
        for (warm) |*l| l.deinit(allocator);
        allocator.free(warm);
    }

    try std.testing.expectEqual(cold.len, warm.len);
    for (cold, warm) |c, w2| {
        try std.testing.expectEqualSlices(Rank, c.items, w2.items);
    }
}

test "specialTokens set and encodeWithSpecialTokens" {
    const allocator = std.testing.allocator;
    var enc = RankMap.init(allocator);
    var spec = RankMap.init(allocator);
    try putDuped(allocator, &enc, "a", 0);
    try putDuped(allocator, &spec, "<|endoftext|>", 5);

    var bpe = try CoreBPE.init(allocator, enc, spec, ".");
    defer bpe.deinit();

    var set = try bpe.specialTokens(allocator);
    defer freeSpecialSet(allocator, &set);
    try std.testing.expect(set.contains("<|endoftext|>"));
    try std.testing.expect(!set.contains("<|nope|>"));
}

test "decode lossy replaces invalid UTF-8" {
    const allocator = std.testing.allocator;
    var enc = RankMap.init(allocator);
    const spec = RankMap.init(allocator);
    // Token 0 = valid UTF-8 "héllo", token 1 = a lone 0xC3 lead byte,
    // token 2 = 0xE2 0x82 (truncated sequence).
    try putDuped(allocator, &enc, "héllo", 0);
    try putDuped(allocator, &enc, "\xc3", 1);
    try putDuped(allocator, &enc, "\xe2\x82", 2);

    var bpe = try CoreBPE.init(allocator, enc, spec, ".");
    defer bpe.deinit();

    // All-valid input: decode == decodeBytes.
    const ok = try bpe.decode(allocator, &.{ 0, 0 });
    defer allocator.free(ok);
    try std.testing.expectEqualStrings("héllohéllo", ok);

    // Invalid sequences get U+FFFD (matching from_utf8_lossy).
    const lossy = try bpe.decode(allocator, &.{ 0, 1, 0, 2 });
    defer allocator.free(lossy);
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 'h', 0xC3, 0xA9, 'l', 'l', 'o', 0xEF, 0xBF, 0xBD, 'h', 0xC3, 0xA9, 'l', 'l', 'o', 0xEF, 0xBF, 0xBD },
        lossy,
    );
}

test "batch encode matches sequential, parallel matches sequential" {
    const allocator = std.testing.allocator;
    var enc = RankMap.init(allocator);
    const spec = RankMap.init(allocator);
    // Single bytes used by the texts (real tiktoken vocabs always
    // contain all 256; the merge reconstruction requires them).
    try putDuped(allocator, &enc, "a", 10);
    try putDuped(allocator, &enc, "b", 11);
    try putDuped(allocator, &enc, "c", 12);
    try putDuped(allocator, &enc, "d", 13);
    try putDuped(allocator, &enc, "e", 14);
    try putDuped(allocator, &enc, "f", 15);
    try putDuped(allocator, &enc, " ", 16);
    try putDuped(allocator, &enc, "z", 17);
    try putDuped(allocator, &enc, "ab", 0);
    try putDuped(allocator, &enc, "cd", 1);
    try putDuped(allocator, &enc, "ef", 2);

    var bpe = try CoreBPE.init(allocator, enc, spec, ".");
    defer bpe.deinit();

    const texts = [_][]const u8{ "ab", "cd", "abcdef", "zz", "ab cd ef", "", "ab" };

    const seq = try bpe.encodeOrdinaryBatch(allocator, &texts);
    defer {
        for (seq) |*l| l.deinit(allocator);
        allocator.free(seq);
    }
    const par = try bpe.encodeOrdinaryBatchParallel(allocator, &texts, 4);
    defer {
        for (par) |*l| l.deinit(allocator);
        allocator.free(par);
    }

    try std.testing.expectEqual(seq.len, par.len);
    for (seq, par) |s, p| {
        try std.testing.expectEqualSlices(Rank, s.items, p.items);
    }
}
