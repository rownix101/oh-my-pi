//! Batch numeric vector kernels for mnemopi recall paths — Zig port of
//! `crates/pi-natives/src/vectors.rs`.
//!
//! Semantics mirror the TypeScript reference implementations in
//! `packages/mnemopi/src/core` exactly — same accumulation order, same
//! non-finite handling, same tie-breaking — so float scores are bit-identical
//! to the TS versions and integer results are exactly equal.
//!
//! Known divergence from the Rust port (tracked, not silent): the full
//! lowercase conversion uses uucode's simple + unconditional-special mappings
//! (covering e.g. İ → "i̇"); the contextual Greek Final_Sigma rule is not
//! applied. Non-ASCII Greek text can therefore tokenize differently from the
//! Rust addon.

const std = @import("std");
const napi = @import("napi.zig");
const uucode = @import("uucode");

const c_alloc = std.heap.c_allocator;

fn finiteOrZero(v: f64) f64 {
    return if (std.math.isFinite(v)) v else 0.0;
}

/// Cosine similarity with the exact semantics of mnemopi's TS
/// `cosineSimilarity`: iterate `max(len_a, len_b)` elements, treat missing
/// and non-finite entries as `0`, return `0` when either norm is zero.
///
/// Splitting the shared prefix from the tails preserves bit-exactness: tail
/// terms of the shorter side only ever add `±0.0` to `dot` and `+0.0` to its
/// own norm, in the same index order as the TS loop.
fn cosineOne(a: []const f64, b: []const f64) f64 {
    if (a.len == 0 and b.len == 0) return 0.0;
    const shared = @min(a.len, b.len);
    var dot: f64 = 0.0;
    var norm_a: f64 = 0.0;
    var norm_b: f64 = 0.0;
    for (0..shared) |i| {
        const av = finiteOrZero(a[i]);
        const bv = finiteOrZero(b[i]);
        dot += av * bv;
        norm_a += av * av;
        norm_b += bv * bv;
    }
    for (a[shared..]) |raw| {
        const av = finiteOrZero(raw);
        norm_a += av * av;
    }
    for (b[shared..]) |raw| {
        const bv = finiteOrZero(raw);
        norm_b += bv * bv;
    }
    if (norm_a == 0.0 or norm_b == 0.0) return 0.0;
    return dot / (@sqrt(norm_a) * @sqrt(norm_b));
}

/// All pairs `(i, j)` with `i < j` whose cosine similarity meets `threshold`.
///
/// `vectors` is `count` vectors flattened row-major at `dim` `f64` elements
/// per row (zero-padded, which matches the TS `?? 0` missing-element
/// semantics). Returns pairs flattened as `[i0, j0, i1, j1, ...]` in the same
/// `(i, j)` visit order as the TS nested loop.
fn cosineSimilarityPairsInner(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 4);
    const vectors = try napi.getF64Array(env, argv[0]);
    const count = try napi.getU32(env, argv[1]);
    const dim = try napi.getU32(env, argv[2]);
    const threshold = try napi.getF64(env, argv[3]);

    const c: usize = count;
    const d: usize = dim;
    if (vectors.len != c * d) {
        _ = napi.napi_throw_type_error(env, null, "vectors length must equal count * dim");
        return error.Thrown;
    }
    var pairs: std.ArrayList(u32) = .empty;
    defer pairs.deinit(c_alloc);
    var i: usize = 0;
    while (i < c) : (i += 1) {
        const left = vectors[i * d .. (i + 1) * d];
        var j = i + 1;
        while (j < c) : (j += 1) {
            const right = vectors[j * d .. (j + 1) * d];
            if (cosineOne(left, right) >= threshold) {
                try pairs.append(c_alloc, @intCast(i));
                try pairs.append(c_alloc, @intCast(j));
            }
        }
    }
    return napi.createU32Array(env, pairs.items);
}

pub fn cosineSimilarityPairs(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return cosineSimilarityPairsInner(env, info) catch return napi.nullValue();
}

const ScoredRow = struct { score: f64, row: u32 };

fn scoreDesc(_: void, a: ScoredRow, b: ScoredRow) bool {
    return a.score > b.score;
}

/// Score every row of a normalized `f32` matrix against `query` and return
/// the top `limit` rows.
///
/// Mirrors the TS `searchExactVectorIndex` loop bit-exactly: the query is
/// normalized by the L2 norm of its *full* length, each row score sums
/// `matrix[row][col] * (query[col] / norm)` over
/// `min(query.len, dimensions)` columns in column order. Ranking matches the
/// TS stable sort: score descending, lower row index first on exact ties
/// (`-0.0` and `+0.0` compare equal). Callers are expected to enforce the TS
/// guards first (finite query with a positive norm, non-empty matrix).
fn vectorIndexTopKInner(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 4);
    const matrix = try napi.getF32Array(env, argv[0]);
    const dimensions = try napi.getU32(env, argv[1]);
    const query = try napi.getF64Array(env, argv[2]);
    const limit = try napi.getU32(env, argv[3]);

    const dims: usize = dimensions;
    if (dims == 0 or matrix.len % dims != 0) {
        _ = napi.napi_throw_type_error(env, null, "matrix length must be a positive multiple of dimensions");
        return error.Thrown;
    }
    const count = matrix.len / dims;

    var norm_sq: f64 = 0.0;
    for (query) |value| norm_sq += value * value;
    const norm = @sqrt(norm_sq);
    // Hoisting the per-column division out of the row loop is bitwise
    // identical to the TS per-row `query[col] / queryNorm`.
    const query_dims = @min(query.len, dims);
    const normalized = try c_alloc.alloc(f64, query_dims);
    defer c_alloc.free(normalized);
    for (0..query_dims) |i| normalized[i] = query[i] / norm;

    const order = try c_alloc.alloc(ScoredRow, count);
    defer c_alloc.free(order);
    for (0..count) |row| {
        const base = row * dims;
        var score: f64 = 0.0;
        for (normalized, 0..) |qv, col| {
            score += @as(f64, matrix[base + col]) * qv;
        }
        order[row] = .{ .score = score, .row = @intCast(row) };
    }
    // JS comparator `(a, b) => b.score - a.score` under a stable sort: strict
    // score ordering, otherwise (equal, including ±0.0) original row order.
    // std.sort.stableSort is a merge sort, so ties keep insertion (row) order.
    std.sort.block(ScoredRow, order, {}, scoreDesc);

    const take = @min(@as(usize, limit), order.len);
    const indices = try c_alloc.alloc(u32, take);
    defer c_alloc.free(indices);
    const scores = try c_alloc.alloc(f64, take);
    defer c_alloc.free(scores);
    for (0..take) |k| {
        indices[k] = order[k].row;
        scores[k] = order[k].score;
    }

    var obj: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_object(env, &obj));
    try napi.setProp(env, obj, "indices", try napi.createU32Array(env, indices));
    try napi.setProp(env, obj, "scores", try napi.createF64Array(env, scores));
    return obj;
}

pub fn vectorIndexTopK(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return vectorIndexTopKInner(env, info) catch return napi.nullValue();
}

/// ECMA-262 `\s` (`WhiteSpace` ∪ `LineTerminator`), which differs from Rust's
/// `char::is_whitespace` (JS additionally includes U+FEFF).
fn isJsWhitespace(cp: u21) bool {
    return switch (cp) {
        0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x20, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        else => false,
    };
}

fn wordLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Append `cp` to `cur` lowercased per the JS/Rust full case conversion:
/// unconditional special lowercase mapping (e.g. İ → "i̇") when present,
/// otherwise the simple lowercase mapping (identity when none). Conditional
/// cases (Greek Final_Sigma) are not applied — a documented divergence for
/// non-English text.
fn appendLowercased(alloc: std.mem.Allocator, cur: *std.ArrayList(u8), cp: u21) !void {
    var buf: [1]u21 = undefined;
    const special = uucode.get(.special_lowercase_mapping, cp).with(&buf, cp);
    const mapping: []const u21 = if (special.len > 0)
        special
    else
        &.{uucode.get(.simple_lowercase_mapping, cp)};
    for (mapping) |c| {
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(c, &enc) catch unreachable;
        try cur.appendSlice(alloc, enc[0..n]);
    }
}

/// Append the current word to `words` if non-empty (already lowercased).
fn flushWord(alloc: std.mem.Allocator, words: *std.ArrayList([]const u8), cur: *std.ArrayList(u8)) !void {
    if (cur.items.len == 0) return;
    const word = try alloc.dupe(u8, cur.items);
    try words.append(alloc, word);
    cur.clearRetainingCapacity();
}

/// Lowercased word set per the TS `jaccardSimilarity` tokenizer:
/// `text.toLowerCase().split(/\s+/).filter(Boolean)` into a `Set`.
/// Returned sorted and deduplicated for merge-based intersection counting.
fn wordSet(alloc: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (words.items) |w| alloc.free(w);
        words.deinit(alloc);
    }
    var cur: std.ArrayList(u8) = .empty;
    defer cur.deinit(alloc);

    var it = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
    while (it.nextCodepoint()) |cp| {
        if (isJsWhitespace(cp)) {
            try flushWord(alloc, &words, &cur);
        } else {
            try appendLowercased(alloc, &cur, cp);
        }
    }
    try flushWord(alloc, &words, &cur);

    std.mem.sort([]const u8, words.items, {}, wordLess);
    var out_len: usize = 0;
    for (words.items) |word| {
        if (out_len == 0 or !std.mem.eql(u8, words.items[out_len - 1], word)) {
            words.items[out_len] = word;
            out_len += 1;
        } else {
            alloc.free(word);
        }
    }
    words.items.len = out_len;
    // Return an owned contiguous copy so callers can free the slice and each
    // word independently; the ArrayList backing buffer is dropped.
    const owned = try alloc.dupe([]const u8, words.items);
    words.deinit(alloc);
    return owned;
}

/// Jaccard similarity of two sorted, deduplicated word sets. Matches the TS
/// `jaccardSimilarity`: `0` when either set is empty, otherwise
/// `|A ∩ B| / (|A| + |B| - |A ∩ B|)` with exact integer counts.
fn jaccardSorted(a: []const []const u8, b: []const []const u8) f64 {
    if (a.len == 0 or b.len == 0) return 0.0;
    var intersection: usize = 0;
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        switch (std.mem.order(u8, a[i], b[j])) {
            .lt => i += 1,
            .gt => j += 1,
            .eq => {
                intersection += 1;
                i += 1;
                j += 1;
            },
        }
    }
    return @as(f64, @floatFromInt(intersection)) /
        @as(f64, @floatFromInt(a.len + b.len - intersection));
}

/// MMR selection over pre-sorted candidates using Jaccard word similarity.
///
/// `contents[i]` and `scores[i]` describe candidate `i`, already sorted by
/// relevance exactly as the TS `mmrRerank` sorts them. Replicates the TS
/// selection loop exactly: candidate `0` is always taken first; each round
/// picks the remaining candidate maximizing
/// `lambda * score - (1 - lambda) * maxSimilarity(selected)` with strict
/// `>` comparisons, so ties keep the earliest remaining candidate — and a
/// round where every score is `NaN` picks the first remaining candidate.
/// Returns the selected indices into the input order.
fn mmrRerankIndicesInner(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 4);
    const contents = try napi.getStringArray(env, argv[0], c_alloc);
    defer {
        for (contents) |s| c_alloc.free(s);
        c_alloc.free(contents);
    }
    const scores = try napi.getF64Array(env, argv[1]);
    const lambda_param = try napi.getF64(env, argv[2]);
    const top_k = try napi.getU32(env, argv[3]);

    if (scores.len != contents.len) {
        _ = napi.napi_throw_type_error(env, null, "scores length must equal contents length");
        return error.Thrown;
    }
    const limit: usize = top_k;
    const count = contents.len;
    if (limit == 0 or count == 0) return napi.createU32Array(env, &.{});

    const sets = try c_alloc.alloc([][]const u8, count);
    defer {
        for (sets) |ws| {
            for (ws) |w| c_alloc.free(w);
            c_alloc.free(ws);
        }
        c_alloc.free(sets);
    }
    for (contents, 0..) |text, i| sets[i] = try wordSet(c_alloc, text);

    var selected: std.ArrayList(u32) = .empty;
    defer selected.deinit(c_alloc);
    try selected.append(c_alloc, 0);
    var remaining: std.ArrayList(usize) = .empty;
    defer remaining.deinit(c_alloc);
    for (1..count) |i| try remaining.append(c_alloc, i);

    while (remaining.items.len > 0 and selected.items.len < limit) {
        var best_idx: usize = 0;
        var best_score = -std.math.inf(f64);
        for (remaining.items, 0..) |candidate, idx| {
            var max_similarity: f64 = 0.0;
            for (selected.items) |picked| {
                const similarity = jaccardSorted(sets[candidate], sets[picked]);
                if (similarity > max_similarity) max_similarity = similarity;
            }
            const relevance = scores[candidate];
            const mmr_score = lambda_param * relevance - (1.0 - lambda_param) * max_similarity;
            if (mmr_score > best_score) {
                best_score = mmr_score;
                best_idx = idx;
            }
        }
        try selected.append(c_alloc, @intCast(remaining.orderedRemove(best_idx)));
    }
    if (selected.items.len < limit) {
        for (remaining.items) |cand| try selected.append(c_alloc, @intCast(cand));
        selected.shrinkRetainingCapacity(@min(selected.items.len, limit));
    }
    return napi.createU32Array(env, selected.items);
}

pub fn mmrRerankIndices(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return mmrRerankIndicesInner(env, info) catch return napi.nullValue();
}

const testing = @import("std").testing;

test "cosine matches reference semantics" {
    try testing.expectEqual(@as(f64, 0.0), cosineOne(&.{}, &.{}));
    try testing.expectEqual(@as(f64, 0.0), cosineOne(&.{ 1.0, 0.0 }, &.{ 0.0, 0.0 }));
    const same = cosineOne(&.{ 1.0, 2.0, 3.0 }, &.{ 1.0, 2.0, 3.0 });
    try testing.expect(@abs(same - 1.0) < 1e-12);
    // Non-finite entries are zeroed, mismatched lengths pad with zero.
    const sim = cosineOne(&.{ std.math.nan(f64), 1.0 }, &.{ 0.5, 1.0, 2.0 });
    const expect = 1.0 / (@sqrt(1.0) * @sqrt(0.25 + 1.0 + 4.0));
    try testing.expect(@abs(sim - expect) < 1e-12);
}

test "word set matches js tokenizer" {
    const set = try wordSet(testing.allocator, "Hello\u{00a0}WORLD hello\u{feff}world");
    defer {
        for (set) |w| testing.allocator.free(w);
        testing.allocator.free(set);
    }
    try testing.expectEqual(@as(usize, 2), set.len);
    try testing.expectEqualStrings("hello", set[0]);
    try testing.expectEqualStrings("world", set[1]);
    const empty = try wordSet(testing.allocator, " \t\n");
    try testing.expectEqual(@as(usize, 0), empty.len);
    try testing.expect(!isJsWhitespace(0x200b)); // ZWSP is not JS \s
}

test "jaccard matches reference" {
    const a = try wordSet(testing.allocator, "the quick brown fox");
    defer {
        for (a) |w| testing.allocator.free(w);
        testing.allocator.free(a);
    }
    const b = try wordSet(testing.allocator, "the lazy brown dog");
    defer {
        for (b) |w| testing.allocator.free(w);
        testing.allocator.free(b);
    }
    const sim = jaccardSorted(a, b);
    try testing.expect(@abs(sim - 2.0 / 6.0) < 1e-12);
    const empty = try wordSet(testing.allocator, "");
    defer testing.allocator.free(empty);
    try testing.expectEqual(@as(f64, 0.0), jaccardSorted(a, empty));
}
