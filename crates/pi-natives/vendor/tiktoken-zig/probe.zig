const std = @import("std");
const tik = @import("src/lib.zig");

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const a = gpa.allocator();

    const names = [_][]const u8{ "r50k", "p50k", "p50k_edit", "cl100k", "o200k", "o200k_harmony" };
    const builds = [_]*const fn (std.mem.Allocator) anyerror!tik.CoreBPE{
        &tik.r50kBase, &tik.p50kBase, &tik.p50kEdit, &tik.cl100kBase, &tik.o200kBase, &tik.o200kHarmony,
    };

    for (names, builds) |n, b| {
        std.debug.print("[{s}] building...\n", .{n});
        var bpe = try b(a);
        std.debug.print("[{s}] built. encodeOrdinary...\n", .{n});
        var t1 = try bpe.encodeOrdinary(a, "hello world");
        std.debug.print("[{s}] ordinary: {any}\n", .{ n, t1.items });
        t1.deinit(a);
        std.debug.print("[{s}] encodeWithSpecialTokens...\n", .{n});
        var t2 = try bpe.encodeWithSpecialTokens(a, "hello world");
        std.debug.print("[{s}] special: {any}\n", .{ n, t2.items });
        t2.deinit(a);
        std.debug.print("[{s}] splitByToken...\n", .{n});
        var sp = try bpe.splitByToken(a, "hello world", false);
        defer {
            for (sp.items) |s| a.free(s);
            sp.deinit(a);
        }
        std.debug.print("[{s}] splits: {d} pieces\n", .{ n, sp.items.len });
        bpe.deinit();
        std.debug.print("[{s}] OK\n", .{n});
    }
}
