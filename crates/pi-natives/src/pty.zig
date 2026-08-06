//! PTY-backed interactive command execution — Zig port of `pty.rs`.
//!
//! Exposes a stateful `PtySession` class:
//!
//! ```ts
//! class PtySession {
//!   constructor()
//!   start(options: PtyStartOptions,
//!         onChunk?: ((error: Error | null, chunk: string) => void) | null,
//!         onStart?: ((error: Error | null, pid: number) => void) | null): Promise<PtyRunResult>
//!   startArgv(options: PtyArgvStartOptions,
//!         onChunk?: ..., onStart?: ...): Promise<PtyRunResult>
//!   write(data: string): void
//!   resize(cols: number, rows: number): void
//!   kill(): void
//! }
//! ```
//!
//! Architecture (mirrors pty.rs):
//! - `start`/`startArgv` run through `task.runAsync`: `build` (main thread)
//!   parses the options and registers the control channel on the session
//!   synchronously, `execute` (libuv worker) runs the whole PTY session loop,
//!   `complete` (main thread) clears the session and builds the result.
//! - A single reader thread (the PTY master is one fd — stdout and stderr are
//!   multiplexed by the kernel) pumps UTF-8 chunks through a bounded-per-tick
//!   queue into a thread-safe-function callback (`(null, chunk)` on the JS
//!   thread, error-first like napi-rs).
//! - The child is fork/exec'd with `setsid` + `TIOCSCTTY` (its own session,
//!   process group, and controlling terminal — identical to portable-pty);
//!   its pid is its own pgid, so kill(-pgid) terminates the whole tree.
//! - Termios is deliberately left at the openpty default (echo/ISIG on) —
//!   the Rust reference and portable-pty do the same, and callers rely on it
//!   (e.g. `write("\x03")` must raise SIGINT to the child).
//! - Linux is the runtime-verified target; on any other platform the start
//!   methods reject with `NotSupported` behind a comptime gate.
//!
//! Known behavioral differences from pty.rs (see report):
//! - Setup failures reject with the Zig error *name* (e.g. `OpenPtyFailed`)
//!   instead of the Rust message ("PTY execution task failed: Failed to
//!   open PTY: ..."); no caller matches on those strings.
//! - A signal passed but never aborted, combined with a setup failure,
//!   retains one small `CancelState` allocation until the signal aborts
//!   (the abort listener must keep its ref; `deinit` has no env to detach).
//! - argv[0] is the application/shell name as given (like Rust); the exec
//!   path is resolved from the effective PATH first.

const std = @import("std");
const builtin = @import("builtin");
const napi = @import("napi.zig");
const task = @import("task.zig");

const c_alloc = std.heap.c_allocator;
const os = builtin.os.tag;

// ───────────────────────────────────────────────────────────────────────────
// Constants
// ───────────────────────────────────────────────────────────────────────────

const CONTROL_MESSAGES_PER_TICK: usize = 64;
const READER_EVENTS_PER_TICK: usize = 256;
const POST_CANCEL_DRAIN_NS: i128 = 300 * std.time.ns_per_ms;
const POST_EXIT_DRAIN_NS: i128 = 300 * std.time.ns_per_ms;
const FINAL_READER_DRAIN_NS: i128 = 50 * std.time.ns_per_ms;
const POLL_NS: i128 = 16 * std.time.ns_per_ms;

const REASON_NONE: u8 = 0;
const REASON_TIMEOUT: u8 = 2; // AbortReason::Timeout
const REASON_SIGNAL: u8 = 3; // AbortReason::Signal
const REASON_USER: u8 = 4; // AbortReason::User

const READER_BUF: usize = 65536;
const REPLACEMENT = "\u{FFFD}";

/// Linux `TIOCSCTTY` (asm-generic literal; not in Zig's ioctl table).
const TIOCSCTTY: u32 = 0x540E;

fn nowNs() i128 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts) != 0) return 0;
    return @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);
}

fn realtimeNowNs() i128 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts) != 0) return 0;
    return @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);
}

// ───────────────────────────────────────────────────────────────────────────
// Cancellation — deadline + AbortSignal flag shared with the JS abort event
// ───────────────────────────────────────────────────────────────────────────

/// Shared cancel flag. `reason` is written on the main thread (abort
/// listener, timeout is detected by the worker) and read by the worker loop
/// via the atomic. Ref accounting is main-thread-only:
/// - one worker ref, released in `Args.deinit` (always runs);
/// - one listener ref when the `onabort` handler is attached, released by
///   `complete` (which detaches the handler) or by the abort callback
///   itself — exactly one of them, so the state is freed exactly once and
///   never while a handler could still fire.
const CancelState = struct {
    refs: u32 = 1,
    listener_released: bool = false,
    reason: std.atomic.Value(u8) = .init(0),

    fn releaseWorker(self: *CancelState) void {
        self.refs -= 1;
        if (self.refs == 0) c_alloc.destroy(self);
    }

    fn releaseListener(self: *CancelState) void {
        if (self.listener_released) return;
        self.listener_released = true;
        self.refs -= 1;
        if (self.refs == 0) c_alloc.destroy(self);
    }

    fn abort(self: *CancelState) void {
        self.reason.store(REASON_SIGNAL, .seq_cst);
        self.releaseListener();
    }
};

fn cancelReason(args: *const Args) ?u8 {
    const r = args.cancel_state.reason.load(.acquire);
    if (r != REASON_NONE) return r;
    if (args.deadline_ns) |d| {
        if (nowNs() >= d) return REASON_TIMEOUT;
    }
    return null;
}

/// `onabort` handler installed on the caller's AbortSignal (napi-rs does the
/// same: Node's EventTarget `onabort` IDL attribute registers an "abort"
/// listener; the JS engine invokes this on the main thread when it fires).
fn abortCallback(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    var data: ?*anyopaque = null;
    var argc: usize = 0;
    _ = napi.napi_get_cb_info(env, info, &argc, null, null, &data);
    if (data) |d| {
        const state: *CancelState = @ptrCast(@alignCast(d));
        state.abort();
    }
    var und: napi.napi_value = undefined;
    _ = napi.napi_get_undefined(env, &und);
    return und;
}

// ───────────────────────────────────────────────────────────────────────────
// Channel — mutex + condvar queue used for control messages and reader events
// ───────────────────────────────────────────────────────────────────────────

const PthreadMutex = struct {
    raw: std.c.pthread_mutex_t = .{},

    fn lock(self: *PthreadMutex) void {
        _ = std.c.pthread_mutex_lock(&self.raw);
    }
    fn unlock(self: *PthreadMutex) void {
        _ = std.c.pthread_mutex_unlock(&self.raw);
    }
};

const PthreadCond = struct {
    raw: std.c.pthread_cond_t = .{},

    fn signal(self: *PthreadCond) void {
        _ = std.c.pthread_cond_signal(&self.raw);
    }
    /// Wait until the absolute REALTIME deadline; returns true when signaled
    /// before it, false on timeout.
    fn timedWaitUntil(self: *PthreadCond, mutex: *PthreadMutex, deadline_ns: i128) bool {
        var abstime = std.c.timespec{
            .sec = @intCast(@divFloor(deadline_ns, std.time.ns_per_s)),
            .nsec = @intCast(@mod(deadline_ns, std.time.ns_per_s)),
        };
        return std.c.pthread_cond_timedwait(&self.raw, &mutex.raw, &abstime) == .SUCCESS;
    }
};

/// Compile-only stand-ins for non-Linux targets (the platform gate in
/// `execute` means these are never called there).
const NoopMutex = struct {
    fn lock(_: *NoopMutex) void {}
    fn unlock(_: *NoopMutex) void {}
};
const NoopCond = struct {
    fn signal(_: *NoopCond) void {}
    fn timedWaitUntil(_: *NoopCond, _: *NoopMutex, _: i128) bool {
        return false;
    }
};

const MutexImpl = if (os == .linux) PthreadMutex else NoopMutex;
const CondImpl = if (os == .linux) PthreadCond else NoopCond;

fn Channel(comptime T: type) type {
    return struct {
        const Self = @This();

        mutex: MutexImpl = .{},
        cond: CondImpl = .{},
        items: std.ArrayListUnmanaged(T) = .empty,

        pub fn deinit(self: *Self) void {
            self.items.deinit(c_alloc);
        }

        /// Never blocks; drops the value on OOM (like Rust's `let _ = send`).
        pub fn push(self: *Self, value: T) void {
            self.mutex.lock();
            self.items.append(c_alloc, value) catch {
                self.mutex.unlock();
                return;
            };
            self.cond.signal();
            self.mutex.unlock();
        }

        pub fn tryPop(self: *Self) ?T {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.items.items.len == 0) return null;
            return self.items.orderedRemove(0);
        }

        /// Block up to `timeout_ns` for an item (flume `recv_timeout`).
        pub fn popTimeoutNs(self: *Self, timeout_ns: u64) ?T {
            if (comptime os != .linux) return null; // never reached on gated platforms
            const deadline = realtimeNowNs() + @as(i128, timeout_ns);
            self.mutex.lock();
            defer self.mutex.unlock();
            while (self.items.items.len == 0) {
                if (realtimeNowNs() >= deadline) return null;
                if (!self.cond.timedWaitUntil(&self.mutex, deadline)) return null;
            }
            return self.items.orderedRemove(0);
        }
    };
}

const ControlMessage = union(enum) {
    input: []u8, // owned; freed by the run loop
    resize: Size,
    kill,
};

const ReaderEvent = union(enum) {
    chunk: []u8, // owned; handed to the chunk sink
    done,
};

const Size = struct { cols: u16, rows: u16 };

fn drainControlChannel(ch: *Channel(ControlMessage)) void {
    while (ch.tryPop()) |msg| {
        switch (msg) {
            .input => |d| c_alloc.free(d),
            else => {},
        }
    }
}

fn drainReaderChannel(ch: *Channel(ReaderEvent)) void {
    while (ch.tryPop()) |ev| {
        switch (ev) {
            .chunk => |d| c_alloc.free(d),
            else => {},
        }
    }
}

// ───────────────────────────────────────────────────────────────────────────
// Thread-safe-function streaming — callbacks fire as (null, value) on the JS
// thread, mirroring napi-rs's error-first tsfn convention (CalleeHandled).
// ───────────────────────────────────────────────────────────────────────────

const ChunkBox = struct { bytes: []u8 };
const PidBox = struct { pid: u32 };

fn callJsWithNull(env: napi.napi_env, func: napi.napi_value, value: napi.napi_value) void {
    var null_v: napi.napi_value = undefined;
    if (napi.napi_get_null(env, &null_v) != .ok) return;
    var recv: napi.napi_value = undefined;
    if (napi.napi_get_undefined(env, &recv) != .ok) return;
    var args = [_]napi.napi_value{ null_v, value };
    var ret: napi.napi_value = undefined;
    _ = napi.napi_call_function(env, recv, func, args.len, &args, &ret);
}

fn chunkCallJs(env: napi.napi_env, js_callback: napi.napi_value, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
    if (@intFromPtr(env) == 0 or js_callback == null) return; // host is shutting down; the box leaks with it
    const box: *ChunkBox = @ptrCast(@alignCast(data orelse return));
    defer c_alloc.destroy(box);
    defer c_alloc.free(box.bytes);
    var str: napi.napi_value = undefined;
    if (napi.napi_create_string_utf8(env, box.bytes.ptr, box.bytes.len, &str) != .ok) return;
    callJsWithNull(env, js_callback, str);
}

fn pidCallJs(env: napi.napi_env, js_callback: napi.napi_value, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
    if (@intFromPtr(env) == 0 or js_callback == null) return;
    const box: *PidBox = @ptrCast(@alignCast(data orelse return));
    defer c_alloc.destroy(box);
    var pid_v: napi.napi_value = undefined;
    if (napi.napi_create_uint32(env, box.pid, &pid_v) != .ok) return;
    callJsWithNull(env, js_callback, pid_v);
}

const ChunkSink = struct {
    ctx: ?*anyopaque = null,
    emit: *const fn (ctx: ?*anyopaque, owned: []u8) void,

    fn fire(self: ChunkSink, owned: []u8) void {
        self.emit(self.ctx, owned);
    }
};

const StartSink = struct {
    ctx: ?*anyopaque = null,
    fire: *const fn (ctx: ?*anyopaque, pid: u32) void,

    fn fireEvent(self: StartSink, pid: u32) void {
        self.fire(self.ctx, pid);
    }
};

fn tsfnChunkEmit(ctx: ?*anyopaque, owned: []u8) void {
    const tsfn: napi.napi_threadsafe_function = @ptrCast(@alignCast(ctx orelse {
        c_alloc.free(owned);
        return;
    }));
    const box = c_alloc.create(ChunkBox) catch {
        c_alloc.free(owned);
        return;
    };
    box.* = .{ .bytes = owned };
    if (napi.napi_call_threadsafe_function(tsfn, @ptrCast(box), .nonblocking) != .ok) {
        c_alloc.destroy(box);
        c_alloc.free(owned);
    }
}

fn tsfnStartFire(ctx: ?*anyopaque, pid: u32) void {
    const tsfn: napi.napi_threadsafe_function = @ptrCast(@alignCast(ctx orelse return));
    const box = c_alloc.create(PidBox) catch return;
    box.* = .{ .pid = pid };
    if (napi.napi_call_threadsafe_function(tsfn, @ptrCast(box), .nonblocking) != .ok) {
        c_alloc.destroy(box);
    }
}

// ───────────────────────────────────────────────────────────────────────────
// Config / args / result
// ───────────────────────────────────────────────────────────────────────────

const PtyCommand = union(enum) {
    shell: struct { command: []const u8, shell: ?[]const u8 },
    argv: struct { application: []const u8, args: [][]const u8 },
};

const PtyRunConfig = struct {
    command: PtyCommand,
    cwd: ?[]const u8,
    env: ?[][]const u8, // "K=V" override pairs
    cols: u16,
    rows: u16,

    fn deinit(self: *const PtyRunConfig, alloc: std.mem.Allocator) void {
        switch (self.command) {
            .shell => |s| {
                alloc.free(s.command);
                if (s.shell) |sh| alloc.free(sh);
            },
            .argv => |a| {
                alloc.free(a.application);
                for (a.args) |arg| alloc.free(arg);
                alloc.free(a.args);
            },
        }
        if (self.cwd) |c| alloc.free(c);
        if (self.env) |pairs| {
            for (pairs) |p| alloc.free(p);
            alloc.free(pairs);
        }
    }
};

const PtyRunResult = struct {
    exit_code: ?i32,
    cancelled: bool,
    timed_out: bool,
};

/// Session object attached to each JS `PtySession` instance. All fields are
/// touched only from the main JS thread (the run loop never sees them).
const SessionState = struct {
    refs: u32 = 1, // the JS object's reference
    core: ?*Channel(ControlMessage) = null,

    fn retain(self: *SessionState) void {
        self.refs += 1;
    }
    fn release(self: *SessionState) void {
        self.refs -= 1;
        if (self.refs == 0) c_alloc.destroy(self);
    }
};

const Args = struct {
    session: *SessionState,
    config: PtyRunConfig,
    deadline_ns: ?i128,
    cancel_state: *CancelState,
    chunk_tsfn: ?napi.napi_threadsafe_function,
    start_tsfn: ?napi.napi_threadsafe_function,
    signal_ref: ?napi.napi_ref,
    listener_attached: bool,
    control_channel: *Channel(ControlMessage),
    chunk_sink: ChunkSink,
    start_sink: StartSink,

    pub fn deinit(self: *const Args, alloc: std.mem.Allocator) void {
        if (self.chunk_tsfn) |tsfn| _ = napi.napi_release_threadsafe_function(tsfn, .release);
        if (self.start_tsfn) |tsfn| _ = napi.napi_release_threadsafe_function(tsfn, .release);
        // The worker is finished; drop the run's ref on the cancel state.
        self.cancel_state.releaseWorker();
        // Clear the session core (complete already did on the success path)
        // and drain any control messages queued after the last tick.
        self.session.core = null;
        drainControlChannel(self.control_channel);
        self.control_channel.deinit();
        c_alloc.destroy(self.control_channel);
        // Drop the run's ref on the session object.
        self.session.release();
        self.config.deinit(alloc);
    }
};

const Result = struct {
    exit_code: ?i32,
    cancelled: bool,
    timed_out: bool,
    session: *SessionState,
    cancel_state: *CancelState,
    signal_ref: ?napi.napi_ref,
    listener_attached: bool,
};

// ───────────────────────────────────────────────────────────────────────────
// Build (main thread): parse options, register the control channel, create
// the tsfns and the cancel state.
// ───────────────────────────────────────────────────────────────────────────

fn getProp(env: napi.napi_env, obj: napi.napi_value, name: [*:0]const u8) !napi.napi_value {
    var v: napi.napi_value = undefined;
    try napi.check(env, napi.napi_get_named_property(env, obj, name, &v));
    return v;
}

fn isNullOrUndefined(env: napi.napi_env, v: napi.napi_value) bool {
    var t: napi.napi_valuetype = undefined;
    _ = napi.napi_typeof(env, v, &t);
    return t == .undefined or t == .null;
}

fn optString(env: napi.napi_env, obj: napi.napi_value, name: [*:0]const u8, alloc: std.mem.Allocator) !?[]const u8 {
    const v = try getProp(env, obj, name);
    if (isNullOrUndefined(env, v)) return null;
    return try napi.getString(env, v, alloc);
}

fn requiredString(env: napi.napi_env, obj: napi.napi_value, name: [*:0]const u8, alloc: std.mem.Allocator) ![]const u8 {
    const v = try getProp(env, obj, name);
    if (isNullOrUndefined(env, v)) {
        throwMissingField(env, name);
        return error.Thrown;
    }
    return napi.getString(env, v, alloc);
}

/// napi-rs's exact message for a missing required struct field.
fn throwMissingField(env: napi.napi_env, name: [*:0]const u8) void {
    var buf: [160]u8 = undefined;
    const msg = std.fmt.bufPrintZ(&buf, "Missing field `{s}`", .{name}) catch {
        _ = napi.napi_throw_type_error(env, null, "missing required property");
        return;
    };
    _ = napi.napi_throw_type_error(env, null, msg.ptr);
}

fn optU32(env: napi.napi_env, obj: napi.napi_value, name: [*:0]const u8) !?u32 {
    const v = try getProp(env, obj, name);
    if (isNullOrUndefined(env, v)) return null;
    return try napi.getU32(env, v);
}

fn requiredStringArray(env: napi.napi_env, obj: napi.napi_value, name: [*:0]const u8, alloc: std.mem.Allocator) ![][]const u8 {
    const v = try getProp(env, obj, name);
    if (isNullOrUndefined(env, v)) {
        throwMissingField(env, name);
        return error.Thrown;
    }
    return napi.getStringArray(env, v, alloc);
}

/// Parse an `env` override object into a flat "K=V" list.
fn optEnv(env: napi.napi_env, obj: napi.napi_value, alloc: std.mem.Allocator) !?[][]const u8 {
    const v = try getProp(env, obj, "env");
    if (isNullOrUndefined(env, v)) return null;
    var names: napi.napi_value = undefined;
    try napi.check(env, napi.napi_get_property_names(env, v, &names));
    var len: u32 = 0;
    try napi.check(env, napi.napi_get_array_length(env, names, &len));
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (out.items) |p| alloc.free(p);
        out.deinit(alloc);
    }
    for (0..len) |i| {
        const pair = blk: {
            var key_v: napi.napi_value = undefined;
            try napi.check(env, napi.napi_get_element(env, names, @intCast(i), &key_v));
            const key = try napi.getString(env, key_v, alloc);
            errdefer alloc.free(key);
            const key_z = try alloc.dupeZ(u8, key);
            errdefer alloc.free(key_z);
            var val_v: napi.napi_value = undefined;
            try napi.check(env, napi.napi_get_named_property(env, v, key_z.ptr, &val_v));
            const value = try napi.getString(env, val_v, alloc);
            errdefer alloc.free(value);
            const pair = try alloc.alloc(u8, key.len + 1 + value.len);
            errdefer alloc.free(pair);
            @memcpy(pair[0..key.len], key);
            pair[key.len] = '=';
            @memcpy(pair[key.len + 1 ..], value);
            break :blk pair;
        };
        try out.append(alloc, pair);
    }
    return try out.toOwnedSlice(alloc);
}

fn optTsfn(
    env: napi.napi_env,
    v: napi.napi_value,
    comptime call_js_cb: napi.napi_threadsafe_function_call_js,
    comptime name: [*:0]const u8,
) !?napi.napi_threadsafe_function {
    if (isNullOrUndefined(env, v)) return null;
    var t: napi.napi_valuetype = undefined;
    _ = napi.napi_typeof(env, v, &t);
    if (t != .function) {
        _ = napi.napi_throw_type_error(env, null, "expected a function");
        return error.Thrown;
    }
    var name_v: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_string_utf8(env, name, std.mem.len(name), &name_v));
    var tsfn: napi.napi_threadsafe_function = undefined;
    // max_queue_size 0 = unbounded (the per-tick reader drain is the backpressure).
    try napi.check(env, napi.napi_create_threadsafe_function(env, v, null, name_v, 0, 1, null, null, null, call_js_cb, &tsfn));
    return tsfn;
}

fn unwrapSession(env: napi.napi_env, this: napi.napi_value) !*SessionState {
    var native: ?*anyopaque = undefined;
    if (napi.napi_unwrap(env, this, &native) != .ok or native == null) {
        _ = napi.napi_throw_type_error(env, null, "PtySession method called on a non-PtySession object");
        return error.Thrown;
    }
    return @ptrCast(@alignCast(native.?));
}

fn buildArgs(env: napi.napi_env, info: napi.napi_callback_info, alloc: std.mem.Allocator, comptime kind: enum { shell, argv }) anyerror!Args {
    var argv: [3]napi.napi_value = undefined;
    var argc: usize = 3;
    var this: napi.napi_value = undefined;
    try napi.check(env, napi.napi_get_cb_info(env, info, &argc, &argv, &this, null));
    if (argc < 1) {
        _ = napi.napi_throw_type_error(env, null, "too few arguments");
        return error.Thrown;
    }
    const session = unwrapSession(env, this) catch return error.Thrown;
    const options = argv[0];

    // ── options ──
    var command: PtyCommand = undefined;
    if (comptime kind == .shell) {
        const command_str = try requiredString(env, options, "command", alloc);
        errdefer alloc.free(command_str);
        const shell = try optString(env, options, "shell", alloc);
        errdefer if (shell) |s| alloc.free(s);
        command = .{ .shell = .{ .command = command_str, .shell = shell } };
    } else {
        const application = try requiredString(env, options, "application", alloc);
        errdefer alloc.free(application);
        const arg_list = try requiredStringArray(env, options, "args", alloc);
        errdefer {
            for (arg_list) |a| alloc.free(a);
            alloc.free(arg_list);
        }
        command = .{ .argv = .{ .application = application, .args = arg_list } };
    }
    const cwd = try optString(env, options, "cwd", alloc);
    errdefer if (cwd) |c| alloc.free(c);
    const env_pairs = try optEnv(env, options, alloc);
    errdefer if (env_pairs) |pairs| {
        for (pairs) |p| alloc.free(p);
        alloc.free(pairs);
    };
    const timeout_ms = try optU32(env, options, "timeoutMs");
    const raw_cols = (try optU32(env, options, "cols")) orelse 120;
    const raw_rows = (try optU32(env, options, "rows")) orelse 40;
    const config = PtyRunConfig{
        .command = command,
        .cwd = cwd,
        .env = env_pairs,
        .cols = @intCast(std.math.clamp(raw_cols, 20, 400)),
        .rows = @intCast(std.math.clamp(raw_rows, 5, 200)),
    };

    // ── fail fast: one run per session (Rust: "PTY session already running") ──
    if (session.core != null) {
        _ = napi.napi_throw_error(env, null, "PTY session already running");
        return error.Thrown;
    }

    session.retain();
    errdefer session.release();

    const channel = c_alloc.create(Channel(ControlMessage)) catch {
        _ = napi.napi_throw_error(env, null, "out of memory");
        return error.Thrown;
    };
    channel.* = .{};
    session.core = channel;
    errdefer {
        session.core = null;
        drainControlChannel(channel);
        c_alloc.destroy(channel);
    }

    const cancel_state = c_alloc.create(CancelState) catch {
        _ = napi.napi_throw_error(env, null, "out of memory");
        return error.Thrown;
    };
    cancel_state.* = .{};
    errdefer cancel_state.releaseWorker();

    // ── AbortSignal: attach an `onabort` handler (napi-rs parity) ──
    var signal_ref: ?napi.napi_ref = null;
    var listener_attached = false;
    const signal_v = try getProp(env, options, "signal");
    if (!isNullOrUndefined(env, signal_v)) {
        var ref: napi.napi_ref = undefined;
        if (napi.napi_create_reference(env, signal_v, 1, &ref) == .ok) {
            signal_ref = ref;
            var fn_v: napi.napi_value = undefined;
            if (napi.napi_create_function(env, "onabort", "onabort".len, abortCallback, cancel_state, &fn_v) == .ok and
                napi.napi_set_named_property(env, signal_v, "onabort", fn_v) == .ok)
            {
                cancel_state.refs += 1; // listener ref
                listener_attached = true;
            }
        }
    }

    // ── streaming callbacks (tsfns) ──
    var und_v: napi.napi_value = undefined;
    _ = napi.napi_get_undefined(env, &und_v);
    const chunk_v = if (argc >= 2) argv[1] else und_v;
    const start_v = if (argc >= 3) argv[2] else und_v;
    const chunk_tsfn = try optTsfn(env, chunk_v, chunkCallJs, "pi_natives_pty_chunk");
    errdefer {
        if (chunk_tsfn) |t| _ = napi.napi_release_threadsafe_function(t, .release);
    }
    const start_tsfn = try optTsfn(env, start_v, pidCallJs, "pi_natives_pty_start");
    errdefer {
        if (start_tsfn) |t| _ = napi.napi_release_threadsafe_function(t, .release);
    }

    const deadline_ns: ?i128 = if (timeout_ms) |ms| nowNs() + @as(i128, ms) * std.time.ns_per_ms else null;

    return .{
        .session = session,
        .config = config,
        .deadline_ns = deadline_ns,
        .cancel_state = cancel_state,
        .chunk_tsfn = chunk_tsfn,
        .start_tsfn = start_tsfn,
        .signal_ref = signal_ref,
        .listener_attached = listener_attached,
        .control_channel = channel,
        .chunk_sink = .{ .ctx = if (chunk_tsfn) |t| @ptrCast(t) else null, .emit = tsfnChunkEmit },
        .start_sink = .{ .ctx = if (start_tsfn) |t| @ptrCast(t) else null, .fire = tsfnStartFire },
    };
}

fn buildStart(env: napi.napi_env, info: napi.napi_callback_info, alloc: std.mem.Allocator) anyerror!Args {
    return buildArgs(env, info, alloc, .shell);
}

fn buildStartArgv(env: napi.napi_env, info: napi.napi_callback_info, alloc: std.mem.Allocator) anyerror!Args {
    return buildArgs(env, info, alloc, .argv);
}

// ───────────────────────────────────────────────────────────────────────────
// Execute (libuv worker): run the whole PTY session.
// ───────────────────────────────────────────────────────────────────────────

fn execute(alloc: std.mem.Allocator, args: *const Args) anyerror!Result {
    if (comptime os != .linux) return error.NotSupported;
    const outcome = try runPtySync(alloc, args);
    return .{
        .exit_code = outcome.exit_code,
        .cancelled = outcome.cancelled,
        .timed_out = outcome.timed_out,
        .session = args.session,
        .cancel_state = args.cancel_state,
        .signal_ref = args.signal_ref,
        .listener_attached = args.listener_attached,
    };
}

// ───────────────────────────────────────────────────────────────────────────
// Complete (main thread): clear the session, detach the abort listener,
// build the PtyRunResult object.
// ───────────────────────────────────────────────────────────────────────────

fn complete(env: napi.napi_env, result: *Result) anyerror!napi.napi_value {
    // Clear the session before resolving, like pty.rs (subsequent write()/
    // kill() calls then throw "PTY session is not running").
    result.session.core = null;

    if (result.signal_ref) |ref| {
        if (result.listener_attached) {
            var sv: napi.napi_value = undefined;
            if (napi.napi_get_reference_value(env, ref, &sv) == .ok) {
                var und: napi.napi_value = undefined;
                if (napi.napi_get_undefined(env, &und) == .ok) {
                    // Unset the handler so it can never fire into freed state.
                    _ = napi.napi_set_named_property(env, sv, "onabort", und);
                }
            }
            result.cancel_state.releaseListener();
        }
        _ = napi.napi_delete_reference(env, ref);
    }

    var obj: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_object(env, &obj));
    if (result.exit_code) |code| {
        try napi.setProp(env, obj, "exitCode", try napi.createInt32(env, code));
    } else {
        // napi-rs serializes Option<i32>::None as undefined (JSON-dropped).
        var und: napi.napi_value = undefined;
        _ = napi.napi_get_undefined(env, &und);
        try napi.setProp(env, obj, "exitCode", und);
    }
    try napi.setProp(env, obj, "cancelled", try napi.createBoolean(env, result.cancelled));
    try napi.setProp(env, obj, "timedOut", try napi.createBoolean(env, result.timed_out));
    return obj;
}

// ───────────────────────────────────────────────────────────────────────────
// POSIX plumbing (Linux)
// ───────────────────────────────────────────────────────────────────────────

const linux_c = struct {
    /// glibc `openpty` (libutil merged into libc since glibc 2.34); sets the
    /// winsize on the slave from the `winp` argument like portable-pty.
    extern "c" fn openpty(amaster: *c_int, aslave: *c_int, name: ?[*]u8, termp: ?*const anyopaque, winp: ?*const anyopaque) c_int;
};

fn setCloexec(fd: c_int) void {
    _ = std.os.linux.fcntl(fd, std.os.linux.F.SETFD, std.os.linux.FD_CLOEXEC);
}

fn splitEnvPair(pair: []const u8) ?struct { key: []const u8, value: []const u8 } {
    const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return null;
    return .{ .key = pair[0..eq], .value = pair[eq + 1 ..] };
}

/// Inherited environment + overrides → owned "K=V" C strings.
fn buildEnvp(alloc: std.mem.Allocator, overrides: ?[][]const u8) !struct {
    envp: []const [:0]const u8,
    path: []const u8,
} {
    var map = std.StringHashMap([]const u8).init(alloc);
    defer map.deinit();
    const environ = std.c.environ;
    var i: usize = 0;
    while (environ[i]) |entry| : (i += 1) {
        const s = std.mem.span(entry);
        if (splitEnvPair(s)) |p| map.put(p.key, p.value) catch {};
    }
    if (overrides) |pairs| {
        for (pairs) |pair| {
            if (splitEnvPair(pair)) |p| map.put(p.key, p.value) catch {};
        }
    }
    const path = map.get("PATH") orelse "/bin:/usr/bin"; // execvp's confstr(_CS_PATH) fallback

    var out: std.ArrayListUnmanaged([:0]const u8) = .empty;
    errdefer {
        for (out.items) |p| alloc.free(p);
        out.deinit(alloc);
    }
    var it = map.iterator();
    while (it.next()) |kv| {
        const pair_z = try std.fmt.allocPrintSentinel(alloc, "{s}={s}", .{ kv.key_ptr.*, kv.value_ptr.* }, 0);
        errdefer alloc.free(pair_z);
        try out.append(alloc, pair_z);
    }
    return .{ .envp = try out.toOwnedSlice(alloc), .path = path };
}

/// execvp-like lookup: name with '/' is used as-is; otherwise search the
/// (effective) PATH for the first X_OK candidate. Falls back to the bare
/// name so execve reports ENOENT.
fn resolveExecutable(alloc: std.mem.Allocator, name: []const u8, path: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return alloc.dupe(u8, name);
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir0| {
        const dir = if (dir0.len == 0) "." else dir0;
        const full = std.fs.path.join(alloc, &.{ dir, name }) catch continue;
        errdefer alloc.free(full);
        const full_z = try alloc.dupeZ(u8, full);
        defer alloc.free(full_z);
        if (std.os.linux.access(full_z.ptr, std.os.linux.X_OK) == 0) return full;
    }
    return alloc.dupe(u8, name);
}

fn buildArgvZ(alloc: std.mem.Allocator, command: *const PtyCommand) ![]const [:0]const u8 {
    var out: std.ArrayListUnmanaged([:0]const u8) = .empty;
    errdefer {
        for (out.items) |a| alloc.free(a);
        out.deinit(alloc);
    }
    switch (command.*) {
        .shell => |s| {
            // POSIX shells get "-lc"; cmd.exe/powershell variants are
            // Windows-only in the Rust code and unreachable here.
            const shell_name = s.shell orelse "sh";
            try out.append(alloc, try alloc.dupeZ(u8, shell_name));
            try out.append(alloc, try alloc.dupeZ(u8, "-lc"));
            try out.append(alloc, try alloc.dupeZ(u8, s.command));
        },
        .argv => |a| {
            try out.append(alloc, try alloc.dupeZ(u8, a.application));
            for (a.args) |arg| try out.append(alloc, try alloc.dupeZ(u8, arg));
        },
    }
    return try out.toOwnedSlice(alloc);
}

/// fork/exec with setsid + TIOCSCTTY (own session, process group, and
/// controlling terminal — mirroring portable-pty's pre_exec). The child
/// reports exec failures through a CLOEXEC pipe so spawn errors surface to
/// the parent. Returns the child pid.
fn spawnChild(alloc: std.mem.Allocator, config: *const PtyRunConfig, slave_fd: c_int) !i32 {
    const env = try buildEnvp(alloc, config.env);
    defer {
        for (env.envp) |p| alloc.free(p);
        alloc.free(env.envp);
    }

    const exe_name = switch (config.command) {
        .shell => |s| s.shell orelse "sh",
        .argv => |a| a.application,
    };
    const exe = try resolveExecutable(alloc, exe_name, env.path);
    defer alloc.free(exe);

    const argv_z = try buildArgvZ(alloc, &config.command);
    defer {
        for (argv_z) |a| alloc.free(a);
        alloc.free(argv_z);
    }
    const argv_sentinel = try alloc.allocSentinel(?[*:0]const u8, argv_z.len, null);
    defer alloc.free(argv_sentinel[0..argv_z.len]);
    for (argv_z, 0..) |a, idx| argv_sentinel[idx] = a.ptr;

    const envp_sentinel = try alloc.allocSentinel(?[*:0]const u8, env.envp.len, null);
    defer alloc.free(envp_sentinel[0..env.envp.len]);
    for (env.envp, 0..) |p, idx| envp_sentinel[idx] = p.ptr;

    const exe_z = try alloc.dupeZ(u8, exe);
    defer alloc.free(exe_z);
    const cwd_z = if (config.cwd) |c| try alloc.dupeZ(u8, c) else null;
    defer if (cwd_z) |z| alloc.free(z);

    var errpipe: [2]c_int = undefined;
    if (std.os.linux.pipe2(&errpipe, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;

    const rc = std.os.linux.fork();
    const fork_err = std.os.linux.errno(rc);
    if (fork_err != .SUCCESS) {
        _ = std.os.linux.close(errpipe[0]);
        _ = std.os.linux.close(errpipe[1]);
        return error.ForkFailed;
    }
    if (rc == 0) {
        // ── child: async-signal-safe only ──
        _ = std.os.linux.close(errpipe[0]);
        _ = std.os.linux.dup2(slave_fd, 0);
        _ = std.os.linux.dup2(slave_fd, 1);
        _ = std.os.linux.dup2(slave_fd, 2);
        if (slave_fd > 2) _ = std.os.linux.close(slave_fd);
        _ = std.os.linux.setsid();
        _ = std.os.linux.ioctl(0, TIOCSCTTY, 0);
        if (cwd_z) |z| _ = std.os.linux.chdir(z);
        // Don't leak the addon's fds into the child (Rust close_random_fds).
        _ = std.os.linux.close_range(3, std.math.maxInt(i32), .{ .UNSHARE = false, .CLOEXEC = true });
        const exec_rc = std.os.linux.execve(exe_z.ptr, argv_sentinel.ptr, envp_sentinel.ptr);
        const e = std.os.linux.errno(exec_rc);
        var ebyte: u8 = @intCast(@intFromEnum(e));
        _ = std.os.linux.write(errpipe[1], @ptrCast(&ebyte), 1);
        std.os.linux.exit(127);
    }

    // ── parent ──
    _ = std.os.linux.close(errpipe[1]);
    var ebuf: [1]u8 = undefined;
    const r = std.os.linux.read(errpipe[0], @ptrCast(&ebuf), 1);
    _ = std.os.linux.close(errpipe[0]);
    if (r == 1) return error.SpawnFailed; // child reported exec failure
    return @intCast(rc);
}

fn decodeStatus(status: u32) i32 {
    // portable-pty: signaled → ExitStatus::with_signal → exit_code() == 1.
    if (std.os.linux.W.IFEXITED(status)) return std.os.linux.W.EXITSTATUS(status);
    return 1;
}

fn tryWait(pid: i32) ?i32 {
    var status: u32 = 0;
    const rc = std.os.linux.waitpid(pid, &status, std.os.linux.W.NOHANG);
    if (std.os.linux.errno(rc) != .SUCCESS) return null;
    if (rc == 0) return null;
    return decodeStatus(status);
}

fn waitBlocking(pid: i32) ?i32 {
    var status: u32 = 0;
    const rc = std.os.linux.waitpid(pid, &status, 0);
    if (std.os.linux.errno(rc) != .SUCCESS) return null;
    return decodeStatus(status);
}

fn writeAllFd(fd: c_int, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = std.os.linux.write(fd, bytes.ptr + off, bytes.len - off);
        if (std.os.linux.errno(rc) != .SUCCESS) return;
        if (rc == 0) return;
        off += rc;
    }
}

fn resizePty(fd: c_int, size: Size) void {
    var ws = std.posix.winsize{ .row = size.rows, .col = size.cols, .xpixel = 0, .ypixel = 0 };
    _ = std.os.linux.ioctl(fd, std.os.linux.T.IOCSWINSZ, @intFromPtr(&ws));
}

/// The child is its own session/process-group leader (setsid), so its pid is
/// the pgid; kill(-pgid) reaches the whole tree. Escalation mirrors
/// terminate_pty_processes: pgid TERM, pid TERM, pid KILL (child.kill()),
/// pgid KILL.
fn terminatePtyProcesses(child_pid: i32) void {
    if (child_pid <= 0) return;
    _ = std.os.linux.kill(-child_pid, .TERM);
    _ = std.os.linux.kill(child_pid, .TERM);
    _ = std.os.linux.kill(child_pid, .KILL);
    _ = std.os.linux.kill(-child_pid, .KILL);
}

/// Rust `str::from_utf8` error probing: index of the first invalid byte and
/// the length of the first invalid sequence (null when the tail is an
/// incomplete sequence).
fn scanUtf8(buf: []const u8) struct { valid_up_to: usize, error_len: ?usize } {
    var i: usize = 0;
    while (i < buf.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(buf[i]) catch {
            return .{ .valid_up_to = i, .error_len = 1 };
        };
        if (i + seq_len > buf.len) {
            return .{ .valid_up_to = i, .error_len = null };
        }
        if (std.unicode.utf8Decode(buf[i .. i + seq_len])) |_| {
            i += seq_len;
        } else |_| {
            return .{ .valid_up_to = i, .error_len = seq_len };
        }
    }
    return .{ .valid_up_to = buf.len, .error_len = null };
}

fn emitChunk(q: *Channel(ReaderEvent), bytes: []const u8) void {
    const copy = c_alloc.dupe(u8, bytes) catch return;
    q.push(.{ .chunk = copy });
}

/// Reader thread: block on the master fd, split the byte stream on UTF-8
/// boundaries exactly like pty.rs, and push events into the queue.
fn readerMain(reader_fd: c_int, q: *Channel(ReaderEvent)) void {
    defer _ = std.os.linux.close(reader_fd);
    var buf: [READER_BUF + 4]u8 = undefined;
    var it: usize = 0;
    while (true) {
        const rc = std.os.linux.read(reader_fd, @as([*]u8, @ptrCast(&buf)) + it, READER_BUF - it);
        if (std.os.linux.errno(rc) != .SUCCESS) break;
        const n = rc;
        if (n == 0) break;
        it += n;
        while (it > 0) {
            const pending = buf[0..it];
            const scan = scanUtf8(pending);
            if (scan.valid_up_to == pending.len) {
                emitChunk(q, pending);
                it = 0;
                break;
            }
            if (scan.valid_up_to > 0) {
                emitChunk(q, pending[0..scan.valid_up_to]);
                std.mem.copyForwards(u8, buf[0 .. it - scan.valid_up_to], pending[scan.valid_up_to..]);
                it -= scan.valid_up_to;
            }
            if (scan.error_len) |elen| {
                emitChunk(q, REPLACEMENT);
                std.mem.copyForwards(u8, buf[0 .. it - elen], buf[elen..it]);
                it -= elen;
            } else {
                break; // incomplete tail; read more
            }
        }
    }
    // EOF: flush the tail with utf8_chunks semantics (valid runs + one
    // replacement chunk per invalid run).
    if (it > 0) {
        const tail = buf[0..it];
        var pos: usize = 0;
        while (pos < tail.len) {
            const scan = scanUtf8(tail[pos..]);
            if (scan.valid_up_to > 0) {
                emitChunk(q, tail[pos .. pos + scan.valid_up_to]);
                pos += scan.valid_up_to;
            } else {
                const elen = scan.error_len orelse 1;
                emitChunk(q, REPLACEMENT);
                pos += elen;
            }
        }
    }
    q.push(.done);
}

fn runPtySync(alloc: std.mem.Allocator, args: *const Args) anyerror!PtyRunResult {
    const config = &args.config;

    if (cancelReason(args) != null) return error.Cancelled;

    // ── openpty ──
    var master_fd: c_int = -1;
    var slave_fd: c_int = -1;
    var ws = std.posix.winsize{ .row = config.rows, .col = config.cols, .xpixel = 0, .ypixel = 0 };
    if (linux_c.openpty(&master_fd, &slave_fd, null, null, &ws) != 0) return error.OpenPtyFailed;
    errdefer {
        _ = std.os.linux.close(master_fd);
        _ = std.os.linux.close(slave_fd);
    }
    setCloexec(master_fd);
    setCloexec(slave_fd);

    if (cancelReason(args) != null) return error.Cancelled;

    // ── spawn ──
    const child_pid = try spawnChild(alloc, config, slave_fd);
    slave_fd = -1; // closed by spawnChild's parent side
    args.start_sink.fireEvent(@intCast(child_pid));

    if (cancelReason(args) != null) {
        terminatePtyProcesses(child_pid);
        _ = waitBlocking(child_pid);
        return error.Cancelled;
    }

    // ── reader thread (master is a single fd; the dup is owned by the thread) ──
    const dup_rc = std.os.linux.dup(master_fd);
    if (std.os.linux.errno(dup_rc) != .SUCCESS) return error.DupFailed;
    const reader_fd: c_int = @intCast(dup_rc);
    const reader_q = c_alloc.create(Channel(ReaderEvent)) catch return error.OutOfMemory;
    reader_q.* = .{};
    const reader_thread = std.Thread.spawn(.{}, readerMain, .{ reader_fd, reader_q }) catch {
        _ = std.os.linux.close(reader_fd);
        drainReaderChannel(reader_q);
        reader_q.deinit();
        c_alloc.destroy(reader_q);
        return error.ThreadSpawnFailed;
    };
    var reader_done = false;
    defer {
        if (reader_done) {
            reader_thread.join();
            drainReaderChannel(reader_q);
            reader_q.deinit();
            c_alloc.destroy(reader_q);
        }
        // else: the reader thread is stuck in read(); leave it and its queue
        // alone (pty.rs drops the channel and skips the join the same way).
    }

    // ── main loop ──
    var timed_out = false;
    var cancelled = false;
    var exit_code: ?i32 = null;
    var terminate_requested = false;
    var drain_deadline: ?i128 = null;

    while (exit_code == null or !reader_done) {
        if (!terminate_requested) {
            if (cancelReason(args)) |reason| {
                if (reason == REASON_TIMEOUT) {
                    timed_out = true;
                } else {
                    cancelled = true;
                }
                terminatePtyProcesses(child_pid);
                terminate_requested = true;
                drain_deadline = nowNs() + POST_CANCEL_DRAIN_NS;
            }
        }

        var ci: usize = 0;
        while (ci < CONTROL_MESSAGES_PER_TICK) : (ci += 1) {
            const msg = args.control_channel.tryPop() orelse break;
            switch (msg) {
                .input => |data| {
                    writeAllFd(master_fd, data);
                    c_alloc.free(data);
                },
                .resize => |size| resizePty(master_fd, size),
                .kill => {
                    cancelled = true;
                    if (!terminate_requested) {
                        terminatePtyProcesses(child_pid);
                        terminate_requested = true;
                        drain_deadline = nowNs() + POST_CANCEL_DRAIN_NS;
                    }
                },
            }
        }

        var ri: usize = 0;
        while (ri < READER_EVENTS_PER_TICK) : (ri += 1) {
            const ev = reader_q.tryPop() orelse break;
            switch (ev) {
                .chunk => |bytes| args.chunk_sink.fire(bytes),
                .done => {
                    reader_done = true;
                    break;
                },
            }
        }

        if (exit_code == null) {
            if (tryWait(child_pid)) |code| {
                exit_code = code;
                if (!reader_done and drain_deadline == null) {
                    drain_deadline = nowNs() + POST_EXIT_DRAIN_NS;
                }
            }
        }

        if (drain_deadline) |d| {
            if (nowNs() >= d) break;
        }

        if (exit_code == null or !reader_done) {
            var wait_ns: i128 = POLL_NS;
            if (drain_deadline) |d| {
                const remaining = d - nowNs();
                wait_ns = if (remaining < 0) 0 else @min(remaining, POLL_NS);
            }
            const ev = reader_q.popTimeoutNs(@intCast(wait_ns));
            if (ev) |e| {
                switch (e) {
                    .chunk => |bytes| args.chunk_sink.fire(bytes),
                    .done => reader_done = true,
                }
            }
        }
    }

    // ── final wait ──
    if (exit_code == null) {
        if (terminate_requested) {
            if (tryWait(child_pid)) |code| exit_code = code;
        } else {
            exit_code = waitBlocking(child_pid);
        }
    }

    // ── teardown ──
    _ = std.os.linux.close(master_fd); // Step 1: close the writer side
    master_fd = -1;

    if (!reader_done) {
        // Step 2: final drain (50ms on POSIX).
        const final_deadline = nowNs() + FINAL_READER_DRAIN_NS;
        while (nowNs() < final_deadline) {
            var wait_ns = final_deadline - nowNs();
            if (wait_ns < 0) wait_ns = 0;
            if (wait_ns > 5 * std.time.ns_per_ms) wait_ns = 5 * std.time.ns_per_ms;
            if (reader_q.popTimeoutNs(@intCast(wait_ns))) |e| {
                switch (e) {
                    .chunk => |bytes| args.chunk_sink.fire(bytes),
                    .done => {
                        reader_done = true;
                        break;
                    },
                }
            }
        }
    }

    // Step 3: master fd already closed; Step 4 (join) in the defer above.

    return .{ .exit_code = exit_code, .cancelled = cancelled, .timed_out = timed_out };
}

// ───────────────────────────────────────────────────────────────────────────
// N-API class surface
// ───────────────────────────────────────────────────────────────────────────

fn getThis(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    var this: napi.napi_value = undefined;
    var argc: usize = 0;
    try napi.check(env, napi.napi_get_cb_info(env, info, &argc, null, &this, null));
    return this;
}

fn finalizeSession(_: napi.napi_env, data: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    const state: *SessionState = @ptrCast(@alignCast(data orelse return));
    state.release();
}

fn ptySessionCtor(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    var this: napi.napi_value = undefined;
    var argc: usize = 0;
    _ = napi.napi_get_cb_info(env, info, &argc, null, &this, null);
    const state = c_alloc.create(SessionState) catch {
        _ = napi.napi_throw_error(env, null, "out of memory");
        return napi.nullValue();
    };
    state.* = .{};
    // Wrap the engine-created instance (it already carries the class
    // prototype, so the methods resolve on it). Returning `this` makes
    // `new PtySession()` yield the wrapped instance on Node and Bun alike.
    if (napi.napi_wrap(env, this, state, finalizeSession, null, null) != .ok) {
        c_alloc.destroy(state);
        return napi.nullValue();
    }
    return this;
}

fn startMethod(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return task.runAsync(env, info, Args, Result, buildStart, execute, complete);
}

fn startArgvMethod(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return task.runAsync(env, info, Args, Result, buildStartArgv, execute, complete);
}

fn returnUndefined(env: napi.napi_env) napi.napi_value {
    var und: napi.napi_value = undefined;
    _ = napi.napi_get_undefined(env, &und);
    return und;
}

fn sendControl(env: napi.napi_env, session: *SessionState, msg: ControlMessage) !void {
    const ch = session.core orelse {
        _ = napi.napi_throw_error(env, null, "PTY session is not running");
        return error.Thrown;
    };
    ch.push(msg);
}

fn writeMethod(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    const argv = napi.args(env, info, 1) catch return napi.nullValue();
    const session = unwrapSession(env, getThis(env, info) catch return napi.nullValue()) catch return napi.nullValue();
    const data = napi.getString(env, argv[0], c_alloc) catch return napi.nullValue();
    defer c_alloc.free(data);
    const copy = c_alloc.dupe(u8, data) catch {
        _ = napi.napi_throw_error(env, null, "out of memory");
        return napi.nullValue();
    };
    sendControl(env, session, .{ .input = copy }) catch {
        c_alloc.free(copy);
        return napi.nullValue();
    };
    return returnUndefined(env);
}

fn resizeMethod(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    const argv = napi.args(env, info, 2) catch return napi.nullValue();
    const session = unwrapSession(env, getThis(env, info) catch return napi.nullValue()) catch return napi.nullValue();
    const cols = napi.getU32(env, argv[0]) catch return napi.nullValue();
    const rows = napi.getU32(env, argv[1]) catch return napi.nullValue();
    sendControl(env, session, .{ .resize = .{
        .cols = @intCast(std.math.clamp(cols, 20, 400)),
        .rows = @intCast(std.math.clamp(rows, 5, 200)),
    } }) catch return napi.nullValue();
    return returnUndefined(env);
}

fn killMethod(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    const session = unwrapSession(env, getThis(env, info) catch return napi.nullValue()) catch return napi.nullValue();
    sendControl(env, session, .kill) catch return napi.nullValue();
    return returnUndefined(env);
}

/// Register the `PtySession` class on the module exports.
pub fn register(env: napi.napi_env, exports: napi.napi_value) void {
    var ctor: napi.napi_value = undefined;
    if (napi.napi_create_function(env, "PtySession", napi.NAPI_AUTO_LENGTH, ptySessionCtor, null, &ctor) != .ok) return;
    var proto: napi.napi_value = undefined;
    if (napi.napi_create_object(env, &proto) != .ok) return;
    const props = [_]napi.napi_property_descriptor{
        .{ .utf8name = "start", .name = null, .method = startMethod, .getter = null, .setter = null, .value = null, .attributes = .none, .data = null },
        .{ .utf8name = "startArgv", .name = null, .method = startArgvMethod, .getter = null, .setter = null, .value = null, .attributes = .none, .data = null },
        .{ .utf8name = "write", .name = null, .method = writeMethod, .getter = null, .setter = null, .value = null, .attributes = .none, .data = null },
        .{ .utf8name = "resize", .name = null, .method = resizeMethod, .getter = null, .setter = null, .value = null, .attributes = .none, .data = null },
        .{ .utf8name = "kill", .name = null, .method = killMethod, .getter = null, .setter = null, .value = null, .attributes = .none, .data = null },
    };
    _ = napi.napi_define_properties(env, proto, props.len, &props);
    _ = napi.napi_set_named_property(env, ctor, "prototype", proto);
    _ = napi.napi_set_named_property(env, exports, "PtySession", ctor);
}

// ═══════════════════════════════════════════════════════════════════════════
// Tests (Linux only) — exercise runPtySync with in-process sinks and a real
// child, no JS host required.
// ═══════════════════════════════════════════════════════════════════════════

const TestSink = struct {
    mutex: MutexImpl = .{},
    cond: CondImpl = .{},
    chunks: std.ArrayListUnmanaged([]const u8) = .empty,
    pid: ?u32 = null,

    fn emitChunkFn(ctx: ?*anyopaque, owned: []u8) void {
        const sink: *TestSink = @ptrCast(@alignCast(ctx.?));
        sink.mutex.lock();
        defer sink.mutex.unlock();
        const copy = c_alloc.dupe(u8, owned) catch {
            c_alloc.free(owned);
            return;
        };
        c_alloc.free(owned);
        sink.chunks.append(c_alloc, copy) catch {
            c_alloc.free(copy);
            return;
        };
        sink.cond.signal();
    }

    fn fireStartFn(ctx: ?*anyopaque, pid: u32) void {
        const sink: *TestSink = @ptrCast(@alignCast(ctx.?));
        sink.mutex.lock();
        sink.pid = pid;
        sink.mutex.unlock();
    }

    fn joined(self: *TestSink, alloc: std.mem.Allocator) ![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        var total: usize = 0;
        for (self.chunks.items) |c| total += c.len;
        const out = try alloc.alloc(u8, total);
        var off: usize = 0;
        for (self.chunks.items) |c| {
            @memcpy(out[off .. off + c.len], c);
            off += c.len;
        }
        return out;
    }

    fn deinit(self: *TestSink) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.chunks.items) |c| c_alloc.free(c);
        self.chunks.deinit(c_alloc);
    }
};

const TestSpec = struct {
    shell_cmd: ?[]const u8 = null,
    app: ?[]const u8 = null,
    app_args: []const []const u8 = &.{},
    timeout_ms: ?u32 = null,
};

fn buildTestArgs(spec: TestSpec, sink: *TestSink) !Args {
    const session = try c_alloc.create(SessionState);
    session.* = .{ .refs = 2 }; // "JS object" + run ref (released by deinit)
    errdefer c_alloc.destroy(session);

    const channel = try c_alloc.create(Channel(ControlMessage));
    channel.* = .{};
    errdefer {
        drainControlChannel(channel);
        channel.deinit();
        c_alloc.destroy(channel);
    }

    const cancel_state = try c_alloc.create(CancelState);
    cancel_state.* = .{};
    errdefer c_alloc.destroy(cancel_state);

    var command: PtyCommand = undefined;
    if (spec.shell_cmd) |cmd| {
        command = .{ .shell = .{ .command = try c_alloc.dupe(u8, cmd), .shell = null } };
    } else {
        var arg_list: std.ArrayListUnmanaged([]const u8) = .empty;
        for (spec.app_args) |a| try arg_list.append(c_alloc, try c_alloc.dupe(u8, a));
        command = .{ .argv = .{ .application = try c_alloc.dupe(u8, spec.app.?), .args = try arg_list.toOwnedSlice(c_alloc) } };
    }
    const config = PtyRunConfig{ .command = command, .cwd = null, .env = null, .cols = 120, .rows = 40 };

    const deadline_ns: ?i128 = if (spec.timeout_ms) |ms| nowNs() + @as(i128, ms) * std.time.ns_per_ms else null;

    return .{
        .session = session,
        .config = config,
        .deadline_ns = deadline_ns,
        .cancel_state = cancel_state,
        .chunk_tsfn = null,
        .start_tsfn = null,
        .signal_ref = null,
        .listener_attached = false,
        .control_channel = channel,
        .chunk_sink = .{ .ctx = @ptrCast(sink), .emit = TestSink.emitChunkFn },
        .start_sink = .{ .ctx = @ptrCast(sink), .fire = TestSink.fireStartFn },
    };
}

const PushSpec = union(enum) {
    input: []const u8,
    resize: Size,
    kill,
};

fn pushAfter(ch: *Channel(ControlMessage), delay_ns: u64, msg: PushSpec) void {
    _ = std.c.nanosleep(&.{ .sec = @intCast(@divFloor(@as(i128, delay_ns), std.time.ns_per_s)), .nsec = @intCast(@mod(@as(i128, delay_ns), std.time.ns_per_s)) }, null);
    switch (msg) {
        .input => |data| {
            const copy = c_alloc.dupe(u8, data) catch return;
            ch.push(.{ .input = copy });
        },
        .resize => |size| ch.push(.{ .resize = size }),
        .kill => ch.push(.kill),
    }
}

test "pty: sh -lc \"echo hi\" streams a chunk, exits 0" {
    if (comptime os != .linux) return error.SkipZigTest;
    const alloc = c_alloc;
    var sink = TestSink{};
    defer sink.deinit();
    var args = try buildTestArgs(.{ .shell_cmd = "echo hi" }, &sink);
    defer {
        args.session.release(); // drop the test's extra "JS" ref
        args.deinit(alloc);
    }
    const result = try runPtySync(alloc, &args);
    try std.testing.expectEqual(@as(?i32, 0), result.exit_code);
    try std.testing.expect(!result.cancelled);
    try std.testing.expect(!result.timed_out);
    try std.testing.expect(sink.pid != null and sink.pid.? > 0);
    const all = try sink.joined(alloc);
    defer alloc.free(all);
    try std.testing.expect(std.mem.indexOf(u8, all, "hi") != null);
}

test "pty: write() echoes in an interactive cat" {
    if (comptime os != .linux) return error.SkipZigTest;
    const alloc = c_alloc;
    var sink = TestSink{};
    defer sink.deinit();
    var args = try buildTestArgs(.{ .app = "cat", .app_args = &.{} }, &sink);
    defer {
        args.session.release();
        args.deinit(alloc);
    }
    const pusher = try std.Thread.spawn(.{}, struct {
        fn run(ch: *Channel(ControlMessage)) void {
            pushAfter(ch, 300 * std.time.ns_per_ms, .{ .input = "hello\r" });
            pushAfter(ch, 300 * std.time.ns_per_ms, .{ .input = "\x04" });
        }
    }.run, .{args.control_channel});
    defer pusher.join();

    const result = try runPtySync(alloc, &args);
    try std.testing.expectEqual(@as(?i32, 0), result.exit_code);
    try std.testing.expect(!result.cancelled);
    try std.testing.expect(!result.timed_out);
    const all = try sink.joined(alloc);
    defer alloc.free(all);
    // The tty echoes the typed line and cat echoes it again.
    try std.testing.expect(std.mem.indexOf(u8, all, "hello") != null);
}

test "pty: resize does not crash" {
    if (comptime os != .linux) return error.SkipZigTest;
    const alloc = c_alloc;
    var sink = TestSink{};
    defer sink.deinit();
    var args = try buildTestArgs(.{ .app = "sleep", .app_args = &.{"5"} }, &sink);
    defer {
        args.session.release();
        args.deinit(alloc);
    }
    const pusher = try std.Thread.spawn(.{}, struct {
        fn run(ch: *Channel(ControlMessage)) void {
            pushAfter(ch, 200 * std.time.ns_per_ms, .{ .resize = .{ .cols = 100, .rows = 50 } });
            pushAfter(ch, 200 * std.time.ns_per_ms, .kill);
        }
    }.run, .{args.control_channel});
    defer pusher.join();

    const result = try runPtySync(alloc, &args);
    try std.testing.expect(result.cancelled);
    try std.testing.expect(!result.timed_out);
}

test "pty: timeoutMs kills and sets timedOut" {
    if (comptime os != .linux) return error.SkipZigTest;
    const alloc = c_alloc;
    var sink = TestSink{};
    defer sink.deinit();
    var args = try buildTestArgs(.{ .app = "sleep", .app_args = &.{"5"}, .timeout_ms = 200 }, &sink);
    defer {
        args.session.release();
        args.deinit(alloc);
    }
    const result = try runPtySync(alloc, &args);
    try std.testing.expect(result.timed_out);
    try std.testing.expect(!result.cancelled);
    // SIGTERM-killed → portable-pty reports exit code 1.
    try std.testing.expectEqual(@as(?i32, 1), result.exit_code);
}

test "pty: kill() marks cancelled" {
    if (comptime os != .linux) return error.SkipZigTest;
    const alloc = c_alloc;
    var sink = TestSink{};
    defer sink.deinit();
    var args = try buildTestArgs(.{ .app = "sleep", .app_args = &.{"5"} }, &sink);
    defer {
        args.session.release();
        args.deinit(alloc);
    }
    const pusher = try std.Thread.spawn(.{}, struct {
        fn run(ch: *Channel(ControlMessage)) void {
            pushAfter(ch, 200 * std.time.ns_per_ms, .kill);
        }
    }.run, .{args.control_channel});
    defer pusher.join();

    const result = try runPtySync(alloc, &args);
    try std.testing.expect(result.cancelled);
    try std.testing.expect(!result.timed_out);
    try std.testing.expectEqual(@as(?i32, 1), result.exit_code);
}

test "pty: setup cancellation rejects before openpty" {
    if (comptime os != .linux) return error.SkipZigTest;
    const alloc = c_alloc;
    var sink = TestSink{};
    defer sink.deinit();
    var args = try buildTestArgs(.{ .shell_cmd = "echo hi" }, &sink);
    defer {
        args.session.release();
        args.deinit(alloc);
    }
    args.deadline_ns = nowNs() - 1; // already expired
    try std.testing.expectError(error.Cancelled, runPtySync(alloc, &args));
}
