//! A lean thread pool for batch tokenization.
//!
//! `BatchPool` spawns `n_workers` threads once; `runBatch` fans a
//! workload out across them with dynamic (atomic-counter) work grabbing,
//! so skewed inputs (one huge text next to thousands of tiny ones) stay
//! balanced. Each worker owns an `ArenaAllocator` used as scratch for
//! its items (reset per item, capacity retained).
//!
//! Threads are spawned per `runBatch` call and joined before it returns
//! (no persistent workers / condition variables): spawn+join is a few
//! tens of microseconds, negligible next to the milliseconds a real
//! batch takes, and it keeps the pool free of `std.Io` plumbing.
//!
//! Worker contract: `Worker.run(ctx, idx, widx, scratch) !void` — the
//! pool invokes it for every `idx in 0..count`, passing the worker's
//! arena allocator for scratch allocations. Results the caller must
//! retain must be allocated from a caller-owned allocator captured in
//! `ctx`. The first error aborts the batch and is rethrown by
//! `runBatch`.

const std = @import("std");

pub const BatchPool = struct {
    allocator: std.mem.Allocator,
    /// One arena per worker, used as per-item scratch.
    arenas: []std.heap.ArenaAllocator,
    /// Next index to grab (dynamic work distribution).
    next: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    count: usize = 0,
    /// First error captured by a worker (0 = none).
    failed: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    pub fn init(allocator: std.mem.Allocator, n_workers: ?u32) !BatchPool {
        const n: u32 = if (n_workers) |w|
            @max(w, 1)
        else blk: {
            const cpus = std.Thread.getCpuCount() catch 1;
            break :blk @max(@as(u32, @intCast(cpus)) -| 1, 1);
        };

        const arenas = try allocator.alloc(std.heap.ArenaAllocator, n);
        errdefer allocator.free(arenas);
        for (arenas) |*a| a.* = std.heap.ArenaAllocator.init(allocator);

        return .{
            .allocator = allocator,
            .arenas = arenas,
        };
    }

    pub fn deinit(self: *BatchPool) void {
        for (self.arenas) |*a| a.deinit();
        self.allocator.free(self.arenas);
        self.* = undefined;
    }

    pub fn workerCount(self: *const BatchPool) usize {
        return self.arenas.len;
    }

    /// The error the batch failed with, if any.
    pub fn failure(self: *const BatchPool) ?anyerror {
        const code = self.failed.load(.acquire);
        if (code == 0) return null;
        return @errorFromInt(@as(u16, @intCast(code)));
    }

    fn recordFailure(self: *BatchPool, err: anyerror) void {
        // First error wins.
        _ = self.failed.cmpxchgStrong(0, @intFromError(err), .acq_rel, .acquire);
    }

    /// Run `Worker.run(ctx, idx, widx, scratch)` for every idx in
    /// `0..count`, spread across the workers. Returns the first error
    /// a worker reported (workers stop grabbing new work after it).
    pub fn runBatch(
        self: *BatchPool,
        count: usize,
        comptime Worker: type,
        ctx: *Worker,
    ) !void {
        if (count == 0) return;

        self.count = count;
        self.next.store(0, .release);
        self.failed.store(0, .release);

        const n = self.arenas.len;
        const handles = try self.allocator.alloc(std.Thread, n);
        defer self.allocator.free(handles);

        for (handles, 0..) |*h, widx| {
            h.* = try std.Thread.spawn(.{}, workerMain(Worker), .{ self, ctx, widx });
        }
        for (handles) |h| h.join();

        if (self.failure()) |err| return err;
    }

    fn workerMain(comptime Worker: type) fn (*BatchPool, *Worker, usize) void {
        return struct {
            fn go(pool: *BatchPool, ctx: *Worker, widx: usize) void {
                const arena = &pool.arenas[widx];
                while (true) {
                    if (pool.failed.load(.acquire) != 0) return; // batch aborted
                    const idx = pool.next.fetchAdd(1, .acq_rel);
                    if (idx >= pool.count) return;
                    _ = arena.reset(.retain_capacity);
                    Worker.run(ctx, idx, widx, arena.allocator()) catch |err| {
                        pool.recordFailure(err);
                        return;
                    };
                }
            }
        }.go;
    }
};

// --- tests ------------------------------------------------------------

test "runBatch executes every index exactly once" {
    var pool = try BatchPool.init(std.testing.allocator, 4);
    defer pool.deinit();

    const Ctx = struct {
        marks: []std.atomic.Value(usize),
        pub fn run(ctx: *@This(), idx: usize, widx: usize, scratch: std.mem.Allocator) !void {
            _ = widx;
            _ = scratch;
            _ = ctx.marks[idx].fetchAdd(1, .acq_rel);
        }
    };
    const marks = try std.testing.allocator.alloc(std.atomic.Value(usize), 1000);
    defer std.testing.allocator.free(marks);
    for (marks) |*m| m.* = .init(0);
    var ctx = Ctx{ .marks = marks };

    try pool.runBatch(marks.len, Ctx, &ctx);
    for (marks) |m| {
        try std.testing.expectEqual(@as(usize, 1), m.load(.acquire));
    }
}

test "runBatch propagates the first worker error" {
    var pool = try BatchPool.init(std.testing.allocator, 4);
    defer pool.deinit();

    const Ctx = struct {
        fail_at: usize,
        pub fn run(ctx: *@This(), idx: usize, widx: usize, scratch: std.mem.Allocator) !void {
            _ = widx;
            _ = scratch;
            if (idx == ctx.fail_at) return error.Boom;
        }
    };
    var ctx = Ctx{ .fail_at = 137 };
    try std.testing.expectError(error.Boom, pool.runBatch(1000, Ctx, &ctx));
}

test "runBatch empty batch is a no-op" {
    var pool = try BatchPool.init(std.testing.allocator, 2);
    defer pool.deinit();
    const Ctx = struct {
        pub fn run(ctx: *@This(), idx: usize, widx: usize, scratch: std.mem.Allocator) !void {
            _ = ctx;
            _ = idx;
            _ = widx;
            _ = scratch;
        }
    };
    var ctx = Ctx{};
    try pool.runBatch(0, Ctx, &ctx);
}

test "worker scratch arena allocates per item" {
    var pool = try BatchPool.init(std.testing.allocator, 2);
    defer pool.deinit();

    const Ctx = struct {
        total: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        pub fn run(ctx: *@This(), idx: usize, widx: usize, scratch: std.mem.Allocator) !void {
            _ = widx;
            const buf = try scratch.alloc(u8, 64);
            @memset(buf, @intCast(idx & 0xff));
            _ = ctx.total.fetchAdd(buf.len, .acq_rel);
        }
    };
    var ctx = Ctx{};
    try pool.runBatch(50, Ctx, &ctx);
    try std.testing.expectEqual(@as(usize, 50 * 64), ctx.total.load(.acquire));
}
