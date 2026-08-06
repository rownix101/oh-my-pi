//! Cross-validation against golden vectors generated from the reference
//! tiktoken-rs crate (see /home/rownix/Projects/tiktoken-rs,
//! examples/golden.rs and examples/regex_golden.rs).
//!
//! tests/golden.txt        — full BPE output per tokenizer (ordinary/special
//!                           tokens, last_piece_token_len, split_by_token)
//! tests/regex_golden.txt  — regex-level pre-tokenization pieces per pattern

const std = @import("std");
const tik = @import("lib.zig");
const regex_mod = @import("regex.zig");

const golden_txt = @embedFile("golden.txt");
const regex_golden_txt = @embedFile("regex_golden.txt");

const Gpt2Pattern = "'(?:[sdmt]|ll|ve|re)| ?\\p{L}++| ?\\p{N}++| ?[^\\s\\p{L}\\p{N}]++|\\s++$|\\s+(?!\\S)|\\s";
const Cl100kPattern = "'(?i:[sdmt]|ll|ve|re)|[^\\r\\n\\p{L}\\p{N}]?+\\p{L}++|\\p{N}{1,3}+| ?[^\\s\\p{L}\\p{N}]++[\\r\\n]*+|\\s++$|\\s*[\\r\\n]|\\s+(?!\\S)|\\s";
const O200kPattern = "[^\\r\\n\\p{L}\\p{N}]?[\\p{Lu}\\p{Lt}\\p{Lm}\\p{Lo}\\p{M}]*[\\p{Ll}\\p{Lm}\\p{Lo}\\p{M}]+(?i:'s|'t|'re|'ve|'m|'ll|'d)?|[^\\r\\n\\p{L}\\p{N}]?[\\p{Lu}\\p{Lt}\\p{Lm}\\p{Lo}\\p{M}]+[\\p{Ll}\\p{Lm}\\p{Lo}\\p{M}]*(?i:'s|'t|'re|'ve|'m|'ll|'d)?|\\p{N}{1,3}| ?[^\\s\\p{L}\\p{N}]+[\\r\\n/]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+";

const TokenizerDef = struct {
    name: []const u8,
    build: *const fn (std.mem.Allocator) anyerror!tik.CoreBPE,
};

const tokenizers = [_]TokenizerDef{
    .{ .name = "r50k", .build = tik.r50kBase },
    .{ .name = "p50k", .build = tik.p50kBase },
    .{ .name = "p50k_edit", .build = tik.p50kEdit },
    .{ .name = "cl100k", .build = tik.cl100kBase },
    .{ .name = "o200k", .build = tik.o200kBase },
    .{ .name = "o200k_harmony", .build = tik.o200kHarmony },
};

fn findTokenizer(name: []const u8) ?TokenizerDef {
    for (tokenizers) |t| {
        if (std.mem.eql(u8, t.name, name)) return t;
    }
    return null;
}

const Record = struct {
    text_b64: []const u8 = "",
    text: []u8 = &.{},
    text_alloc: bool = false,
    ordinary: []const u8 = "",
    special: []const u8 = "",
    last_len: usize = 0,
    splits: []const u8 = "",
    complete: bool = false,
};

fn recordFree(a: std.mem.Allocator, r: *Record) void {
    if (r.text_alloc) a.free(r.text);
    r.* = .{};
}

fn finalizeRecord(a: std.mem.Allocator, bpe: *tik.CoreBPE, r: *Record) !void {
    if (!r.complete) return;

    // --- encodeOrdinary ---
    var toks = try bpe.encodeOrdinary(a, r.text);
    defer toks.deinit(a);
    const got_ord = try csvRanks(a, toks.items);
    defer a.free(got_ord);
    try std.testing.expectEqualStrings(r.ordinary, got_ord);

    // --- encodeWithSpecialTokens ---
    var stoks = try bpe.encodeWithSpecialTokens(a, r.text);
    defer stoks.deinit(a);
    const got_special = try csvRanks(a, stoks.items);
    defer a.free(got_special);
    try std.testing.expectEqualStrings(r.special, got_special);

    // --- last_len via encode(all specials) ---
    var allowed = try bpe.specialTokens(a);
    defer tik.freeSpecialSet(a, &allowed);
    var er = try bpe.encode(a, r.text, &allowed);
    defer er.tokens.deinit(a);
    try std.testing.expectEqual(r.last_len, er.last_piece_token_len);
    const got_len = try csvRanks(a, er.tokens.items);
    defer a.free(got_len);
    try std.testing.expectEqualStrings(r.special, got_len);

    // --- splits (split_by_token, use_special_tokens=false) ---
    var sp = try bpe.splitByToken(a, r.text, false);
    defer {
        for (sp.items) |s| a.free(s);
        sp.deinit(a);
    }
    var hexes: std.ArrayList(u8) = .empty;
    defer hexes.deinit(a);
    for (sp.items, 0..) |s, i| {
        if (i > 0) try hexes.append(a, ',');
        const h = try hexAlloc(a, s);
        defer a.free(h);
        try hexes.appendSlice(a, h);
    }
    try std.testing.expectEqualStrings(r.splits, hexes.items);
}

fn csvRanks(allocator: std.mem.Allocator, ranks: []const tik.Rank) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);
    for (ranks, 0..) |r, i| {
        if (i > 0) try list.append(allocator, ',');
        const s = try std.fmt.allocPrint(allocator, "{d}", .{r});
        defer allocator.free(s);
        try list.appendSlice(allocator, s);
    }
    return list.toOwnedSlice(allocator);
}

fn hexAlloc(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, bytes.len * 2);
    const chars = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = chars[b >> 4];
        out[i * 2 + 1] = chars[b & 0xf];
    }
    return out;
}

fn base64Decode(allocator: std.mem.Allocator, b64: []const u8) ![]u8 {
    const len = try std.base64.standard.Decoder.calcSizeForSlice(b64);
    const buf = try allocator.alloc(u8, len);
    try std.base64.standard.Decoder.decode(buf, b64);
    return buf;
}

test "golden: full BPE output matches tiktoken-rs" {
    const a = std.testing.allocator;

    var lines = std.mem.splitScalar(u8, golden_txt, '\n');
    var bpe_state: ?tik.CoreBPE = null;
    var bpe_name: ?[]const u8 = null;
    var rec: Record = .{};

    const flush = struct {
        fn go(alloc: std.mem.Allocator, bpe_opt: *?tik.CoreBPE, rec_p: *Record) !void {
            if (bpe_opt.*) |*bpe| try finalizeRecord(alloc, bpe, rec_p);
            recordFree(alloc, rec_p);
        }
    }.go;

    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, "\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "# tok ")) {
            try flush(a, &bpe_state, &rec);
            const name = line["# tok ".len..];
            // Consecutive records often reuse the same tokenizer; only rebuild
            // when the name changes (each build parses a 1-4 MB rank file).
            if (bpe_name != null and std.mem.eql(u8, bpe_name.?, name)) continue;
            bpe_name = name;
            if (findTokenizer(name)) |def| {
                if (bpe_state) |*old| old.deinit();
                bpe_state = try def.build(a);
            } else {
                bpe_state = null;
            }
        } else if (std.mem.startsWith(u8, line, "# text ")) {
            try flush(a, &bpe_state, &rec);
            rec.text_b64 = line["# text ".len..];
            rec.text = try base64Decode(a, rec.text_b64);
            rec.text_alloc = true;
        } else if (std.mem.startsWith(u8, line, "# decode")) {
            // following lines are decode spot-checks
        } else if (std.mem.startsWith(u8, line, "single15339 ")) {
            if (bpe_state) |*bpe| {
                const expected = try base64Decode(a, line["single15339 ".len..]);
                defer a.free(expected);
                const tok = [_]tik.Rank{15339};
                const got = try bpe.decodeBytes(a, &tok);
                defer a.free(got);
                try std.testing.expectEqualStrings(expected, got);
            }
        } else if (std.mem.startsWith(u8, line, "roundtrip ")) {
            if (bpe_state) |*bpe| {
                const expected = try base64Decode(a, line["roundtrip ".len..]);
                defer a.free(expected);
                var toks = try bpe.encodeWithSpecialTokens(a, "hello world");
                defer toks.deinit(a);
                const got = try bpe.decodeBytes(a, toks.items);
                defer a.free(got);
                try std.testing.expectEqualStrings(expected, got);
            }
        } else if (std.mem.startsWith(u8, line, "token0 ")) {
            if (bpe_state) |*bpe| {
                const expected = try base64Decode(a, line["token0 ".len..]);
                defer a.free(expected);
                const tok = [_]tik.Rank{0};
                const got = try bpe.decodeBytes(a, &tok);
                defer a.free(got);
                try std.testing.expectEqualStrings(expected, got);
            }
        } else if (std.mem.startsWith(u8, line, "ordinary ")) {
            rec.ordinary = line["ordinary ".len..];
        } else if (std.mem.startsWith(u8, line, "special ")) {
            rec.special = line["special ".len..];
        } else if (std.mem.startsWith(u8, line, "last_len ")) {
            rec.last_len = try std.fmt.parseInt(usize, line["last_len ".len..], 10);
        } else if (std.mem.startsWith(u8, line, "splits ")) {
            rec.splits = line["splits ".len..];
            rec.complete = true;
        }
    }
    try flush(a, &bpe_state, &rec);
    if (bpe_state) |*bpe| bpe.deinit();
}

const PatternDef = struct { name: []const u8, pattern: []const u8 };
const patterns = [_]PatternDef{
    .{ .name = "gpt2", .pattern = Gpt2Pattern },
    .{ .name = "cl100k", .pattern = Cl100kPattern },
    .{ .name = "o200k", .pattern = O200kPattern },
};

fn checkPieces(allocator: std.mem.Allocator, re: *const regex_mod.Regex, text: []const u8, expected_csv: []const u8) !void {
    var cursor: usize = 0;
    var pieces: std.ArrayList([]const u8) = .empty;
    defer {
        for (pieces.items) |p| allocator.free(p);
        pieces.deinit(allocator);
    }
    while (cursor <= text.len) {
        const m = re.findFrom(text, cursor) orelse break;
        if (m.end == m.start) {
            const seq_len = if (m.start < text.len)
                (std.unicode.utf8ByteSequenceLength(text[m.start]) catch 1)
            else
                1;
            cursor = m.start + seq_len;
            continue;
        }
        const piece = try allocator.dupe(u8, text[m.start..m.end]);
        try pieces.append(allocator, piece);
        cursor = m.end;
    }

    var hexes: std.ArrayList(u8) = .empty;
    defer hexes.deinit(allocator);
    for (pieces.items, 0..) |p, i| {
        if (i > 0) try hexes.append(allocator, ',');
        const h = try hexAlloc(allocator, p);
        defer allocator.free(h);
        try hexes.appendSlice(allocator, h);
    }
    try std.testing.expectEqualStrings(expected_csv, hexes.items);
}

test "regex golden: pre-tokenization pieces match fancy-regex" {
    const a = std.testing.allocator;

    var lines = std.mem.splitScalar(u8, regex_golden_txt, '\n');
    var re_state: ?regex_mod.Regex = null;
    var re_name: ?[]const u8 = null;
    var text_buf: []u8 = &.{};
    var text_alloc = false;
    var expected_csv: []const u8 = "";

    const flush = struct {
        fn go(alloc: std.mem.Allocator, re_opt: *?regex_mod.Regex, text_p: *[]u8, text_alloc_p: *bool, exp: *[]const u8) !void {
            if (re_opt.* != null and text_alloc_p.*) try checkPieces(alloc, &re_opt.*.?, text_p.*, exp.*);
            if (text_alloc_p.*) alloc.free(text_p.*);
            text_alloc_p.* = false;
        }
    }.go;

    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, "\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "# pat ")) {
            try flush(a, &re_state, &text_buf, &text_alloc, &expected_csv);
            const name = line["# pat ".len..];
            if (re_name != null and std.mem.eql(u8, re_name.?, name)) continue;
            re_name = name;
            var found: ?PatternDef = null;
            for (patterns) |p| {
                if (std.mem.eql(u8, p.name, name)) {
                    found = p;
                    break;
                }
            }
            if (re_state) |*r| r.deinit();
            re_state = try regex_mod.Regex.init(a, found.?.pattern);
            expected_csv = "";
        } else if (std.mem.startsWith(u8, line, "# text ")) {
            try flush(a, &re_state, &text_buf, &text_alloc, &expected_csv);
            text_buf = try base64Decode(a, line["# text ".len..]);
            text_alloc = true;
            expected_csv = "";
        } else if (std.mem.startsWith(u8, line, "pieces ")) {
            expected_csv = line["pieces ".len..];
            try flush(a, &re_state, &text_buf, &text_alloc, &expected_csv);
        }
    }
    try flush(a, &re_state, &text_buf, &text_alloc, &expected_csv);
    if (re_state) |*r| r.deinit();
}
