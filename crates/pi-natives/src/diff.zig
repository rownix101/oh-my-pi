//! jsdiff-compatible diff primitives — Zig port of
//! `crates/pi-natives/src/diff.rs`.
//!
//! Line, line-array, and word diffs plus a unified-patch hunk builder, all
//! producing byte-identical output to the `diff` npm package (jsdiff v9) under
//! its default options. The Myers O(ND) core is a faithful port of jsdiff's
//! `base.ts`, including its greedy tie-breaking and the edit-graph edge pruning
//! (`minDiagonalToConsider` / `maxDiagonalToConsider`), so change coalescing
//! matches jsdiff run-for-run rather than merely being "a" minimal diff.
//!
//! Everything operates on UTF-16 code units end to end — `[]const u16` at the
//! N-API boundary — which is the exact value space of JS strings. Ill-formed
//! input (unpaired surrogates) is legal content that diffs code-unit-for-code-
//! unit like jsdiff, so callers never need a JS fallback, and no UTF-8
//! conversion happens in either direction.
//!
//! The Rust `Rc<Component>` chains (structural sharing across diagonals) are
//! modeled as a reference-counted node pool: `PathState.last` holds a node
//! index, and each node keeps one reference on its `prev`, so memory stays
//! proportional to the live frontier instead of the full O(D^2) history.

const std = @import("std");
const napi = @import("napi.zig");

const c_alloc = std.heap.c_allocator;

/// UTF-16 code unit for `\n`.
const LF: u16 = 0x000a;

const Allocator = std.mem.Allocator;

// ═══════════════════════════════════════════════════════════════════════════
// Myers core (port of jsdiff base.ts, default options)
// ═══════════════════════════════════════════════════════════════════════════

/// A run of tokens sharing one edit classification, in forward order.
const Run = struct {
    count: usize,
    added: bool,
    removed: bool,
};

/// Reverse-linked component-list node. `prev` is an index into the pool;
/// sharing mirrors jsdiff's `previousComponent` Rc chains.
const Component = struct {
    count: usize,
    added: bool,
    removed: bool,
    prev: ?usize,
    refs: u32,
};

/// Reference-counted pool with a free list: nodes are freed back into the
/// pool as soon as their last reference drops, exactly like `Rc` drops.
const NodePool = struct {
    alloc: Allocator,
    nodes: std.ArrayList(Component) = .empty,
    free: std.ArrayList(usize) = .empty,

    fn init(alloc: Allocator) NodePool {
        return .{ .alloc = alloc };
    }

    fn deinit(self: *NodePool) void {
        self.nodes.deinit(self.alloc);
        self.free.deinit(self.alloc);
    }

    /// Allocate a node with `refs = 1`. `prev` is NOT retained — callers
    /// transfer or clone references explicitly (see retain).
    fn create(self: *NodePool, count: usize, added: bool, removed: bool, prev: ?usize) !usize {
        const node = Component{ .count = count, .added = added, .removed = removed, .prev = prev, .refs = 1 };
        if (self.free.pop()) |idx| {
            std.debug.assert(self.nodes.items[idx].refs == 0); // free list must only hold dead nodes
            self.nodes.items[idx] = node;
            return idx;
        }
        try self.nodes.append(self.alloc, node);
        return self.nodes.items.len - 1;
    }

    /// Add one reference (jsdiff's `Rc::clone`).
    fn retain(self: *NodePool, idx: ?usize) void {
        if (idx) |i| self.nodes.items[i].refs += 1;
    }

    /// Drop one reference; free the node (and, recursively, now-unreferenced
    /// predecessors) when it hits zero. Mirrors `Rc` drop semantics.
    fn release(self: *NodePool, idx: ?usize) void {
        var cur = idx;
        while (cur) |i| {
            const node = &self.nodes.items[i];
            std.debug.assert(node.refs > 0); // double-release guard
            node.refs -= 1;
            if (node.refs > 0) break; // a live tail still references the chain
            const prev = node.prev;
            node.prev = null; // break the chain so the walk terminates here
            self.free.append(self.alloc, i) catch {};
            cur = prev;
        }
    }
};

/// Frontier state for one diagonal: furthest old-position reached plus the
/// component chain that got there.
const PathState = struct {
    old_pos: isize,
    last: ?usize,
};

/// Extend `path` along its diagonal while tokens match, recording the common
/// run. Returns the new-token position (mirrors jsdiff `extractCommon`).
fn extractCommon(pool: *NodePool, path: *PathState, new: []const u32, old: []const u32, diagonal: isize) !isize {
    const new_len: isize = @intCast(new.len);
    const old_len: isize = @intCast(old.len);
    var old_pos = path.old_pos;
    var new_pos = old_pos - diagonal;
    var common: usize = 0;
    while (new_pos + 1 < new_len and old_pos + 1 < old_len and
        old[@as(usize, @intCast(old_pos + 1))] == new[@as(usize, @intCast(new_pos + 1))])
    {
        new_pos += 1;
        old_pos += 1;
        common += 1;
    }
    if (common > 0) {
        // The path's reference to its old chain head moves into the new
        // node's `prev` (path.last.take() in jsdiff) — no refcount change.
        path.last = try pool.create(common, false, false, path.last);
    }
    path.old_pos = old_pos;
    return new_pos;
}

/// Branch from `path` with one added or removed token (mirrors jsdiff
/// `addToPath`, which merges into the previous component when the edit kind
/// repeats). The new path CLONES the referenced chain head (refcount up);
/// the source path keeps its own reference.
fn addToPath(pool: *NodePool, path: *const PathState, added: bool, removed: bool, old_pos_inc: isize) !PathState {
    const old_pos = path.old_pos + old_pos_inc;
    if (path.last) |last_idx| {
        const last = pool.nodes.items[last_idx];
        if (last.added == added and last.removed == removed) {
            pool.retain(last.prev);
            return .{ .old_pos = old_pos, .last = try pool.create(last.count + 1, added, removed, last.prev) };
        }
    }
    pool.retain(path.last);
    return .{ .old_pos = old_pos, .last = try pool.create(1, added, removed, path.last) };
}

/// Convert the winning component chain into forward-ordered runs.
fn buildRuns(alloc: Allocator, pool: *NodePool, last: ?usize) ![]Run {
    var runs: std.ArrayList(Run) = .empty;
    var cur = last;
    while (cur) |i| {
        const node = pool.nodes.items[i];
        try runs.append(alloc, .{ .count = node.count, .added = node.added, .removed = node.removed });
        cur = node.prev;
    }
    std.mem.reverse(Run, runs.items);
    return runs.toOwnedSlice(alloc);
}

/// Myers O(ND) diff over interned token ids, replicating jsdiff's default
/// (non-`oneChangePerToken`, no timeout / `maxEditLength`) execution path so
/// the resulting run structure is identical. Returns an owned slice.
fn myersDiff(alloc: Allocator, old: []const u32, new: []const u32) ![]Run {
    const old_len: isize = @intCast(old.len);
    const new_len: isize = @intCast(new.len);
    const max_edit: isize = old_len + new_len;
    const offset: isize = max_edit + 1;
    var best = try alloc.alloc(?PathState, @intCast(2 * max_edit + 3));
    defer alloc.free(best);
    @memset(best, null);

    var pool = NodePool.init(alloc);
    defer pool.deinit();

    // Seed edit length 0: the content may start with common tokens.
    var seed = PathState{ .old_pos = -1, .last = null };
    const seed_new_pos = try extractCommon(&pool, &seed, new, old, 0);
    if (seed.old_pos + 1 >= old_len and seed_new_pos + 1 >= new_len) {
        return buildRuns(alloc, &pool, seed.last);
    }
    best[@intCast(offset)] = seed;

    var min_diagonal: isize = std.math.minInt(isize);
    var max_diagonal: isize = std.math.maxInt(isize);
    var edit_length: isize = 1;
    while (edit_length <= max_edit) : (edit_length += 1) {
        var diagonal = @max(min_diagonal, -edit_length);
        while (diagonal <= @min(max_diagonal, edit_length)) : (diagonal += 2) {
            const idx: usize = @intCast(diagonal + offset);
            const remove_path: ?PathState = best[idx - 1];
            const add_path_old_pos: ?isize = if (best[idx + 1]) |p| p.old_pos else null;
            const can_add = if (add_path_old_pos) |old_pos| blk: {
                const add_new_pos = old_pos - diagonal;
                break :blk add_new_pos >= 0 and add_new_pos < new_len;
            } else false;
            const can_remove = if (remove_path) |p| p.old_pos + 1 < old_len else false;
            if (!can_add and !can_remove) {
                // Dead end: neither source path can extend onto this diagonal.
                // Release the consumed remove slot and any stale occupant of
                // the current slot before nulling both.
                pool.release(if (best[idx - 1]) |p| p.last else null);
                pool.release(if (best[idx]) |p| p.last else null);
                best[idx - 1] = null;
                best[idx] = null;
                continue;
            }

            // Branch from the prior path whose old-text position is furthest
            // along, preferring the insertion path on ties (jsdiff order).
            //
            // The remove slot is released only AFTER addToPath: the two source
            // chains share nodes, and releasing the loser first could free a
            // shared tail that the winning branch still needs to retain —
            // the freed nodes would then be reanimated with stale data.
            const base_path: PathState = if (!can_remove or (can_add and remove_path.?.old_pos < add_path_old_pos.?))
                try addToPath(&pool, &best[idx + 1].?, true, false, 0)
            else
                try addToPath(&pool, &remove_path.?, false, true, 1);
            best[idx - 1] = null;
            pool.release(if (remove_path) |p| p.last else null);
            var base = base_path;
            const new_pos = try extractCommon(&pool, &base, new, old, diagonal);
            if (base.old_pos + 1 >= old_len and new_pos + 1 >= new_len) {
                return buildRuns(alloc, &pool, base.last);
            }
            if (base.old_pos + 1 >= old_len) {
                max_diagonal = @min(max_diagonal, diagonal - 1);
            }
            if (new_pos + 1 >= new_len) {
                min_diagonal = @max(min_diagonal, diagonal + 1);
            }
            pool.release(if (best[idx]) |p| p.last else null);
            best[idx] = base;
        }
    }
    unreachable; // Myers diff terminates within oldLen + newLen edits
}

/// Exact code-unit equality context for the token interner.
const TokenCtx = struct {
    pub fn hash(_: TokenCtx, key: []const u16) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(key));
    }
    pub fn eql(_: TokenCtx, a: []const u16, b: []const u16) bool {
        return std.mem.eql(u16, a, b);
    }
};

const TokenMap = std.HashMapUnmanaged([]const u16, u32, TokenCtx, 80);

/// Intern each token as a dense id under exact code-unit equality, so the
/// Myers core compares `u32`s instead of re-hashing slices per probe.
fn internExact(alloc: Allocator, old_tokens: []const []const u16, new_tokens: []const []const u16) !struct { old_ids: []u32, new_ids: []u32 } {
    var ids = TokenMap{};
    defer ids.deinit(alloc);
    var next: u32 = 0;
    const old_ids = try alloc.alloc(u32, old_tokens.len);
    errdefer alloc.free(old_ids);
    for (old_tokens, 0..) |token, i| {
        const gop = try ids.getOrPut(alloc, token);
        if (!gop.found_existing) {
            gop.value_ptr.* = next;
            next += 1;
        }
        old_ids[i] = gop.value_ptr.*;
    }
    const new_ids = try alloc.alloc(u32, new_tokens.len);
    for (new_tokens, 0..) |token, i| {
        const gop = try ids.getOrPut(alloc, token);
        if (!gop.found_existing) {
            gop.value_ptr.* = next;
            next += 1;
        }
        new_ids[i] = gop.value_ptr.*;
    }
    return .{ .old_ids = old_ids, .new_ids = new_ids };
}

/// One change object: a run of added, removed, or common tokens with an
/// owned, joined value. `alloc` is the allocator that owns `value`.
const Change = struct {
    value: []u16,
    count: u32,
    added: bool,
    removed: bool,
    alloc: Allocator,

    fn deinit(self: *Change) void {
        self.alloc.free(self.value);
    }
};

/// Map runs back to change objects, joining token slices with `join`.
/// Common runs take their text from the new tokens, matching jsdiff
/// `buildValues` with `useLongestToken == false`.
fn buildChanges(
    alloc: Allocator,
    runs: []const Run,
    old_tokens: []const []const u16,
    new_tokens: []const []const u16,
    comptime join: fn (Allocator, []const []const u16) anyerror![]u16,
) !std.ArrayList(Change) {
    var out: std.ArrayList(Change) = .empty;
    var old_pos: usize = 0;
    var new_pos: usize = 0;
    for (runs) |run| {
        const value: []u16 = if (run.removed) blk: {
            const v = try join(alloc, old_tokens[old_pos .. old_pos + run.count]);
            old_pos += run.count;
            break :blk v;
        } else blk: {
            const v = try join(alloc, new_tokens[new_pos .. new_pos + run.count]);
            new_pos += run.count;
            if (!run.added) old_pos += run.count;
            break :blk v;
        };
        try out.append(alloc, .{ .value = value, .count = @intCast(run.count), .added = run.added, .removed = run.removed, .alloc = alloc });
    }
    return out;
}

// ═══════════════════════════════════════════════════════════════════════════
// Line diff
// ═══════════════════════════════════════════════════════════════════════════

/// jsdiff line tokenization under default options: each token is a line
/// including its `\n` (or `\r\n`) terminator; a final line without a newline
/// is kept as-is; a lone `\r` never terminates a line.
fn lineTokens(alloc: Allocator, text: []const u16) ![][]const u16 {
    var tokens: std.ArrayList([]const u16) = .empty;
    var start: usize = 0;
    for (text, 0..) |unit, i| {
        if (unit == LF) {
            try tokens.append(alloc, text[start .. i + 1]);
            start = i + 1;
        }
    }
    if (start < text.len) try tokens.append(alloc, text[start..]);
    return tokens.toOwnedSlice(alloc);
}

/// `text.split("\n")` — empty segments preserved, including a trailing empty
/// line and one empty token for empty input (Rust `str::split` semantics).
fn splitLines(alloc: Allocator, text: []const u16) ![][]const u16 {
    var out: std.ArrayList([]const u16) = .empty;
    var start: usize = 0;
    for (text, 0..) |unit, i| {
        if (unit == LF) {
            try out.append(alloc, text[start..i]);
            start = i + 1;
        }
    }
    try out.append(alloc, text[start..]);
    return out.toOwnedSlice(alloc);
}

fn diffLineTokens(alloc: Allocator, old_tokens: []const []const u16, new_tokens: []const []const u16) ![]Run {
    const interned = try internExact(alloc, old_tokens, new_tokens);
    defer {
        alloc.free(interned.old_ids);
        alloc.free(interned.new_ids);
    }
    return myersDiff(alloc, interned.old_ids, interned.new_ids);
}

/// Concatenate token slices (jsdiff line `join`).
fn concatTokens(alloc: Allocator, tokens: []const []const u16) ![]u16 {
    var out: std.ArrayList(u16) = .empty;
    for (tokens) |token| try out.appendSlice(alloc, token);
    return out.toOwnedSlice(alloc);
}

/// Line diff with jsdiff `diffLines(oldText, newText)` semantics (default
/// options). Change values keep line terminators, and common runs are joined
/// from the new text.
fn diffLinesImpl(alloc: Allocator, old_text: []const u16, new_text: []const u16) !std.ArrayList(Change) {
    const old_tokens = try lineTokens(alloc, old_text);
    defer alloc.free(old_tokens);
    const new_tokens = try lineTokens(alloc, new_text);
    defer alloc.free(new_tokens);
    const runs = try diffLineTokens(alloc, old_tokens, new_tokens);
    defer alloc.free(runs);
    return buildChanges(alloc, runs, old_tokens, new_tokens, concatTokens);
}

/// Diff `oldText.split("\n")` against `newText.split("\n")` with jsdiff
/// `diffArrays` semantics (exact code-unit equality, empty lines preserved),
/// returning only run lengths.
fn diffLineRunsImpl(alloc: Allocator, old_text: []const u16, new_text: []const u16) ![]Run {
    const old_tokens = try splitLines(alloc, old_text);
    defer alloc.free(old_tokens);
    const new_tokens = try splitLines(alloc, new_text);
    defer alloc.free(new_tokens);
    return diffLineTokens(alloc, old_tokens, new_tokens);
}

// ═══════════════════════════════════════════════════════════════════════════
// Structured patch (port of jsdiff patch/create.ts hunk builder)
// ═══════════════════════════════════════════════════════════════════════════

/// Prepend a `+`/`-`/` ` marker to a line's code units.
fn prefixedLine(alloc: Allocator, prefix: u8, line: []const u16) !std.ArrayList(u16) {
    var out: std.ArrayList(u16) = .empty;
    try out.ensureUnusedCapacity(alloc, 1 + line.len);
    out.appendAssumeCapacity(prefix);
    out.appendSliceAssumeCapacity(line);
    return out;
}

/// `\ No newline at end of file`, as UTF-16 code units.
fn noNewlineMarker() []const u16 {
    return std.unicode.utf8ToUtf16LeStringLiteral("\\ No newline at end of file");
}

const Hunk = struct {
    old_start: u32,
    old_lines: u32,
    new_start: u32,
    new_lines: u32,
    /// Owned lines; `+`/`-`/` `-prefixed without trailing newlines, plus
    /// `\ No newline at end of file` markers where applicable.
    lines: std.ArrayList(std.ArrayList(u16)),
};

const RawHunk = struct {
    old_start: usize,
    old_lines: usize,
    new_start: usize,
    new_lines: usize,
    lines: std.ArrayList(std.ArrayList(u16)),
};

const ChangeLines = struct {
    added: bool,
    removed: bool,
    lines: []const []const u16,
};

/// Unified-diff hunks with jsdiff
/// `structuredPatch(_, _, oldText, newText, _, _, { context }).hunks`
/// semantics. `context` defaults to 4 like jsdiff. Returns an owned slice of
/// owned hunks (caller frees each hunk's lines and the slice).
fn structuredPatchHunksImpl(alloc: Allocator, old_text: []const u16, new_text: []const u16, context: ?u32) ![]Hunk {
    const ctx: usize = if (context) |value| value else 4;
    const old_tokens = try lineTokens(alloc, old_text);
    defer alloc.free(old_tokens);
    const new_tokens = try lineTokens(alloc, new_text);
    defer alloc.free(new_tokens);
    const runs = try diffLineTokens(alloc, old_tokens, new_tokens);
    defer alloc.free(runs);

    // Change list with per-change line slices; the trailing sentinel mirrors
    // jsdiff's pushed empty change that flushes the final hunk.
    var list: std.ArrayList(ChangeLines) = .empty;
    defer list.deinit(alloc);
    var old_pos: usize = 0;
    var new_pos: usize = 0;
    for (runs) |run| {
        const line_slice: []const []const u16 = if (run.removed) blk: {
            const slice = old_tokens[old_pos .. old_pos + run.count];
            old_pos += run.count;
            break :blk slice;
        } else blk: {
            const slice = new_tokens[new_pos .. new_pos + run.count];
            new_pos += run.count;
            if (!run.added) old_pos += run.count;
            break :blk slice;
        };
        try list.append(alloc, .{ .added = run.added, .removed = run.removed, .lines = line_slice });
    }
    try list.append(alloc, .{ .added = false, .removed = false, .lines = &.{} });

    var hunks: std.ArrayList(RawHunk) = .empty;
    defer {
        for (hunks.items) |*h| h.lines.deinit(alloc);
        hunks.deinit(alloc);
    }
    var old_range_start: usize = 0;
    var new_range_start: usize = 0;
    var cur_range: std.ArrayList(std.ArrayList(u16)) = .empty;
    defer cur_range.deinit(alloc);
    var old_line: usize = 1;
    var new_line: usize = 1;
    for (list.items, 0..) |current, i| {
        if (current.added or current.removed) {
            // Open a hunk seeded with trailing context from the previous
            // common run.
            if (old_range_start == 0) {
                old_range_start = old_line;
                new_range_start = new_line;
                if (i > 0 and ctx > 0) {
                    const prev_lines = list.items[i - 1].lines;
                    const take = @min(prev_lines.len, ctx);
                    for (prev_lines[prev_lines.len - take ..]) |line| {
                        try cur_range.append(alloc, try prefixedLine(alloc, ' ', line));
                    }
                    old_range_start -= cur_range.items.len;
                    new_range_start -= cur_range.items.len;
                }
            }
            const marker: u8 = if (current.added) '+' else '-';
            for (current.lines) |line| {
                try cur_range.append(alloc, try prefixedLine(alloc, marker, line));
            }
            if (current.added) {
                new_line += current.lines.len;
            } else {
                old_line += current.lines.len;
            }
        } else {
            if (old_range_start != 0) {
                if (current.lines.len <= ctx * 2 and i + 2 < list.items.len) {
                    // Common run small enough to join adjacent hunks.
                    for (current.lines) |line| {
                        try cur_range.append(alloc, try prefixedLine(alloc, ' ', line));
                    }
                } else {
                    // Close the hunk with leading context.
                    const context_size = @min(current.lines.len, ctx);
                    for (current.lines[0..context_size]) |line| {
                        try cur_range.append(alloc, try prefixedLine(alloc, ' ', line));
                    }
                    try hunks.append(alloc, .{
                        .old_start = old_range_start,
                        .old_lines = old_line - old_range_start + context_size,
                        .new_start = new_range_start,
                        .new_lines = new_line - new_range_start + context_size,
                        .lines = cur_range,
                    });
                    cur_range = .empty;
                    old_range_start = 0;
                    new_range_start = 0;
                }
            }
            old_line += current.lines.len;
            new_line += current.lines.len;
        }
    }

    // Strip trailing newlines and add "no newline at EOF" markers.
    for (hunks.items) |*hunk| {
        var i: usize = 0;
        while (i < hunk.lines.items.len) : (i += 1) {
            const line = &hunk.lines.items[i];
            if (line.items.len > 0 and line.items[line.items.len - 1] == LF) {
                _ = line.pop();
            } else {
                var marker: std.ArrayList(u16) = .empty;
                try marker.appendSlice(alloc, noNewlineMarker());
                try hunk.lines.insert(alloc, i + 1, marker);
                i += 1;
            }
        }
    }

    const out = try alloc.alloc(Hunk, hunks.items.len);
    for (hunks.items, 0..) |*raw, i| {
        out[i] = .{
            .old_start = @intCast(raw.old_start),
            .old_lines = @intCast(raw.old_lines),
            .new_start = @intCast(raw.new_start),
            .new_lines = @intCast(raw.new_lines),
            .lines = raw.lines,
        };
        // Ownership of the line buffers moved into `out`; neutralize the raw
        // copies so the deferred cleanup below does not double-free them.
        raw.lines = .empty;
    }
    return out;
}

// ═══════════════════════════════════════════════════════════════════════════
// Word diff (port of jsdiff word.ts, default options)
// ═══════════════════════════════════════════════════════════════════════════

/// jsdiff's `extendedWordChars` class: Latin-script word characters. Takes a
/// code point so astral input classifies like a JS regex with the `u` flag —
/// never a word character (every member is BMP).
fn isWordChar(cp: u32) bool {
    return switch (cp) {
        0x30...0x39, // 0-9
        0x41...0x5a, // A-Z
        0x5f, // _
        0x61...0x7a, // a-z
        0xad,
        0xc0...0xd6,
        0xd8...0xf6,
        0xf8...0x2c6,
        0x2c8...0x2d7,
        0x2de...0x2ff,
        0x1e00...0x1eff,
        => true,
        else => false,
    };
}

/// JavaScript's `\s` / `String.prototype.trim` whitespace set (`WhiteSpace` +
/// `LineTerminator` productions). Every member is a single UTF-16 code unit,
/// so unit-level scans here match jsdiff's code-unit-level scans exactly.
fn isJsWhitespace(cp: u32) bool {
    return switch (cp) {
        0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x20, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        else => false,
    };
}

fn isWsUnit(unit: u16) bool {
    return isJsWhitespace(unit);
}

fn trimLeadingWs(s: []const u16) []const u16 {
    var start: usize = 0;
    while (start < s.len and isWsUnit(s[start])) start += 1;
    return s[start..];
}

fn trimTrailingWs(s: []const u16) []const u16 {
    var end = s.len;
    while (end > 0 and isWsUnit(s[end - 1])) end -= 1;
    return s[0..end];
}

fn leadingWs(s: []const u16) []const u16 {
    return s[0 .. s.len - trimLeadingWs(s).len];
}

fn trailingWs(s: []const u16) []const u16 {
    return s[trimTrailingWs(s).len..];
}

fn jsTrim(s: []const u16) []const u16 {
    return trimTrailingWs(trimLeadingWs(s));
}

/// Decode the code point at `pos`: pairs surrogates, passes unpaired
/// surrogates through as their own code points — JS regex scanning under the
/// `u` flag.
fn codePointAt(text: []const u16, pos: usize) struct { cp: u32, len: usize } {
    const unit = text[pos];
    if (unit >= 0xd800 and unit <= 0xdbff and pos + 1 < text.len) {
        const low = text[pos + 1];
        if (low >= 0xdc00 and low <= 0xdfff) {
            return .{ .cp = 0x10000 + ((@as(u32, unit & 0x3ff) << 10) | @as(u32, low & 0x3ff)), .len = 2 };
        }
    }
    return .{ .cp = unit, .len = 1 };
}

/// Raw regex-equivalent scan: word runs, whitespace runs, or single other
/// code points (jsdiff `tokenizeIncludingWhitespace` with the `u` flag).
/// Returns slices into `text`; caller frees the slice array.
fn wordParts(alloc: Allocator, text: []const u16) ![][]const u16 {
    var parts: std.ArrayList([]const u16) = .empty;
    var pos: usize = 0;
    while (pos < text.len) {
        const start = pos;
        const first = codePointAt(text, pos);
        const class: u8 = if (isWordChar(first.cp)) 1 else if (isJsWhitespace(first.cp)) 2 else 0;
        var end = start + first.len;
        pos = end;
        if (class != 0) {
            while (pos < text.len) {
                const next = codePointAt(text, pos);
                const same = if (class == 1) isWordChar(next.cp) else isJsWhitespace(next.cp);
                if (!same) break;
                end = pos + next.len;
                pos = end;
            }
        }
        try parts.append(alloc, text[start..end]);
    }
    return parts.toOwnedSlice(alloc);
}

/// jsdiff `WordDiff.tokenize`: stitch whitespace runs onto adjacent word or
/// punctuation parts, duplicating interior whitespace into both neighbors.
/// Tokens live in a single flat buffer (offsets tracked separately, because
/// the buffer reallocates while tokens are being stitched); caller frees
/// `buf` and `tokens`.
fn wordTokens(alloc: Allocator, text: []const u16) !struct { buf: []u16, tokens: [][]const u16 } {
    const parts = try wordParts(alloc, text);
    defer alloc.free(parts);
    var buf: std.ArrayList(u16) = .empty;
    defer buf.deinit(alloc);
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(alloc);
    var ends: std.ArrayList(usize) = .empty;
    defer ends.deinit(alloc);
    var prev_part: ?[]const u16 = null;
    for (parts) |part| {
        const part_is_ws = part.len > 0 and isWsUnit(part[0]);
        if (part_is_ws) {
            if (prev_part == null) {
                try starts.append(alloc, buf.items.len);
                try buf.appendSlice(alloc, part);
                try ends.append(alloc, buf.items.len);
            } else {
                try buf.appendSlice(alloc, part);
                ends.items[ends.items.len - 1] = buf.items.len;
            }
        } else if (prev_part) |prev| {
            if (prev.len > 0 and isWsUnit(prev[0])) {
                const last_is_prev = ends.items.len > 0 and
                    std.mem.eql(u16, buf.items[starts.items[starts.items.len - 1]..ends.items[ends.items.len - 1]], prev);
                if (last_is_prev) {
                    try buf.appendSlice(alloc, part);
                    ends.items[ends.items.len - 1] = buf.items.len;
                } else {
                    try starts.append(alloc, buf.items.len);
                    try buf.appendSlice(alloc, prev);
                    try buf.appendSlice(alloc, part);
                    try ends.append(alloc, buf.items.len);
                }
            } else {
                try starts.append(alloc, buf.items.len);
                try buf.appendSlice(alloc, part);
                try ends.append(alloc, buf.items.len);
            }
        } else {
            try starts.append(alloc, buf.items.len);
            try buf.appendSlice(alloc, part);
            try ends.append(alloc, buf.items.len);
        }
        prev_part = part;
    }
    const owned_buf = try buf.toOwnedSlice(alloc);
    const tokens = try alloc.alloc([]const u16, starts.items.len);
    for (starts.items, ends.items, 0..) |s, e, i| {
        tokens[i] = owned_buf[s..e];
    }
    return .{ .buf = owned_buf, .tokens = tokens };
}

/// jsdiff `WordDiff.join`: concatenate, stripping leading whitespace from
/// every token after the first.
fn wordJoin(alloc: Allocator, tokens: []const []const u16) ![]u16 {
    var out: std.ArrayList(u16) = .empty;
    for (tokens, 0..) |token, i| {
        if (i == 0) {
            try out.appendSlice(alloc, token);
        } else {
            try out.appendSlice(alloc, trimLeadingWs(token));
        }
    }
    return out.toOwnedSlice(alloc);
}

fn longestCommonPrefix(a: []const u16, b: []const u16) []const u16 {
    var len: usize = 0;
    while (len < a.len and len < b.len and a[len] == b[len]) len += 1;
    return a[0..len];
}

fn longestCommonSuffix(a: []const u16, b: []const u16) []const u16 {
    var len: usize = 0;
    while (len < a.len and len < b.len and a[a.len - 1 - len] == b[b.len - 1 - len]) len += 1;
    return a[a.len - len ..];
}

/// Owned copies: `s` minus its (expected) `prefix` / `suffix`.
fn removePrefix(alloc: Allocator, s: []const u16, prefix: []const u16) ![]u16 {
    std.debug.assert(prefix.len <= s.len and std.mem.eql(u16, s[0..prefix.len], prefix));
    return alloc.dupe(u16, s[prefix.len..]);
}

fn removeSuffix(alloc: Allocator, s: []const u16, suffix: []const u16) ![]u16 {
    std.debug.assert(suffix.len <= s.len and std.mem.eql(u16, s[s.len - suffix.len ..], suffix));
    return alloc.dupe(u16, s[0 .. s.len - suffix.len]);
}

/// Owned: `s` with `old_prefix`/`old_suffix` (expected present) replaced.
fn replacePrefix(alloc: Allocator, s: []const u16, old_prefix: []const u16, new_prefix: []const u16) ![]u16 {
    std.debug.assert(old_prefix.len <= s.len and std.mem.eql(u16, s[0..old_prefix.len], old_prefix));
    const rest = s[old_prefix.len..];
    const out = try alloc.alloc(u16, new_prefix.len + rest.len);
    @memcpy(out[0..new_prefix.len], new_prefix);
    @memcpy(out[new_prefix.len..], rest);
    return out;
}

fn replaceSuffix(alloc: Allocator, s: []const u16, old_suffix: []const u16, new_suffix: []const u16) ![]u16 {
    std.debug.assert(old_suffix.len <= s.len and std.mem.eql(u16, s[s.len - old_suffix.len ..], old_suffix));
    const rest = s[0 .. s.len - old_suffix.len];
    const out = try alloc.alloc(u16, rest.len + new_suffix.len);
    @memcpy(out[0..rest.len], rest);
    @memcpy(out[rest.len..], new_suffix);
    return out;
}

/// jsdiff `maximumOverlap`: the longest prefix of `b` that is also a suffix
/// of `a`, via the KMP failure function over code units.
fn maximumOverlap(alloc: Allocator, a: []const u16, b: []const u16) ![]const u16 {
    const start_a = a.len -| b.len;
    const end_b = @min(b.len, a.len);
    if (end_b == 0) return b[0..0];
    const map = try alloc.alloc(usize, end_b);
    defer alloc.free(map);
    // Standard KMP failure function (jsdiff's `prefix`): map[j] = length of
    // the longest proper prefix of b[0..=j] that is also a suffix.
    map[0] = 0;
    var k: usize = 0;
    for (1..end_b) |j| {
        while (k > 0 and b[j] != b[k]) k = map[k - 1];
        if (b[j] == b[k]) k += 1;
        map[j] = k;
    }
    // Scan `a`'s tail (same length as the pattern window) with the failure
    // function; the final k is the overlap length. `k == end_b` means the
    // whole window matched — the JS original reads `charAt(end_b)` as the
    // empty string (never equal to a real code unit), so any further probe
    // at that index must behave as a mismatch, never an out-of-bounds read.
    k = 0;
    for (a[start_a..]) |unit| {
        while (k > 0 and (k >= end_b or unit != b[k])) k = map[k - 1];
        if (k < end_b and unit == b[k]) k += 1;
    }
    return b[0..k];
}

/// Replace `changes[idx].value` with an owned `new` slice, freeing the old.
fn setValue(changes: []Change, idx: usize, new: []u16) void {
    changes[idx].deinit();
    changes[idx].value = new;
}

/// jsdiff `dedupeWhitespaceInChangeObjects` (no segmenter): trim whitespace
/// that the tokenizer duplicated across a keep/delete/insert boundary.
///
/// All ws slices are copied to owned buffers before any value is replaced:
/// jsdiff reads them from the ORIGINAL values (`to_vec`), and the in-place
/// replacements below free the old values, which would dangle the slices.
fn dedupeWhitespace(alloc: Allocator, changes: []Change, start_keep: ?usize, deletion: ?usize, insertion: ?usize, end_keep: ?usize) !void {
    if (deletion) |del| {
        if (insertion) |ins| {
            // (Some(del), Some(ins))
            const old_ws_prefix = try alloc.dupe(u16, leadingWs(changes[del].value));
            defer alloc.free(old_ws_prefix);
            const old_ws_suffix = try alloc.dupe(u16, trailingWs(changes[del].value));
            defer alloc.free(old_ws_suffix);
            const new_ws_prefix = try alloc.dupe(u16, leadingWs(changes[ins].value));
            defer alloc.free(new_ws_prefix);
            const new_ws_suffix = try alloc.dupe(u16, trailingWs(changes[ins].value));
            defer alloc.free(new_ws_suffix);
            if (start_keep) |start| {
                const common_ws_prefix = longestCommonPrefix(old_ws_prefix, new_ws_prefix);
                setValue(changes, start, try replaceSuffix(alloc, changes[start].value, new_ws_prefix, common_ws_prefix));
                setValue(changes, del, try removePrefix(alloc, changes[del].value, common_ws_prefix));
                setValue(changes, ins, try removePrefix(alloc, changes[ins].value, common_ws_prefix));
            }
            if (end_keep) |end| {
                const common_ws_suffix = longestCommonSuffix(old_ws_suffix, new_ws_suffix);
                setValue(changes, end, try replacePrefix(alloc, changes[end].value, new_ws_suffix, common_ws_suffix));
                setValue(changes, del, try removeSuffix(alloc, changes[del].value, common_ws_suffix));
                setValue(changes, ins, try removeSuffix(alloc, changes[ins].value, common_ws_suffix));
            }
        } else {
            // (Some(del), None)
            if (start_keep) |start| {
                if (end_keep) |end| {
                    const new_ws_full = try alloc.dupe(u16, leadingWs(changes[end].value));
                    defer alloc.free(new_ws_full);
                    const del_ws_start = try alloc.dupe(u16, leadingWs(changes[del].value));
                    defer alloc.free(del_ws_start);
                    const del_ws_end = try alloc.dupe(u16, trailingWs(changes[del].value));
                    defer alloc.free(del_ws_end);
                    const new_ws_start = longestCommonPrefix(new_ws_full, del_ws_start);
                    setValue(changes, del, try removePrefix(alloc, changes[del].value, new_ws_start));
                    const new_ws_end = longestCommonSuffix(new_ws_full[new_ws_start.len..], del_ws_end);
                    setValue(changes, del, try removeSuffix(alloc, changes[del].value, new_ws_end));
                    setValue(changes, end, try replacePrefix(alloc, changes[end].value, new_ws_full, new_ws_end));
                    const start_ws = new_ws_full[0 .. new_ws_full.len - new_ws_end.len];
                    setValue(changes, start, try replaceSuffix(alloc, changes[start].value, new_ws_full, start_ws));
                } else {
                    const start_keep_ws_suffix = trailingWs(changes[start].value);
                    const deletion_ws_prefix = leadingWs(changes[del].value);
                    const overlap = try maximumOverlap(alloc, start_keep_ws_suffix, deletion_ws_prefix);
                    setValue(changes, del, try removePrefix(alloc, changes[del].value, overlap));
                }
            } else if (end_keep) |end| {
                const end_keep_ws_prefix = leadingWs(changes[end].value);
                const deletion_ws_suffix = trailingWs(changes[del].value);
                const overlap = try maximumOverlap(alloc, deletion_ws_suffix, end_keep_ws_prefix);
                setValue(changes, del, try removeSuffix(alloc, changes[del].value, overlap));
            }
        }
    } else {
        // (None, Some(ins)) — deletion absent, insertion may be present
        if (insertion) |ins| {
            if (start_keep != null) {
                const ws_len = leadingWs(changes[ins].value).len;
                setValue(changes, ins, try alloc.dupe(u16, changes[ins].value[ws_len..]));
            }
            if (end_keep) |end| {
                const ws_len = leadingWs(changes[end].value).len;
                setValue(changes, end, try alloc.dupe(u16, changes[end].value[ws_len..]));
            }
        }
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// N-API exports
// ═══════════════════════════════════════════════════════════════════════════

pub fn diffLines(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return diffLinesInner(env, info) catch return napi.nullValue();
}

fn diffLinesInner(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 2);
    const old_text = try napi.getStringUtf16(env, argv[0], c_alloc);
    defer c_alloc.free(old_text);
    const new_text = try napi.getStringUtf16(env, argv[1], c_alloc);
    defer c_alloc.free(new_text);
    var changes = try diffLinesImpl(c_alloc, old_text, new_text);
    defer {
        for (changes.items) |*ch| ch.deinit();
        changes.deinit(c_alloc);
    }
    return changesToNapi(env, changes.items);
}

pub fn diffLineRuns(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return diffLineRunsInner(env, info) catch return napi.nullValue();
}

fn diffLineRunsInner(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 2);
    const old_text = try napi.getStringUtf16(env, argv[0], c_alloc);
    defer c_alloc.free(old_text);
    const new_text = try napi.getStringUtf16(env, argv[1], c_alloc);
    defer c_alloc.free(new_text);
    const runs = try diffLineRunsImpl(c_alloc, old_text, new_text);
    defer c_alloc.free(runs);
    var arr: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_array_with_length(env, runs.len, &arr));
    for (runs, 0..) |run, i| {
        var obj: napi.napi_value = undefined;
        try napi.check(env, napi.napi_create_object(env, &obj));
        try napi.setProp(env, obj, "count", try napi.createUint32(env, @intCast(run.count)));
        try napi.setProp(env, obj, "added", try napi.createBoolean(env, run.added));
        try napi.setProp(env, obj, "removed", try napi.createBoolean(env, run.removed));
        try napi.check(env, napi.napi_set_element(env, arr, @intCast(i), obj));
    }
    return arr;
}

pub fn structuredPatchHunks(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return structuredPatchHunksInner(env, info) catch return napi.nullValue();
}

fn structuredPatchHunksInner(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    var argc: usize = 3;
    var argv: [3]napi.napi_value = undefined;
    try napi.check(env, napi.napi_get_cb_info(env, info, &argc, &argv, null, null));
    if (argc < 2 or argv[0] == null or argv[1] == null) {
        _ = napi.napi_throw_type_error(env, null, "too few arguments");
        return error.Thrown;
    }
    const old_text = try napi.getStringUtf16(env, argv[0].?, c_alloc);
    defer c_alloc.free(old_text);
    const new_text = try napi.getStringUtf16(env, argv[1].?, c_alloc);
    defer c_alloc.free(new_text);
    var context: ?u32 = null;
    if (argc >= 3 and argv[2] != null) {
        var vt: napi.napi_valuetype = undefined;
        try napi.check(env, napi.napi_typeof(env, argv[2].?, &vt));
        if (vt == .number) context = try napi.getU32(env, argv[2].?);
    }
    const hunks = try structuredPatchHunksImpl(c_alloc, old_text, new_text, context);
    defer {
        for (hunks) |*h| h.lines.deinit(c_alloc);
        c_alloc.free(hunks);
    }
    var arr: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_array_with_length(env, hunks.len, &arr));
    for (hunks, 0..) |hunk, i| {
        var obj: napi.napi_value = undefined;
        try napi.check(env, napi.napi_create_object(env, &obj));
        try napi.setProp(env, obj, "oldStart", try napi.createUint32(env, hunk.old_start));
        try napi.setProp(env, obj, "oldLines", try napi.createUint32(env, hunk.old_lines));
        try napi.setProp(env, obj, "newStart", try napi.createUint32(env, hunk.new_start));
        try napi.setProp(env, obj, "newLines", try napi.createUint32(env, hunk.new_lines));
        var lines_arr: napi.napi_value = undefined;
        try napi.check(env, napi.napi_create_array_with_length(env, hunk.lines.items.len, &lines_arr));
        for (hunk.lines.items, 0..) |line, j| {
            try napi.check(env, napi.napi_set_element(env, lines_arr, @intCast(j), try napi.createStringUtf16(env, line.items)));
        }
        try napi.setProp(env, obj, "lines", lines_arr);
        try napi.check(env, napi.napi_set_element(env, arr, @intCast(i), obj));
    }
    return arr;
}

pub fn diffWords(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return diffWordsInner(env, info) catch return napi.nullValue();
}

fn diffWordsInner(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 2);
    const old_text = try napi.getStringUtf16(env, argv[0], c_alloc);
    defer c_alloc.free(old_text);
    const new_text = try napi.getStringUtf16(env, argv[1], c_alloc);
    defer c_alloc.free(new_text);
    var changes = try diffWordsImpl(c_alloc, old_text, new_text);
    defer {
        for (changes.items) |*ch| ch.deinit();
        changes.deinit(c_alloc);
    }
    return changesToNapi(env, changes.items);
}

fn changesToNapi(env: napi.napi_env, changes: []const Change) !napi.napi_value {
    var arr: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_array_with_length(env, changes.len, &arr));
    for (changes, 0..) |ch, i| {
        var obj: napi.napi_value = undefined;
        try napi.check(env, napi.napi_create_object(env, &obj));
        try napi.setProp(env, obj, "value", try napi.createStringUtf16(env, ch.value));
        try napi.setProp(env, obj, "count", try napi.createUint32(env, ch.count));
        try napi.setProp(env, obj, "added", try napi.createBoolean(env, ch.added));
        try napi.setProp(env, obj, "removed", try napi.createBoolean(env, ch.removed));
        try napi.check(env, napi.napi_set_element(env, arr, @intCast(i), obj));
    }
    return arr;
}

/// Word diff with jsdiff `diffWords(oldText, newText)` semantics (default
/// options).
///
/// Tokens carry surrounding whitespace, equality ignores it, and the
/// post-pass dedupes whitespace across change boundaries.
fn diffWordsImpl(alloc: Allocator, old_text: []const u16, new_text: []const u16) !std.ArrayList(Change) {
    const old_tok = try wordTokens(alloc, old_text);
    defer {
        alloc.free(old_tok.buf);
        alloc.free(old_tok.tokens);
    }
    const new_tok = try wordTokens(alloc, new_text);
    defer {
        alloc.free(new_tok.buf);
        alloc.free(new_tok.tokens);
    }
    // Equality is whitespace-insensitive: intern by trimmed text.
    const old_keys = try alloc.alloc([]const u16, old_tok.tokens.len);
    defer alloc.free(old_keys);
    for (old_tok.tokens, 0..) |token, i| old_keys[i] = jsTrim(token);
    const new_keys = try alloc.alloc([]const u16, new_tok.tokens.len);
    defer alloc.free(new_keys);
    for (new_tok.tokens, 0..) |token, i| new_keys[i] = jsTrim(token);

    const interned = try internExact(alloc, old_keys, new_keys);
    defer {
        alloc.free(interned.old_ids);
        alloc.free(interned.new_ids);
    }
    const runs = try myersDiff(alloc, interned.old_ids, interned.new_ids);
    defer alloc.free(runs);
    var changes = try buildChanges(alloc, runs, old_tok.tokens, new_tok.tokens, wordJoin);
    errdefer {
        for (changes.items) |*ch| ch.deinit();
        changes.deinit(alloc);
    }
    try wordPostProcess(alloc, changes.items);
    return changes;
}

/// jsdiff `WordDiff.postProcess` under default options.
fn wordPostProcess(alloc: Allocator, changes: []Change) !void {
    var last_keep: ?usize = null;
    var insertion: ?usize = null;
    var deletion: ?usize = null;
    for (0..changes.len) |i| {
        const ch = changes[i];
        if (ch.added) {
            insertion = i;
        } else if (ch.removed) {
            deletion = i;
        } else {
            if (insertion != null or deletion != null) {
                try dedupeWhitespace(alloc, changes, last_keep, deletion, insertion, i);
            }
            last_keep = i;
            insertion = null;
            deletion = null;
        }
    }
    if (insertion != null or deletion != null) {
        try dedupeWhitespace(alloc, changes, last_keep, deletion, insertion, null);
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════════

const testing = std.testing;

const LineResult = struct { value: []u16, added: bool, removed: bool };

fn u16s(text: []const u8) []u16 {
    return std.unicode.utf8ToUtf16LeAlloc(testing.allocator, text) catch unreachable;
}

fn lines(old: []const u8, new: []const u8) []LineResult {
    const old_t = u16s(old);
    defer testing.allocator.free(old_t);
    const new_t = u16s(new);
    defer testing.allocator.free(new_t);
    var changes = diffLinesImpl(testing.allocator, old_t, new_t) catch unreachable;
    const out = testing.allocator.alloc(LineResult, changes.items.len) catch unreachable;
    for (changes.items, 0..) |ch, i| {
        // Move ownership of the values out of the list (the list itself is
        // freed below; values are freed by the caller).
        out[i] = .{ .value = ch.value, .added = ch.added, .removed = ch.removed };
    }
    changes.deinit(testing.allocator);
    return out;
}

/// Assert `value` equals the UTF-16 encoding of `text` (no leaks).
fn expectU16(value: []const u16, text: []const u8) !void {
    const t = u16s(text);
    defer testing.allocator.free(t);
    try testing.expectEqualSlices(u16, t, value);
}

test "line diff replaces middle line" {
    const out = lines("a\nb\nc\n", "a\nx\nc\n");
    defer {
        for (out) |o| testing.allocator.free(o.value);
        testing.allocator.free(out);
    }
    try testing.expectEqual(@as(usize, 4), out.len);
    try expectU16(out[0].value, "a\n");
    try expectU16(out[1].value, "b\n");
    try testing.expect(!out[1].added and out[1].removed);
    try expectU16(out[2].value, "x\n");
    try testing.expect(out[2].added and !out[2].removed);
    try expectU16(out[3].value, "c\n");
}

test "line diff treats missing trailing newline as distinct" {
    const out = lines("a\nb", "a\nb\n");
    defer {
        for (out) |o| testing.allocator.free(o.value);
        testing.allocator.free(out);
    }
    try testing.expectEqual(@as(usize, 3), out.len);
    try expectU16(out[0].value, "a\n");
    try expectU16(out[1].value, "b");
    try testing.expect(out[1].removed);
    try expectU16(out[2].value, "b\n");
    try testing.expect(out[2].added);
}

test "structured patch marks missing eof newline" {
    const old_t = u16s("a\nb");
    defer testing.allocator.free(old_t);
    const new_t = u16s("a\nc");
    defer testing.allocator.free(new_t);
    const hunks = try structuredPatchHunksImpl(testing.allocator, old_t, new_t, 3);
    defer {
        for (hunks) |*h| {
            for (h.lines.items) |*line| line.deinit(testing.allocator);
            h.lines.deinit(testing.allocator);
        }
        testing.allocator.free(hunks);
    }
    try testing.expectEqual(@as(usize, 1), hunks.len);
    try testing.expectEqual(@as(usize, 5), hunks[0].lines.items.len);
    try expectU16(hunks[0].lines.items[0].items, " a");
    try expectU16(hunks[0].lines.items[1].items, "-b");
    try expectU16(hunks[0].lines.items[2].items, "\\ No newline at end of file");
    try expectU16(hunks[0].lines.items[3].items, "+c");
    try expectU16(hunks[0].lines.items[4].items, "\\ No newline at end of file");
}

test "word diff dedupes boundary whitespace" {
    // jsdiff's documented example 2: K:'foo ' D:'bar' I:'qux' K:' baz'.
    const old_t = u16s("foo bar baz");
    defer testing.allocator.free(old_t);
    const new_t = u16s("foo qux baz");
    defer testing.allocator.free(new_t);
    var changes = try diffWordsImpl(testing.allocator, old_t, new_t);
    defer {
        for (changes.items) |*ch| ch.deinit();
        changes.deinit(testing.allocator);
    }
    try testing.expectEqual(@as(usize, 4), changes.items.len);
    try expectU16(changes.items[0].value, "foo ");
    try testing.expect(!changes.items[0].added and !changes.items[0].removed);
    try expectU16(changes.items[1].value, "bar");
    try testing.expect(changes.items[1].removed);
    try expectU16(changes.items[2].value, "qux");
    try testing.expect(changes.items[2].added);
    try expectU16(changes.items[3].value, " baz");
}

test "line runs preserve empty lines" {
    const old_t = u16s("a\n\nb");
    defer testing.allocator.free(old_t);
    const new_t = u16s("a\n\nc");
    defer testing.allocator.free(new_t);
    const runs = try diffLineRunsImpl(testing.allocator, old_t, new_t);
    defer testing.allocator.free(runs);
    try testing.expectEqual(@as(usize, 3), runs.len);
    try testing.expectEqual(@as(usize, 2), runs[0].count);
    try testing.expect(!runs[0].added and !runs[0].removed);
    try testing.expectEqual(@as(usize, 1), runs[1].count);
    try testing.expect(runs[1].removed);
    try testing.expectEqual(@as(usize, 1), runs[2].count);
    try testing.expect(runs[2].added);
}

test "unpaired surrogates diff as distinct content" {
    const old: []const u16 = &.{ 0x61, 0xd800, LF };
    const new: []const u16 = &.{ 0x61, 0xd801, LF };
    var changes = try diffLinesImpl(testing.allocator, old, new);
    defer {
        for (changes.items) |*ch| ch.deinit();
        changes.deinit(testing.allocator);
    }
    try testing.expectEqual(@as(usize, 2), changes.items.len);
    try testing.expectEqualSlices(u16, old, changes.items[0].value);
    try testing.expect(changes.items[0].removed);
    try testing.expectEqualSlices(u16, new, changes.items[1].value);
    try testing.expect(changes.items[1].added);
}

test "line runs cover every token on repeated-line corpora" {
    // Regression: heavily repeated tokens used to make myersDiff's shared
    // component chains diverge from their path positions, returning runs
    // that covered only a handful of tokens. Minimal failing corpus found
    // by brute force: [a,a,a,b,""] vs [b,a,b,a,""].
    const old_text = "a\na\na\nb\n";
    const new_text = "b\na\nb\na\n";
    const old_t = u16s(old_text);
    defer testing.allocator.free(old_t);
    const new_t = u16s(new_text);
    defer testing.allocator.free(new_t);
    const runs = try diffLineRunsImpl(testing.allocator, old_t, new_t);
    defer testing.allocator.free(runs);
    var old_count: usize = 1; // split("\n") semantics: n terminators => n+1 tokens
    for (old_t) |unit| {
        if (unit == LF) old_count += 1;
    }
    var new_count: usize = 1;
    for (new_t) |unit| {
        if (unit == LF) new_count += 1;
    }
    var sum_old: usize = 0;
    var sum_new: usize = 0;
    for (runs) |run| {
        if (run.removed) {
            sum_old += run.count;
        } else if (run.added) {
            sum_new += run.count;
        } else {
            sum_old += run.count;
            sum_new += run.count;
        }
    }
    try testing.expectEqual(old_count, sum_old);
    try testing.expectEqual(new_count, sum_new);
    try testing.expect(runs.len > 2);
}

test "word scan keeps lone surrogate before astral pair separate" {
    // "\u{D800}🚀" is a lone high surrogate directly followed by a valid
    // pair; the `u`-flag scan must yield two "other" tokens, so replacing
    // only the rocket leaves the lone surrogate as common content.
    const old: []const u16 = &.{ 0xd800, 0xd83d, 0xde80 }; // "\u{D800}🚀"
    const new: []const u16 = &.{ 0xd800, 0x78 }; // "\u{D800}x"
    var changes = try diffWordsImpl(testing.allocator, old, new);
    defer {
        for (changes.items) |*ch| ch.deinit();
        changes.deinit(testing.allocator);
    }
    try testing.expectEqual(@as(usize, 3), changes.items.len);
    try testing.expectEqualSlices(u16, &.{0xd800}, changes.items[0].value);
    try testing.expect(!changes.items[0].added and !changes.items[0].removed);
    try testing.expectEqualSlices(u16, &.{ 0xd83d, 0xde80 }, changes.items[1].value);
    try testing.expect(changes.items[1].removed);
    try testing.expectEqualSlices(u16, &.{0x78}, changes.items[2].value);
    try testing.expect(changes.items[2].added);
}
