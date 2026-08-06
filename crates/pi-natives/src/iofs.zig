//! N-API filesystem DTOs and conversion helpers (Zig port of `iofs.rs`).
//!
//! The walker owns traversal and cache policy; this module keeps only the
//! JavaScript-facing shapes (`FileType`, `GlobMatch`), conversions between
//! walker entries and N-API payloads, the walker-error → JS-message mapping,
//! and the `invalidateFsScanCache` export.
//!
//! Consumers: `glob.zig` (matches + streaming), `workspace.zig` (entry
//! listings). Import the shapes from here rather than redefining them.

const std = @import("std");
const napi = @import("napi.zig");
const walker = @import("walker.zig");

/// Resolved filesystem entry kind for glob filters and match metadata.
///
/// Integer values mirror the Rust `#[napi] enum FileType` (and the JS
/// `FileType` object): File=1, Dir=2, Symlink=3.
pub const FileType = enum(i32) {
    file = 1,
    dir = 2,
    symlink = 3,
};

/// A single filesystem entry from a directory scan. `path` is owned.
pub const GlobMatch = struct {
    /// Relative path from the search root, using forward slashes.
    path: []u8,
    /// Resolved filesystem type for the match.
    file_type: FileType,
    /// Modification time in milliseconds since Unix epoch.
    mtime: ?f64,
    /// File size in bytes for regular files.
    size: ?f64,

    pub fn deinit(self: *GlobMatch, alloc: std.mem.Allocator) void {
        alloc.free(self.path);
        self.* = undefined;
    }
};

/// Map a walker file type to the napi-facing enum (port of
/// `iofs::from_walker_file_type`).
pub fn fromWalkerFileType(t: walker.FileType) FileType {
    return switch (t) {
        .file => .file,
        .dir => .dir,
        .symlink => .symlink,
    };
}

/// Convert a walker `CollectedEntry` into a `GlobMatch`, transferring
/// ownership of the entry's `path` (port of `From<CollectedEntry> for
/// GlobMatch`). The caller must not free the entry's path afterwards.
pub fn matchFromEntry(entry: walker.CollectedEntry) GlobMatch {
    return .{
        .path = entry.path,
        .file_type = fromWalkerFileType(entry.file_type),
        .mtime = entry.mtime,
        .size = entry.size,
    };
}

/// Build the JS `GlobMatch` object: `{ path, fileType, mtime?, size? }`.
///
/// `mtime`/`size` are omitted when null, matching napi-rs's optional-field
/// serialization of `#[napi(object)]`.
pub fn matchToJs(env: napi.napi_env, match: *const GlobMatch) !napi.napi_value {
    var obj: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_object(env, &obj));
    try napi.setProp(env, obj, "path", try napi.createString(env, match.path));
    try napi.setProp(env, obj, "fileType", try napi.createInt32(env, @intFromEnum(match.file_type)));
    if (match.mtime) |m| {
        try napi.setProp(env, obj, "mtime", try createDouble(env, m));
    }
    if (match.size) |s| {
        try napi.setProp(env, obj, "size", try createDouble(env, s));
    }
    return obj;
}

/// Build the JS result payload: `{ matches: GlobMatch[], totalMatches }`
/// (port of the `GlobResult` napi object).
pub fn globResultToJs(env: napi.napi_env, matches: []const GlobMatch, total_matches: u32) !napi.napi_value {
    var obj: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_object(env, &obj));
    var arr: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_array_with_length(env, matches.len, &arr));
    for (matches, 0..) |*m, i| {
        try napi.check(env, napi.napi_set_element(env, arr, @intCast(i), try matchToJs(env, m)));
    }
    try napi.setProp(env, obj, "matches", arr);
    try napi.setProp(env, obj, "totalMatches", try napi.createUint32(env, total_matches));
    return obj;
}

fn createDouble(env: napi.napi_env, value: f64) !napi.napi_value {
    var result: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_double(env, value, &result));
    return result;
}

/// Build the JS rejection message for a `walk_invalid_data` error (port of
/// `iofs::walker_error_to_napi`): `Native directory scan failed for
/// {path}: {message}`. `err_info` must have been filled by the failing walk.
pub fn invalidDataMsg(alloc: std.mem.Allocator, err_info: *const walker.WalkErrInfo) ![]const u8 {
    return std.fmt.allocPrint(alloc, "Native directory scan failed for {s}: {s}", .{ err_info.path, err_info.message });
}

/// Invalidate the walker scan cache.
///
/// With a path, removes entries for roots containing that path; without,
/// clears the entire cache (port of `iofs::invalidate_fs_scan_cache`).
/// Core variant used by the napi export and by tests.
pub fn invalidateFsScanCachePath(path: ?[]const u8) void {
    if (path) |p| walker.invalidatePathString(p) else walker.invalidateAll();
}

/// N-API export: `invalidateFsScanCache(path?: string | null): void`.
pub fn invalidateFsScanCache(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    var argv: [1]napi.napi_value = undefined;
    var argc: usize = 1;
    _ = napi.napi_get_cb_info(env, info, &argc, &argv, null, null);
    var invalidated = false;
    if (argc >= 1) {
        var t: napi.napi_valuetype = undefined;
        if (napi.napi_typeof(env, argv[0], &t) == .ok and t == .string) {
            const path = napi.getString(env, argv[0], std.heap.c_allocator) catch return napi.nullValue();
            defer std.heap.c_allocator.free(path);
            invalidateFsScanCachePath(path);
            invalidated = true;
        }
    }
    if (!invalidated) invalidateFsScanCachePath(null);
    var und: napi.napi_value = undefined;
    _ = napi.napi_get_undefined(env, &und);
    return und;
}

/// Register the `FileType` enum object (mirrors the Rust `#[napi] enum`:
/// a plain object with non-enumerable, non-writable, non-configurable
/// properties).
pub fn registerFileType(env: napi.napi_env, exports: napi.napi_value) void {
    var obj: napi.napi_value = undefined;
    if (napi.napi_create_object(env, &obj) != .ok) return;
    const props = [_]napi.napi_property_descriptor{
        intProp(env, "File", 1) catch return,
        intProp(env, "Dir", 2) catch return,
        intProp(env, "Symlink", 3) catch return,
    };
    if (napi.napi_define_properties(env, obj, props.len, &props) != .ok) return;
    _ = napi.napi_set_named_property(env, exports, "FileType", obj);
}

fn intProp(env: napi.napi_env, name: [*:0]const u8, value: i32) !napi.napi_property_descriptor {
    const v = try napi.createInt32(env, value);
    return .{ .utf8name = name, .name = null, .method = null, .getter = null, .setter = null, .value = v, .attributes = .none, .data = null };
}
