//! Loads the tiktoken BPE rank assets and builds the six public tokenizers.
//!
//! Each `.tiktoken` asset line is `<base64 of token bytes> <rank u32>`.
//! Ownership contract: every key inserted into an encoder / special-token map
//! is an independently allocated, owned slice. `CoreBPE.init` takes ownership
//! of both maps (and their keys); on error it is responsible for cleaning them
//! up. Any helper that builds a map frees its own keys on the error path.

const std = @import("std");
const core_bpe = @import("core_bpe.zig");
const pretok = @import("pretok.zig");

pub const ENDOFTEXT = "<|endoftext|>";
pub const FIM_PREFIX = "<|fim_prefix|>";
pub const FIM_MIDDLE = "<|fim_middle|>";
pub const FIM_SUFFIX = "<|fim_suffix|>";
pub const ENDOFPROMPT = "<|endofprompt|>";

/// GPT-3 / code / edit models (r50k_base, p50k_base, p50k_edit).
const GPT2_PAT = pretok.GPT2_PAT;

/// ChatGPT / gpt-4 / ada-002 models (cl100k_base).
const CL100K_PAT = pretok.CL100K_PAT;

/// GPT-5 / GPT-4.1 / GPT-4o / o-series models (o200k_base, o200k_harmony).
pub const O200K_BASE_PAT_STR = pretok.O200K_PAT;

const SpecialTokenDef = struct { key: []const u8, rank: core_bpe.Rank };

const r50k_special = [_]SpecialTokenDef{
    .{ .key = ENDOFTEXT, .rank = 50256 },
};

const p50k_special = [_]SpecialTokenDef{
    .{ .key = ENDOFTEXT, .rank = 50256 },
};

const p50k_edit_special = [_]SpecialTokenDef{
    .{ .key = ENDOFTEXT, .rank = 50256 },
    .{ .key = FIM_PREFIX, .rank = 50281 },
    .{ .key = FIM_MIDDLE, .rank = 50282 },
    .{ .key = FIM_SUFFIX, .rank = 50283 },
};

const cl100k_special = [_]SpecialTokenDef{
    .{ .key = ENDOFTEXT, .rank = 100257 },
    .{ .key = FIM_PREFIX, .rank = 100258 },
    .{ .key = FIM_MIDDLE, .rank = 100259 },
    .{ .key = FIM_SUFFIX, .rank = 100260 },
    .{ .key = ENDOFPROMPT, .rank = 100276 },
};

const o200k_special = [_]SpecialTokenDef{
    .{ .key = ENDOFTEXT, .rank = 199999 },
    .{ .key = ENDOFPROMPT, .rank = 200018 },
};

pub fn r50kBase(allocator: std.mem.Allocator) anyerror!core_bpe.CoreBPE {
    return loadAsset(allocator, "r50k_base.tiktoken", GPT2_PAT, try buildSpecialMap(allocator, &r50k_special));
}

pub fn p50kBase(allocator: std.mem.Allocator) anyerror!core_bpe.CoreBPE {
    return loadAsset(allocator, "p50k_base.tiktoken", GPT2_PAT, try buildSpecialMap(allocator, &p50k_special));
}

pub fn p50kEdit(allocator: std.mem.Allocator) anyerror!core_bpe.CoreBPE {
    return loadAsset(allocator, "p50k_base.tiktoken", GPT2_PAT, try buildSpecialMap(allocator, &p50k_edit_special));
}

pub fn cl100kBase(allocator: std.mem.Allocator) anyerror!core_bpe.CoreBPE {
    return loadAsset(allocator, "cl100k_base.tiktoken", CL100K_PAT, try buildSpecialMap(allocator, &cl100k_special));
}

pub fn o200kBase(allocator: std.mem.Allocator) anyerror!core_bpe.CoreBPE {
    return loadAsset(allocator, "o200k_base.tiktoken", O200K_BASE_PAT_STR, try buildSpecialMap(allocator, &o200k_special));
}

pub fn o200kHarmony(allocator: std.mem.Allocator) anyerror!core_bpe.CoreBPE {
    return loadAsset(allocator, "o200k_base.tiktoken", O200K_BASE_PAT_STR, try harmonySpecialTokens(allocator));
}

const ParsedLine = struct {
    token: []u8,
    rank: core_bpe.Rank,
};

/// Parse one `<base64> <rank>` line of a `.tiktoken` file.
/// The returned `token` is an owned allocation; the caller frees it (or
/// transfers ownership by inserting it into a map).
fn parseTiktokenLine(allocator: std.mem.Allocator, line: []const u8) anyerror!ParsedLine {
    const space = std.mem.indexOfScalar(u8, line, ' ') orelse return error.InvalidAsset;
    const b64 = line[0..space];
    const rank_str = line[space + 1 ..];
    if (rank_str.len == 0) return error.InvalidAsset;

    const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return error.InvalidAsset;
    const decoded = try allocator.alloc(u8, decoded_len);
    errdefer allocator.free(decoded);
    std.base64.standard.Decoder.decode(decoded, b64) catch return error.InvalidAsset;
    const rank = std.fmt.parseInt(core_bpe.Rank, rank_str, 10) catch return error.InvalidAsset;
    return .{ .token = decoded, .rank = rank };
}

/// Free every owned key held by `map`, then release the map's internal storage.
fn freeAllKeys(map: *std.StringHashMap(core_bpe.Rank), allocator: std.mem.Allocator) void {
    var it = map.keyIterator();
    while (it.next()) |key_ptr| {
        allocator.free(key_ptr.*);
    }
    map.deinit();
}

/// Decode a `.tiktoken` asset into an encoder map. Keys are owned dupes of the
/// decoded token bytes.
fn buildEncoder(allocator: std.mem.Allocator, comptime asset: []const u8) !std.StringHashMap(core_bpe.Rank) {
    var encoder = std.StringHashMap(core_bpe.Rank).init(allocator);
    errdefer freeAllKeys(&encoder, allocator);
    const contents = @embedFile("assets/" ++ asset);
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue; // trailing newline produces an empty final split
        const parsed = try parseTiktokenLine(allocator, line);
        encoder.put(parsed.token, parsed.rank) catch |err| {
            allocator.free(parsed.token);
            return err;
        };
    }
    return encoder;
}

/// Build a special-token map from a comptime list of `(key, rank)` pairs.
/// Keys are owned dupes.
fn buildSpecialMap(allocator: std.mem.Allocator, comptime defs: []const SpecialTokenDef) !std.StringHashMap(core_bpe.Rank) {
    var map = std.StringHashMap(core_bpe.Rank).init(allocator);
    errdefer freeAllKeys(&map, allocator);
    for (defs) |def| {
        const owned = try allocator.dupe(u8, def.key);
        map.put(owned, def.rank) catch |err| {
            allocator.free(owned);
            return err;
        };
    }
    return map;
}

/// The full o200k_harmony special-token map: 15 explicit tokens plus
/// `<|reserved_{i}|>` for every i in 200013..=201087 (1075 entries), giving
/// 1090 total. Keys are owned.
pub fn harmonySpecialTokens(allocator: std.mem.Allocator) !std.StringHashMap(core_bpe.Rank) {
    var map = std.StringHashMap(core_bpe.Rank).init(allocator);
    errdefer freeAllKeys(&map, allocator);

    const explicit = [_]SpecialTokenDef{
        .{ .key = "<|startoftext|>", .rank = 199998 },
        .{ .key = ENDOFTEXT, .rank = 199999 },
        .{ .key = "<|reserved_200000|>", .rank = 200000 },
        .{ .key = "<|reserved_200001|>", .rank = 200001 },
        .{ .key = "<|return|>", .rank = 200002 },
        .{ .key = "<|constrain|>", .rank = 200003 },
        .{ .key = "<|reserved_200004|>", .rank = 200004 },
        .{ .key = "<|channel|>", .rank = 200005 },
        .{ .key = "<|start|>", .rank = 200006 },
        .{ .key = "<|end|>", .rank = 200007 },
        .{ .key = "<|message|>", .rank = 200008 },
        .{ .key = "<|reserved_200009|>", .rank = 200009 },
        .{ .key = "<|reserved_200010|>", .rank = 200010 },
        .{ .key = "<|reserved_200011|>", .rank = 200011 },
        .{ .key = "<|call|>", .rank = 200012 },
    };
    for (explicit) |def| {
        const owned = try allocator.dupe(u8, def.key);
        map.put(owned, def.rank) catch |err| {
            allocator.free(owned);
            return err;
        };
    }

    var i: u32 = 200013;
    while (i <= 201087) : (i += 1) {
        const key = try std.fmt.allocPrint(allocator, "<|reserved_{d}|>", .{i});
        map.put(key, i) catch |err| {
            allocator.free(key);
            return err;
        };
    }
    return map;
}

/// Decode `asset`, pair it with the given pattern and special-token map, and
/// hand ownership of both maps to `CoreBPE.init`.
fn loadAsset(
    allocator: std.mem.Allocator,
    comptime asset: []const u8,
    pattern: []const u8,
    special_map: std.StringHashMap(core_bpe.Rank),
) anyerror!core_bpe.CoreBPE {
    // `special_map` arrives by value (ownership transfer). Parameters are
    // immutable, so copy it into a mutable local before we can free it or hand
    // it off. The copy aliases the same map storage, which is fine: the original
    // parameter is never used again.
    var owned_special = special_map;
    const encoder = buildEncoder(allocator, asset) catch |err| {
        freeAllKeys(&owned_special, allocator);
        return err;
    };
    // Ownership of both maps transfers to CoreBPE here. If init errors, the
    // CoreBPE contract guarantees it cleans up both maps itself.
    return core_bpe.CoreBPE.init(allocator, encoder, owned_special, pattern);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "parseTiktokenLine decodes known lines" {
    const a = std.testing.allocator;

    {
        const p = try parseTiktokenLine(a, "IQ== 0");
        defer a.free(p.token);
        try std.testing.expectEqualSlices(u8, "!", p.token);
        try std.testing.expectEqual(@as(core_bpe.Rank, 0), p.rank);
    }
    {
        const p = try parseTiktokenLine(a, "Ig== 1");
        defer a.free(p.token);
        try std.testing.expectEqualSlices(u8, "\"", p.token);
        try std.testing.expectEqual(@as(core_bpe.Rank, 1), p.rank);
    }
    {
        // A real line from r50k_base.tiktoken (leading space is part of the token).
        const p = try parseTiktokenLine(a, "IGdhemVk 50255");
        defer a.free(p.token);
        try std.testing.expectEqualSlices(u8, " gazed", p.token);
        try std.testing.expectEqual(@as(core_bpe.Rank, 50255), p.rank);
    }
    {
        const p = try parseTiktokenLine(a, "IGluZm9ybWFudHM= 50254");
        defer a.free(p.token);
        try std.testing.expectEqualSlices(u8, " informants", p.token);
        try std.testing.expectEqual(@as(core_bpe.Rank, 50254), p.rank);
    }
}

test "parseTiktokenLine rejects malformed lines" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidAsset, parseTiktokenLine(a, "IQ==")); // no space
    try std.testing.expectError(error.InvalidAsset, parseTiktokenLine(a, "IQ== ")); // empty rank
    try std.testing.expectError(error.InvalidAsset, parseTiktokenLine(a, "!!! 0")); // bad base64
    try std.testing.expectError(error.InvalidAsset, parseTiktokenLine(a, "IQ== notanumber")); // bad rank
}

test "special token maps have the right members" {
    const a = std.testing.allocator;

    {
        var m = try buildSpecialMap(a, &r50k_special);
        defer freeAllKeys(&m, a);
        try std.testing.expectEqual(@as(usize, 1), m.count());
        try std.testing.expectEqual(@as(core_bpe.Rank, 50256), m.get(ENDOFTEXT).?);
    }
    {
        var m = try buildSpecialMap(a, &p50k_edit_special);
        defer freeAllKeys(&m, a);
        try std.testing.expectEqual(@as(usize, 4), m.count());
        try std.testing.expectEqual(@as(core_bpe.Rank, 50281), m.get(FIM_PREFIX).?);
        try std.testing.expectEqual(@as(core_bpe.Rank, 50283), m.get(FIM_SUFFIX).?);
    }
    {
        var m = try buildSpecialMap(a, &cl100k_special);
        defer freeAllKeys(&m, a);
        try std.testing.expectEqual(@as(usize, 5), m.count());
        try std.testing.expectEqual(@as(core_bpe.Rank, 100257), m.get(ENDOFTEXT).?);
        try std.testing.expectEqual(@as(core_bpe.Rank, 100258), m.get(FIM_PREFIX).?);
        try std.testing.expectEqual(@as(core_bpe.Rank, 100260), m.get(FIM_SUFFIX).?);
        try std.testing.expectEqual(@as(core_bpe.Rank, 100276), m.get(ENDOFPROMPT).?);
    }
    {
        var m = try buildSpecialMap(a, &o200k_special);
        defer freeAllKeys(&m, a);
        try std.testing.expectEqual(@as(usize, 2), m.count());
        try std.testing.expectEqual(@as(core_bpe.Rank, 199999), m.get(ENDOFTEXT).?);
        try std.testing.expectEqual(@as(core_bpe.Rank, 200018), m.get(ENDOFPROMPT).?);
    }
}

test "o200k_harmony special tokens: 1090 entries with correct spot values" {
    const a = std.testing.allocator;
    var m = try harmonySpecialTokens(a);
    defer freeAllKeys(&m, a);

    try std.testing.expectEqual(@as(usize, 1090), m.count());
    try std.testing.expectEqual(@as(core_bpe.Rank, 199998), m.get("<|startoftext|>").?);
    try std.testing.expectEqual(@as(core_bpe.Rank, 199999), m.get(ENDOFTEXT).?);
    try std.testing.expectEqual(@as(core_bpe.Rank, 200000), m.get("<|reserved_200000|>").?);
    try std.testing.expectEqual(@as(core_bpe.Rank, 200002), m.get("<|return|>").?);
    try std.testing.expectEqual(@as(core_bpe.Rank, 200005), m.get("<|channel|>").?);
    try std.testing.expectEqual(@as(core_bpe.Rank, 200012), m.get("<|call|>").?);
    try std.testing.expectEqual(@as(core_bpe.Rank, 200013), m.get("<|reserved_200013|>").?);
    try std.testing.expectEqual(@as(core_bpe.Rank, 201087), m.get("<|reserved_201087|>").?);
}

test "asset entry counts match the reference files" {
    const a = std.testing.allocator;
    inline for (.{
        .{ "r50k_base.tiktoken", 50256 },
        .{ "p50k_base.tiktoken", 50280 },
        .{ "cl100k_base.tiktoken", 100256 },
        .{ "o200k_base.tiktoken", 199998 },
    }) |case| {
        var enc = try buildEncoder(a, case[0]);
        defer freeAllKeys(&enc, a);
        try std.testing.expectEqual(case[1], enc.count());
    }
}

test "asset spot values" {
    const a = std.testing.allocator;
    var r50k = try buildEncoder(a, "r50k_base.tiktoken");
    defer freeAllKeys(&r50k, a);
    try std.testing.expectEqual(@as(core_bpe.Rank, 0), r50k.get("!").?);
    try std.testing.expectEqual(@as(core_bpe.Rank, 1), r50k.get("\"").?);
    try std.testing.expectEqual(@as(core_bpe.Rank, 2), r50k.get("#").?);
    try std.testing.expectEqual(@as(core_bpe.Rank, 50254), r50k.get(" informants").?);
    try std.testing.expectEqual(@as(core_bpe.Rank, 50255), r50k.get(" gazed").?);

    var o200k = try buildEncoder(a, "o200k_base.tiktoken");
    defer freeAllKeys(&o200k, a);
    try std.testing.expectEqual(@as(core_bpe.Rank, 199997), o200k.get(" cocos").?);
}

test "public tokenizer constructors run end to end" {
    // Smoke test. The current core_bpe.zig stub drops the maps inside
    // CoreBPE.init, so we use page_allocator (no leak detection) and just check
    // the constructors succeed. When core_bpe.zig is complete, these return
    // live CoreBPE values; the maps are then owned by those values.
    const a = std.heap.page_allocator;
    _ = try r50kBase(a);
    _ = try p50kBase(a);
    _ = try p50kEdit(a);
    _ = try cl100kBase(a);
    _ = try o200kBase(a);
    _ = try o200kHarmony(a);
}
