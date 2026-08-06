//! Async helper for pi_natives — the stable API every wave-1b module
//! (pty / ps / glob / iso / snapcompact) codes against for promise-returning
//! exports.
//!
//! `runAsync` turns a blocking worker callback + a JS-value builder into a
//! function that returns a JS Promise. The heavy work runs on a libuv worker
//! thread (napi async work), the result is materialized on the main thread,
//! and the promise settles exactly once — resolved with the built value or
//! rejected with a JS `Error` whose `.message` is the Zig error name.
//!
//! ┌─────────────── main thread ───────────────┐   ┌── worker thread ──┐
//! │ JS call → build(env,info,alloc) → T       │   │ execute(alloc, T) │
//! │         → create promise + async work     │──▶│ (blocking work,   │
//! │         → return promise                  │   │  no napi calls)   │
//! │ complete(env, *Result) → resolve/reject   │◀──┘                   │
//! └───────────────────────────────────────────┘
//!
//! Allocations (args, result, and the internal context) come from
//! `std.heap.c_allocator` and are freed on every path — success, execute
//! error, complete error, and cancellation. No leaks, no pooling: one async
//! work per call, deleted in the complete callback.
//!
//! ────────────────────────────────────────────────────────────────────────
//! API contract (module authors: code against THIS)
//! ────────────────────────────────────────────────────────────────────────
//! ```
//! pub fn runAsync(
//!     env: napi.napi_env,
//!     info: napi.napi_callback_info,
//!     comptime T: type,        // args struct, built on the main thread
//!     comptime Result: type,   // execute's return value
//!     comptime build:    fn (env: napi.napi_env, info: napi.napi_callback_info,
//!                            alloc: std.mem.Allocator) anyerror!T,
//!     comptime execute:  fn (alloc: std.mem.Allocator, args: *const T) anyerror!Result,
//!     comptime complete: fn (env: napi.napi_env, result: *Result) anyerror!napi_value,
//! ) napi_value
//! ```
//!
//! Callbacks:
//! - `build`   — main thread. Converts the JS call args into the owned args
//!   struct `T`, allocating from `alloc` (== `std.heap.c_allocator`). Use
//!   `napi.args(env, info, N)` for argument count validation — it throws the
//!   same "too few arguments" TypeError as every other pi_natives export. On
//!   ANY error, `build` must leave a pending JS exception (`napi.check`,
//!   `napi.throw_*`, or `args` all do); `runAsync` then returns null and the
//!   host surfaces the exception.
//! - `execute`  — worker thread. Blocking work only; MUST NOT call any
//!   napi_* function (the env is not usable there). Returns `Result`,
//!   allocating from `alloc` as needed, or an error.
//! - `complete` — main thread. Builds the JS value from `result` and returns
//!   it (it becomes the promise's resolution). Must NOT free `result`'s
//!   owned data — the machinery frees it.
//!
//! Ownership / deinit:
//! - `T` MAY declare `pub fn deinit(self: *const T, alloc: std.mem.Allocator) void`;
//!   it is called after `complete` returns, and on the execute-error path.
//! - `Result` MAY declare the same `deinit`; it is called after `complete`
//!   returns (only when execute succeeded).
//! - If a struct owns nothing, omit `deinit` entirely (scalars, void, ...).
//! - Do NOT transfer ownership between `args` and `result` (each is freed
//!   exactly once).
//!
//! Error semantics:
//! - `execute` returns `error.X`      → promise rejects with a JS `Error`
//!   whose `.message` is `"X"` (e.g. `error.InvalidInput` → "InvalidInput").
//! - `complete` fails (napi error)   → same rejection instead of leaking.
//! - Work cancelled (never in normal use) → rejects with "cancelled".
//!
//! ────────────────────────────────────────────────────────────────────────
//! Usage example — full async export (copy for wave-1b modules):
//! ```
//! const napi = @import("napi.zig");
//! const task = @import("task.zig");
//!
//! const Args = struct {
//!     input: []const u8, // owned
//!
//!     pub fn deinit(self: *const Args, alloc: std.mem.Allocator) void {
//!         alloc.free(self.input);
//!     }
//! };
//!
//! const Result = struct {
//!     reversed: []const u8, // owned
//!
//!     pub fn deinit(self: *const Result, alloc: std.mem.Allocator) void {
//!         alloc.free(self.reversed);
//!     }
//! };
//!
//! fn buildArgs(env: napi.napi_env, info: napi.napi_callback_info, alloc: std.mem.Allocator) anyerror!Args {
//!     const argv = try napi.args(env, info, 1); // throws TypeError on missing args
//!     return .{ .input = try napi.getString(env, argv[0], alloc) };
//! }
//!
//! fn runBlocking(alloc: std.mem.Allocator, args: *const Args) anyerror!Result {
//!     _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 30_000_000 }, null); // blocking work...
//!     const reversed = try alloc.alloc(u8, args.input.len);
//!     for (args.input, 0..) |c, i| reversed[args.input.len - 1 - i] = c;
//!     return .{ .reversed = reversed };
//! }
//!
//! fn runComplete(env: napi.napi_env, result: *Result) anyerror!napi_value {
//!     return napi.createString(env, result.reversed);
//! }
//!
//! pub fn reverseAsync(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
//!     return task.runAsync(env, info, Args, Result, buildArgs, runBlocking, runComplete);
//! }
//! ```

const std = @import("std");
const napi = @import("napi.zig");

/// Per-call state, heap-allocated on the main thread, passed to the async
/// work as its `data` pointer, freed in the complete callback.
fn Ctx(comptime T: type, comptime Result: type) type {
    return struct {
        deferred: napi.napi_deferred,
        work: napi.napi_async_work,
        args: T,
        result: Result,
        /// Set by the execute trampoline: null on success, else the error.
        err: ?anyerror = null,
    };
}

fn reject(env: napi.napi_env, deferred: napi.napi_deferred, msg: []const u8) void {
    // Build a JS `Error` whose .message is `msg`; the deferred is settled
    // best-effort (a failure here means the host is already unwinding).
    const err_value = napi.createString(env, msg) catch return;
    var err: napi.napi_value = undefined;
    if (napi.napi_create_error(env, null, err_value, &err) != .ok) return;
    _ = napi.napi_reject_deferred(env, deferred, err);
}

/// N-API execute callback (worker thread): run `execute`, record the result
/// or the error in the context. No napi calls here.
fn executeCb(
    comptime T: type,
    comptime Result: type,
    comptime execute: anytype,
) napi.napi_async_execute_callback {
    return struct {
        fn cb(_: napi.napi_env, data: ?*anyopaque) callconv(.c) void {
            const ctx: *Ctx(T, Result) = @ptrCast(@alignCast(data.?));
            ctx.err = if (execute(std.heap.c_allocator, &ctx.args)) |res| blk: {
                ctx.result = res;
                break :blk null;
            } else |e| e;
        }
    }.cb;
}

/// N-API complete callback (main thread): settle the promise, then free
/// args/result/context and delete the async work — on every path.
fn completeCb(
    comptime T: type,
    comptime Result: type,
    comptime complete: anytype,
) napi.napi_async_complete_callback {
    return struct {
        fn cb(env: napi.napi_env, status: napi.napi_status, data: ?*anyopaque) callconv(.c) void {
            const ctx: *Ctx(T, Result) = @ptrCast(@alignCast(data.?));
            const alloc = std.heap.c_allocator;

            // Cleanup runs no matter what: free args, context, and the
            // async work itself. `Result` is only deinitialized when
            // execute actually produced one (see below).
            defer alloc.destroy(ctx);
            defer if (@hasDecl(T, "deinit")) ctx.args.deinit(alloc);
            defer _ = napi.napi_delete_async_work(env, ctx.work);

            if (status != .ok) { // cancelled (never in normal use)
                reject(env, ctx.deferred, "cancelled");
                return;
            }
            if (ctx.err) |e| {
                reject(env, ctx.deferred, @errorName(e));
                return;
            }
            const value = complete(env, &ctx.result) catch |e| {
                reject(env, ctx.deferred, @errorName(e));
                return;
            };
            // `Result` is valid only from here on; free it after the JS
            // value is built (createString & co. copy their input).
            defer if (@hasDecl(Result, "deinit")) ctx.result.deinit(alloc);
            _ = napi.napi_resolve_deferred(env, ctx.deferred, value);
        }
    }.cb;
}

/// Run an async export: builds `T` from the JS call args on the main thread,
/// executes blocking work on a libuv worker thread, materializes the result
/// on the main thread, and settles a promise. See the file header for the
/// full contract, error semantics, and a copy-paste usage example.
pub fn runAsync(
    env: napi.napi_env,
    info: napi.napi_callback_info,
    comptime T: type,
    comptime Result: type,
    comptime build: anytype,
    comptime execute: anytype,
    comptime complete: anytype,
) napi.napi_value {
    const alloc = std.heap.c_allocator;

    // 1. Build the args struct on the main thread. `build` throws the JS
    //    error (e.g. "too few arguments") on failure; return null and let
    //    the host surface the pending exception.
    const args = build(env, info, alloc) catch return napi.nullValue();

    const ctx = alloc.create(Ctx(T, Result)) catch {
        if (@hasDecl(T, "deinit")) args.deinit(alloc);
        _ = napi.napi_throw_error(env, null, "out of memory");
        return napi.nullValue();
    };
    ctx.args = args;

    // 2. Create the promise up front so every later failure can reject it.
    var promise: napi.napi_value = undefined;
    var deferred: napi.napi_deferred = undefined;
    if (napi.napi_create_promise(env, &deferred, &promise) != .ok) {
        if (@hasDecl(T, "deinit")) ctx.args.deinit(alloc);
        alloc.destroy(ctx);
        _ = napi.napi_throw_error(env, null, "napi_create_promise failed");
        return napi.nullValue();
    }
    ctx.deferred = deferred;

    // 3. Create and queue the async work; the complete callback owns all
    //    subsequent cleanup (including napi_delete_async_work).
    var resource_name: napi.napi_value = undefined;
    if (napi.napi_create_string_utf8(env, "pi_natives_async_work", "pi_natives_async_work".len, &resource_name) != .ok) {
        reject(env, deferred, "napi_create_string_utf8 failed");
        if (@hasDecl(T, "deinit")) ctx.args.deinit(alloc);
        alloc.destroy(ctx);
        return promise;
    }
    var work: napi.napi_async_work = undefined;
    if (napi.napi_create_async_work(
        env,
        null,
        resource_name,
        executeCb(T, Result, execute),
        completeCb(T, Result, complete),
        ctx,
        &work,
    ) != .ok) {
        reject(env, deferred, "napi_create_async_work failed");
        if (@hasDecl(T, "deinit")) ctx.args.deinit(alloc);
        alloc.destroy(ctx);
        return promise;
    }
    ctx.work = work;

    if (napi.napi_queue_async_work(env, work) != .ok) {
        // Never queued: the complete callback won't run, so clean up here.
        reject(env, deferred, "napi_queue_async_work failed");
        _ = napi.napi_delete_async_work(env, work);
        if (@hasDecl(T, "deinit")) ctx.args.deinit(alloc);
        alloc.destroy(ctx);
        return promise;
    }
    return promise;
}

// --- Unit tests (no host env needed) ---

const TestArgs = struct {
    x: u32,
    owned: []const u8,

    pub fn deinit(self: *const TestArgs, alloc: std.mem.Allocator) void {
        alloc.free(self.owned);
    }
};

const TestResult = struct {
    doubled: u32,
};

fn testExecute(alloc: std.mem.Allocator, args: *const TestArgs) anyerror!TestResult {
    _ = alloc;
    return .{ .doubled = args.x * 2 };
}

fn testExecuteError(alloc: std.mem.Allocator, args: *const TestArgs) anyerror!TestResult {
    _ = alloc;
    _ = args;
    return error.NotAnInteger;
}

test "execute trampoline stores result and clears err" {
    const ctx = try std.heap.c_allocator.create(Ctx(TestArgs, TestResult));
    defer std.heap.c_allocator.destroy(ctx);
    ctx.args = .{ .x = 21, .owned = try std.heap.c_allocator.dupe(u8, "probe") };
    defer ctx.args.deinit(std.heap.c_allocator);

    executeCb(TestArgs, TestResult, testExecute)(undefined, ctx);
    try std.testing.expectEqual(@as(?anyerror, null), ctx.err);
    try std.testing.expectEqual(@as(u32, 42), ctx.result.doubled);
}

test "execute trampoline records error without touching result" {
    const ctx = try std.heap.c_allocator.create(Ctx(TestArgs, TestResult));
    defer std.heap.c_allocator.destroy(ctx);
    ctx.args = .{ .x = 1, .owned = try std.heap.c_allocator.dupe(u8, "probe") };
    defer ctx.args.deinit(std.heap.c_allocator);

    executeCb(TestArgs, TestResult, testExecuteError)(undefined, ctx);
    try std.testing.expectEqual(error.NotAnInteger, ctx.err.?);
}

test "error names surface verbatim as rejection messages" {
    try std.testing.expectEqualStrings("NotAnInteger", @errorName(error.NotAnInteger));
    try std.testing.expectEqualStrings("OutOfMemory", @errorName(error.OutOfMemory));
}

// ═══════════════════════════════════════════════════════════════════════════
// runAsyncReject — custom-message rejection variant
// ═══════════════════════════════════════════════════════════════════════════
//
// `runAsync` settles the promise with the bare Zig error name on failure,
// which is not enough for exports whose contract demands a specific JS
// message (e.g. the iso module's `ISO_UNAVAILABLE: ...` prefix). This
// variant lets `execute` return a tagged result that either carries the
// success payload or an owned rejection message:
//
//   Result = union(enum) { ok: V, reject: []const u8 }
//
// - `execute(alloc, args)` returns `anyerror!Result`; a `.reject` message
//   (allocated from `alloc`, freed by the machinery after rejection) becomes
//   the exact promise rejection message.
// - Any other `execute` error falls back to the bare error name, exactly
//   like `runAsync`.
// - `complete(env, *V)` receives the `.ok` payload and builds the resolved
//   value. Ownership rules are otherwise identical to `runAsync` (`T` and
//   `V` may declare `deinit`; both are freed exactly once).

fn CtxMsg(comptime T: type, comptime Result: type) type {
    return struct {
        deferred: napi.napi_deferred,
        work: napi.napi_async_work,
        args: T,
        result: Result,
        err: ?anyerror = null,
    };
}

fn executeMsgCb(
    comptime T: type,
    comptime Result: type,
    comptime execute: anytype,
) napi.napi_async_execute_callback {
    return struct {
        fn cb(_: napi.napi_env, data: ?*anyopaque) callconv(.c) void {
            const ctx: *CtxMsg(T, Result) = @ptrCast(@alignCast(data.?));
            ctx.err = if (execute(std.heap.c_allocator, &ctx.args)) |res| blk: {
                ctx.result = res;
                break :blk null;
            } else |e| e;
        }
    }.cb;
}

fn completeMsgCb(
    comptime T: type,
    comptime V: type,
    comptime Result: type,
    comptime complete: anytype,
) napi.napi_async_complete_callback {
    return struct {
        fn cb(env: napi.napi_env, status: napi.napi_status, data: ?*anyopaque) callconv(.c) void {
            const ctx: *CtxMsg(T, Result) = @ptrCast(@alignCast(data.?));
            const alloc = std.heap.c_allocator;

            defer alloc.destroy(ctx);
            defer if (@hasDecl(T, "deinit")) ctx.args.deinit(alloc);
            defer _ = napi.napi_delete_async_work(env, ctx.work);

            if (status != .ok) { // cancelled (never in normal use)
                reject(env, ctx.deferred, "cancelled");
                return;
            }
            if (ctx.err) |e| {
                reject(env, ctx.deferred, @errorName(e));
                return;
            }
            switch (ctx.result) {
                .reject => |msg| {
                    reject(env, ctx.deferred, msg);
                    alloc.free(msg);
                    return;
                },
                .ok => |*v| {
                    const value = complete(env, v) catch |e| {
                        reject(env, ctx.deferred, @errorName(e));
                        return;
                    };
                    defer if (comptime V != void) {
                        if (@hasDecl(V, "deinit")) v.deinit(alloc);
                    };
                    _ = napi.napi_resolve_deferred(env, ctx.deferred, value);
                },
            }
        }
    }.cb;
}

/// `runAsync` with custom rejection messages — see the section header above.
/// `execute` returns `anyerror!Result` where `Result` is a caller-defined
/// `union(enum) { ok: V, reject: []const u8 }` (the exact named type is
/// passed as `Result` so both sides share one type identity);
/// `complete` receives `*V` (the `.ok` payload).
pub fn runAsyncReject(
    env: napi.napi_env,
    info: napi.napi_callback_info,
    comptime T: type,
    comptime V: type,
    comptime Result: type,
    comptime build: anytype,
    comptime execute: anytype,
    comptime complete: anytype,
) napi.napi_value {
    const alloc = std.heap.c_allocator;

    const args = build(env, info, alloc) catch return napi.nullValue();

    const ctx = alloc.create(CtxMsg(T, Result)) catch {
        if (@hasDecl(T, "deinit")) args.deinit(alloc);
        _ = napi.napi_throw_error(env, null, "out of memory");
        return napi.nullValue();
    };
    ctx.args = args;

    var promise: napi.napi_value = undefined;
    var deferred: napi.napi_deferred = undefined;
    if (napi.napi_create_promise(env, &deferred, &promise) != .ok) {
        if (@hasDecl(T, "deinit")) ctx.args.deinit(alloc);
        alloc.destroy(ctx);
        _ = napi.napi_throw_error(env, null, "napi_create_promise failed");
        return napi.nullValue();
    }
    ctx.deferred = deferred;

    var resource_name: napi.napi_value = undefined;
    if (napi.napi_create_string_utf8(env, "pi_natives_async_work", "pi_natives_async_work".len, &resource_name) != .ok) {
        reject(env, deferred, "napi_create_string_utf8 failed");
        if (@hasDecl(T, "deinit")) ctx.args.deinit(alloc);
        alloc.destroy(ctx);
        return promise;
    }
    var work: napi.napi_async_work = undefined;
    if (napi.napi_create_async_work(
        env,
        null,
        resource_name,
        executeMsgCb(T, Result, execute),
        completeMsgCb(T, V, Result, complete),
        ctx,
        &work,
    ) != .ok) {
        reject(env, deferred, "napi_create_async_work failed");
        if (@hasDecl(T, "deinit")) ctx.args.deinit(alloc);
        alloc.destroy(ctx);
        return promise;
    }
    ctx.work = work;

    if (napi.napi_queue_async_work(env, work) != .ok) {
        reject(env, deferred, "napi_queue_async_work failed");
        _ = napi.napi_delete_async_work(env, work);
        if (@hasDecl(T, "deinit")) ctx.args.deinit(alloc);
        alloc.destroy(ctx);
        return promise;
    }
    return promise;
}

// --- runAsyncReject unit tests ---

const TestMsgResult = union(enum) { ok: void, reject: []const u8 };

fn testMsgExecute(alloc: std.mem.Allocator, args: *const TestArgs) anyerror!TestMsgResult {
    if (args.x == 7) return .{ .reject = try alloc.dupe(u8, "ISO_UNAVAILABLE: nope") };
    return .ok;
}

test "runAsyncReject machinery records ok and reject results" {
    const ctx = try std.heap.c_allocator.create(CtxMsg(TestArgs, TestMsgResult));
    defer std.heap.c_allocator.destroy(ctx);
    ctx.args = .{ .x = 7, .owned = try std.heap.c_allocator.dupe(u8, "probe") };
    defer ctx.args.deinit(std.heap.c_allocator);

    executeMsgCb(TestArgs, TestMsgResult, testMsgExecute)(undefined, ctx);
    try std.testing.expectEqual(@as(?anyerror, null), ctx.err);
    try std.testing.expectEqualStrings("ISO_UNAVAILABLE: nope", ctx.result.reject);

    const ctx2 = try std.heap.c_allocator.create(CtxMsg(TestArgs, TestMsgResult));
    defer std.heap.c_allocator.destroy(ctx2);
    ctx2.args = .{ .x = 1, .owned = try std.heap.c_allocator.dupe(u8, "probe") };
    defer ctx2.args.deinit(std.heap.c_allocator);

    executeMsgCb(TestArgs, TestMsgResult, testMsgExecute)(undefined, ctx2);
    try std.testing.expectEqual(@as(?anyerror, null), ctx2.err);
    try std.testing.expect(ctx2.result == .ok);
}

// ═══════════════════════════════════════════════════════════════════════════
// runAsyncSettle — main-thread settle variant (resolve or reject)
// ═══════════════════════════════════════════════════════════════════════════
//
// `runAsyncReject` decides the rejection message on the worker thread, which
// does not cover messages that need main-thread state — e.g. the snapcompact
// wrapper formats `GridEmpty`/`UnknownFont` from the parsed options. This
// variant lets `complete` settle the promise either way by returning
//
//   Settle = union(enum) { resolve: napi_value, reject: []const u8 }
//
// - `.resolve` materializes the promise resolution from `Result` (same role
//   as `runAsync`'s `complete`).
// - `.reject` is an owned message (allocated from `std.heap.c_allocator`)
//   that becomes the promise rejection; the machinery frees it right after
//   the error is created and still runs `Result.deinit` on both branches.
// - Ownership is otherwise identical to `runAsync`: `T` and `Result` may
//   declare `deinit`, both are freed exactly once. A `.reject` message must
//   NOT also be owned by `Result` — it is transferred to the machinery.

pub const Settle = union(enum) {
    resolve: napi.napi_value,
    reject: []const u8,
};

fn CtxSettle(comptime T: type, comptime Result: type) type {
    return struct {
        deferred: napi.napi_deferred,
        work: napi.napi_async_work,
        args: T,
        result: Result,
        err: ?anyerror = null,
    };
}

fn executeSettleCb(
    comptime T: type,
    comptime Result: type,
    comptime execute: anytype,
) napi.napi_async_execute_callback {
    return struct {
        fn cb(_: napi.napi_env, data: ?*anyopaque) callconv(.c) void {
            const ctx: *CtxSettle(T, Result) = @ptrCast(@alignCast(data.?));
            ctx.err = if (execute(std.heap.c_allocator, &ctx.args)) |res| blk: {
                ctx.result = res;
                break :blk null;
            } else |e| e;
        }
    }.cb;
}

fn completeSettleCb(
    comptime T: type,
    comptime Result: type,
    comptime complete: anytype,
) napi.napi_async_complete_callback {
    return struct {
        fn cb(env: napi.napi_env, status: napi.napi_status, data: ?*anyopaque) callconv(.c) void {
            const ctx: *CtxSettle(T, Result) = @ptrCast(@alignCast(data.?));
            const alloc = std.heap.c_allocator;

            defer alloc.destroy(ctx);
            defer if (@hasDecl(T, "deinit")) ctx.args.deinit(alloc);
            defer _ = napi.napi_delete_async_work(env, ctx.work);

            if (status != .ok) { // cancelled (never in normal use)
                reject(env, ctx.deferred, "cancelled");
                return;
            }
            if (ctx.err) |e| {
                reject(env, ctx.deferred, @errorName(e));
                return;
            }
            const settle = complete(env, &ctx.result) catch |e| {
                reject(env, ctx.deferred, @errorName(e));
                return;
            };
            switch (settle) {
                .resolve => |value| {
                    defer if (@hasDecl(Result, "deinit")) ctx.result.deinit(alloc);
                    _ = napi.napi_resolve_deferred(env, ctx.deferred, value);
                },
                .reject => |msg| {
                    defer if (@hasDecl(Result, "deinit")) ctx.result.deinit(alloc);
                    reject(env, ctx.deferred, msg);
                    alloc.free(msg);
                },
            }
        }
    }.cb;
}

/// `runAsync` where `complete` may resolve or reject — see the section
/// header above. `complete(env, *Result)` returns a `Settle`; a `.reject`
/// message is owned by the machinery from that point on.
pub fn runAsyncSettle(
    env: napi.napi_env,
    info: napi.napi_callback_info,
    comptime T: type,
    comptime Result: type,
    comptime build: anytype,
    comptime execute: anytype,
    comptime complete: anytype,
) napi.napi_value {
    const alloc = std.heap.c_allocator;

    const args = build(env, info, alloc) catch return napi.nullValue();

    const ctx = alloc.create(CtxSettle(T, Result)) catch {
        if (@hasDecl(T, "deinit")) args.deinit(alloc);
        _ = napi.napi_throw_error(env, null, "out of memory");
        return napi.nullValue();
    };
    ctx.args = args;

    var promise: napi.napi_value = undefined;
    var deferred: napi.napi_deferred = undefined;
    if (napi.napi_create_promise(env, &deferred, &promise) != .ok) {
        if (@hasDecl(T, "deinit")) ctx.args.deinit(alloc);
        alloc.destroy(ctx);
        _ = napi.napi_throw_error(env, null, "napi_create_promise failed");
        return napi.nullValue();
    }
    ctx.deferred = deferred;

    var resource_name: napi.napi_value = undefined;
    if (napi.napi_create_string_utf8(env, "pi_natives_async_work", "pi_natives_async_work".len, &resource_name) != .ok) {
        reject(env, deferred, "napi_create_string_utf8 failed");
        if (@hasDecl(T, "deinit")) ctx.args.deinit(alloc);
        alloc.destroy(ctx);
        return promise;
    }
    var work: napi.napi_async_work = undefined;
    if (napi.napi_create_async_work(
        env,
        null,
        resource_name,
        executeSettleCb(T, Result, execute),
        completeSettleCb(T, Result, complete),
        ctx,
        &work,
    ) != .ok) {
        reject(env, deferred, "napi_create_async_work failed");
        if (@hasDecl(T, "deinit")) ctx.args.deinit(alloc);
        alloc.destroy(ctx);
        return promise;
    }
    ctx.work = work;

    if (napi.napi_queue_async_work(env, work) != .ok) {
        reject(env, deferred, "napi_queue_async_work failed");
        _ = napi.napi_delete_async_work(env, work);
        if (@hasDecl(T, "deinit")) ctx.args.deinit(alloc);
        alloc.destroy(ctx);
        return promise;
    }
    return promise;
}

// --- runAsyncSettle unit tests ---

const TestSettleResult = union(enum) { ok: u32, reject: []const u8 };

fn testSettleExecute(alloc: std.mem.Allocator, args: *const TestArgs) anyerror!TestSettleResult {
    _ = alloc;
    if (args.x == 7) return .{ .reject = "never owned by the result" };
    return .{ .ok = args.x * 2 };
}

test "settle trampoline records ok and reject results" {
    const ctx = try std.heap.c_allocator.create(CtxSettle(TestArgs, TestSettleResult));
    defer std.heap.c_allocator.destroy(ctx);
    ctx.args = .{ .x = 7, .owned = try std.heap.c_allocator.dupe(u8, "probe") };
    defer ctx.args.deinit(std.heap.c_allocator);

    executeSettleCb(TestArgs, TestSettleResult, testSettleExecute)(undefined, ctx);
    try std.testing.expectEqual(@as(?anyerror, null), ctx.err);
    try std.testing.expectEqualStrings("never owned by the result", ctx.result.reject);

    const ctx2 = try std.heap.c_allocator.create(CtxSettle(TestArgs, TestSettleResult));
    defer std.heap.c_allocator.destroy(ctx2);
    ctx2.args = .{ .x = 1, .owned = try std.heap.c_allocator.dupe(u8, "probe") };
    defer ctx2.args.deinit(std.heap.c_allocator);

    executeSettleCb(TestArgs, TestSettleResult, testSettleExecute)(undefined, ctx2);
    try std.testing.expectEqual(@as(?anyerror, null), ctx2.err);
    try std.testing.expectEqual(@as(u32, 2), ctx2.result.ok);
}
