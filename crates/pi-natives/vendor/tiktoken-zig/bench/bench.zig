//! Throughput benchmark for tiktoken-zig.
//!
//! Usage:  tiktoken-bench [tokenizer...] [--iters N] [--merge]
//!
//! Default mode measures end-to-end `encodeOrdinary` (regex
//! pre-tokenization + BPE merge) and `decodeBytes` throughput against
//! the embedded public-domain corpus (`bench/corpus.txt`), repeated to
//! ~4 MiB per iteration.
//!
//! With `--merge`, measures the raw `bytePairEncode` merge path only
//! (no regex): the corpus is split into whitespace-delimited pieces and
//! each piece is encoded directly. This isolates the BPE merge loop,
//! which is what the hot table / SIMD min-scan target.
//!
//! With `--batch`, splits the corpus into many short texts and encodes
//! them via `encodeOrdinaryBatch` (sequential) and
//! `encodeOrdinaryBatchParallel`, reporting the parallel speedup.
//!
//! Output: MB/s per tokenizer, plus tokens/sec for encode.

const std = @import("std");
const tik = @import("tiktoken_zig");

const corpus = @embedFile("corpus.txt");

const Target = struct { name: []const u8, build: *const fn (std.mem.Allocator) anyerror!tik.CoreBPE };

const targets = [_]Target{
    .{ .name = "r50k", .build = &tik.r50kBase },
    .{ .name = "p50k", .build = &tik.p50kBase },
    .{ .name = "p50k_edit", .build = &tik.p50kEdit },
    .{ .name = "cl100k", .build = &tik.cl100kBase },
    .{ .name = "o200k", .build = &tik.o200kBase },
    .{ .name = "o200k_harmony", .build = &tik.o200kHarmony },
};

const MB: f64 = 1024 * 1024;

// Zig 0.16's std.time no longer has a Timer; monotonic clock via libc
// is two lines and plenty for multi-millisecond measurements.
const Timespec = extern struct { sec: i64, nsec: i64 };
const CLOCK_MONOTONIC: c_int = 1;
extern "c" fn clock_gettime(clk_id: c_int, tp: *Timespec) c_int;

fn nanosNow() u64 {
    var ts: Timespec = .{ .sec = 0, .nsec = 0 };
    _ = clock_gettime(CLOCK_MONOTONIC, &ts);
    return @intCast(ts.sec * std.time.ns_per_s + ts.nsec);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var args_iter = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer args_iter.deinit();

    var iters: usize = 8;
    var merge_only = false;
    var batch_mode = false;
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    var is_first = true;
    while (args_iter.next()) |a| {
        if (is_first) {
            is_first = false; // argv[0] = program name
            continue;
        }
        if (std.mem.startsWith(u8, a, "--iters=")) {
            iters = try std.fmt.parseInt(usize, a["--iters=".len..], 10);
        } else if (std.mem.eql(u8, a, "--merge")) {
            merge_only = true;
        } else if (std.mem.eql(u8, a, "--batch")) {
            batch_mode = true;
        } else {
            try names.append(gpa, a);
        }
    }

    // Build the workload text: repeat the corpus until >= 4 MiB.
    const reps: usize = @intFromFloat(@ceil(4 * MB / @as(f64, @floatFromInt(corpus.len))));
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.ensureTotalCapacity(gpa, corpus.len * reps);
    var r: usize = 0;
    while (r < reps) : (r += 1) text.appendSliceAssumeCapacity(corpus);
    const input_bytes: f64 = @floatFromInt(text.items.len);

    const io = init.io;
    const print = struct {
        fn go(alloc: std.mem.Allocator, i: std.Io, s: []const u8) !void {
            _ = alloc;
            try std.Io.File.writeStreamingAll(std.Io.File.stdout(), i, s);
        }
    }.go;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    const header = try std.fmt.allocPrint(gpa, "corpus: {d} bytes x {d} = {d} bytes, iters={d}\n", .{ corpus.len, reps, @as(u64, @intFromFloat(input_bytes)), iters });
    defer gpa.free(header);
    try line.appendSlice(gpa, header);
    try print(gpa, io, line.items);

    const stdout = std.Io.File.stdout();
    const selected = if (names.items.len == 0) blk: {
        break :blk targets[0..];
    } else blk2: {
        var sel: std.ArrayList(Target) = .empty;
        defer sel.deinit(gpa);
        for (names.items) |n| {
            for (targets) |t| {
                if (std.mem.eql(u8, t.name, n)) try sel.append(gpa, t);
            }
        }
        break :blk2 try sel.toOwnedSlice(gpa);
    };
    defer if (selected.ptr != &targets) gpa.free(selected);

    for (selected) |t| {
        var bpe = try t.build(gpa);
        defer bpe.deinit();

        if (batch_mode) {
            // Split the corpus into ~sentence-sized texts and encode the
            // batch sequentially vs in parallel.
            var texts: std.ArrayList([]const u8) = .empty;
            defer texts.deinit(gpa);
            var line_start: usize = 0;
            for (text.items, 0..) |c, i| {
                if (c == '\n' and i > line_start + 10) {
                    try texts.append(gpa, text.items[line_start..i]);
                    line_start = i + 1;
                }
            }
            if (line_start < text.items.len) try texts.append(gpa, text.items[line_start..]);
            const batch_bytes: f64 = @floatFromInt(text.items.len);

            const warm = try bpe.encodeOrdinaryBatch(gpa, texts.items);
            defer {
                for (warm) |*l| l.deinit(gpa);
                gpa.free(warm);
            }

            // Sequential.
            const s0 = nanosNow();
            var total_seq: usize = 0;
            var it: usize = 0;
            while (it < iters) : (it += 1) {
                const enc = try bpe.encodeOrdinaryBatch(std.heap.smp_allocator, texts.items);
                defer std.heap.smp_allocator.free(enc);
                for (enc) |*l| {
                    total_seq += l.items.len;
                    l.deinit(std.heap.smp_allocator);
                }
            }
            const seq_secs = @as(f64, @floatFromInt(nanosNow() - s0)) / std.time.ns_per_s;
            const seq_mbps = batch_bytes * @as(f64, @floatFromInt(iters)) / (MB * seq_secs);

            // Parallel.
            const p0 = nanosNow();
            var total_par: usize = 0;
            it = 0;
            while (it < iters) : (it += 1) {
                const enc = try bpe.encodeOrdinaryBatchParallel(std.heap.smp_allocator, texts.items, null);
                defer std.heap.smp_allocator.free(enc);
                for (enc) |*l| {
                    total_par += l.items.len;
                    l.deinit(std.heap.smp_allocator);
                }
            }
            const par_secs = @as(f64, @floatFromInt(nanosNow() - p0)) / std.time.ns_per_s;
            const par_mbps = batch_bytes * @as(f64, @floatFromInt(iters)) / (MB * par_secs);

            const line2 = try std.fmt.allocPrint(gpa, "{s:>12}  batch {d:>6.0} texts  seq {d:>6.1} MB/s  par {d:>6.1} MB/s  x{d:.1}\n", .{ t.name, texts.items.len, seq_mbps, par_mbps, par_mbps / seq_mbps });
            try print(gpa, io, line2);
            gpa.free(line2);
            continue;
        }

        if (merge_only) {
            // Merge-only: split the corpus into whitespace-delimited
            // pieces (typical pretok chunks), then time raw
            // bytePairEncode over every piece.
            var pieces: std.ArrayList([]const u8) = .empty;
            defer pieces.deinit(gpa);
            var w = std.mem.tokenizeAny(u8, text.items, " \t\n\r");
            while (w.next()) |p| try pieces.append(gpa, p);
            const piece_bytes: f64 = @floatFromInt(text.items.len);

            var warm = try tik.bytePairEncode(gpa, &bpe.encoder, text.items[0..@min(text.items.len, 1024)]);
            defer warm.deinit(gpa);

            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const t0 = nanosNow();
            var total_tokens: usize = 0;
            var it: usize = 0;
            while (it < iters) : (it += 1) {
                _ = arena.reset(.retain_capacity);
                const a2 = arena.allocator();
                for (pieces.items) |p| {
                    var toks = try tik.bytePairEncode(a2, &bpe.encoder, p);
                    total_tokens += toks.items.len;
                    toks.deinit(a2);
                }
            }
            const secs = @as(f64, @floatFromInt(nanosNow() - t0)) / std.time.ns_per_s;
            const mbps = piece_bytes * @as(f64, @floatFromInt(iters)) / (MB * secs);
            const tps = @as(f64, @floatFromInt(total_tokens)) / secs;
            const line2 = try std.fmt.allocPrint(gpa, "{s:>12}  merge {d:>7.1} MB/s  {d:>10.0} tok/s\n", .{ t.name, mbps, tps });
            try print(gpa, io, line2);
            gpa.free(line2);
            continue;
        }

        // Warm up (build regex cache, pages, etc.).
        var warm = try bpe.encodeOrdinary(gpa, text.items);
        defer warm.deinit(gpa);

        const t0 = nanosNow();
        var total_tokens: usize = 0;
        var enc_arena = std.heap.ArenaAllocator.init(gpa);
        defer enc_arena.deinit();
        var i: usize = 0;
        while (i < iters) : (i += 1) {
            _ = enc_arena.reset(.retain_capacity);
            var toks = try bpe.encodeOrdinary(enc_arena.allocator(), text.items);
            total_tokens += toks.items.len;
            toks.deinit(enc_arena.allocator());
        }
        const enc_secs = @as(f64, @floatFromInt(nanosNow() - t0)) / std.time.ns_per_s;
        const enc_mbps = input_bytes * @as(f64, @floatFromInt(iters)) / (MB * enc_secs);
        const tps = @as(f64, @floatFromInt(total_tokens)) / enc_secs;

        // decodeBytes throughput.
        var dec_arena = std.heap.ArenaAllocator.init(gpa);
        defer dec_arena.deinit();
        const dt0 = nanosNow();
        var roundtrip: usize = 0;
        i = 0;
        while (i < iters) : (i += 1) {
            _ = dec_arena.reset(.retain_capacity);
            const da = dec_arena.allocator();
            var toks = try bpe.encodeOrdinary(da, text.items);
            const out = try bpe.decodeBytes(da, toks.items);
            roundtrip += out.len;
            toks.deinit(da);
        }
        const dec_secs = @as(f64, @floatFromInt(nanosNow() - dt0)) / std.time.ns_per_s;
        const dec_mbps = @as(f64, @floatFromInt(roundtrip)) / (MB * dec_secs);

        const line2 = try std.fmt.allocPrint(gpa, "{s:>12}  encode {d:>7.1} MB/s  {d:>10.0} tok/s   decode {d:>7.1} MB/s\n", .{ t.name, enc_mbps, tps, dec_mbps });
        try print(gpa, io, line2);
        gpa.free(line2);
    }
    _ = stdout;
}
