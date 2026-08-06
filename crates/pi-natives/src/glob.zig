//! Filesystem discovery with glob patterns, ignore semantics, and shared
//! scan caching (Zig port of `glob.rs`).
//!
//! # Overview
//! Resolves a search root, scans entries via `walker.zig`, applies glob
//! matching plus optional file-type filtering, and optionally streams each
//! accepted match through a thread-safe-function callback.
//!
//! The walker always skips `.git`, and skips `node_modules` unless the
//! pattern mentions them (or `includeNodeModules` is set).
//!
//! # Cancellation
//! `timeoutMs` and an AbortSignal are honored via a shared `CancelState`:
//! the main thread installs an `onabort` handler on the signal (napi-rs
//! parity — an already-aborted signal is NOT checked synchronously), the
//! worker checks the flag plus the deadline in a walk heartbeat, and the
//! promise rejects with `Aborted: Timeout` / `Aborted: Signal` (matching
//! the Rust addon's rejection messages).
//!
//! # Streaming
//! `onMatch` fires as `(null, GlobMatch)` on the JS thread, mirroring
//! napi-rs's error-first tsfn convention (see `pty.zig`). Matches are
//! emitted after collection, from the worker thread, with the same
//! `GlobMatch` shape as `result.matches`.

const std = @import("std");
const napi = @import("napi.zig");
const task = @import("task.zig");
const walker = @import("walker.zig");
const globmatcher = @import("globmatcher.zig");
const iofs = @import("iofs.zig");

const c_alloc = std.heap.c_allocator;

// ───────────────────────────────────────────────────────────────────────────
// Cancellation — deadline + AbortSignal flag shared with the JS abort event
// (same design as pty.zig; the reason values mirror pi-shell's AbortReason)
// ───────────────────────────────────────────────────────────────────────────

const REASON_NONE: u8 = 0;
const REASON_TIMEOUT: u8 = 2; // AbortReason::Timeout
const REASON_SIGNAL: u8 = 3; // AbortReason::Signal

/// Shared cancel flag. `reason` is written on the main thread (abort
/// listener) and read by the worker via the atomic; the deadline is checked
/// by the worker. Ref accounting is main-thread-only:
/// - one worker ref, released in `Args.deinit` (always runs);
/// - one listener ref when the `onabort` handler is attached, released by
///   `complete` (which detaches the handler) or by the abort callback
///   itself — exactly one of them, so the state is freed exactly once and
///   never while a handler could still fire.
const CancelState = struct {
    refs: u32 = 1,
    listener_released: bool = false,
    reason: std.atomic.Value(u8) = .init(REASON_NONE),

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

/// `onabort` handler installed on the caller's AbortSignal. The JS engine
/// invokes this on the main thread when the signal fires (napi-rs's
/// AbortSignal::on_abort registers the same IDL event).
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

fn nowNs() i128 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);
}

const linux = std.os.linux;

// ───────────────────────────────────────────────────────────────────────────
// Args / result
// ───────────────────────────────────────────────────────────────────────────

/// Per-call options, built on the main thread and owned by the async work.
const Args = struct {
    /// Raw search path input (owned).
    path: []const u8,
    /// Trimmed glob pattern; `"*"` when empty (owned).
    pattern: []const u8,
    recursive: bool,
    include_hidden: bool,
    file_type_filter: ?iofs.FileType,
    max_results: usize,
    use_gitignore: bool,
    mentions_node_modules: bool,
    sort_by_mtime: bool,
    cache: bool,
    /// Monotonic deadline, null when no timeout.
    deadline_ns: ?i128,
    cancel_state: *CancelState,
    on_match_tsfn: ?napi.napi_threadsafe_function,
    /// Env-owned AbortSignal handles; cleaned up in `complete` (which has
    /// the env), copied into the execute result so it runs on reject paths.
    signal_ref: ?napi.napi_ref = null,
    listener_attached: bool = false,

    pub fn deinit(self: *const Args, alloc: std.mem.Allocator) void {
        if (self.on_match_tsfn) |tsfn| _ = napi.napi_release_threadsafe_function(tsfn, .release);
        self.cancel_state.releaseWorker();
        alloc.free(self.path);
        alloc.free(self.pattern);
    }
};

/// Execute result: the matches payload plus env-owned cleanup handles and
/// an optional rejection message. `complete` decides resolve vs reject;
/// rejection messages are produced on the worker (exact text, e.g.
/// `Aborted: Timeout`) so `task.runAsyncSettle` can reject with them.
const GlobResult = struct {
    matches: []iofs.GlobMatch = &.{},
    total_matches: u32 = 0,
    /// Owned rejection message; when set, the promise rejects with it
    /// instead of resolving. Freed by `deinit`.
    reject_message: ?[]const u8 = null,
    /// Borrowed from `Args` for the env-only cleanup in `complete`.
    signal_ref: ?napi.napi_ref = null,
    listener_attached: bool = false,
    cancel_state: ?*CancelState = null,

    pub fn deinit(self: *const GlobResult, alloc: std.mem.Allocator) void {
        for (self.matches) |*m| m.deinit(alloc);
        alloc.free(self.matches);
        if (self.reject_message) |msg| alloc.free(msg);
    }
};

// ───────────────────────────────────────────────────────────────────────────
// Helpers
// ───────────────────────────────────────────────────────────────────────────

fn getProp(env: napi.napi_env, obj: napi.napi_value, name: [*:0]const u8) !napi.napi_value {
    var v: napi.napi_value = undefined;
    try napi.check(env, napi.napi_get_named_property(env, obj, name, &v));
    return v;
}

fn isNullOrUndefined(env: napi.napi_env, v: napi.napi_value) bool {
    var t: napi.napi_valuetype = undefined;
    if (napi.napi_typeof(env, v, &t) != .ok) return true;
    return t == .null or t == .undefined;
}

/// Throw a generic JS `Error` with a dynamically formatted message (the
/// task.zig rejection path builds errors the same way). Returns `error.Thrown`.
fn throwDynamic(env: napi.napi_env, alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) anyerror {
    const msg = try std.fmt.allocPrint(alloc, fmt, args);
    defer alloc.free(msg);
    const msg_v = try napi.createString(env, msg);
    var err_v: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_error(env, null, msg_v, &err_v));
    _ = napi.napi_throw(env, err_v);
    return error.Thrown;
}

fn optBool(env: napi.napi_env, options: napi.napi_value, name: [*:0]const u8) anyerror!?bool {
    const v = try getProp(env, options, name);
    if (isNullOrUndefined(env, v)) return null;
    var t: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, v, &t));
    if (t != .boolean) {
        _ = napi.napi_throw_type_error(env, null, "expected boolean");
        return error.Thrown;
    }
    return try napi.getBool(env, v);
}

fn optU32(env: napi.napi_env, options: napi.napi_value, name: [*:0]const u8) anyerror!?u32 {
    const v = try getProp(env, options, name);
    if (isNullOrUndefined(env, v)) return null;
    var t: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, v, &t));
    if (t != .number) {
        _ = napi.napi_throw_type_error(env, null, "expected number");
        return error.Thrown;
    }
    return try napi.getU32(env, v);
}

/// Resolve a symlink's TARGET type (port of
/// `glob.rs::resolve_symlink_target_type`): follows the link like
/// `std::fs::metadata` does. Returns null for broken links and special
/// files.
fn resolveSymlinkTargetType(root: []const u8, relative: []const u8) ?iofs.FileType {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (root.len + 1 + relative.len >= buf.len) return null;
    @memcpy(buf[0..root.len], root);
    buf[root.len] = '/';
    @memcpy(buf[root.len + 1 .. root.len + 1 + relative.len], relative);
    const st = followStat(buf[0 .. root.len + 1 + relative.len]) catch return null;
    return switch (st.kind) {
        .dir => .dir,
        .file => .file,
        .symlink => null, // a following stat never reports symlink
    };
}

/// stat(2)-equivalent that follows symlinks (used for symlink target
/// classification; the walker's own statx helper uses NOFOLLOW).
fn followStat(path: []const u8) !struct { kind: walker.FileType } {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPath(path, &path_buf) catch return error.NameTooLong;
    var st = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(linux.AT.FDCWD, pz, linux.AT.NO_AUTOMOUNT, linux.STATX{ .TYPE = true }, &st);
    if (linux.errno(rc) != .SUCCESS) return error.StatFailed;
    const kind = switch (st.mode & linux.S.IFMT) {
        linux.S.IFREG => walker.FileType.file,
        linux.S.IFDIR => walker.FileType.dir,
        else => walker.FileType.symlink,
    };
    return .{ .kind = kind };
}

fn posixPath(path: []const u8, buf: []u8) error{NameTooLong}![:0]u8 {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.NameTooLong;
    if (path.len + 1 > buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf[0..path.len :0];
}

/// IEEE-754 total-order comparison (equivalent to Rust `f64::total_cmp`).
fn f64TotalCmp(a: f64, b: f64) std.math.Order {
    var ai: u64 = @bitCast(a);
    var bi: u64 = @bitCast(b);
    if (ai & 0x8000000000000000 != 0) ai = ~ai else ai |= 0x8000000000000000;
    if (bi & 0x8000000000000000 != 0) bi = ~bi else bi |= 0x8000000000000000;
    return std.math.order(ai, bi);
}

/// Sort comparator for the mtime-desc, path-asc ranking (port of
/// `glob.rs::compare_matches_by_rank`; missing mtimes rank as 0.0).
fn compareMatchesByRank(_: void, a: iofs.GlobMatch, b: iofs.GlobMatch) bool {
    const mtime_order = f64TotalCmp(b.mtime orelse 0.0, a.mtime orelse 0.0);
    if (mtime_order != .eq) return mtime_order == .lt;
    return std.mem.lessThan(u8, a.path, b.path);
}

/// Apply the optional file-type filter; returns the effective type for
/// accepted entries (symlinks match file/dir filters via their target type)
/// and null for rejected entries (port of `glob.rs::apply_file_type_filter`).
fn applyFileTypeFilter(root: []const u8, entry: *const iofs.GlobMatch, filter: ?iofs.FileType) ?iofs.FileType {
    const f = filter orelse return entry.file_type;
    if (entry.file_type == f) return entry.file_type;
    if (entry.file_type != .symlink) return null;
    switch (f) {
        .file, .dir => {
            const resolved = resolveSymlinkTargetType(root, entry.path) orelse return null;
            if (resolved == f) return resolved;
            return null;
        },
        .symlink => return null,
    }
}

// ───────────────────────────────────────────────────────────────────────────
// Streaming (thread-safe function)
// ───────────────────────────────────────────────────────────────────────────

/// One queued match: owned copy handed to the JS thread, freed in the
/// call_js callback after the object is built.
const StreamBox = struct { match: iofs.GlobMatch };

fn onMatchCallJs(env: napi.napi_env, js_callback: napi.napi_value, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
    if (@intFromPtr(env) == 0 or js_callback == null) return; // host is shutting down; the box leaks with it
    const box: *StreamBox = @ptrCast(@alignCast(data orelse return));
    defer {
        box.match.deinit(c_alloc);
        c_alloc.destroy(box);
    }
    const match_v = iofs.matchToJs(env, &box.match) catch return;
    var null_v: napi.napi_value = undefined;
    if (napi.napi_get_null(env, &null_v) != .ok) return;
    var recv: napi.napi_value = undefined;
    if (napi.napi_get_undefined(env, &recv) != .ok) return;
    var args = [_]napi.napi_value{ null_v, match_v };
    var ret: napi.napi_value = undefined;
    _ = napi.napi_call_function(env, recv, js_callback, args.len, &args, &ret);
}

/// Worker-side emission: box a copy of `match` and post it to the JS thread
/// (nonblocking, mirroring `ThreadsafeFunctionCallMode::NonBlocking`).
fn streamMatch(args: *const Args, match: *const iofs.GlobMatch) void {
    const tsfn = args.on_match_tsfn orelse return;
    const box = c_alloc.create(StreamBox) catch return;
    const path_dupe = c_alloc.dupe(u8, match.path) catch {
        c_alloc.destroy(box);
        return;
    };
    box.* = .{ .match = .{ .path = path_dupe, .file_type = match.file_type, .mtime = match.mtime, .size = match.size } };
    if (napi.napi_call_threadsafe_function(tsfn, @ptrCast(box), .nonblocking) != .ok) {
        c_alloc.free(path_dupe);
        c_alloc.destroy(box);
    }
}

// ───────────────────────────────────────────────────────────────────────────
// Build (main thread)
// ───────────────────────────────────────────────────────────────────────────

fn buildGlobArgs(env: napi.napi_env, info: napi.napi_callback_info, alloc: std.mem.Allocator) anyerror!Args {
    var argv: [2]napi.napi_value = undefined;
    var argc: usize = 2;
    try napi.check(env, napi.napi_get_cb_info(env, info, &argc, &argv, null, null));
    if (argc < 1) {
        _ = napi.napi_throw_type_error(env, null, "too few arguments");
        return error.Thrown;
    }
    const options = argv[0];
    var ot: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, options, &ot));
    if (ot != .object) {
        _ = napi.napi_throw_type_error(env, null, "expected options object");
        return error.Thrown;
    }

    // -- required fields (napi-rs "Missing field" errors) --
    const pattern_v = try getProp(env, options, "pattern");
    if (isNullOrUndefined(env, pattern_v)) {
        _ = napi.napi_throw_error(env, null, "Missing field `pattern`");
        return error.Thrown;
    }
    const pattern_raw = try napi.getString(env, pattern_v, alloc);
    errdefer alloc.free(pattern_raw);
    const trimmed = std.mem.trim(u8, pattern_raw, " \t\r\n\x0b\x0c");
    const pattern = if (trimmed.len == 0) try alloc.dupe(u8, "*") else try alloc.dupe(u8, trimmed);
    errdefer alloc.free(pattern);

    const path_v = try getProp(env, options, "path");
    if (isNullOrUndefined(env, path_v)) {
        _ = napi.napi_throw_error(env, null, "Missing field `path`");
        return error.Thrown;
    }
    const path = try napi.getString(env, path_v, alloc);
    errdefer alloc.free(path);

    // -- optional fields --
    const recursive = (try optBool(env, options, "recursive")) orelse true;
    const include_hidden = (try optBool(env, options, "hidden")) orelse false;
    const use_gitignore = (try optBool(env, options, "gitignore")) orelse true;
    const sort_by_mtime = (try optBool(env, options, "sortByMtime")) orelse false;
    const cache = (try optBool(env, options, "cache")) orelse false;
    const include_node_modules = try optBool(env, options, "includeNodeModules");
    const mentions_node_modules = if (include_node_modules) |v| v else std.mem.indexOf(u8, pattern, "node_modules") != null;
    const max_results_v = try optU32(env, options, "maxResults");
    const max_results: usize = if (max_results_v) |v| v else std.math.maxInt(usize);
    const timeout_ms = try optU32(env, options, "timeoutMs");

    const file_type_filter = blk: {
        const v = try getProp(env, options, "fileType");
        if (isNullOrUndefined(env, v)) break :blk null;
        var t: napi.napi_valuetype = undefined;
        try napi.check(env, napi.napi_typeof(env, v, &t));
        if (t != .number) {
            _ = napi.napi_throw_type_error(env, null, "expected number");
            return error.Thrown;
        }
        const ft = try napi.getInt32(env, v);
        if (ft < 1 or ft > 3) {
            return throwDynamic(env, alloc, "value `{d}` does not match any variant of enum `FileType` on GlobOptions.fileType", .{ft});
        }
        break :blk @as(iofs.FileType, @enumFromInt(ft));
    };

    // -- onMatch (optional streaming callback) --
    var on_match_tsfn: ?napi.napi_threadsafe_function = null;
    if (argc >= 2) {
        var cb_t: napi.napi_valuetype = undefined;
        try napi.check(env, napi.napi_typeof(env, argv[1], &cb_t));
        if (cb_t == .function) {
            var name_v: napi.napi_value = undefined;
            try napi.check(env, napi.napi_create_string_utf8(env, "pi_natives_glob_onmatch", "pi_natives_glob_onmatch".len, &name_v));
            var tsfn: napi.napi_threadsafe_function = undefined;
            try napi.check(env, napi.napi_create_threadsafe_function(env, argv[1], null, name_v, 0, 1, null, null, null, onMatchCallJs, &tsfn));
            on_match_tsfn = tsfn;
        } else if (!isNullOrUndefined(env, argv[1])) {
            _ = napi.napi_throw_type_error(env, null, "expected function");
            return error.Thrown;
        }
    }

    // -- cancellation state + AbortSignal listener --
    const cancel_state = c_alloc.create(CancelState) catch {
        _ = napi.napi_throw_error(env, null, "out of memory");
        return error.OutOfMemory;
    };
    cancel_state.* = .{};
    var signal_ref: ?napi.napi_ref = null;
    var listener_attached = false;
    errdefer {
        if (signal_ref) |ref| {
            if (listener_attached) {
                var sv: napi.napi_value = undefined;
                if (napi.napi_get_reference_value(env, ref, &sv) == .ok) {
                    var und: napi.napi_value = undefined;
                    if (napi.napi_get_undefined(env, &und) == .ok) {
                        _ = napi.napi_set_named_property(env, sv, "onabort", und);
                    }
                }
                cancel_state.releaseListener();
            }
            _ = napi.napi_delete_reference(env, ref);
        }
        if (on_match_tsfn) |tsfn| _ = napi.napi_release_threadsafe_function(tsfn, .release);
        cancel_state.releaseWorker();
    }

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

    const deadline_ns: ?i128 = if (timeout_ms) |ms| nowNs() + @as(i128, ms) * std.time.ns_per_ms else null;

    return .{
        .path = path,
        .pattern = pattern,
        .recursive = recursive,
        .include_hidden = include_hidden,
        .file_type_filter = file_type_filter,
        .max_results = max_results,
        .use_gitignore = use_gitignore,
        .mentions_node_modules = mentions_node_modules,
        .sort_by_mtime = sort_by_mtime,
        .cache = cache,
        .deadline_ns = deadline_ns,
        .cancel_state = cancel_state,
        .on_match_tsfn = on_match_tsfn,
        .signal_ref = signal_ref,
        .listener_attached = listener_attached,
    };
}

// ───────────────────────────────────────────────────────────────────────────
// Execute (worker thread)
// ───────────────────────────────────────────────────────────────────────────

/// Walk heartbeat: cooperatively cancel on signal or deadline expiry.
/// Wired into the walker via `Heartbeat.ctx` → `*const Args`.
fn cancelHeartbeat(ctx: ?*anyopaque) anyerror!void {
    const args: *const Args = @ptrCast(@alignCast(ctx orelse return));
    if (args.cancel_state.reason.load(.acquire) != REASON_NONE) return error.Cancelled;
    if (args.deadline_ns) |d| {
        if (nowNs() >= d) return error.Cancelled;
    }
}

/// Rejection message for a cancelled walk (mirrors the pi-shell heartbeat
/// messages surfaced by the Rust addon: flag first, then deadline).
fn cancelMessage(alloc: std.mem.Allocator, args: *const Args) ![]const u8 {
    if (args.cancel_state.reason.load(.acquire) != REASON_NONE) {
        return std.fmt.allocPrint(alloc, "Aborted: Signal", .{});
    }
    return std.fmt.allocPrint(alloc, "Aborted: Timeout", .{});
}

fn executeGlob(alloc: std.mem.Allocator, args: *const Args) anyerror!GlobResult {
    var err_info: walker.WalkErrInfo = .{};
    defer err_info.deinit(alloc);

    // 1. Resolve the search root (canonical directory; rejects when the
    //    path does not exist or is not a directory).
    const root = walker.resolveSearchPath(alloc, args.path, &err_info) catch |e| {
        if (e == error.walk_invalid_data) {
            return .{ .reject_message = try iofs.invalidDataMsg(alloc, &err_info) };
        }
        return e;
    };
    defer alloc.free(root);

    // 2. Normalize the pattern (`**/` prefix when recursive and simple) and
    //    bound the walk depth for non-recursive patterns.
    const walk_pattern = try globmatcher.buildGlobPattern(alloc, args.pattern, args.recursive);
    defer alloc.free(walk_pattern);
    const depth_bound = globmatcher.walkDepthBound(walk_pattern);

    // 3. Compile the glob set (invalid patterns reject here).
    var set = globmatcher.GlobSet.init(alloc);
    set.add(walk_pattern) catch |e| {
        set.deinit();
        return .{ .reject_message = try std.fmt.allocPrint(alloc, "Invalid glob pattern: {s}", .{@errorName(e)}) };
    };

    // 4. `maxResults: 0` short-circuits (after pattern validation, before
    //    the set is handed to the request).
    if (args.max_results == 0) {
        set.deinit();
        return .{};
    }

    var request = walker.WalkRequest.init(alloc, root) catch {
        set.deinit();
        return error.OutOfMemory;
    };
    defer request.deinit();

    // 5. Build the walk request (mirrors the Rust builder chain).
    const mentions = args.mentions_node_modules;
    const detail: walker.WalkDetail = if (args.sort_by_mtime) .full else .minimal;
    request = request
        .hidden(args.include_hidden)
        .gitignore(args.use_gitignore)
        .skipGit(true)
        .skipNodeModules(!mentions)
        .followLinks(.never)
        .detail(detail)
        .order(.path)
        .emitRoot(false)
        .depth(1, depth_bound)
        .directoryErrors(.skip_skippable)
        .cache(args.cache)
        .withFilter(walker.WalkFilter.all().globFilter(set).nodeModulesUnlessMentioned(mentions));

    var matches = std.ArrayListUnmanaged(iofs.GlobMatch).empty;
    defer matches.deinit(alloc);
    const heartbeat = walker.Heartbeat{ .ctx = @ptrCast(@constCast(args)), .callback = cancelHeartbeat };

    if (args.sort_by_mtime and args.file_type_filter == null) {
        // Walker-ranked mode: rank by mtime desc (path asc) with the limit
        // applied by the walker.
        var outcome = request.collectRankedWithHeartbeat(.mtime_desc_path_asc, args.max_results, heartbeat, &err_info) catch |e| {
            return mapWalkError(alloc, args, e, &err_info) catch return error.OutOfMemory;
        };
        defer outcome.deinit(alloc);
        const entries = outcome.entries;
        outcome.entries = &.{}; // paths move into `matches`
        defer alloc.free(entries);
        for (entries) |entry| {
            try matches.append(alloc, iofs.matchFromEntry(entry));
        }
    } else {
        if (!args.sort_by_mtime and args.file_type_filter == null) {
            request = request.withLimit(args.max_results);
        }
        var outcome = request.collectWithHeartbeat(heartbeat, &err_info) catch |e| {
            return mapWalkError(alloc, args, e, &err_info) catch return error.OutOfMemory;
        };
        defer outcome.deinit(alloc);
        const entries = outcome.entries;
        outcome.entries = &.{};
        defer alloc.free(entries);
        for (entries) |entry| {
            cancelHeartbeat(@ptrCast(@constCast(args))) catch |e| {
                return mapWalkError(alloc, args, e, &err_info) catch return error.OutOfMemory;
            };
            var matched = iofs.matchFromEntry(entry);
            const effective = applyFileTypeFilter(root, &matched, args.file_type_filter) orelse {
                matched.deinit(alloc);
                continue;
            };
            matched.file_type = effective;
            try matches.append(alloc, matched);
            if (!args.sort_by_mtime and matches.items.len >= args.max_results) break;
        }
    }

    // 6. Sorting mode: rank by mtime desc, then truncate to maxResults.
    if (args.sort_by_mtime) {
        std.mem.sort(iofs.GlobMatch, matches.items, {}, compareMatchesByRank);
        if (matches.items.len > args.max_results) {
            for (matches.items[args.max_results..]) |*m| m.deinit(alloc);
            matches.shrinkRetainingCapacity(args.max_results);
        }
    }

    // 7. Stream each accepted match (after collection, like the Rust port).
    if (args.on_match_tsfn != null) {
        for (matches.items) |*m| streamMatch(args, m);
    }

    const total_matches: u32 = @intCast(@min(matches.items.len, std.math.maxInt(u32)));
    return .{
        .matches = try matches.toOwnedSlice(alloc),
        .total_matches = total_matches,
        .signal_ref = args.signal_ref,
        .listener_attached = args.listener_attached,
        .cancel_state = args.cancel_state,
    };
}

/// Map a walker failure to a rejection message (port of
/// `iofs::map_walker_error`): interrupts carry the cancel reason, invalid
/// data carries the walker's path/message detail.
fn mapWalkError(alloc: std.mem.Allocator, args: *const Args, err: anyerror, err_info: *const walker.WalkErrInfo) !GlobResult {
    if (err == error.walk_interrupted or err == error.Cancelled) {
        return .{ .reject_message = try cancelMessage(alloc, args) };
    }
    return .{ .reject_message = try iofs.invalidDataMsg(alloc, err_info) };
}

// ───────────────────────────────────────────────────────────────────────────
// Complete (main thread)
// ───────────────────────────────────────────────────────────────────────────

fn completeGlob(env: napi.napi_env, result: *GlobResult) anyerror!task.Settle {
    // Env-only cleanup: detach the abort listener, release its ref on the
    // cancel state, and drop the signal reference. Runs on every path
    // (resolve or reject) because `complete` always executes.
    if (result.signal_ref) |ref| {
        if (result.listener_attached) {
            var sv: napi.napi_value = undefined;
            if (napi.napi_get_reference_value(env, ref, &sv) == .ok) {
                var und: napi.napi_value = undefined;
                if (napi.napi_get_undefined(env, &und) == .ok) {
                    _ = napi.napi_set_named_property(env, sv, "onabort", und);
                }
            }
            if (result.cancel_state) |cs| cs.releaseListener();
        }
        _ = napi.napi_delete_reference(env, ref);
    }
    if (result.reject_message) |msg| {
        result.reject_message = null; // ownership transfers to the machinery
        return .{ .reject = msg };
    }
    return .{ .resolve = try iofs.globResultToJs(env, result.matches, result.total_matches) };
}

// ───────────────────────────────────────────────────────────────────────────
// Export
// ───────────────────────────────────────────────────────────────────────────

/// Find filesystem entries matching a glob pattern (port of `glob.rs::glob`).
///
/// `glob(options, onMatch?)` — resolves the search root, scans entries,
/// applies glob and optional file-type filters, and optionally streams each
/// accepted match through `onMatch` as `(null, GlobMatch)`. Rejects with a
/// JS `Error` when the search path cannot be resolved, the path is not a
/// directory, the glob pattern is invalid, or cancellation/timeout is
/// triggered.
pub fn glob(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return task.runAsyncSettle(env, info, Args, GlobResult, buildGlobArgs, executeGlob, completeGlob);
}

// ═══════════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════════

const testing = std.testing;

/// Test-only stubs for the two thread-safe-function externs the worker path
/// can reach (guarded: the tests never actually invoke them — `onMatch` is
/// always null and `on_match_tsfn` is never set — but the linker needs the
/// symbols for `zig test`). The addon build does not define `is_test`, so
/// the real externs resolve at dlopen time there.
const builtin = @import("builtin");
comptime {
    if (builtin.is_test) {
        @export(&testTsfnRelease, .{ .name = "napi_release_threadsafe_function" });
        @export(&testTsfnCall, .{ .name = "napi_call_threadsafe_function" });
    }
}

fn testTsfnRelease(_: napi.napi_threadsafe_function, _: napi.napi_threadsafe_function_release_mode) callconv(.c) napi.napi_status {
    return .ok;
}

fn testTsfnCall(_: napi.napi_threadsafe_function, _: ?*anyopaque, _: napi.napi_threadsafe_function_call_mode) callconv(.c) napi.napi_status {
    return .ok;
}

/// Minimal filesystem harness (raw syscalls, like the walker's TestFs —
/// the 0.16 std.Io API is not suitable for a pure-module test root).
const TestFs = struct {
    root: []u8,
    alloc: std.mem.Allocator,

    fn init(alloc: std.mem.Allocator) !TestFs {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "/tmp/pi-glob-test-{d}-{d}", .{ linux.getpid(), nowNs() });
        try makeDirRecursive(name);
        return .{ .root = try alloc.dupe(u8, name), .alloc = alloc };
    }

    fn deinit(self: *TestFs) void {
        deleteTree(self.root);
        self.alloc.free(self.root);
    }

    fn write(self: *TestFs, rel: []const u8, data: []const u8) !void {
        const path = try joinPath(self.alloc, &.{ self.root, rel });
        defer self.alloc.free(path);
        try writeFile(path, data);
    }

    fn mkdir(self: *TestFs, rel: []const u8) !void {
        const path = try joinPath(self.alloc, &.{ self.root, rel });
        defer self.alloc.free(path);
        try makeDirRecursive(path);
    }

    fn symlink(self: *TestFs, target_rel: []const u8, link_rel: []const u8) !void {
        const target = try joinPath(self.alloc, &.{ self.root, target_rel });
        defer self.alloc.free(target);
        const link = try joinPath(self.alloc, &.{ self.root, link_rel });
        defer self.alloc.free(link);
        try makeSymlink(target, link);
    }

    /// Set the mtime (seconds since epoch) of a file.
    fn setMtime(self: *TestFs, rel: []const u8, secs: i64) !void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try joinPath(self.alloc, &.{ self.root, rel });
        defer self.alloc.free(path);
        const pz = posixPath(path, &buf) catch return error.NameTooLong;
        const times = [2]linux.timespec{ .{ .sec = secs, .nsec = 0 }, .{ .sec = secs, .nsec = 0 } };
        const rc = linux.utimensat(linux.AT.FDCWD, pz, &times, 0);
        if (linux.errno(rc) != .SUCCESS) return error.UtimensFailed;
    }
};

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

fn makeDirRecursive(path: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPath(path, &buf) catch return error.NameTooLong;
    var pos: usize = 1; // skip leading '/'
    while (pos <= pz.len) : (pos += 1) {
        if (pos < pz.len and pz[pos] != '/') continue;
        const saved = pz[pos];
        pz[pos] = 0;
        const rc = linux.mkdirat(linux.AT.FDCWD, pz.ptr, 0o755);
        pz[pos] = saved;
        const err = linux.errno(rc);
        if (err != .SUCCESS and err != .EXIST) return error.MkdirFailed;
        if (pos == pz.len) break;
    }
}

fn writeFile(path: []const u8, data: []const u8) !void {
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

fn makeSymlink(target: []const u8, link: []const u8) !void {
    var tbuf: [std.fs.max_path_bytes]u8 = undefined;
    var lbuf: [std.fs.max_path_bytes]u8 = undefined;
    const tz = posixPath(target, &tbuf) catch return error.NameTooLong;
    const lz = posixPath(link, &lbuf) catch return error.NameTooLong;
    const rc = linux.symlinkat(tz, linux.AT.FDCWD, lz);
    if (linux.errno(rc) != .SUCCESS) return error.SymlinkFailed;
}

const DIRENT_NAME_OFFSET = @offsetOf(linux.dirent64, "name");
const DIRENT_RECLEN_OFFSET = @offsetOf(linux.dirent64, "reclen");
const DIRENT_TYPE_OFFSET = @offsetOf(linux.dirent64, "type");

fn sleepMs(ms: u64) void {
    const ts = linux.timespec{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * std.time.ns_per_ms),
    };
    _ = linux.nanosleep(&ts, null);
}

fn deleteTree(path: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPath(path, &buf) catch return;
    const fd = linux.openat(linux.AT.FDCWD, pz, linux.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    const err = linux.errno(fd);
    if (err != .SUCCESS) {
        _ = linux.unlinkat(linux.AT.FDCWD, pz, 0);
        return;
    }
    defer _ = linux.close(@intCast(fd));
    var dbuf: [65536]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(@intCast(fd), &dbuf, dbuf.len);
        const gerr = linux.errno(n);
        if (gerr != .SUCCESS or n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const reclen: u16 = @as(u16, dbuf[off + DIRENT_RECLEN_OFFSET]) | (@as(u16, dbuf[off + DIRENT_RECLEN_OFFSET + 1]) << 8);
            if (reclen < DIRENT_NAME_OFFSET or off + reclen > n) break;
            const d_type = dbuf[off + DIRENT_TYPE_OFFSET];
            const name = std.mem.sliceTo(dbuf[off + DIRENT_NAME_OFFSET .. off + reclen], 0);
            off += reclen;
            if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            const child = joinPath(std.heap.c_allocator, &.{ path, name }) catch continue;
            if (d_type == linux.DT.DIR) {
                deleteTree(child);
            } else {
                var cbuf: [std.fs.max_path_bytes]u8 = undefined;
                const cz = posixPath(child, &cbuf) catch {
                    std.heap.c_allocator.free(child);
                    continue;
                };
                _ = linux.unlinkat(linux.AT.FDCWD, cz, 0);
            }
            std.heap.c_allocator.free(child);
        }
    }
}

/// Run one glob synchronously inside a test: builds an Args (no tsfn, no
/// signal), runs the worker path, and returns the outcome.
fn runGlobForTest(alloc: std.mem.Allocator, root: []const u8, pattern: []const u8, opts: struct {
    recursive: bool = true,
    hidden: bool = false,
    file_type: ?iofs.FileType = null,
    max_results: usize = std.math.maxInt(usize),
    gitignore: bool = true,
    sort_by_mtime: bool = false,
    cache: bool = false,
    include_node_modules: bool = false,
}) !GlobResult {
    const cancel_state = c_alloc.create(CancelState) catch return error.OutOfMemory;
    cancel_state.* = .{};
    var args = Args{
        .path = try alloc.dupe(u8, root),
        .pattern = try alloc.dupe(u8, pattern),
        .recursive = opts.recursive,
        .include_hidden = opts.hidden,
        .file_type_filter = opts.file_type,
        .max_results = opts.max_results,
        .use_gitignore = opts.gitignore,
        .mentions_node_modules = opts.include_node_modules or std.mem.indexOf(u8, pattern, "node_modules") != null,
        .sort_by_mtime = opts.sort_by_mtime,
        .cache = opts.cache,
        .deadline_ns = null,
        .cancel_state = cancel_state,
        .on_match_tsfn = null,
    };
    defer args.deinit(alloc);
    return executeGlob(alloc, &args);
}

fn expectPaths(result: *const GlobResult, expected: []const []const u8) !void {
    try testing.expectEqual(@as(?[]const u8, null), result.reject_message);
    try testing.expectEqual(expected.len, result.matches.len);
    for (expected, 0..) |want, i| {
        try testing.expectEqualStrings(want, result.matches[i].path);
    }
}

test "simple patterns and recursion" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.write("top.txt", "top");
    try fs.mkdir("sub");
    try fs.write("sub/child.txt", "mid");
    try fs.write("sub/nested.rs", "nested");

    const r1 = try runGlobForTest(testing.allocator, fs.root, "*.txt", .{ .recursive = false });
    defer r1.deinit(testing.allocator);
    try expectPaths(&r1, &.{"top.txt"});
    try testing.expectEqual(@as(u32, 1), r1.total_matches);

    const r2 = try runGlobForTest(testing.allocator, fs.root, "*.txt", .{});
    defer r2.deinit(testing.allocator);
    try expectPaths(&r2, &.{ "sub/child.txt", "top.txt" });

    const r3 = try runGlobForTest(testing.allocator, fs.root, "**/*.rs", .{});
    defer r3.deinit(testing.allocator);
    try expectPaths(&r3, &.{"sub/nested.rs"});
}

test "depth-bounded patterns match at their exact depth" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.write("top.txt", "top");
    try fs.mkdir("deep/nested");
    try fs.write("deep/child.txt", "mid");
    try fs.write("deep/nested/leaf.txt", "leaf");

    const direct = try runGlobForTest(testing.allocator, fs.root, "*.txt", .{ .recursive = false });
    defer direct.deinit(testing.allocator);
    try expectPaths(&direct, &.{"top.txt"});

    const two_deep = try runGlobForTest(testing.allocator, fs.root, "deep/*.txt", .{ .recursive = false });
    defer two_deep.deinit(testing.allocator);
    try expectPaths(&two_deep, &.{"deep/child.txt"});

    const wildcard_dir = try runGlobForTest(testing.allocator, fs.root, "*/nested/leaf.txt", .{ .recursive = false });
    defer wildcard_dir.deinit(testing.allocator);
    try expectPaths(&wildcard_dir, &.{"deep/nested/leaf.txt"});

    const recursive = try runGlobForTest(testing.allocator, fs.root, "**/*.txt", .{ .recursive = false });
    defer recursive.deinit(testing.allocator);
    var sorted = [_][]const u8{ "deep/child.txt", "deep/nested/leaf.txt", "top.txt" };
    std.mem.sort([]const u8, &sorted, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    try expectPaths(&recursive, &sorted);
}

test "braces expand and unclosed braces are closed" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.write("a.rs", "x");
    try fs.write("b.py", "x");
    try fs.write("c.js", "x");

    const r = try runGlobForTest(testing.allocator, fs.root, "*.{rs,py}", .{ .recursive = false });
    defer r.deinit(testing.allocator);
    try expectPaths(&r, &.{ "a.rs", "b.py" });

    // `{a,b` → `{a,b}` (matches nothing here) — must not error.
    const r2 = try runGlobForTest(testing.allocator, fs.root, "{a,b", .{ .recursive = false });
    defer r2.deinit(testing.allocator);
    try expectPaths(&r2, &.{});
}

test "gitignore prunes ignored directory but keeps matching sibling" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.mkdir(".git");
    try fs.write(".gitignore", "ignored/\n");
    try fs.mkdir("ignored");
    try fs.write("ignored/drop.rs", "fn ignored() {}\n");
    try fs.write("kept.rs", "fn kept() {}\n");

    const r = try runGlobForTest(testing.allocator, fs.root, "*.rs", .{ .file_type = .file });
    defer r.deinit(testing.allocator);
    try expectPaths(&r, &.{"kept.rs"});
    try testing.expectEqual(@as(u32, 1), r.total_matches);
}

test "hidden files are excluded by default and included with hidden" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.write(".secret.txt", "s");
    try fs.write("visible.txt", "v");

    const r1 = try runGlobForTest(testing.allocator, fs.root, "*.txt", .{ .recursive = false });
    defer r1.deinit(testing.allocator);
    try expectPaths(&r1, &.{"visible.txt"});

    const r2 = try runGlobForTest(testing.allocator, fs.root, "*.txt", .{ .recursive = false, .hidden = true });
    defer r2.deinit(testing.allocator);
    try expectPaths(&r2, &.{ ".secret.txt", "visible.txt" });
}

test "fileType filtering and symlink target resolution" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.write("file.txt", "f");
    try fs.mkdir("dir");
    try fs.write("dir/inside.txt", "i");
    try fs.write("target.txt", "t");
    try fs.symlink("target.txt", "link.txt");
    try fs.symlink("dir", "linkdir");

    // No filter: symlinks reported as symlinks.
    const r0 = try runGlobForTest(testing.allocator, fs.root, "*", .{ .recursive = false, .hidden = true });
    defer r0.deinit(testing.allocator);
    var saw_link = false;
    for (r0.matches) |m| {
        if (std.mem.eql(u8, m.path, "link.txt")) {
            saw_link = true;
            try testing.expectEqual(iofs.FileType.symlink, m.file_type);
        }
    }
    try testing.expect(saw_link);

    // fileType=File: symlink-to-file matches with the RESOLVED type.
    const r1 = try runGlobForTest(testing.allocator, fs.root, "*", .{ .recursive = false, .file_type = .file });
    defer r1.deinit(testing.allocator);
    try expectPaths(&r1, &.{ "file.txt", "link.txt", "target.txt" });
    for (r1.matches) |m| {
        try testing.expectEqual(iofs.FileType.file, m.file_type);
    }

    // fileType=Dir: symlink-to-dir matches as a dir.
    const r2 = try runGlobForTest(testing.allocator, fs.root, "*", .{ .recursive = false, .file_type = .dir });
    defer r2.deinit(testing.allocator);
    try expectPaths(&r2, &.{ "dir", "linkdir" });

    // fileType=Symlink: only true symlinks.
    const r3 = try runGlobForTest(testing.allocator, fs.root, "*", .{ .recursive = false, .file_type = .symlink });
    defer r3.deinit(testing.allocator);
    try expectPaths(&r3, &.{ "link.txt", "linkdir" });
}

test "maxResults truncates and zero returns empty" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.write("a.txt", "a");
    try fs.write("b.txt", "b");
    try fs.write("c.txt", "c");

    const r1 = try runGlobForTest(testing.allocator, fs.root, "*.txt", .{ .recursive = false, .max_results = 2 });
    defer r1.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), r1.matches.len);
    try testing.expectEqual(@as(u32, 2), r1.total_matches);

    const r2 = try runGlobForTest(testing.allocator, fs.root, "*.txt", .{ .recursive = false, .max_results = 0 });
    defer r2.deinit(testing.allocator);
    try expectPaths(&r2, &.{});
    try testing.expectEqual(@as(u32, 0), r2.total_matches);
}

test "sortByMtime orders most recent first with path tiebreak" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.write("old.txt", "o");
    try fs.write("mid.txt", "m");
    try fs.write("new.txt", "n");
    try fs.setMtime("old.txt", 1_600_000_000);
    try fs.setMtime("mid.txt", 1_700_000_000);
    try fs.setMtime("new.txt", 1_800_000_000);

    const r = try runGlobForTest(testing.allocator, fs.root, "*.txt", .{ .recursive = false, .sort_by_mtime = true });
    defer r.deinit(testing.allocator);
    try expectPaths(&r, &.{ "new.txt", "mid.txt", "old.txt" });
    // mtime metadata is populated in sort mode (detail=full).
    for (r.matches) |m| {
        try testing.expect(m.mtime != null);
    }

    // sortByMtime with a limit truncates AFTER ranking.
    const r2 = try runGlobForTest(testing.allocator, fs.root, "*.txt", .{ .recursive = false, .sort_by_mtime = true, .max_results = 1 });
    defer r2.deinit(testing.allocator);
    try expectPaths(&r2, &.{"new.txt"});
}

test "invalidateFsScanCache after creating a file makes it visible" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.write("a.txt", "a");

    const r1 = try runGlobForTest(testing.allocator, fs.root, "*.txt", .{ .recursive = false, .cache = true });
    defer r1.deinit(testing.allocator);
    try expectPaths(&r1, &.{"a.txt"});

    // Let the cache clock tick past the same-millisecond window so the
    // second scan is served from the cache.
    sleepMs(5);
    const r2 = try runGlobForTest(testing.allocator, fs.root, "*.txt", .{ .recursive = false, .cache = true });
    defer r2.deinit(testing.allocator);
    try expectPaths(&r2, &.{"a.txt"});

    try fs.write("b.txt", "b");
    // Without invalidation the cached scan stays stale...
    sleepMs(5);
    const r3 = try runGlobForTest(testing.allocator, fs.root, "*.txt", .{ .recursive = false, .cache = true });
    defer r3.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), r3.matches.len);

    // ...and after path invalidation the new file is seen.
    iofs.invalidateFsScanCachePath(fs.root);
    const r4 = try runGlobForTest(testing.allocator, fs.root, "*.txt", .{ .recursive = false, .cache = true });
    defer r4.deinit(testing.allocator);
    try expectPaths(&r4, &.{ "a.txt", "b.txt" });

    // Full invalidation also clears.
    try fs.write("c.txt", "c");
    iofs.invalidateFsScanCachePath(null);
    const r5 = try runGlobForTest(testing.allocator, fs.root, "*.txt", .{ .recursive = false, .cache = true });
    defer r5.deinit(testing.allocator);
    try expectPaths(&r5, &.{ "a.txt", "b.txt", "c.txt" });
}

test "timeout cancels the walk with the Rust message" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    // Enough entries that the walk cannot finish inside the deadline.
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        var fname: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&fname, "f{d}.txt", .{i});
        try fs.write(name, "x");
    }

    const cancel_state = c_alloc.create(CancelState) catch return error.OutOfMemory;
    cancel_state.* = .{};
    var args = Args{
        .path = try testing.allocator.dupe(u8, fs.root),
        .pattern = try testing.allocator.dupe(u8, "*.txt"),
        .recursive = false,
        .include_hidden = false,
        .file_type_filter = null,
        .max_results = std.math.maxInt(usize),
        .use_gitignore = true,
        .mentions_node_modules = false,
        .sort_by_mtime = false,
        .cache = false,
        .deadline_ns = nowNs() - 1, // already expired
        .cancel_state = cancel_state,
        .on_match_tsfn = null,
    };
    defer args.deinit(testing.allocator);

    const result = try executeGlob(testing.allocator, &args);
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("Aborted: Timeout", result.reject_message.?);
}

test "signal reason yields the Aborted: Signal message" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.write("a.txt", "a");

    const cancel_state = c_alloc.create(CancelState) catch return error.OutOfMemory;
    cancel_state.* = .{};
    var args = Args{
        .path = try testing.allocator.dupe(u8, fs.root),
        .pattern = try testing.allocator.dupe(u8, "*.txt"),
        .recursive = false,
        .include_hidden = false,
        .file_type_filter = null,
        .max_results = std.math.maxInt(usize),
        .use_gitignore = true,
        .mentions_node_modules = false,
        .sort_by_mtime = false,
        .cache = false,
        .deadline_ns = null,
        .cancel_state = cancel_state,
        .on_match_tsfn = null,
    };
    defer args.deinit(testing.allocator);

    // Simulate the JS abort listener firing: set the reason directly
    // (abort() would also release the listener ref, destroying the lone-ref
    // test state).
    cancel_state.reason.store(REASON_SIGNAL, .seq_cst);
    const result = try executeGlob(testing.allocator, &args);
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("Aborted: Signal", result.reject_message.?);
}

test "mapWalkError treats raw Cancelled as cancellation" {
    // The walker can surface the heartbeat's `error.Cancelled` raw (the
    // post-collection loop check), not only as `walk_interrupted`; both must
    // map to the cancel message, never to an empty invalid-data message.
    const cancel_state = c_alloc.create(CancelState) catch return error.OutOfMemory;
    cancel_state.* = .{};
    var args = Args{
        .path = try testing.allocator.dupe(u8, "/tmp/x"),
        .pattern = try testing.allocator.dupe(u8, "*"),
        .recursive = false,
        .include_hidden = false,
        .file_type_filter = null,
        .max_results = std.math.maxInt(usize),
        .use_gitignore = true,
        .mentions_node_modules = false,
        .sort_by_mtime = false,
        .cache = false,
        .deadline_ns = null,
        .cancel_state = cancel_state,
        .on_match_tsfn = null,
    };
    defer args.deinit(testing.allocator);
    var err_info: walker.WalkErrInfo = .{};
    defer err_info.deinit(testing.allocator);

    const r1 = try mapWalkError(testing.allocator, &args, error.Cancelled, &err_info);
    defer r1.deinit(testing.allocator);
    try testing.expectEqualStrings("Aborted: Timeout", r1.reject_message.?);

    cancel_state.reason.store(REASON_SIGNAL, .seq_cst);
    const r2 = try mapWalkError(testing.allocator, &args, error.Cancelled, &err_info);
    defer r2.deinit(testing.allocator);
    try testing.expectEqualStrings("Aborted: Signal", r2.reject_message.?);
}

test "invalid patterns and bad paths reject with messages" {
    var fs = try TestFs.init(testing.allocator);
    defer fs.deinit();
    try fs.write("a.txt", "a");

    const bad_pattern = try runGlobForTest(testing.allocator, fs.root, "[", .{});
    defer bad_pattern.deinit(testing.allocator);
    try testing.expect(bad_pattern.reject_message != null);
    try testing.expect(std.mem.startsWith(u8, bad_pattern.reject_message.?, "Invalid glob pattern: "));

    const missing = try runGlobForTest(testing.allocator, "/nonexistent/xyz", "*", .{});
    defer missing.deinit(testing.allocator);
    try testing.expect(missing.reject_message != null);
    try testing.expect(std.mem.startsWith(u8, missing.reject_message.?, "Native directory scan failed for /nonexistent/xyz: "));

    var not_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const not_dir_path = try std.fmt.bufPrint(&not_dir_buf, "{s}/a.txt", .{fs.root});
    const not_dir = try runGlobForTest(testing.allocator, not_dir_path, "*", .{});
    defer not_dir.deinit(testing.allocator);
    try testing.expect(not_dir.reject_message != null);
    try testing.expect(std.mem.startsWith(u8, not_dir.reject_message.?, "Native directory scan failed for "));
    try testing.expect(std.mem.indexOf(u8, not_dir.reject_message.?, "Search path must be a directory") != null);
}
