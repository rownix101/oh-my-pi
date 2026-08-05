//! ztok-counter — AGPL-isolated token counting subprocess.
//!
//! LICENSE: this binary links ztok (AGPL-3.0), so it is AGPL-3.0. It runs as
//! a separate process spawned by the MIT-licensed pi_natives addon; the vocab
//! files are openai/tiktoken (MIT) data.
//!
//! Protocol — newline-delimited JSON over stdin/stdout:
//!   req:  {"id":1,"input":"text"} | {"id":1,"input":["a","b"]} | {"id":1,"input":"text","encoding":"cl100k"}
//!   resp: {"id":1,"count":123} | {"id":1,"error":"OutOfMemory"}
//!
//! `encoding` defaults to `o200k`; `cl100k` selects cl100k_base. Counts use
//! tiktoken ordinary encoding (no special-token parsing), matching
//! tiktoken-rs `encode_ordinary`.

const std = @import("std");
const ztok = @import("ztok");

const cl100k_data = @embedFile("data/cl100k_base.tiktoken");
const o200k_data = @embedFile("data/o200k_base.tiktoken");

const Encoding = enum { o200k, cl100k };

const Counter = struct {
    bpe: ztok.Bpe,
    vocab: ztok.Vocab,
    pipe: ztok.Pipeline,

    /// In-place init: the `Counter` must never be moved or copied after
    /// this, because `pipe.model.bpe` and `pipe.vocab` point into the
    /// struct's own fields. Callers keep `Counter` values in fixed slots.
    fn init(self: *Counter, alloc: std.mem.Allocator, data: []const u8, encoding: Encoding) !void {
        self.bpe = try ztok.Bpe.loadTiktokenBytes(alloc, data);
        errdefer self.bpe.deinit();
        self.vocab = ztok.Vocab.empty(alloc);
        self.pipe = .{
            .normalizer = .identity,
            .pre_tokenizer = switch (encoding) {
                .o200k => .o200k,
                .cl100k => .cl100k,
            },
            .model = .{ .bpe = &self.bpe },
            .decoder = .concat,
            .vocab = &self.vocab,
        };
    }

    fn deinit(self: *Counter) void {
        self.bpe.deinit();
        self.vocab.deinit();
    }

    fn count(self: *const Counter, alloc: std.mem.Allocator, text: []const u8) !u64 {
        const ids = try self.pipe.encode(alloc, text);
        defer alloc.free(ids);
        return ids.len;
    }
};

const Request = struct {
    id: u32,
    input: std.json.Value,
    encoding: ?[]const u8 = null,
};

const parse_opts: std.json.ParseOptions = .{ .max_value_len = 1 << 30 };

fn countInput(counter: *const Counter, alloc: std.mem.Allocator, input: std.json.Value) !u64 {
    return switch (input) {
        .string => |s| counter.count(alloc, s),
        .array => |arr| blk: {
            var total: u64 = 0;
            for (arr.items) |item| {
                if (item != .string) return error.InvalidInput;
                total += try counter.count(alloc, item.string);
            }
            break :blk total;
        },
        else => error.InvalidInput,
    };
}

/// Format one response line (arena-owned). Never fails to produce a line:
/// parse/count errors become `{"id":N,"error":...}`.
fn formatResponse(arena: std.mem.Allocator, counters: *const [2]Counter, line: []const u8) []const u8 {
    const req = std.json.parseFromSliceLeaky(Request, arena, line, parse_opts) catch |err| {
        return std.fmt.allocPrint(arena, "{{\"id\":0,\"error\":\"{s}\"}}\n", .{@errorName(err)}) catch "{\"id\":0,\"error\":\"OutOfMemory\"}\n";
    };
    const encoding: Encoding = if (req.encoding) |enc|
        if (std.ascii.eqlIgnoreCase(enc, "cl100k") or std.ascii.eqlIgnoreCase(enc, "cl100kbase")) .cl100k else .o200k
    else
        .o200k;
    const counter = if (encoding == .cl100k) &counters[@intFromEnum(Encoding.cl100k)] else &counters[@intFromEnum(Encoding.o200k)];
    const count = countInput(counter, arena, req.input) catch |err| {
        return std.fmt.allocPrint(arena, "{{\"id\":{d},\"error\":\"{s}\"}}\n", .{ req.id, @errorName(err) }) catch "{\"id\":0,\"error\":\"OutOfMemory\"}\n";
    };
    return std.fmt.allocPrint(arena, "{{\"id\":{d},\"count\":{d}}}\n", .{ req.id, count }) catch "{\"id\":0,\"error\":\"OutOfMemory\"}\n";
}

extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;

/// Write all bytes to a raw fd, looping on partial writes and EINTR.
/// (libc write: portable across the POSIX targets this binary ships on.)
fn writeAllFd(fd: std.posix.fd_t, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = write(@intCast(fd), bytes.ptr + off, bytes.len - off);
        if (rc >= 0) {
            off += @intCast(rc);
            continue;
        }
        const e: std.posix.E = @enumFromInt(std.c._errno().*);
        if (e == .INTR) continue;
        return error.WriteFailed;
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    // Raw blocking syscalls on fds 0/1. A plain line server needs no event
    // loop: the Threaded Io's single io thread cannot service a write while
    // its read op is blocked, and there is nothing here that benefits from
    // async I/O. (Windows console/pipe I/O will need a std.Io path when the
    // win32 packaging lands.)

    // Build both encoders eagerly once per process; BPE table build is the
    // expensive part and the addon keeps this process alive across calls.
    var counters: [2]Counter = undefined;
    try counters[@intFromEnum(Encoding.o200k)].init(gpa, o200k_data, .o200k);
    try counters[@intFromEnum(Encoding.cl100k)].init(gpa, cl100k_data, .cl100k);
    defer {
        counters[0].deinit();
        counters[1].deinit();
    }

    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(gpa);
    var chunk: [4096]u8 = undefined;

    while (true) {
        const n = std.posix.read(0, &chunk) catch |e| {
            std.debug.print("stdin read failed: {s}\n", .{@errorName(e)});
            return;
        };
        if (n == 0) break; // stdin closed — the addon exited
        for (chunk[0..n]) |byte| {
            if (byte == '\n') {
                if (line_buf.items.len > 0) {
                    var arena = std.heap.ArenaAllocator.init(gpa);
                    defer arena.deinit();
                    const resp = formatResponse(arena.allocator(), &counters, line_buf.items);
                    writeAllFd(1, resp) catch |e| {
                        std.debug.print("stdout write failed: {s}\n", .{@errorName(e)});
                        return;
                    };
                    line_buf.clearRetainingCapacity();
                }
            } else {
                try line_buf.append(gpa, byte);
            }
        }
    }
}
