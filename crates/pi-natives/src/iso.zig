//! napi shim for the `pi-iso` PAL (Zig port of `iso.rs`).
//!
//! Mirrors [`pi_iso::IsolationBackend`] across the FFI boundary:
//!
//! - `iso_backend()` — kind enum of the platform-native backend.
//! - `iso_resolve(preferred?)` — let the PAL pick the best backend (or honour a
//!   hint) and report any fallback to the caller.
//! - `iso_probe(kind?)` — backend availability, with an optional explicit kind
//!   override; falls back to the native backend when omitted.
//! - `iso_start(kind?, lower, merged)` / `iso_stop(kind?, merged)` — sync
//!   syscalls wrapped in `task.runAsyncReject` so the JS side gets a normal
//!   Promise.
//! - `iso_diff(lower, merged)` — backend-agnostic diff capture; emits one
//!   [`IsoFileChange`] per file. `diff` is `Some(unified)` for text files and
//!   `None` for binary files — callers copy the bytes from `merged` directly if
//!   they need them.
//!
//! `IsoError::Unavailable` is serialised with the `ISO_UNAVAILABLE:`
//! prefix so TS callers can distinguish "this backend isn't installed"
//! from a hard failure.
//!
//! Backend coverage (Linux is the runtime-verified target; macOS/Windows
//! backends are compile-gated stubs — deferred):
//! - LinuxReflink — FICLONE ioctl per-file reflink tree.
//! - Overlayfs — kernel `overlay` mount(2), falling back to fuse-overlayfs;
//!   EPERM/EACCES/ENODEV/ENOENT/EINVAL from the mount map to
//!   `ISO_UNAVAILABLE:` like the Rust PAL.
//! - Btrfs — `btrfs subvolume snapshot` CLI (mirrors the Rust backend; the
//!   task brief's "BTRFS_IOC_CLONE" is the ioctl family LinuxReflink uses, not
//!   how this backend materialises subvolume snapshots).
//! - Zfs — `zfs` CLI snapshot+clone (unix; mirrors the Rust backend).
//! - Rcopy — git worktree when `lower` is a git tree, plain recursive copy
//!   otherwise. Always available; the universal fallback.
//! - Apfs / Projfs / WindowsBlockClone — platform stubs, compile-gated.
//!
//! Diff engine: Myers (a faithful port of `similar` 2.7.0 — myers + compact
//! semantic cleanup + replace merge + unified-diff writer, matching the exact
//! hunk-header/range formatting) when `merged` is not a git tree; otherwise
//! `git diff` via the spawned CLI.

const std = @import("std");
const builtin = @import("builtin");
const napi = @import("napi.zig");
const task = @import("task.zig");

const c_alloc = std.heap.c_allocator;

/// glibc x86-64 `struct stat` (Stat is void on Linux in Zig 0.16).
const Stat = extern struct {
    dev: u64,
    ino: u64,
    nlink: u64,
    mode: u32,
    uid: u32,
    gid: u32,
    __pad0: c_int,
    rdev: u64,
    size: i64,
    blksize: i64,
    blocks: i64,
    atim: std.c.timespec,
    mtim: std.c.timespec,
    ctim: std.c.timespec,
    __reserved: [3]i64,
};
const linux = builtin.os.tag == .linux;
const unix = builtin.os.tag != .windows and builtin.os.tag != .wasi;

const ISO_UNAVAILABLE_PREFIX = "ISO_UNAVAILABLE:";

/// Isolation backend identifier. Numeric so the JS side can `switch` on
/// the enum without string comparisons. Mirrors Rust's `#[napi]` enum.
pub const IsoBackendKind = enum(i32) {
    Apfs = 0,
    Btrfs = 1,
    Zfs = 2,
    LinuxReflink = 3,
    Overlayfs = 4,
    WindowsBlockClone = 5,
    Projfs = 6,
    Rcopy = 7,

    pub fn native() IsoBackendKind {
        return switch (builtin.os.tag) {
            .macos => .Apfs,
            .windows => .Projfs,
            .linux => .Overlayfs,
            else => .Rcopy,
        };
    }
};

/// How a single file changed between `lower` and `merged`. Mirrors Rust's
/// `#[napi]` enum.
pub const IsoChangeKind = enum(i32) {
    Added = 0,
    Modified = 1,
    Removed = 2,
};

fn autoOrder() []const IsoBackendKind {
    return switch (builtin.os.tag) {
        .macos => &.{ .Apfs, .Zfs, .Rcopy },
        .windows => &.{ .WindowsBlockClone, .Projfs, .Rcopy },
        .linux => &.{ .Btrfs, .Zfs, .LinuxReflink, .Overlayfs, .Rcopy },
        else => &.{.Rcopy},
    };
}

// ═══════════════════════════════════════════════════════════════════════════
// libc bindings (the addon links libc; these are the POSIX primitives the
// backends need. std.Io's 0.16 API is async-work oriented and unusable on
// libuv worker threads, so we call the libc syscalls directly, mirroring the
// file_lock.zig precedent).
// ═══════════════════════════════════════════════════════════════════════════

const libc = struct {
    extern "c" fn openat(dirfd: c_int, path: [*:0]const u8, flags: c_int, mode: c_uint) c_int;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
    extern "c" fn mkdirat(dirfd: c_int, path: [*:0]const u8, mode: c_uint) c_int;
    extern "c" fn unlinkat(dirfd: c_int, path: [*:0]const u8, flags: c_int) c_int;
    extern "c" fn symlink(target: [*:0]const u8, linkpath: [*:0]const u8) c_int;
    extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, bufsiz: usize) isize;
    extern "c" fn fchmodat(dirfd: c_int, path: [*:0]const u8, mode: c_uint, flags: c_int) c_int;
    extern "c" fn utimensat(dirfd: c_int, path: [*:0]const u8, times: ?*const [2]std.c.timespec, flags: c_int) c_int;
    extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
    extern "c" fn mount(source: ?[*:0]const u8, target: [*:0]const u8, fstype: ?[*:0]const u8, flags: c_ulong, data: ?*const anyopaque) c_int;
    extern "c" fn umount2(target: [*:0]const u8, flags: c_int) c_int;
    extern "c" fn fstatat(dirfd: c_int, path: [*:0]const u8, buf: *Stat, flags: c_int) c_int;
    extern "c" fn stat(path: [*:0]const u8, buf: *Stat) c_int;
    extern "c" fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;
    extern "c" fn getcwd(buf: [*]u8, size: usize) ?[*:0]u8;
    extern "c" fn strerror(errnum: c_int) [*:0]const u8;
    extern "c" fn pipe2(fds: *[2]c_int, flags: c_int) c_int;
    extern "c" fn posix_spawn(
        pid: *c_int,
        path: [*:0]const u8,
        file_actions: ?*const anyopaque,
        attrp: ?*const anyopaque,
        argv: [*]const ?[*:0]const u8,
        envp: [*]const ?[*:0]const u8,
    ) c_int;
    extern "c" fn posix_spawn_file_actions_init(fa: *anyopaque) c_int;
    extern "c" fn posix_spawn_file_actions_destroy(fa: *anyopaque) c_int;
    extern "c" fn posix_spawn_file_actions_adddup2(fa: *anyopaque, fd: c_int, newfd: c_int) c_int;
    extern "c" fn posix_spawn_file_actions_addclose(fa: *anyopaque, fd: c_int) c_int;
    extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) c_int;
    extern "c" fn opendir(path: [*:0]const u8) ?*anyopaque;
    extern "c" fn readdir(dirp: *anyopaque) ?*std.c.dirent;
    extern "c" fn closedir(dirp: *anyopaque) c_int;
    extern "c" fn __errno_location() *c_int;
};

const FICLONE: c_ulong = 0x4004_9409;
const MNT_DETACH: c_int = 2;
const O_CLOEXEC: c_int = 0o2000000;

fn errnoNow() c_int {
    return libc.__errno_location().*;
}

fn errnoE() std.posix.E {
    return @enumFromInt(errnoNow());
}

fn errnoStr(e: std.posix.E) []const u8 {
    return std.mem.sliceTo(libc.strerror(@intFromEnum(e)), 0);
}

fn cPath(alloc: std.mem.Allocator, path: []const u8) ![:0]u8 {
    return alloc.dupeZ(u8, path);
}

fn asciiLower(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try alloc.dupe(u8, s);
    for (out) |*c| c.* = std.ascii.toLower(c.*);
    return out;
}

// ═══════════════════════════════════════════════════════════════════════════
// Path + stat helpers (mirror `canonical_existing_dir` / `absolutize` from
// the Rust backends: relative paths resolve against the process cwd).
// ═══════════════════════════════════════════════════════════════════════════

fn absolutize(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return alloc.dupe(u8, path);
    var cwd_buf: [std.posix.PATH_MAX]u8 = undefined;
    if (libc.getcwd(&cwd_buf, cwd_buf.len)) |cwd| {
        const cwd_slice = std.mem.sliceTo(cwd, 0);
        return std.fs.path.join(alloc, &.{ cwd_slice, path });
    }
    return alloc.dupe(u8, path);
}

fn statFollow(alloc: std.mem.Allocator, path: []const u8) !Stat {
    const pz = try cPath(alloc, path);
    defer alloc.free(pz);
    var st: Stat = undefined;
    if (libc.stat(pz.ptr, &st) != 0) return error.Syscall;
    return st;
}

/// lstat via fstatat(AT_FDCWD, path, AT_SYMLINK_NOFOLLOW); `null` when the
/// path does not exist (ENOENT), error otherwise.
fn pathLstat(alloc: std.mem.Allocator, path: []const u8) !?Stat {
    const pz = try cPath(alloc, path);
    defer alloc.free(pz);
    var st: Stat = undefined;
    const rc = libc.fstatat(std.posix.AT.FDCWD, pz.ptr, &st, std.posix.AT.SYMLINK_NOFOLLOW);
    if (rc != 0) {
        if (errnoE() == .NOENT) return null;
        return error.Syscall;
    }
    return st;
}

fn pathExistsFollow(alloc: std.mem.Allocator, path: []const u8) bool {
    return (statFollow(alloc, path) catch null) != null;
}

/// lstat that errors when the path is missing (callers that want the
/// missing-tolerant variant use `pathLstat`).
fn lstatPath(alloc: std.mem.Allocator, path: []const u8) !Stat {
    return (try pathLstat(alloc, path)) orelse error.Syscall;
}

fn isDir(st: Stat) bool {
    return (st.mode & std.c.S.IFMT) == std.c.S.IFDIR;
}

fn isSymlink(st: Stat) bool {
    return (st.mode & std.c.S.IFMT) == std.c.S.IFLNK;
}

fn isRegular(st: Stat) bool {
    return (st.mode & std.c.S.IFMT) == std.c.S.IFREG;
}

/// Rust `canonical_existing_dir`: absolutize, verify a directory, resolve
/// symlinks best-effort. Callers format the error message with their own
/// backend label.
fn canonicalExistingDir(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const resolved = try absolutize(alloc, path);
    defer alloc.free(resolved);
    const st = try statFollow(alloc, resolved);
    if (!isDir(st)) return error.NotDir;
    const pz = try cPath(alloc, resolved);
    defer alloc.free(pz);
    var canon_buf: [std.posix.PATH_MAX]u8 = undefined;
    if (libc.realpath(pz.ptr, &canon_buf)) |cp| {
        return alloc.dupe(u8, std.mem.sliceTo(cp, 0));
    }
    return alloc.dupe(u8, resolved);
}

// ═══════════════════════════════════════════════════════════════════════════
// Filesystem primitives
// ═══════════════════════════════════════════════════════════════════════════

/// Read an entire file (used for /proc/filesystems and diff file contents).
fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const pz = try cPath(alloc, path);
    defer alloc.free(pz);
    const flags: c_int = @bitCast(std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    const fd = libc.openat(std.posix.AT.FDCWD, pz.ptr, flags, 0);
    if (fd < 0) return error.Syscall;
    defer _ = libc.close(fd);
    return readFdAlloc(alloc, fd);
}

fn readFdAlloc(alloc: std.mem.Allocator, fd: c_int) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = libc.read(fd, &buf, buf.len);
        if (n < 0) {
            const e: std.posix.E = @enumFromInt(-@as(i32, @intCast(n)));
            if (e == .INTR) continue;
            return error.Syscall;
        }
        if (n == 0) break;
        try out.appendSlice(alloc, buf[0..@intCast(n)]);
    }
    return out.toOwnedSlice(alloc);
}

fn opendirPath(alloc: std.mem.Allocator, path: []const u8) !*anyopaque {
    const pz = try cPath(alloc, path);
    defer alloc.free(pz);
    return libc.opendir(pz.ptr) orelse error.Syscall;
}

/// Recursively remove `path` (file, symlink, or directory tree). Missing
/// paths are a no-op. Mirrors `fs::remove_dir_all` semantics used by every
/// backend's `stop`.
fn removeTree(alloc: std.mem.Allocator, path: []const u8) !void {
    const st = (try pathLstat(alloc, path)) orelse return;
    if (isDir(st)) {
        const dirp = try opendirPath(alloc, path);
        defer _ = libc.closedir(dirp);
        while (libc.readdir(dirp)) |ent| {
            const name = std.mem.sliceTo(&ent.name, 0);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            const child = try std.fs.path.join(alloc, &.{ path, name });
            defer alloc.free(child);
            try removeTree(alloc, child);
        }
        const pz = try cPath(alloc, path);
        defer alloc.free(pz);
        if (libc.unlinkat(std.posix.AT.FDCWD, pz.ptr, std.posix.AT.REMOVEDIR) != 0) return error.Syscall;
    } else {
        const pz = try cPath(alloc, path);
        defer alloc.free(pz);
        if (libc.unlinkat(std.posix.AT.FDCWD, pz.ptr, 0) != 0) return error.Syscall;
    }
}

/// `fs::create_dir_all` equivalent (absolute and relative paths).
fn makePathAll(alloc: std.mem.Allocator, path: []const u8) !void {
    var dir_path = std.ArrayList(u8).empty;
    defer dir_path.deinit(alloc);
    if (std.fs.path.isAbsolute(path)) try dir_path.append(alloc, '/');
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |comp| {
        if (comp.len == 0) continue;
        if (dir_path.items.len > 0 and dir_path.items[dir_path.items.len - 1] != '/') {
            try dir_path.append(alloc, '/');
        }
        try dir_path.appendSlice(alloc, comp);
        const pz = try cPath(alloc, dir_path.items);
        defer alloc.free(pz);
        const rc = libc.mkdirat(std.posix.AT.FDCWD, pz.ptr, 0o777);
        if (rc != 0 and errnoE() != .EXIST) return error.Syscall;
    }
}

fn makeDir(alloc: std.mem.Allocator, path: []const u8) !void {
    const pz = try cPath(alloc, path);
    defer alloc.free(pz);
    if (libc.mkdirat(std.posix.AT.FDCWD, pz.ptr, 0o777) != 0) return error.Syscall;
}

/// `fs::remove_dir_all` on `merged`, falling back to remove_file — the
/// `prepare_destination` semantics every backend shares.
fn prepareDestination(alloc: std.mem.Allocator, merged: []const u8) !void {
    if (std.fs.path.dirname(merged)) |parent| {
        try makePathAll(alloc, parent);
    }
    const st = (try pathLstat(alloc, merged)) orelse return;
    if (isDir(st)) {
        try removeTree(alloc, merged);
    } else {
        const pz = try cPath(alloc, merged);
        defer alloc.free(pz);
        if (libc.unlinkat(std.posix.AT.FDCWD, pz.ptr, 0) != 0) return error.Syscall;
    }
}

/// Copy file content + mode + mtime (Rust `std::fs::copy` + mtime fix-up).
fn copyFileFull(alloc: std.mem.Allocator, src: []const u8, dst: []const u8) !void {
    const src_pz = try cPath(alloc, src);
    defer alloc.free(src_pz);
    const dst_pz = try cPath(alloc, dst);
    defer alloc.free(dst_pz);
    const rflags: c_int = @bitCast(std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    const src_fd = libc.openat(std.posix.AT.FDCWD, src_pz.ptr, rflags, 0);
    if (src_fd < 0) return error.Syscall;
    defer _ = libc.close(src_fd);
    const wflags: c_int = @bitCast(std.c.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .EXCL = true, .CLOEXEC = true });
    const dst_fd = libc.openat(std.posix.AT.FDCWD, dst_pz.ptr, wflags, 0o666);
    if (dst_fd < 0) return error.Syscall;
    defer _ = libc.close(dst_fd);
    var st: Stat = undefined;
    if (libc.fstatat(std.posix.AT.FDCWD, src_pz.ptr, &st, 0) != 0) return error.Syscall;
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = libc.read(src_fd, &buf, buf.len);
        if (n < 0) {
            const e: std.posix.E = @enumFromInt(-@as(i32, @intCast(n)));
            if (e == .INTR) continue;
            return error.Syscall;
        }
        if (n == 0) break;
        var off: usize = 0;
        while (off < @as(usize, @intCast(n))) {
            const w = libc.write(dst_fd, buf[0..].ptr + off, @as(usize, @intCast(n)) - off);
            if (w < 0) {
                const e: std.posix.E = @enumFromInt(-@as(i32, @intCast(w)));
                if (e == .INTR) continue;
                return error.Syscall;
            }
            off += @intCast(w);
        }
    }
    if (libc.fchmodat(std.posix.AT.FDCWD, dst_pz.ptr, st.mode & 0o7777, 0) != 0) return error.Syscall;
    const times = [2]std.c.timespec{ st.mtim, st.mtim };
    _ = libc.utimensat(std.posix.AT.FDCWD, dst_pz.ptr, &times, 0);
}

fn writeFileBytes(alloc: std.mem.Allocator, path: []const u8, bytes: []const u8, mode: c_uint) !void {
    const pz = try cPath(alloc, path);
    defer alloc.free(pz);
    const flags: c_int = @bitCast(std.c.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true });
    const fd = libc.openat(std.posix.AT.FDCWD, pz.ptr, flags, mode);
    if (fd < 0) return error.Syscall;
    defer _ = libc.close(fd);
    var off: usize = 0;
    while (off < bytes.len) {
        const n = libc.write(fd, bytes.ptr + off, bytes.len - off);
        if (n < 0) {
            const e: std.posix.E = @enumFromInt(-@as(i32, @intCast(n)));
            if (e == .INTR) continue;
            return error.Syscall;
        }
        off += @intCast(n);
    }
}

/// Recreate a symlink (Rust `copy_symlink` / `clone_symlink`).
fn copySymlink(alloc: std.mem.Allocator, src: []const u8, dst: []const u8) !void {
    const src_pz = try cPath(alloc, src);
    defer alloc.free(src_pz);
    const dst_pz = try cPath(alloc, dst);
    defer alloc.free(dst_pz);
    var target_buf: [std.posix.PATH_MAX]u8 = undefined;
    const n = libc.readlink(src_pz.ptr, &target_buf, target_buf.len);
    if (n < 0) return error.Syscall;
    const target_z = try cPath(alloc, target_buf[0..@intCast(n)]);
    defer alloc.free(target_z);
    if (libc.symlink(target_z.ptr, dst_pz.ptr) != 0) return error.Syscall;
}

/// `utimensat(AT_SYMLINK_NOFOLLOW)` best-effort mirror of atime/mtime.
fn setTimesNoFollow(alloc: std.mem.Allocator, path: []const u8, st: Stat) void {
    const pz = cPath(alloc, path) catch return;
    defer alloc.free(pz);
    const times = [2]std.c.timespec{ st.atim, st.mtim };
    _ = libc.utimensat(std.posix.AT.FDCWD, pz.ptr, &times, std.posix.AT.SYMLINK_NOFOLLOW);
}

// ═══════════════════════════════════════════════════════════════════════════
// External command runner (posix_spawn, no shell). Mirrors the Rust
// `std::process::Command` usage across the backends: stdin may carry a patch,
// stdout+stderr are captured fully, the exit code follows Rust's
// `status.code().unwrap_or(-1)` convention (signal death → -1).
// ═══════════════════════════════════════════════════════════════════════════

const CommandResult = struct {
    stdout: []u8, // owned
    stderr: []u8, // owned
    exit_code: c_int,
};

const SpawnError = error{ SpawnNotFound, SpawnFailed, Syscall, OutOfMemory };

fn readFdThread(alloc: std.mem.Allocator, fd: c_int, out: *anyerror![]u8) void {
    out.* = readFdAlloc(alloc, fd);
}

/// Search `PATH` for an executable (only used when argv[0] has no slash).
fn findInPath(alloc: std.mem.Allocator, name: []const u8) !?[]u8 {
    const env_bytes = readFileAlloc(alloc, "/proc/self/environ") catch return null;
    defer alloc.free(env_bytes);
    var it = std.mem.splitScalar(u8, env_bytes, 0);
    var path_var: ?[]const u8 = null;
    while (it.next()) |entry| {
        if (std.mem.startsWith(u8, entry, "PATH=")) {
            path_var = entry["PATH=".len..];
            break;
        }
    }
    const paths = path_var orelse return null;
    var dirs = std.mem.splitScalar(u8, paths, ':');
    while (dirs.next()) |dir| {
        const candidate = if (dir.len == 0) name else try std.fs.path.join(alloc, &.{ dir, name });
        defer if (dir.len != 0) alloc.free(candidate);
        const pz = try cPath(alloc, if (dir.len == 0) name else candidate);
        defer alloc.free(pz);
        var st: Stat = undefined;
        if (libc.stat(pz.ptr, &st) == 0 and (st.mode & 0o111) != 0) {
            if (dir.len == 0) {
                return try alloc.dupe(u8, name);
            }
            return try alloc.dupe(u8, candidate);
        }
    }
    return null;
}

fn runCommand(alloc: std.mem.Allocator, argv: []const []const u8, stdin_bytes: ?[]const u8) SpawnError!CommandResult {
    var arg_copies = std.ArrayList([:0]u8).empty;
    defer {
        for (arg_copies.items) |a| alloc.free(a);
        arg_copies.deinit(alloc);
    }
    const argv_z = try alloc.alloc(?[*:0]const u8, argv.len + 1);
    defer alloc.free(argv_z);
    for (argv, 0..) |arg, i| {
        const copy = try alloc.dupeZ(u8, arg);
        try arg_copies.append(alloc, copy);
        argv_z[i] = copy.ptr;
    }
    argv_z[argv.len] = null;

    // posix_spawn's PATH search is unreliable with a caller-supplied envp
    // (glibc consults the process environ instead), so resolve argv[0] to an
    // absolute path ourselves before spawning.
    var exec_owned: ?[:0]u8 = null;
    defer if (exec_owned) |e| alloc.free(e);
    if (!std.fs.path.isAbsolute(argv[0])) {
        if (try findInPath(alloc, argv[0])) |resolved| {
            exec_owned = try alloc.dupeZ(u8, resolved);
            alloc.free(resolved);
            argv_z[0] = exec_owned.?.ptr;
        }
    }

    // envp from /proc/self/environ: a Zig-linked process does not initialize
    // libc's `environ`, and dlopen'd addons must not rely on the host either.
    const env_bytes = readFileAlloc(alloc, "/proc/self/environ") catch return error.Syscall;
    defer alloc.free(env_bytes);
    var env_copies = std.ArrayList([:0]u8).empty;
    defer {
        for (env_copies.items) |e| alloc.free(e);
        env_copies.deinit(alloc);
    }
    var env_count: usize = 0;
    var env_it = std.mem.splitScalar(u8, env_bytes, 0);
    while (env_it.next()) |entry| {
        if (entry.len == 0) continue;
        env_count += 1;
    }
    const envp_z = try alloc.alloc(?[*:0]const u8, env_count + 1);
    defer alloc.free(envp_z);
    var idx: usize = 0;
    var it2 = std.mem.splitScalar(u8, env_bytes, 0);
    while (it2.next()) |entry| {
        if (entry.len == 0) continue;
        const copy = try alloc.dupeZ(u8, entry);
        try env_copies.append(alloc, copy);
        envp_z[idx] = copy.ptr;
        idx += 1;
    }
    envp_z[idx] = null;

    var out_pipe: [2]c_int = undefined;
    var err_pipe: [2]c_int = undefined;
    var in_pipe: [2]c_int = undefined;
    if (libc.pipe2(&out_pipe, O_CLOEXEC) != 0) return error.Syscall;
    if (libc.pipe2(&err_pipe, O_CLOEXEC) != 0) return error.Syscall;
    if (libc.pipe2(&in_pipe, O_CLOEXEC) != 0) return error.Syscall;

    var fa: [160]u8 align(16) = undefined;
    const fa_ptr: *anyopaque = @ptrCast(&fa);
    if (libc.posix_spawn_file_actions_init(fa_ptr) != 0) return error.Syscall;
    defer _ = libc.posix_spawn_file_actions_destroy(fa_ptr);

    var devnull: ?c_int = null;
    defer {
        if (devnull) |fd| _ = libc.close(fd);
    }
    _ = libc.posix_spawn_file_actions_adddup2(fa_ptr, out_pipe[1], 1);
    _ = libc.posix_spawn_file_actions_adddup2(fa_ptr, err_pipe[1], 2);
    if (stdin_bytes != null) {
        _ = libc.posix_spawn_file_actions_adddup2(fa_ptr, in_pipe[0], 0);
    } else {
        const dn: c_int = openDevNull() catch return error.Syscall;
        devnull = dn;
        _ = libc.posix_spawn_file_actions_adddup2(fa_ptr, dn, 0);
        _ = libc.posix_spawn_file_actions_addclose(fa_ptr, dn);
    }
    _ = libc.posix_spawn_file_actions_addclose(fa_ptr, out_pipe[0]);
    _ = libc.posix_spawn_file_actions_addclose(fa_ptr, out_pipe[1]);
    _ = libc.posix_spawn_file_actions_addclose(fa_ptr, err_pipe[0]);
    _ = libc.posix_spawn_file_actions_addclose(fa_ptr, err_pipe[1]);
    _ = libc.posix_spawn_file_actions_addclose(fa_ptr, in_pipe[0]);
    _ = libc.posix_spawn_file_actions_addclose(fa_ptr, in_pipe[1]);

    var pid: c_int = undefined;
    const spawn_rc = libc.posix_spawn(&pid, argv_z[0].?, fa_ptr, null, @ptrCast(argv_z.ptr), @ptrCast(envp_z.ptr));
    if (spawn_rc != 0) {
        _ = libc.close(out_pipe[0]);
        _ = libc.close(out_pipe[1]);
        _ = libc.close(err_pipe[0]);
        _ = libc.close(err_pipe[1]);
        _ = libc.close(in_pipe[0]);
        _ = libc.close(in_pipe[1]);
        return if (spawn_rc == @intFromEnum(std.posix.E.NOENT)) SpawnError.SpawnNotFound else SpawnError.SpawnFailed;
    }

    _ = libc.close(out_pipe[1]);
    _ = libc.close(err_pipe[1]);
    _ = libc.close(in_pipe[0]);

    // Drain stderr on a thread so a chatty child can never deadlock us.
    var stderr_out: anyerror![]u8 = error.Syscall;
    const stderr_thread = std.Thread.spawn(.{}, readFdThread, .{ alloc, err_pipe[0], &stderr_out }) catch return error.Syscall;

    if (stdin_bytes) |bytes| {
        var off: usize = 0;
        while (off < bytes.len) {
            const w = libc.write(in_pipe[1], bytes.ptr + off, bytes.len - off);
            if (w < 0) {
                const e: std.posix.E = @enumFromInt(-@as(i32, @intCast(w)));
                if (e == .INTR) continue;
                break;
            }
            off += @intCast(w);
        }
    }
    _ = libc.close(in_pipe[1]);

    const stdout = readFdAlloc(alloc, out_pipe[0]) catch return error.Syscall;
    _ = libc.close(out_pipe[0]);
    stderr_thread.join();
    const stderr = stderr_out catch return error.Syscall;

    var status: c_int = 0;
    _ = libc.waitpid(pid, &status, 0);
    const exit_code: c_int = if ((status & 0x7f) == 0) (status >> 8) & 0xff else -1;

    return .{ .stdout = stdout, .stderr = stderr, .exit_code = exit_code };
}

fn openDevNull() !c_int {
    const flags: c_int = @bitCast(std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    const fd = libc.openat(std.posix.AT.FDCWD, "/dev/null", flags, 0);
    if (fd < 0) return error.Syscall;
    return fd;
}

/// `command_failed` mirror: `<what> (exit <code>): <trimmed stderr>`.
fn commandFailed(alloc: std.mem.Allocator, what: []const u8, code: c_int, stderr: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, stderr, " \t\r\n");
    if (trimmed.len == 0) return std.fmt.allocPrint(alloc, "{s} (exit {d}): no command output", .{ what, code });
    return std.fmt.allocPrint(alloc, "{s} (exit {d}): {s}", .{ what, code, trimmed });
}

// ═══════════════════════════════════════════════════════════════════════════
// Outcome types: every backend operation returns a tagged outcome carrying
// owned error messages (Zig error sets cannot carry payloads, so messages
// travel in the value). The async wrappers convert these to JS rejection
// messages with the ISO_UNAVAILABLE: prefix.
// ═══════════════════════════════════════════════════════════════════════════

const StartOutcome = union(enum) {
    ok: void,
    unavailable: []const u8, // owned
    other: []const u8, // owned
};

// ═══════════════════════════════════════════════════════════════════════════
// Probe / resolve
// ═══════════════════════════════════════════════════════════════════════════

const ProbeResult = struct {
    available: bool,
    reason: ?[]const u8, // owned (allocated from the caller's allocator)
};

const ResolveResult = struct {
    kind: IsoBackendKind,
    candidates: []IsoBackendKind, // owned
    fell_back: bool,
    reason: ?[]const u8, // owned
};

fn probeBackend(alloc: std.mem.Allocator, kind: IsoBackendKind) ProbeResult {
    return switch (kind) {
        .Apfs => probeStub(alloc, "APFS clonefile isolation is only available on macOS"),
        .Projfs => probeStub(alloc, "ProjFS isolation is only available on Windows"),
        .WindowsBlockClone => probeStub(alloc, "Windows block-clone isolation is only available on Windows"),
        .LinuxReflink => if (linux) available() else probeStub(alloc, "Linux FICLONE reflink isolation is only available on Linux"),
        .Btrfs => if (linux) probeBtrfs(alloc) else probeStub(alloc, "btrfs snapshot isolation is only available on Linux"),
        .Overlayfs => if (linux) probeOverlayfs(alloc) else probeStub(alloc, "overlayfs isolation is only available on Linux"),
        .Zfs => if (unix) probeZfs(alloc) else probeStub(alloc, "ZFS clone isolation is only available on Unix platforms"),
        .Rcopy => available(),
    };
}

fn available() ProbeResult {
    return .{ .available = true, .reason = null };
}

fn probeStub(alloc: std.mem.Allocator, msg: []const u8) ProbeResult {
    return .{ .available = false, .reason = alloc.dupe(u8, msg) catch null };
}

fn freeProbeReason(alloc: std.mem.Allocator, reason: ?[]const u8) void {
    if (reason) |r| alloc.free(r);
}

fn probeBtrfs(alloc: std.mem.Allocator) ProbeResult {
    const result = runCommand(alloc, &.{ "btrfs", "version" }, null) catch |e| switch (e) {
        error.SpawnNotFound => return .{ .available = false, .reason = alloc.dupe(u8, "`btrfs` CLI not on PATH") catch null },
        else => return .{ .available = false, .reason = alloc.dupe(u8, "unable to probe btrfs CLI") catch null },
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (result.exit_code == 0) return available();
    return .{ .available = false, .reason = alloc.dupe(u8, "btrfs CLI probe failed") catch null };
}

fn probeOverlayfs(alloc: std.mem.Allocator) ProbeResult {
    if (kernelOverlaySupported(alloc)) return available();
    if (fuseOverlayfsAvailable(alloc)) return available();
    return .{ .available = false, .reason = alloc.dupe(u8, "overlay filesystem unavailable: kernel `overlay` module missing and `fuse-overlayfs` not on PATH") catch null };
}

fn probeZfs(alloc: std.mem.Allocator) ProbeResult {
    if (zfsCommandAvailable(alloc, "version") or zfsCommandAvailableList(alloc)) return available();
    return .{ .available = false, .reason = alloc.dupe(u8, "zfs CLI is unavailable or cannot list datasets") catch null };
}

fn zfsCommandAvailable(alloc: std.mem.Allocator, arg: []const u8) bool {
    const result = runCommand(alloc, &.{ "zfs", arg }, null) catch return false;
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    return result.exit_code == 0;
}

fn zfsCommandAvailableList(alloc: std.mem.Allocator) bool {
    const result = runCommand(alloc, &.{ "zfs", "list", "-H" }, null) catch return false;
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    return result.exit_code == 0;
}

fn kernelOverlaySupported(alloc: std.mem.Allocator) bool {
    const text = readFileAlloc(alloc, "/proc/filesystems") catch return false;
    defer alloc.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t");
        while (words.next()) |word| {
            if (std.mem.eql(u8, word, "overlay")) return true;
        }
    }
    return false;
}

fn fuseOverlayfsAvailable(alloc: std.mem.Allocator) bool {
    const result = runCommand(alloc, &.{ "fuse-overlayfs", "--version" }, null) catch return false;
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    return result.exit_code == 0;
}

/// Rust `resolve`: preferred-probe first, then auto_order, Rcopy as the
/// guaranteed final candidate.
fn resolveBackend(alloc: std.mem.Allocator, preferred: ?IsoBackendKind) ResolveResult {
    var reason: ?[]const u8 = null;
    var candidates = std.ArrayList(IsoBackendKind).empty;
    defer candidates.deinit(alloc);

    if (preferred) |p| {
        const probe = probeBackend(alloc, p);
        if (probe.available) {
            candidates.append(alloc, p) catch {};
        } else {
            reason = probe.reason;
        }
    }

    for (autoOrder()) |candidate| {
        if (preferred) |p| if (candidate == p) continue;
        const probe = probeBackend(alloc, candidate);
        if (probe.available) {
            candidates.append(alloc, candidate) catch {};
        } else if (reason == null) {
            reason = probe.reason;
        } else {
            freeProbeReason(alloc, probe.reason);
        }
    }

    if (candidates.items.len == 0) {
        candidates.append(alloc, .Rcopy) catch {};
    }
    const kind = candidates.items[0];
    const fell_back = if (preferred) |p| (kind != p) else (kind != autoOrder()[0]);
    return .{
        .kind = kind,
        .candidates = candidates.toOwnedSlice(alloc) catch &.{},
        .fell_back = fell_back,
        .reason = reason,
    };
}

// ═══════════════════════════════════════════════════════════════════════════
// LinuxReflink backend (FICLONE ioctl)
// ═══════════════════════════════════════════════════════════════════════════

fn isFicloneUnavailable(e: std.posix.E) bool {
    return switch (e) {
        .XDEV, .OPNOTSUPP, .NOTTY, .INVAL, .NOSYS => true,
        else => false,
    };
}

fn reflinkStart(alloc: std.mem.Allocator, lower: []const u8, merged: []const u8) anyerror!StartOutcome {
    const canonical = canonicalExistingDir(alloc, lower) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "invalid reflink source {s}: {s}", .{ lower, @errorName(e) }) };
    };
    defer alloc.free(canonical);
    prepareDestination(alloc, merged) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "prepare reflink destination {s}: {s}", .{ merged, @errorName(e) }) };
    };

    const outcome = try recursiveReflink(alloc, canonical, merged);
    switch (outcome) {
        .ok => return .ok,
        else => {
            _ = removeTree(alloc, merged) catch {};
            return outcome;
        },
    }
}

fn reflinkStop(alloc: std.mem.Allocator, merged: []const u8) anyerror!StartOutcome {
    const st = pathLstat(alloc, merged) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "unable to remove reflink tree {s}: {s}", .{ merged, @errorName(e) }) };
    };
    if (st == null) return .ok;
    removeTree(alloc, merged) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "unable to remove reflink tree {s}: {s}", .{ merged, @errorName(e) }) };
    };
    return .ok;
}

fn recursiveReflink(alloc: std.mem.Allocator, src: []const u8, dst: []const u8) anyerror!StartOutcome {
    const st = lstatPath(alloc, src) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "symlink_metadata {s}: {s}", .{ src, @errorName(e) }) };
    };
    makeDir(alloc, dst) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "create {s}: {s}", .{ dst, @errorName(e) }) };
    };

    const dirp = opendirPath(alloc, src) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "read_dir {s}: {s}", .{ src, @errorName(e) }) };
    };
    defer _ = libc.closedir(dirp);
    while (libc.readdir(dirp)) |ent| {
        const name = std.mem.sliceTo(&ent.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const src_path = try std.fs.path.join(alloc, &.{ src, name });
        defer alloc.free(src_path);
        const dst_path = try std.fs.path.join(alloc, &.{ dst, name });
        defer alloc.free(dst_path);
        const est = lstatPath(alloc, src_path) catch |e| {
            return .{ .other = try std.fmt.allocPrint(alloc, "symlink_metadata {s}: {s}", .{ src_path, @errorName(e) }) };
        };
        if (isSymlink(est)) {
            copySymlink(alloc, src_path, dst_path) catch |e| {
                return .{ .other = try std.fmt.allocPrint(alloc, "symlink {s}: {s}", .{ dst_path, @errorName(e) }) };
            };
            setTimesNoFollow(alloc, dst_path, est);
        } else if (isDir(est)) {
            const child = try recursiveReflink(alloc, src_path, dst_path);
            switch (child) {
                .ok => {},
                else => return child,
            }
        } else if (isRegular(est)) {
            const clone = try reflinkCloneFile(alloc, src_path, dst_path);
            switch (clone) {
                .ok => {},
                else => return clone,
            }
        } else {
            return .{ .other = try std.fmt.allocPrint(alloc, "unsupported file type in reflink source: {s}", .{src_path}) };
        }
    }

    preserveMode(alloc, dst, st.mode & 0o7777) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "set permissions on {s}: {s}", .{ dst, @errorName(e) }) };
    };
    setTimesNoFollow(alloc, dst, st);
    return .ok;
}

fn reflinkCloneFile(alloc: std.mem.Allocator, src: []const u8, dst: []const u8) anyerror!StartOutcome {
    const st = lstatPath(alloc, src) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "symlink_metadata {s}: {s}", .{ src, @errorName(e) }) };
    };
    const src_pz = try cPath(alloc, src);
    defer alloc.free(src_pz);
    const dst_pz = try cPath(alloc, dst);
    defer alloc.free(dst_pz);
    const rflags: c_int = @bitCast(std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    const src_fd = libc.openat(std.posix.AT.FDCWD, src_pz.ptr, rflags, 0);
    if (src_fd < 0) return .{ .other = try std.fmt.allocPrint(alloc, "open {s}: {s}", .{ src, errnoStr(errnoE()) }) };
    defer _ = libc.close(src_fd);
    const wflags: c_int = @bitCast(std.c.O{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true });
    const dst_fd = libc.openat(std.posix.AT.FDCWD, dst_pz.ptr, wflags, 0o666);
    if (dst_fd < 0) return .{ .other = try std.fmt.allocPrint(alloc, "create {s}: {s}", .{ dst, errnoStr(errnoE()) }) };
    defer _ = libc.close(dst_fd);

    const rc = libc.ioctl(dst_fd, FICLONE, @as(c_ulong, @intCast(src_fd)));
    if (rc != 0) {
        const e = errnoE();
        _ = removeTree(alloc, dst) catch {};
        if (isFicloneUnavailable(e)) {
            return .{ .unavailable = try std.fmt.allocPrint(alloc, "FICLONE unsupported for {s} -> {s}: {s} (os error {d})", .{ src, dst, errnoStr(e), @intFromEnum(e) }) };
        }
        return .{ .other = try std.fmt.allocPrint(alloc, "FICLONE {s} -> {s}: {s} (os error {d})", .{ src, dst, errnoStr(e), @intFromEnum(e) }) };
    }

    preserveMode(alloc, dst, st.mode & 0o7777) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "set permissions on {s}: {s}", .{ dst, @errorName(e) }) };
    };
    setTimesNoFollow(alloc, dst, st);
    return .ok;
}

fn preserveMode(alloc: std.mem.Allocator, path: []const u8, mode: c_uint) !void {
    const pz = try cPath(alloc, path);
    defer alloc.free(pz);
    if (libc.fchmodat(std.posix.AT.FDCWD, pz.ptr, mode, 0) != 0) return error.Syscall;
}

// ═══════════════════════════════════════════════════════════════════════════
// Overlayfs backend (kernel mount(2), fuse-overlayfs fallback)
// ═══════════════════════════════════════════════════════════════════════════

const MountFlavor = enum { kernel, fuse };

const SpinLock = struct {
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    pub fn lock(self: *SpinLock) void {
        while (self.state.swap(1, .acquire) != 0) std.atomic.spinLoopHint();
    }
    pub fn unlock(self: *SpinLock) void {
        _ = self.state.swap(0, .release);
    }
};

var active_mounts_lock: SpinLock = .{};
var active_mounts: std.StringHashMapUnmanaged(MountFlavor) = .empty;

fn overlayStart(alloc: std.mem.Allocator, lower: []const u8, merged: []const u8) anyerror!StartOutcome {
    if (!linux) return .{ .unavailable = try std.fmt.allocPrint(alloc, "overlayfs isolation is only available on Linux", .{}) };
    const canonical = canonicalExistingDir(alloc, lower) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "invalid overlay lower {s}: {s}", .{ lower, @errorName(e) }) };
    };
    defer alloc.free(canonical);
    const merged_abs = absolutize(alloc, merged) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "absolutize {s}: {s}", .{ merged, @errorName(e) }) };
    defer alloc.free(merged_abs);
    const base = std.fs.path.dirname(merged_abs) orelse
        return .{ .other = try std.fmt.allocPrint(alloc, "merged path has no parent: {s}", .{merged_abs}) };
    const upper = try std.fs.path.join(alloc, &.{ base, "upper" });
    defer alloc.free(upper);
    const work = try std.fs.path.join(alloc, &.{ base, "work" });
    defer alloc.free(work);

    removeDirIfExists(alloc, upper) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "remove stale overlay upper {s}: {s}", .{ upper, @errorName(e) }) };
    removeDirIfExists(alloc, work) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "remove stale overlay work {s}: {s}", .{ work, @errorName(e) }) };
    removeDirIfExists(alloc, merged_abs) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "remove stale overlay merged {s}: {s}", .{ merged_abs, @errorName(e) }) };

    makeDir(alloc, upper) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "create upper dir {s}: {s}", .{ upper, @errorName(e) }) };
    makeDir(alloc, work) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "create work dir {s}: {s}", .{ work, @errorName(e) }) };
    makeDir(alloc, merged_abs) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "create merged dir {s}: {s}", .{ merged_abs, @errorName(e) }) };

    const opts = try std.fmt.allocPrint(alloc, "lowerdir={s},upperdir={s},workdir={s}", .{ canonical, upper, work });
    defer alloc.free(opts);

    const kernel_result = try kernelMount(alloc, merged_abs, opts);
    switch (kernel_result) {
        .ok => {
            recordMount(alloc, merged_abs, .kernel) catch {};
            return .ok;
        },
        .unavailable => {
            const fuse_result = try fuseMount(alloc, canonical, upper, work, merged_abs);
            switch (fuse_result) {
                .ok => {
                    recordMount(alloc, merged_abs, .fuse) catch {};
                    return .ok;
                },
                else => return fuse_result,
            }
        },
        else => return kernel_result,
    }
}

fn recordMount(alloc: std.mem.Allocator, merged: []const u8, flavor: MountFlavor) !void {
    active_mounts_lock.lock();
    defer active_mounts_lock.unlock();
    const gop = try active_mounts.getOrPut(alloc, merged);
    if (gop.found_existing) {
        // Refresh the owned key (the caller's slice may be freed).
        const fresh = try alloc.dupe(u8, merged);
        alloc.free(gop.key_ptr.*);
        gop.key_ptr.* = fresh;
    } else {
        gop.key_ptr.* = try alloc.dupe(u8, merged);
    }
    gop.value_ptr.* = flavor;
}

fn overlayStop(alloc: std.mem.Allocator, merged: []const u8) anyerror!StartOutcome {
    if (!linux) return .ok;
    const merged_abs = absolutize(alloc, merged) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "absolutize {s}: {s}", .{ merged, @errorName(e) }) };
    defer alloc.free(merged_abs);

    const flavor: ?MountFlavor = blk: {
        active_mounts_lock.lock();
        defer active_mounts_lock.unlock();
        if (active_mounts.getEntry(merged_abs)) |entry| {
            const key = entry.key_ptr.*;
            const value = entry.value_ptr.*;
            alloc.free(key);
            _ = active_mounts.remove(merged_abs);
            break :blk value;
        }
        break :blk null;
    };

    const umount_result = try switch (flavor orelse .kernel) {
        .fuse => fuseUmount(alloc, merged_abs),
        .kernel => blk: {
            const k = try kernelUmount(alloc, merged_abs);
            break :blk switch (k) {
                .ok => k,
                .unavailable => fuseUmount(alloc, merged_abs),
                else => k,
            };
        },
    };
    switch (umount_result) {
        .ok => {},
        else => return umount_result,
    }

    if (std.fs.path.dirname(merged_abs)) |base| {
        const upper = try std.fs.path.join(alloc, &.{ base, "upper" });
        defer alloc.free(upper);
        removeDirIfExists(alloc, upper) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "remove overlay upper {s}: {s}", .{ upper, @errorName(e) }) };
        const work = try std.fs.path.join(alloc, &.{ base, "work" });
        defer alloc.free(work);
        removeDirIfExists(alloc, work) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "remove overlay work {s}: {s}", .{ work, @errorName(e) }) };
    }
    removeDirIfExists(alloc, merged_abs) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "remove overlay merged {s}: {s}", .{ merged_abs, @errorName(e) }) };
    return .ok;
}

fn kernelMount(alloc: std.mem.Allocator, merged: []const u8, opts: []const u8) anyerror!StartOutcome {
    const target = try cPath(alloc, merged);
    defer alloc.free(target);
    const opts_z = try cPath(alloc, opts);
    defer alloc.free(opts_z);
    const rc = libc.mount("overlay", target.ptr, "overlay", 0, @ptrCast(opts_z.ptr));
    if (rc == 0) return .ok;
    const e = errnoE();
    return switch (e) {
        .PERM, .ACCES, .NODEV, .NOENT, .INVAL => .{ .unavailable = try std.fmt.allocPrint(alloc, "kernel overlay mount denied ({s}); falling back to fuse-overlayfs", .{errnoStr(e)}) },
        else => .{ .other = try std.fmt.allocPrint(alloc, "overlay mount {s}: {s}", .{ merged, errnoStr(e) }) },
    };
}

fn kernelUmount(alloc: std.mem.Allocator, merged: []const u8) anyerror!StartOutcome {
    const target = try cPath(alloc, merged);
    defer alloc.free(target);
    const rc = libc.umount2(target.ptr, MNT_DETACH);
    if (rc == 0) return .ok;
    const e = errnoE();
    return switch (e) {
        .INVAL, .NOENT => .ok, // nothing mounted there
        .PERM, .ACCES => .{ .unavailable = try std.fmt.allocPrint(alloc, "kernel umount denied: {s}", .{errnoStr(e)}) },
        else => .{ .other = try std.fmt.allocPrint(alloc, "umount {s}: {s}", .{ merged, errnoStr(e) }) },
    };
}

fn fuseMount(alloc: std.mem.Allocator, lower: []const u8, upper: []const u8, work: []const u8, merged: []const u8) anyerror!StartOutcome {
    const opts = try std.fmt.allocPrint(alloc, "lowerdir={s},upperdir={s},workdir={s}", .{ lower, upper, work });
    defer alloc.free(opts);
    const argv = [_][]const u8{ "fuse-overlayfs", "-o", opts, merged };
    const result = runCommand(alloc, &argv, null) catch |e| switch (e) {
        error.SpawnNotFound => return .{ .unavailable = try std.fmt.allocPrint(alloc, "fuse-overlayfs not found on PATH; install it to enable overlay isolation", .{}) },
        else => return .{ .other = try std.fmt.allocPrint(alloc, "spawn fuse-overlayfs: {s}", .{@errorName(e)}) },
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (result.exit_code == 0) return .ok;
    return .{ .other = try commandFailed(alloc, "fuse-overlayfs mount failed", result.exit_code, result.stderr) };
}

fn fuseUmount(alloc: std.mem.Allocator, merged: []const u8) anyerror!StartOutcome {
    for ([_][]const u8{ "fusermount3", "fusermount" }) |binary| {
        const argv = [_][]const u8{ binary, "-u", merged };
        const result = runCommand(alloc, &argv, null) catch continue;
        defer alloc.free(result.stdout);
        defer alloc.free(result.stderr);
        if (result.exit_code == 0) return .ok;
    }
    return kernelUmount(alloc, merged);
}

fn removeDirIfExists(alloc: std.mem.Allocator, path: []const u8) !void {
    const st = (try pathLstat(alloc, path)) orelse return;
    if (!isDir(st)) return error.NotDir;
    try removeTree(alloc, path);
}

// ═══════════════════════════════════════════════════════════════════════════
// Btrfs backend (btrfs subvolume snapshot CLI)
// ═══════════════════════════════════════════════════════════════════════════

fn btrfsStart(alloc: std.mem.Allocator, lower: []const u8, merged: []const u8) anyerror!StartOutcome {
    if (!linux) return .{ .unavailable = try std.fmt.allocPrint(alloc, "btrfs snapshot isolation is only available on Linux", .{}) };
    const canonical = canonicalExistingDir(alloc, lower) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "invalid btrfs snapshot source {s}: {s}", .{ lower, @errorName(e) }) };
    };
    defer alloc.free(canonical);
    prepareDestination(alloc, merged) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "prepare btrfs destination {s}: {s}", .{ merged, @errorName(e) }) };
    };

    const argv = [_][]const u8{ "btrfs", "subvolume", "snapshot", canonical, merged };
    const result = runCommand(alloc, &argv, null) catch |e| switch (e) {
        error.SpawnNotFound => return .{ .unavailable = try std.fmt.allocPrint(alloc, "`btrfs` CLI not on PATH", .{}) },
        else => return .{ .other = try std.fmt.allocPrint(alloc, "spawn btrfs subvolume snapshot: {s}", .{@errorName(e)}) },
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (result.exit_code == 0) return .ok;

    _ = deleteSubvolumeOrTree(alloc, merged) catch {};
    const message = try btrfsCommandMessage(alloc, result.stderr, result.stdout);
    defer alloc.free(message);
    if (isUnsupportedBtrfsFailure(alloc, message)) {
        return .{ .unavailable = try std.fmt.allocPrint(alloc, "btrfs snapshot unsupported for {s} -> {s}: {s}", .{ canonical, merged, message }) };
    }
    return .{ .other = try std.fmt.allocPrint(alloc, "btrfs subvolume snapshot {s} -> {s} (exit {d}): {s}", .{ canonical, merged, result.exit_code, message }) };
}

fn btrfsStop(alloc: std.mem.Allocator, merged: []const u8) anyerror!StartOutcome {
    if (!linux) return .ok;
    return deleteSubvolumeOrTree(alloc, merged);
}

fn deleteSubvolumeOrTree(alloc: std.mem.Allocator, path: []const u8) anyerror!StartOutcome {
    const st = (try pathLstat(alloc, path)) orelse return .ok;

    const argv = [_][]const u8{ "btrfs", "subvolume", "delete", path };
    const result = runCommand(alloc, &argv, null) catch |e| switch (e) {
        error.SpawnNotFound => return removeTreeIfPresent(alloc, path, st),
        else => return .{ .other = try std.fmt.allocPrint(alloc, "spawn btrfs subvolume delete: {s}", .{@errorName(e)}) },
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (result.exit_code == 0) return .ok;

    const message = try btrfsCommandMessage(alloc, result.stderr, result.stdout);
    defer alloc.free(message);
    if (isNotSubvolumeFailure(alloc, message) or isUnsupportedBtrfsFailure(alloc, message)) {
        return removeTreeIfPresent(alloc, path, st);
    }
    return .{ .other = try std.fmt.allocPrint(alloc, "btrfs subvolume delete {s} (exit {d}): {s}", .{ path, result.exit_code, message }) };
}

fn removeTreeIfPresent(alloc: std.mem.Allocator, path: []const u8, st: Stat) anyerror!StartOutcome {
    if (isDir(st)) {
        removeTree(alloc, path) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "remove {s}: {s}", .{ path, @errorName(e) }) };
        return .ok;
    }
    const pz = cPath(alloc, path) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "inspect {s}: {s}", .{ path, @errorName(e) }) };
    defer alloc.free(pz);
    if (libc.unlinkat(std.posix.AT.FDCWD, pz.ptr, 0) != 0) return .{ .other = try std.fmt.allocPrint(alloc, "remove {s}: {s}", .{ path, errnoStr(errnoE()) }) };
    return .ok;
}

fn btrfsCommandMessage(alloc: std.mem.Allocator, stderr: []const u8, stdout: []const u8) ![]u8 {
    const stderr_trim = std.mem.trim(u8, stderr, " \t\r\n");
    if (stderr_trim.len > 0) return alloc.dupe(u8, stderr_trim);
    const stdout_trim = std.mem.trim(u8, stdout, " \t\r\n");
    if (stdout_trim.len > 0) return alloc.dupe(u8, stdout_trim);
    return alloc.dupe(u8, "no command output");
}

fn isUnsupportedBtrfsFailure(alloc: std.mem.Allocator, message: []const u8) bool {
    const lower = asciiLower(alloc, message) catch return false;
    defer alloc.free(lower);
    const needles = [_][]const u8{ "not a btrfs filesystem", "not a btrfs file system", "not a subvolume", "not btrfs", "invalid argument", "operation not supported", "inappropriate ioctl" };
    for (needles) |n| {
        if (std.mem.indexOf(u8, lower, n) != null) return true;
    }
    return false;
}

fn isNotSubvolumeFailure(alloc: std.mem.Allocator, message: []const u8) bool {
    const lower = asciiLower(alloc, message) catch return false;
    defer alloc.free(lower);
    const needles = [_][]const u8{ "not a subvolume", "not a btrfs filesystem", "not a btrfs file system" };
    for (needles) |n| {
        if (std.mem.indexOf(u8, lower, n) != null) return true;
    }
    return false;
}

// ═══════════════════════════════════════════════════════════════════════════
// Zfs backend (zfs snapshot + clone CLI)
// ═══════════════════════════════════════════════════════════════════════════

const ZFS_SNAP_PREFIX = "pi-iso-";

fn zfsStart(alloc: std.mem.Allocator, lower: []const u8, merged: []const u8) anyerror!StartOutcome {
    if (!unix) return .{ .unavailable = try std.fmt.allocPrint(alloc, "ZFS clone isolation is only available on Unix platforms", .{}) };
    if (!(zfsCommandAvailable(alloc, "version") or zfsCommandAvailableList(alloc))) {
        return .{ .unavailable = try std.fmt.allocPrint(alloc, "zfs CLI is unavailable or cannot list datasets", .{}) };
    }
    const canonical = canonicalExistingDir(alloc, lower) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "invalid ZFS clone source {s}: {s}", .{ lower, @errorName(e) }) };
    };
    defer alloc.free(canonical);
    const merged_abs = absolutize(alloc, merged) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "absolutize {s}: {s}", .{ merged, @errorName(e) }) };
    defer alloc.free(merged_abs);

    const source = datasetForMountpoint(alloc, canonical) catch |e|
        return .{ .other = try std.fmt.allocPrint(alloc, "zfs list: {s}", .{@errorName(e)}) };
    const source_owned = source orelse
        return .{ .unavailable = try std.fmt.allocPrint(alloc, "{s} is not exactly a mounted ZFS dataset mountpoint", .{canonical}) };
    defer alloc.free(source_owned);

    if (std.fs.path.dirname(merged_abs)) |parent| {
        makePathAll(alloc, parent) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "makePathAll: {s}", .{@errorName(e)}) };
    }
    const stop_outcome = try zfsStop(alloc, merged_abs);
    switch (stop_outcome) {
        .ok => {},
        else => return stop_outcome,
    }

    const suffix = try datasetSuffix(alloc, merged_abs);
    defer alloc.free(suffix);
    const snapshot = try std.fmt.allocPrint(alloc, "{s}@{s}{s}", .{ source_owned, ZFS_SNAP_PREFIX, suffix });
    defer alloc.free(snapshot);
    const child_name = try std.fmt.allocPrint(alloc, "{s}{s}", .{ ZFS_SNAP_PREFIX, suffix });
    defer alloc.free(child_name);
    const clone = try siblingDataset(alloc, source_owned, child_name);
    defer alloc.free(clone);

    const clear_outcome = try clearStaleClone(alloc, clone, source_owned);
    switch (clear_outcome) {
        .ok => {},
        .unavailable => {},
        else => return clear_outcome,
    }
    _ = runZfsStatus(alloc, &.{ "destroy", snapshot }) catch {};

    const snap_result = try runZfsOther(alloc, &.{ "snapshot", snapshot });
    switch (snap_result) {
        .ok => {},
        else => return snap_result,
    }
    const mount_opt = try std.fmt.allocPrint(alloc, "mountpoint={s}", .{merged_abs});
    defer alloc.free(mount_opt);
    const argv = [_][]const u8{ "clone", "-o", mount_opt, snapshot, clone };
    const clone_result = try runZfsOther(alloc, &argv);
    switch (clone_result) {
        .ok => return .ok,
        else => {
            _ = runZfsStatus(alloc, &.{ "destroy", snapshot }) catch {};
            return clone_result;
        },
    }
}

fn zfsStop(alloc: std.mem.Allocator, merged: []const u8) anyerror!StartOutcome {
    if (!unix) return .ok;
    const merged_abs = absolutize(alloc, merged) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "absolutize {s}: {s}", .{ merged, @errorName(e) }) };
    defer alloc.free(merged_abs);
    if (!pathExistsFollow(alloc, merged_abs)) return .ok;
    const dataset = (datasetForMountpoint(alloc, merged_abs) catch null) orelse {
        return removeTreeOutcome(alloc, merged_abs);
    };
    defer alloc.free(dataset);
    const origin = zfsGetValue(alloc, "origin", dataset) catch return removeTreeOutcome(alloc, merged_abs);
    defer alloc.free(origin);
    if (!isOwnClone(dataset, origin)) {
        return .{ .other = try std.fmt.allocPrint(alloc, "refusing to destroy unrelated ZFS dataset {s} mounted at {s}", .{ dataset, merged_abs }) };
    }
    const destroy_outcome = try runZfsOther(alloc, &.{ "destroy", dataset });
    switch (destroy_outcome) {
        .ok => {},
        else => return destroy_outcome,
    }
    return runZfsOther(alloc, &.{ "destroy", origin });
}

fn removeTreeOutcome(alloc: std.mem.Allocator, path: []const u8) anyerror!StartOutcome {
    removeTree(alloc, path) catch |e| {
        switch (e) {
            error.Syscall => {
                if ((try pathLstat(alloc, path)) != null) {
                    return .{ .other = try std.fmt.allocPrint(alloc, "unable to remove ZFS clone mountpoint {s}: {s}", .{ path, errnoStr(errnoE()) }) };
                }
                return .ok;
            },
            else => return .{ .other = try std.fmt.allocPrint(alloc, "unable to remove ZFS clone mountpoint {s}: {s}", .{ path, @errorName(e) }) },
        }
    };
    return .ok;
}

fn datasetForMountpoint(alloc: std.mem.Allocator, path: []const u8) !?[]u8 {
    const output = runZfsOutput(alloc, &.{ "list", "-H", "-o", "name,mountpoint", "-t", "filesystem" }) catch |e| return e;
    defer alloc.free(output.stdout);
    defer alloc.free(output.stderr);
    if (output.exit_code != 0) return error.ZfsListFailed;
    const wanted = try normalizePath(alloc, path);
    defer alloc.free(wanted);
    var lines = std.mem.splitScalar(u8, output.stdout, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const name = fields.next() orelse continue;
        const mountpoint = fields.next() orelse continue;
        if (std.mem.eql(u8, mountpoint, "-") or std.mem.eql(u8, mountpoint, "none") or std.mem.eql(u8, mountpoint, "legacy")) continue;
        const norm_mp = try normalizePath(alloc, mountpoint);
        defer alloc.free(norm_mp);
        if (std.mem.eql(u8, norm_mp, wanted)) {
            const out = try alloc.dupe(u8, name);
            return out;
        }
    }
    return null;
}

fn normalizePath(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var end = path.len;
    while (end > 0 and path[end - 1] == '/') end -= 1;
    if (end == 0) return alloc.dupe(u8, "/");
    return alloc.dupe(u8, path[0..end]);
}

fn clearStaleClone(alloc: std.mem.Allocator, clone: []const u8, source: []const u8) anyerror!StartOutcome {
    const argv = [_][]const u8{ "get", "-H", "-o", "value", "origin", clone };
    const output = runZfsOutput(alloc, &argv) catch |e| switch (e) {
        error.SpawnNotFound => return .{ .unavailable = try std.fmt.allocPrint(alloc, "zfs CLI is unavailable", .{}) },
        else => return .{ .other = try std.fmt.allocPrint(alloc, "zfs get origin {s}: {s}", .{ clone, @errorName(e) }) },
    };
    defer alloc.free(output.stdout);
    defer alloc.free(output.stderr);
    if (output.exit_code == 0) {
        const origin = std.mem.trim(u8, output.stdout, " \t\r\n");
        if (std.mem.startsWith(u8, origin, source) and origin.len > source.len and origin[source.len] == '@' and isOwnSnapshot(origin)) {
            return runZfsOther(alloc, &.{ "destroy", "-r", clone });
        }
        return .{ .other = try std.fmt.allocPrint(alloc, "refusing to destroy existing non-stale ZFS dataset {s}", .{clone}) };
    }
    if (zfsStderrUnavailable(alloc, output.stderr)) return .ok;
    return .{ .other = try std.fmt.allocPrint(alloc, "zfs get origin {s}: {s}", .{ clone, std.mem.trim(u8, output.stderr, " \t\r\n") }) };
}

fn zfsGetValue(alloc: std.mem.Allocator, property: []const u8, dataset: []const u8) ![]u8 {
    const argv = [_][]const u8{ "get", "-H", "-o", "value", property, dataset };
    const output = try runZfsOutput(alloc, &argv);
    defer alloc.free(output.stdout);
    defer alloc.free(output.stderr);
    return alloc.dupe(u8, std.mem.trim(u8, output.stdout, " \t\r\n"));
}

fn runZfsOther(alloc: std.mem.Allocator, args: []const []const u8) anyerror!StartOutcome {
    var full = std.ArrayList([]const u8).empty;
    defer full.deinit(alloc);
    full.append(alloc, "zfs") catch return error.OutOfMemory;
    full.appendSlice(alloc, args) catch return error.OutOfMemory;
    const result = runCommand(alloc, full.items, null) catch |e| switch (e) {
        error.SpawnNotFound => return .{ .unavailable = try std.fmt.allocPrint(alloc, "zfs CLI is unavailable", .{}) },
        else => return .{ .other = try std.fmt.allocPrint(alloc, "unable to execute zfs: {s}", .{@errorName(e)}) },
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (result.exit_code == 0) return .ok;
    const stderr_trim = std.mem.trim(u8, result.stderr, " \t\r\n");
    if (zfsStderrUnavailable(alloc, stderr_trim)) {
        return .{ .unavailable = try alloc.dupe(u8, stderr_trim) };
    }
    return .{ .other = try std.fmt.allocPrint(alloc, "zfs failed: {s}", .{stderr_trim}) };
}

fn runZfsOutput(alloc: std.mem.Allocator, args: []const []const u8) anyerror!CommandResult {
    var full = std.ArrayList([]const u8).empty;
    defer full.deinit(alloc);
    full.append(alloc, "zfs") catch return error.OutOfMemory;
    full.appendSlice(alloc, args) catch return error.OutOfMemory;
    return runCommand(alloc, full.items, null) catch |e| switch (e) {
        error.SpawnNotFound => error.SpawnNotFound,
        error.SpawnFailed => error.SpawnFailed,
        else => e,
    };
}

fn runZfsStatus(alloc: std.mem.Allocator, args: []const []const u8) !void {
    var full = std.ArrayList([]const u8).empty;
    defer full.deinit(alloc);
    full.append(alloc, "zfs") catch return error.OutOfMemory;
    full.appendSlice(alloc, args) catch return error.OutOfMemory;
    const result = runCommand(alloc, full.items, null) catch return;
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
}

fn zfsStderrUnavailable(alloc: std.mem.Allocator, stderr: []const u8) bool {
    const lower = asciiLower(alloc, stderr) catch return false;
    defer alloc.free(lower);
    const needles = [_][]const u8{
        "dataset does not exist",
        "no datasets available",
        "not a zfs filesystem",
        "not a zfs file system",
        "operation not supported",
        "not supported",
        "no such pool",
        "modules are not loaded",
        "failed to initialize libzfs",
    };
    for (needles) |n| {
        if (std.mem.indexOf(u8, lower, n) != null) return true;
    }
    return false;
}

fn siblingDataset(alloc: std.mem.Allocator, source: []const u8, child: []const u8) ![]u8 {
    if (std.mem.lastIndexOfScalar(u8, source, '/')) |idx| {
        return std.fmt.allocPrint(alloc, "{s}/{s}", .{ source[0..idx], child });
    }
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ source, child });
}

fn datasetSuffix(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const normalized = try normalizePath(alloc, path);
    defer alloc.free(normalized);
    const a = fnv1a64(normalized, 0xcbf29ce484222325);
    const b = fnv1a64(normalized, 0x84222325cbf29ce4 ^ normalized.len);
    return std.fmt.allocPrint(alloc, "{x:0>16}-{x:0>16}", .{ a, b });
}

fn fnv1a64(bytes: []const u8, seed: u64) u64 {
    var hash = seed;
    for (bytes) |byte| {
        hash ^= byte;
        hash = hash *% 0x100000001b3;
    }
    return hash;
}

fn isOwnName(name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, ZFS_SNAP_PREFIX)) return false;
    for (name[ZFS_SNAP_PREFIX.len..]) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.' or byte == ':';
        if (!ok) return false;
    }
    return true;
}

fn isOwnSnapshot(snapshot: []const u8) bool {
    const idx = std.mem.lastIndexOfScalar(u8, snapshot, '@') orelse return false;
    return isOwnName(snapshot[idx + 1 ..]);
}

fn isOwnClone(dataset: []const u8, origin: []const u8) bool {
    const idx = std.mem.lastIndexOfScalar(u8, dataset, '/') orelse return false;
    return isOwnName(dataset[idx + 1 ..]) and isOwnSnapshot(origin);
}

// ═══════════════════════════════════════════════════════════════════════════
// Rcopy backend (git worktree or plain recursive copy)
// ═══════════════════════════════════════════════════════════════════════════

fn rcopyStart(alloc: std.mem.Allocator, lower: []const u8, merged: []const u8) anyerror!StartOutcome {
    const canonical = canonicalExistingDir(alloc, lower) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "invalid rcopy source {s}: {s}", .{ lower, @errorName(e) }) };
    };
    defer alloc.free(canonical);
    const merged_abs = absolutize(alloc, merged) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "absolutize {s}: {s}", .{ merged, @errorName(e) }) };
    defer alloc.free(merged_abs);
    prepareDestination(alloc, merged_abs) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "prepare rcopy destination {s}: {s}", .{ merged_abs, @errorName(e) }) };
    };

    if (isGitWorktree(alloc, canonical)) {
        const add_outcome = try gitWorktreeAdd(alloc, canonical, merged_abs);
        switch (add_outcome) {
            .ok => {},
            else => return add_outcome,
        }
        return seedDirtyState(alloc, canonical, merged_abs);
    }
    return recursiveCopy(alloc, canonical, merged_abs);
}

fn rcopyStop(alloc: std.mem.Allocator, merged: []const u8) anyerror!StartOutcome {
    if (isGitWorktree(alloc, merged)) {
        _ = gitWorktreeRemove(alloc, merged) catch {};
    }
    const st = pathLstat(alloc, merged) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "unable to remove {s}: {s}", .{ merged, @errorName(e) }) };
    };
    if (st == null) return .ok;
    removeTree(alloc, merged) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "unable to remove {s}: {s}", .{ merged, @errorName(e) }) };
    };
    return .ok;
}

fn isGitWorktree(alloc: std.mem.Allocator, path: []const u8) bool {
    const git_path = std.fs.path.join(alloc, &.{ path, ".git" }) catch return false;
    defer alloc.free(git_path);
    return pathLstat(alloc, git_path) catch null != null;
}

fn gitWorktreeAdd(alloc: std.mem.Allocator, lower: []const u8, merged: []const u8) anyerror!StartOutcome {
    const argv = [_][]const u8{ "git", "-C", lower, "worktree", "add", "--detach", merged, "HEAD" };
    const result = runCommand(alloc, &argv, null) catch |e| switch (e) {
        error.SpawnNotFound => return .{ .unavailable = try std.fmt.allocPrint(alloc, "`git` not on PATH; rcopy cannot materialise a worktree from a git source", .{}) },
        else => return .{ .other = try std.fmt.allocPrint(alloc, "spawn git worktree add: {s}", .{@errorName(e)}) },
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (result.exit_code == 0) return .ok;
    return .{ .other = try commandFailed(alloc, "git worktree add", result.exit_code, result.stderr) };
}

fn gitWorktreeRemove(alloc: std.mem.Allocator, merged: []const u8) anyerror!StartOutcome {
    const argv = [_][]const u8{ "git", "-C", merged, "worktree", "remove", "--force", merged };
    const result = runCommand(alloc, &argv, null) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "spawn git worktree remove: {s}", .{@errorName(e)}) };
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (result.exit_code == 0) return .ok;
    return .{ .other = try commandFailed(alloc, "git worktree remove", result.exit_code, result.stderr) };
}

/// Three passes mirroring `git status` at `lower`: staged → index+worktree,
/// unstaged → worktree, untracked → recursive copy.
fn seedDirtyState(alloc: std.mem.Allocator, lower: []const u8, merged: []const u8) anyerror!StartOutcome {
    const staged = gitCapture(alloc, lower, &.{ "diff", "--binary", "--no-color", "--cached" }) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "git diff --cached: {s}", .{@errorName(e)}) };
    };
    defer alloc.free(staged.stdout);
    defer alloc.free(staged.stderr);
    if (staged.stdout.len > 0) {
        const a1 = try gitApply(alloc, merged, staged.stdout, &.{"--cached"});
        switch (a1) {
            .ok => {},
            else => return a1,
        }
        const a2 = try gitApply(alloc, merged, staged.stdout, &.{});
        switch (a2) {
            .ok => {},
            else => return a2,
        }
    }

    const unstaged = gitCapture(alloc, lower, &.{ "diff", "--binary", "--no-color" }) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "git diff: {s}", .{@errorName(e)}) };
    };
    defer alloc.free(unstaged.stdout);
    defer alloc.free(unstaged.stderr);
    if (unstaged.stdout.len > 0) {
        const a3 = try gitApply(alloc, merged, unstaged.stdout, &.{});
        switch (a3) {
            .ok => {},
            else => return a3,
        }
    }

    const untracked = gitCapture(alloc, lower, &.{ "ls-files", "--others", "--exclude-standard", "-z" }) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "git ls-files: {s}", .{@errorName(e)}) };
    };
    defer alloc.free(untracked.stdout);
    defer alloc.free(untracked.stderr);
    var it = std.mem.splitScalar(u8, untracked.stdout, 0);
    while (it.next()) |rel| {
        if (rel.len == 0) continue;
        const src = try std.fs.path.join(alloc, &.{ lower, rel });
        defer alloc.free(src);
        const dst = try std.fs.path.join(alloc, &.{ merged, rel });
        defer alloc.free(dst);
        if (std.fs.path.dirname(dst)) |parent| {
            makePathAll(alloc, parent) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "makePathAll: {s}", .{@errorName(e)}) };
        }
        const copy_outcome = try copyPath(alloc, src, dst);
        switch (copy_outcome) {
            .ok => {},
            else => return copy_outcome,
        }
    }
    return .ok;
}

fn gitCapture(alloc: std.mem.Allocator, cwd: []const u8, args: []const []const u8) anyerror!CommandResult {
    var full = std.ArrayList([]const u8).empty;
    defer full.deinit(alloc);
    full.append(alloc, "git") catch return error.OutOfMemory;
    full.append(alloc, "-C") catch return error.OutOfMemory;
    full.append(alloc, cwd) catch return error.OutOfMemory;
    full.appendSlice(alloc, args) catch return error.OutOfMemory;
    const result = runCommand(alloc, full.items, null) catch |e| switch (e) {
        error.SpawnNotFound => return error.CommandMissing,
        else => return error.GitSpawnFailed,
    };
    if (result.exit_code != 0) {
        alloc.free(result.stdout);
        alloc.free(result.stderr);
        return error.GitFailed;
    }
    return result;
}

fn gitApply(alloc: std.mem.Allocator, cwd: []const u8, patch: []const u8, extra: []const []const u8) anyerror!StartOutcome {
    var full = std.ArrayList([]const u8).empty;
    defer full.deinit(alloc);
    full.append(alloc, "git") catch return error.OutOfMemory;
    full.append(alloc, "-C") catch return error.OutOfMemory;
    full.append(alloc, cwd) catch return error.OutOfMemory;
    full.append(alloc, "apply") catch return error.OutOfMemory;
    full.append(alloc, "--binary") catch return error.OutOfMemory;
    full.append(alloc, "--whitespace=nowarn") catch return error.OutOfMemory;
    full.appendSlice(alloc, extra) catch return error.OutOfMemory;
    const result = runCommand(alloc, full.items, patch) catch |e| switch (e) {
        error.SpawnNotFound => return .{ .unavailable = try std.fmt.allocPrint(alloc, "`git` not on PATH; rcopy cannot seed dirty state from a git source", .{}) },
        else => return .{ .other = try std.fmt.allocPrint(alloc, "spawn git apply: {s}", .{@errorName(e)}) },
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (result.exit_code == 0) return .ok;
    return .{ .other = try commandFailed(alloc, "git apply", result.exit_code, result.stderr) };
}

fn copyPath(alloc: std.mem.Allocator, src: []const u8, dst: []const u8) anyerror!StartOutcome {
    const st = lstatPath(alloc, src) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "stat {s}: {s}", .{ src, @errorName(e) }) };
    if (isSymlink(st)) {
        copySymlink(alloc, src, dst) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "symlink {s}: {s}", .{ dst, @errorName(e) }) };
        return .ok;
    }
    if (isDir(st)) {
        makeDir(alloc, dst) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "create {s}: {s}", .{ dst, @errorName(e) }) };
        const contents = try copyDirContents(alloc, src, dst);
        switch (contents) {
            .ok => {},
            else => return contents,
        }
        setTimesNoFollow(alloc, dst, st);
        return .ok;
    }
    copyFileFull(alloc, src, dst) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "copy {s} -> {s}: {s}", .{ src, dst, @errorName(e) }) };
    return .ok;
}

fn recursiveCopy(alloc: std.mem.Allocator, lower: []const u8, merged: []const u8) anyerror!StartOutcome {
    makeDir(alloc, merged) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "create {s}: {s}", .{ merged, @errorName(e) }) };
    return copyDirContents(alloc, lower, merged);
}

fn copyDirContents(alloc: std.mem.Allocator, src: []const u8, dst: []const u8) anyerror!StartOutcome {
    const dirp = opendirPath(alloc, src) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "read_dir {s}: {s}", .{ src, @errorName(e) }) };
    defer _ = libc.closedir(dirp);
    while (libc.readdir(dirp)) |ent| {
        const name = std.mem.sliceTo(&ent.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const src_path = try std.fs.path.join(alloc, &.{ src, name });
        defer alloc.free(src_path);
        const dst_path = try std.fs.path.join(alloc, &.{ dst, name });
        defer alloc.free(dst_path);
        const est = lstatPath(alloc, src_path) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "stat {s}: {s}", .{ src_path, @errorName(e) }) };
        if (isSymlink(est)) {
            copySymlink(alloc, src_path, dst_path) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "symlink {s}: {s}", .{ dst_path, @errorName(e) }) };
        } else if (isDir(est)) {
            makeDir(alloc, dst_path) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "create {s}: {s}", .{ dst_path, @errorName(e) }) };
            const contents = try copyDirContents(alloc, src_path, dst_path);
            switch (contents) {
                .ok => {},
                else => return contents,
            }
            setTimesNoFollow(alloc, dst_path, est);
        } else {
            copyFileFull(alloc, src_path, dst_path) catch |e| return .{ .other = try std.fmt.allocPrint(alloc, "copy {s} -> {s}: {s}", .{ src_path, dst_path, @errorName(e) }) };
        }
    }
    return .ok;
}

// ═══════════════════════════════════════════════════════════════════════════
// Backend dispatch
// ═══════════════════════════════════════════════════════════════════════════

fn backendStart(alloc: std.mem.Allocator, kind: IsoBackendKind, lower: []const u8, merged: []const u8) anyerror!StartOutcome {
    return switch (kind) {
        .Apfs => .{ .unavailable = try std.fmt.allocPrint(alloc, "APFS clonefile isolation is only available on macOS", .{}) },
        .Projfs => .{ .unavailable = try std.fmt.allocPrint(alloc, "ProjFS isolation is only available on Windows", .{}) },
        .WindowsBlockClone => .{ .unavailable = try std.fmt.allocPrint(alloc, "Windows block-clone isolation is only available on Windows", .{}) },
        .LinuxReflink => if (linux) reflinkStart(alloc, lower, merged) else .{ .unavailable = try std.fmt.allocPrint(alloc, "Linux FICLONE reflink isolation is only available on Linux", .{}) },
        .Overlayfs => overlayStart(alloc, lower, merged),
        .Btrfs => btrfsStart(alloc, lower, merged),
        .Zfs => zfsStart(alloc, lower, merged),
        .Rcopy => rcopyStart(alloc, lower, merged),
    };
}

fn backendStop(alloc: std.mem.Allocator, kind: IsoBackendKind, merged: []const u8) anyerror!StartOutcome {
    return switch (kind) {
        .Apfs, .Projfs, .WindowsBlockClone => .ok,
        .LinuxReflink => if (linux) reflinkStop(alloc, merged) else .ok,
        .Overlayfs => overlayStop(alloc, merged),
        .Btrfs => btrfsStop(alloc, merged),
        .Zfs => zfsStop(alloc, merged),
        .Rcopy => rcopyStop(alloc, merged),
    };
}

// ═══════════════════════════════════════════════════════════════════════════
// Diff — Myers (ported from `similar` 2.7.0, which pi-iso uses) + git mode
// ═══════════════════════════════════════════════════════════════════════════

const FileChange = struct {
    path: []const u8, // owned
    op: IsoChangeKind,
    diff: ?[]const u8, // owned
};

const Diff = struct {
    files: []FileChange,

    pub fn deinit(self: *const Diff, alloc: std.mem.Allocator) void {
        for (self.files) |f| {
            alloc.free(f.path);
            if (f.diff) |d| alloc.free(d);
        }
        alloc.free(self.files);
    }
};

const DiffOutcome = union(enum) {
    ok: Diff,
    unavailable: []const u8, // owned
    other: []const u8, // owned
};

const DiffOp = union(enum) {
    Equal: struct { old_index: usize, new_index: usize, len: usize },
    Delete: struct { old_index: usize, old_len: usize, new_index: usize },
    Insert: struct { old_index: usize, new_index: usize, new_len: usize },
    Replace: struct { old_index: usize, old_len: usize, new_index: usize, new_len: usize },

    fn tag(self: DiffOp) DiffOpTag {
        return switch (self) {
            .Equal => .equal,
            .Delete => .delete,
            .Insert => .insert,
            .Replace => .replace,
        };
    }

    fn oldRange(self: DiffOp) [2]usize {
        return switch (self) {
            .Equal => |e| .{ e.old_index, e.old_index + e.len },
            .Delete => |d| .{ d.old_index, d.old_index + d.old_len },
            .Insert => |i| .{ i.old_index, i.old_index },
            .Replace => |r| .{ r.old_index, r.old_index + r.old_len },
        };
    }

    fn newRange(self: DiffOp) [2]usize {
        return switch (self) {
            .Equal => |e| .{ e.new_index, e.new_index + e.len },
            .Delete => |d| .{ d.new_index, d.new_index },
            .Insert => |i| .{ i.new_index, i.new_index + i.new_len },
            .Replace => |r| .{ r.new_index, r.new_index + r.new_len },
        };
    }

    fn is_empty(self: DiffOp) bool {
        const o = self.oldRange();
        const n = self.newRange();
        return o[0] >= o[1] and n[0] >= n[1];
    }

    fn shiftLeft(self: *DiffOp, amount: usize) void {
        self.adjust(amount, true, 0, false);
    }

    fn shiftRight(self: *DiffOp, amount: usize) void {
        self.adjust(amount, false, 0, false);
    }

    fn growLeft(self: *DiffOp, amount: usize) void {
        self.adjust(amount, true, amount, false);
    }

    fn growRight(self: *DiffOp, amount: usize) void {
        self.adjust(0, false, amount, false);
    }

    fn shrinkLeft(self: *DiffOp, amount: usize) void {
        self.adjust(0, false, amount, true);
    }

    fn shrinkRight(self: *DiffOp, amount: usize) void {
        self.adjust(amount, false, amount, true);
    }

    fn adjust(self: *DiffOp, offset_amount: usize, offset_sub: bool, len_amount: usize, len_sub: bool) void {
        const adj = struct {
            fn modify(val: *usize, amount: usize, sub: bool) void {
                if (sub) {
                    val.* -= amount;
                } else {
                    val.* += amount;
                }
            }
        };
        switch (self.*) {
            .Equal => |*e| {
                adj.modify(&e.old_index, offset_amount, offset_sub);
                adj.modify(&e.new_index, offset_amount, offset_sub);
                adj.modify(&e.len, len_amount, len_sub);
            },
            .Delete => |*d| {
                adj.modify(&d.old_index, offset_amount, offset_sub);
                adj.modify(&d.old_len, len_amount, len_sub);
                adj.modify(&d.new_index, offset_amount, offset_sub);
            },
            .Insert => |*i| {
                adj.modify(&i.old_index, offset_amount, offset_sub);
                adj.modify(&i.new_index, offset_amount, offset_sub);
                adj.modify(&i.new_len, len_amount, len_sub);
            },
            .Replace => |*r| {
                adj.modify(&r.old_index, offset_amount, offset_sub);
                adj.modify(&r.old_len, len_amount, len_sub);
                adj.modify(&r.new_index, offset_amount, offset_sub);
                adj.modify(&r.new_len, len_amount, len_sub);
            },
        }
    }
};

const DiffOpTag = enum { equal, delete, insert, replace };

fn commonPrefixLen(old: []const []const u8, old_range: [2]usize, new: []const []const u8, new_range: [2]usize) usize {
    var count: usize = 0;
    while (old_range[0] + count < old_range[1] and new_range[0] + count < new_range[1]) : (count += 1) {
        if (!std.mem.eql(u8, old[old_range[0] + count], new[new_range[0] + count])) break;
    }
    return count;
}

fn commonSuffixLen(old: []const []const u8, old_range: [2]usize, new: []const []const u8, new_range: [2]usize) usize {
    var count: usize = 0;
    while (count < old_range[1] - old_range[0] and count < new_range[1] - new_range[0]) : (count += 1) {
        if (!std.mem.eql(u8, old[old_range[1] - 1 - count], new[new_range[1] - 1 - count])) break;
    }
    return count;
}

fn vGet(v: []usize, offset: usize, k: isize) usize {
    return v[@intCast(k + @as(isize, @intCast(offset)))];
}

fn vSet(v: []usize, offset: usize, k: isize, x: usize) void {
    v[@intCast(k + @as(isize, @intCast(offset)))] = x;
}

fn maxD(len1: usize, len2: usize) usize {
    return (len1 + len2 + 1) / 2 + 1;
}

fn findMiddleSnake(
    old: []const []const u8,
    old_range: [2]usize,
    new: []const []const u8,
    new_range: [2]usize,
    vf: []usize,
    vb: []usize,
    offset: usize,
) ?[2]usize {
    const n = old_range[1] - old_range[0];
    const m = new_range[1] - new_range[0];
    const delta: isize = @as(isize, @intCast(n)) - @as(isize, @intCast(m));
    const odd = (delta & 1) == 1;
    vSet(vf, offset, 1, 0);
    vSet(vb, offset, 1, 0);
    const d_max: isize = @intCast(maxD(n, m));

    var d: isize = 0;
    while (d < d_max) : (d += 1) {
        // Forward path (k descending, step 2 — matches similar's iterator)
        var k: isize = d;
        while (k >= -d) : (k -= 2) {
            const take_down = k == -d or (k != d and vGet(vf, offset, k - 1) < vGet(vf, offset, k + 1));
            var x: usize = if (take_down) vGet(vf, offset, k + 1) else vGet(vf, offset, k - 1) + 1;
            const y: usize = @intCast(@as(isize, @intCast(x)) - k);
            const x0 = x;
            const y0 = y;
            if (x < old_range[1] - old_range[0] and y < new_range[1] - new_range[0]) {
                const advance = commonPrefixLen(old, .{ old_range[0] + x, old_range[1] }, new, .{ new_range[0] + y, new_range[1] });
                x += advance;
            }
            vSet(vf, offset, k, x);
            if (odd and @abs(k - delta) <= (d - 1)) {
                if (vGet(vf, offset, k) + vGet(vb, offset, -(k - delta)) >= n) {
                    return .{ x0 + old_range[0], y0 + new_range[0] };
                }
            }
        }

        // Backward path
        k = d;
        while (k >= -d) : (k -= 2) {
            const take_down = k == -d or (k != d and vGet(vb, offset, k - 1) < vGet(vb, offset, k + 1));
            var x: usize = if (take_down) vGet(vb, offset, k + 1) else vGet(vb, offset, k - 1) + 1;
            var y: usize = @intCast(@as(isize, @intCast(x)) - k);
            if (x < n and y < m) {
                const advance = commonSuffixLen(old, .{ old_range[0], old_range[0] + n - x }, new, .{ new_range[0], new_range[0] + m - y });
                x += advance;
                y += advance;
            }
            vSet(vb, offset, k, x);
            if (!odd and @abs(k - delta) <= d) {
                if (vGet(vb, offset, k) + vGet(vf, offset, -(k - delta)) >= n) {
                    return .{ n - x + old_range[0], m - y + new_range[0] };
                }
            }
        }
    }
    return null;
}

fn conquer(
    alloc: std.mem.Allocator,
    ops: *std.ArrayList(DiffOp),
    old: []const []const u8,
    old_range: [2]usize,
    new: []const []const u8,
    new_range: [2]usize,
    vf: []usize,
    vb: []usize,
    offset: usize,
) !void {
    const prefix = commonPrefixLen(old, old_range, new, new_range);
    if (prefix > 0) {
        try ops.append(alloc, .{ .Equal = .{ .old_index = old_range[0], .new_index = new_range[0], .len = prefix } });
    }
    const o_start = old_range[0] + prefix;
    const n_start = new_range[0] + prefix;
    const suffix = commonSuffixLen(old, .{ o_start, old_range[1] }, new, .{ n_start, new_range[1] });
    const o_suf = old_range[1] - suffix;
    const n_suf = new_range[1] - suffix;
    const o_end = old_range[1] - suffix;
    const n_end = new_range[1] - suffix;

    if (o_start == o_end and n_start == n_end) {
        // nothing
    } else if (n_start == n_end) {
        try ops.append(alloc, .{ .Delete = .{ .old_index = o_start, .old_len = o_end - o_start, .new_index = n_start } });
    } else if (o_start == o_end) {
        try ops.append(alloc, .{ .Insert = .{ .old_index = o_start, .new_index = n_start, .new_len = n_end - n_start } });
    } else if (findMiddleSnake(old, .{ o_start, o_end }, new, .{ n_start, n_end }, vf, vb, offset)) |snake| {
        try conquer(alloc, ops, old, .{ o_start, snake[0] }, new, .{ n_start, snake[1] }, vf, vb, offset);
        try conquer(alloc, ops, old, .{ snake[0], o_end }, new, .{ snake[1], n_end }, vf, vb, offset);
    } else {
        try ops.append(alloc, .{ .Delete = .{ .old_index = o_start, .old_len = o_end - o_start, .new_index = n_start } });
        try ops.append(alloc, .{ .Insert = .{ .old_index = o_start, .new_index = n_start, .new_len = n_end - n_start } });
    }

    if (suffix > 0) {
        try ops.append(alloc, .{ .Equal = .{ .old_index = o_suf, .new_index = n_suf, .len = suffix } });
    }
}

/// Compact semantic cleanup (`cleanup_diff_ops` from similar's compact.rs).
fn cleanupDiffOps(alloc: std.mem.Allocator, ops: *std.ArrayList(DiffOp), old: []const []const u8, new: []const []const u8) !void {
    var pointer: usize = 0;
    while (pointer < ops.items.len) {
        if (ops.items[pointer].tag() == .delete) {
            pointer = try shiftOpsUp(alloc, ops, old, new, pointer);
            pointer = try shiftOpsDown(alloc, ops, old, new, pointer);
        }
        pointer += 1;
    }
    pointer = 0;
    while (pointer < ops.items.len) {
        if (ops.items[pointer].tag() == .insert) {
            pointer = try shiftOpsUp(alloc, ops, old, new, pointer);
            pointer = try shiftOpsDown(alloc, ops, old, new, pointer);
        }
        pointer += 1;
    }
}

fn shiftOpsUp(alloc: std.mem.Allocator, ops: *std.ArrayList(DiffOp), old: []const []const u8, new: []const []const u8, start: usize) !usize {
    var pointer = start;
    while (pointer > 0) {
        const this_op = ops.items[pointer];
        const prev_op = ops.items[pointer - 1];
        switch (this_op.tag()) {
            .insert => switch (prev_op.tag()) {
                .equal => {
                    const suffix_len = commonSuffixLen(old, prev_op.oldRange(), new, this_op.newRange());
                    if (suffix_len > 0) {
                        if (pointer + 1 < ops.items.len and ops.items[pointer + 1].tag() == .equal) {
                            ops.items[pointer + 1].growLeft(suffix_len);
                        } else {
                            const pr = prev_op.oldRange();
                            const nr = this_op.newRange();
                            try ops.insert(alloc, pointer + 1, .{ .Equal = .{ .old_index = pr[1] - suffix_len, .new_index = nr[1] - suffix_len, .len = suffix_len } });
                        }
                        ops.items[pointer].shiftLeft(suffix_len);
                        ops.items[pointer - 1].shrinkLeft(suffix_len);
                        if (ops.items[pointer - 1].is_empty()) {
                            _ = ops.orderedRemove(pointer - 1);
                            pointer -= 1;
                        }
                    } else if (ops.items[pointer - 1].is_empty()) {
                        _ = ops.orderedRemove(pointer - 1);
                        pointer -= 1;
                    } else {
                        break;
                    }
                },
                .delete => {
                    std.mem.swap(DiffOp, &ops.items[pointer - 1], &ops.items[pointer]);
                    pointer -= 1;
                },
                .insert => {
                    ops.items[pointer - 1].growRight(this_op.newRange()[1] - this_op.newRange()[0]);
                    _ = ops.orderedRemove(pointer);
                    pointer -= 1;
                },
                else => unreachable,
            },
            .delete => switch (prev_op.tag()) {
                .equal => {
                    const suffix_len = commonSuffixLen(old, prev_op.oldRange(), new, this_op.newRange());
                    if (suffix_len != 0) {
                        if (pointer + 1 < ops.items.len and ops.items[pointer + 1].tag() == .equal) {
                            ops.items[pointer + 1].growLeft(suffix_len);
                        } else {
                            const pr = prev_op.oldRange();
                            const nr = this_op.newRange();
                            try ops.insert(alloc, pointer + 1, .{ .Equal = .{ .old_index = pr[1] - suffix_len, .new_index = nr[1] - suffix_len, .len = (pr[1] - pr[0]) - suffix_len } });
                        }
                        ops.items[pointer].shiftLeft(suffix_len);
                        ops.items[pointer - 1].shrinkLeft(suffix_len);
                        if (ops.items[pointer - 1].is_empty()) {
                            _ = ops.orderedRemove(pointer - 1);
                            pointer -= 1;
                        }
                    } else if (ops.items[pointer - 1].is_empty()) {
                        _ = ops.orderedRemove(pointer - 1);
                        pointer -= 1;
                    } else {
                        break;
                    }
                },
                .insert => {
                    std.mem.swap(DiffOp, &ops.items[pointer - 1], &ops.items[pointer]);
                    pointer -= 1;
                },
                .delete => {
                    ops.items[pointer - 1].growRight(this_op.oldRange()[1] - this_op.oldRange()[0]);
                    _ = ops.orderedRemove(pointer);
                    pointer -= 1;
                },
                else => unreachable,
            },
            else => unreachable,
        }
    }
    return pointer;
}

fn shiftOpsDown(alloc: std.mem.Allocator, ops: *std.ArrayList(DiffOp), old: []const []const u8, new: []const []const u8, start: usize) !usize {
    var pointer = start;
    while (pointer + 1 < ops.items.len) {
        const this_op = ops.items[pointer];
        const next_op = ops.items[pointer + 1];
        switch (this_op.tag()) {
            .insert => switch (next_op.tag()) {
                .equal => {
                    const prefix_len = commonPrefixLen(old, next_op.oldRange(), new, this_op.newRange());
                    if (prefix_len > 0) {
                        if (pointer > 0 and ops.items[pointer - 1].tag() == .equal) {
                            ops.items[pointer - 1].growRight(prefix_len);
                        } else {
                            const nr = next_op.oldRange();
                            const ir = this_op.newRange();
                            try ops.insert(alloc, pointer, .{ .Equal = .{ .old_index = nr[0], .new_index = ir[0], .len = prefix_len } });
                            pointer += 1;
                        }
                        ops.items[pointer].shiftRight(prefix_len);
                        ops.items[pointer + 1].shrinkRight(prefix_len);
                        if (ops.items[pointer + 1].is_empty()) {
                            _ = ops.orderedRemove(pointer + 1);
                        }
                    } else if (ops.items[pointer + 1].is_empty()) {
                        _ = ops.orderedRemove(pointer + 1);
                    } else {
                        break;
                    }
                },
                .delete => {
                    std.mem.swap(DiffOp, &ops.items[pointer], &ops.items[pointer + 1]);
                    pointer += 1;
                },
                .insert => {
                    ops.items[pointer].growRight(next_op.newRange()[1] - next_op.newRange()[0]);
                    _ = ops.orderedRemove(pointer + 1);
                },
                else => unreachable,
            },
            .delete => switch (next_op.tag()) {
                .equal => {
                    const prefix_len = commonPrefixLen(old, next_op.oldRange(), new, this_op.newRange());
                    if (prefix_len > 0) {
                        if (pointer > 0 and ops.items[pointer - 1].tag() == .equal) {
                            ops.items[pointer - 1].growRight(prefix_len);
                        } else {
                            const nr = next_op.oldRange();
                            const dr = this_op.newRange();
                            try ops.insert(alloc, pointer, .{ .Equal = .{ .old_index = nr[0], .new_index = dr[0], .len = prefix_len } });
                            pointer += 1;
                        }
                        ops.items[pointer].shiftRight(prefix_len);
                        ops.items[pointer + 1].shrinkRight(prefix_len);
                        if (ops.items[pointer + 1].is_empty()) {
                            _ = ops.orderedRemove(pointer + 1);
                        }
                    } else if (ops.items[pointer + 1].is_empty()) {
                        _ = ops.orderedRemove(pointer + 1);
                    } else {
                        break;
                    }
                },
                .insert => {
                    std.mem.swap(DiffOp, &ops.items[pointer], &ops.items[pointer + 1]);
                    pointer += 1;
                },
                .delete => {
                    ops.items[pointer].growRight(next_op.oldRange()[1] - next_op.oldRange()[0]);
                    _ = ops.orderedRemove(pointer + 1);
                },
                else => unreachable,
            },
            else => unreachable,
        }
    }
    return pointer;
}

/// Replace-hook merge: adjacent Delete+Insert → Replace; adjacent Equal runs
/// merge (equal merging matters for `group_diff_ops` hunk splitting).
const DelState = struct { old_index: usize, old_len: usize, new_index: usize };
const InsState = struct { old_index: usize, new_index: usize, new_len: usize };
const EqState = struct { old_index: usize, new_index: usize, len: usize };

fn replaceMerge(alloc: std.mem.Allocator, ops: []const DiffOp) ![]DiffOp {
    var out = std.ArrayList(DiffOp).empty;
    errdefer out.deinit(alloc);

    var del: ?DelState = null;
    var ins: ?InsState = null;
    var eq: ?EqState = null;

    for (ops) |op| switch (op) {
        .Equal => |e| {
            try flushDelIns(alloc, &out, &del, &ins);
            if (eq) |q| {
                eq = .{ .old_index = q.old_index, .new_index = q.new_index, .len = q.len + e.len };
            } else {
                eq = .{ .old_index = e.old_index, .new_index = e.new_index, .len = e.len };
            }
        },
        .Delete => |d| {
            try flushEq(alloc, &out, &eq);
            if (del) |q| {
                del = .{ .old_index = q.old_index, .old_len = q.old_len + d.old_len, .new_index = q.new_index };
            } else {
                del = .{ .old_index = d.old_index, .old_len = d.old_len, .new_index = d.new_index };
            }
        },
        .Insert => |i| {
            try flushEq(alloc, &out, &eq);
            if (ins) |q| {
                ins = .{ .old_index = q.old_index, .new_index = q.new_index, .new_len = q.new_len + i.new_len };
            } else {
                ins = .{ .old_index = i.old_index, .new_index = i.new_index, .new_len = i.new_len };
            }
        },
        .Replace => |r| {
            try flushEq(alloc, &out, &eq);
            try out.append(alloc, .{ .Replace = .{ .old_index = r.old_index, .old_len = r.old_len, .new_index = r.new_index, .new_len = r.new_len } });
        },
    };
    try flushEq(alloc, &out, &eq);
    try flushDelIns(alloc, &out, &del, &ins);
    return out.toOwnedSlice(alloc);
}

fn flushEq(alloc: std.mem.Allocator, out: *std.ArrayList(DiffOp), eq: *?EqState) !void {
    if (eq.*) |q| {
        try out.append(alloc, .{ .Equal = .{ .old_index = q.old_index, .new_index = q.new_index, .len = q.len } });
        eq.* = null;
    }
}

fn flushDelIns(alloc: std.mem.Allocator, out: *std.ArrayList(DiffOp), del: *?DelState, ins: *?InsState) !void {
    if (del.*) |d| {
        if (ins.*) |i| {
            try out.append(alloc, .{ .Replace = .{ .old_index = d.old_index, .old_len = d.old_len, .new_index = i.new_index, .new_len = i.new_len } });
            ins.* = null;
        } else {
            try out.append(alloc, .{ .Delete = .{ .old_index = d.old_index, .old_len = d.old_len, .new_index = d.new_index } });
        }
        del.* = null;
    } else if (ins.*) |i| {
        try out.append(alloc, .{ .Insert = .{ .old_index = i.old_index, .new_index = i.new_index, .new_len = i.new_len } });
        ins.* = null;
    }
}

fn trimEqualStart(op: DiffOp, off: usize) DiffOp {
    var o = op;
    switch (o) {
        .Equal => |*e| {
            e.old_index += off;
            e.new_index += off;
            e.len -= off;
        },
        else => {},
    }
    return o;
}

fn trimEqualEnd(op: DiffOp, off: usize) DiffOp {
    var o = op;
    switch (o) {
        .Equal => |*e| e.len -= off,
        else => {},
    }
    return o;
}

/// Equal op shifted by `off` and shortened to `len - off` (mirrors the
/// `pending_group = vec![Equal { old_index + offset, ..., len - offset }]`
/// split in `group_diff_ops`).
fn shiftEqualStart(op: DiffOp, off: usize) DiffOp {
    var o = op;
    switch (o) {
        .Equal => |*e| {
            e.old_index += off;
            e.new_index += off;
            e.len -= off;
        },
        else => {},
    }
    return o;
}

/// `group_diff_ops(ops, n)` — cluster changes for unified-diff hunks.
fn groupDiffOps(alloc: std.mem.Allocator, ops: []const DiffOp, n: usize) ![][]DiffOp {
    if (ops.len == 0) return try alloc.alloc([]DiffOp, 0);

    var groups = std.ArrayList([]DiffOp).empty;
    errdefer {
        for (groups.items) |g| alloc.free(g);
        groups.deinit(alloc);
    }
    var pending = std.ArrayList(DiffOp).empty;

    var trimmed_first = false;
    for (ops, 0..) |op, i| {
        var o = op;
        const is_last = i == ops.len - 1;
        if (!trimmed_first and o.tag() == .equal) {
            const len = o.oldRange()[1] - o.oldRange()[0];
            const off = if (len > n) len - n else 0;
            o = trimEqualStart(o, off);
            trimmed_first = true;
        }
        if (is_last and o.tag() == .equal) {
            const len = o.oldRange()[1] - o.oldRange()[0];
            if (len > n) o = trimEqualEnd(o, len - n);
        }
        if (o.tag() == .equal) {
            const len = o.oldRange()[1] - o.oldRange()[0];
            if (len > n * 2) {
                try pending.append(alloc, trimEqualEnd(o, len - n));
                const grp = try pending.toOwnedSlice(alloc);
                try groups.append(alloc, grp);
                pending = .empty;
                const off = len - n;
                try pending.append(alloc, shiftEqualStart(o, off));
                continue;
            }
        }
        try pending.append(alloc, o);
    }

    if (pending.items.len > 0 and !(pending.items.len == 1 and pending.items[0].tag() == .equal)) {
        const grp = try pending.toOwnedSlice(alloc);
        try groups.append(alloc, grp);
    } else {
        pending.deinit(alloc);
    }
    return groups.toOwnedSlice(alloc);
}

/// Hunk range display (`UnifiedDiffHunkRange` from similar): `start` (1-based)
/// plus `,len` when the run is longer than one line; empty ranges begin at
/// the line just before the range.
fn writeRange(out: *std.ArrayList(u8), alloc: std.mem.Allocator, start: usize, end: usize) !void {
    var beginning = start + 1;
    const len = end - start;
    if (len == 1) {
        const s = try std.fmt.allocPrint(alloc, "{d}", .{beginning});
        defer alloc.free(s);
        try out.appendSlice(alloc, s);
    } else {
        if (len == 0) beginning -= 1;
        const s = try std.fmt.allocPrint(alloc, "{d},{d}", .{ beginning, len });
        defer alloc.free(s);
        try out.appendSlice(alloc, s);
    }
}

/// Unified diff body with `--- {from}` / `+++ {to}` header emitted once
/// before the first hunk (mirrors similar's `UnifiedDiff` Display).
fn unifiedDiffBody(alloc: std.mem.Allocator, from_label: []const u8, to_label: []const u8, old: []const []const u8, new: []const []const u8) ![]u8 {
    const ops = try captureOps(alloc, old, new);
    defer alloc.free(ops);
    const groups = try groupDiffOps(alloc, ops, 3);
    defer {
        for (groups) |g| alloc.free(g);
        alloc.free(groups);
    }

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var header_emitted = false;

    for (groups) |group| {
        if (!header_emitted) {
            try out.appendSlice(alloc, "--- ");
            try out.appendSlice(alloc, from_label);
            try out.appendSlice(alloc, "\n+++ ");
            try out.appendSlice(alloc, to_label);
            try out.appendSlice(alloc, "\n");
            header_emitted = true;
        }
        const first = group[0];
        const last = group[group.len - 1];
        const o_range = first.oldRange();
        const n_range = first.newRange();
        try out.appendSlice(alloc, "@@ -");
        try writeRange(&out, alloc, o_range[0], last.oldRange()[1]);
        try out.appendSlice(alloc, " +");
        try writeRange(&out, alloc, n_range[0], last.newRange()[1]);
        try out.appendSlice(alloc, " @@\n");

        for (group) |op| {
            switch (op) {
                .Equal => |e| {
                    for (e.old_index..e.old_index + e.len) |i| try writeChangeLine(&out, alloc, ' ', old[i]);
                },
                .Delete => |d| {
                    for (d.old_index..d.old_index + d.old_len) |i| try writeChangeLine(&out, alloc, '-', old[i]);
                },
                .Insert => |i| {
                    for (i.new_index..i.new_index + i.new_len) |j| try writeChangeLine(&out, alloc, '+', new[j]);
                },
                .Replace => |r| {
                    for (r.old_index..r.old_index + r.old_len) |i| try writeChangeLine(&out, alloc, '-', old[i]);
                    for (r.new_index..r.new_index + r.new_len) |j| try writeChangeLine(&out, alloc, '+', new[j]);
                },
            }
        }
    }
    return out.toOwnedSlice(alloc);
}

fn writeChangeLine(out: *std.ArrayList(u8), alloc: std.mem.Allocator, tag: u8, line: []const u8) !void {
    try out.append(alloc, tag);
    try out.appendSlice(alloc, line);
    if (line.len == 0 or line[line.len - 1] != '\n') {
        try out.appendSlice(alloc, "\n\\ No newline at end of file\n");
    }
}

/// The full similar pipeline: myers → compact cleanup → replace merge.
fn captureOps(alloc: std.mem.Allocator, old: []const []const u8, new: []const []const u8) ![]DiffOp {
    const max_d = maxD(old.len, new.len);
    const vf = try alloc.alloc(usize, 2 * max_d);
    defer alloc.free(vf);
    const vb = try alloc.alloc(usize, 2 * max_d);
    defer alloc.free(vb);

    var raw = std.ArrayList(DiffOp).empty;
    errdefer raw.deinit(alloc);
    try conquer(alloc, &raw, old, .{ 0, old.len }, new, .{ 0, new.len }, vf, vb, max_d);
    try cleanupDiffOps(alloc, &raw, old, new);
    const merged = try replaceMerge(alloc, raw.items);
    raw.deinit(alloc);
    return merged;
}

/// Rust `tokenize_lines` for `str` (similar's DiffableStr): split on '\n'
/// keeping the delimiter; '\r\n' counts as one token; empty input → no tokens.
fn tokenizeLines(alloc: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var lines = std.ArrayList([]const u8).empty;
    errdefer lines.deinit(alloc);
    var last_pos: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '\r') {
            if (i + 1 < text.len and text[i + 1] == '\n') {
                try lines.append(alloc, text[last_pos .. i + 2]);
                i += 2;
                last_pos = i;
            } else {
                try lines.append(alloc, text[last_pos .. i + 1]);
                i += 1;
                last_pos = i;
            }
        } else if (c == '\n') {
            try lines.append(alloc, text[last_pos .. i + 1]);
            i += 1;
            last_pos = i;
        } else {
            i += 1;
        }
    }
    if (last_pos < text.len) try lines.append(alloc, text[last_pos..]);
    return lines.toOwnedSlice(alloc);
}

fn looksBinary(bytes: []const u8) bool {
    const n = @min(bytes.len, 8192);
    for (bytes[0..n]) |b| {
        if (b == 0) return true;
    }
    return false;
}

/// `render_unified` from diff.rs — header + mode line + similar body.
fn renderUnified(alloc: std.mem.Allocator, rel: []const u8, op: IsoChangeKind, old_text: []const u8, new_text: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "diff --git a/");
    try out.appendSlice(alloc, rel);
    try out.appendSlice(alloc, " b/");
    try out.appendSlice(alloc, rel);
    try out.appendSlice(alloc, "\n");
    switch (op) {
        .Added => try out.appendSlice(alloc, "new file mode 100644\n"),
        .Removed => try out.appendSlice(alloc, "deleted file mode 100644\n"),
        .Modified => {},
    }

    const old_lines = try tokenizeLines(alloc, old_text);
    defer alloc.free(old_lines);
    const new_lines = try tokenizeLines(alloc, new_text);
    defer alloc.free(new_lines);

    const from_label = switch (op) {
        .Added => "/dev/null",
        else => try std.fmt.allocPrint(alloc, "a/{s}", .{rel}),
    };
    const to_label = switch (op) {
        .Removed => "/dev/null",
        else => try std.fmt.allocPrint(alloc, "b/{s}", .{rel}),
    };
    defer {
        switch (op) {
            .Added => {},
            else => alloc.free(from_label),
        }
        switch (op) {
            .Removed => {},
            else => alloc.free(to_label),
        }
    }

    const body = try unifiedDiffBody(alloc, from_label, to_label, old_lines, new_lines);
    defer alloc.free(body);
    try out.appendSlice(alloc, body);
    if (out.items.len == 0 or out.items[out.items.len - 1] != '\n') try out.append(alloc, '\n');
    return out.toOwnedSlice(alloc);
}

const IndexEntry = struct {
    rel: []const u8, // owned
    st: Stat,
};

fn indexTree(alloc: std.mem.Allocator, root: []const u8) ![]IndexEntry {
    var out = std.ArrayList(IndexEntry).empty;
    errdefer {
        for (out.items) |e| alloc.free(e.rel);
        out.deinit(alloc);
    }
    if (!pathExistsFollow(alloc, root)) return out.toOwnedSlice(alloc);
    try walkTree(alloc, &out, root, "");
    return out.toOwnedSlice(alloc);
}

fn walkTree(alloc: std.mem.Allocator, out: *std.ArrayList(IndexEntry), dir: []const u8, rel_prefix: []const u8) !void {
    const dirp = opendirPath(alloc, dir) catch |e| return e;
    defer _ = libc.closedir(dirp);
    while (libc.readdir(dirp)) |ent| {
        const name = std.mem.sliceTo(&ent.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const full = try std.fs.path.join(alloc, &.{ dir, name });
        defer alloc.free(full);
        const rel = if (rel_prefix.len == 0) try alloc.dupe(u8, name) else try std.fs.path.join(alloc, &.{ rel_prefix, name });
        defer alloc.free(rel);
        const st = (try pathLstat(alloc, full)) orelse continue;
        if (isSymlink(st)) {
            try out.append(alloc, .{ .rel = try alloc.dupe(u8, rel), .st = st });
            continue;
        }
        if (isDir(st)) {
            try walkTree(alloc, out, full, rel);
            continue;
        }
        try out.append(alloc, .{ .rel = try alloc.dupe(u8, rel), .st = st });
    }
}

fn entryLess(a: IndexEntry, b: IndexEntry) bool {
    return std.mem.lessThan(u8, a.rel, b.rel);
}

fn metasEqual(a: Stat, b: Stat) bool {
    if (a.size != b.size) return false;
    const a_sec: i64 = if (a.mtim.sec < 0) 0 else a.mtim.sec;
    const b_sec: i64 = if (b.mtim.sec < 0) 0 else b.mtim.sec;
    return a_sec == b_sec;
}

/// Plain-mode walk diff (mtime-skipped). Errors wrap into a single message
/// at `defaultDiff`.
fn walkDiffBlocking(alloc: std.mem.Allocator, lower: []const u8, merged: []const u8) !Diff {
    const lower_index = try indexTree(alloc, lower);
    defer {
        for (lower_index) |e| alloc.free(e.rel);
        alloc.free(lower_index);
    }
    const merged_index = try indexTree(alloc, merged);
    defer {
        for (merged_index) |e| alloc.free(e.rel);
        alloc.free(merged_index);
    }
    std.mem.sort(IndexEntry, lower_index, {}, struct {
        fn lt(_: void, a: IndexEntry, b: IndexEntry) bool {
            return entryLess(a, b);
        }
    }.lt);
    std.mem.sort(IndexEntry, merged_index, {}, struct {
        fn lt(_: void, a: IndexEntry, b: IndexEntry) bool {
            return entryLess(a, b);
        }
    }.lt);

    var files = std.ArrayList(FileChange).empty;
    errdefer {
        for (files.items) |f| {
            alloc.free(f.path);
            if (f.diff) |d| alloc.free(d);
        }
        files.deinit(alloc);
    }

    var li: usize = 0;
    var mi: usize = 0;
    while (mi < merged_index.len) {
        if (li < lower_index.len and std.mem.eql(u8, merged_index[mi].rel, lower_index[li].rel)) {
            if (!metasEqual(lower_index[li].st, merged_index[mi].st)) {
                try files.append(alloc, try plainChange(alloc, merged, merged_index[mi].rel, .Modified, lower));
            }
            li += 1;
            mi += 1;
        } else if (li >= lower_index.len or std.mem.lessThan(u8, merged_index[mi].rel, lower_index[li].rel)) {
            try files.append(alloc, try plainChange(alloc, merged, merged_index[mi].rel, .Added, null));
            mi += 1;
        } else {
            li += 1;
        }
    }
    for (lower_index) |le| {
        var skip = false;
        for (merged_index) |me| {
            if (std.mem.eql(u8, me.rel, le.rel)) {
                skip = true;
                break;
            }
        }
        if (!skip) {
            try files.append(alloc, try plainChange(alloc, lower, le.rel, .Removed, null));
        }
    }

    std.mem.sort(FileChange, files.items, {}, struct {
        fn lt(_: void, a: FileChange, b: FileChange) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lt);
    return .{ .files = try files.toOwnedSlice(alloc) };
}

fn plainChange(alloc: std.mem.Allocator, side: []const u8, rel: []const u8, op: IsoChangeKind, peer_root: ?[]const u8) !FileChange {
    const full = try std.fs.path.join(alloc, &.{ side, rel });
    defer alloc.free(full);
    const primary = readFileAlloc(alloc, full) catch |e| return e;
    defer alloc.free(primary);
    if (looksBinary(primary)) {
        return .{ .path = try alloc.dupe(u8, rel), .op = op, .diff = null };
    }
    var old_text: []const u8 = "";
    var new_text: []const u8 = primary;
    // NOTE: the peer bytes must outlive `old_text` (used by renderUnified
    // below), so free them at FUNCTION scope — a block-scoped defer would
    // release the memory before the diff is rendered.
    var peer_owned: ?[]const u8 = null;
    defer if (peer_owned) |p| alloc.free(p);
    if (op == .Removed) {
        old_text = primary;
        new_text = "";
    } else if (op == .Modified) {
        const peer_full = try std.fs.path.join(alloc, &.{ peer_root.?, rel });
        defer alloc.free(peer_full);
        const peer_bytes = try readFileAlloc(alloc, peer_full);
        if (looksBinary(peer_bytes)) {
            alloc.free(peer_bytes);
            return .{ .path = try alloc.dupe(u8, rel), .op = op, .diff = null };
        }
        peer_owned = peer_bytes;
        old_text = peer_bytes;
        new_text = primary;
    }
    if (!std.unicode.utf8ValidateSlice(old_text) or !std.unicode.utf8ValidateSlice(new_text)) {
        return .{ .path = try alloc.dupe(u8, rel), .op = op, .diff = null };
    }
    const diff_text = try renderUnified(alloc, rel, op, old_text, new_text);
    return .{ .path = try alloc.dupe(u8, rel), .op = op, .diff = diff_text };
}

// ─── git mode ───────────────────────────────────────────────────────────────

const NULL_PATH = "/dev/null";

fn isGitTree(alloc: std.mem.Allocator, merged: []const u8) bool {
    const git_path = std.fs.path.join(alloc, &.{ merged, ".git" }) catch return false;
    defer alloc.free(git_path);
    return (pathLstat(alloc, git_path) catch null) != null;
}

fn gitRun(alloc: std.mem.Allocator, cwd: []const u8, args: []const []const u8) anyerror!CommandResult {
    var full = std.ArrayList([]const u8).empty;
    defer full.deinit(alloc);
    full.append(alloc, "git") catch return error.OutOfMemory;
    full.append(alloc, "-C") catch return error.OutOfMemory;
    full.append(alloc, cwd) catch return error.OutOfMemory;
    full.appendSlice(alloc, args) catch return error.OutOfMemory;
    return runCommand(alloc, full.items, null) catch |e| switch (e) {
        error.SpawnNotFound => error.CommandMissing,
        error.SpawnFailed => error.GitSpawnFailed,
        else => e,
    };
}

/// `git diff --no-index` returns exit 1 when files differ — not an error.
fn gitRunAllowExit1(alloc: std.mem.Allocator, cwd: []const u8, args: []const []const u8) anyerror!CommandResult {
    const result = try gitRun(alloc, cwd, args);
    if (result.exit_code == 0 or result.exit_code == 1) return result;
    alloc.free(result.stdout);
    alloc.free(result.stderr);
    return error.GitDiffFailed;
}

/// `parse_git_diff` — split a git diff blob on `diff --git ` headers.
fn parseGitDiff(alloc: std.mem.Allocator, blob: []const u8) ![]FileChange {
    if (!std.unicode.utf8ValidateSlice(blob)) return try alloc.alloc(FileChange, 0);
    var out = std.ArrayList(FileChange).empty;
    errdefer {
        for (out.items) |f| {
            alloc.free(f.path);
            if (f.diff) |d| alloc.free(d);
        }
        out.deinit(alloc);
    }
    var buf: std.ArrayList(u8) = .empty;
    var header_path: ?[]u8 = null; // owned
    var header_kind: IsoChangeKind = .Modified;
    var header_binary = false;

    var lines = std.mem.splitScalar(u8, blob, '\n');
    // Zig's splitScalar yields a trailing empty token after the final
    // newline; Rust's split_inclusive does not. Drop exactly that one (a
    // genuinely empty line — the blob ending in "\n\n" — keeps its token).
    var line = lines.next();
    while (line) |ln| {
        const next = lines.next();
        if (ln.len == 0 and next == null) break;
        if (std.mem.startsWith(u8, ln, "diff --git ")) {
            if (header_path) |p| {
                if (header_binary) {
                    buf.deinit(alloc);
                    try out.append(alloc, .{ .path = p, .op = header_kind, .diff = null });
                } else {
                    const text = try buf.toOwnedSlice(alloc);
                    try out.append(alloc, .{ .path = p, .op = header_kind, .diff = text });
                }
                header_path = null;
                header_kind = .Modified;
                header_binary = false;
                buf = .empty;
            }
            const rest = ln["diff --git ".len..];
            if (std.mem.indexOfScalar(u8, rest, ' ')) |sp| {
                var b = rest[sp + 1 ..];
                if (std.mem.startsWith(u8, b, "b/")) b = b[2..];
                header_path = try alloc.dupe(u8, b);
            }
            try buf.appendSlice(alloc, ln);
            try buf.append(alloc, '\n');
            line = next;
            continue;
        }
        if (header_path != null) {
            if (std.mem.startsWith(u8, ln, "new file mode ")) {
                header_kind = .Added;
            } else if (std.mem.startsWith(u8, ln, "deleted file mode ")) {
                header_kind = .Removed;
            } else if (std.mem.startsWith(u8, ln, "Binary files ") or std.mem.startsWith(u8, ln, "GIT binary patch")) {
                header_binary = true;
            }
            try buf.appendSlice(alloc, ln);
            try buf.append(alloc, '\n');
        }
        line = next;
    }
    if (header_path) |p| {
        if (header_binary) {
            buf.deinit(alloc);
            try out.append(alloc, .{ .path = p, .op = header_kind, .diff = null });
        } else {
            const text = try buf.toOwnedSlice(alloc);
            try out.append(alloc, .{ .path = p, .op = header_kind, .diff = text });
        }
    } else {
        buf.deinit(alloc);
    }
    return out.toOwnedSlice(alloc);
}

fn gitDiff(alloc: std.mem.Allocator, merged: []const u8) anyerror!DiffOutcome {
    const tracked_args = [_][]const u8{ "-c", "core.quotepath=off", "diff", "--no-color", "HEAD" };
    const tracked = gitRun(alloc, merged, &tracked_args) catch |e| switch (e) {
        error.CommandMissing => return .{ .unavailable = try std.fmt.allocPrint(alloc, "`git` not on PATH; cannot capture diff for git-tracked tree", .{}) },
        else => return .{ .other = try std.fmt.allocPrint(alloc, "git diff HEAD: {s}", .{@errorName(e)}) },
    };
    defer alloc.free(tracked.stdout);
    defer alloc.free(tracked.stderr);

    const untracked_args = [_][]const u8{ "-c", "core.quotepath=off", "ls-files", "--others", "--exclude-standard", "-z" };
    const untracked_list = gitRun(alloc, merged, &untracked_args) catch |e| switch (e) {
        error.CommandMissing => return .{ .unavailable = try std.fmt.allocPrint(alloc, "`git` not on PATH; cannot capture diff for git-tracked tree", .{}) },
        else => return .{ .other = try std.fmt.allocPrint(alloc, "git ls-files: {s}", .{@errorName(e)}) },
    };
    defer alloc.free(untracked_list.stdout);
    defer alloc.free(untracked_list.stderr);

    const tracked_parsed = try parseGitDiff(alloc, tracked.stdout);
    var tracked_moved = false;
    defer if (!tracked_moved) {
        for (tracked_parsed) |f| {
            alloc.free(f.path);
            if (f.diff) |d| alloc.free(d);
        }
        alloc.free(tracked_parsed);
    };
    var files = std.ArrayList(FileChange).empty;
    errdefer {
        for (files.items) |f| {
            alloc.free(f.path);
            if (f.diff) |d| alloc.free(d);
        }
        files.deinit(alloc);
    }
    try files.appendSlice(alloc, tracked_parsed);
    tracked_moved = true;

    var untracked_paths = std.ArrayList([]const u8).empty;
    defer {
        for (untracked_paths.items) |p| alloc.free(p);
        untracked_paths.deinit(alloc);
    }
    var it = std.mem.splitScalar(u8, untracked_list.stdout, 0);
    while (it.next()) |p| {
        if (p.len == 0) continue;
        try untracked_paths.append(alloc, try alloc.dupe(u8, p));
    }
    std.mem.sort([]const u8, untracked_paths.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);

    for (untracked_paths.items) |p| {
        const one_args = [_][]const u8{ "-c", "core.quotepath=off", "diff", "--no-color", "--no-index", NULL_PATH, p };
        const one = gitRunAllowExit1(alloc, merged, &one_args) catch |e| switch (e) {
            error.CommandMissing => return .{ .unavailable = try std.fmt.allocPrint(alloc, "`git` not on PATH; cannot capture diff for git-tracked tree", .{}) },
            else => return .{ .other = try std.fmt.allocPrint(alloc, "git diff --no-index: {s}", .{@errorName(e)}) },
        };
        defer alloc.free(one.stdout);
        defer alloc.free(one.stderr);
        const parsed = try parseGitDiff(alloc, one.stdout);
        var parsed_moved = false;
        defer if (!parsed_moved) {
            for (parsed) |f| {
                alloc.free(f.path);
                if (f.diff) |d| alloc.free(d);
            }
            alloc.free(parsed);
        };
        try files.appendSlice(alloc, parsed);
        parsed_moved = true;
    }

    std.mem.sort(FileChange, files.items, {}, struct {
        fn lt(_: void, a: FileChange, b: FileChange) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lt);
    return .{ .ok = .{ .files = try files.toOwnedSlice(alloc) } };
}

fn defaultDiff(alloc: std.mem.Allocator, lower: []const u8, merged: []const u8) anyerror!DiffOutcome {
    if (isGitTree(alloc, merged)) {
        return gitDiff(alloc, merged);
    }
    const diff = walkDiffBlocking(alloc, lower, merged) catch |e| {
        return .{ .other = try std.fmt.allocPrint(alloc, "walk diff: {s}", .{@errorName(e)}) };
    };
    return .{ .ok = diff };
}

// ═══════════════════════════════════════════════════════════════════════════
// Async plumbing (task.runAsyncReject)
// ═══════════════════════════════════════════════════════════════════════════

const StartArgs = struct {
    kind: ?IsoBackendKind,
    lower: []const u8, // owned
    merged: []const u8, // owned

    pub fn deinit(self: *const StartArgs, alloc: std.mem.Allocator) void {
        alloc.free(self.lower);
        alloc.free(self.merged);
    }
};

const StartResult = union(enum) {
    ok: void,
    reject: []const u8, // owned
};

const DiffArgs = struct {
    lower: []const u8, // owned
    merged: []const u8, // owned

    pub fn deinit(self: *const DiffArgs, alloc: std.mem.Allocator) void {
        alloc.free(self.lower);
        alloc.free(self.merged);
    }
};

const DiffResult = union(enum) {
    ok: Diff,
    reject: []const u8, // owned
};

fn buildStartArgs(env: napi.napi_env, info: napi.napi_callback_info, alloc: std.mem.Allocator) anyerror!StartArgs {
    const argv = try napi.args(env, info, 3);
    const kind = try parseOptionalKind(env, argv[0]);
    const lower = try napi.getString(env, argv[1], alloc);
    const merged = try napi.getString(env, argv[2], alloc);
    return .{ .kind = kind, .lower = lower, .merged = merged };
}

fn buildStopArgs(env: napi.napi_env, info: napi.napi_callback_info, alloc: std.mem.Allocator) anyerror!StartArgs {
    const argv = try napi.args(env, info, 2);
    const kind = try parseOptionalKind(env, argv[0]);
    const merged = try napi.getString(env, argv[1], alloc);
    return .{ .kind = kind, .lower = try alloc.dupe(u8, ""), .merged = merged };
}

fn buildDiffArgs(env: napi.napi_env, info: napi.napi_callback_info, alloc: std.mem.Allocator) anyerror!DiffArgs {
    const argv = try napi.args(env, info, 2);
    const lower = try napi.getString(env, argv[0], alloc);
    const merged = try napi.getString(env, argv[1], alloc);
    return .{ .lower = lower, .merged = merged };
}

fn outcomeToReject(alloc: std.mem.Allocator, outcome: StartOutcome) !StartResult {
    return switch (outcome) {
        .ok => .ok,
        .unavailable => |m| blk: {
            defer alloc.free(m);
            break :blk .{ .reject = try std.fmt.allocPrint(alloc, "{s} {s}", .{ ISO_UNAVAILABLE_PREFIX, m }) };
        },
        .other => |m| .{ .reject = m },
    };
}

fn executeStart(alloc: std.mem.Allocator, args: *const StartArgs) anyerror!StartResult {
    const kind = args.kind orelse IsoBackendKind.native();
    const outcome = backendStart(alloc, kind, args.lower, args.merged) catch |e| {
        return .{ .reject = try std.fmt.allocPrint(alloc, "{s}", .{@errorName(e)}) };
    };
    return outcomeToReject(alloc, outcome);
}

fn executeStop(alloc: std.mem.Allocator, args: *const StartArgs) anyerror!StartResult {
    const kind = args.kind orelse IsoBackendKind.native();
    const outcome = backendStop(alloc, kind, args.merged) catch |e| {
        return .{ .reject = try std.fmt.allocPrint(alloc, "{s}", .{@errorName(e)}) };
    };
    return outcomeToReject(alloc, outcome);
}

fn executeDiff(alloc: std.mem.Allocator, args: *const DiffArgs) anyerror!DiffResult {
    const outcome = defaultDiff(alloc, args.lower, args.merged) catch |e| {
        return .{ .reject = try std.fmt.allocPrint(alloc, "{s}", .{@errorName(e)}) };
    };
    return switch (outcome) {
        .ok => |d| .{ .ok = d },
        .unavailable => |m| blk: {
            defer alloc.free(m);
            break :blk .{ .reject = try std.fmt.allocPrint(alloc, "{s} {s}", .{ ISO_UNAVAILABLE_PREFIX, m }) };
        },
        .other => |m| .{ .reject = m },
    };
}

fn completeStart(env: napi.napi_env, result: *void) anyerror!napi.napi_value {
    _ = result;
    var out: napi.napi_value = undefined;
    try napi.check(env, napi.napi_get_undefined(env, &out));
    return out;
}

fn completeDiff(env: napi.napi_env, result: *Diff) anyerror!napi.napi_value {
    const arr = try createFilesArray(env, result);
    var obj: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_object(env, &obj));
    try napi.setProp(env, obj, "files", arr);
    return obj;
}

fn createFilesArray(env: napi.napi_env, diff: *const Diff) !napi.napi_value {
    var arr: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_array_with_length(env, diff.files.len, &arr));
    for (diff.files, 0..) |f, i| {
        var obj: napi.napi_value = undefined;
        try napi.check(env, napi.napi_create_object(env, &obj));
        try napi.setProp(env, obj, "path", try napi.createString(env, f.path));
        try napi.setProp(env, obj, "op", try napi.createInt32(env, @intFromEnum(f.op)));
        if (f.diff) |d| {
            try napi.setProp(env, obj, "diff", try napi.createString(env, d));
        } else {
            var null_v: napi.napi_value = undefined;
            try napi.check(env, napi.napi_get_null(env, &null_v));
            try napi.setProp(env, obj, "diff", null_v);
        }
        try napi.check(env, napi.napi_set_element(env, arr, @intCast(i), obj));
    }
    return arr;
}

// ═══════════════════════════════════════════════════════════════════════════
// N-API exports
// ═══════════════════════════════════════════════════════════════════════════

pub fn isoBackend(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    _ = info;
    return napi.createInt32(env, @intFromEnum(IsoBackendKind.native())) catch napi.nullValue();
}

fn parseOptionalKind(env: napi.napi_env, value: napi.napi_value) !?IsoBackendKind {
    var t: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, value, &t));
    switch (t) {
        .undefined, .null => return null,
        .number => {
            const n = try napi.getInt32(env, value);
            if (n < 0 or n > 7) {
                _ = napi.napi_throw_type_error(env, null, "invalid IsoBackendKind");
                return error.Thrown;
            }
            return @enumFromInt(n);
        },
        else => {
            _ = napi.napi_throw_type_error(env, null, "iso kind must be a number or null");
            return error.Thrown;
        },
    }
}

fn firstArgOrNull(env: napi.napi_env, info: napi.napi_callback_info) !?napi.napi_value {
    var argc: usize = 1;
    var argv: [1]napi.napi_value = undefined;
    try napi.check(env, napi.napi_get_cb_info(env, info, &argc, &argv, null, null));
    if (argc < 1) return null;
    return argv[0];
}

fn isoProbeImpl(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const kind: ?IsoBackendKind = if (try firstArgOrNull(env, info)) |arg|
        try parseOptionalKind(env, arg)
    else
        null;
    const resolved = kind orelse IsoBackendKind.native();
    const probe = probeBackend(c_alloc, resolved);
    defer freeProbeReason(c_alloc, probe.reason);

    var obj: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_object(env, &obj));
    try napi.setProp(env, obj, "available", try napi.createBoolean(env, probe.available));
    if (probe.reason) |r| {
        try napi.setProp(env, obj, "reason", try napi.createString(env, r));
    }
    try napi.setProp(env, obj, "kind", try napi.createInt32(env, @intFromEnum(resolved)));
    return obj;
}

fn isoResolveImpl(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const preferred: ?IsoBackendKind = if (try firstArgOrNull(env, info)) |arg|
        try parseOptionalKind(env, arg)
    else
        null;
    const resolution = resolveBackend(c_alloc, preferred);
    defer {
        c_alloc.free(resolution.candidates);
        freeProbeReason(c_alloc, resolution.reason);
    }

    var obj: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_object(env, &obj));
    try napi.setProp(env, obj, "kind", try napi.createInt32(env, @intFromEnum(resolution.kind)));
    var arr: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_array_with_length(env, resolution.candidates.len, &arr));
    for (resolution.candidates, 0..) |c, i| {
        try napi.check(env, napi.napi_set_element(env, arr, @intCast(i), try napi.createInt32(env, @intFromEnum(c))));
    }
    try napi.setProp(env, obj, "candidates", arr);
    try napi.setProp(env, obj, "fellBack", try napi.createBoolean(env, resolution.fell_back));
    if (resolution.reason) |r| {
        try napi.setProp(env, obj, "reason", try napi.createString(env, r));
    }
    return obj;
}

fn isUnavailableMessage(message: []const u8) bool {
    return std.mem.startsWith(u8, message, ISO_UNAVAILABLE_PREFIX) or
        std.mem.indexOf(u8, message, " " ++ ISO_UNAVAILABLE_PREFIX) != null;
}

fn isoIsUnavailableErrorImpl(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 1);
    const message = try napi.getString(env, argv[0], c_alloc);
    defer c_alloc.free(message);
    return napi.createBoolean(env, isUnavailableMessage(message));
}

pub fn isoProbe(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return isoProbeImpl(env, info) catch return napi.nullValue();
}

pub fn isoResolve(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return isoResolveImpl(env, info) catch return napi.nullValue();
}

pub fn isoIsUnavailableError(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return isoIsUnavailableErrorImpl(env, info) catch return napi.nullValue();
}

pub fn isoStart(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return task.runAsyncReject(env, info, StartArgs, void, StartResult, buildStartArgs, executeStart, completeStart);
}

pub fn isoStop(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return task.runAsyncReject(env, info, StartArgs, void, StartResult, buildStopArgs, executeStop, completeStart);
}

pub fn isoDiff(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return task.runAsyncReject(env, info, DiffArgs, Diff, DiffResult, buildDiffArgs, executeDiff, completeDiff);
}

/// IsoBackendKind / IsoChangeKind enum objects (mirror the Rust `#[napi]`
/// enums: plain objects with non-enumerable, non-writable,
/// non-configurable properties).
pub fn registerIsoEnums(env: napi.napi_env, exports: napi.napi_value) void {
    var backend_obj: napi.napi_value = undefined;
    if (napi.napi_create_object(env, &backend_obj) != .ok) return;
    const backend_props = [_]?napi.napi_property_descriptor{
        intProp(env, "Apfs", 0) catch null,
        intProp(env, "Btrfs", 1) catch null,
        intProp(env, "Zfs", 2) catch null,
        intProp(env, "LinuxReflink", 3) catch null,
        intProp(env, "Overlayfs", 4) catch null,
        intProp(env, "WindowsBlockClone", 5) catch null,
        intProp(env, "Projfs", 6) catch null,
        intProp(env, "Rcopy", 7) catch null,
    };
    const backend_props_fixed = [_]napi.napi_property_descriptor{
        backend_props[0].?, backend_props[1].?, backend_props[2].?, backend_props[3].?,
        backend_props[4].?, backend_props[5].?, backend_props[6].?, backend_props[7].?,
    };
    if (napi.napi_define_properties(env, backend_obj, backend_props_fixed.len, &backend_props_fixed) != .ok) return;
    _ = napi.napi_set_named_property(env, exports, "IsoBackendKind", backend_obj);

    var change_obj: napi.napi_value = undefined;
    if (napi.napi_create_object(env, &change_obj) != .ok) return;
    const change_props = [_]napi.napi_property_descriptor{
        intProp(env, "Added", 0) catch return,
        intProp(env, "Modified", 1) catch return,
        intProp(env, "Removed", 2) catch return,
    };
    if (napi.napi_define_properties(env, change_obj, change_props.len, &change_props) != .ok) return;
    _ = napi.napi_set_named_property(env, exports, "IsoChangeKind", change_obj);
}

fn intProp(env: napi.napi_env, name: [*:0]const u8, value: i32) !napi.napi_property_descriptor {
    const v = try napi.createInt32(env, value);
    return .{ .utf8name = name, .name = null, .method = null, .getter = null, .setter = null, .value = v, .attributes = .none, .data = null };
}

// ═══════════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════════

const testing = std.testing;

test "tokenizeLines mirrors similar's DiffableStr::tokenize_lines" {
    const a = testing.allocator;
    {
        const lines = try tokenizeLines(a, "\n\n");
        defer a.free(lines);
        try testing.expectEqual(@as(usize, 2), lines.len);
        try testing.expectEqualStrings("\n", lines[0]);
        try testing.expectEqualStrings("\n", lines[1]);
    }
    {
        const lines = try tokenizeLines(a, "");
        defer a.free(lines);
        try testing.expectEqual(@as(usize, 0), lines.len);
    }
    {
        const lines = try tokenizeLines(a, "first\nsecond\rthird\r\nfourth\nlast");
        defer a.free(lines);
        try testing.expectEqual(@as(usize, 5), lines.len);
        try testing.expectEqualStrings("first\n", lines[0]);
        try testing.expectEqualStrings("second\r", lines[1]);
        try testing.expectEqualStrings("third\r\n", lines[2]);
        try testing.expectEqualStrings("fourth\n", lines[3]);
        try testing.expectEqualStrings("last", lines[4]);
    }
}

fn expectUnified(rel: []const u8, op: IsoChangeKind, old_text: []const u8, new_text: []const u8, expected: []const u8) !void {
    const got = try renderUnified(testing.allocator, rel, op, old_text, new_text);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

test "myers unified diff: modified" {
    try expectUnified("x", .Modified, "a\nb\nc", "a\nb\nC", "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1,3 +1,3 @@\n a\n b\n-c\n\\ No newline at end of file\n+C\n\\ No newline at end of file\n");
}

test "myers unified diff: added" {
    try expectUnified("x", .Added, "", "hello\n", "diff --git a/x b/x\nnew file mode 100644\n--- /dev/null\n+++ b/x\n@@ -0,0 +1 @@\n+hello\n");
}

test "myers unified diff: removed" {
    try expectUnified("x", .Removed, "bye\n", "", "diff --git a/x b/x\ndeleted file mode 100644\n--- a/x\n+++ /dev/null\n@@ -1 +0,0 @@\n-bye\n");
}

test "myers unified diff: identical input produces no hunks" {
    try expectUnified("x", .Modified, "a\nb\n", "a\nb\n", "diff --git a/x b/x\n");
}

test "myers unified diff: multi-hunk split with context radius 3" {
    // 10 equal lines, change, 10 equal lines, change, 10 equal lines: the
    // two hunks are separated by 10 equal lines (> 2*3) so they must split.
    var old_buf = std.ArrayList(u8).empty;
    defer old_buf.deinit(testing.allocator);
    var new_buf = std.ArrayList(u8).empty;
    defer new_buf.deinit(testing.allocator);
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        const line = try std.fmt.allocPrint(testing.allocator, "line{d}\n", .{i});
        defer testing.allocator.free(line);
        try old_buf.appendSlice(testing.allocator, line);
    }
    i = 0;
    while (i < 30) : (i += 1) {
        const line = if (i == 4 or i == 19)
            try std.fmt.allocPrint(testing.allocator, "CHANGED{d}\n", .{i})
        else
            try std.fmt.allocPrint(testing.allocator, "line{d}\n", .{i});
        defer testing.allocator.free(line);
        try new_buf.appendSlice(testing.allocator, line);
    }
    const got = try renderUnified(testing.allocator, "f", .Modified, old_buf.items, new_buf.items);
    defer testing.allocator.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "@@ -") != null);
    const first_hunk = std.mem.indexOf(u8, got, "@@ -2,7 +2,7 @@") != null;
    const second_hunk = std.mem.indexOf(u8, got, "@@ -17,7 +17,7 @@") != null;
    try testing.expect(first_hunk);
    try testing.expect(second_hunk);
    try testing.expectEqual(@as(usize, 2), countOccurrences(got, "@@ -"));
}

fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, idx, needle)) |pos| {
        count += 1;
        idx = pos + needle.len;
    }
    return count;
}

test "looksBinary detects NUL in first 8 KiB only" {
    try testing.expect(looksBinary("a\x00b"));
    try testing.expect(looksBinary(&[_]u8{0} ** 8192));
    var big = [_]u8{'x'} ** 8193;
    big[8192] = 0; // NUL past the 8 KiB window
    try testing.expect(!looksBinary(&big));
    try testing.expect(!looksBinary("plain text"));
}

test "isUnavailableMessage prefix matching" {
    try testing.expect(isUnavailableMessage("ISO_UNAVAILABLE: btrfs source is not a subvolume"));
    try testing.expect(isUnavailableMessage("boom ISO_UNAVAILABLE: overlay denied"));
    try testing.expect(!isUnavailableMessage("plain failure"));
    try testing.expect(!isUnavailableMessage(""));
    try testing.expect(!isUnavailableMessage("XISO_UNAVAILABLE: nope"));
}

test "probe shape on this host" {
    const a = testing.allocator;
    const rcopy = probeBackend(a, .Rcopy);
    defer freeProbeReason(a, rcopy.reason);
    try testing.expect(rcopy.available);
    try testing.expect(rcopy.reason == null);

    const apfs = probeBackend(a, .Apfs);
    defer freeProbeReason(a, apfs.reason);
    try testing.expect(!apfs.available);
    try testing.expect(apfs.reason != null);
    try testing.expect(std.mem.indexOf(u8, apfs.reason.?, "macOS") != null);

    // Resolve must always produce a candidate list starting with `kind`.
    const resolution = resolveBackend(a, null);
    defer {
        a.free(resolution.candidates);
        freeProbeReason(a, resolution.reason);
    }
    try testing.expect(resolution.candidates.len > 0);
    try testing.expectEqual(resolution.kind, resolution.candidates[0]);
    // Rcopy is the universal fallback and must always be in the list.
    var has_rcopy = false;
    for (resolution.candidates) |c| {
        if (c == .Rcopy) has_rcopy = true;
    }
    try testing.expect(has_rcopy);
}

test "parseGitDiff preserves blob bytes exactly" {
    const a = testing.allocator;
    const blob = "diff --git a/untracked.txt b/untracked.txt\nnew file mode 100644\nindex 0000000..fa49b07\n--- /dev/null\n+++ b/untracked.txt\n@@ -0,0 +1 @@\n+new file\n";
    const parsed = try parseGitDiff(a, blob);
    defer {
        for (parsed) |f| {
            a.free(f.path);
            if (f.diff) |d| a.free(d);
        }
        a.free(parsed);
    }
    try testing.expectEqual(@as(usize, 1), parsed.len);
    try testing.expectEqualStrings("untracked.txt", parsed[0].path);
    try testing.expectEqual(IsoChangeKind.Added, parsed[0].op);
    std.debug.print("parsed diff len={d} blob len={d}\n", .{ parsed[0].diff.?.len, blob.len });
    {
        var n: usize = 0;
        var tl = std.mem.splitScalar(u8, blob, '\n');
        while (tl.next()) |tok| {
            std.debug.print("tok[{d}] len={d} {s}\n", .{ n, tok.len, tok });
            n += 1;
        }
        std.debug.print("token count={d}\n", .{n});
    }
    std.debug.print("parsed tail={x}\n", .{parsed[0].diff.?[parsed[0].diff.?.len - 30 ..]});
    std.debug.print("blob tail  ={x}\n", .{blob[blob.len - 30 ..]});
    try testing.expectEqualStrings(blob, parsed[0].diff.?);
}

test "walk diff: modified + removed with distinct mtimes" {
    const a = testing.allocator;
    const root = try tempDir("walk-mr");
    defer a.free(root);
    defer removeTree(a, root) catch {};
    const lower = try std.fs.path.join(a, &.{ root, "lower" });
    defer a.free(lower);
    const merged = try std.fs.path.join(a, &.{ root, "merged" });
    defer a.free(merged);
    try makePathAll(a, lower);
    try makePathAll(a, merged);
    const l1 = try std.fs.path.join(a, &.{ lower, "a.txt" });
    defer a.free(l1);
    try writeFileBytes(a, l1, "hello iso\nline two\nline three\nline four\nline five\n", 0o644);
    const l2 = try std.fs.path.join(a, &.{ lower, "empty.txt" });
    defer a.free(l2);
    try writeFileBytes(a, l2, "", 0o644);
    waitNextSecond();
    const m1 = try std.fs.path.join(a, &.{ merged, "a.txt" });
    defer a.free(m1);
    try writeFileBytes(a, m1, "hello iso\nline two\nCHANGED line\nline four\nline five\n", 0o644);

    const d = try walkDiffBlocking(a, lower, merged);
    defer d.deinit(a);
    try testing.expectEqual(@as(usize, 2), d.files.len);
    // sorted: a.txt (Modified), empty.txt (Removed)
    try testing.expectEqual(IsoChangeKind.Modified, d.files[0].op);
    try testing.expectEqualStrings("a.txt", d.files[0].path);
    try testing.expect(d.files[0].diff != null);
    try testing.expect(std.mem.indexOf(u8, d.files[0].diff.?, "-line three") != null);
    try testing.expect(std.mem.indexOf(u8, d.files[0].diff.?, "+CHANGED line") != null);
    try testing.expectEqual(IsoChangeKind.Removed, d.files[1].op);
    try testing.expectEqualStrings("empty.txt", d.files[1].path);
    try testing.expect(d.files[1].diff != null);
}

test "rcopy round-trip: copy a tree, diff empty, stop removes" {
    const a = testing.allocator;
    const root = try tempDir("rcopy-rt");
    defer a.free(root);
    defer removeTree(a, root) catch {};

    const lower = try std.fs.path.join(a, &.{ root, "lower" });
    defer a.free(lower);
    const merged = try std.fs.path.join(a, &.{ root, "merged" });
    defer a.free(merged);

    try makePathAll(a, lower);
    const sub = try std.fs.path.join(a, &.{ lower, "sub" });
    defer a.free(sub);
    try makeDir(a, sub);

    const f1 = try std.fs.path.join(a, &.{ lower, "a.txt" });
    defer a.free(f1);
    try writeFileBytes(a, f1, "hello iso\n", 0o644);
    const f2 = try std.fs.path.join(a, &.{ sub, "b.txt" });
    defer a.free(f2);
    try writeFileBytes(a, f2, "nested\n", 0o644);

    const outcome = try rcopyStart(a, lower, merged);
    defer {
        _ = rcopyStop(a, merged) catch {};
    }
    switch (outcome) {
        .ok => {},
        else => return error.Unexpected,
    }

    const diff = try walkDiffBlocking(a, lower, merged);
    defer diff.deinit(a);
    try testing.expectEqual(@as(usize, 0), diff.files.len);

    // Modify merged and diff again: one Modified entry.
    const m1 = try std.fs.path.join(a, &.{ merged, "a.txt" });
    defer a.free(m1);
    try writeFileBytes(a, m1, "changed content\n", 0o644);
    const diff2 = try walkDiffBlocking(a, lower, merged);
    defer diff2.deinit(a);
    try testing.expectEqual(@as(usize, 1), diff2.files.len);
    try testing.expectEqual(IsoChangeKind.Modified, diff2.files[0].op);
    try testing.expectEqualStrings("a.txt", diff2.files[0].path);

    const stop = try rcopyStop(a, merged);
    switch (stop) {
        .ok => {},
        else => return error.Unexpected,
    }
    try testing.expect(!pathExistsFollow(a, merged));
}

var temp_counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

/// Busy-wait until the REALTIME clock ticks to a new second (mtime
/// granularity for the walk diff tests).
fn waitNextSecond() void {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(std.os.linux.CLOCK.REALTIME, &ts);
    const start_sec = ts.sec;
    while (true) {
        _ = std.os.linux.clock_gettime(std.os.linux.CLOCK.REALTIME, &ts);
        if (ts.sec != start_sec) return;
        std.atomic.spinLoopHint();
    }
}

fn tempDir(label: []const u8) ![]u8 {
    const a = testing.allocator;
    const n = temp_counter.fetchAdd(1, .monotonic);
    const pid = std.os.linux.getpid();
    return std.fmt.allocPrint(a, "/tmp/pi-iso-zig-{s}-{d}-{d}", .{ label, pid, n });
}
