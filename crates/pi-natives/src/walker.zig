//! Shared directory traversal (Zig port of the `pi-walker` workspace crate).
//!
//! Owns the native directory-read fast path that higher-level tools use for
//! globbing, grep candidate discovery, workspace scans, and fuzzy find.
//! The public API models `pi_walker::WalkRequest` so the wave-1b ports of
//! glob/fd/workspace/iofs can consume it directly.
//!
//! Traversal contract (mirrors pi-walker):
//!   - hidden-file handling (dotfile policy),
//!   - gitignore semantics (nested `.gitignore`, `.ignore`, `.git/info/
//!     exclude`, global core.excludesfile; negation `!`; anchored vs
//!     unanchored patterns; dir-only patterns; a whitelist cannot re-include
//!     inside an ignored directory),
//!   - `.git` is pruned via `skip_git`; `node_modules` via `skip_node_modules`,
//!   - `follow_links` (Never/Roots/Always) with symlink cycle detection,
//!   - symlink → file-type classification (target type when followed),
//!   - min/max depth, entry limits, directory-error collection,
//!   - `MtimeDescPathAsc` ranking,
//!   - an in-memory root/options scan cache with `invalidatePathString` /
//!     `invalidateAll`,
//!   - `resolveSearchPath`, `classifyFileType`, `normalizeRelativePath`.
//!
//! Implementation notes for the integrator:
//!   - Linux-only for now (raw getdents64 + statx syscalls via
//!     `std.os.linux`, matching pi-walker's `platform::linux` fast path).
//!     Other platforms need a `platform` section before this module can be
//!     built there.
//!   - `forEachFileCandidateParallel` is provided with a serial fallback
//!     (the contract only promises unordered delivery; stop semantics are
//!     honored).
//!   - The walk is single-threaded; per-directory listings are owned by the
//!     recursion frame and freed when the frame exits.

const std = @import("std");
const builtin = @import("builtin");
const glob = @import("globmatcher.zig");
const linux = std.os.linux;

comptime {
    if (builtin.os.tag != .linux) {
        @compileError("walker.zig currently supports Linux only (pi-walker's platform fast paths are per-OS)");
    }
}

// ---------------------------------------------------------------------------
// Public types
// ---------------------------------------------------------------------------

/// Filesystem entry kind reported by the walker.
pub const FileType = enum { file, dir, symlink };

/// Amount of metadata to collect while reading directories.
pub const WalkDetail = enum { minimal, full };

/// Traversal order for entries within each directory.
pub const WalkOrder = enum { unordered, path };

/// How directory-open errors are handled during traversal.
pub const DirectoryErrorMode = enum {
    /// Silently skip common race or permission failures and fail on other
    /// directory errors.
    skip_skippable,
    /// Deliver directory errors to the visitor so GNU-style consumers can
    /// report them and continue.
    visit,
};

/// Symbolic-link traversal policy.
pub const FollowLinks = enum { never, roots, always };

/// Shared cache use policy for high-level walk requests.
pub const CachePolicy = enum { disabled, enabled };

/// Empty cached-result revalidation policy for `WalkRequest.collect`.
pub const EmptyRecheck = union(enum) {
    /// Never re-scan an empty cached result.
    never,
    /// Re-scan empty cached results at or above the configured
    /// `FS_SCAN_EMPTY_RECHECK_MS` threshold.
    configured,
    /// Re-scan empty cached results at or above this cache age.
    after_millis: u64,
};

/// Size metadata policy for high-level requests.
pub const SizeHintPolicy = enum { from_detail, never, when_cheap, always };

/// Directory visit order for high-level requests.
pub const VisitOrder = enum { pre_order, contents_first };

/// Ranking applied to high-level collected entries after filtering.
pub const WalkRank = enum {
    /// Sort by normalized relative path in ascending byte order.
    path_asc,
    /// Sort by modification time descending, then normalized relative path
    /// ascending. Entries without modification times sort after entries with
    /// modification times.
    mtime_desc_path_asc,
};

/// Traversal decision returned by streaming closures.
pub const WalkDecision = enum { include, skip, skip_descend, stop };

/// Control returned by low-level visitors.
pub const WalkControl = enum { @"continue", skip_descend, quit };

/// Status returned by native traversal.
pub const WalkStatus = enum { complete, stopped };

/// Control returned by file-candidate sinks (parallel API contract).
pub const ParallelWalkControl = enum { @"continue", stop };

/// Backend path used by a high-level collection.
pub const WalkBackend = enum { fresh, cached };

/// Owned regular-file candidate returned by high-level file collection.
pub const FileCandidate = struct {
    /// Absolute filesystem path to the regular file (owned).
    path: []u8,
    /// Relative path from the walk root, using `/` separators (owned).
    relative: []u8,
    /// Modification time in milliseconds since the Unix epoch, when requested.
    mtime: ?f64,
    /// File size in bytes, when requested.
    size: ?f64,

    pub fn deinit(self: *FileCandidate, alloc: std.mem.Allocator) void {
        alloc.free(self.path);
        alloc.free(self.relative);
        self.* = undefined;
    }
};

/// Free a `[]FileCandidate` returned by `collectFileCandidates`.
pub fn freeFileCandidates(alloc: std.mem.Allocator, candidates: []FileCandidate) void {
    for (candidates) |*c| c.deinit(alloc);
    alloc.free(candidates);
}

/// Owned entry returned by `collectEntries` and friends.
pub const CollectedEntry = struct {
    /// Relative path from the root, using `/` separators (owned).
    path: []u8,
    /// Filesystem entry kind.
    file_type: FileType,
    /// Modification time in milliseconds since the Unix epoch, when requested.
    mtime: ?f64,
    /// File size in bytes for regular files, when requested.
    size: ?f64,

    pub fn deinit(self: *CollectedEntry, alloc: std.mem.Allocator) void {
        alloc.free(self.path);
        self.* = undefined;
    }

    /// Return whether this entry is a regular file.
    pub fn isFile(self: *const CollectedEntry) bool {
        return self.file_type == .file;
    }

    /// Return whether this entry is a directory.
    pub fn isDir(self: *const CollectedEntry) bool {
        return self.file_type == .dir;
    }

    /// Return this entry's depth below the traversal root.
    pub fn depth(self: *const CollectedEntry) usize {
        if (self.path.len == 0) return 0;
        var count: usize = 0;
        for (self.path) |b| {
            if (b == '/') count += 1;
        }
        return count + 1;
    }

    /// Return this entry's absolute path under `root` (owned by `alloc`).
    pub fn absolutePath(self: *const CollectedEntry, alloc: std.mem.Allocator, root: []const u8) ![]u8 {
        if (self.path.len == 0) return alloc.dupe(u8, root);
        return joinPath(alloc, &.{ root, self.path });
    }
};

/// Free a `[]CollectedEntry`.
pub fn freeCollectedEntries(alloc: std.mem.Allocator, entries: []CollectedEntry) void {
    for (entries) |*e| e.deinit(alloc);
    alloc.free(entries);
}

/// Free only the path strings owned by `entries` (not the slice itself).
fn freeEntryPaths(alloc: std.mem.Allocator, entries: []CollectedEntry) void {
    for (entries) |*e| alloc.free(e.path);
}

/// Summary statistics for a high-level collection.
pub const WalkStats = struct {
    /// Age of the cache entry in milliseconds; zero means freshly scanned.
    cache_age_ms: u64 = 0,
    /// Entries before high-level filtering.
    scanned_entries: usize = 0,
    /// Entries removed by high-level filtering.
    filtered_entries: usize = 0,
    /// Entries removed by the high-level limit.
    limited_entries: usize = 0,
};

/// Owned entries and metadata returned by `WalkRequest.collect`.
pub const WalkOutcome = struct {
    /// Entries after high-level filtering and limits.
    entries: []CollectedEntry,
    /// Collection backend classification.
    backend: WalkBackend,
    /// Collection statistics.
    stats: WalkStats,

    pub fn deinit(self: *WalkOutcome, alloc: std.mem.Allocator) void {
        freeCollectedEntries(alloc, self.entries);
        self.* = undefined;
    }
};

/// Owned entries returned by `collectEntries` plus cache metadata.
pub const CollectedEntries = struct {
    entries: []CollectedEntry,
    /// Age of the cache entry in milliseconds; zero means freshly scanned.
    cache_age_ms: u64 = 0,
    /// Whether these entries were served from the shared scan cache
    /// (explicit rather than derived from `cache_age_ms`, because a hit
    /// within the same millisecond would otherwise look like a fresh scan).
    from_cache: bool = false,

    pub fn deinit(self: *CollectedEntries, alloc: std.mem.Allocator) void {
        freeCollectedEntries(alloc, self.entries);
        self.* = undefined;
    }
};

/// Options shared by native traversal consumers (mirrors
/// `pi_walker::WalkOptions`).
pub const WalkOptions = struct {
    include_hidden: bool = true,
    use_gitignore: bool = false,
    skip_git: bool = false,
    skip_node_modules: bool = false,
    follow_links: FollowLinks = .never,
    detail: WalkDetail = .minimal,
    order: WalkOrder = .path,
    emit_root: bool = false,
    min_depth: usize = 1,
    max_depth: usize = std.math.maxInt(usize),
    contents_first: bool = false,
    directory_errors: DirectoryErrorMode = .visit,
    same_file_system: bool = false,
    cache: bool = false,
};

/// Heartbeat invoked periodically during long walks. The callback returns
/// an error to cancel traversal (mapped to `WalkError.walk_interrupted`).
pub const Heartbeat = struct {
    ctx: ?*anyopaque = null,
    callback: *const fn (ctx: ?*anyopaque) anyerror!void = noopHeartbeatCb,

    pub fn call(self: Heartbeat) anyerror!void {
        return self.callback(self.ctx);
    }
};

fn noopHeartbeatCb(_: ?*anyopaque) anyerror!void {}

/// A heartbeat that never cancels.
pub fn noopHeartbeat() Heartbeat {
    return .{};
}

/// Error details for `WalkError.walk_interrupted` / `WalkError.walk_invalid_data`.
///
/// Passed as an optional out-parameter to the fallible walk APIs. When
/// non-null and the call fails, `kind` is set and `path`/`message` receive
/// owned copies (free with `deinit`); `err` carries the interrupting error
/// for `walk_interrupted`. Unused fields are empty.
pub const WalkErrInfo = struct {
    kind: enum { none, interrupted, invalid_data } = .none,
    err: anyerror = error.Unexpected,
    /// Owned; empty when unused.
    path: []u8 = &.{},
    /// Owned; empty when unused.
    message: []u8 = &.{},

    pub fn deinit(self: *WalkErrInfo, alloc: std.mem.Allocator) void {
        if (self.path.len > 0) alloc.free(self.path);
        if (self.message.len > 0) alloc.free(self.message);
        self.* = .{};
    }
};

/// Errors returned by the fallible walk APIs.
pub const WalkError = error{ walk_interrupted, walk_invalid_data };

// ---------------------------------------------------------------------------
// Error plumbing
// ---------------------------------------------------------------------------

const InternalError = error{
    NotFound,
    NotDir,
    AccessDenied,
    Interrupted,
    NameTooLong,
    SystemResources,
    SymLinkLoop,
    InvalidData,
    OutOfMemory,
    Unexpected,
};

/// Convert a raw syscall return value into an `InternalError`.
fn errnoToInternal(r: usize) InternalError {
    const err = linux.errno(r);
    return switch (err) {
        .SUCCESS => error.Unexpected, // should never be called on success
        .NOENT => error.NotFound,
        .NOTDIR => error.NotDir,
        .ACCES => error.AccessDenied,
        .INTR => error.Interrupted,
        .NAMETOOLONG => error.NameTooLong,
        .NOMEM => error.SystemResources,
        .LOOP => error.SymLinkLoop,
        .INVAL => error.InvalidData,
        else => error.Unexpected,
    };
}

fn internalToWalkError(err: InternalError) WalkError {
    return switch (err) {
        error.NotFound, error.NotDir, error.AccessDenied, error.Interrupted, error.NameTooLong, error.SystemResources, error.SymLinkLoop, error.InvalidData, error.Unexpected => error.walk_invalid_data,
    };
}

/// Record invalid-data details into the caller's `WalkErrInfo` (owned copies).
fn recordInvalidData(alloc: std.mem.Allocator, err_info: ?*WalkErrInfo, path: []const u8, message: []const u8) void {
    const info = err_info orelse return;
    if (info.kind == .none) {
        info.kind = .invalid_data;
        info.path = alloc.dupe(u8, path) catch return;
        info.message = alloc.dupe(u8, message) catch return;
    }
}

fn recordInterrupted(err_info: ?*WalkErrInfo, err: anyerror) void {
    const info = err_info orelse return;
    if (info.kind == .none) {
        info.kind = .interrupted;
        info.err = err;
    }
}

fn errnoName(err: InternalError) []const u8 {
    return @errorName(err);
}

fn ioErrorMessage(err: InternalError, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}", .{errnoName(err)}) catch "io error";
}

// ---------------------------------------------------------------------------
// Linux platform helpers (getdents64 + statx, port of pi-walker's
// platform::linux)
// ---------------------------------------------------------------------------

const BUFFER_SIZE: usize = 256 * 1024;
const LINUX_DIRENT64_NAME_OFFSET: usize = 19;

const statx_type = linux.STATX{ .TYPE = true };
const statx_basic = linux.STATX{ .TYPE = true, .MTIME = true, .SIZE = true };

const EntryStat = struct {
    file_type: ?FileType,
    mtime: ?f64 = null,
    size: ?f64 = null,
};

/// statx a name relative to `dirfd` (or an absolute path when `dirfd` is
/// AT.FDCWD). `follow` selects stat-vs-lstat semantics.
fn statxEntry(dirfd: i32, path: []const u8, follow: bool, full: bool) InternalError!?EntryStat {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPath(path, &path_buf) catch return error.NameTooLong;
    var flags: u32 = linux.AT.NO_AUTOMOUNT;
    if (!follow) flags |= linux.AT.SYMLINK_NOFOLLOW;
    var statx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(dirfd, pz, flags, if (full) statx_basic else statx_type, &statx);
    const err = linux.errno(rc);
    if (err != .SUCCESS) return errnoToInternal(rc);
    const file_type = fileTypeFromMode(statx.mode) orelse return null;
    const mtime = if (full and statx.mask.MTIME) blk: {
        break :blk mtimeMillis(statx.mtime.sec, statx.mtime.nsec);
    } else null;
    const size = if (full and file_type == .file and statx.mask.SIZE)
        @as(f64, @floatFromInt(statx.size))
    else
        null;
    return .{ .file_type = file_type, .mtime = mtime, .size = size };
}

fn fileTypeFromMode(mode: u16) ?FileType {
    return switch (mode & linux.S.IFMT) {
        linux.S.IFREG => .file,
        linux.S.IFDIR => .dir,
        linux.S.IFLNK => .symlink,
        else => null,
    };
}

fn fileTypeFromDtype(d_type: u8) ?FileType {
    return switch (d_type) {
        linux.DT.REG => .file,
        linux.DT.DIR => .dir,
        linux.DT.LNK => .symlink,
        else => null,
    };
}

/// The (dev, ino) pair identifying a directory, following symlinks.
const DirIdentity = struct { dev_major: u32, dev_minor: u32, ino: u64 };

fn dirIdentity(path: []const u8) ?DirIdentity {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPath(path, &path_buf) catch return null;
    var statx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(linux.AT.FDCWD, pz, linux.AT.NO_AUTOMOUNT, statx_type, &statx);
    if (linux.errno(rc) != .SUCCESS) return null;
    return .{ .dev_major = statx.dev_major, .dev_minor = statx.dev_minor, .ino = statx.ino };
}

fn openDir(path: []const u8) InternalError!i32 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPath(path, &path_buf) catch return error.NameTooLong;
    const flags = linux.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true };
    const fd = linux.openat(linux.AT.FDCWD, pz, flags, 0);
    const err = linux.errno(fd);
    if (err != .SUCCESS) return errnoToInternal(fd);
    return @intCast(fd);
}

/// NUL-terminate `path` into `buf`; `buf` must hold max_path_bytes.
fn posixPath(path: []const u8, buf: []u8) error{NameTooLong}![:0]u8 {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.NameTooLong;
    if (path.len + 1 > buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf[0..path.len :0];
}

fn mtimeMillis(seconds: i64, nanos: u32) ?f64 {
    if (seconds < 0) return null;
    return @as(f64, @floatFromInt(seconds)) * 1000.0 + @as(f64, @floatFromInt(nanos)) / 1_000_000.0;
}

fn isSkippableDirError(err: InternalError) bool {
    return switch (err) {
        error.NotFound, error.NotDir, error.AccessDenied => true,
        else => false,
    };
}

fn isSkippableEntryError(err: InternalError) bool {
    return switch (err) {
        error.NotFound, error.NotDir, error.AccessDenied => true,
        else => false,
    };
}

/// Join path components with `/` (owned by `alloc`).
fn joinPath(alloc: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    var len: usize = 0;
    for (parts) |p| len += p.len;
    len += parts.len - 1;
    const out = try alloc.alloc(u8, len);
    var pos: usize = 0;
    for (parts, 0..) |p, i| {
        if (i > 0) {
            out[pos] = '/';
            pos += 1;
        }
        @memcpy(out[pos .. pos + p.len], p);
        pos += p.len;
    }
    return out;
}

// ---------------------------------------------------------------------------
// Gitignore machinery (port of the `ignore` crate semantics used by
// pi-walker: `.ignore`, `.gitignore`, `.git/info/exclude`, global
// core.excludesfile; negation, anchored/unanchored, dir-only patterns)
// ---------------------------------------------------------------------------

const IgnoreMatch = enum { none, ignore, whitelist };

const GitignoreLine = struct {
    is_whitelist: bool = false,
    is_only_dir: bool = false,
};

/// A compiled gitignore-style matcher rooted at one directory.
const Gitignore = struct {
    /// Absolute path of the directory this matcher is rooted at (arena-owned).
    root: []const u8,
    set: glob.GlobSet,
    /// Line metadata parallel to `set`'s patterns.
    lines: []GitignoreLine,
};

const IgnoreState = struct {
    parent: ?*const IgnoreState,
    ignore: ?*Gitignore,
    gitignore: ?*Gitignore,
    exclude: ?*Gitignore,
    has_git: bool,
    chain_has_matchers: bool,
    any_git: bool,
};

const FastIgnore = struct {
    global: ?*Gitignore,
    use_gitignore: bool,
};

const IgnoreEntryNames = struct {
    ignore_file: bool = false,
    gitignore_file: bool = false,
    git_dir: bool = false,
    repo_marker: bool = false,

    fn record(self: *IgnoreEntryNames, name: []const u8, file_type: FileType) void {
        if (file_type == .file or file_type == .symlink) {
            if (std.mem.eql(u8, name, ".ignore")) {
                self.ignore_file = true;
            } else if (std.mem.eql(u8, name, ".gitignore")) {
                self.gitignore_file = true;
            }
        }
        if (std.mem.eql(u8, name, ".git")) {
            self.git_dir = true;
            self.repo_marker = true;
        } else if (std.mem.eql(u8, name, ".jj")) {
            self.repo_marker = true;
        }
    }

    fn hasRelevant(self: IgnoreEntryNames) bool {
        return self.ignore_file or self.gitignore_file or self.git_dir or self.repo_marker;
    }
};

fn hasRepoMarker(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const git = joinToBuf(&buf, &.{ path, ".git" }) catch return false;
    if (isExistingPath(git)) return true;
    const jj = joinToBuf(&buf, &.{ path, ".jj" }) catch return false;
    return isExistingPath(jj);
}

fn joinToBuf(buf: []u8, parts: []const []const u8) error{NameTooLong}![]const u8 {
    var len: usize = 0;
    for (parts) |p| len += p.len;
    len += parts.len - 1;
    if (len >= buf.len) return error.NameTooLong;
    var pos: usize = 0;
    for (parts, 0..) |p, i| {
        if (i > 0) {
            buf[pos] = '/';
            pos += 1;
        }
        @memcpy(buf[pos .. pos + p.len], p);
        pos += p.len;
    }
    return buf[0..pos];
}

/// statx with follow semantics; type is a regular file?
fn isExistingPath(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPath(path, &buf) catch return false;
    var statx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(linux.AT.FDCWD, pz, linux.AT.NO_AUTOMOUNT | linux.AT.SYMLINK_NOFOLLOW, statx_type, &statx);
    return linux.errno(rc) == .SUCCESS;
}

/// Read a whole file (allocator-owned).
fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8) InternalError![]u8 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPath(path, &path_buf) catch return error.NameTooLong;
    const fd = linux.openat(linux.AT.FDCWD, pz, linux.O{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    const err = linux.errno(fd);
    if (err != .SUCCESS) return errnoToInternal(fd);
    defer _ = linux.close(@intCast(fd));
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = linux.read(@intCast(fd), &buf, buf.len);
        const rerr = linux.errno(n);
        if (rerr != .SUCCESS) return errnoToInternal(n);
        if (n == 0) break;
        try out.appendSlice(alloc, buf[0..n]);
    }
    return out.toOwnedSlice(alloc);
}

/// Port of `ignore::gitignore::GitignoreBuilder::add_line` glob
/// transformation. Returns the compiled actual glob, or null when the line
/// should be skipped (comment/blank).
fn gitignoreLineGlob(
    arena: std.mem.Allocator,
    line_in: []const u8,
) GlobLineResult {
    var line = line_in;
    if (line.len > 0 and line[0] == '#') return .skip;
    // Git trims trailing whitespace unless the line ends with an escaped
    // space (`\ `).
    if (!(line.len >= 2 and line[line.len - 2] == '\\' and line[line.len - 1] == ' ')) {
        line = std.mem.trimEnd(u8, line, " \t");
    }
    if (line.len == 0) return .skip;

    var is_whitelist = false;
    var is_absolute = false;
    if (startsWith(line, "\\!") or startsWith(line, "\\#")) {
        line = line[1..];
        if (line.len > 0 and line[0] == '/') is_absolute = true;
    } else {
        if (line.len > 0 and line[0] == '!') {
            is_whitelist = true;
            line = line[1..];
        }
        if (line.len > 0 and line[0] == '/') {
            line = line[1..];
            is_absolute = true;
        }
    }
    var is_only_dir = false;
    if (line.len > 0 and line[line.len - 1] == '/') {
        is_only_dir = true;
        line = line[0 .. line.len - 1];
        if (line.len > 0 and line[line.len - 1] == '\\') {
            line = line[0 .. line.len - 1];
        }
    }
    var actual = line;
    // Unanchored patterns without a slash match at any depth below the
    // gitignore's directory.
    if (!is_absolute and std.mem.indexOfScalar(u8, line, '/') == null) {
        if (!(startsWith(actual, "**/") or std.mem.eql(u8, actual, "**"))) {
            actual = arena.dupe(u8, "**/") catch return .skip;
            actual = arena.dupe(u8, tryConcat(arena, actual, line)) catch return .skip;
        }
    }
    if (std.mem.endsWith(u8, actual, "/**")) {
        actual = arena.dupe(u8, tryConcat(arena, actual, "/*")) catch return .skip;
    }
    if (actual.len == 0) return .skip;
    return .{ .ok = .{ .actual = actual, .is_whitelist = is_whitelist, .is_only_dir = is_only_dir } };
}

const GlobLineResult = union(enum) {
    skip,
    ok: struct {
        actual: []const u8,
        is_whitelist: bool,
        is_only_dir: bool,
    },
};

fn tryConcat(arena: std.mem.Allocator, a: []const u8, b: []const u8) []const u8 {
    const out = arena.alloc(u8, a.len + b.len) catch return a;
    @memcpy(out[0..a.len], a);
    @memcpy(out[a.len..], b);
    return out;
}

fn startsWith(haystack: []const u8, needle: []const u8) bool {
    return haystack.len >= needle.len and std.mem.eql(u8, haystack[0..needle.len], needle);
}

/// Compile a gitignore file into a matcher rooted at `dir`.
///
/// `explicit_root`, when set, filters out ancestor rules that would ignore
/// the walk root itself or any of its parents (pi-walker's
/// `load_gitignore` + `ignore_line_covers_root`).
fn loadGitignore(
    arena: std.mem.Allocator,
    dir: []const u8,
    file_path: []const u8,
    explicit_root: ?[]const u8,
    index_buf: *std.ArrayListUnmanaged(u32),
) ?*Gitignore {
    const is_file = blk: {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const pz = posixPath(file_path, &path_buf) catch break :blk false;
        var statx = std.mem.zeroes(linux.Statx);
        const rc = linux.statx(linux.AT.FDCWD, pz, linux.AT.NO_AUTOMOUNT, statx_basic, &statx);
        if (linux.errno(rc) != .SUCCESS) break :blk false;
        break :blk fileTypeFromMode(statx.mode) == .file;
    };
    if (!is_file) return null;

    const contents = readFileAlloc(arena, file_path) catch return null;

    const gi = buildGitignore(arena, dir, contents, index_buf) orelse return null;

    const root_abs = explicit_root orelse return gi;
    // Drop ancestor rules that cover the explicit walk root.
    if (gitignoreMatchedAnyParent(gi, root_abs, true, index_buf) == .ignore) {
        // Rebuild, skipping lines that ignore the root or any parent.
        const filtered = buildGitignoreFiltered(arena, dir, contents, root_abs, index_buf) orelse return null;
        return filtered;
    }
    return gi;
}

fn buildGitignore(
    arena: std.mem.Allocator,
    dir: []const u8,
    contents: []const u8,
    index_buf: *std.ArrayListUnmanaged(u32),
) ?*Gitignore {
    return buildGitignoreInner(arena, dir, contents, null, index_buf);
}

/// Rebuild a gitignore dropping lines that would ignore `root_abs` or any
/// parent (used for ancestor ignore files whose rules cover an explicit
/// walk root).
fn buildGitignoreFiltered(
    arena: std.mem.Allocator,
    dir: []const u8,
    contents: []const u8,
    root_abs: []const u8,
    index_buf: *std.ArrayListUnmanaged(u32),
) ?*Gitignore {
    // Single-line probe: compile each line and check whether it covers the
    // root; skip those lines.
    var set = glob.GlobSet.init(arena);
    var lines = std.ArrayListUnmanaged(GitignoreLine).empty;
    var it = std.mem.splitScalar(u8, contents, '\n');
    var first = true;
    while (it.next()) |raw_line| {
        const line = if (first) std.mem.trimStart(u8, raw_line, "\u{feff}") else raw_line;
        first = false;
        const parsed = gitignoreLineGlob(arena, line);
        if (parsed == .skip) continue;
        const ok = parsed.ok;
        // Does this single line ignore the root or any parent?
        var probe = glob.GlobSet.init(arena);
        probe.addWithOptions(ok.actual, .{ .allow_unclosed_class = true }) catch continue;
        index_buf.clearRetainingCapacity();
        _ = probe.matchIndices(relativeToRoot(dir, root_abs), index_buf);
        const covers = singleLineCoversRoot(&probe, dir, root_abs, index_buf);
        if (covers == .ignore) continue;
        set.addWithOptions(ok.actual, .{ .allow_unclosed_class = true }) catch continue;
        lines.append(arena, .{ .is_whitelist = ok.is_whitelist, .is_only_dir = ok.is_only_dir }) catch return null;
    }
    if (set.isEmpty()) return null;
    const gi = arena.create(Gitignore) catch return null;
    gi.* = .{
        .root = arena.dupe(u8, dir) catch return null,
        .set = set,
        .lines = lines.toOwnedSlice(arena) catch return null,
    };
    return gi;
}

/// For a single-line probe matcher: does it ignore `root_abs` or any parent?
fn singleLineCoversRoot(probe: *glob.GlobSet, dir: []const u8, root_abs: []const u8, index_buf: *std.ArrayListUnmanaged(u32)) IgnoreMatch {
    // The probe has exactly one line; matched-any-parent semantics:
    // match the root-relative path, then each ancestor.
    const rel = relativeToRoot(dir, root_abs);
    index_buf.clearRetainingCapacity();
    _ = probe.matchIndices(rel, index_buf);
    if (index_buf.items.len > 0) return .ignore;
    var current = rel;
    while (parentPath(current)) |p| {
        current = p;
        index_buf.clearRetainingCapacity();
        _ = probe.matchIndices(current, index_buf);
        if (index_buf.items.len > 0) return .ignore;
    }
    return .none;
}

fn buildGitignoreInner(
    arena: std.mem.Allocator,
    dir: []const u8,
    contents: []const u8,
    _: ?[]const u8,
    _: *std.ArrayListUnmanaged(u32),
) ?*Gitignore {
    var set = glob.GlobSet.init(arena);
    var lines = std.ArrayListUnmanaged(GitignoreLine).empty;
    var it = std.mem.splitScalar(u8, contents, '\n');
    var first = true;
    while (it.next()) |raw_line| {
        // Git strips a leading BOM on the first line only.
        const line = if (first) std.mem.trimStart(u8, raw_line, "\u{feff}") else raw_line;
        first = false;
        const parsed = gitignoreLineGlob(arena, line);
        if (parsed == .skip) continue;
        const ok = parsed.ok;
        set.addWithOptions(ok.actual, .{ .allow_unclosed_class = true }) catch continue;
        lines.append(arena, .{ .is_whitelist = ok.is_whitelist, .is_only_dir = ok.is_only_dir }) catch return null;
    }
    if (set.isEmpty()) return null;
    const gi = arena.create(Gitignore) catch return null;
    gi.* = .{
        .root = arena.dupe(u8, dir) catch return null,
        .set = set,
        .lines = lines.toOwnedSlice(arena) catch return null,
    };
    return gi;
}

/// Strip the matcher's root prefix from an absolute path.
fn relativeToRoot(root: []const u8, path: []const u8) []const u8 {
    if (std.mem.eql(u8, root, "/")) {
        return if (path.len > 1) path[1..] else "";
    }
    if (std.mem.eql(u8, path, root)) return "";
    if (std.mem.startsWith(u8, path, root) and path.len > root.len and path[root.len] == '/') {
        return path[root.len + 1 ..];
    }
    return path;
}

/// The parent of a relative path (no trailing slash), or null.
fn parentPath(rel: []const u8) ?[]const u8 {
    const idx = std.mem.lastIndexOfScalar(u8, rel, '/') orelse return null;
    return rel[0..idx];
}

/// `Gitignore::matched` — last matching line wins, dir-only lines require
/// `is_dir`, whitelists override ignores.
fn gitignoreMatched(gi: *Gitignore, abs_path: []const u8, is_dir: bool, index_buf: *std.ArrayListUnmanaged(u32)) IgnoreMatch {
    const rel = relativeToRoot(gi.root, abs_path);
    index_buf.clearRetainingCapacity();
    _ = gi.set.matchIndices(rel, index_buf);
    // Reverse iteration: the last matching line has the highest precedence.
    var i = index_buf.items.len;
    while (i > 0) {
        i -= 1;
        const line = gi.lines[index_buf.items[i]];
        if (line.is_only_dir and !is_dir) continue;
        return if (line.is_whitelist) .whitelist else .ignore;
    }
    return .none;
}

/// `Gitignore::matched_path_or_any_parents`.
fn gitignoreMatchedAnyParent(gi: *Gitignore, abs_path: []const u8, is_dir: bool, index_buf: *std.ArrayListUnmanaged(u32)) IgnoreMatch {
    const rel = relativeToRoot(gi.root, abs_path);
    var m = gitignoreMatchedRel(gi, rel, is_dir, index_buf);
    if (m != .none) return m;
    var current = rel;
    while (parentPath(current)) |p| {
        current = p;
        m = gitignoreMatchedRel(gi, current, true, index_buf);
        if (m != .none) return m;
    }
    return .none;
}

fn gitignoreMatchedRel(gi: *Gitignore, rel: []const u8, is_dir: bool, index_buf: *std.ArrayListUnmanaged(u32)) IgnoreMatch {
    index_buf.clearRetainingCapacity();
    _ = gi.set.matchIndices(rel, index_buf);
    var i = index_buf.items.len;
    while (i > 0) {
        i -= 1;
        const line = gi.lines[index_buf.items[i]];
        if (line.is_only_dir and !is_dir) continue;
        return if (line.is_whitelist) .whitelist else .ignore;
    }
    return .none;
}

fn ignoreStateNew(
    arena: std.mem.Allocator,
    parent: ?*const IgnoreState,
    ignore: ?*Gitignore,
    gitignore: ?*Gitignore,
    exclude: ?*Gitignore,
    has_git: bool,
) *IgnoreState {
    const parent_has_matchers = parent != null and parent.?.chain_has_matchers;
    const parent_has_git = parent != null and parent.?.any_git;
    const has_matchers = ignore != null or gitignore != null or exclude != null;
    const st = arena.create(IgnoreState) catch unreachable;
    st.* = .{
        .parent = parent,
        .ignore = ignore,
        .gitignore = gitignore,
        .exclude = exclude,
        .has_git = has_git,
        .chain_has_matchers = has_matchers or parent_has_matchers,
        .any_git = has_git or parent_has_git,
    };
    return st;
}

fn ignoreStateBuild(arena: std.mem.Allocator, dir: []const u8, parent: ?*const IgnoreState, index_buf: *std.ArrayListUnmanaged(u32)) *IgnoreState {
    const has_git = hasRepoMarker(dir);
    // NOTE: each path needs its own buffer — the slices point into the
    // buffers and must not alias.
    var ignore_buf: [std.fs.max_path_bytes]u8 = undefined;
    var gitignore_buf: [std.fs.max_path_bytes]u8 = undefined;
    var exclude_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ignore_file = joinToBuf(&ignore_buf, &.{ dir, ".ignore" }) catch null;
    const gitignore_file = joinToBuf(&gitignore_buf, &.{ dir, ".gitignore" }) catch null;
    const exclude_file = if (has_git) joinToBuf(&exclude_buf, &.{ dir, ".git", "info", "exclude" }) catch null else null;
    return ignoreStateNew(
        arena,
        parent,
        if (ignore_file) |f| loadGitignore(arena, dir, f, null, index_buf) else null,
        if (gitignore_file) |f| loadGitignore(arena, dir, f, null, index_buf) else null,
        if (exclude_file) |f| loadGitignore(arena, dir, f, null, index_buf) else null,
        has_git,
    );
}

fn ignoreStateBuildFromEntryNames(
    arena: std.mem.Allocator,
    dir: []const u8,
    parent: *const IgnoreState,
    names: IgnoreEntryNames,
    index_buf: *std.ArrayListUnmanaged(u32),
) *IgnoreState {
    if (!names.hasRelevant()) return @constCast(parent);
    var ignore_buf: [std.fs.max_path_bytes]u8 = undefined;
    var gitignore_buf: [std.fs.max_path_bytes]u8 = undefined;
    var exclude_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ignore_file = if (names.ignore_file) joinToBuf(&ignore_buf, &.{ dir, ".ignore" }) catch null else null;
    const gitignore_file = if (names.gitignore_file) joinToBuf(&gitignore_buf, &.{ dir, ".gitignore" }) catch null else null;
    const exclude_file = if (names.git_dir) joinToBuf(&exclude_buf, &.{ dir, ".git", "info", "exclude" }) catch null else null;
    return ignoreStateNew(
        arena,
        parent,
        if (ignore_file) |f| loadGitignore(arena, dir, f, null, index_buf) else null,
        if (gitignore_file) |f| loadGitignore(arena, dir, f, null, index_buf) else null,
        if (exclude_file) |f| loadGitignore(arena, dir, f, null, index_buf) else null,
        names.repo_marker,
    );
}

/// Build ancestor ignore states up to (and including) the nearest repo
/// marker, filtering rules that would cover `root`.
fn ignoreStateBuildParents(arena: std.mem.Allocator, root: []const u8, index_buf: *std.ArrayListUnmanaged(u32)) ?*IgnoreState {
    // Walk up from root's parent, remembering the index of the first repo
    // marker encountered (the nearest one).
    var ancestors = std.ArrayListUnmanaged([]const u8).empty;
    defer ancestors.deinit(arena);
    var current = parentPath(root);
    var repo_start: ?usize = null;
    while (current) |path| {
        const idx = ancestors.items.len;
        ancestors.append(arena, path) catch return null;
        if (repo_start == null and hasRepoMarker(path)) {
            repo_start = idx;
        }
        current = parentPath(path);
    }
    const repo_start_idx = repo_start orelse return null;
    var parent: ?*IgnoreState = null;
    var i = repo_start_idx + 1;
    while (i > 0) {
        i -= 1;
        parent = ignoreStateBuildParent(arena, ancestors.items[i], parent, root, index_buf);
    }
    return parent;
}

fn ignoreStateBuildParent(
    arena: std.mem.Allocator,
    dir: []const u8,
    parent: ?*IgnoreState,
    explicit_root: []const u8,
    index_buf: *std.ArrayListUnmanaged(u32),
) *IgnoreState {
    const has_git = hasRepoMarker(dir);
    var ignore_buf: [std.fs.max_path_bytes]u8 = undefined;
    var gitignore_buf: [std.fs.max_path_bytes]u8 = undefined;
    var exclude_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ignore_file = joinToBuf(&ignore_buf, &.{ dir, ".ignore" }) catch null;
    const gitignore_file = joinToBuf(&gitignore_buf, &.{ dir, ".gitignore" }) catch null;
    const exclude_file = if (has_git) joinToBuf(&exclude_buf, &.{ dir, ".git", "info", "exclude" }) catch null else null;
    return ignoreStateNew(
        arena,
        parent,
        if (ignore_file) |f| loadGitignore(arena, dir, f, explicit_root, index_buf) else null,
        if (gitignore_file) |f| loadGitignore(arena, dir, f, explicit_root, index_buf) else null,
        if (exclude_file) |f| loadGitignore(arena, dir, f, explicit_root, index_buf) else null,
        has_git,
    );
}

fn fastIgnoreNew(arena: std.mem.Allocator, use_gitignore: bool, index_buf: *std.ArrayListUnmanaged(u32)) FastIgnore {
    var global: ?*Gitignore = null;
    if (use_gitignore) {
        if (globalGitignorePath()) |path| {
            defer std.heap.page_allocator.free(path);
            const gi = loadGitignore(arena, std.fs.path.dirname(path) orelse "/", path, null, index_buf);
            if (gi != null and !gi.?.set.isEmpty()) global = gi;
        }
    }
    return .{ .global = global, .use_gitignore = use_gitignore };
}

/// Locate git's global ignore file: the XDG default
/// (`$XDG_CONFIG_HOME/git/ignore` or `~/.config/git/ignore`) when present.
/// Returns an owned path.
fn globalGitignorePath() ?[]u8 {
    const alloc = std.heap.page_allocator;
    if (getEnvVarValue(alloc, "XDG_CONFIG_HOME")) |xdg| {
        defer alloc.free(xdg);
        const candidate = std.fmt.allocPrint(alloc, "{s}/git/ignore", .{xdg}) catch return null;
        defer alloc.free(candidate);
        if (isExistingPath(candidate)) return alloc.dupe(u8, candidate) catch null;
    }
    if (getEnvVarValue(alloc, "HOME")) |home| {
        defer alloc.free(home);
        const candidate = std.fmt.allocPrint(alloc, "{s}/.config/git/ignore", .{home}) catch return null;
        defer alloc.free(candidate);
        if (isExistingPath(candidate)) return alloc.dupe(u8, candidate) catch null;
    }
    return null;
}

/// Port of pi-walker's `FastIgnore::is_ignored` chain walk with per-type
/// precedence: `.ignore` > `.gitignore` > `.git/info/exclude` > global.
fn fastIgnoreIsIgnored(
    fi: *const FastIgnore,
    state: *const IgnoreState,
    abs_path: []const u8,
    is_dir: bool,
    index_buf: *std.ArrayListUnmanaged(u32),
) bool {
    if (!fi.use_gitignore) return false;
    const any_git = state.any_git;
    const global_applies = any_git and fi.global != null;
    if (!state.chain_has_matchers and !global_applies) return false;

    var saw_git = false;
    var ignore_match: IgnoreMatch = .none;
    var gitignore_match: IgnoreMatch = .none;
    var exclude_match: IgnoreMatch = .none;

    var current: ?*const IgnoreState = state;
    while (current) |frame| {
        if (ignore_match == .none and frame.ignore != null) {
            ignore_match = gitignoreMatched(frame.ignore.?, abs_path, is_dir, index_buf);
        }
        if (gitignore_match == .none and frame.gitignore != null) {
            gitignore_match = gitignoreMatched(frame.gitignore.?, abs_path, is_dir, index_buf);
        }
        if (any_git and !saw_git and exclude_match == .none and frame.exclude != null) {
            exclude_match = gitignoreMatched(frame.exclude.?, abs_path, is_dir, index_buf);
        }
        saw_git = saw_git or frame.has_git;
        current = frame.parent;
    }
    switch (ignore_match) {
        .ignore => return true,
        .whitelist => return false,
        .none => {},
    }
    switch (gitignore_match) {
        .ignore => return true,
        .whitelist => return false,
        .none => {},
    }
    switch (exclude_match) {
        .ignore => return true,
        .whitelist => return false,
        .none => {},
    }
    if (any_git) {
        if (fi.global) |g| {
            switch (gitignoreMatched(g, abs_path, is_dir, index_buf)) {
                .ignore => return true,
                .whitelist => return false,
                .none => {},
            }
        }
    }
    return false;
}

// ---------------------------------------------------------------------------
// WalkFilter (high-level entry filter)
// ---------------------------------------------------------------------------

pub const WalkFilter = struct {
    pub const Kind = enum { all, files, dirs };

    kind: Kind = .all,
    max_file_size: ?u64 = null,
    skip_node_modules_unless_seen: bool = false,
    mentions_node_modules: bool = false,
    glob_set: ?glob.GlobSet = null,

    /// A filter that accepts files and directories.
    pub fn all() WalkFilter {
        return .{};
    }

    /// A filter that emits only regular files.
    pub fn filesOnly() WalkFilter {
        return .{ .kind = .files };
    }

    /// A filter that emits only directories.
    pub fn dirsOnly() WalkFilter {
        return .{ .kind = .dirs };
    }

    /// Limit emitted regular files to `max_file_size` bytes.
    pub fn maxFileSize(self: WalkFilter, max_file_size: u64) WalkFilter {
        var f = self;
        f.max_file_size = max_file_size;
        return f;
    }

    /// Skip `node_modules` entries unless the caller's query mentioned them.
    pub fn nodeModulesUnlessMentioned(self: WalkFilter, mentions_node_modules: bool) WalkFilter {
        var f = self;
        f.skip_node_modules_unless_seen = true;
        f.mentions_node_modules = mentions_node_modules;
        return f;
    }

    /// Accept only entries whose normalized relative path matches `glob`
    /// (takes ownership of the compiled set).
    pub fn globFilter(self: WalkFilter, gs: glob.GlobSet) WalkFilter {
        var f = self;
        f.glob_set = gs;
        return f;
    }

    pub fn deinit(self: *WalkFilter, _: std.mem.Allocator) void {
        if (self.glob_set) |*gs| gs.deinit();
        self.* = undefined;
    }

    fn acceptsCollected(self: *const WalkFilter, entry: *const CollectedEntry) bool {
        if (self.skip_node_modules_unless_seen and !self.mentions_node_modules) {
            if (containsComponentStr(entry.path, "node_modules")) return false;
        }
        if (self.max_file_size) |max| {
            if (entry.file_type == .file and entry.size != null and entry.size.? > @as(f64, @floatFromInt(max))) {
                return false;
            }
        }
        const accepts_kind = switch (self.kind) {
            .all => true,
            .files => entry.file_type == .file,
            .dirs => entry.file_type == .dir,
        };
        if (!accepts_kind) return false;
        if (self.glob_set) |*gs| return gs.isMatch(entry.path);
        return true;
    }

    fn streamDecision(self: *const WalkFilter, meta: *const EntryMeta) WalkDecision {
        if (self.skip_node_modules_unless_seen and !self.mentions_node_modules) {
            if (containsComponentStr(meta.relative_path, "node_modules")) {
                return if (meta.file_type == .dir) .skip_descend else .skip;
            }
        }
        if (self.max_file_size) |max| {
            if (meta.file_type == .file and meta.size != null and meta.size.? > @as(f64, @floatFromInt(max))) {
                return .skip;
            }
        }
        const accepts_kind = switch (self.kind) {
            .all => true,
            .files => meta.file_type == .file,
            .dirs => meta.file_type == .dir,
        };
        if (!accepts_kind) return .skip;
        if (self.glob_set) |*gs| {
            if (gs.isMatch(meta.relative_path)) return .include;
            return .skip;
        }
        return .include;
    }
};

fn containsComponentStr(path: []const u8, target: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |component| {
        if (std.mem.eql(u8, component, target)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Entry / visitor types for the low-level engine
// ---------------------------------------------------------------------------

/// Borrowed metadata view for streaming consumers.
pub const EntryMeta = struct {
    /// Traversal root (absolute).
    root: []const u8,
    /// Absolute filesystem path.
    absolute_path: []const u8,
    /// Relative path from the root, using `/` separators.
    relative_path: []const u8,
    /// Filesystem entry kind.
    file_type: FileType,
    /// Modification time in milliseconds since the Unix epoch, when requested.
    mtime: ?f64,
    /// File size in bytes for regular files, when requested.
    size: ?f64,
    /// Depth below the traversal root. Root depth is 0.
    depth: usize,
};

/// Borrowed entry passed to low-level visitors.
pub const Entry = struct {
    /// Absolute filesystem path.
    path: []const u8,
    /// Relative path from the root, using `/` separators.
    relative: []const u8,
    /// Basename as returned by the platform directory API.
    name: []const u8,
    /// Filesystem entry kind.
    file_type: FileType,
    /// Modification time in milliseconds since the Unix epoch, when requested.
    mtime: ?f64,
    /// File size in bytes for regular files, when requested.
    size: ?f64,
    /// Depth below the traversal root. Direct children have depth 1.
    depth: usize,
};

/// Directory-open error delivered to visitors when configured by
/// `DirectoryErrorMode.visit`.
pub const DirectoryError = struct {
    /// Directory path that could not be read (borrowed).
    path: []const u8,
    /// Human-readable failure detail (borrowed, static or scratch).
    message: []const u8,
};

/// Pre-descend decision made before a directory's children are traversed.
pub const PreDescendDecision = struct {
    /// Whether this entry should be emitted in the requested visit order.
    emit: bool = true,
    /// Whether this directory's descendants should be traversed.
    descend: bool = true,
    /// Whether traversal should stop immediately.
    stop: bool = false,
};

fn defaultVisit(_: ?*anyopaque, _: *const Entry) anyerror!WalkControl {
    return .@"continue";
}

fn defaultDirError(_: ?*anyopaque, _: *const DirectoryError) anyerror!WalkControl {
    return .@"continue";
}

fn defaultPreDescend(_: ?*anyopaque, _: *const EntryMeta) anyerror!PreDescendDecision {
    return .{};
}

/// Low-level visitor hook (port of `pi_walker::EntryVisitor`).
pub const Visitor = struct {
    ctx: ?*anyopaque = null,
    visit: *const fn (ctx: ?*anyopaque, entry: *const Entry) anyerror!WalkControl = defaultVisit,
    visitDirectoryError: *const fn (ctx: ?*anyopaque, err: *const DirectoryError) anyerror!WalkControl = defaultDirError,
    decidePreDescend: *const fn (ctx: ?*anyopaque, meta: *const EntryMeta) anyerror!PreDescendDecision = defaultPreDescend,
};

const ListedEntry = struct {
    /// Owned name bytes (freed with the listing).
    name: []u8,
    file_type: FileType,
    mtime: ?f64,
    size: ?f64,
};

const WalkContext = struct {
    alloc: std.mem.Allocator,
    arena: std.mem.Allocator,
    options: WalkOptions,
    root_path: []const u8,
    root_device: ?DirIdentity,
    matcher: FastIgnore,
    symlink_ancestors: std.ArrayListUnmanaged(DirIdentity) = .empty,
    absolute_path: std.ArrayListUnmanaged(u8) = .empty,
    relative_path: std.ArrayListUnmanaged(u8) = .empty,
    visited: usize = 0,
    heartbeat: Heartbeat,
    index_buf: std.ArrayListUnmanaged(u32) = .empty,
    err_info: ?*WalkErrInfo,
    scratch_buf: [256]u8 = undefined,

    fn pushEntryPath(self: *WalkContext, name: []const u8) [2]usize {
        const abs_len = self.absolute_path.items.len;
        const rel_len = self.relative_path.items.len;
        if (self.absolute_path.items.len > 0 and self.absolute_path.items[self.absolute_path.items.len - 1] != '/') {
            self.absolute_path.append(self.alloc, '/') catch {};
        }
        self.absolute_path.appendSlice(self.alloc, name) catch {};
        if (self.relative_path.items.len > 0) {
            self.relative_path.append(self.alloc, '/') catch {};
        }
        self.relative_path.appendSlice(self.alloc, name) catch {};
        return .{ abs_len, rel_len };
    }

    fn popEntryPath(self: *WalkContext, lens: [2]usize) void {
        self.absolute_path.shrinkRetainingCapacity(lens[0]);
        self.relative_path.shrinkRetainingCapacity(lens[1]);
    }
};

/// Low-level streaming traversal. `visitor` receives every entry that passes
/// the `options` traversal contract; decisions control descent and stop.
///
/// `arena` is a scratch allocator for the walk's gitignore machinery
/// (ignore states, matchers, file contents); it may be an arena whose
/// lifetime covers the call.
pub fn walkEntries(
    alloc: std.mem.Allocator,
    arena: std.mem.Allocator,
    root: []const u8,
    options: WalkOptions,
    visitor: *Visitor,
    heartbeat: Heartbeat,
    err_info: ?*WalkErrInfo,
) WalkError!WalkStatus {
    if (options.min_depth > options.max_depth) return .complete;

    var ctx = WalkContext{
        .alloc = alloc,
        .arena = arena,
        .options = options,
        .root_path = root,
        .root_device = rootDeviceForOptions(root, options),
        .matcher = undefined,
        .heartbeat = heartbeat,
        .err_info = err_info,
    };
    ctx.matcher = fastIgnoreNew(arena, options.use_gitignore, &ctx.index_buf);
    ctx.absolute_path.appendSlice(alloc, root) catch return error.walk_invalid_data;
    defer {
        ctx.absolute_path.deinit(alloc);
        ctx.relative_path.deinit(alloc);
        ctx.symlink_ancestors.deinit(arena);
        ctx.index_buf.deinit(std.heap.page_allocator);
    }

    const root_ignore = ignoreStateBuild(arena, root, ignoreStateBuildParents(arena, root, &ctx.index_buf), &ctx.index_buf);
    return walkRoot(&ctx, root, root_ignore, visitor);
}

fn rootDeviceForOptions(root: []const u8, options: WalkOptions) ?DirIdentity {
    if (!options.same_file_system) return null;
    return dirIdentity(root);
}

// ---------------------------------------------------------------------------
// Walk engine (port of pi-walker's WalkContext traversal)
// ---------------------------------------------------------------------------

const HEARTBEAT_INTERVAL: usize = 128;

const RootEntry = struct {
    file_type: FileType,
    mtime: ?f64,
    size: ?f64,
};

/// stat the traversal root; follows the root symlink when the policy does.
fn rootEntry(
    path: []const u8,
    detail: WalkDetail,
    follow_links: FollowLinks,
    err_info: ?*WalkErrInfo,
    alloc: std.mem.Allocator,
) WalkError!?RootEntry {
    const follow = follow_links == .roots or follow_links == .always;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPath(path, &path_buf) catch {
        recordInvalidData(alloc, err_info, path, "path too long");
        return error.walk_invalid_data;
    };
    var flags: u32 = linux.AT.NO_AUTOMOUNT;
    if (!follow) flags |= linux.AT.SYMLINK_NOFOLLOW;
    var statx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(linux.AT.FDCWD, pz, flags, if (detail == .full) statx_basic else statx_type, &statx);
    const err = linux.errno(rc);
    if (err != .SUCCESS) {
        var msg_buf: [128]u8 = undefined;
        const msg = ioErrorMessage(errnoToInternal(rc), &msg_buf);
        recordInvalidData(alloc, err_info, path, msg);
        return error.walk_invalid_data;
    }
    const file_type = fileTypeFromMode(statx.mode) orelse return null;
    const size = if (detail == .full and file_type == .file and statx.mask.SIZE)
        @as(f64, @floatFromInt(statx.size))
    else
        null;
    const mtime = if (detail == .full and statx.mask.MTIME)
        mtimeMillis(statx.mtime.sec, statx.mtime.nsec)
    else
        null;
    return .{ .file_type = file_type, .mtime = mtime, .size = size };
}

fn walkErrorFromDirOpen(
    alloc: std.mem.Allocator,
    err_info: ?*WalkErrInfo,
    dir: []const u8,
    err: InternalError,
) WalkError {
    var msg_buf: [128]u8 = undefined;
    const msg = ioErrorMessage(err, &msg_buf);
    recordInvalidData(alloc, err_info, dir, msg);
    return error.walk_invalid_data;
}

fn entryMetaFromEntry(root: []const u8, entry: *const Entry) EntryMeta {
    return .{
        .root = root,
        .absolute_path = entry.path,
        .relative_path = entry.relative,
        .file_type = entry.file_type,
        .mtime = entry.mtime,
        .size = entry.size,
        .depth = entry.depth,
    };
}

fn walkErrorFromVisit(e: anyerror, ctx: *WalkContext) WalkError {
    recordInterrupted(ctx.err_info, e);
    return error.walk_interrupted;
}

fn walkRoot(
    self: *WalkContext,
    root: []const u8,
    root_ignore: *const IgnoreState,
    visitor: *Visitor,
) WalkError!WalkStatus {
    const root_e = try rootEntry(root, self.options.detail, self.options.follow_links, self.err_info, self.alloc);
    const root_entry = root_e orelse return .complete;

    // Seed the ancestor stack only when descendant symlink traversal can
    // loop.
    if (self.options.follow_links == .always) {
        if (dirIdentity(root)) |id| {
            self.symlink_ancestors.append(self.arena, id) catch return error.walk_invalid_data;
        }
    }

    const meta = EntryMeta{
        .root = root,
        .absolute_path = root,
        .relative_path = "",
        .file_type = root_entry.file_type,
        .mtime = root_entry.mtime,
        .size = root_entry.size,
        .depth = 0,
    };
    const decision = visitor.decidePreDescend(visitor.ctx, &meta) catch |e| return walkErrorFromVisit(e, self);
    if (decision.stop) return .stopped;

    const emit_root = self.options.emit_root and self.options.min_depth == 0 and decision.emit;
    const name = std.fs.path.basename(root);
    var root_entry_view = Entry{
        .path = root,
        .relative = "",
        .name = name,
        .file_type = root_entry.file_type,
        .mtime = root_entry.mtime,
        .size = root_entry.size,
        .depth = 0,
    };

    if (!self.options.contents_first and emit_root) {
        const control = visitor.visit(visitor.ctx, &root_entry_view) catch |e| return walkErrorFromVisit(e, self);
        switch (control) {
            .quit => return .stopped,
            .skip_descend => return .complete,
            .@"continue" => {},
        }
    }

    var stopped = false;
    if (root_entry.file_type == .dir and self.options.max_depth > 0 and decision.descend) {
        stopped = try walkDir(self, 0, root_ignore, false, visitor);
    }
    if (stopped) return .stopped;

    if (self.options.contents_first and emit_root) {
        const control = visitor.visit(visitor.ctx, &root_entry_view) catch |e| return walkErrorFromVisit(e, self);
        switch (control) {
            .quit => return .stopped,
            .skip_descend, .@"continue" => {},
        }
    }
    return .complete;
}

fn walkDir(
    self: *WalkContext,
    depth: usize,
    ignore_state: *const IgnoreState,
    derive_ignore_from_entries: bool,
    visitor: *Visitor,
) WalkError!bool {
    if (self.options.follow_links == .always) {
        if (dirIdentity(self.absolute_path.items)) |id| {
            self.symlink_ancestors.append(self.arena, id) catch return error.walk_invalid_data;
            defer _ = self.symlink_ancestors.pop();
            return walkDirInner(self, depth, ignore_state, derive_ignore_from_entries, visitor);
        }
    }
    return walkDirInner(self, depth, ignore_state, derive_ignore_from_entries, visitor);
}

fn walkDirInner(
    self: *WalkContext,
    depth: usize,
    ignore_state: *const IgnoreState,
    _: bool,
    visitor: *Visitor,
) WalkError!bool {
    const dir_fd = openDir(self.absolute_path.items) catch |err| {
        const dir = self.absolute_path.items;
        if (self.options.directory_errors == .skip_skippable and isSkippableDirError(err)) {
            return false;
        }
        if (self.options.directory_errors == .visit) {
            var msg_buf: [128]u8 = undefined;
            const msg = ioErrorMessage(err, &msg_buf);
            const derr = DirectoryError{ .path = dir, .message = msg };
            const control = visitor.visitDirectoryError(visitor.ctx, &derr) catch |e| return walkErrorFromVisit(e, self);
            switch (control) {
                .quit => return true,
                .skip_descend, .@"continue" => return false,
            }
        }
        return walkErrorFromDirOpen(self.alloc, self.err_info, dir, err);
    };
    defer _ = linux.close(dir_fd);

    var listing = std.ArrayListUnmanaged(ListedEntry).empty;
    defer {
        for (listing.items) |*le| self.alloc.free(le.name);
        listing.deinit(self.alloc);
    }
    var ignore_names = IgnoreEntryNames{};
    readDirectoryEntries(self, dir_fd, &listing, &ignore_names) catch |err| {
        if (self.options.directory_errors == .skip_skippable and isSkippableDirError(err)) {
            return false;
        }
        if (self.options.directory_errors == .visit) {
            var msg_buf: [128]u8 = undefined;
            const msg = ioErrorMessage(err, &msg_buf);
            const derr = DirectoryError{ .path = self.absolute_path.items, .message = msg };
            const control = visitor.visitDirectoryError(visitor.ctx, &derr) catch |e| return walkErrorFromVisit(e, self);
            switch (control) {
                .quit => return true,
                .skip_descend, .@"continue" => return false,
            }
        }
        return walkErrorFromDirOpen(self.alloc, self.err_info, self.absolute_path.items, err);
    };

    if (self.options.order == .path) {
        std.mem.sort(ListedEntry, listing.items, {}, struct {
            fn lessThan(_: void, a: ListedEntry, b: ListedEntry) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lessThan);
    }

    const dir_ignore = ignoreStateBuildFromEntryNames(self.arena, self.absolute_path.items, ignore_state, ignore_names, &self.index_buf);

    for (listing.items) |*listed| {
        if (self.visited == 0 or self.visited >= HEARTBEAT_INTERVAL) {
            self.visited = 0;
            self.heartbeat.call() catch |e| return walkErrorFromVisit(e, self);
        }
        self.visited += 1;

        const name = listed.name;
        // "." and ".." never appear from getdents64, but guard anyway.
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        if (!self.options.include_hidden and isHiddenName(name)) continue;
        if ((self.options.skip_git and std.mem.eql(u8, name, ".git")) or
            (self.options.skip_node_modules and std.mem.eql(u8, name, "node_modules")))
        {
            continue;
        }
        const next_depth = depth + 1;
        if (next_depth > self.options.max_depth) continue;

        const lens = self.pushEntryPath(name);
        const stopped = try walkCurrentEntry(self, name, listed.file_type, listed.mtime, listed.size, next_depth, dir_ignore, visitor);
        self.popEntryPath(lens);
        if (stopped) return true;
    }
    return false;
}

/// Read a directory's entries via getdents64 (Linux fast path), filling
/// `listing` and recording ignore-file presence.
fn readDirectoryEntries(
    self: *WalkContext,
    dir_fd: i32,
    listing: *std.ArrayListUnmanaged(ListedEntry),
    ignore_names: *IgnoreEntryNames,
) InternalError!void {
    var buf: [BUFFER_SIZE]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(dir_fd, &buf, buf.len);
        const err = linux.errno(n);
        if (err != .SUCCESS) {
            if (err == .INTR) continue;
            return errnoToInternal(n);
        }
        if (n == 0) break;
        const read_len: usize = n;
        var offset: usize = 0;
        while (offset < read_len) {
            if (offset + LINUX_DIRENT64_NAME_OFFSET > read_len) return error.InvalidData;
            const reclen = readU16(buf[offset + 16 .. read_len]) catch return error.InvalidData;
            if (reclen < LINUX_DIRENT64_NAME_OFFSET or offset + reclen > read_len) return error.InvalidData;
            const d_type = buf[offset + 18];
            const name_bytes = trimNul(buf[offset + LINUX_DIRENT64_NAME_OFFSET .. offset + reclen]);
            offset += reclen;
            if (name_bytes.len == 0) continue;

            const dtype_file_type = fileTypeFromDtype(d_type);
            var stat: ?EntryStat = null;
            if (self.options.detail == .full or dtype_file_type == null) {
                const s = statxEntry(dir_fd, name_bytes, false, self.options.detail == .full) catch |err2| {
                    if (isSkippableEntryError(err2)) continue;
                    return err2;
                };
                if (s == null) continue;
                stat = s;
            }
            const file_type = if (stat) |s| s.file_type else dtype_file_type;
            const ft = file_type orelse continue;
            ignore_names.record(name_bytes, ft);
            const name = self.alloc.dupe(u8, name_bytes) catch return error.SystemResources;
            listing.append(self.alloc, .{
                .name = name,
                .file_type = ft,
                .mtime = if (stat) |s| s.mtime else null,
                .size = if (stat) |s| s.size else null,
            }) catch {
                self.alloc.free(name);
                return error.SystemResources;
            };
        }
    }
}

fn walkCurrentEntry(
    self: *WalkContext,
    name: []const u8,
    entry_file_type: FileType,
    entry_mtime: ?f64,
    entry_size: ?f64,
    next_depth: usize,
    dir_ignore: *const IgnoreState,
    visitor: *Visitor,
) WalkError!bool {
    var file_type = entry_file_type;
    var mtime = entry_mtime;
    var size = entry_size;
    var is_dir = entry_file_type == .dir;
    var descend = is_dir;
    var followed_symlink_dir = false;
    var followed_stat: ?EntryStat = null;

    if (entry_file_type == .symlink and self.options.follow_links == .always) {
        const s = statxEntry(linux.AT.FDCWD, self.absolute_path.items, true, self.options.detail == .full) catch |err| {
            if (self.options.directory_errors == .skip_skippable and isSkippableDirError(err)) return false;
            if (self.options.directory_errors == .visit) {
                var msg_buf: [128]u8 = undefined;
                const msg = ioErrorMessage(err, &msg_buf);
                const derr = DirectoryError{ .path = self.absolute_path.items, .message = msg };
                const control = visitor.visitDirectoryError(visitor.ctx, &derr) catch |e| return walkErrorFromVisit(e, self);
                switch (control) {
                    .quit => return true,
                    .skip_descend, .@"continue" => return false,
                }
            }
            return walkErrorFromDirOpen(self.alloc, self.err_info, self.absolute_path.items, err);
        };
        if (s) |st| {
            const target_type = st.file_type orelse return false;
            file_type = target_type;
            if (target_type == .dir) {
                is_dir = true;
                descend = true;
                followed_symlink_dir = true;
            } else {
                is_dir = false;
                descend = false;
            }
            if (self.options.detail == .full) {
                size = st.size;
                mtime = st.mtime;
            }
            followed_stat = st;
        }
    }

    // Gitignore check (before symlink descent so ignored dirs are
    // pruned).
    if (fastIgnoreIsIgnored(&self.matcher, dir_ignore, self.absolute_path.items, is_dir, &self.index_buf)) {
        return false;
    }

    if (!isEffectivePathOnRootFileSystem(self, followed_stat)) {
        return false;
    }

    if (followed_symlink_dir and descend) {
        if (dirIdentity(self.absolute_path.items)) |target_id| {
            if (containsIdentity(&self.symlink_ancestors, target_id)) {
                // Filesystem loop: report as a directory error (or skip).
                const loop_err = error.InvalidData;
                if (self.options.directory_errors == .visit) {
                    var msg_buf: [128]u8 = undefined;
                    const msg = ioErrorMessage(loop_err, &msg_buf);
                    const derr = DirectoryError{ .path = self.absolute_path.items, .message = msg };
                    const control = visitor.visitDirectoryError(visitor.ctx, &derr) catch |e| return walkErrorFromVisit(e, self);
                    switch (control) {
                        .quit => return true,
                        .skip_descend, .@"continue" => return false,
                    }
                }
                return false;
            }
        }
    }

    var entry_view = Entry{
        .path = self.absolute_path.items,
        .relative = self.relative_path.items,
        .name = name,
        .file_type = file_type,
        .mtime = mtime,
        .size = size,
        .depth = next_depth,
    };
    const meta = entryMetaFromEntry(self.root_path, &entry_view);
    const decision = visitor.decidePreDescend(visitor.ctx, &meta) catch |e| return walkErrorFromVisit(e, self);
    if (decision.stop) return true;

    if (!self.options.contents_first and decision.emit and next_depth >= self.options.min_depth) {
        const control = visitor.visit(visitor.ctx, &entry_view) catch |e| return walkErrorFromVisit(e, self);
        switch (control) {
            .quit => return true,
            .skip_descend => return false,
            .@"continue" => {},
        }
    }

    const child_stopped = if (descend and next_depth < self.options.max_depth and decision.descend)
        try walkDir(self, next_depth, dir_ignore, true, visitor)
    else
        false;
    if (child_stopped) return true;

    if (self.options.contents_first and decision.emit and next_depth >= self.options.min_depth) {
        const control = visitor.visit(visitor.ctx, &entry_view) catch |e| return walkErrorFromVisit(e, self);
        switch (control) {
            .quit => return true,
            .skip_descend, .@"continue" => {},
        }
    }
    return false;
}

fn isEffectivePathOnRootFileSystem(self: *const WalkContext, followed_stat: ?EntryStat) bool {
    const root_device = self.root_device orelse return true;
    _ = followed_stat;
    var statx = std.mem.zeroes(linux.Statx);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPath(self.absolute_path.items, &path_buf) catch return false;
    var flags: u32 = linux.AT.NO_AUTOMOUNT;
    if (self.options.follow_links == .never) flags |= linux.AT.SYMLINK_NOFOLLOW;
    const rc = linux.statx(linux.AT.FDCWD, pz, flags, statx_type, &statx);
    if (linux.errno(rc) != .SUCCESS) return false;
    return statx.dev_major == root_device.dev_major and statx.dev_minor == root_device.dev_minor;
}

fn containsIdentity(stack: *const std.ArrayListUnmanaged(DirIdentity), id: DirIdentity) bool {
    for (stack.items) |s| {
        if (s.dev_major == id.dev_major and s.dev_minor == id.dev_minor and s.ino == id.ino) return true;
    }
    return false;
}

fn readU16(bytes: []const u8) error{Truncated}!u16 {
    if (bytes.len < 2) return error.Truncated;
    return std.mem.readInt(u16, bytes[0..2], .native);
}

fn trimNul(bytes: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len;
    return bytes[0..end];
}

fn isHiddenName(name: []const u8) bool {
    return name.len > 0 and name[0] == '.';
}

// ---------------------------------------------------------------------------
// Collect visitors (port of pi-walker's CollectVisitor / RequestVisitor /
// SerialCandidateVisitor)
// ---------------------------------------------------------------------------

const CollectVisitor = struct {
    ctx: Visitor,
    entries: std.ArrayListUnmanaged(CollectedEntry) = .empty,
    alloc: std.mem.Allocator,

    fn init(alloc: std.mem.Allocator) CollectVisitor {
        var v = CollectVisitor{ .ctx = .{}, .entries = .empty, .alloc = alloc };
        v.ctx.visit = visitCollect;
        v.ctx.ctx = @ptrCast(&v);
        return v;
    }

    fn visitCollect(ctx: ?*anyopaque, entry: *const Entry) anyerror!WalkControl {
        const self: *CollectVisitor = @ptrCast(@alignCast(ctx.?));
        const path = try self.alloc.dupe(u8, entry.relative);
        self.entries.append(self.alloc, .{
            .path = path,
            .file_type = entry.file_type,
            .mtime = entry.mtime,
            .size = entry.size,
        }) catch {
            self.alloc.free(path);
            return error.OutOfMemory;
        };
        return .@"continue";
    }
};

/// Collect entries with the low-level engine, returning the owned buffer
/// (an ArrayList buffer with capacity >= len; convert with `toOwnedSlice` or
/// free via `deinit`).
fn collectEntriesNative(
    alloc: std.mem.Allocator,
    arena: std.mem.Allocator,
    root: []const u8,
    options: WalkOptions,
    heartbeat: Heartbeat,
    err_info: ?*WalkErrInfo,
) WalkError!std.ArrayListUnmanaged(CollectedEntry) {
    var visitor = CollectVisitor{ .ctx = .{}, .entries = .empty, .alloc = alloc };
    visitor.ctx.visit = CollectVisitor.visitCollect;
    visitor.ctx.ctx = @ptrCast(&visitor);
    const status = try walkEntries(alloc, arena, root, options, &visitor.ctx, heartbeat, err_info);
    _ = status;
    const list = visitor.entries;
    visitor.entries = .empty;
    if (options.contents_first) {
        sortCollectedDepthFirst(list.items);
    } else {
        std.mem.sort(CollectedEntry, list.items, {}, struct {
            fn lessThan(_: void, a: CollectedEntry, b: CollectedEntry) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.lessThan);
    }
    return list;
}

// ---------------------------------------------------------------------------
// WalkRequest
// ---------------------------------------------------------------------------

/// High-level traversal request that owns a root and wraps `WalkOptions`
/// (port of `pi_walker::WalkRequest`).
pub const WalkRequest = struct {
    alloc: std.mem.Allocator,
    /// Owned copy of the traversal root.
    root: []u8,
    options: WalkOptions,
    cache_policy: CachePolicy,
    filter: WalkFilter,
    limit: ?usize,
    empty_recheck: EmptyRecheck,
    visit_order: VisitOrder,
    size_hint_policy: SizeHintPolicy,

    /// Create a request rooted at `root` with default options. The root is
    /// copied; call `deinit` on the final request to release it.
    pub fn init(alloc: std.mem.Allocator, root: []const u8) !WalkRequest {
        return .{
            .alloc = alloc,
            .root = try alloc.dupe(u8, root),
            .options = .{},
            .cache_policy = .disabled,
            .filter = WalkFilter.all(),
            .limit = null,
            .empty_recheck = .configured,
            .visit_order = .pre_order,
            .size_hint_policy = .from_detail,
        };
    }

    /// Release the owned root and filter. Only call on the final request
    /// (builder copies share the root slice and must not be deinit'ed).
    pub fn deinit(self: *WalkRequest) void {
        self.alloc.free(self.root);
        self.filter.deinit(self.alloc);
        self.* = undefined;
    }

    // -- builder methods (value semantics; return a new request) -----------

    pub fn hidden(self: WalkRequest, include_hidden: bool) WalkRequest {
        var r = self;
        r.options.include_hidden = include_hidden;
        return r;
    }

    pub fn gitignore(self: WalkRequest, use_gitignore: bool) WalkRequest {
        var r = self;
        r.options.use_gitignore = use_gitignore;
        return r;
    }

    pub fn skipGit(self: WalkRequest, skip_git: bool) WalkRequest {
        var r = self;
        r.options.skip_git = skip_git;
        return r;
    }

    pub fn skipNodeModules(self: WalkRequest, skip_node_modules: bool) WalkRequest {
        var r = self;
        r.options.skip_node_modules = skip_node_modules;
        return r;
    }

    pub fn followLinks(self: WalkRequest, follow_links: FollowLinks) WalkRequest {
        var r = self;
        r.options.follow_links = follow_links;
        return r;
    }

    pub fn detail(self: WalkRequest, detail_value: WalkDetail) WalkRequest {
        var r = self;
        r.options.detail = detail_value;
        return r;
    }

    pub fn order(self: WalkRequest, order_value: WalkOrder) WalkRequest {
        var r = self;
        r.options.order = order_value;
        return r;
    }

    pub fn emitRoot(self: WalkRequest, emit_root: bool) WalkRequest {
        var r = self;
        r.options.emit_root = emit_root;
        return r;
    }

    pub fn depth(self: WalkRequest, min_depth: usize, max_depth: usize) WalkRequest {
        var r = self;
        r.options.min_depth = min_depth;
        r.options.max_depth = max_depth;
        return r;
    }

    pub fn directoryErrors(self: WalkRequest, directory_errors: DirectoryErrorMode) WalkRequest {
        var r = self;
        r.options.directory_errors = directory_errors;
        return r;
    }

    pub fn sameFileSystem(self: WalkRequest, same_file_system: bool) WalkRequest {
        var r = self;
        r.options.same_file_system = same_file_system;
        return r;
    }

    pub fn cache(self: WalkRequest, cache_value: bool) WalkRequest {
        var r = self;
        r.cache_policy = if (cache_value) .enabled else .disabled;
        r.options.cache = cache_value;
        return r;
    }

    /// Set the static high-level filter (takes ownership of any compiled
    /// glob inside it).
    pub fn withFilter(self: WalkRequest, filter: WalkFilter) WalkRequest {
        var r = self;
        r.filter = filter;
        return r;
    }

    /// Limit the number of emitted entries after filtering.
    pub fn withLimit(self: WalkRequest, limit: usize) WalkRequest {
        var r = self;
        r.limit = limit;
        return r;
    }

    pub fn noLimit(self: WalkRequest) WalkRequest {
        var r = self;
        r.limit = null;
        return r;
    }

    pub fn emptyRecheck(self: WalkRequest, empty_recheck: EmptyRecheck) WalkRequest {
        var r = self;
        r.empty_recheck = empty_recheck;
        return r;
    }

    pub fn visitOrder(self: WalkRequest, visit_order: VisitOrder) WalkRequest {
        var r = self;
        r.visit_order = visit_order;
        r.options.contents_first = visit_order == .contents_first;
        return r;
    }

    pub fn sizeHints(self: WalkRequest, size_hint_policy: SizeHintPolicy) WalkRequest {
        var r = self;
        r.size_hint_policy = size_hint_policy;
        return r;
    }

    // -- collection ---------------------------------------------------------

    /// Collect owned entries, then apply high-level filters, limits, and
    /// empty-cache rechecks.
    pub fn collect(self: *const WalkRequest, err_info: ?*WalkErrInfo) WalkError!WalkOutcome {
        return self.collectWithHeartbeat(noopHeartbeat(), err_info);
    }

    pub fn collectWithHeartbeat(
        self: *const WalkRequest,
        heartbeat: Heartbeat,
        err_info: ?*WalkErrInfo,
    ) WalkError!WalkOutcome {
        return self.collectWithRankAndLimit(null, self.limit, heartbeat, err_info);
    }

    /// Collect owned entries, apply high-level filters, rank, then truncate
    /// to `limit`. The request's stored limit is intentionally not applied;
    /// `limit` is the top-N bound for this ranked collection.
    pub fn collectRanked(
        self: *const WalkRequest,
        rank: WalkRank,
        limit: usize,
        err_info: ?*WalkErrInfo,
    ) WalkError!WalkOutcome {
        return self.collectRankedWithHeartbeat(rank, limit, noopHeartbeat(), err_info);
    }

    pub fn collectRankedWithHeartbeat(
        self: *const WalkRequest,
        rank: WalkRank,
        limit: usize,
        heartbeat: Heartbeat,
        err_info: ?*WalkErrInfo,
    ) WalkError!WalkOutcome {
        return self.collectWithRankAndLimit(rank, limit, heartbeat, err_info);
    }

    fn collectWithRankAndLimit(
        self: *const WalkRequest,
        rank: ?WalkRank,
        limit: ?usize,
        heartbeat: Heartbeat,
        err_info: ?*WalkErrInfo,
    ) WalkError!WalkOutcome {
        var options = self.effectiveOptions();
        if (rank != null and rank.? == .mtime_desc_path_asc) {
            options.detail = .full;
        }
        var scan = try self.collectEntriesWithOptions(options, heartbeat, err_info);
        var backend: WalkBackend = if (scan.from_cache) .cached else .fresh;
        // The exact allocation backing `scan.entries` (filter/limit only
        // shorten the slice; the caller must be handed an exact slice).
        var buffer: []CollectedEntry = scan.entries;

        var scanned_entries = scan.entries.len;
        var filtered_entries = filterEntries(self, &scan.entries);

        if (scan.entries.len == 0 and self.shouldRecheckEmpty(scan.cache_age_ms)) {
            options.cache = false;
            freeEntryPaths(self.alloc, scan.entries);
            self.alloc.free(buffer);
            scan = try self.collectEntriesWithOptions(options, heartbeat, err_info);
            buffer = scan.entries;
            backend = .fresh;
            scanned_entries = scan.entries.len;
            filtered_entries = filterEntries(self, &scan.entries);
        }

        if (rank) |r| {
            rankEntries(scan.entries, r);
        }
        const limited_entries = if (limit) |lim| blk: {
            const removed = scan.entries.len -| lim;
            const kept = @min(scan.entries.len, lim);
            // Free the dropped tail's paths (the buffer itself is freed
            // below once the exact final slice is produced).
            for (scan.entries[kept..]) |*e| self.alloc.free(e.path);
            scan.entries = scan.entries[0..kept];
            break :blk removed;
        } else 0;

        // Hand the caller an exact allocation: copy the compacted prefix and
        // release the original buffer (path ownership moves to the copy).
        const final_entries = self.alloc.alloc(CollectedEntry, scan.entries.len) catch {
            freeEntryPaths(self.alloc, scan.entries);
            self.alloc.free(buffer);
            return error.walk_invalid_data;
        };
        @memcpy(final_entries, scan.entries);
        self.alloc.free(buffer);

        return .{
            .entries = final_entries,
            .backend = backend,
            .stats = .{
                .cache_age_ms = scan.cache_age_ms,
                .scanned_entries = scanned_entries,
                .filtered_entries = filtered_entries,
                .limited_entries = limited_entries,
            },
        };
    }

    /// Collect regular files accepted by this request (owned entries).
    pub fn collectFiles(self: *const WalkRequest, err_info: ?*WalkErrInfo) WalkError![]CollectedEntry {
        var outcome = try self.collectWithHeartbeat(noopHeartbeat(), err_info);
        defer outcome.deinit(self.alloc);
        var out = std.ArrayListUnmanaged(CollectedEntry).empty;
        for (outcome.entries) |e| {
            if (e.isFile()) out.append(self.alloc, e) catch return error.walk_invalid_data;
        }
        return out.toOwnedSlice(self.alloc) catch return error.walk_invalid_data;
    }

    /// Collect directories accepted by this request (owned entries).
    pub fn collectDirs(self: *const WalkRequest, err_info: ?*WalkErrInfo) WalkError![]CollectedEntry {
        var outcome = try self.collectWithHeartbeat(noopHeartbeat(), err_info);
        defer outcome.deinit(self.alloc);
        var out = std.ArrayListUnmanaged(CollectedEntry).empty;
        for (outcome.entries) |e| {
            if (e.isDir()) out.append(self.alloc, e) catch return error.walk_invalid_data;
        }
        return out.toOwnedSlice(self.alloc) catch return error.walk_invalid_data;
    }

    /// Collect regular-file candidates accepted by this request.
    pub fn collectFileCandidates(
        self: *const WalkRequest,
        err_info: ?*WalkErrInfo,
    ) WalkError![]FileCandidate {
        return self.collectFileCandidatesWithHeartbeat(noopHeartbeat(), err_info);
    }

    pub fn collectFileCandidatesWithHeartbeat(
        self: *const WalkRequest,
        heartbeat: Heartbeat,
        err_info: ?*WalkErrInfo,
    ) WalkError![]FileCandidate {
        var outcome = try self.collectWithHeartbeat(heartbeat, err_info);
        defer outcome.deinit(self.alloc);
        var out = std.ArrayListUnmanaged(FileCandidate).empty;
        for (outcome.entries) |e| {
            if (!e.isFile()) continue;
            const abs = e.absolutePath(self.alloc, self.root) catch return error.walk_invalid_data;
            const rel = self.alloc.dupe(u8, e.path) catch {
                self.alloc.free(abs);
                return error.walk_invalid_data;
            };
            out.append(self.alloc, .{
                .path = abs,
                .relative = rel,
                .mtime = e.mtime,
                .size = e.size,
            }) catch {
                self.alloc.free(abs);
                self.alloc.free(rel);
                return error.walk_invalid_data;
            };
        }
        return out.toOwnedSlice(self.alloc) catch return error.walk_invalid_data;
    }

    /// Stream accepted entries through `visit` after applying high-level
    /// filters and limits (port of `for_each_entry_with_heartbeat`).
    pub fn forEachEntryWithHeartbeat(
        self: *const WalkRequest,
        heartbeat: Heartbeat,
        ctx: ?*anyopaque,
        visit: EntryFn,
        directory_error: DirErrFn,
        err_info: ?*WalkErrInfo,
    ) WalkError!WalkStatus {
        var adapter = RequestVisitor{
            .request = self,
            .emitted = 0,
            .visitor = .{
                .ctx = null,
                .visit = visitEntryClosure,
                .visitDirectoryError = visitDirErrClosure,
            },
            .user_ctx = ctx,
            .visit_fn = visit,
            .dir_err_fn = directory_error,
        };
        adapter.visitor.ctx = @ptrCast(&adapter);
        return walkEntries(self.alloc, self.root, self.effectiveOptions(), &adapter.visitor, heartbeat, err_info);
    }

    /// Visit accepted regular-file candidates using the file-candidate walk
    /// contract. Delivered serially in walk order; `ParallelWalkControl`
    /// semantics are honored (Continue/Stop). The request's order/limit/
    /// emit_root options are ignored, matching pi-walker's parallel API.
    pub fn forEachFileCandidateParallel(
        self: *const WalkRequest,
        sink_ctx: ?*anyopaque,
        sink: SinkFn,
        heartbeat: Heartbeat,
        err_info: ?*WalkErrInfo,
    ) WalkError!WalkStatus {
        var options = self.effectiveOptions();
        options.cache = false;
        options.order = .unordered;
        options.contents_first = false;
        options.emit_root = true;
        options.directory_errors = .visit;
        var adapter = CandidateVisitor{
            .request = self,
            .sink_ctx = sink_ctx,
            .sink = sink,
            .visitor = .{},
        };
        adapter.visitor.ctx = @ptrCast(&adapter);
        adapter.visitor.visit = candidateVisit;
        return walkEntries(self.alloc, self.root, options, &adapter.visitor, heartbeat, err_info);
    }

    fn collectEntriesWithOptions(
        self: *const WalkRequest,
        options: WalkOptions,
        heartbeat: Heartbeat,
        err_info: ?*WalkErrInfo,
    ) WalkError!CollectedEntries {
        return collectEntries(self.root, options, heartbeat, self.alloc, err_info);
    }

    fn shouldRecheckEmpty(self: *const WalkRequest, cache_age_ms: u64) bool {
        if (cache_age_ms == 0) return false;
        return switch (self.empty_recheck) {
            .never => false,
            .configured => blk: {
                const threshold = emptyRecheckMs();
                break :blk threshold > 0 and cache_age_ms >= threshold;
            },
            .after_millis => |threshold| cache_age_ms >= threshold,
        };
    }

    fn effectiveOptions(self: *const WalkRequest) WalkOptions {
        var options = self.options;
        options.cache = self.cache_policy == .enabled;
        options.contents_first = self.visit_order == .contents_first;
        switch (self.size_hint_policy) {
            .from_detail => {},
            .never => options.detail = .minimal,
            .when_cheap => {
                options.detail = if (supportsCheapSizeHints()) .full else .minimal;
            },
            .always => options.detail = .full,
        }
        if (self.filter.max_file_size != null) {
            options.detail = .full;
        }
        return options;
    }
};

/// Streaming closure signatures (port of `for_each_entry_with_heartbeat`).
pub const EntryFn = *const fn (ctx: ?*anyopaque, meta: *const EntryMeta) anyerror!WalkDecision;
pub const DirErrFn = *const fn (ctx: ?*anyopaque, err: *const DirectoryError) anyerror!WalkDecision;
pub const SinkFn = *const fn (ctx: ?*anyopaque, candidate: *const FileCandidate) anyerror!ParallelWalkControl;

fn filterEntries(self: *const WalkRequest, entries: *[]CollectedEntry) usize {
    const before = entries.len;
    var out_len: usize = 0;
    for (entries.*) |e| {
        if (self.filter.acceptsCollected(&e)) {
            entries.*[out_len] = e;
            out_len += 1;
        } else {
            self.alloc.free(e.path);
        }
    }
    entries.* = entries.*[0..out_len];
    return before - out_len;
}

fn rankEntries(entries: []CollectedEntry, rank: WalkRank) void {
    switch (rank) {
        .path_asc => std.mem.sort(CollectedEntry, entries, {}, struct {
            fn lessThan(_: void, a: CollectedEntry, b: CollectedEntry) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.lessThan),
        .mtime_desc_path_asc => std.mem.sort(CollectedEntry, entries, {}, struct {
            fn lessThan(_: void, a: CollectedEntry, b: CollectedEntry) bool {
                const mtime_order = compareMtimeDesc(a.mtime, b.mtime);
                if (mtime_order != .eq) return mtime_order == .lt;
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.lessThan),
    }
}

/// `.lt` when `a` sorts before `b` under mtime-descending (missing mtimes
/// last, per pi-walker's comparator).
fn compareMtimeDesc(a: ?f64, b: ?f64) std.math.Order {
    const av = a orelse {
        return if (b == null) .eq else .gt;
    };
    const bv = b orelse return .lt;
    return std.math.order(bv, av);
}

/// Stream a `WalkDecision`-returning closure as a low-level visitor.
fn visitEntryClosure(ctx: ?*anyopaque, entry: *const Entry) anyerror!WalkControl {
    const adapter: *RequestVisitor = @ptrCast(@alignCast(ctx.?));
    if (adapter.request.limit) |lim| {
        if (adapter.emitted >= lim) return .quit;
    }
    const meta = entryMetaFromEntry(adapter.request.root, entry);
    const decision = adapter.request.filter.streamDecision(&meta);
    switch (decision) {
        .include => {},
        .skip => return .@"continue",
        .skip_descend => return .skip_descend,
        .stop => return .quit,
    }
    const user = try adapter.visit_fn(adapter.user_ctx, &meta);
    switch (user) {
        .include => {
            adapter.emitted += 1;
            return .@"continue";
        },
        .skip => return .@"continue",
        .skip_descend => return .skip_descend,
        .stop => return .quit,
    }
}

fn visitDirErrClosure(ctx: ?*anyopaque, err: *const DirectoryError) anyerror!WalkControl {
    const adapter: *RequestVisitor = @ptrCast(@alignCast(ctx.?));
    const decision = try adapter.dir_err_fn(adapter.user_ctx, err);
    return switch (decision) {
        .include, .skip => .@"continue",
        .skip_descend => .skip_descend,
        .stop => .quit,
    };
}

const RequestVisitor = struct {
    request: *const WalkRequest,
    emitted: usize,
    visitor: Visitor,
    user_ctx: ?*anyopaque,
    visit_fn: EntryFn,
    dir_err_fn: DirErrFn,
};

const CandidateVisitor = struct {
    request: *const WalkRequest,
    sink_ctx: ?*anyopaque,
    sink: SinkFn,
    visitor: Visitor,
};

fn candidateVisit(ctx: ?*anyopaque, entry: *const Entry) anyerror!WalkControl {
    const adapter: *CandidateVisitor = @ptrCast(@alignCast(ctx.?));
    if (entry.file_type != .file) return .@"continue";
    var candidate = FileCandidate{
        .path = try adapter.request.alloc.dupe(u8, entry.path),
        .relative = try adapter.request.alloc.dupe(u8, entry.relative),
        .mtime = entry.mtime,
        .size = entry.size,
    };
    const control = adapter.sink(adapter.sink_ctx, &candidate) catch |e| {
        adapter.request.alloc.free(candidate.path);
        adapter.request.alloc.free(candidate.relative);
        return e;
    };
    adapter.request.alloc.free(candidate.path);
    adapter.request.alloc.free(candidate.relative);
    return switch (control) {
        .@"continue" => .@"continue",
        .stop => .quit,
    };
}

/// Milliseconds since the Unix epoch (syscall-based; std.time moved behind
/// the Io abstraction in 0.16, which this module deliberately avoids).
fn nowNanos() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    const sec: u64 = @intCast(ts.sec);
    const nsec: u64 = @intCast(ts.nsec);
    return sec * 1_000_000_000 + nsec;
}

// ---------------------------------------------------------------------------
// collectEntries + shared scan cache
// ---------------------------------------------------------------------------

/// Scan entries using the shared cache when `options.cache` is true
/// (port of pi-walker's `collect_entries` + cache module).
pub fn collectEntries(
    root: []const u8,
    options: WalkOptions,
    heartbeat: Heartbeat,
    alloc: std.mem.Allocator,
    err_info: ?*WalkErrInfo,
) WalkError!CollectedEntries {
    if (options.cache) {
        return getOrScan(root, options, heartbeat, alloc, err_info);
    }
    return collectEntriesUncached(root, options, heartbeat, alloc, err_info);
}

fn collectEntriesUncached(
    root: []const u8,
    options: WalkOptions,
    heartbeat: Heartbeat,
    alloc: std.mem.Allocator,
    err_info: ?*WalkErrInfo,
) WalkError!CollectedEntries {
    // The walk's scratch arena: ignore states, gitignore matchers, and
    // gitignore file contents. Freed when the scan completes.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var list = try collectEntriesNative(alloc, arena.allocator(), root, options, heartbeat, err_info);
    errdefer list.deinit(alloc);
    const owned = list.toOwnedSlice(alloc) catch return error.walk_invalid_data;
    return .{ .entries = owned, .cache_age_ms = 0 };
}

const CacheKey = struct {
    /// Owned by the cache (c_allocator).
    root: []u8,
    options: WalkOptions,
};

const CacheEntry = struct {
    created_ns: u64,
    entries: []CollectedEntry,
};

const ScanCacheContext = struct {
    pub fn hash(_: ScanCacheContext, key: CacheKey) u64 {
        var h = std.hash.Wyhash.init(0);
        std.hash.autoHashStrat(&h, key, .Deep);
        return h.final();
    }

    pub fn eql(_: ScanCacheContext, a: CacheKey, b: CacheKey) bool {
        return std.mem.eql(u8, a.root, b.root) and std.meta.eql(a.options, b.options);
    }
};

const ScanCache = struct {
    mutex: glob.SpinLock = .{},
    /// Content-based keys: lookups use a borrowed-root probe.
    map: std.HashMapUnmanaged(CacheKey, CacheEntry, ScanCacheContext, 80) = .{},
};

var scan_cache: ScanCache = .{};

const CacheConfig = struct {
    mutex: glob.SpinLock = .{},
    ttl_ms: u64 = 0,
    empty_recheck_ms: u64 = 0,
    max_entries: usize = 0,
    workers: usize = 0,
    initialized: bool = false,
};

var cache_config: CacheConfig = .{};

fn ensureCacheConfig() void {
    cache_config.mutex.lock();
    defer cache_config.mutex.unlock();
    if (cache_config.initialized) return;
    cache_config.ttl_ms = envUint("FS_SCAN_CACHE_TTL_MS", 1_000);
    cache_config.empty_recheck_ms = envUint("FS_SCAN_EMPTY_RECHECK_MS", 200);
    cache_config.max_entries = @intCast(envUint("FS_SCAN_CACHE_MAX_ENTRIES", 16));
    const configured = envUint("TAU_WALK_WORKERS", 0);
    cache_config.workers = if (configured == 0) availableWorkerCount() else @intCast(configured);
    cache_config.initialized = true;
}

fn envUint(name: []const u8, default: u64) u64 {
    const value = getEnvVarValue(std.heap.page_allocator, name) orelse return default;
    defer std.heap.page_allocator.free(value);
    return std.fmt.parseInt(u64, value, 10) catch default;
}

/// Read an environment variable from /proc/self/environ (owned copy), or
/// null. Avoids the 0.16 std.process.Environ machinery (needs a global
/// environ snapshot and an Io handle).
fn getEnvVarValue(alloc: std.mem.Allocator, name: []const u8) ?[]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPath("/proc/self/environ", &buf) catch return null;
    const fd = linux.openat(linux.AT.FDCWD, pz, linux.O{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return null;
    defer _ = linux.close(@intCast(fd));
    var data = std.ArrayListUnmanaged(u8).empty;
    defer data.deinit(alloc);
    var rbuf: [4096]u8 = undefined;
    while (true) {
        const n = linux.read(@intCast(fd), &rbuf, rbuf.len);
        const err = linux.errno(n);
        if (err != .SUCCESS or n == 0) break;
        data.appendSlice(alloc, rbuf[0..n]) catch return null;
    }
    var it = std.mem.splitScalar(u8, data.items, 0);
    while (it.next()) |entry| {
        if (std.mem.indexOfScalar(u8, entry, '=')) |eq| {
            if (std.mem.eql(u8, entry[0..eq], name)) {
                return alloc.dupe(u8, entry[eq + 1 ..]) catch null;
            }
        }
    }
    return null;
}

extern "c" fn strerror(errnum: c_int) [*:0]const u8;

/// strerror text for an errno (glibc, matching Rust's io::Error Display).
fn strerrorText(errnum: i32) []const u8 {
    return std.mem.span(strerror(errnum));
}

/// Current working directory (borrowed into `buf`), or null. When non-null,
/// `errno_out` receives the failing errno (Rust parity for error messages).
fn getCwd(buf: []u8, errno_out: ?*i32) ?[]const u8 {
    const r = std.os.linux.getcwd(buf.ptr, buf.len);
    const err = linux.errno(r);
    if (err != .SUCCESS) {
        if (errno_out) |out| out.* = @intFromEnum(err);
        return null;
    }
    // The getcwd syscall returns the length INCLUDING the terminating NUL
    // (Linux quirk); strip it so the returned slice is the bare path.
    var len = r;
    if (len > 0 and buf[len - 1] == 0) len -= 1;
    return buf[0..len];
}

fn availableWorkerCount() usize {
    return std.Thread.getCpuCount() catch 4;
}

/// Configured cache TTL in milliseconds (`FS_SCAN_CACHE_TTL_MS`).
pub fn cacheTtlMs() u64 {
    ensureCacheConfig();
    return cache_config.ttl_ms;
}

/// Configured empty-result recheck threshold in milliseconds
/// (`FS_SCAN_EMPTY_RECHECK_MS`).
pub fn emptyRecheckMs() u64 {
    ensureCacheConfig();
    return cache_config.empty_recheck_ms;
}

/// Configured maximum number of cache entries
/// (`FS_SCAN_CACHE_MAX_ENTRIES`).
pub fn maxCacheEntries() usize {
    ensureCacheConfig();
    return cache_config.max_entries;
}

/// Effective worker count for filesystem traversal and related parallel
/// work (`TAU_WALK_WORKERS`; 0 = auto-detect). Parallel execution is not yet
/// implemented; the value is reported for parity.
pub fn walkWorkers() usize {
    ensureCacheConfig();
    return cache_config.workers;
}

const PARALLEL_MIN_FILES: usize = 256;

/// Whether traversal-adjacent work would run in parallel at this item
/// count. Currently always false (serial port); kept for API parity.
pub fn shouldParallelize(item_count: usize) bool {
    return walkWorkers() > 1 and item_count >= PARALLEL_MIN_FILES;
}

/// Whether `WalkDetail.full` provides file sizes without per-entry metadata
/// syscalls on this platform. On Linux the walker always stats entries, so
/// size hints are not "cheap".
pub fn supportsCheapSizeHints() bool {
    return false;
}

fn getOrScan(
    root: []const u8,
    options: WalkOptions,
    heartbeat: Heartbeat,
    alloc: std.mem.Allocator,
    err_info: ?*WalkErrInfo,
) WalkError!CollectedEntries {
    ensureCacheConfig();
    const ttl = cache_config.ttl_ms;
    if (ttl == 0) {
        return collectEntriesUncached(root, options, heartbeat, alloc, err_info);
    }

    const now = nowNanos();
    const probe = CacheKey{ .root = @constCast(root), .options = options };
    var hit_age_ns: ?u64 = null;

    scan_cache.mutex.lock();
    if (scan_cache.map.get(probe)) |entry| {
        const age = now - entry.created_ns;
        if (age < ttl * 1_000_000) {
            hit_age_ns = age;
        } else {
            evictByProbe(probe);
        }
    }
    scan_cache.mutex.unlock();

    if (hit_age_ns) |age_ns| {
        const age_ms: u64 = @intCast(age_ns / 1_000_000);
        scan_cache.mutex.lock();
        defer scan_cache.mutex.unlock();
        const entry = scan_cache.map.get(probe) orelse {
            // Evicted between checks; fall through to a fresh scan.
            return collectEntriesUncached(root, options, heartbeat, alloc, err_info);
        };
        var out = std.ArrayListUnmanaged(CollectedEntry).empty;
        for (entry.entries) |e| {
            const path = alloc.dupe(u8, e.path) catch return error.walk_invalid_data;
            out.append(alloc, .{ .path = path, .file_type = e.file_type, .mtime = e.mtime, .size = e.size }) catch {
                alloc.free(path);
                return error.walk_invalid_data;
            };
        }
        return .{ .entries = out.toOwnedSlice(alloc) catch return error.walk_invalid_data, .cache_age_ms = age_ms, .from_cache = true };
    }

    const scan = try collectEntriesUncached(root, options, heartbeat, alloc, err_info);
    scan_cache.mutex.lock();
    defer scan_cache.mutex.unlock();
    if (scan_cache.map.contains(probe)) {
        // Another scan won the race; return our fresh result uncached.
        return .{ .entries = scan.entries, .cache_age_ms = 0 };
    }
    const key_root = std.heap.c_allocator.dupe(u8, root) catch return error.walk_invalid_data;
    const key = CacheKey{ .root = key_root, .options = options };
    const cached_entries = std.heap.c_allocator.alloc(CollectedEntry, scan.entries.len) catch {
        std.heap.c_allocator.free(key_root);
        return error.walk_invalid_data;
    };
    for (scan.entries, 0..) |e, i| {
        const path = std.heap.c_allocator.dupe(u8, e.path) catch {
            for (cached_entries[0..i]) |*ce| std.heap.c_allocator.free(ce.path);
            std.heap.c_allocator.free(cached_entries);
            std.heap.c_allocator.free(key_root);
            return error.walk_invalid_data;
        };
        cached_entries[i] = .{ .path = path, .file_type = e.file_type, .mtime = e.mtime, .size = e.size };
    }
    scan_cache.map.put(std.heap.c_allocator, key, .{ .created_ns = now, .entries = cached_entries }) catch {
        for (cached_entries) |*ce| std.heap.c_allocator.free(ce.path);
        std.heap.c_allocator.free(cached_entries);
        std.heap.c_allocator.free(key_root);
        return error.walk_invalid_data;
    };
    evictOldest();
    return .{ .entries = scan.entries, .cache_age_ms = 0 };
}

fn evictOldest() void {
    ensureCacheConfig();
    const max = cache_config.max_entries;
    while (scan_cache.map.count() > max) {
        var oldest: ?CacheKey = null;
        var oldest_ns: u64 = std.math.maxInt(u64);
        var it = scan_cache.map.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.created_ns < oldest_ns) {
                oldest_ns = kv.value_ptr.created_ns;
                oldest = kv.key_ptr.*;
            }
        }
        const victim = oldest orelse break;
        evictByProbe(victim);
    }
}

/// Remove the entry matching `probe` (by content), freeing its owned memory.
fn evictByProbe(probe: CacheKey) void {
    const stored = scan_cache.map.getKey(probe) orelse return;
    const entry = scan_cache.map.get(probe) orelse return;
    _ = scan_cache.map.remove(probe);
    for (entry.entries) |*e| std.heap.c_allocator.free(e.path);
    std.heap.c_allocator.free(entry.entries);
    std.heap.c_allocator.free(stored.root);
}

/// Invalidate cache entries whose root contains `target`.
pub fn invalidatePath(target: []const u8) void {
    scan_cache.mutex.lock();
    defer scan_cache.mutex.unlock();
    var to_remove = std.ArrayListUnmanaged(CacheKey).empty;
    defer to_remove.deinit(std.heap.c_allocator);
    var it = scan_cache.map.iterator();
    while (it.next()) |kv| {
        if (pathContainsRoot(kv.key_ptr.root, target)) {
            to_remove.append(std.heap.c_allocator, kv.key_ptr.*) catch {};
        }
    }
    for (to_remove.items) |key| {
        evictByProbe(key);
    }
}

/// `target` starts with `root` at a component boundary (root == target or
/// one contains the other at a boundary).
fn pathContainsRoot(root: []const u8, target: []const u8) bool {
    if (std.mem.eql(u8, root, target)) return true;
    if (root.len < target.len and std.mem.startsWith(u8, target, root) and target[root.len] == '/') return true;
    if (target.len < root.len and std.mem.startsWith(u8, root, target) and root[target.len] == '/') return true;
    return false;
}

/// Resolve a possibly relative path and invalidate matching cache roots.
pub fn invalidatePathString(path: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = resolveAbsoluteForInvalidate(path, &buf) catch return;
    invalidatePath(abs);
}

fn resolveAbsoluteForInvalidate(path: []const u8, buf: []u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) {
        if (realpathBuf(path, buf)) |r| return r;
        return path;
    }
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = getCwd(&cwd_buf, null) orelse return error.Unavailable;
    if (cwd.len + 1 + path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..cwd.len], cwd);
    buf[cwd.len] = '/';
    @memcpy(buf[cwd.len + 1 .. cwd.len + 1 + path.len], path);
    const joined = buf[0 .. cwd.len + 1 + path.len];
    if (realpathBuf(joined, buf)) |r| return r;
    // Fall back: canonicalize the parent if the path itself vanished.
    if (std.fs.path.dirname(joined)) |parent| {
        if (realpathBuf(parent, buf)) |r| {
            const base = std.fs.path.basename(joined);
            if (r.len + 1 + base.len >= buf.len) return error.NameTooLong;
            buf[r.len] = '/';
            @memcpy(buf[r.len + 1 .. r.len + 1 + base.len], base);
            return buf[0 .. r.len + 1 + base.len];
        }
    }
    return joined;
}

/// Canonicalize via libc realpath into `buf`; null when unavailable.
fn realpathBuf(path: []const u8, buf: []u8) ?[]const u8 {
    var pz_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPath(path, &pz_buf) catch return null;
    const out = std.c.realpath(pz, buf.ptr) orelse return null;
    const out_slice = std.mem.span(out);
    if (out_slice.len > buf.len) return null;
    return buf[0..out_slice.len];
}

/// Clear the entire scan cache.
pub fn invalidateAll() void {
    scan_cache.mutex.lock();
    defer scan_cache.mutex.unlock();
    var it = scan_cache.map.iterator();
    while (it.next()) |kv| {
        for (kv.value_ptr.entries) |*e| std.heap.c_allocator.free(e.path);
        std.heap.c_allocator.free(kv.value_ptr.entries);
        std.heap.c_allocator.free(kv.key_ptr.root);
    }
    scan_cache.map.clearRetainingCapacity();
}

// ---------------------------------------------------------------------------
// Free-standing helpers (port of pi-walker's cache.rs free functions)
// ---------------------------------------------------------------------------

/// Resolve a search path string to a canonical directory path (owned).
///
/// On error, `err_info` (when non-null) receives an owned message.
pub fn resolveSearchPath(alloc: std.mem.Allocator, path: []const u8, err_info: ?*WalkErrInfo) WalkError![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = if (std.fs.path.isAbsolute(path))
        path
    else blk: {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        var cwd_errno: i32 = 0;
        const cwd = getCwd(&cwd_buf, &cwd_errno) orelse {
            var msg_buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "Failed to resolve cwd: {s} (os error {d})", .{ strerrorText(cwd_errno), cwd_errno }) catch "Failed to resolve cwd";
            recordInvalidData(alloc, err_info, path, msg);
            return error.walk_invalid_data;
        };
        if (cwd.len + 1 + path.len >= buf.len) {
            recordInvalidData(alloc, err_info, path, "path too long");
            return error.walk_invalid_data;
        }
        @memcpy(buf[0..cwd.len], cwd);
        buf[cwd.len] = '/';
        @memcpy(buf[cwd.len + 1 ..], path);
        break :blk buf[0 .. cwd.len + 1 + path.len];
    };

    var pz_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPath(root, &pz_buf) catch {
        recordInvalidData(alloc, err_info, path, "path too long");
        return error.walk_invalid_data;
    };
    var statx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(linux.AT.FDCWD, pz, linux.AT.NO_AUTOMOUNT, statx_type, &statx);
    const err = linux.errno(rc);
    if (err != .SUCCESS) {
        const errno_value: i32 = @intFromEnum(err);
        var msg_buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "Path not found: {s} (os error {d})", .{ strerrorText(errno_value), errno_value }) catch "Path not found";
        recordInvalidData(alloc, err_info, path, msg);
        return error.walk_invalid_data;
    }
    if (fileTypeFromMode(statx.mode) != .dir) {
        recordInvalidData(alloc, err_info, path, "Search path must be a directory");
        return error.walk_invalid_data;
    }
    if (realpathBuf(root, &buf)) |canonical| {
        return alloc.dupe(u8, canonical) catch error.walk_invalid_data;
    }
    return alloc.dupe(u8, root) catch error.walk_invalid_data;
}

/// Classify an existing filesystem path, skipping unsupported special files.
/// Returns null for sockets/fifos/etc.
pub fn classifyFileType(path: []const u8) ?struct { file_type: FileType, mtime: ?f64, size: ?u64 } {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPath(path, &path_buf) catch return null;
    var statx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(linux.AT.FDCWD, pz, linux.AT.NO_AUTOMOUNT | linux.AT.SYMLINK_NOFOLLOW, statx_basic, &statx);
    if (linux.errno(rc) != .SUCCESS) return null;
    const file_type = fileTypeFromMode(statx.mode) orelse return null;
    const size = if (file_type == .file and statx.mask.SIZE) statx.size else null;
    // Integer whole-millis, matching pi-walker's `classify_file_type`
    // (`metadata.modified().duration_since(UNIX_EPOCH).as_millis()`). Note
    // this differs from the walk path, which reports fractional millis via
    // `mtime_millis` — the Rust crate intentionally has both.
    const mtime = if (statx.mask.MTIME and statx.mtime.sec >= 0)
        @as(f64, @floatFromInt(@as(i64, statx.mtime.sec) * 1000 + @as(i64, statx.mtime.nsec / 1_000_000)))
    else
        null;
    return .{ .file_type = file_type, .mtime = mtime, .size = size };
}

/// Normalize a filesystem path to a forward-slash relative string (owned by
/// `alloc`).
pub fn normalizeRelativePath(alloc: std.mem.Allocator, root: []const u8, path: []const u8) ![]u8 {
    const rel = relativeToRoot(root, path);
    return alloc.dupe(u8, rel);
}

/// Return whether a path contains the exact component name.
pub fn containsComponent(path: []const u8, target: []const u8) bool {
    return containsComponentStr(path, target);
}

/// Return whether user-facing discovery should skip a relative path.
pub fn shouldSkipPath(path: []const u8, mentions_node_modules: bool) bool {
    if (containsComponentStr(path, ".git")) return true;
    if (!mentions_node_modules and containsComponentStr(path, "node_modules")) return true;
    return false;
}

/// Return whether `parent` is a walk-relative ancestor of `child`. The
/// root-relative empty path is an ancestor of every non-root entry.
pub fn isRelativeAncestor(parent: []const u8, child: []const u8) bool {
    if (std.mem.eql(u8, parent, child)) return false;
    if (parent.len == 0) return child.len > 0;
    if (child.len > parent.len and std.mem.startsWith(u8, child, parent) and child[parent.len] == '/') {
        return true;
    }
    return false;
}

/// Compare normalized walk-relative paths in depth-first,
/// contents-before-parent order.
pub fn compareDepthFirstPaths(left: []const u8, right: []const u8) std.math.Order {
    if (std.mem.eql(u8, left, right)) return .eq;
    if (isRelativeAncestor(left, right)) return .gt;
    if (isRelativeAncestor(right, left)) return .lt;
    return std.mem.order(u8, left, right);
}

/// Sort collected entries in depth-first, contents-before-parent path order.
pub fn sortCollectedDepthFirst(entries: []CollectedEntry) void {
    std.mem.sort(CollectedEntry, entries, {}, struct {
        fn lessThan(_: void, a: CollectedEntry, b: CollectedEntry) bool {
            return compareDepthFirstPaths(a.path, b.path) == .lt;
        }
    }.lessThan);
}

/// Return whether `relative` is below any pruned normalized directory path.
pub fn isUnderPrunedRelativeDir(relative: []const u8, pruned_dirs: []const []const u8) bool {
    for (pruned_dirs) |dir| {
        if (isRelativeAncestor(dir, relative)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Minimal filesystem harness for the walker tests (raw syscalls; the Zig
/// 0.16 std.Io API is not suitable for a pure-module test root).
const TestFs = struct {
    root: []u8,
    alloc: std.mem.Allocator,

    fn init(alloc: std.mem.Allocator) !TestFs {
        var buf: [128]u8 = undefined;
        const pid = std.os.linux.getpid();
        const now = nowNanos();
        const name = try std.fmt.bufPrint(&buf, "/tmp/pi-walker-test-{d}-{d}", .{ pid, now });
        try makeDirRecursive(alloc, name);
        return .{ .root = try alloc.dupe(u8, name), .alloc = alloc };
    }

    fn deinit(self: *TestFs) void {
        _ = deleteTree(self.alloc, self.root);
        self.alloc.free(self.root);
    }

    fn join(self: *TestFs, alloc: std.mem.Allocator, rel: []const u8) ![]u8 {
        return joinPath(alloc, &.{ self.root, rel });
    }

    fn write(self: *TestFs, rel: []const u8, data: []const u8) !void {
        const path = try self.join(self.alloc, rel);
        defer self.alloc.free(path);
        try writeFileAlloc(self.alloc, path, data);
    }

    fn mkdir(self: *TestFs, rel: []const u8) !void {
        const path = try self.join(self.alloc, rel);
        defer self.alloc.free(path);
        try makeDirRecursive(self.alloc, path);
    }

    fn symlink(self: *TestFs, target_rel: []const u8, link_rel: []const u8) !void {
        const target = try self.join(self.alloc, target_rel);
        defer self.alloc.free(target);
        const link = try self.join(self.alloc, link_rel);
        defer self.alloc.free(link);
        try makeSymlink(self.alloc, target, link);
    }
};

fn makeDirRecursive(_: std.mem.Allocator, path: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPath(path, &buf) catch return error.NameTooLong;
    var pos: usize = 1; // skip leading '/'
    while (pos <= pz.len) : (pos += 1) {
        if (pos < pz.len and pz[pos] != '/') continue;
        // NUL-terminate at the component boundary (the buffer is writable).
        const saved = pz[pos];
        pz[pos] = 0;
        const rc = linux.mkdirat(linux.AT.FDCWD, pz.ptr, 0o755);
        pz[pos] = saved;
        const err = linux.errno(rc);
        if (err != .SUCCESS and err != .EXIST) return error.MkdirFailed;
        if (pos == pz.len) break;
    }
}

fn writeFileAlloc(_: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPath(path, &buf) catch return error.NameTooLong;
    const flags = linux.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
    const fd = linux.openat(linux.AT.FDCWD, pz, flags, 0o644);
    const err = linux.errno(fd);
    if (err != .SUCCESS) return error.OpenFailed;
    defer _ = linux.close(@intCast(fd));
    var off: usize = 0;
    while (off < data.len) {
        const n = linux.write(@intCast(fd), data[off..].ptr, data.len - off);
        const werr = linux.errno(n);
        if (werr != .SUCCESS) return error.WriteFailed;
        off += n;
    }
}

fn makeSymlink(_: std.mem.Allocator, target: []const u8, link: []const u8) !void {
    var tbuf: [std.fs.max_path_bytes]u8 = undefined;
    var lbuf: [std.fs.max_path_bytes]u8 = undefined;
    const tz = posixPath(target, &tbuf) catch return error.NameTooLong;
    const lz = posixPath(link, &lbuf) catch return error.NameTooLong;
    const rc = linux.symlinkat(tz, linux.AT.FDCWD, lz);
    if (linux.errno(rc) != .SUCCESS) return error.SymlinkFailed;
}

fn deleteTree(alloc: std.mem.Allocator, path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPath(path, &buf) catch return false;
    const fd = linux.openat(linux.AT.FDCWD, pz, linux.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    const err = linux.errno(fd);
    if (err != .SUCCESS) {
        // Not a directory: unlink it.
        _ = linux.unlinkat(linux.AT.FDCWD, pz, 0);
        return true;
    }
    defer _ = linux.close(@intCast(fd));
    var names = std.ArrayListUnmanaged([]u8).empty;
    defer {
        for (names.items) |n| alloc.free(n);
        names.deinit(alloc);
    }
    var dbuf: [65536]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(@intCast(fd), &dbuf, dbuf.len);
        const gerr = linux.errno(n);
        if (gerr != .SUCCESS or n == 0) break;
        var off: usize = 0;
        while (off < n) : (off += 0) {
            const reclen = readU16(dbuf[off + 16 .. n]) catch break;
            if (reclen < LINUX_DIRENT64_NAME_OFFSET or off + reclen > n) break;
            const d_type = dbuf[off + 18];
            const name = trimNul(dbuf[off + LINUX_DIRENT64_NAME_OFFSET .. off + reclen]);
            off += reclen;
            if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            const dup = alloc.dupe(u8, name) catch break;
            names.append(alloc, dup) catch break;
            _ = d_type;
        }
        if (n == 0) break;
    }
    for (names.items) |name| {
        const child = joinPath(alloc, &.{ path, name }) catch continue;
        const is_dir = blk: {
            var sbuf: [std.fs.max_path_bytes]u8 = undefined;
            const sz = posixPath(child, &sbuf) catch break :blk false;
            var st = std.mem.zeroes(linux.Statx);
            const rc = linux.statx(linux.AT.FDCWD, sz, linux.AT.NO_AUTOMOUNT | linux.AT.SYMLINK_NOFOLLOW, statx_type, &st);
            break :blk linux.errno(rc) == .SUCCESS and fileTypeFromMode(st.mode) == .dir;
        };
        if (is_dir) {
            _ = deleteTree(alloc, child);
        } else {
            var sbuf: [std.fs.max_path_bytes]u8 = undefined;
            const sz = posixPath(child, &sbuf) catch {
                alloc.free(child);
                continue;
            };
            _ = linux.unlinkat(linux.AT.FDCWD, sz, 0);
        }
        alloc.free(child);
    }
    _ = linux.unlinkat(linux.AT.FDCWD, pz, linux.AT.REMOVEDIR);
    return true;
}

fn collectPaths(request: WalkRequest, err_info: ?*WalkErrInfo) ![]const []const u8 {
    var outcome = try request.collect(err_info);
    defer outcome.deinit(request.alloc);
    const paths = try request.alloc.alloc([]const u8, outcome.entries.len);
    for (outcome.entries, 0..) |e, i| {
        paths[i] = try request.alloc.dupe(u8, e.path);
    }
    return paths;
}

fn freePaths(alloc: std.mem.Allocator, paths: []const []const u8) void {
    for (paths) |p| alloc.free(p);
    alloc.free(paths);
}

fn containsPath(paths: []const []const u8, want: []const u8) bool {
    for (paths) |p| {
        if (std.mem.eql(u8, p, want)) return true;
    }
    return false;
}

test "basic traversal collects files and dirs sorted" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.mkdir("sub");
    try fs.mkdir("sub/deep");
    try fs.write("top.txt", "top");
    try fs.write("sub/child.txt", "mid");
    try fs.write("sub/deep/leaf.txt", "leaf");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var req = try WalkRequest.init(testing.allocator, fs.root);
    defer req.deinit();
    var err_info = WalkErrInfo{};
    defer err_info.deinit(testing.allocator);
    const paths = try collectPaths(req, &err_info);
    defer freePaths(testing.allocator, paths);
    try testing.expectEqual(@as(usize, 5), paths.len);
    try testing.expect(containsPath(paths, "top.txt"));
    try testing.expect(containsPath(paths, "sub"));
    try testing.expect(containsPath(paths, "sub/child.txt"));
    try testing.expect(containsPath(paths, "sub/deep"));
    try testing.expect(containsPath(paths, "sub/deep/leaf.txt"));
}

test "hidden files excluded by default, included when requested" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.mkdir(".hidden-dir");
    try fs.write(".hidden-dir/child.txt", "x");
    try fs.write(".hidden-file", "x");
    try fs.write("visible.txt", "x");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var req = try WalkRequest.init(testing.allocator, fs.root);
    defer req.deinit();
    var err_info = WalkErrInfo{};
    defer err_info.deinit(testing.allocator);
    const paths = try collectPaths(req.hidden(false), &err_info);
    defer freePaths(testing.allocator, paths);
    try testing.expectEqual(@as(usize, 1), paths.len);
    try testing.expect(containsPath(paths, "visible.txt"));

    var req2 = try WalkRequest.init(testing.allocator, fs.root);
    defer req2.deinit();
    const paths2 = try collectPaths(req2.hidden(true), &err_info);
    defer freePaths(testing.allocator, paths2);
    try testing.expectEqual(@as(usize, 4), paths2.len);
    try testing.expect(containsPath(paths2, ".hidden-file"));
    try testing.expect(containsPath(paths2, ".hidden-dir/child.txt"));
}

test "max depth and entry limit" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.mkdir("a/b/c");
    try fs.write("a/x.txt", "x");
    try fs.write("a/b/y.txt", "y");
    try fs.write("a/b/c/z.txt", "z");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var err_info = WalkErrInfo{};
    defer err_info.deinit(testing.allocator);

    var req = try WalkRequest.init(testing.allocator, fs.root);
    defer req.deinit();
    const paths = try collectPaths(req.depth(1, 2), &err_info);
    defer freePaths(testing.allocator, paths);
    try testing.expect(containsPath(paths, "a"));
    try testing.expect(containsPath(paths, "a/x.txt"));
    try testing.expect(containsPath(paths, "a/b"));
    try testing.expect(!containsPath(paths, "a/b/y.txt"));
    try testing.expect(!containsPath(paths, "a/b/c/z.txt"));
    try testing.expect(!containsPath(paths, "a/b/c"));

    var req2 = try WalkRequest.init(testing.allocator, fs.root);
    defer req2.deinit();
    const limited = try collectPaths(req2.withLimit(3), &err_info);
    defer freePaths(testing.allocator, limited);
    try testing.expectEqual(@as(usize, 3), limited.len);
}

test "gitignore prunes ignored dir but keeps matching sibling" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.mkdir(".git");
    try fs.write(".gitignore", "ignored/\n");
    try fs.mkdir("ignored");
    try fs.write("ignored/drop.rs", "x");
    try fs.write("kept.rs", "x");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var err_info = WalkErrInfo{};
    defer err_info.deinit(testing.allocator);

    var req = try WalkRequest.init(testing.allocator, fs.root);
    defer req.deinit();
    const paths = try collectPaths(req.hidden(true).gitignore(true).skipGit(true), &err_info);
    defer freePaths(testing.allocator, paths);
    try testing.expectEqual(@as(usize, 2), paths.len);
    try testing.expect(containsPath(paths, "kept.rs"));
    try testing.expect(!containsPath(paths, "ignored"));
    try testing.expect(!containsPath(paths, "ignored/drop.rs"));
}

test "gitignore negation re-includes a file" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.mkdir(".git");
    try fs.write(".gitignore", "*.log\n!keep.log\n");
    try fs.write("drop.log", "x");
    try fs.write("keep.log", "x");
    try fs.write("other.txt", "x");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var err_info = WalkErrInfo{};
    defer err_info.deinit(testing.allocator);

    var req = try WalkRequest.init(testing.allocator, fs.root);
    defer req.deinit();
    const paths = try collectPaths(req.hidden(true).gitignore(true).skipGit(true), &err_info);
    defer freePaths(testing.allocator, paths);
    try testing.expect(!containsPath(paths, "drop.log"));
    try testing.expect(containsPath(paths, "keep.log"));
    try testing.expect(containsPath(paths, "other.txt"));
}

test "nested gitignore applies in subdirectory" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.mkdir(".git");
    try fs.mkdir("sub");
    try fs.write(".gitignore", "top-ignored.txt\n");
    try fs.write("sub/.gitignore", "sub-ignored.txt\n");
    try fs.write("top-ignored.txt", "x");
    try fs.write("sub/sub-ignored.txt", "x");
    try fs.write("sub/kept.txt", "x");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var err_info = WalkErrInfo{};
    defer err_info.deinit(testing.allocator);

    var req = try WalkRequest.init(testing.allocator, fs.root);
    defer req.deinit();
    const paths = try collectPaths(req.hidden(true).gitignore(true).skipGit(true), &err_info);
    defer freePaths(testing.allocator, paths);
    try testing.expect(!containsPath(paths, "top-ignored.txt"));
    try testing.expect(!containsPath(paths, "sub/sub-ignored.txt"));
    try testing.expect(containsPath(paths, "sub/kept.txt"));
}

test "anchored gitignore pattern only matches at root" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.mkdir(".git");
    try fs.mkdir("sub");
    try fs.write(".gitignore", "/root-only.txt\n");
    try fs.write("root-only.txt", "x");
    try fs.write("sub/root-only.txt", "x");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var err_info = WalkErrInfo{};
    defer err_info.deinit(testing.allocator);

    var req = try WalkRequest.init(testing.allocator, fs.root);
    defer req.deinit();
    const paths = try collectPaths(req.hidden(true).gitignore(true).skipGit(true), &err_info);
    defer freePaths(testing.allocator, paths);
    try testing.expect(!containsPath(paths, "root-only.txt"));
    try testing.expect(containsPath(paths, "sub/root-only.txt"));
}

test "glob filter via WalkFilter matches nested files" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.mkdir("src/nested");
    try fs.write("lib.rs", "x");
    try fs.write("src/lib.rs", "x");
    try fs.write("src/nested/lib.rs", "x");
    try fs.write("src/lib.ts", "x");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var err_info = WalkErrInfo{};
    defer err_info.deinit(testing.allocator);

    var set = glob.GlobSet.init(testing.allocator);
    defer set.deinit();
    try set.add("**/*.rs");
    var req = try WalkRequest.init(testing.allocator, fs.root);
    defer req.deinit();
    const paths = try collectPaths(req.hidden(true).gitignore(true).skipGit(true).withFilter(WalkFilter.filesOnly().globFilter(set)), &err_info);
    defer freePaths(testing.allocator, paths);
    try testing.expectEqual(@as(usize, 3), paths.len);
    try testing.expect(containsPath(paths, "lib.rs"));
    try testing.expect(containsPath(paths, "src/lib.rs"));
    try testing.expect(containsPath(paths, "src/nested/lib.rs"));
}

test "follow links walks symlinked directory, never follows by default" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.mkdir("target");
    try fs.write("target/linked.txt", "x");
    try fs.symlink("target", "link");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var err_info = WalkErrInfo{};
    defer err_info.deinit(testing.allocator);

    var req = try WalkRequest.init(testing.allocator, fs.root);
    defer req.deinit();
    const paths = try collectPaths(req.hidden(true).gitignore(false).skipGit(true), &err_info);
    defer freePaths(testing.allocator, paths);
    try testing.expect(containsPath(paths, "link"));
    try testing.expect(!containsPath(paths, "link/linked.txt"));

    var req2 = try WalkRequest.init(testing.allocator, fs.root);
    defer req2.deinit();
    const followed = try collectPaths(req2.hidden(true).gitignore(false).skipGit(true).followLinks(.always), &err_info);
    defer freePaths(testing.allocator, followed);
    try testing.expect(containsPath(followed, "link/linked.txt"));
}

test "follow links detects symlink cycles" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.mkdir("dir");
    try fs.write("dir/file.txt", "x");
    try fs.symlink("..", "dir/loop");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var err_info = WalkErrInfo{};
    defer err_info.deinit(testing.allocator);

    var req = try WalkRequest.init(testing.allocator, fs.root);
    defer req.deinit();
    // Must terminate (skip_skippable swallows the loop error).
    const paths = try collectPaths(req.hidden(true).gitignore(false).skipGit(true).followLinks(.always).directoryErrors(.skip_skippable), &err_info);
    defer freePaths(testing.allocator, paths);
    try testing.expect(containsPath(paths, "dir/file.txt"));
}

test "symlink to file classified as file when followed" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.write("real.txt", "x");
    try fs.symlink("real.txt", "alias.txt");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var err_info = WalkErrInfo{};
    defer err_info.deinit(testing.allocator);

    var req = try WalkRequest.init(testing.allocator, fs.root);
    defer req.deinit();
    var outcome = try req.hidden(true).gitignore(false).skipGit(true).followLinks(.always).collect(&err_info);
    defer outcome.deinit(testing.allocator);
    for (outcome.entries) |e| {
        if (std.mem.eql(u8, e.path, "alias.txt")) {
            try testing.expect(e.isFile());
        }
    }
}

test "resolve search path rejects non-directory" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.write("file.txt", "x");
    const file_path = try fs.join(testing.allocator, "file.txt");
    defer testing.allocator.free(file_path);
    var err_info = WalkErrInfo{};
    defer err_info.deinit(testing.allocator);
    try testing.expectError(error.walk_invalid_data, resolveSearchPath(testing.allocator, file_path, &err_info));
    try testing.expect(err_info.kind == .invalid_data);
}

test "classify file type" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.write("file.txt", "abc");
    const f = try fs.join(testing.allocator, "file.txt");
    defer testing.allocator.free(f);
    const c = classifyFileType(f).?;
    try testing.expect(c.file_type == .file);
    try testing.expect(c.size.? == 3);
    try testing.expect(c.mtime != null);
}

test "mtime ranking sorts most recent first" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.write("old.txt", "x");
    var sleep_req = linux.timespec{ .sec = 0, .nsec = 10 * 1_000_000 };
    _ = linux.nanosleep(&sleep_req, null);
    try fs.write("new.txt", "x");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var err_info = WalkErrInfo{};
    defer err_info.deinit(testing.allocator);

    var req = try WalkRequest.init(testing.allocator, fs.root);
    defer req.deinit();
    var outcome = try req.hidden(true).gitignore(false).skipGit(true).collectRanked(.mtime_desc_path_asc, 10, &err_info);
    defer outcome.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), outcome.entries.len);
    try testing.expectEqualStrings("new.txt", outcome.entries[0].path);
}

test "cache serves second scan and invalidate clears it" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.write("a.txt", "x");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var err_info = WalkErrInfo{};
    defer err_info.deinit(testing.allocator);

    var req = try WalkRequest.init(testing.allocator, fs.root);
    defer req.deinit();
    var o1 = try req.hidden(true).gitignore(false).skipGit(true).cache(true).collect(&err_info);
    defer o1.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), o1.entries.len);
    try testing.expect(o1.backend == .fresh);

    var o2 = try req.hidden(true).gitignore(false).skipGit(true).cache(true).collect(&err_info);
    defer o2.deinit(testing.allocator);
    // Second scan must be served from the cache. (cache_age_ms can be 0 for
    // same-millisecond hits, matching pi-walker's `as_millis` truncation;
    // the authoritative signal is the backend/from_cache flag.)
    try testing.expect(o2.backend == .cached);

    invalidatePath(fs.root);
    var o3 = try req.hidden(true).gitignore(false).skipGit(true).cache(true).collect(&err_info);
    defer o3.deinit(testing.allocator);
    try testing.expect(o3.backend == .fresh);
}

test "node_modules pruned unless mentioned" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.mkdir("node_modules/pkg");
    try fs.write("node_modules/pkg/index.js", "x");
    try fs.write("real.txt", "x");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var err_info = WalkErrInfo{};
    defer err_info.deinit(testing.allocator);

    var req = try WalkRequest.init(testing.allocator, fs.root);
    defer req.deinit();
    const paths = try collectPaths(req.hidden(true).gitignore(false).skipGit(true).skipNodeModules(true), &err_info);
    defer freePaths(testing.allocator, paths);
    try testing.expect(!containsPath(paths, "node_modules"));
    try testing.expect(containsPath(paths, "real.txt"));
}

test "emit root yields depth-0 entry" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.write("a.txt", "x");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var err_info = WalkErrInfo{};
    defer err_info.deinit(testing.allocator);

    var req = try WalkRequest.init(testing.allocator, fs.root);
    defer req.deinit();
    var outcome = try req.hidden(true).gitignore(false).skipGit(true).emitRoot(true).depth(0, 10).collect(&err_info);
    defer outcome.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), outcome.entries.len);
    try testing.expectEqualStrings("", outcome.entries[0].path);
    try testing.expectEqual(@as(usize, 0), outcome.entries[0].depth());
}
