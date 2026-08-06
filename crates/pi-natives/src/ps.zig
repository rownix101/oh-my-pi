//! Node-API bindings for cross-platform process tree management.
//!
//! Zig port of `crates/pi-natives/src/ps.rs` plus the `Process` /
//! kill_tree / terminate_tree / wait_for_exit engine from
//! `crates/pi-shell/src/process.rs`. The platform backends sit behind a
//! comptime switch on `builtin.os.tag`:
//!   - Linux: /proc enumeration (stat/status/cmdline parsing), children via
//!     `/proc/*/stat` ppid, kill via `kill(2)`, identity pinned by the
//!     kernel-reported start time (like the macOS backend pins by bsdinfo,
//!     since Zig has no pidfd_send_signal helper).
//!   - macOS: proc_listallpids / proc_pidinfo (KERN_PROCALL-style table;
//!     `proc_listchildpids` is deliberately avoided for self-queries — it is
//!     broken on recent darwin kernels, see the Rust comment).
//!   - Windows: Toolhelp snapshot + TerminateProcess tree walk.
//!
//! Async exports (terminate, waitForExit) run their blocking work on a libuv
//! worker thread via `task.runAsync`.

const std = @import("std");
const builtin = @import("builtin");
const napi = @import("napi.zig");
const task = @import("task.zig");
const process_util = @import("process_util.zig");

const c_alloc = std.heap.c_allocator;
const os = builtin.os.tag;

/// Re-exported for parity with ps.rs (which `pub use`s the pi_shell
/// constants; the pty port consumes them from process_util.zig).
pub const TERM_SIGNAL: i32 = process_util.TERM_SIGNAL;
pub const KILL_SIGNAL: i32 = process_util.KILL_SIGNAL;
pub const killProcessGroup = process_util.killProcessGroup;

/// Current state of a process reference.
pub const Status = enum {
    running,
    exited,
};

/// Stable process reference: pid plus the platform identity anchor (Linux /
/// macOS process start time, Windows creation time) that pins the reference
/// against PID recycling.
pub const Process = struct {
    pid: i32,
    identity: u64,
};

// ═══════════════════════════════════════════════════════════════════════
// Linux backend — /proc enumeration
// ═══════════════════════════════════════════════════════════════════════

const linux_impl = struct {
    const L = std.os.linux;

    /// Parsed `/proc/<pid>/stat`: state, ppid, and start time (field 22, in
    /// clock ticks since boot). The comm field (between parens) may itself
    /// contain spaces and parens, so fields are taken after the *last* `)`.
    const StatInfo = struct {
        state: u8,
        ppid: i32,
        start_time: u64,
    };

    fn readStat(alloc: std.mem.Allocator, pid: i32) ?StatInfo {
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrintZ(&path_buf, "/proc/{d}/stat", .{pid}) catch return null;
        const content = readFileToEnd(alloc, path) orelse return null;
        const last_paren = std.mem.lastIndexOfScalar(u8, content, ')') orelse return null;
        var fields = std.mem.tokenizeAny(u8, content[last_paren + 1 ..], " \t");
        const state = fields.next() orelse return null;
        const ppid = fields.next() orelse return null;
        var idx: usize = 2; // field 3 (state) and 4 (ppid) consumed above
        var start: ?[]const u8 = null;
        while (fields.next()) |f| : (idx += 1) {
            if (idx == 19) { // field 22 == starttime
                start = f;
                break;
            }
        }
        const start_str = start orelse return null;
        return .{
            .state = if (state.len >= 1) state[0] else '?',
            .ppid = std.fmt.parseInt(i32, ppid, 10) catch return null,
            .start_time = std.fmt.parseInt(u64, start_str, 10) catch return null,
        };
    }

    /// Read an entire small file into `alloc`. Returns null on any failure.
    fn readFileToEnd(alloc: std.mem.Allocator, path_z: [:0]const u8) ?[]u8 {
        const fd_rc = L.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (L.errno(fd_rc) != .SUCCESS) return null;
        const fd: i32 = @intCast(fd_rc);
        defer _ = L.close(fd);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        var buf: [8192]u8 = undefined;
        while (true) {
            const n = L.read(fd, &buf, buf.len);
            if (L.errno(n) != .SUCCESS) return null;
            const got: usize = @intCast(n);
            if (got == 0) break;
            out.appendSlice(alloc, buf[0..got]) catch return null;
        }
        return out.toOwnedSlice(alloc) catch null;
    }

    /// Resolve `/proc/<pid>/exe` to its target path. Returns null on failure.
    fn readExeLink(alloc: std.mem.Allocator, pid: i32) ?[]const u8 {
        _ = alloc;
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrintZ(&path_buf, "/proc/{d}/exe", .{pid}) catch return null;
        var link_buf: [4096]u8 = undefined;
        const n = L.readlink(path.ptr, &link_buf, link_buf.len);
        if (L.errno(n) != .SUCCESS) return null;
        const got: usize = @intCast(n);
        // A result filling the buffer exactly may be truncated; treat it as a
        // failure rather than a partial match.
        if (got >= link_buf.len) return null;
        return link_buf[0..got];
    }

    fn fromPid(alloc: std.mem.Allocator, pid: i32) ?Process {
        if (pid <= 0) return null;
        const stat = readStat(alloc, pid) orelse return null;
        return .{ .pid = pid, .identity = stat.start_time };
    }

    /// True when `/proc/<pid>` still describes the same process this
    /// reference was opened on — same start time and not a zombie.
    fn isRunning(alloc: std.mem.Allocator, p: Process) bool {
        const stat = readStat(alloc, p.pid) orelse return false;
        if (stat.start_time != p.identity) return false;
        return stat.state != 'Z' and stat.state != 'X';
    }

    fn statusOf(alloc: std.mem.Allocator, p: Process) Status {
        return if (isRunning(alloc, p)) .running else .exited;
    }

    fn parentPid(alloc: std.mem.Allocator, p: Process) ?i32 {
        if (!isRunning(alloc, p)) return null;
        return readStat(alloc, p.pid).?.ppid;
    }

    fn argsOf(alloc: std.mem.Allocator, p: Process) ?[][]const u8 {
        if (!isRunning(alloc, p)) return null;
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrintZ(&path_buf, "/proc/{d}/cmdline", .{p.pid}) catch return null;
        const content = readFileToEnd(alloc, path) orelse return null;
        // Re-validate after the read: PID reuse between the identity check
        // and the read would otherwise leak an impostor's command line
        // (mirrors the Rust pidfd-based re-validation).
        if (!isRunning(alloc, p)) return null;
        var out: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, content, 0);
        while (it.next()) |part| {
            if (part.len == 0) continue;
            out.append(alloc, part) catch return null;
        }
        return out.toOwnedSlice(alloc) catch null;
    }

    fn killPid(alloc: std.mem.Allocator, p: Process, signal: i32) bool {
        // Re-validate identity right before signaling. There is no atomic
        // "kill iff start time matches" primitive without a pidfd, so a
        // vanishingly small window remains — matching the macOS backend.
        if (!isRunning(alloc, p)) return false;
        std.posix.kill(p.pid, @enumFromInt(signal)) catch return false;
        return true;
    }

    fn groupIdOf(alloc: std.mem.Allocator, p: Process) ?i32 {
        if (!isRunning(alloc, p)) return null;
        const rc = L.getpgid(p.pid);
        if (rc > std.math.maxInt(i32)) return null;
        return @intCast(rc);
    }

    const ChildScan = struct {
        parent_pid: i32,
        out: std.ArrayList(Process),
    };

    fn scanChild(a: std.mem.Allocator, candidate: i32, ctx: *ChildScan) void {
        if (candidate == ctx.parent_pid) return;
        const stat = readStat(a, candidate) orelse return;
        if (stat.ppid != ctx.parent_pid) return;
        // Zombies have exited; exclude them (pidfd status() parity).
        if (stat.state == 'Z' or stat.state == 'X') return;
        ctx.out.append(a, .{ .pid = candidate, .identity = stat.start_time }) catch {};
    }

    fn childrenOf(alloc: std.mem.Allocator, p: Process) ?[]Process {
        if (!isRunning(alloc, p)) return null;
        var scan = ChildScan{ .parent_pid = p.pid, .out = std.ArrayList(Process).empty };
        forEachProcPid(alloc, &scan, scanChild);
        return scan.out.toOwnedSlice(alloc) catch null;
    }

    const PathScan = struct {
        target: []const u8,
        out: std.ArrayList(Process),
    };

    fn scanPath(a: std.mem.Allocator, candidate: i32, ctx: *PathScan) void {
        const link = readExeLink(a, candidate) orelse return;
        if (std.mem.eql(u8, link, ctx.target)) {
            if (fromPid(a, candidate)) |proc| ctx.out.append(a, proc) catch {};
        }
    }

    /// Find processes whose `/proc/<pid>/exe` symlink resolves to exactly
    /// `target`.
    fn findByPath(alloc: std.mem.Allocator, target: []const u8) ?[]Process {
        var scan = PathScan{ .target = target, .out = std.ArrayList(Process).empty };
        forEachProcPid(alloc, &scan, scanPath);
        return scan.out.toOwnedSlice(alloc) catch null;
    }

    /// Invoke `action` for every numeric pid directory under /proc.
    fn forEachProcPid(alloc: std.mem.Allocator, ctx: anytype, comptime action: fn (std.mem.Allocator, i32, @TypeOf(ctx)) void) void {
        const fd_rc = L.open("/proc/", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
        if (L.errno(fd_rc) != .SUCCESS) return;
        const fd: i32 = @intCast(fd_rc);
        defer _ = L.close(fd);

        var buf: [8192]u8 align(8) = undefined;
        while (true) {
            const n = L.getdents64(fd, &buf, buf.len);
            if (L.errno(n) != .SUCCESS) return;
            const got: usize = @intCast(n);
            if (got == 0) return;
            var off: usize = 0;
            while (off < got) {
                const de: *align(1) L.dirent64 = @ptrCast(buf[off..].ptr);
                if (de.reclen == 0) return;
                const name: [*:0]const u8 = @ptrCast(&de.name);
                const name_len = std.mem.len(name);
                if (name_len > 0 and name[0] != '.') {
                    if (std.fmt.parseInt(i32, name[0..name_len], 10)) |pid| {
                        action(alloc, pid, ctx);
                    } else |_| {}
                }
                off += de.reclen;
            }
        }
    }
};

// ═══════════════════════════════════════════════════════════════════════
// macOS backend — proc_listallpids + proc_pidinfo (compile-gated, untested
// here; mirrors the Rust platform module).
//
// `proc_listchildpids` is deliberately not used for children(): it returns a
// single byte of padding when queried for the *calling* process on recent
// darwin kernels, so a process can never list its own descendants (confirmed
// on darwin 25.4 in Rust; the Rust port filters the pid table by ppid
// instead, which is what we do).
// ═══════════════════════════════════════════════════════════════════════

const macos_impl = struct {
    const darwin = struct {
        extern fn sysctl(mib: [*]c_int, namelen: c_uint, oldp: ?*anyopaque, oldlenp: ?*usize, newp: ?*anyopaque, newlen: usize) c_int;
        extern fn proc_listallpids(buffer: ?*anyopaque, buffersize: c_int) c_int;
        extern fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: ?*anyopaque, buffersize: c_int) c_int;
        extern fn getpid() c_int;
        extern fn kill(pid: c_int, sig: c_int) c_int;
    };

    const PROC_PIDTBSDINFO: c_int = 3;
    const CTL_KERN: c_int = 1;
    const KERN_PROCARGS2: c_int = 49;
    const PROC_PIDPATHINFO_MAXSIZE: usize = 4096;

    /// `struct proc_bsdinfo` from libproc.h (stable ABI, used by Rust via
    /// `libc::proc_bsdinfo`).
    const ProcBsdInfo = extern struct {
        pbi_flags: u32,
        pbi_status: u32,
        pbi_xstatus: u32,
        pbi_pid: u32,
        pbi_ppid: u32,
        pbi_uid: u32,
        pbi_gid: u32,
        pbi_ruid: u32,
        pbi_rgid: u32,
        pbi_svuid: u32,
        pbi_svgid: u32,
        rfu_1: u32,
        pbi_comm: [16]u8,
        pbi_name: [32]u8,
        pbi_nfiles: u32,
        pbi_pgid: u32,
        pbi_pjobc: u32,
        e_tdev: u32,
        e_tpgid: u32,
        pbi_nice: i32,
        pbi_start_tvsec: u64,
        pbi_start_tvusec: u64,
    };

    fn identityOf(info: ProcBsdInfo) u64 {
        return (info.pbi_start_tvsec << 32) | info.pbi_start_tvusec;
    }

    fn readBsdInfo(pid: i32) ?ProcBsdInfo {
        var info: ProcBsdInfo = std.mem.zeroes(ProcBsdInfo);
        const rc = darwin.proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, @sizeOf(ProcBsdInfo));
        if (rc < @sizeOf(ProcBsdInfo)) return null;
        return info;
    }

    fn liveBsdInfo(p: Process) ?ProcBsdInfo {
        const info = readBsdInfo(p.pid) orelse return null;
        if (identityOf(info) != p.identity) return null;
        return info;
    }

    fn fromPid(alloc: std.mem.Allocator, pid: i32) ?Process {
        _ = alloc;
        if (pid <= 0) return null;
        const info = readBsdInfo(pid) orelse return null;
        if (info.pbi_pid != @as(u32, @intCast(pid))) return null;
        return .{ .pid = pid, .identity = identityOf(info) };
    }

    fn isRunning(alloc: std.mem.Allocator, p: Process) bool {
        _ = alloc;
        return liveBsdInfo(p) != null;
    }

    fn statusOf(alloc: std.mem.Allocator, p: Process) Status {
        return if (isRunning(alloc, p)) .running else .exited;
    }

    fn parentPid(alloc: std.mem.Allocator, p: Process) ?i32 {
        _ = alloc;
        const info = liveBsdInfo(p) orelse return null;
        if (info.pbi_ppid == 0) return null;
        return @intCast(info.pbi_ppid);
    }

    fn groupIdOf(alloc: std.mem.Allocator, p: Process) ?i32 {
        _ = alloc;
        const info = liveBsdInfo(p) orelse return null;
        if (info.pbi_pgid == 0) return null;
        return @intCast(info.pbi_pgid);
    }

    fn killPid(alloc: std.mem.Allocator, p: Process, signal: i32) bool {
        _ = alloc;
        if (liveBsdInfo(p) == null) return false;
        return darwin.kill(p.pid, signal) == 0;
    }

    fn argsOf(alloc: std.mem.Allocator, p: Process) ?[][]const u8 {
        if (liveBsdInfo(p) == null) return null;
        return processArgs(alloc, p.pid) orelse null;
    }

    fn childrenOf(alloc: std.mem.Allocator, p: Process) ?[]Process {
        if (liveBsdInfo(p) == null) return null;
        const tree = buildTree(alloc) catch return null;
        defer freeTree(alloc, &tree);
        var out = std.ArrayList(Process).empty;
        if (tree.get(p.pid)) |children| {
            for (children.items) |child_pid| {
                const child = fromPid(alloc, child_pid) orelse continue;
                if (statusOf(alloc, child) == .running) out.append(alloc, child) catch {};
            }
        }
        return out.toOwnedSlice(alloc) catch null;
    }

    fn findByPath(alloc: std.mem.Allocator, target: []const u8) ?[]Process {
        const pids = snapshotAllPids(alloc);
        defer alloc.free(pids);
        var path_buf: [PROC_PIDPATHINFO_MAXSIZE]u8 = undefined;
        var out = std.ArrayList(Process).empty;
        for (pids) |pid| {
            if (pid <= 0) continue;
            const len = darwin.proc_pidpath(pid, &path_buf, path_buf.len);
            if (len <= 0) continue;
            const n: usize = @intCast(len);
            const end = std.mem.indexOfScalar(u8, path_buf[0..n], 0) orelse n;
            if (std.mem.eql(u8, path_buf[0..end], target)) {
                if (fromPid(alloc, pid)) |proc| out.append(alloc, proc) catch {};
            }
        }
        return out.toOwnedSlice(alloc) catch null;
    }

    /// Snapshot every pid visible to `proc_listallpids`. macOS silently
    /// truncates the second call to the supplied buffer size even when the
    /// sizing query reports more bytes, so the buffer is padded well beyond
    /// the reported count (mirrors Rust).
    fn snapshotAllPids(alloc: std.mem.Allocator) []i32 {
        const bytes = darwin.proc_listallpids(null, 0);
        if (bytes <= 0) return alloc.alloc(i32, 0) catch return &.{};
        const count: usize = @intCast(@as(usize, @intCast(bytes)) / @sizeOf(i32));
        const cap = @max(count * 4, 2048);
        const buffer = alloc.alloc(i32, cap) catch return &.{};
        const actual = darwin.proc_listallpids(buffer.ptr, @intCast(buffer.len * @sizeOf(i32)));
        if (actual <= 0) return buffer[0..0];
        const n: usize = @min(@as(usize, @intCast(actual)) / @sizeOf(i32), buffer.len);
        return buffer[0..n];
    }

    /// Build a `ppid -> [pids]` map from a one-shot scan.
    fn buildTree(alloc: std.mem.Allocator) !std.AutoHashMap(i32, std.ArrayList(i32)) {
        var tree = std.AutoHashMap(i32, std.ArrayList(i32)).init(alloc);
        errdefer freeTree(alloc, &tree);
        const pids = snapshotAllPids(alloc);
        defer alloc.free(pids);
        for (pids) |pid| {
            if (pid <= 0) continue;
            const info = readBsdInfo(pid) orelse continue;
            if (info.pbi_ppid == 0) continue;
            const ppid: i32 = @intCast(info.pbi_ppid);
            const entry = try tree.getOrPut(ppid);
            if (!entry.found_existing) entry.value_ptr.* = std.ArrayList(i32).empty;
            try entry.value_ptr.append(alloc, pid);
        }
        return tree;
    }

    fn freeTree(alloc: std.mem.Allocator, tree: *std.AutoHashMap(i32, std.ArrayList(i32))) void {
        var it = tree.iterator();
        while (it.next()) |e| e.value_ptr.deinit(alloc);
        tree.deinit();
    }

    /// KERN_PROCARGS2 layout: `argc: i32 | exec_path: NUL-padded | argv[0..argc] | env[..]`.
    /// argc covers only argv, so skip the exec_path NUL padding and stop after
    /// exactly argc entries — otherwise environment variables leak into the
    /// arg list (mirrors Rust).
    fn processArgs(alloc: std.mem.Allocator, pid: i32) ?[][]const u8 {
        var mib = [_]c_int{ CTL_KERN, KERN_PROCARGS2, pid };
        var size: usize = 0;
        if (darwin.sysctl(&mib, 3, null, &size, null, 0) != 0) return null;
        if (size <= @sizeOf(c_int)) return null;
        const buffer = alloc.alloc(u8, size) catch return null;
        defer alloc.free(buffer);
        var read_size = size;
        if (darwin.sysctl(&mib, 3, buffer.ptr, &read_size, null, 0) != 0) return null;
        const content = buffer[0..@min(read_size, size)];
        return parseProcArgs(alloc, content);
    }

    fn parseProcArgs(alloc: std.mem.Allocator, content: []const u8) ?[][]const u8 {
        if (content.len <= @sizeOf(c_int)) return null;
        var argc_bytes: [4]u8 = undefined;
        @memcpy(&argc_bytes, content[0..@sizeOf(c_int)]);
        const argc = std.mem.readInt(i32, &argc_bytes, .little);
        if (argc <= 0) return null;
        var offset: usize = @sizeOf(c_int);
        while (offset < content.len and content[offset] != 0) offset += 1;
        while (offset < content.len and content[offset] == 0) offset += 1;
        var out = std.ArrayList([]const u8).empty;
        var n: usize = 0;
        while (offset < content.len and n < @as(usize, @intCast(argc))) : (n += 1) {
            const end = std.mem.indexOfScalar(u8, content[offset..], 0) orelse content.len;
            if (end == offset) break;
            out.append(alloc, content[offset..end]) catch return null;
            offset = end + 1;
        }
        return out.toOwnedSlice(alloc) catch null;
    }
};

// ═══════════════════════════════════════════════════════════════════════
// Windows backend — Toolhelp snapshot + TerminateProcess (compile-gated,
// untested here; mirrors the Rust platform module).
//
// Identity is pinned by the creation time captured at open; every operation
// re-opens the pid and verifies the creation time still matches (the Rust
// port keeps an open handle instead, which additionally reserves the pid
// slot — re-verification gives the same PID-reuse defense at the cost of a
// per-operation open).
// ═══════════════════════════════════════════════════════════════════════

const windows_impl = struct {
    const win = struct {
        extern "kernel32" fn CreateToolhelp32Snapshot(dwFlags: u32, th32ProcessID: u32) ?*anyopaque;
        extern "kernel32" fn Process32FirstW(hSnapshot: *anyopaque, lppe: *ProcessEntry32W) i32;
        extern "kernel32" fn Process32NextW(hSnapshot: *anyopaque, lppe: *ProcessEntry32W) i32;
        extern "kernel32" fn CloseHandle(hObject: ?*anyopaque) i32;
        extern "kernel32" fn OpenProcess(dwDesiredAccess: u32, bInheritHandle: i32, dwProcessId: u32) ?*anyopaque;
        extern "kernel32" fn TerminateProcess(hProcess: ?*anyopaque, uExitCode: u32) i32;
        extern "kernel32" fn QueryFullProcessImageNameW(hProcess: ?*anyopaque, dwFlags: u32, lpExeName: [*]u16, lpdwSize: *u32) i32;
        extern "kernel32" fn WaitForSingleObject(hHandle: ?*anyopaque, dwMilliseconds: u32) u32;
        extern "kernel32" fn GetProcessTimes(hProcess: ?*anyopaque, lpCreationTime: *Filetime, lpExitTime: *Filetime, lpKernelTime: *Filetime, lpUserTime: *Filetime) i32;
        extern "kernel32" fn ReadProcessMemory(hProcess: ?*anyopaque, lpBaseAddress: *const anyopaque, lpBuffer: *anyopaque, nSize: usize, lpNumberOfBytesRead: *usize) i32;
        extern "kernel32" fn GetCurrentProcessId() u32;
        extern "kernel32" fn LocalFree(hMem: ?*anyopaque) ?*anyopaque;
        extern "shell32" fn CommandLineToArgvW(lpCmdLine: [*]const u16, pNumArgs: *i32) [*]?[*:0]u16;
        extern "ntdll" fn NtQueryInformationProcess(ProcessHandle: ?*anyopaque, ProcessInformationClass: u32, ProcessInformation: *anyopaque, ProcessInformationLength: u32, ReturnLength: ?*u32) i32;
    };

    const ProcessEntry32W = extern struct {
        dwSize: u32,
        cntUsage: u32,
        th32ProcessID: u32,
        th32DefaultHeapID: usize,
        th32ModuleID: u32,
        cntThreads: u32,
        th32ParentProcessID: u32,
        pcPriClassBase: i32,
        dwFlags: u32,
        szExeFile: [260]u16,
    };

    const Filetime = extern struct {
        dw_low_date_time: u32,
        dw_high_date_time: u32,
    };

    const ProcessBasicInformation = extern struct {
        exit_status: i32,
        peb_base_address: usize,
        affinity_mask: usize,
        base_priority: i32,
        unique_process_id: usize,
        inherited_from_unique_process_id: usize,
    };

    const UnicodeString = extern struct {
        length: u16,
        maximum_length: u16,
        buffer: usize,
    };

    const PebPartial = extern struct {
        reserved1: [2]u8,
        being_debugged: u8,
        reserved2: [1]u8,
        reserved3: [2]usize,
        loader: usize,
        process_parameters: usize,
    };

    const UserProcessParametersPartial = extern struct {
        reserved1: [16]u8,
        reserved2: [10]usize,
        image_path_name: UnicodeString,
        command_line: UnicodeString,
    };

    const PROCESS_TERMINATE: u32 = 0x0001;
    const PROCESS_QUERY_INFORMATION: u32 = 0x0400;
    const PROCESS_VM_READ: u32 = 0x0010;
    const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
    const SYNCHRONIZE: u32 = 0x00100000;
    const PROCESS_BASIC_INFORMATION_CLASS: u32 = 0;
    const TH32CS_SNAPPROCESS: u32 = 0x00000002;
    const STATUS_SUCCESS: i32 = 0;
    const WAIT_OBJECT_0: u32 = 0;

    fn openProcess(pid: u32, access: u32) ?*anyopaque {
        const h = win.OpenProcess(access, 0, pid);
        if (h == null) return null;
        return h;
    }

    fn creationTime(handle: ?*anyopaque) ?u64 {
        var creation: Filetime = std.mem.zeroes(Filetime);
        var exit: Filetime = std.mem.zeroes(Filetime);
        var kernel: Filetime = std.mem.zeroes(Filetime);
        var user: Filetime = std.mem.zeroes(Filetime);
        if (win.GetProcessTimes(handle, &creation, &exit, &kernel, &user) == 0) return null;
        return (@as(u64, creation.dw_high_date_time) << 32) | creation.dw_low_date_time;
    }

    fn fromPid(alloc: std.mem.Allocator, pid: i32) ?Process {
        _ = alloc;
        if (pid <= 0) return null;
        const pid_u32: u32 = @intCast(pid);
        const handle = openProcess(pid_u32, PROCESS_QUERY_LIMITED_INFORMATION) orelse return null;
        defer _ = win.CloseHandle(handle);
        const ct = creationTime(handle) orelse return null;
        return .{ .pid = pid, .identity = ct };
    }

    /// Re-open the pid and confirm the creation time still matches before
    /// touching it (the PID-reuse defense).
    fn openVerified(alloc: std.mem.Allocator, p: Process, access: u32) ?*anyopaque {
        _ = alloc;
        const handle = openProcess(@intCast(p.pid), access) orelse return null;
        errdefer _ = win.CloseHandle(handle);
        const ct = creationTime(handle) orelse return null;
        if (ct != p.identity) return null;
        return handle;
    }

    fn isRunning(alloc: std.mem.Allocator, p: Process) bool {
        return statusOf(alloc, p) == .running;
    }

    fn statusOf(alloc: std.mem.Allocator, p: Process) Status {
        // `WaitForSingleObject` with a zero timeout is the definitive
        // liveness probe (avoids the STILL_ACTIVE == 259 pitfall).
        const handle = openVerified(alloc, p, SYNCHRONIZE) orelse return .exited;
        defer _ = win.CloseHandle(handle);
        return if (win.WaitForSingleObject(handle, 0) == WAIT_OBJECT_0) .exited else .running;
    }

    fn parentPid(alloc: std.mem.Allocator, p: Process) ?i32 {
        const handle = openVerified(alloc, p, PROCESS_QUERY_LIMITED_INFORMATION) orelse return null;
        defer _ = win.CloseHandle(handle);
        const info = basicInformation(handle) orelse return null;
        return std.math.cast(i32, info.inherited_from_unique_process_id) orelse null;
    }

    fn groupIdOf(alloc: std.mem.Allocator, p: Process) ?i32 {
        _ = alloc;
        _ = p;
        return null; // process groups are not exposed on Windows
    }

    fn killPid(alloc: std.mem.Allocator, p: Process, signal: i32) bool {
        _ = signal; // Windows has no signal abstraction — hard-terminate
        const handle = openVerified(alloc, p, PROCESS_TERMINATE) orelse return false;
        defer _ = win.CloseHandle(handle);
        return win.TerminateProcess(handle, 1) != 0;
    }

    fn argsOf(alloc: std.mem.Allocator, p: Process) ?[][]const u8 {
        const command_line = processCommandLine(alloc, p) orelse return null;
        defer alloc.free(command_line);
        return splitWindowsCommandLine(alloc, command_line) orelse null;
    }

    fn childrenOf(alloc: std.mem.Allocator, p: Process) ?[]Process {
        const tree = buildTree(alloc) catch return null;
        defer freeTree(alloc, &tree);
        const pid_u32: u32 = @intCast(p.pid);
        var out = std.ArrayList(Process).empty;
        if (tree.get(pid_u32)) |children| {
            for (children.items) |child_pid| {
                const child = fromPid(alloc, std.math.cast(i32, child_pid) orelse continue) orelse continue;
                if (statusOf(alloc, child) == .running) out.append(alloc, child) catch {};
            }
        }
        return out.toOwnedSlice(alloc) catch null;
    }

    fn findByPath(alloc: std.mem.Allocator, target: []const u8) ?[]Process {
        const snapshot = win.CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) orelse return null;
        defer _ = win.CloseHandle(snapshot);
        var entry: ProcessEntry32W = std.mem.zeroes(ProcessEntry32W);
        entry.dwSize = @sizeOf(ProcessEntry32W);
        var out = std.ArrayList(Process).empty;
        var buf: [32768]u16 = undefined;
        if (win.Process32FirstW(snapshot, &entry) == 0) return out.toOwnedSlice(alloc) catch null;
        while (true) {
            const handle = openProcess(entry.th32ProcessID, PROCESS_QUERY_LIMITED_INFORMATION);
            if (handle != null) {
                var size: u32 = buf.len;
                if (win.QueryFullProcessImageNameW(handle, 0, &buf, &size) != 0) {
                    const utf8 = std.unicode.utf16LeToUtf8Alloc(alloc, buf[0..size]) catch null;
                    if (utf8) |path| {
                        defer alloc.free(path);
                        if (std.mem.eql(u8, path, target)) {
                            if (fromPid(alloc, std.math.cast(i32, entry.th32ProcessID) orelse 0)) |proc| {
                                out.append(alloc, proc) catch {};
                            }
                        }
                    }
                }
                _ = win.CloseHandle(handle);
            }
            if (win.Process32NextW(snapshot, &entry) == 0) break;
        }
        return out.toOwnedSlice(alloc) catch null;
    }

    fn basicInformation(handle: ?*anyopaque) ?ProcessBasicInformation {
        var info: ProcessBasicInformation = std.mem.zeroes(ProcessBasicInformation);
        var returned: u32 = 0;
        const status = win.NtQueryInformationProcess(handle, PROCESS_BASIC_INFORMATION_CLASS, &info, @sizeOf(ProcessBasicInformation), &returned);
        return if (status == STATUS_SUCCESS) info else null;
    }

    fn readRemote(comptime T: type, handle: ?*anyopaque, address: usize) ?T {
        if (address == 0) return null;
        var value: T = undefined;
        var bytes_read: usize = 0;
        const ok = win.ReadProcessMemory(handle, @ptrFromInt(address), &value, @sizeOf(T), &bytes_read);
        return if (ok != 0 and bytes_read == @sizeOf(T)) value else null;
    }

    fn readRemoteUnicodeString(alloc: std.mem.Allocator, handle: ?*anyopaque, value: UnicodeString) ?[]u16 {
        if (value.length == 0 or value.buffer == 0 or value.length % 2 != 0) return null;
        const code_units: usize = value.length / 2;
        const buffer = alloc.alloc(u16, code_units) catch return null;
        var bytes_read: usize = 0;
        const ok = win.ReadProcessMemory(handle, @ptrFromInt(value.buffer), buffer.ptr, value.length, &bytes_read);
        if (ok == 0 or bytes_read != value.length) {
            alloc.free(buffer);
            return null;
        }
        return buffer;
    }

    fn processCommandLine(alloc: std.mem.Allocator, p: Process) ?[]u16 {
        const pid_u32: u32 = @intCast(p.pid);
        const read_handle = openProcess(pid_u32, PROCESS_QUERY_INFORMATION | PROCESS_VM_READ) orelse return null;
        defer _ = win.CloseHandle(read_handle);
        // PID-reuse defense: the fresh handle may resolve to a different
        // process than the one our identity pinned.
        const ct = creationTime(read_handle) orelse return null;
        if (ct != p.identity) return null;
        const info = basicInformation(read_handle) orelse return null;
        const peb: PebPartial = readRemote(PebPartial, read_handle, info.peb_base_address) orelse return null;
        if (peb.process_parameters == 0) return null;
        const params: UserProcessParametersPartial = readRemote(UserProcessParametersPartial, read_handle, peb.process_parameters) orelse return null;
        return readRemoteUnicodeString(alloc, read_handle, params.command_line);
    }

    fn splitWindowsCommandLine(alloc: std.mem.Allocator, command_line: []const u16) ?[][]const u8 {
        const wide = alloc.dupeZ(u16, command_line) catch return null;
        defer alloc.free(wide);
        var argc: i32 = 0;
        const argv = win.CommandLineToArgvW(wide.ptr, &argc);
        if (argv == null or argc <= 0) return null;
        defer _ = win.LocalFree(argv);
        var out = std.ArrayList([]const u8).empty;
        const n: usize = @intCast(argc);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const arg_ptr = argv[i] orelse continue;
            const utf8 = std.unicode.utf16LeToUtf8Alloc(alloc, std.mem.span(arg_ptr)) catch continue;
            out.append(alloc, utf8) catch {};
        }
        return out.toOwnedSlice(alloc) catch null;
    }

    fn buildTree(alloc: std.mem.Allocator) !std.AutoHashMap(u32, std.ArrayList(u32)) {
        var tree = std.AutoHashMap(u32, std.ArrayList(u32)).init(alloc);
        errdefer freeTree(alloc, &tree);
        const snapshot = win.CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) orelse return error.SnapshotFailed;
        defer _ = win.CloseHandle(snapshot);
        var entry: ProcessEntry32W = std.mem.zeroes(ProcessEntry32W);
        entry.dwSize = @sizeOf(ProcessEntry32W);
        if (win.Process32FirstW(snapshot, &entry) == 0) return tree;
        while (true) {
            const slot = try tree.getOrPut(entry.th32ParentProcessID);
            if (!slot.found_existing) slot.value_ptr.* = std.ArrayList(u32).empty;
            try slot.value_ptr.append(alloc, entry.th32ProcessID);
            if (win.Process32NextW(snapshot, &entry) == 0) break;
        }
        return tree;
    }

    fn freeTree(alloc: std.mem.Allocator, tree: *std.AutoHashMap(u32, std.ArrayList(u32))) void {
        var it = tree.iterator();
        while (it.next()) |e| e.value_ptr.deinit(alloc);
        tree.deinit();
    }
};

// ═══════════════════════════════════════════════════════════════════════
// Platform dispatch — comptime-gated on builtin.os.tag; only the host
// platform's arm is analyzed.
// ═══════════════════════════════════════════════════════════════════════

const impl = struct {
    fn fromPid(alloc: std.mem.Allocator, pid: i32) ?Process {
        return switch (os) {
            .linux => linux_impl.fromPid(alloc, pid),
            .macos => macos_impl.fromPid(alloc, pid),
            .windows => windows_impl.fromPid(alloc, pid),
            else => @compileError("pi_natives ps: unsupported OS " ++ @tagName(os)),
        };
    }

    fn statusOf(alloc: std.mem.Allocator, p: Process) Status {
        return switch (os) {
            .linux => linux_impl.statusOf(alloc, p),
            .macos => macos_impl.statusOf(alloc, p),
            .windows => windows_impl.statusOf(alloc, p),
            else => @compileError("pi_natives ps: unsupported OS " ++ @tagName(os)),
        };
    }

    fn parentPid(alloc: std.mem.Allocator, p: Process) ?i32 {
        return switch (os) {
            .linux => linux_impl.parentPid(alloc, p),
            .macos => macos_impl.parentPid(alloc, p),
            .windows => windows_impl.parentPid(alloc, p),
            else => @compileError("pi_natives ps: unsupported OS " ++ @tagName(os)),
        };
    }

    fn argsOf(alloc: std.mem.Allocator, p: Process) ?[][]const u8 {
        return switch (os) {
            .linux => linux_impl.argsOf(alloc, p),
            .macos => macos_impl.argsOf(alloc, p),
            .windows => windows_impl.argsOf(alloc, p),
            else => @compileError("pi_natives ps: unsupported OS " ++ @tagName(os)),
        };
    }

    fn childrenOf(alloc: std.mem.Allocator, p: Process) ?[]Process {
        return switch (os) {
            .linux => linux_impl.childrenOf(alloc, p),
            .macos => macos_impl.childrenOf(alloc, p),
            .windows => windows_impl.childrenOf(alloc, p),
            else => @compileError("pi_natives ps: unsupported OS " ++ @tagName(os)),
        };
    }

    fn killPid(alloc: std.mem.Allocator, p: Process, signal: i32) bool {
        return switch (os) {
            .linux => linux_impl.killPid(alloc, p, signal),
            .macos => macos_impl.killPid(alloc, p, signal),
            .windows => windows_impl.killPid(alloc, p, signal),
            else => @compileError("pi_natives ps: unsupported OS " ++ @tagName(os)),
        };
    }

    fn groupIdOf(alloc: std.mem.Allocator, p: Process) ?i32 {
        return switch (os) {
            .linux => linux_impl.groupIdOf(alloc, p),
            .macos => macos_impl.groupIdOf(alloc, p),
            .windows => windows_impl.groupIdOf(alloc, p),
            else => @compileError("pi_natives ps: unsupported OS " ++ @tagName(os)),
        };
    }

    fn findByPath(alloc: std.mem.Allocator, target: []const u8) ?[]Process {
        return switch (os) {
            .linux => linux_impl.findByPath(alloc, target),
            .macos => macos_impl.findByPath(alloc, target),
            .windows => windows_impl.findByPath(alloc, target),
            else => @compileError("pi_natives ps: unsupported OS " ++ @tagName(os)),
        };
    }

    /// The harness pid — the one process a run-cancellation sweep must never
    /// signal. On Unix this is a harmless safety net (the descendant walk is
    /// identity-pinned); on Windows a stale Toolhelp parent record can make
    /// the harness enumerate as a false descendant, so it is pruned.
    fn hostPid() i32 {
        return switch (os) {
            .linux => std.os.linux.getpid(),
            .macos => macos_impl.darwin.getpid(),
            .windows => std.math.cast(i32, windows_impl.win.GetCurrentProcessId()) orelse 0,
            else => 0,
        };
    }
};

// ═══════════════════════════════════════════════════════════════════════
// Shared tree / termination engine (ported from pi_shell::process)
// ═══════════════════════════════════════════════════════════════════════

fn sleepMs(ms: u64) void {
    const ns = ms * std.time.ns_per_ms;
    _ = std.c.nanosleep(
        &.{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) },
        null,
    );
}

/// Collect the live descendant tree in post-order (leaves first),
/// de-duplicating by pid so concurrent reparenting cannot trap us in a cycle.
fn liveDescendants(alloc: std.mem.Allocator, root: Process) ?std.ArrayList(Process) {
    var seen = std.AutoHashMap(i32, void).init(alloc);
    var out = std.ArrayList(Process).empty;
    seen.put(root.pid, {}) catch return null;
    collectDescendants(alloc, root, &seen, &out) catch return null;
    return out;
}

fn collectDescendants(
    alloc: std.mem.Allocator,
    parent: Process,
    seen: *std.AutoHashMap(i32, void),
    out: *std.ArrayList(Process),
) !void {
    const children = impl.childrenOf(alloc, parent) orelse return;
    for (children) |child| {
        if (seen.contains(child.pid)) continue;
        try seen.put(child.pid, {});
        try collectDescendants(alloc, child, seen, out);
        try out.append(alloc, child);
    }
}

/// True when `pid` is itself protected or descends — within the enumerated
/// `parents` map (pid -> recorded parent pid) — from a protected pid. Prunes
/// a whole protected subtree from a cancellation sweep (#7452).
fn pidInProtectedSubtree(pid: i32, protected: i32, parents: *const std.AutoHashMap(i32, i32)) bool {
    var current = pid;
    var hops: usize = 0;
    while (hops < 256) : (hops += 1) {
        if (current == protected) return true;
        const parent = parents.get(current) orelse return false;
        if (parent == current) return false;
        current = parent;
    }
    return false;
}

/// Live descendants with every protected subtree pruned, not just the exact
/// protected pid. With a single protected pid (the harness) this drops any
/// node whose recorded parent chain passes through it.
fn signalableDescendants(alloc: std.mem.Allocator, root: Process, protected: i32) []Process {
    var descendants = liveDescendants(alloc, root) orelse return &.{};
    if (protected == 0) return descendants.toOwnedSlice(alloc) catch &.{};
    var parents = std.AutoHashMap(i32, i32).init(alloc);
    for (descendants.items) |d| {
        if (impl.parentPid(alloc, d)) |pp| parents.put(d.pid, pp) catch {};
    }
    var out = std.ArrayList(Process).empty;
    for (descendants.items) |d| {
        if (!pidInProtectedSubtree(d.pid, protected, &parents)) {
            out.append(alloc, d) catch {};
        }
    }
    return out.toOwnedSlice(alloc) catch &.{};
}

fn allExited(alloc: std.mem.Allocator, root: Process, descendants: []const Process) bool {
    if (impl.statusOf(alloc, root) != .exited) return false;
    for (descendants) |d| {
        if (impl.statusOf(alloc, d) != .exited) return false;
    }
    return true;
}

/// Poll every 50ms until `root` and every `descendants` entry have exited,
/// bounded by `timeout_ms` (null = wait indefinitely). Returns whether they
/// are all gone by the end of the wait window.
fn waitForExit(alloc: std.mem.Allocator, root: Process, descendants: []const Process, timeout_ms: ?u64) bool {
    if (allExited(alloc, root, descendants)) return true;
    const poll_ms: u64 = 50;
    var elapsed: u64 = 0;
    while (timeout_ms == null or elapsed < timeout_ms.?) {
        const sleep_for = if (timeout_ms) |lim| @min(lim -| elapsed, poll_ms) else poll_ms;
        if (sleep_for == 0) break;
        sleepMs(sleep_for);
        elapsed += sleep_for;
        if (allExited(alloc, root, descendants)) return true;
    }
    return false;
}

/// Send `signal` to `root` and its descendants (children first), skipping the
/// harness. When self leads its own process group, the group is signalled
/// too — this catches grandchildren reparented to init when their immediate
/// parent died inside the walk. Returns the number of processes signalled
/// (the process-group call is not counted).
fn signalTree(alloc: std.mem.Allocator, root: Process, signal: i32) u32 {
    var signaled: u32 = 0;
    const protected = impl.hostPid();
    const descendants = signalableDescendants(alloc, root, protected);
    if (impl.groupIdOf(alloc, root)) |pgid| {
        if (pgid == root.pid) _ = process_util.killProcessGroup(pgid, signal);
    }
    for (descendants) |child| {
        if (impl.killPid(alloc, child, signal)) signaled += 1;
    }
    if (root.pid != protected) {
        if (impl.killPid(alloc, root, signal)) signaled += 1;
    }
    return signaled;
}

/// Gracefully terminate `root` and its descendants: TERM the optional
/// process group, every live descendant, then the root; wait up to
/// `graceful_ms` for the tree to exit (negative skips the wait); then
/// escalate to KILL, re-walking the tree so grandchildren spawned during the
/// grace period are signalled too, and wait up to `timeout_ms`. Returns true
/// when the tree has exited by the end of the hard wave's wait window.
fn terminateTree(alloc: std.mem.Allocator, root: Process, group: bool, graceful_ms: i32, timeout_ms: u32) bool {
    if (impl.statusOf(alloc, root) != .running) return true;
    const pgid: ?i32 = if (group) impl.groupIdOf(alloc, root) else null;
    const protected = impl.hostPid();

    // Polite wave.
    if (pgid) |g| _ = process_util.killProcessGroup(g, process_util.TERM_SIGNAL);
    var descendants = signalableDescendants(alloc, root, protected);
    for (descendants) |child| _ = impl.killPid(alloc, child, process_util.TERM_SIGNAL);
    if (root.pid != protected) _ = impl.killPid(alloc, root, process_util.TERM_SIGNAL);

    if (graceful_ms >= 0) {
        if (waitForExit(alloc, root, descendants, @intCast(graceful_ms))) return true;
    }

    // Hard wave.
    if (pgid) |g| _ = process_util.killProcessGroup(g, process_util.KILL_SIGNAL);
    descendants = signalableDescendants(alloc, root, protected);
    for (descendants) |child| _ = impl.killPid(alloc, child, process_util.KILL_SIGNAL);
    if (root.pid != protected) _ = impl.killPid(alloc, root, process_util.KILL_SIGNAL);

    return waitForExit(alloc, root, descendants, timeout_ms);
}

// ═══════════════════════════════════════════════════════════════════════
// N-API surface — `Process` class + `ProcessStatus` enum object
// ═══════════════════════════════════════════════════════════════════════

/// Heap state attached to each JS handle via `napi_wrap`.
const Ref = struct {
    pid: i32,
    identity: u64,
};

fn toProcess(ref: Ref) Process {
    return .{ .pid = ref.pid, .identity = ref.identity };
}

fn finalizeRef(_: napi.napi_env, data: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    const ref: *Ref = @ptrCast(@alignCast(data orelse return));
    c_alloc.destroy(ref);
}

fn makeProcessObject(env: napi.napi_env, ref: Ref) !napi.napi_value {
    const native = try c_alloc.create(Ref);
    native.* = ref;
    errdefer c_alloc.destroy(native);
    var obj: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_object(env, &obj));
    try napi.check(env, napi.napi_wrap(env, obj, native, finalizeRef, null, null));
    try napi.check(env, napi.napi_define_properties(env, obj, instance_props.len, &instance_props));
    return obj;
}

fn getThis(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    var this: napi.napi_value = undefined;
    var argc: usize = 0;
    try napi.check(env, napi.napi_get_cb_info(env, info, &argc, null, &this, null));
    return this;
}

fn unwrapRef(env: napi.napi_env, this: napi.napi_value) !*Ref {
    var native: ?*anyopaque = undefined;
    if (napi.napi_unwrap(env, this, &native) != .ok) {
        _ = napi.napi_throw_type_error(env, null, "Process method called on a non-Process object");
        return error.Thrown;
    }
    return @ptrCast(@alignCast(native orelse return error.Thrown));
}

/// Return argv[0] when it is an options object, null when it is
/// null/undefined, and throw a TypeError for anything else.
fn readOptions(env: napi.napi_env, info: napi.napi_callback_info) anyerror!?napi.napi_value {
    var argc: usize = 1;
    var argv: [1]napi.napi_value = undefined;
    try napi.check(env, napi.napi_get_cb_info(env, info, &argc, &argv, null, null));
    if (argc == 0) return null;
    var t: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, argv[0], &t));
    return switch (t) {
        .undefined, .null => null,
        .object => argv[0],
        else => blk: {
            _ = napi.napi_throw_type_error(env, null, "options must be an object");
            break :blk error.Thrown;
        },
    };
}

/// Throw "`name` must be `expected`" with the option name baked in at
/// comptime (runtime string concatenation is not possible).
fn optTypeError(env: napi.napi_env, comptime name: []const u8, comptime expected: []const u8) error{Thrown} {
    const full = comptime name ++ " must be " ++ expected;
    var msg: [full.len + 1:0]u8 = undefined;
    @memcpy(msg[0..full.len], full);
    msg[full.len] = 0;
    _ = napi.napi_throw_type_error(env, null, &msg);
    return error.Thrown;
}

fn getOptBool(env: napi.napi_env, obj: napi.napi_value, comptime name: anytype, default: bool) !bool {
    var v: napi.napi_value = undefined;
    try napi.check(env, napi.napi_get_named_property(env, obj, name, &v));
    var t: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, v, &t));
    return switch (t) {
        .undefined, .null => default,
        .boolean => napi.getBool(env, v),
        else => optTypeError(env, name, "a boolean"),
    };
}

fn getOptInt32(env: napi.napi_env, obj: napi.napi_value, comptime name: anytype, default: i32) !i32 {
    var v: napi.napi_value = undefined;
    try napi.check(env, napi.napi_get_named_property(env, obj, name, &v));
    var t: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, v, &t));
    return switch (t) {
        .undefined, .null => default,
        .number => napi.getInt32(env, v),
        else => optTypeError(env, name, "a number"),
    };
}

fn getOptU32(env: napi.napi_env, obj: napi.napi_value, comptime name: anytype, default: u32) !u32 {
    var v: napi.napi_value = undefined;
    try napi.check(env, napi.napi_get_named_property(env, obj, name, &v));
    var t: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, v, &t));
    return switch (t) {
        .undefined, .null => default,
        .number => napi.getU32(env, v),
        else => optTypeError(env, name, "a number"),
    };
}

fn createStringArray(env: napi.napi_env, items: []const []const u8) !napi.napi_value {
    var arr: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_array_with_length(env, items.len, &arr));
    for (items, 0..) |s, i| {
        var el: napi.napi_value = undefined;
        try napi.check(env, napi.napi_create_string_utf8(env, s.ptr, s.len, &el));
        try napi.check(env, napi.napi_set_element(env, arr, @intCast(i), el));
    }
    return arr;
}

// --- instance properties ---

fn pidGetter(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    const ref = unwrapRef(env, getThis(env, info) catch return napi.nullValue()) catch return napi.nullValue();
    return napi.createInt32(env, ref.pid) catch napi.nullValue();
}

fn ppidGetter(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    const ref = unwrapRef(env, getThis(env, info) catch return napi.nullValue()) catch return napi.nullValue();
    var arena = std.heap.ArenaAllocator.init(c_alloc);
    defer arena.deinit();
    const ppid = impl.parentPid(arena.allocator(), toProcess(ref.*)) orelse
        return napi.createNull(env) catch napi.nullValue();
    return napi.createInt32(env, ppid) catch napi.nullValue();
}

fn argsMethod(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    const ref = unwrapRef(env, getThis(env, info) catch return napi.nullValue()) catch return napi.nullValue();
    var arena = std.heap.ArenaAllocator.init(c_alloc);
    defer arena.deinit();
    const items = impl.argsOf(arena.allocator(), toProcess(ref.*)) orelse return createStringArray(env, &.{}) catch napi.nullValue();
    return createStringArray(env, items) catch napi.nullValue();
}

fn killTreeMethod(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    const ref = unwrapRef(env, getThis(env, info) catch return napi.nullValue()) catch return napi.nullValue();
    var signal: i32 = process_util.KILL_SIGNAL;
    var argc: usize = 1;
    var argv: [1]napi.napi_value = undefined;
    if (napi.napi_get_cb_info(env, info, &argc, &argv, null, null) != .ok) return napi.nullValue();
    if (argc >= 1) {
        var t: napi.napi_valuetype = undefined;
        if (napi.napi_typeof(env, argv[0], &t) != .ok) return napi.nullValue();
        if (t != .null and t != .undefined) {
            signal = napi.getInt32(env, argv[0]) catch return napi.nullValue();
        }
    }
    var arena = std.heap.ArenaAllocator.init(c_alloc);
    defer arena.deinit();
    const count = signalTree(arena.allocator(), toProcess(ref.*), signal);
    return napi.createUint32(env, count) catch napi.nullValue();
}

fn groupIdMethod(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    const ref = unwrapRef(env, getThis(env, info) catch return napi.nullValue()) catch return napi.nullValue();
    var arena = std.heap.ArenaAllocator.init(c_alloc);
    defer arena.deinit();
    const pgid = impl.groupIdOf(arena.allocator(), toProcess(ref.*)) orelse
        return napi.createNull(env) catch napi.nullValue();
    return napi.createInt32(env, pgid) catch napi.nullValue();
}

fn childrenMethod(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    const ref = unwrapRef(env, getThis(env, info) catch return napi.nullValue()) catch return napi.nullValue();
    var arena = std.heap.ArenaAllocator.init(c_alloc);
    defer arena.deinit();
    const list = impl.childrenOf(arena.allocator(), toProcess(ref.*)) orelse return createProcessArray(env, &.{}) catch napi.nullValue();
    return createProcessArray(env, list) catch napi.nullValue();
}

fn statusMethod(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    const ref = unwrapRef(env, getThis(env, info) catch return napi.nullValue()) catch return napi.nullValue();
    var arena = std.heap.ArenaAllocator.init(c_alloc);
    defer arena.deinit();
    const st = impl.statusOf(arena.allocator(), toProcess(ref.*));
    return napi.createString(env, if (st == .running) "running" else "exited") catch napi.nullValue();
}

fn createProcessArray(env: napi.napi_env, processes: []const Process) !napi.napi_value {
    var arr: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_array_with_length(env, processes.len, &arr));
    for (processes, 0..) |p, i| {
        const el = try makeProcessObject(env, .{ .pid = p.pid, .identity = p.identity });
        try napi.check(env, napi.napi_set_element(env, arr, @intCast(i), el));
    }
    return arr;
}

// --- async: terminate / waitForExit ---

const TerminateArgs = struct {
    pid: i32,
    identity: u64,
    group: bool,
    graceful_ms: i32,
    timeout_ms: u32,
};

fn buildTerminateArgs(env: napi.napi_env, info: napi.napi_callback_info, alloc: std.mem.Allocator) anyerror!TerminateArgs {
    _ = alloc;
    const ref = unwrapRef(env, getThis(env, info) catch return error.Thrown) catch return error.Thrown;
    var group = false;
    var graceful_ms: i32 = 1000;
    var timeout_ms: u32 = 5000;
    if (try readOptions(env, info)) |obj| {
        group = try getOptBool(env, obj, "group", false);
        graceful_ms = try getOptInt32(env, obj, "gracefulMs", 1000);
        timeout_ms = try getOptU32(env, obj, "timeoutMs", 5000);
    }
    return .{ .pid = ref.pid, .identity = ref.identity, .group = group, .graceful_ms = graceful_ms, .timeout_ms = timeout_ms };
}

/// task.runAsync cannot instantiate primitive `Result` types (`@hasDecl` on
/// a bool is invalid Zig), so async booleans ride in a one-field struct.
const BoolResult = struct {
    value: bool,
};

fn executeTerminate(alloc: std.mem.Allocator, args: *const TerminateArgs) anyerror!BoolResult {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    return .{ .value = terminateTree(
        arena.allocator(),
        .{ .pid = args.pid, .identity = args.identity },
        args.group,
        args.graceful_ms,
        args.timeout_ms,
    ) };
}

const WaitArgs = struct {
    pid: i32,
    identity: u64,
    timeout_ms: ?u64,
};

fn buildWaitArgs(env: napi.napi_env, info: napi.napi_callback_info, alloc: std.mem.Allocator) anyerror!WaitArgs {
    _ = alloc;
    const ref = unwrapRef(env, getThis(env, info) catch return error.Thrown) catch return error.Thrown;
    var timeout_ms: ?u64 = null;
    if (try readOptions(env, info)) |obj| {
        var v: napi.napi_value = undefined;
        try napi.check(env, napi.napi_get_named_property(env, obj, "timeoutMs", &v));
        var t: napi.napi_valuetype = undefined;
        try napi.check(env, napi.napi_typeof(env, v, &t));
        switch (t) {
            .undefined, .null => {}, // omit -> wait indefinitely
            .number => timeout_ms = try napi.getU32(env, v),
            else => {
                _ = napi.napi_throw_type_error(env, null, "timeoutMs must be a number");
                return error.Thrown;
            },
        }
    }
    return .{ .pid = ref.pid, .identity = ref.identity, .timeout_ms = timeout_ms };
}

fn executeWait(alloc: std.mem.Allocator, args: *const WaitArgs) anyerror!BoolResult {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    return .{ .value = waitForExit(arena.allocator(), .{ .pid = args.pid, .identity = args.identity }, &.{}, args.timeout_ms) };
}

fn completeBool(env: napi.napi_env, result: *BoolResult) anyerror!napi.napi_value {
    return napi.createBoolean(env, result.value);
}

fn terminateMethod(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return task.runAsync(env, info, TerminateArgs, BoolResult, buildTerminateArgs, executeTerminate, completeBool);
}

fn waitForExitMethod(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return task.runAsync(env, info, WaitArgs, BoolResult, buildWaitArgs, executeWait, completeBool);
}

const instance_props = [_]napi.napi_property_descriptor{
    .{ .utf8name = "pid", .name = null, .method = null, .getter = pidGetter, .setter = null, .value = null, .attributes = .none, .data = null },
    .{ .utf8name = "ppid", .name = null, .method = null, .getter = ppidGetter, .setter = null, .value = null, .attributes = .none, .data = null },
    .{ .utf8name = "args", .name = null, .method = argsMethod, .getter = null, .setter = null, .value = null, .attributes = .none, .data = null },
    .{ .utf8name = "killTree", .name = null, .method = killTreeMethod, .getter = null, .setter = null, .value = null, .attributes = .none, .data = null },
    .{ .utf8name = "terminate", .name = null, .method = terminateMethod, .getter = null, .setter = null, .value = null, .attributes = .none, .data = null },
    .{ .utf8name = "waitForExit", .name = null, .method = waitForExitMethod, .getter = null, .setter = null, .value = null, .attributes = .none, .data = null },
    .{ .utf8name = "groupId", .name = null, .method = groupIdMethod, .getter = null, .setter = null, .value = null, .attributes = .none, .data = null },
    .{ .utf8name = "children", .name = null, .method = childrenMethod, .getter = null, .setter = null, .value = null, .attributes = .none, .data = null },
    .{ .utf8name = "status", .name = null, .method = statusMethod, .getter = null, .setter = null, .value = null, .attributes = .none, .data = null },
};

// --- statics ---

fn fromPidStatic(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    const argv = napi.args(env, info, 1) catch return napi.nullValue();
    const pid = napi.getInt32(env, argv[0]) catch return napi.nullValue();
    var arena = std.heap.ArenaAllocator.init(c_alloc);
    defer arena.deinit();
    const p = impl.fromPid(arena.allocator(), pid) orelse
        return napi.createNull(env) catch napi.nullValue();
    return makeProcessObject(env, .{ .pid = p.pid, .identity = p.identity }) catch napi.nullValue();
}

fn fromPathStatic(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    const argv = napi.args(env, info, 1) catch return napi.nullValue();
    const path = napi.getString(env, argv[0], c_alloc) catch return napi.nullValue();
    defer c_alloc.free(path);
    var arena = std.heap.ArenaAllocator.init(c_alloc);
    defer arena.deinit();
    const matches = impl.findByPath(arena.allocator(), path) orelse return createProcessArray(env, &.{}) catch napi.nullValue();
    return createProcessArray(env, matches) catch napi.nullValue();
}

/// napi-rs `#[napi]` classes without an explicit constructor throw when
/// invoked with `new`; instances only come from the statics. Mirror that.
fn processCtor(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    _ = info;
    _ = napi.napi_throw_error(env, null, "Class contains no `constructor`, can not new it!");
    return napi.nullValue();
}

/// Register the `Process` class (constructor + static `fromPid`/`fromPath`)
/// and the `ProcessStatus` string-enum object on the module exports.
pub fn register(env: napi.napi_env, exports: napi.napi_value) void {
    var ctor: napi.napi_value = undefined;
    if (napi.napi_create_function(env, "Process", napi.NAPI_AUTO_LENGTH, processCtor, null, &ctor) != .ok) return;
    var from_pid: napi.napi_value = undefined;
    if (napi.napi_create_function(env, "fromPid", napi.NAPI_AUTO_LENGTH, fromPidStatic, null, &from_pid) != .ok) return;
    _ = napi.napi_set_named_property(env, ctor, "fromPid", from_pid);
    var from_path: napi.napi_value = undefined;
    if (napi.napi_create_function(env, "fromPath", napi.NAPI_AUTO_LENGTH, fromPathStatic, null, &from_path) != .ok) return;
    _ = napi.napi_set_named_property(env, ctor, "fromPath", from_path);
    _ = napi.napi_set_named_property(env, exports, "Process", ctor);

    // ProcessStatus string enum mirroring the Rust `#[napi(string_enum)]`
    // (non-enumerable properties, exactly like napi-rs).
    var status_obj: napi.napi_value = undefined;
    if (napi.napi_create_object(env, &status_obj) != .ok) return;
    const running = napi.createString(env, "running") catch return;
    const exited = napi.createString(env, "exited") catch return;
    var status_props = [_]napi.napi_property_descriptor{
        .{ .utf8name = "Running", .name = null, .method = null, .getter = null, .setter = null, .value = running, .attributes = .none, .data = null },
        .{ .utf8name = "Exited", .name = null, .method = null, .getter = null, .setter = null, .value = exited, .attributes = .none, .data = null },
    };
    if (napi.napi_define_properties(env, status_obj, status_props.len, &status_props) != .ok) return;
    _ = napi.napi_set_named_property(env, exports, "ProcessStatus", status_obj);
}

// ═══════════════════════════════════════════════════════════════════════
// Tests (Linux only — /proc enumeration and real process signals)
// ═══════════════════════════════════════════════════════════════════════

fn testingAlloc() std.mem.Allocator {
    return std.testing.allocator;
}

fn resolveSleepPath() ?[:0]const u8 {
    const candidates = [_][:0]const u8{ "/usr/bin/sleep", "/bin/sleep", "/usr/local/bin/sleep" };
    for (candidates) |c| {
        const fd_rc = std.os.linux.open(c.ptr, .{ .ACCMODE = .RDONLY }, 0);
        if (std.os.linux.errno(fd_rc) == .SUCCESS) {
            _ = std.os.linux.close(@intCast(fd_rc));
            return c;
        }
    }
    return null;
}

/// Fork + exec `sleep 30`; returns the child pid (parent side).
fn spawnSleep() ?i32 {
    const sleep_path = resolveSleepPath() orelse return null;
    const pid = std.c.fork();
    if (pid < 0) return null;
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ sleep_path.ptr, "30" };
        _ = std.c.execve(sleep_path.ptr, @ptrCast(&argv), std.c.environ);
        std.c._exit(127);
    }
    return pid;
}

test "fromPid on the current process" {
    if (os != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testingAlloc());
    defer arena.deinit();
    const a = arena.allocator();

    const self_pid = std.os.linux.getpid();
    const p = impl.fromPid(a, self_pid) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(self_pid, p.pid);
    // identity is the start time (field 22), which is > 0.
    try std.testing.expect(p.identity > 0);

    // ppid matches the OS-reported parent.
    const ppid = impl.parentPid(a, p) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i32, std.os.linux.getppid()), ppid);

    // status() == Running for self.
    try std.testing.expectEqual(Status.running, impl.statusOf(a, p));

    // groupId is our own process group.
    const pgid = impl.groupIdOf(a, p) orelse return error.TestUnexpectedResult;
    try std.testing.expect(pgid > 0);

    // args() non-empty with argv[0] present.
    const args = impl.argsOf(a, p) orelse return error.TestUnexpectedResult;
    try std.testing.expect(args.len >= 1);
    try std.testing.expect(args[0].len > 0);
}

test "children() shape" {
    if (os != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testingAlloc());
    defer arena.deinit();
    const a = arena.allocator();

    const self_pid = std.os.linux.getpid();
    const p = impl.fromPid(a, self_pid) orelse return error.TestUnexpectedResult;
    const children = impl.childrenOf(a, p) orelse return error.TestUnexpectedResult;
    for (children) |child| {
        try std.testing.expect(child.pid > 0);
        try std.testing.expect(child.pid != self_pid);
        // Each child is currently parented to self and running.
        const child_ppid = impl.parentPid(a, child) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(self_pid, child_ppid);
        try std.testing.expectEqual(Status.running, impl.statusOf(a, child));
    }
}

test "killTree on a spawned sleep child" {
    if (os != .linux) return error.SkipZigTest;
    const pid = spawnSleep() orelse return error.SkipZigTest;
    defer _ = std.c.waitpid(pid, null, 0); // reap

    var arena = std.heap.ArenaAllocator.init(testingAlloc());
    defer arena.deinit();
    const a = arena.allocator();

    const p = impl.fromPid(a, pid) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Status.running, impl.statusOf(a, p));

    const count = signalTree(a, p, process_util.KILL_SIGNAL);
    try std.testing.expect(count >= 1);

    // The child must die (may take a scheduler tick).
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        if (impl.statusOf(a, p) == .exited) break;
        sleepMs(10);
    }
    try std.testing.expectEqual(Status.exited, impl.statusOf(a, p));
}

test "terminate + waitForExit on a spawned sleep child" {
    if (os != .linux) return error.SkipZigTest;
    const pid = spawnSleep() orelse return error.SkipZigTest;
    defer _ = std.c.waitpid(pid, null, 0); // reap

    var arena = std.heap.ArenaAllocator.init(testingAlloc());
    defer arena.deinit();
    const a = arena.allocator();

    const p = impl.fromPid(a, pid) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Status.running, impl.statusOf(a, p));

    // waitForExit with a short timeout on a live process returns false.
    try std.testing.expect(!waitForExit(a, p, &.{}, 50));

    // terminate: sleep(30) dies on SIGTERM; graceful 1000ms then hard kill.
    const exited = terminateTree(a, p, false, 1000, 5000);
    try std.testing.expect(exited);
    try std.testing.expectEqual(Status.exited, impl.statusOf(a, p));

    // waitForExit on the (now exited) reference returns true immediately.
    try std.testing.expect(waitForExit(a, p, &.{}, null));
}

test "fromPid on a nonexistent pid returns null" {
    if (os != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testingAlloc());
    defer arena.deinit();
    const a = arena.allocator();
    // PID 1 exists; probe a pid that cannot exist (maxInt) and pid <= 0.
    try std.testing.expect(impl.fromPid(a, 0) == null);
    try std.testing.expect(impl.fromPid(a, -1) == null);
    try std.testing.expect(impl.fromPid(a, std.math.maxInt(i32)) == null);
    // pid 1 (init) exists on Linux.
    try std.testing.expect(impl.fromPid(a, 1) != null);
}
