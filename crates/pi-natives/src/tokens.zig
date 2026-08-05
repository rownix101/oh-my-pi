//! Token counting via the AGPL-isolated `ztok-counter` subprocess.
//!
//! LICENSE BOUNDARY: `ztok` (AGPL-3.0) lives in `crates/ztok-counter`, a
//! standalone executable spawned by this addon and spoken to over
//! line-delimited JSON on stdio. No AGPL code is linked into this addon.
//! Replacing the tokenizer later = dropping a different binary at the same
//! path; the protocol is the seam.
//!
//! Protocol:
//!   req:  {"id":0,"input":"text"} | {"id":0,"input":["a","b"]} | + "encoding":"cl100k"
//!   resp: {"id":0,"count":123} | {"id":0,"error":"..."}
//!
//! `countTokens` is synchronous (the contract agent/src/tokenizer.ts relies
//! on): the call blocks on a pipe read until the counter replies. Requests
//! are serialized under a mutex; the counter is spawned lazily on first use
//! and respawned once if it dies.

const std = @import("std");
const napi = @import("napi.zig");

const c_alloc = std.heap.c_allocator;

/// Absolute path to the ztok-counter binary, installed by the JS loader via
/// `__ompSetZtokCounterPath` (the loader knows where the addon and its
/// siblings live).
var counter_path: ?[]const u8 = null;

var counter_mutex: std.Io.Mutex = .init;

/// The global `Threaded` io ships with a `.failing` allocator, and
/// `std.process.spawn` allocates (argv/env copies) — so build our own with
/// the C allocator. Initialized from the addon's module init (main thread,
/// once, before any worker can call in).
var counter_io_instance: std.Io.Threaded = undefined;

pub fn initModule() void {
    counter_io_instance = std.Io.Threaded.init(std.heap.page_allocator, .{});
}

fn counterIo() std.Io {
    return counter_io_instance.io();
}

const CounterHandle = struct {
    child: std.process.Child,
    stdin_fd: std.posix.fd_t,
    stdout_fd: std.posix.fd_t,
};

var counter: ?CounterHandle = null;

extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;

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

/// Read one newline-terminated line from a fd into `out` (appended).
fn readLine(fd: std.posix.fd_t, out: *std.ArrayList(u8)) ![]const u8 {
    var byte: [1]u8 = undefined;
    while (true) {
        const n = try std.posix.read(fd, &byte);
        if (n == 0) return error.Eof; // counter died
        if (byte[0] == '\n') return out.items;
        try out.append(c_alloc, byte[0]);
    }
}

/// JSON-escape and append `text` as a quoted JSON string.
fn appendJsonString(out: *std.ArrayList(u8), text: []const u8) !void {
    try out.append(c_alloc, '"');
    for (text) |byte| {
        switch (byte) {
            '"' => try out.appendSlice(c_alloc, "\\\""),
            '\\' => try out.appendSlice(c_alloc, "\\\\"),
            '\n' => try out.appendSlice(c_alloc, "\\n"),
            '\r' => try out.appendSlice(c_alloc, "\\r"),
            '\t' => try out.appendSlice(c_alloc, "\\t"),
            else => {
                if (byte < 0x20) {
                    const esc = try std.fmt.allocPrint(c_alloc, "\\u{x:0>4}", .{byte});
                    defer c_alloc.free(esc);
                    try out.appendSlice(c_alloc, esc);
                } else {
                    try out.append(c_alloc, byte);
                }
            },
        }
    }
    try out.append(c_alloc, '"');
}

fn stopCounter() void {
    if (counter) |*c| {
        const io = counterIo();
        c.child.kill(io);
        _ = c.child.wait(io) catch {};
        counter = null;
    }
}

fn startCounter() !void {
    stopCounter();
    const path = counter_path orelse return error.ZtokCounterPathNotSet;
    const io = counterIo();
    const child = try std.process.spawn(io, .{
        .argv = &.{path},
        .stdin = .pipe,
        .stdout = .pipe,
        // The counter only writes stderr on fatal errors; letting it share
        // our stderr would corrupt TUI rendering.
        .stderr = .ignore,
    });
    const stdin_fd = child.stdin.?.handle;
    const stdout_fd = child.stdout.?.handle;
    counter = .{ .child = child, .stdin_fd = stdin_fd, .stdout_fd = stdout_fd };
}

/// One request/response round trip. Returns the token count.
fn roundTrip(request: []const u8) !u64 {
    const handle = &(counter orelse return error.ZtokCounterNotStarted);
    try writeAllFd(handle.stdin_fd, request);

    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(c_alloc);
    const resp_line = try readLine(handle.stdout_fd, &line);

    const Resp = struct { count: ?u64 = null, @"error": ?[]const u8 = null };
    const opts: std.json.ParseOptions = .{ .max_value_len = 1 << 20, .ignore_unknown_fields = true };
    var arena = std.heap.ArenaAllocator.init(c_alloc);
    defer arena.deinit();
    const resp = std.json.parseFromSliceLeaky(Resp, arena.allocator(), resp_line, opts) catch
        return error.BadCounterResponse;
    if (resp.@"error" != null) return error.CounterFailed;
    return resp.count orelse error.BadCounterResponse;
}

const Encoding = enum { o200k, cl100k };

fn buildRequest(out: *std.ArrayList(u8), input: napi.napi_value, env: napi.napi_env, encoding: Encoding) !void {
    try out.appendSlice(c_alloc, "{\"id\":0,\"input\":");
    // input: JS string or array of strings
    var t: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, input, &t));
    switch (t) {
        .string => {
            const s = try napi.getString(env, input, c_alloc);
            defer c_alloc.free(s);
            try appendJsonString(out, s);
        },
        .object => {
            var len: u32 = 0;
            try napi.check(env, napi.napi_get_array_length(env, input, &len));
            try out.append(c_alloc, '[');
            for (0..len) |i| {
                if (i > 0) try out.append(c_alloc, ',');
                var el: napi.napi_value = undefined;
                try napi.check(env, napi.napi_get_element(env, input, @intCast(i), &el));
                const s = try napi.getString(env, el, c_alloc);
                defer c_alloc.free(s);
                try appendJsonString(out, s);
            }
            try out.append(c_alloc, ']');
        },
        else => {
            _ = napi.napi_throw_type_error(env, null, "input must be a string or an array of strings");
            return error.Thrown;
        },
    }
    if (encoding == .cl100k) try out.appendSlice(c_alloc, ",\"encoding\":\"cl100k\"");
    try out.appendSlice(c_alloc, "}\n");
}

fn countTokensInner(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    var argc: usize = 2;
    var argv: [2]napi.napi_value = undefined;
    try napi.check(env, napi.napi_get_cb_info(env, info, &argc, &argv, null, null));

    var encoding: Encoding = .o200k;
    if (argc >= 2 and argv[1] != null) {
        var vt: napi.napi_valuetype = undefined;
        try napi.check(env, napi.napi_typeof(env, argv[1].?, &vt));
        if (vt == .string) {
            const s = try napi.getString(env, argv[1].?, c_alloc);
            defer c_alloc.free(s);
            if (std.mem.eql(u8, s, "Cl100kBase")) {
                encoding = .cl100k;
            } else if (!std.mem.eql(u8, s, "O200kBase")) {
                _ = napi.napi_throw_type_error(env, null, "encoding must be O200kBase or Cl100kBase");
                return error.Thrown;
            }
        } else if (vt != .undefined and vt != .null) {
            _ = napi.napi_throw_type_error(env, null, "encoding must be O200kBase or Cl100kBase");
            return error.Thrown;
        }
    }

    // Sync NAPI call: spin on the io-less tryLock, release via the threaded
    // io (unlock needs an Io only to futex-wake waiters).
    while (!counter_mutex.tryLock()) std.Thread.yield() catch {};
    defer counter_mutex.unlock(counterIo());

    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(c_alloc);
    try buildRequest(&request, argv[0], env, encoding);

    // Ensure the counter is alive; retry once after a respawn on failure.
    var attempts: usize = 0;
    while (attempts < 2) : (attempts += 1) {
        if (counter == null) startCounter() catch |e| {
            const msg = std.fmt.allocPrint(c_alloc, "failed to start ztok-counter: {s}", .{@errorName(e)}) catch "failed to start ztok-counter";
            defer c_alloc.free(msg);
            const msgz = c_alloc.dupeZ(u8, msg) catch {
                _ = napi.napi_throw_error(env, null, "failed to start ztok-counter");
                return error.Thrown;
            };
            defer c_alloc.free(msgz);
            _ = napi.napi_throw_error(env, null, msgz.ptr);
            return error.Thrown;
        };
        const count = roundTrip(request.items) catch |err| {
            if (err == error.Eof or err == error.WriteFailed) {
                // Counter died mid-call; respawn and retry once.
                stopCounter();
                continue;
            }
            const msg = std.fmt.allocPrint(c_alloc, "token count request failed: {s}", .{@errorName(err)}) catch "token count request failed";
            defer c_alloc.free(msg);
            const msgz = c_alloc.dupeZ(u8, msg) catch "token count request failed";
            defer c_alloc.free(msgz);
            _ = napi.napi_throw_error(env, null, msgz.ptr);
            return error.Thrown;
        };
        var result: napi.napi_value = undefined;
        try napi.check(env, napi.napi_create_uint32(env, @intCast(@min(count, std.math.maxInt(u32))), &result));
        return result;
    }
    _ = napi.napi_throw_error(env, null, "ztok-counter failed twice; giving up");
    return error.Thrown;
}

pub fn countTokens(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return countTokensInner(env, info) catch return napi.nullValue();
}

/// Installed by the JS loader with the resolved path of the ztok-counter
/// binary (sibling of the addon: leaf package dir, native/, or the embedded
/// extraction dir).
fn setCounterPathInner(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 1);
    const path = try napi.getString(env, argv[0], c_alloc);
    if (counter_path) |old| c_alloc.free(old);
    counter_path = path;
    var out: napi.napi_value = undefined;
    try napi.check(env, napi.napi_get_undefined(env, &out));
    return out;
}

pub fn setCounterPath(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return setCounterPathInner(env, info) catch return napi.nullValue();
}

