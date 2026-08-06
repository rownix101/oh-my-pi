//! tiktoken-cli: encode/decode smoke-test binary.
//!
//! Usage: tiktoken-cli <tokenizer> <text...>
//!   tokenizer in { r50k, p50k, p50k_edit, cl100k, o200k, o200k_harmony }
//!
//! Prints the token ids from `encodeWithSpecialTokens`, the token count, and
//! the round-trip decoded bytes.

const std = @import("std");
const tik = @import("lib.zig");

const TokenizerName = struct { name: []const u8, build: *const fn (std.mem.Allocator) anyerror!tik.CoreBPE };

const tokenizers = [_]TokenizerName{
    .{ .name = "r50k", .build = &tik.r50kBase },
    .{ .name = "p50k", .build = &tik.p50kBase },
    .{ .name = "p50k_edit", .build = &tik.p50kEdit },
    .{ .name = "cl100k", .build = &tik.cl100kBase },
    .{ .name = "o200k", .build = &tik.o200kBase },
    .{ .name = "o200k_harmony", .build = &tik.o200kHarmony },
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var args_iter = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer args_iter.deinit();
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(gpa);
    while (args_iter.next()) |a| try args.append(gpa, a);

    const io = init.io;
    const put = struct {
        fn go(alloc: std.mem.Allocator, i: std.Io, s: []const u8) !void {
            const out = try std.fmt.allocPrint(alloc, "{s}", .{s});
            defer alloc.free(out);
            try std.Io.File.writeStreamingAll(std.Io.File.stdout(), i, out);
        }
    }.go;

    if (args.items.len < 3) {
        try put(gpa, io,"usage: tiktoken-cli <tokenizer> <text...>\n");
        try put(gpa, io,"tokenizers: r50k, p50k, p50k_edit, cl100k, o200k, o200k_harmony\n");
        return;
    }

    const tok_name = args.items[1];
    var selected: ?TokenizerName = null;
    for (tokenizers) |t| {
        if (std.mem.eql(u8, t.name, tok_name)) {
            selected = t;
            break;
        }
    }
    const t = selected orelse {
        try put(gpa, io,"unknown tokenizer: ");
        try put(gpa, io,tok_name);
        try put(gpa, io,"\n");
        return;
    };

    // Join remaining args into one text.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (args.items[2..], 0..) |a, i| {
        if (i > 0) try text.append(gpa, ' ');
        try text.appendSlice(gpa, a);
    }

    var bpe = try t.build(gpa);
    defer bpe.deinit();
    var tokens = try bpe.encodeWithSpecialTokens(gpa, text.items);
    defer tokens.deinit(gpa);

    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    try line.appendSlice(gpa, "tokens: [");
    for (tokens.items, 0..) |tok, i| {
        if (i > 0) try line.appendSlice(gpa, ", ");
        const num = try std.fmt.allocPrint(gpa, "{d}", .{tok});
        defer gpa.free(num);
        try line.appendSlice(gpa, num);
    }
    try line.appendSlice(gpa, "]\ncount: ");
    const cnt = try std.fmt.allocPrint(gpa, "{d}\n", .{tokens.items.len});
    defer gpa.free(cnt);
    try line.appendSlice(gpa, cnt);
    try std.Io.File.writeStreamingAll(std.Io.File.stdout(), io, line.items);

    const decoded = try bpe.decodeBytes(gpa, tokens.items);
    defer gpa.free(decoded);
    var dline: std.ArrayList(u8) = .empty;
    defer dline.deinit(gpa);
    try dline.appendSlice(gpa, "decoded: ");
    try dline.appendSlice(gpa, decoded);
    try dline.appendSlice(gpa, "\n");
    try std.Io.File.writeStreamingAll(std.Io.File.stdout(), io, dline.items);
}
