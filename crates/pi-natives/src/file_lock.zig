//! Cross-process advisory locks backed by platform ownership primitives.
//!
//! Zig port of `crates/pi-natives/src/file_lock/{mod,linux,unix,windows}.rs`.
//!
//! Linux uses abstract Unix sockets and Windows uses named mutexes, so neither
//! platform leaves a filesystem artifact. Other Unix platforms use `flock(2)`
//! on a persistent sidecar (mode 0600) because they lack a process-owned
//! in-memory name registry with automatic crash recovery.
//!
//! JS surface mirrors the Rust napi-rs class:
//!   class FileLock {
//!     static tryAcquire(path: string): FileLock   // non-blocking; handle.acquired tells who won
//!     get acquired(): boolean                     // real N-API getter (napi_define_properties)
//!     release(): void                             // idempotent
//!   }
//! `tryAcquire` never throws for contention — it returns a handle whose
//! `acquired` getter reads false. Real OS failures throw
//! "Failed to acquire native file lock for {path}: {error}" mirroring the Rust
//! `napi::Error::from_reason` wrapper. Each handle owns a heap `LockHandle`
//! attached via `napi_wrap`; its finalizer releases the OS primitive if
//! `release()` was never called, so ownership ends on release, garbage
//! collection, or process exit (mirroring Rust's `Drop`).

const std = @import("std");
const builtin = @import("builtin");
const napi = @import("napi.zig");

const c_alloc = std.heap.c_allocator;

const os = builtin.os.tag;

// ═══════════════════════════════════════════════════════════════════════════
// XXH64 — public-domain algorithm (Yann Collet). Byte-identical to
// `xxhash_rust::xxh64` 0.8.x (verified against the vendored source in
// `~/.cargo/registry/src/*/xxhash-rust-0.8.18/src/xxh64{,_common}.rs`, which
// is what the Rust `memory_lock_name` uses).
// ═══════════════════════════════════════════════════════════════════════════

const P1: u64 = 0x9E3779B185EBCA87;
const P2: u64 = 0xC2B2AE3D27D4EB4F;
const P3: u64 = 0x165667B19E3779F9;
const P4: u64 = 0x85EBCA77C2B2AE63;
const P5: u64 = 0x27D4EB2F165667C5;

inline fn round(acc: u64, input: u64) u64 {
    return std.math.rotl(u64, acc +% input *% P2, 31) *% P1;
}

inline fn mergeRound(acc: u64, val: u64) u64 {
    return (acc ^ round(0, val)) *% P1 +% P4;
}

inline fn readU64(p: [*]const u8) u64 {
    return std.mem.littleToNative(u64, @as(*align(1) const u64, @ptrCast(p)).*);
}

inline fn readU32(p: [*]const u8) u32 {
    return std.mem.littleToNative(u32, @as(*align(1) const u32, @ptrCast(p)).*);
}

fn xxh64(data: []const u8, seed: u64) u64 {
    var h: u64 = undefined;
    var p: usize = 0;
    if (data.len >= 32) {
        var v1: u64 = seed +% P1 +% P2;
        var v2: u64 = seed +% P2;
        var v3: u64 = seed;
        var v4: u64 = seed -% P1;
        const limit = data.len - 32;
        while (p <= limit) : (p += 32) {
            v1 = round(v1, readU64(data.ptr + p));
            v2 = round(v2, readU64(data.ptr + p + 8));
            v3 = round(v3, readU64(data.ptr + p + 16));
            v4 = round(v4, readU64(data.ptr + p + 24));
        }
        h = std.math.rotl(u64, v1, 1) +% std.math.rotl(u64, v2, 7) +% std.math.rotl(u64, v3, 12) +% std.math.rotl(u64, v4, 18);
        h = mergeRound(h, v1);
        h = mergeRound(h, v2);
        h = mergeRound(h, v3);
        h = mergeRound(h, v4);
    } else {
        h = seed +% P5;
    }
    h +%= data.len;
    while (p + 8 <= data.len) : (p += 8) {
        h ^= round(0, readU64(data.ptr + p));
        h = std.math.rotl(u64, h, 27) *% P1 +% P4;
    }
    if (p + 4 <= data.len) {
        h ^= @as(u64, readU32(data.ptr + p)) *% P1;
        h = std.math.rotl(u64, h, 23) *% P2 +% P3;
        p += 4;
    }
    while (p < data.len) : (p += 1) {
        h ^= @as(u64, data[p]) *% P5;
        h = std.math.rotl(u64, h, 11) *% P1;
    }
    // avalanche
    h ^= h >> 33;
    h *%= P2;
    h ^= h >> 29;
    h *%= P3;
    h ^= h >> 32;
    return h;
}

// ═══════════════════════════════════════════════════════════════════════════
// Lock name derivation — `tau-file-lock-{high:016x}{low:016x}` where both
// halves are XXH64 of the (resolved) path with the same two seeds as Rust.
// ═══════════════════════════════════════════════════════════════════════════

const HIGH_SEED: u64 = 0x4f4d_502d_4c4f_434b; // "OMP-LOCK"
const LOW_SEED: u64 = 0x5049_2d46_494c_454c; // "PI-FILEL"
const NAME_PREFIX = "tau-file-lock-";
const NAME_LEN = NAME_PREFIX.len + 16 + 16; // 46

fn memoryLockName(path: []const u8) [NAME_LEN]u8 {
    const high = xxh64(path, HIGH_SEED);
    const low = xxh64(path, LOW_SEED);
    var name: [NAME_LEN]u8 = undefined;
    _ = std.fmt.bufPrint(&name, "{s}{x:0>16}{x:0>16}", .{ NAME_PREFIX, high, low }) catch unreachable;
    return name;
}

// ═══════════════════════════════════════════════════════════════════════════
// Platform primitives
// ═══════════════════════════════════════════════════════════════════════════

/// The OS primitive that holds the lock while the handle is alive.
const PlatformLock = union(enum) {
    linux_socket: i32, // abstract UNIX datagram socket fd (Linux)
    unix_file: i32, // flock(2)-locked sidecar fd (other Unix)
    windows_mutex: std.os.windows.HANDLE, // named kernel mutex (Windows)
};

/// libc bindings used by the non-Linux Unix (flock sidecar) path. Declared
/// but never referenced on Linux/Windows, so no symbol is emitted there.
const libc = struct {
    extern fn open(path: [*:0]const u8, flags: c_int, mode: c_uint) c_int;
    extern fn close(fd: c_int) c_int;
    extern fn flock(fd: c_int, operation: c_int) c_int;
    extern var errno: c_int;
};

/// Win32 bindings used by the Windows (named mutex) path.
const win32 = struct {
    extern "kernel32" fn CreateMutexW(
        lpMutexAttributes: ?*const std.os.windows.SECURITY_ATTRIBUTES,
        bInitialOwner: std.os.windows.BOOL,
        lpName: ?[*:0]const u16,
    ) callconv(.winapi) ?std.os.windows.HANDLE;
    extern "kernel32" fn ReleaseMutex(hMutex: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn CloseHandle(hObject: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn SetLastError(dwErrCode: u32) callconv(.winapi) void;
};

/// Fill `errbuf` with `{ERRNO_NAME} (os error {N})` and return `error.OsError`.
fn osError(errbuf: []u8, err: anytype) error{OsError} {
    const name = std.enums.tagName(@TypeOf(err), err) orelse "unknown";
    _ = std.fmt.bufPrint(errbuf, "{s} (os error {d})", .{ name, @intFromEnum(err) }) catch {};
    return error.OsError;
}

/// Non-blocking acquire. Returns `null` when another owner holds the lock
/// (Rust: `Ok(None)`); on a real OS failure fills `errbuf` and returns
/// `error.OsError` (Rust: `Err(...)`, thrown as a JS error).
fn tryAcquirePlatform(path: []const u8, errbuf: []u8) !?PlatformLock {
    switch (os) {
        .linux => return tryAcquireLinux(path, errbuf),
        .windows => return tryAcquireWindows(path, errbuf),
        else => return tryAcquireUnix(path, errbuf),
    }
}

/// Linux: bind an abstract UNIX datagram socket whose name is the XXH64 lock
/// name with a leading NUL byte (`sun_path[0] = 0`). No filesystem artifact;
/// the kernel drops the binding when the fd closes (crash-safe).
fn tryAcquireLinux(path: []const u8, errbuf: []u8) !?PlatformLock {
    const name = memoryLockName(path);
    const rc = std.os.linux.socket(std.os.linux.AF.UNIX, std.os.linux.SOCK.DGRAM | std.os.linux.SOCK.CLOEXEC, 0);
    const err = std.os.linux.errno(rc);
    if (err != .SUCCESS) return osError(errbuf, err);
    const fd: i32 = @intCast(rc);
    errdefer _ = std.os.linux.close(fd);

    var addr: std.os.linux.sockaddr.un = std.mem.zeroes(std.os.linux.sockaddr.un);
    addr.family = std.os.linux.AF.UNIX;
    @memcpy(addr.path[1 .. 1 + name.len], &name);
    const addr_len: std.os.linux.socklen_t = @offsetOf(std.os.linux.sockaddr.un, "path") + 1 + name.len;

    const brc = std.os.linux.bind(fd, @ptrCast(&addr), addr_len);
    const berr = std.os.linux.errno(brc);
    if (berr == .SUCCESS) return PlatformLock{ .linux_socket = fd };
    if (berr == .ADDRINUSE) return null; // someone else owns the name
    return osError(errbuf, berr);
}

/// Other Unix: flock(2) LOCK_EX|LOCK_NB on a persistent sidecar file opened
/// read-write, create-if-missing, no truncate, mode 0600. The lock rides the
/// open file description, so closing the fd (release/GC/exit) drops it.
fn tryAcquireUnix(path: []const u8, errbuf: []u8) !?PlatformLock {
    const path_z = c_alloc.dupeZ(u8, path) catch return error.OutOfMemory;
    defer c_alloc.free(path_z);

    const flags: c_int = @bitCast(std.c.O{ .ACCMODE = .RDWR, .CREAT = true });
    const fd = libc.open(path_z.ptr, flags, 0o600);
    if (fd < 0) {
        _ = std.fmt.bufPrint(errbuf, "open: os error {d}", .{libc.errno}) catch {};
        return error.OsError;
    }
    errdefer _ = libc.close(fd);

    if (libc.flock(fd, std.c.LOCK.EX | std.c.LOCK.NB) == 0) {
        return PlatformLock{ .unix_file = fd };
    }
    const errno_val = libc.errno;
    if (errno_val == @intFromEnum(std.c.E.AGAIN)) return null; // EWOULDBLOCK == EAGAIN on the BSDs/macOS
    _ = std.fmt.bufPrint(errbuf, "flock: os error {d}", .{errno_val}) catch {};
    return error.OsError;
}

/// Windows: CreateMutexW with `Global\`-prefixed UTF-16 name and
/// bInitialOwner=1. Ownership is granted only when the call *creates* the
/// mutex; ERROR_ALREADY_EXISTS returns without transferring ownership (which
/// also blocks Win32 same-thread recursive acquisition). Mirrors windows.rs.
fn tryAcquireWindows(path: []const u8, errbuf: []u8) !?PlatformLock {
    const name = memoryLockName(path);
    const PREFIX = "Global\\";
    var wide: [PREFIX.len + name.len + 1:0]u16 = undefined;
    for (PREFIX, 0..) |ch, i| wide[i] = ch;
    for (name, 0..) |ch, i| wide[PREFIX.len + i] = ch;
    wide[PREFIX.len + name.len] = 0;

    win32.SetLastError(0);
    const raw = win32.CreateMutexW(null, std.os.windows.BOOL.fromBool(true), &wide);
    if (raw == null) {
        const e = std.os.windows.GetLastError();
        return osError(errbuf, e);
    }
    if (std.os.windows.GetLastError() == .ALREADY_EXISTS) {
        _ = win32.CloseHandle(raw.?);
        return null;
    }
    return PlatformLock{ .windows_mutex = raw.? };
}

/// Best-effort release of a held platform lock. Returns false only when the
/// Windows ReleaseMutex call fails (the mutex stays owned, mirroring Rust's
/// "handle stays live so ownership cannot be silently transferred").
fn releasePlatform(lock: *PlatformLock) bool {
    switch (lock.*) {
        .linux_socket => |fd| {
            if (os == .linux) {
                _ = std.os.linux.close(fd);
            } else unreachable;
        },
        .unix_file => |fd| {
            if (os == .linux) {
                _ = std.os.linux.close(fd);
            } else {
                _ = libc.close(fd);
            }
        },
        .windows_mutex => |h| {
            if (os == .windows) {
                if (!win32.ReleaseMutex(h).toBool()) return false;
                _ = win32.CloseHandle(h);
            } else unreachable;
        },
    }
    return true;
}

// ═══════════════════════════════════════════════════════════════════════════
// N-API surface — `FileLock` class with a real `acquired` getter
// ═══════════════════════════════════════════════════════════════════════════

/// Heap state attached to each JS handle via `napi_wrap`. `platform == null`
/// means "not acquired" — the getter reads this directly, so a handle created
/// by a contended `tryAcquire` reads `acquired === false` exactly like the
/// Rust `inner: Option<...>`.
const LockHandle = struct {
    platform: ?PlatformLock = null,
};

/// Instance properties: a read-only `acquired` getter and the `release`
/// method. Both non-enumerable (napi_default), like napi-rs class members.
const instance_props = [_]napi.napi_property_descriptor{
    .{
        .utf8name = "acquired",
        .name = null,
        .method = null,
        .getter = acquiredGetter,
        .setter = null,
        .value = null,
        .attributes = .none,
        .data = null,
    },
    .{
        .utf8name = "release",
        .name = null,
        .method = releaseMethod,
        .getter = null,
        .setter = null,
        .value = null,
        .attributes = .none,
        .data = null,
    },
};

fn finalizeLock(_: napi.napi_env, data: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    const handle: *LockHandle = @ptrCast(@alignCast(data orelse return));
    if (handle.platform) |*pl| {
        _ = releasePlatform(pl);
    }
    c_alloc.destroy(handle);
}

fn makeHandleObject(env: napi.napi_env, platform: ?PlatformLock) !napi.napi_value {
    const handle = try c_alloc.create(LockHandle);
    handle.* = .{ .platform = platform };
    errdefer c_alloc.destroy(handle);
    var obj: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_object(env, &obj));
    try napi.check(env, napi.napi_wrap(env, obj, handle, finalizeLock, null, null));
    try napi.check(env, napi.napi_define_properties(env, obj, instance_props.len, &instance_props));
    return obj;
}

fn getThis(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    var this: napi.napi_value = undefined;
    var argc: usize = 0;
    try napi.check(env, napi.napi_get_cb_info(env, info, &argc, null, &this, null));
    return this;
}

fn unwrapHandle(env: napi.napi_env, this: napi.napi_value) !*LockHandle {
    var native: ?*anyopaque = undefined;
    if (napi.napi_unwrap(env, this, &native) != .ok) {
        _ = napi.napi_throw_type_error(env, null, "FileLock method called on a non-FileLock object");
        return error.Thrown;
    }
    return @ptrCast(@alignCast(native orelse return error.Thrown));
}

fn acquiredGetter(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    const handle = unwrapHandle(env, getThis(env, info) catch return napi.nullValue()) catch return napi.nullValue();
    return napi.createBoolean(env, handle.platform != null) catch napi.nullValue();
}

fn releaseMethod(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    const handle = unwrapHandle(env, getThis(env, info) catch return napi.nullValue()) catch return napi.nullValue();
    if (handle.platform) |*pl| {
        if (!releasePlatform(pl)) {
            _ = napi.napi_throw_error(env, null, "Failed to release native file lock");
            return napi.nullValue();
        }
        handle.platform = null;
    }
    var und: napi.napi_value = undefined;
    _ = napi.napi_get_undefined(env, &und);
    return und;
}

/// `FileLock.tryAcquire(path)` and the module-level `tryAcquire` export.
pub fn tryAcquire(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    const argv = napi.args(env, info, 1) catch return napi.nullValue();
    const path = napi.getString(env, argv[0], c_alloc) catch return napi.nullValue();
    defer c_alloc.free(path);

    var errbuf: [160]u8 = undefined;
    @memset(&errbuf, 0);
    const platform = tryAcquirePlatform(path, &errbuf) catch {
        var msg_buf: [512]u8 = undefined;
        const msg: [:0]const u8 = std.fmt.bufPrintZ(
            &msg_buf,
            "Failed to acquire native file lock for {s}: {s}",
            .{ path, std.mem.sliceTo(&errbuf, 0) },
        ) catch "Failed to acquire native file lock";
        _ = napi.napi_throw_error(env, null, msg);
        return napi.nullValue();
    };
    return makeHandleObject(env, platform) catch napi.nullValue();
}

/// napi-rs `#[napi(factory)]` classes expose a constructor that throws when
/// invoked — instances only come from `tryAcquire`. Mirror that behavior.
fn fileLockCtor(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    _ = info;
    _ = napi.napi_throw_error(env, null, "Class contains no `constructor`, can not new it!");
    return napi.nullValue();
}

/// Register the `FileLock` class object (constructor + static `tryAcquire`)
/// on the module exports.
pub fn register(env: napi.napi_env, exports: napi.napi_value) void {
    var ctor: napi.napi_value = undefined;
    if (napi.napi_create_function(env, "FileLock", napi.NAPI_AUTO_LENGTH, fileLockCtor, null, &ctor) != .ok) return;
    var static_fn: napi.napi_value = undefined;
    if (napi.napi_create_function(env, "tryAcquire", napi.NAPI_AUTO_LENGTH, tryAcquire, null, &static_fn) != .ok) return;
    _ = napi.napi_set_named_property(env, ctor, "tryAcquire", static_fn);
    _ = napi.napi_set_named_property(env, exports, "FileLock", ctor);
}

// ═══════════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════════

test "xxh64 matches the canonical public test vectors" {
    // From the xxHash project test suite (also used by xxhash-rust).
    // TEMP ground-truth comparison against xxhash-rust 0.8.18 (cargo --offline):
    try std.testing.expectEqual(@as(u64, 0x5f01a3ce760b5025), xxh64("The quick brown fox jumps over the lazy dog", HIGH_SEED));
    try std.testing.expectEqual(@as(u64, 0xccf6a8b1b0b148fd), xxh64("The quick brown fox jumps over the lazy dog", LOW_SEED));
    try std.testing.expectEqual(@as(u64, 0xf58a531269f17fe6), xxh64("/tmp/parity-FileLockPort-12345.lock", HIGH_SEED));
    try std.testing.expectEqual(@as(u64, 0x7f0de917e0c91898), xxh64("/tmp/parity-FileLockPort-12345.lock", LOW_SEED));
    try std.testing.expectEqual(@as(u64, 0xEF46DB3751D8E999), xxh64("", 0));
    try std.testing.expectEqual(@as(u64, 0xD24EC4F1A98C6E5B), xxh64("a", 0));
    try std.testing.expectEqual(@as(u64, 0x44BC2CF5AD770999), xxh64("abc", 0));
    // Two different seeds must not collide for the same input.
    try std.testing.expect(xxh64("def", 1) != xxh64("def", 2));
    // Long input exercises the 32-byte stripe path; deterministic across calls.
    const long = "The quick brown fox jumps over the lazy dog";
    try std.testing.expectEqual(xxh64(long, 0), xxh64(long, 0));
    try std.testing.expect(xxh64(long, 0) != xxh64(long, 1));
}

test "lock name is tau-file-lock-<32 hex>" {
    const name = memoryLockName("/tmp/whatever.lock");
    try std.testing.expectEqual(@as(usize, 46), name.len);
    try std.testing.expectEqualStrings(NAME_PREFIX, name[0..NAME_PREFIX.len]);
    var hex_ok = true;
    for (name[NAME_PREFIX.len..]) |c| {
        if (!std.ascii.isHex(c)) hex_ok = false;
    }
    try std.testing.expect(hex_ok);
    // Deterministic: same path, same name.
    try std.testing.expectEqualStrings(&name, &memoryLockName("/tmp/whatever.lock"));
}

test "tryAcquire semantics (Linux abstract socket)" {
    if (os != .linux) return error.SkipZigTest;
    var errbuf: [160]u8 = undefined;
    const path = "/tmp/pi-natives-zig-filelock-semantics.lock";
    const other = "/tmp/pi-natives-zig-filelock-semantics-other.lock";

    // Acquire once, then a second acquire on the same path conflicts (null).
    var first = try tryAcquirePlatform(path, &errbuf);
    try std.testing.expect(first != null);
    defer {
        if (first) |*pl| _ = releasePlatform(pl);
    }

    const second = try tryAcquirePlatform(path, &errbuf);
    try std.testing.expect(second == null);

    // Release, then re-acquire succeeds.
    _ = releasePlatform(&first.?);
    first = null;
    var third = try tryAcquirePlatform(path, &errbuf);
    try std.testing.expect(third != null);
    _ = releasePlatform(&third.?);

    // Different paths do not conflict.
    var other_lock = try tryAcquirePlatform(other, &errbuf);
    try std.testing.expect(other_lock != null);
    _ = releasePlatform(&other_lock.?);
}
