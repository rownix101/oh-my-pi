//! Workspace discovery for startup context (Zig port of `workspace.rs`).
//!
//! Walks a project tree once and returns the bounded entries needed to render
//! the workspace tree plus directory-scoped AGENTS.md files. AGENTS.md files
//! are checked directly in every traversed directory so a file-level
//! gitignore rule cannot hide them, while ignored directories are still
//! pruned by the walker.
//!
//! Exports `listWorkspace` (promise-returning, via `task.runAsyncReject`).
//! Cancellation (`timeoutMs` / AbortSignal `signal`) is honored through a
//! shared cancel flag checked by the walker's heartbeat; a cancelled walk
//! rejects with the same messages the Rust addon surfaces
//! (`GenericFailure, Aborted: Timeout` / `GenericFailure, Aborted: Signal`),
//! and invalid-data failures reuse the `Native directory scan failed for
//! {path}: {message}` shape from `iofs.rs::map_walker_error`.

const std = @import("std");
const builtin = @import("builtin");
const napi = @import("napi.zig");
const task = @import("task.zig");
const walker = @import("walker.zig");
const iofs = @import("iofs.zig");

comptime {
    if (builtin.os.tag != .linux) {
        @compileError("workspace.zig currently supports Linux only (walker.zig is Linux-only)");
    }
}

const linux = std.os.linux;

const AGENTS_MD_FILENAME = "AGENTS.md";
const AGENTS_MD_MIN_DEPTH: usize = 1;
const AGENTS_MD_MAX_DEPTH: usize = 4;
const AGENTS_MD_LIMIT: usize = 200;
const MAX_ENTRIES: usize = 100_000;

/// Directory names pruned during traversal. The TypeScript caller no longer
/// has to plumb this list through; it lives here so a single source of truth
/// governs what counts as a non-source directory in startup scans.
const EXCLUDED_DIRS = [_][]const u8{
    "node_modules", ".git",   ".next",  "dist",          "build",    "target",
    ".venv",        ".cache", ".turbo", ".parcel-cache", "coverage",
};

// ───────────────────────────────────────────────────────────────────────────
// Cancellation — deadline + AbortSignal flag shared with the JS abort event
// ───────────────────────────────────────────────────────────────────────────

const REASON_NONE: u8 = 0;
const REASON_TIMEOUT: u8 = 2; // core_cancel::AbortReason::Timeout
const REASON_SIGNAL: u8 = 3; // core_cancel::AbortReason::Signal

fn nowNs() i128 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts) != 0) return 0;
    return @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);
}

/// Shared cancel flag (mirrors pty.zig's CancelState). `reason` is written on
/// the main thread (abort listener) and read on the worker thread (heartbeat);
/// the deadline is only a fallback clock checked by the worker. Ref
/// accounting is main-thread-only:
/// - one worker ref, released by `Args.deinit` (always runs);
/// - one listener ref when the `onabort` handler is attached, released by
///   `complete` (which detaches the handler) or by the abort callback
///   itself — exactly one of them, so the state is freed exactly once and
///   never while a handler could still fire.
const CancelState = struct {
    refs: u32 = 1,
    listener_released: bool = false,
    reason: std.atomic.Value(u8) = .init(0),
    deadline_ns: ?i128 = null,

    fn releaseWorker(self: *CancelState) void {
        self.refs -= 1;
        if (self.refs == 0) std.heap.c_allocator.destroy(self);
    }

    fn releaseListener(self: *CancelState) void {
        if (self.listener_released) return;
        self.listener_released = true;
        self.refs -= 1;
        if (self.refs == 0) std.heap.c_allocator.destroy(self);
    }

    fn abort(self: *CancelState) void {
        self.reason.store(REASON_SIGNAL, .seq_cst);
        self.releaseListener();
    }

    /// The cancellation reason when cancelled: an aborted signal wins over a
    /// passed deadline (the deadline is only a fallback clock).
    fn cancelReason(self: *const CancelState) ?u8 {
        const r = self.reason.load(.acquire);
        if (r != REASON_NONE) return r;
        if (self.deadline_ns) |d| {
            if (nowNs() >= d) return REASON_TIMEOUT;
        }
        return null;
    }
};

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

/// Walker heartbeat: return an error to cancel the walk (mapped to
/// `WalkError.walk_interrupted` by the walker).
const HeartbeatCtx = struct {
    cancel: *CancelState,
};

fn heartbeatCb(ctx: ?*anyopaque) anyerror!void {
    const hc: *HeartbeatCtx = @ptrCast(@alignCast(ctx.?));
    if (hc.cancel.cancelReason() != null) return error.Cancelled;
}

/// The shared JS-facing shapes live in iofs.zig (`iofs.FileType`,
/// `iofs.GlobMatch`, `iofs.fromWalkerFileType`) — see that module.
const WorkspaceConfig = struct {
    root: []const u8,
    max_depth: usize,
    walk_max_depth: usize,
    include_hidden: bool,
    use_gitignore: bool,
    collect_agents_md: bool,
};

/// Payload produced by the core scan (ownership transfers to the async
/// result on success).
const ScanOutput = struct {
    entries: []iofs.GlobMatch, // owned
    agents_md_files: [][]const u8, // owned
    truncated: bool,
};

/// Async result: the scan payload plus the teardown handles `complete` needs.
const WorkspaceResult = struct {
    entries: []iofs.GlobMatch, // owned
    agents_md_files: [][]const u8, // owned
    truncated: bool,
    cancel_state: *CancelState,
    signal_ref: ?napi.napi_ref,
    listener_attached: bool,

    fn deinit(self: *const WorkspaceResult, alloc: std.mem.Allocator) void {
        for (self.entries) |*e| e.deinit(alloc);
        alloc.free(self.entries);
        for (self.agents_md_files) |p| alloc.free(p);
        alloc.free(self.agents_md_files);
        self.* = undefined;
    }
};

/// `runAsyncReject` result: `.ok` carries the payload, `.reject` an owned
/// rejection message (freed by the machinery after settling).
const Result = union(enum) {
    ok: WorkspaceResult,
    reject: []const u8,
};

// ───────────────────────────────────────────────────────────────────────────
// Scan logic (port of workspace.rs)
// ───────────────────────────────────────────────────────────────────────────

fn isExcludedDir(component: []const u8) bool {
    for (EXCLUDED_DIRS) |name| {
        if (std.mem.eql(u8, component, name)) return true;
    }
    return false;
}

fn isExcludedWorkspaceEntry(relative: []const u8, file_type: iofs.FileType) bool {
    var it = std.mem.splitScalar(u8, relative, '/');
    var current: ?[]const u8 = it.next();
    var next: ?[]const u8 = it.next();
    while (current) |component| {
        if (component.len == 0) {
            // Rust filters empty components before peeking.
            current = next;
            next = it.next();
            continue;
        }
        if (std.mem.eql(u8, component, ".DS_Store")) return true;
        const is_final_component = next == null;
        if (isExcludedDir(component) and (!is_final_component or file_type == .dir)) return true;
        current = next;
        next = it.next();
    }
    return false;
}

/// NUL-terminate `path` into `buf` (local copy of walker.zig's private
/// helper).
fn posixPathLocal(path: []const u8, buf: []u8) error{NameTooLong}![:0]u8 {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.NameTooLong;
    if (path.len + 1 > buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf[0..path.len :0];
}

/// Follow-symlink stat: true when `path` resolves to a regular file
/// (mirrors `std::fs::metadata(path).is_ok_and(|m| m.is_file())`).
fn followStatIsFile(path: []const u8) bool {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPathLocal(path, &path_buf) catch return false;
    var statx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(linux.AT.FDCWD, pz, linux.AT.NO_AUTOMOUNT, linux.STATX{ .TYPE = true }, &statx);
    if (linux.errno(rc) != .SUCCESS) return false;
    return (statx.mode & linux.S.IFMT) == linux.S.IFREG;
}

fn isFileOrFileSymlink(path: []const u8, file_type: iofs.FileType) bool {
    return switch (file_type) {
        .file => true,
        .symlink => followStatIsFile(path),
        .dir => false,
    };
}

/// Build a `GlobMatch` from an absolute `path` under `root`, or null when the
/// path does not exist, is the root itself, or is an unsupported special
/// file (sockets/fifos).
fn globMatchFromPath(alloc: std.mem.Allocator, root: []const u8, path: []const u8) ?iofs.GlobMatch {
    const relative = walker.normalizeRelativePath(alloc, root, path) catch return null;
    if (relative.len == 0) {
        alloc.free(relative);
        return null;
    }
    const classified = walker.classifyFileType(path) orelse {
        alloc.free(relative);
        return null;
    };
    return .{
        .path = relative,
        .file_type = iofs.fromWalkerFileType(classified.file_type),
        .mtime = classified.mtime,
        .size = if (classified.size) |s| @as(f64, @floatFromInt(s)) else null,
    };
}

fn collectAgentsMdInDirectory(
    alloc: std.mem.Allocator,
    config: *const WorkspaceConfig,
    root: []const u8,
    directory: []const u8,
    directory_depth: usize,
    entries: *std.ArrayListUnmanaged(iofs.GlobMatch),
    agents_md: *std.ArrayListUnmanaged([]const u8),
) !void {
    if (!config.collect_agents_md) return;
    const candidate = try std.fs.path.join(alloc, &.{ directory, AGENTS_MD_FILENAME });
    defer alloc.free(candidate);
    var match = globMatchFromPath(alloc, root, candidate) orelse return;
    defer match.deinit(alloc);
    if (!isFileOrFileSymlink(candidate, match.file_type)) return;
    const tree_depth = directory_depth + 1;
    if (tree_depth <= config.max_depth) {
        try entries.append(alloc, .{
            .path = try alloc.dupe(u8, match.path),
            .file_type = match.file_type,
            .mtime = match.mtime,
            .size = match.size,
        });
    }
    // AGENTS.md directory depth: root AGENTS.md is depth 0, child dir
    // AGENTS.md is depth 1, and so on. Only surface files in depth 1..=4.
    if (directory_depth >= AGENTS_MD_MIN_DEPTH and directory_depth <= AGENTS_MD_MAX_DEPTH) {
        try agents_md.append(alloc, try alloc.dupe(u8, match.path));
    }
}

fn sortDedupEntries(alloc: std.mem.Allocator, entries: *std.ArrayListUnmanaged(iofs.GlobMatch)) void {
    std.mem.sort(iofs.GlobMatch, entries.items, {}, struct {
        fn lessThan(_: void, a: iofs.GlobMatch, b: iofs.GlobMatch) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);
    // Keep the first of each run of equal paths (Rust `dedup_by`).
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < entries.items.len) {
        const path = entries.items[i].path;
        entries.items[out_len] = entries.items[i];
        out_len += 1;
        i += 1;
        while (i < entries.items.len and std.mem.eql(u8, entries.items[i].path, path)) : (i += 1) {
            entries.items[i].deinit(alloc);
        }
    }
    entries.items.len = out_len;
}

fn sortDedupPaths(alloc: std.mem.Allocator, paths: *std.ArrayListUnmanaged([]const u8)) void {
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < paths.items.len) {
        const path = paths.items[i];
        paths.items[out_len] = path;
        out_len += 1;
        i += 1;
        while (i < paths.items.len and std.mem.eql(u8, paths.items[i], path)) : (i += 1) {
            alloc.free(paths.items[i]);
        }
    }
    paths.items.len = out_len;
}

/// Free an outcome's entries slice and every path that was not moved into a
/// `GlobMatch` (moved entries have an empty path sentinel).
fn freeOutcomeEntries(alloc: std.mem.Allocator, entries: []walker.CollectedEntry) void {
    for (entries) |*e| {
        if (e.path.len > 0) alloc.free(e.path);
    }
    alloc.free(entries);
}

/// Walk the workspace once and return tree entries plus AGENTS.md candidates.
///
/// File-level ignore rules for AGENTS.md are bypassed by checking each
/// traversed directory directly when `collectAgentsMd` is enabled, but
/// ignored directories are still pruned by the walker and are not searched.
///
/// Errors: `error.walk_interrupted` / `error.walk_invalid_data` from the
/// walker (details recorded into `err_info`), or OOM.
fn runListWorkspace(
    alloc: std.mem.Allocator,
    config: *const WorkspaceConfig,
    cancel: *CancelState,
    err_info: *walker.WalkErrInfo,
) anyerror!ScanOutput {
    const root = try walker.resolveSearchPath(alloc, config.root, err_info);
    defer alloc.free(root);

    var req = try walker.WalkRequest.init(alloc, root);
    defer req.deinit();
    req = req.hidden(config.include_hidden)
        .gitignore(config.use_gitignore)
        .skipGit(true)
        .skipNodeModules(true)
        .followLinks(.never)
        .detail(.full)
        .order(.path)
        .emitRoot(false)
        .depth(1, config.walk_max_depth)
        .directoryErrors(.skip_skippable)
        .cache(false);

    const hb_ctx = HeartbeatCtx{ .cancel = cancel };
    const hb = walker.Heartbeat{ .ctx = @constCast(&hb_ctx), .callback = heartbeatCb };

    const outcome = try req.collectWithHeartbeat(hb, err_info);
    defer freeOutcomeEntries(alloc, outcome.entries);

    var entries: std.ArrayListUnmanaged(iofs.GlobMatch) = .empty;
    defer {
        for (entries.items) |*e| e.deinit(alloc);
        entries.deinit(alloc);
    }
    var agents_md: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (agents_md.items) |p| alloc.free(p);
        agents_md.deinit(alloc);
    }

    // Root AGENTS.md is directory depth 0.
    try collectAgentsMdInDirectory(alloc, config, root, root, 0, &entries, &agents_md);

    for (outcome.entries) |*walk_entry| {
        const file_type = iofs.fromWalkerFileType(walk_entry.file_type);
        if (isExcludedWorkspaceEntry(walk_entry.path, file_type)) continue;

        const entry_depth = walk_entry.depth();
        if (file_type == .dir) {
            const dir_abs = try walk_entry.absolutePath(alloc, root);
            defer alloc.free(dir_abs);
            try collectAgentsMdInDirectory(alloc, config, root, dir_abs, entry_depth, &entries, &agents_md);
        }

        if (entry_depth <= config.max_depth) {
            // Transfer the entry's path into the match (iofs.matchFromEntry
            // copies the struct; mark the walk entry consumed so
            // freeOutcomeEntries skips it).
            const match = iofs.matchFromEntry(walk_entry.*);
            walk_entry.path = &.{};
            try entries.append(alloc, match);
        }
    }

    sortDedupEntries(alloc, &entries);
    sortDedupPaths(alloc, &agents_md);

    const entries_truncated = entries.items.len > MAX_ENTRIES;
    if (entries_truncated) {
        for (entries.items[MAX_ENTRIES..]) |*e| e.deinit(alloc);
        entries.items.len = MAX_ENTRIES;
    }
    const agents_truncated = agents_md.items.len > AGENTS_MD_LIMIT;
    if (agents_truncated) {
        for (agents_md.items[AGENTS_MD_LIMIT..]) |p| alloc.free(p);
        agents_md.items.len = AGENTS_MD_LIMIT;
    }

    const owned_entries = entries.toOwnedSlice(alloc) catch return error.OutOfMemory;
    errdefer {
        for (owned_entries) |*e| e.deinit(alloc);
        alloc.free(owned_entries);
    }
    const owned_agents = agents_md.toOwnedSlice(alloc) catch return error.OutOfMemory;

    return .{
        .entries = owned_entries,
        .agents_md_files = owned_agents,
        .truncated = entries_truncated or agents_truncated,
    };
}

/// Map a walker failure to a `Result.reject` message with Rust-addon parity:
/// - interrupted walks reject with the core-cancel reason verbatim
///   (`Aborted: Timeout` / `Aborted: Signal`);
/// - invalid-data failures reuse `iofs::map_walker_error`'s shape
///   (`Native directory scan failed for {path}: {message}`).
fn rejectFromWalkErr(
    alloc: std.mem.Allocator,
    e: anyerror,
    err_info: *const walker.WalkErrInfo,
    cancel: *CancelState,
) !Result {
    switch (e) {
        error.walk_interrupted => {
            // The Rust addon surfaces the core-cancel reason verbatim, but
            // napi-rs's async-task plumbing re-wraps it with the Error
            // Display (`{status:?}, {reason}`) — observed rejection message:
            // "GenericFailure, Aborted: Timeout" / "... Aborted: Signal".
            const reason = cancel.cancelReason() orelse REASON_NONE;
            const msg: []const u8 = switch (reason) {
                REASON_TIMEOUT => "GenericFailure, Aborted: Timeout",
                REASON_SIGNAL => "GenericFailure, Aborted: Signal",
                else => "GenericFailure, Aborted",
            };
            return .{ .reject = try alloc.dupe(u8, msg) };
        },
        error.walk_invalid_data => {
            if (err_info.kind == .invalid_data) {
                return .{ .reject = try iofs.invalidDataMsg(alloc, err_info) };
            }
            return e;
        },
        else => return e,
    }
}

// ───────────────────────────────────────────────────────────────────────────
// N-API surface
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

fn requiredString(env: napi.napi_env, obj: napi.napi_value, name: [*:0]const u8, alloc: std.mem.Allocator) ![]const u8 {
    const v = try getProp(env, obj, name);
    if (isNullOrUndefined(env, v)) {
        _ = napi.napi_throw_type_error(env, null, "missing required property");
        return error.Thrown;
    }
    return napi.getString(env, v, alloc);
}

fn optU32(env: napi.napi_env, obj: napi.napi_value, name: [*:0]const u8) !?u32 {
    const v = try getProp(env, obj, name);
    if (isNullOrUndefined(env, v)) return null;
    return try napi.getU32(env, v);
}

fn optBool(env: napi.napi_env, obj: napi.napi_value, name: [*:0]const u8, default: bool) !bool {
    const v = try getProp(env, obj, name);
    if (isNullOrUndefined(env, v)) return default;
    return napi.getBool(env, v);
}

const Args = struct {
    path: []const u8, // owned
    max_depth: usize,
    walk_max_depth: usize,
    hidden: bool,
    gitignore: bool,
    collect_agents_md: bool,
    cancel_state: *CancelState,
    signal_ref: ?napi.napi_ref,
    listener_attached: bool,

    fn deinit(self: *const Args, alloc: std.mem.Allocator) void {
        self.cancel_state.releaseWorker();
        alloc.free(self.path);
    }
};

fn buildArgs(env: napi.napi_env, info: napi.napi_callback_info, alloc: std.mem.Allocator) anyerror!Args {
    const argv = try napi.args(env, info, 1);
    const options = argv[0];

    const path = try requiredString(env, options, "path", alloc);
    errdefer alloc.free(path);

    const max_depth_v = try getProp(env, options, "maxDepth");
    if (isNullOrUndefined(env, max_depth_v)) {
        _ = napi.napi_throw_type_error(env, null, "missing required property");
        return error.Thrown;
    }
    const max_depth: usize = try napi.getU32(env, max_depth_v);

    const hidden = try optBool(env, options, "hidden", false);
    const gitignore = try optBool(env, options, "gitignore", true);
    const collect_agents_md = try optBool(env, options, "collectAgentsMd", false);
    const timeout_ms = try optU32(env, options, "timeoutMs");

    const cancel_state = alloc.create(CancelState) catch {
        _ = napi.napi_throw_error(env, null, "out of memory");
        return error.Thrown;
    };
    errdefer cancel_state.releaseWorker();
    cancel_state.* = .{};
    cancel_state.deadline_ns = if (timeout_ms) |ms|
        nowNs() + @as(i128, ms) * std.time.ns_per_ms
    else
        null;

    // AbortSignal: attach an `onabort` handler (napi-rs parity).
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

    return .{
        .path = path,
        .max_depth = max_depth,
        .walk_max_depth = if (collect_agents_md) @max(max_depth, AGENTS_MD_MAX_DEPTH) else max_depth,
        .hidden = hidden,
        .gitignore = gitignore,
        .collect_agents_md = collect_agents_md,
        .cancel_state = cancel_state,
        .signal_ref = signal_ref,
        .listener_attached = listener_attached,
    };
}

fn execute(alloc: std.mem.Allocator, args: *const Args) anyerror!Result {
    const config = WorkspaceConfig{
        .root = args.path,
        .max_depth = args.max_depth,
        .walk_max_depth = args.walk_max_depth,
        .include_hidden = args.hidden,
        .use_gitignore = args.gitignore,
        .collect_agents_md = args.collect_agents_md,
    };
    var err_info = walker.WalkErrInfo{};
    defer err_info.deinit(alloc);

    const scan = runListWorkspace(alloc, &config, args.cancel_state, &err_info) catch |e| {
        return rejectFromWalkErr(alloc, e, &err_info, args.cancel_state);
    };
    return .{ .ok = .{
        .entries = scan.entries,
        .agents_md_files = scan.agents_md_files,
        .truncated = scan.truncated,
        .cancel_state = args.cancel_state,
        .signal_ref = args.signal_ref,
        .listener_attached = args.listener_attached,
    } };
}

fn complete(env: napi.napi_env, result: *WorkspaceResult) anyerror!napi.napi_value {
    // Detach the abort handler and release the listener ref so the signal
    // can never fire into freed state (pty.zig parity).
    if (result.signal_ref) |ref| {
        if (result.listener_attached) {
            var sv: napi.napi_value = undefined;
            if (napi.napi_get_reference_value(env, ref, &sv) == .ok) {
                var und: napi.napi_value = undefined;
                if (napi.napi_get_undefined(env, &und) == .ok) {
                    _ = napi.napi_set_named_property(env, sv, "onabort", und);
                }
            }
            result.cancel_state.releaseListener();
        }
        _ = napi.napi_delete_reference(env, ref);
    }

    var obj: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_object(env, &obj));

    var entries_arr: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_array_with_length(env, result.entries.len, &entries_arr));
    for (result.entries, 0..) |*e, i| {
        // iofs.matchToJs omits null mtime/size exactly like napi-rs.
        try napi.check(env, napi.napi_set_element(env, entries_arr, @intCast(i), try iofs.matchToJs(env, e)));
    }
    try napi.setProp(env, obj, "entries", entries_arr);

    var agents_arr: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_array_with_length(env, result.agents_md_files.len, &agents_arr));
    for (result.agents_md_files, 0..) |p, i| {
        try napi.check(env, napi.napi_set_element(env, agents_arr, @intCast(i), try napi.createString(env, p)));
    }
    try napi.setProp(env, obj, "agentsMdFiles", agents_arr);

    try napi.setProp(env, obj, "truncated", try napi.createBoolean(env, result.truncated));
    return obj;
}

/// `listWorkspace(options: ListWorkspaceOptions): Promise<ListWorkspaceResult>`
pub fn listWorkspace(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return task.runAsyncReject(env, info, Args, WorkspaceResult, Result, buildArgs, execute, complete);
}

// ───────────────────────────────────────────────────────────────────────────
// Tests (Linux only — raw syscalls, mirroring walker.zig's TestFs harness)
// ───────────────────────────────────────────────────────────────────────────

const testing = std.testing;

var test_seq: std.atomic.Value(u32) = .init(0);

fn makeDirRecursive(_: std.mem.Allocator, path: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPathLocal(path, &buf) catch return error.NameTooLong;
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

fn writeFileAlloc(_: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPathLocal(path, &buf) catch return error.NameTooLong;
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

fn touch(_: std.mem.Allocator, path: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPathLocal(path, &buf) catch return error.NameTooLong;
    const flags = linux.O{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true };
    const fd = linux.openat(linux.AT.FDCWD, pz, flags, 0o644);
    const err = linux.errno(fd);
    if (err != .SUCCESS) return error.OpenFailed;
    _ = linux.close(@intCast(fd));
}

const LINUX_DIRENT64_NAME_OFFSET: usize = 19;

fn trimNul(bytes: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len;
    return bytes[0..end];
}

fn deleteTree(alloc: std.mem.Allocator, path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const pz = posixPathLocal(path, &buf) catch return false;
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
        while (off < n) {
            if (off + 18 > n) break;
            const reclen = std.mem.readInt(u16, dbuf[off + 16 .. off + 18][0..2], .native);
            if (reclen < LINUX_DIRENT64_NAME_OFFSET or off + reclen > n) break;
            const name = trimNul(dbuf[off + LINUX_DIRENT64_NAME_OFFSET .. off + reclen]);
            off += reclen;
            if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            const dup = alloc.dupe(u8, name) catch break;
            names.append(alloc, dup) catch {
                alloc.free(dup);
                break;
            };
        }
    }
    for (names.items) |name| {
        const child = std.fs.path.join(alloc, &.{ path, name }) catch continue;
        defer alloc.free(child);
        const is_dir = blk: {
            var sbuf: [std.fs.max_path_bytes]u8 = undefined;
            const sz = posixPathLocal(child, &sbuf) catch break :blk false;
            var st = std.mem.zeroes(linux.Statx);
            const rc = linux.statx(linux.AT.FDCWD, sz, linux.AT.NO_AUTOMOUNT | linux.AT.SYMLINK_NOFOLLOW, linux.STATX{ .TYPE = true }, &st);
            break :blk linux.errno(rc) == .SUCCESS and (st.mode & linux.S.IFMT) == linux.S.IFDIR;
        };
        if (is_dir) {
            _ = deleteTree(alloc, child);
        } else {
            var sbuf: [std.fs.max_path_bytes]u8 = undefined;
            const sz = posixPathLocal(child, &sbuf) catch continue;
            _ = linux.unlinkat(linux.AT.FDCWD, sz, 0);
        }
    }
    _ = linux.unlinkat(linux.AT.FDCWD, pz, linux.AT.REMOVEDIR);
    return true;
}

/// Minimal filesystem harness (raw syscalls; mirrors walker.zig's TestFs).
const TestFs = struct {
    root: []u8,
    alloc: std.mem.Allocator,

    fn init(alloc: std.mem.Allocator) !TestFs {
        var buf: [160]u8 = undefined;
        const pid = std.os.linux.getpid();
        const now = @divTrunc(nowNs(), std.time.ns_per_ms);
        // A monotonic sequence keeps trees unique even when tests start in
        // the same millisecond (colliding paths mixed trees across tests).
        const seq = test_seq.fetchAdd(1, .monotonic);
        const name = try std.fmt.bufPrint(&buf, "/tmp/pi-natives-ws-test-{d}-{d}-{d}", .{ pid, now, seq });
        try makeDirRecursive(alloc, name);
        return .{ .root = try alloc.dupe(u8, name), .alloc = alloc };
    }

    fn deinit(self: *TestFs) void {
        _ = deleteTree(self.alloc, self.root);
        self.alloc.free(self.root);
    }

    fn join(self: *TestFs, alloc: std.mem.Allocator, rel: []const u8) ![]u8 {
        return std.fs.path.join(alloc, &.{ self.root, rel });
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
};

const ScanOpts = struct {
    max_depth: usize = 3,
    hidden: bool = false,
    gitignore: bool = true,
    collect_agents_md: bool = false,
};

fn runScan(alloc: std.mem.Allocator, fs: *TestFs, opts: ScanOpts, cancel: *CancelState) !ScanOutput {
    const config = WorkspaceConfig{
        .root = fs.root,
        .max_depth = opts.max_depth,
        .walk_max_depth = if (opts.collect_agents_md) @max(opts.max_depth, AGENTS_MD_MAX_DEPTH) else opts.max_depth,
        .include_hidden = opts.hidden,
        .use_gitignore = opts.gitignore,
        .collect_agents_md = opts.collect_agents_md,
    };
    var err_info = walker.WalkErrInfo{};
    defer err_info.deinit(alloc);
    return runListWorkspace(alloc, &config, cancel, &err_info);
}

fn pathList(out: *std.ArrayListUnmanaged([]const u8), alloc: std.mem.Allocator, entries: []const iofs.GlobMatch) !void {
    for (entries) |e| try out.append(alloc, e.path);
}

/// Assert `entries` paths equal `expected` (already in byte order).
fn expectPaths(entries: []const iofs.GlobMatch, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, entries.len);
    for (entries, 0..) |e, i| {
        try testing.expectEqualStrings(expected[i], e.path);
    }
}

test "workspace: entries sorted/deduped, excluded dirs pruned, AGENTS.md at dir depth 1..=4" {
    const alloc = testing.allocator;
    var fs = try TestFs.init(alloc);
    defer fs.deinit();

    try fs.write("AGENTS.md", "# root\n");
    try fs.mkdir("src");
    try fs.write("src/AGENTS.md", "# src\n");
    try fs.write("src/a.ts", "a");
    try fs.write("src/b.ts", "b");
    try fs.mkdir("src/nested");
    try fs.write("src/nested/AGENTS.md", "# n\n");
    try fs.mkdir("src/nested/deep");
    try fs.write("src/nested/deep/AGENTS.md", "# d\n");
    try fs.mkdir("src/nested/deep/deeper");
    try fs.write("src/nested/deep/deeper/AGENTS.md", "# dd\n");
    try fs.mkdir("src/nested/deep/deeper/abyss");
    try fs.write("src/nested/deep/deeper/abyss/AGENTS.md", "# a\n");
    for (EXCLUDED_DIRS) |dir| {
        if (std.mem.eql(u8, dir, "coverage")) continue; // created as a file below
        try fs.mkdir(dir);
        const junk = try std.fmt.allocPrint(alloc, "{s}/junk.txt", .{dir});
        defer alloc.free(junk);
        try fs.write(junk, "junk");
    }
    try fs.write(".DS_Store", "junk");
    try fs.mkdir("foo");
    try fs.write("foo/.DS_Store", "junk");
    // A *file* named after an excluded dir is not pruned (only dirs are).
    try fs.write("coverage", "a file named coverage is NOT an excluded dir");
    try fs.write("ignored.txt", "i");
    try fs.write(".gitignore", "ignored.txt\n");
    try fs.write(".hidden.txt", "h");
    try fs.write("zz.txt", "z");
    try fs.write("aa.txt", "a");

    const cancel = try alloc.create(CancelState);
    defer alloc.destroy(cancel);
    cancel.* = .{};

    const out = try runScan(alloc, &fs, .{ .max_depth = 3, .collect_agents_md = true }, cancel);
    defer {
        for (out.entries) |*e| e.deinit(alloc);
        alloc.free(out.entries);
        for (out.agents_md_files) |p| alloc.free(p);
        alloc.free(out.agents_md_files);
    }

    try expectPaths(out.entries, &.{
        "AGENTS.md",
        "aa.txt",
        "coverage",
        "foo",
        "src",
        "src/AGENTS.md",
        "src/a.ts",
        "src/b.ts",
        "src/nested",
        "src/nested/AGENTS.md",
        "src/nested/deep",
        "zz.txt",
    });
    try testing.expectEqual(@as(usize, 4), out.agents_md_files.len);
    try testing.expectEqualStrings("src/AGENTS.md", out.agents_md_files[0]);
    try testing.expectEqualStrings("src/nested/AGENTS.md", out.agents_md_files[1]);
    try testing.expectEqualStrings("src/nested/deep/AGENTS.md", out.agents_md_files[2]);
    try testing.expectEqualStrings("src/nested/deep/deeper/AGENTS.md", out.agents_md_files[3]);
    try testing.expect(!out.truncated);

    // Type classification: files are File(1), dirs are Dir(2); the file
    // named "coverage" survives the excluded-dir check (only dirs are
    // pruned by the excluded set).
    try testing.expectEqual(iofs.FileType.file, out.entries[0].file_type);
    try testing.expectEqual(iofs.FileType.file, out.entries[2].file_type);
    try testing.expectEqual(iofs.FileType.dir, out.entries[3].file_type);
    try testing.expectEqual(iofs.FileType.dir, out.entries[4].file_type); // src
    try testing.expect(out.entries[0].mtime != null);
    try testing.expect(out.entries[0].size != null);
    try testing.expect(out.entries[3].size == null); // dirs carry no size
}

test "workspace: maxDepth bounds entries but AGENTS.md collection walks to depth 4" {
    const alloc = testing.allocator;
    var fs = try TestFs.init(alloc);
    defer fs.deinit();

    try fs.write("AGENTS.md", "# root\n");
    try fs.mkdir("src");
    try fs.write("src/AGENTS.md", "# src\n");
    try fs.write("src/a.ts", "a");
    try fs.mkdir("src/nested");
    try fs.write("src/nested/AGENTS.md", "# n\n");
    try fs.mkdir("src/nested/deep");
    try fs.write("src/nested/deep/AGENTS.md", "# d\n");
    try fs.mkdir("src/nested/deep/deeper");
    try fs.write("src/nested/deep/deeper/AGENTS.md", "# dd\n");
    try fs.mkdir("src/nested/deep/deeper/abyss");
    try fs.write("src/nested/deep/deeper/abyss/AGENTS.md", "# a\n");

    const cancel = try alloc.create(CancelState);
    defer alloc.destroy(cancel);
    cancel.* = .{};

    // maxDepth 1: only root children in entries; AGENTS.md still collected
    // from directories at depth 1..=4 (walk_max_depth = 4).
    const out = try runScan(alloc, &fs, .{ .max_depth = 1, .collect_agents_md = true }, cancel);
    defer {
        for (out.entries) |*e| e.deinit(alloc);
        alloc.free(out.entries);
        for (out.agents_md_files) |p| alloc.free(p);
        alloc.free(out.agents_md_files);
    }
    try expectPaths(out.entries, &.{ "AGENTS.md", "src" });
    try testing.expectEqual(@as(usize, 4), out.agents_md_files.len);
    try testing.expectEqualStrings("src/nested/deep/deeper/AGENTS.md", out.agents_md_files[3]);
    // The depth-5 directory's AGENTS.md is out of range.
    for (out.agents_md_files) |p| {
        try testing.expect(!std.mem.endsWith(u8, p, "abyss/AGENTS.md"));
    }
    try testing.expect(!out.truncated);
}

test "workspace: collectAgentsMd=false returns no agents and no deep walk" {
    const alloc = testing.allocator;
    var fs = try TestFs.init(alloc);
    defer fs.deinit();

    try fs.write("AGENTS.md", "# root\n");
    try fs.mkdir("src");
    try fs.write("src/AGENTS.md", "# src\n");
    try fs.write("src/a.ts", "a");

    const cancel = try alloc.create(CancelState);
    defer alloc.destroy(cancel);
    cancel.* = .{};

    const out = try runScan(alloc, &fs, .{ .max_depth = 1 }, cancel);
    defer {
        for (out.entries) |*e| e.deinit(alloc);
        alloc.free(out.entries);
        for (out.agents_md_files) |p| alloc.free(p);
        alloc.free(out.agents_md_files);
    }
    // Root AGENTS.md still surfaces as a plain depth-1 file entry.
    try expectPaths(out.entries, &.{ "AGENTS.md", "src" });
    try testing.expectEqual(@as(usize, 0), out.agents_md_files.len);
    try testing.expect(!out.truncated);
}

test "workspace: hidden and gitignore toggles" {
    const alloc = testing.allocator;
    var fs = try TestFs.init(alloc);
    defer fs.deinit();

    try fs.write("AGENTS.md", "# root\n");
    try fs.write("aa.txt", "a");
    try fs.mkdir("foo");
    try fs.write("foo/.DS_Store", "junk");
    try fs.write(".DS_Store", "junk");
    try fs.write(".hidden.txt", "h");
    try fs.write(".gitignore", "ignored.txt\n");
    try fs.write("ignored.txt", "i");

    const cancel = try alloc.create(CancelState);
    defer alloc.destroy(cancel);
    cancel.* = .{};

    // Defaults: hidden=false, gitignore=true.
    const out1 = try runScan(alloc, &fs, .{ .max_depth = 1 }, cancel);
    defer {
        for (out1.entries) |*e| e.deinit(alloc);
        alloc.free(out1.entries);
        for (out1.agents_md_files) |p| alloc.free(p);
        alloc.free(out1.agents_md_files);
    }
    try expectPaths(out1.entries, &.{ "AGENTS.md", "aa.txt", "foo" });

    // hidden=true, gitignore=false: dotfiles and ignored files appear,
    // .DS_Store is pruned by the excluded-entry check.
    const out2 = try runScan(alloc, &fs, .{ .max_depth = 1, .hidden = true, .gitignore = false }, cancel);
    defer {
        for (out2.entries) |*e| e.deinit(alloc);
        alloc.free(out2.entries);
        for (out2.agents_md_files) |p| alloc.free(p);
        alloc.free(out2.agents_md_files);
    }
    try expectPaths(out2.entries, &.{
        ".gitignore",
        ".hidden.txt",
        "AGENTS.md",
        "aa.txt",
        "foo",
        "ignored.txt",
    });
}

test "workspace: AGENTS.md cap 200 sets truncated" {
    const alloc = testing.allocator;
    var fs = try TestFs.init(alloc);
    defer fs.deinit();

    var i: usize = 0;
    while (i < AGENTS_MD_LIMIT + 5) : (i += 1) {
        const name = try std.fmt.allocPrint(alloc, "d{d:0>3}", .{i});
        defer alloc.free(name);
        try fs.mkdir(name);
        const agents = try std.fmt.allocPrint(alloc, "{s}/AGENTS.md", .{name});
        defer alloc.free(agents);
        const content = try std.fmt.allocPrint(alloc, "# {d}\n", .{i});
        defer alloc.free(content);
        try fs.write(agents, content);
    }

    const cancel = try alloc.create(CancelState);
    defer alloc.destroy(cancel);
    cancel.* = .{};

    const out = try runScan(alloc, &fs, .{ .max_depth = 1, .collect_agents_md = true }, cancel);
    defer {
        for (out.entries) |*e| e.deinit(alloc);
        alloc.free(out.entries);
        for (out.agents_md_files) |p| alloc.free(p);
        alloc.free(out.agents_md_files);
    }
    try testing.expectEqual(@as(usize, AGENTS_MD_LIMIT), out.agents_md_files.len);
    try testing.expect(out.truncated);
    // The cap keeps the lexicographically-first 200.
    try testing.expectEqualStrings("d000/AGENTS.md", out.agents_md_files[0]);
    try testing.expectEqualStrings("d199/AGENTS.md", out.agents_md_files[AGENTS_MD_LIMIT - 1]);
    // The 205 dirs are depth-1 entries; the entry cap is far away.
    try testing.expectEqual(@as(usize, AGENTS_MD_LIMIT + 5), out.entries.len);
}

test "workspace: 100k entry cap sets truncated" {
    const alloc = testing.allocator;
    var fs = try TestFs.init(alloc);
    defer fs.deinit();

    var i: usize = 0;
    while (i < MAX_ENTRIES + 1) : (i += 1) {
        const name = try std.fmt.allocPrint(alloc, "f{d:0>7}", .{i});
        defer alloc.free(name);
        const path = try fs.join(alloc, name);
        defer alloc.free(path);
        try touch(alloc, path);
    }

    const cancel = try alloc.create(CancelState);
    defer alloc.destroy(cancel);
    cancel.* = .{};

    const out = try runScan(alloc, &fs, .{ .max_depth = 1 }, cancel);
    defer {
        for (out.entries) |*e| e.deinit(alloc);
        alloc.free(out.entries);
        for (out.agents_md_files) |p| alloc.free(p);
        alloc.free(out.agents_md_files);
    }
    try testing.expectEqual(@as(usize, MAX_ENTRIES), out.entries.len);
    try testing.expect(out.truncated);
    try testing.expectEqualStrings("f0000000", out.entries[0].path);
    try testing.expectEqualStrings("f0099999", out.entries[MAX_ENTRIES - 1].path);
}

test "workspace: pre-aborted signal cancels the walk (Aborted: Signal)" {
    const alloc = testing.allocator;
    var fs = try TestFs.init(alloc);
    defer fs.deinit();
    try fs.write("aa.txt", "a");
    try fs.write("bb.txt", "b");

    const cancel = try alloc.create(CancelState);
    defer alloc.destroy(cancel);
    cancel.* = .{};

    var err_info = walker.WalkErrInfo{};
    defer err_info.deinit(alloc);
    const config = WorkspaceConfig{
        .root = fs.root,
        .max_depth = 1,
        .walk_max_depth = 1,
        .include_hidden = false,
        .use_gitignore = true,
        .collect_agents_md = false,
    };

    // Abort BEFORE the walk: the first heartbeat must interrupt it.
    // (Store the reason directly — abort() also releases the listener ref
    // that only the async path owns.)
    cancel.reason.store(REASON_SIGNAL, .seq_cst);
    try testing.expectError(error.walk_interrupted, runListWorkspace(alloc, &config, cancel, &err_info));

    const result = try rejectFromWalkErr(alloc, error.walk_interrupted, &err_info, cancel);
    try testing.expect(result == .reject);
    try testing.expectEqualStrings("GenericFailure, Aborted: Signal", result.reject);
    alloc.free(result.reject);
}

test "workspace: expired deadline cancels the walk (Aborted: Timeout)" {
    const alloc = testing.allocator;
    var fs = try TestFs.init(alloc);
    defer fs.deinit();
    try fs.write("aa.txt", "a");

    const cancel = try alloc.create(CancelState);
    defer alloc.destroy(cancel);
    cancel.* = .{};
    cancel.deadline_ns = nowNs() - 1; // already expired

    var err_info = walker.WalkErrInfo{};
    defer err_info.deinit(alloc);
    const config = WorkspaceConfig{
        .root = fs.root,
        .max_depth = 1,
        .walk_max_depth = 1,
        .include_hidden = false,
        .use_gitignore = true,
        .collect_agents_md = false,
    };

    try testing.expectError(error.walk_interrupted, runListWorkspace(alloc, &config, cancel, &err_info));

    const result = try rejectFromWalkErr(alloc, error.walk_interrupted, &err_info, cancel);
    try testing.expect(result == .reject);
    try testing.expectEqualStrings("GenericFailure, Aborted: Timeout", result.reject);
    alloc.free(result.reject);
}

test "workspace: nonexistent path rejects with walker invalid-data message" {
    const alloc = testing.allocator;

    const cancel = try alloc.create(CancelState);
    defer alloc.destroy(cancel);
    cancel.* = .{};

    var err_info = walker.WalkErrInfo{};
    defer err_info.deinit(alloc);
    const config = WorkspaceConfig{
        .root = "/tmp/pi-natives-ws-definitely-missing-path",
        .max_depth = 1,
        .walk_max_depth = 1,
        .include_hidden = false,
        .use_gitignore = true,
        .collect_agents_md = false,
    };

    try testing.expectError(error.walk_invalid_data, runListWorkspace(alloc, &config, cancel, &err_info));

    const result = try rejectFromWalkErr(alloc, error.walk_invalid_data, &err_info, cancel);
    try testing.expect(result == .reject);
    try testing.expectEqualStrings(
        "Native directory scan failed for /tmp/pi-natives-ws-definitely-missing-path: Path not found: No such file or directory (os error 2)",
        result.reject,
    );
    alloc.free(result.reject);
}
