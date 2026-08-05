//! Minimal Node-API (N-API) bindings for Zig — pure extern declarations, no
//! C headers. Modeled on the proven pattern from `pithings/zigpty`
//! (MIT licensed), extended with typed arrays and array-of-strings helpers
//! used by the pi_natives surface.
//!
//! The whole addon crosses data as either scalars, typed arrays, or UTF-8
//! strings (JSON for structured payloads); async classes use a
//! thread-safe-function trampoline so native worker threads can post events
//! back to the JS thread.

const std = @import("std");

// Opaque handle types
pub const napi_env = *opaque {};
pub const napi_value = ?*opaque {};
pub const napi_ref = *opaque {};
pub const napi_callback_info = *opaque {};
pub const napi_threadsafe_function = *opaque {};
pub const napi_async_work = *opaque {};

pub const napi_status = enum(c_int) {
    ok = 0,
    invalid_arg,
    object_expected,
    string_expected,
    name_expected,
    function_expected,
    number_expected,
    boolean_expected,
    array_expected,
    generic_failure,
    pending_exception,
    cancelled,
    escape_called_twice,
    handle_scope_mismatch,
    callback_scope_mismatch,
    queue_full,
    closing,
    bigint_expected,
    date_expected,
    arraybuffer_expected,
    detachable_arraybuffer_expected,
    would_deadlock,
    no_external_buffers_allowed,
    cannot_run_js,
};

pub const napi_valuetype = enum(c_int) {
    undefined = 0,
    null,
    boolean,
    number,
    string,
    symbol,
    object,
    function,
    external,
    bigint,
};

pub const napi_typedarray_type = enum(c_int) {
    int8 = 0,
    uint8,
    uint8_clamped,
    int16,
    uint16,
    int32,
    uint32,
    float32,
    float64,
    bigint64,
    biguint64,
};

pub const napi_callback = *const fn (napi_env, napi_callback_info) callconv(.c) napi_value;
pub const napi_finalize = ?*const fn (napi_env, ?*anyopaque, ?*anyopaque) callconv(.c) void;
pub const napi_threadsafe_function_call_js = ?*const fn (napi_env, napi_value, ?*anyopaque, ?*anyopaque) callconv(.c) void;

pub const napi_threadsafe_function_release_mode = enum(c_int) {
    release = 0,
    abort = 1,
};

pub const napi_threadsafe_function_call_mode = enum(c_int) {
    nonblocking = 0,
    blocking = 1,
};

// --- Module registration ---

pub extern fn napi_module_register(mod: *NapiModule) void;

pub const NapiModule = extern struct {
    nm_version: c_int,
    nm_flags: c_uint,
    nm_filename: [*:0]const u8,
    nm_register_func: napi_callback,
    nm_modname: [*:0]const u8,
    nm_priv: ?*anyopaque,
    reserved: [4]?*anyopaque,
};

// --- Object creation ---

pub extern fn napi_create_object(env: napi_env, result: *napi_value) napi_status;
pub extern fn napi_set_named_property(env: napi_env, object: napi_value, name: [*:0]const u8, value: napi_value) napi_status;
pub extern fn napi_get_named_property(env: napi_env, object: napi_value, name: [*:0]const u8, result: *napi_value) napi_status;

// --- Value creation ---

pub extern fn napi_create_int32(env: napi_env, value: i32, result: *napi_value) napi_status;
pub extern fn napi_create_int64(env: napi_env, value: i64, result: *napi_value) napi_status;
pub extern fn napi_create_double(env: napi_env, value: f64, result: *napi_value) napi_status;
pub extern fn napi_create_string_utf8(env: napi_env, str: [*]const u8, length: usize, result: *napi_value) napi_status;
pub extern fn napi_get_undefined(env: napi_env, result: *napi_value) napi_status;
pub extern fn napi_get_null(env: napi_env, result: *napi_value) napi_status;
pub extern fn napi_get_boolean(env: napi_env, value: bool, result: *napi_value) napi_status;

// --- Value extraction ---

pub extern fn napi_get_value_int32(env: napi_env, value: napi_value, result: *i32) napi_status;
pub extern fn napi_get_value_uint32(env: napi_env, value: napi_value, result: *u32) napi_status;
pub extern fn napi_get_value_int64(env: napi_env, value: napi_value, result: *i64) napi_status;
pub extern fn napi_get_value_double(env: napi_env, value: napi_value, result: *f64) napi_status;
pub extern fn napi_get_value_bool(env: napi_env, value: napi_value, result: *bool) napi_status;
pub extern fn napi_get_value_string_utf8(env: napi_env, value: napi_value, buf: ?[*]u8, bufsize: usize, result: *usize) napi_status;

pub extern fn napi_typeof(env: napi_env, value: napi_value, result: *napi_valuetype) napi_status;
pub extern fn napi_create_uint32(env: napi_env, value: u32, result: *napi_value) napi_status;

// --- Typed arrays ---

pub extern fn napi_get_typedarray_info(
    env: napi_env,
    value: napi_value,
    type: *napi_typedarray_type,
    length: *usize,
    data: *?*anyopaque,
    arraybuffer: ?*napi_value,
    byte_offset: ?*usize,
) napi_status;
pub extern fn napi_create_arraybuffer(env: napi_env, byte_length: usize, data: *?*anyopaque, result: *napi_value) napi_status;
pub extern fn napi_create_typedarray(
    env: napi_env,
    type: napi_typedarray_type,
    length: usize,
    arraybuffer: napi_value,
    byte_offset: usize,
    result: *napi_value,
) napi_status;

// --- Callback args ---

pub extern fn napi_get_cb_info(
    env: napi_env,
    cbinfo: napi_callback_info,
    argc: *usize,
    argv: ?[*]napi_value,
    this_arg: ?*napi_value,
    data: ?*?*anyopaque,
) napi_status;

// --- Function creation ---

pub extern fn napi_create_function(
    env: napi_env,
    utf8name: ?[*:0]const u8,
    length: usize,
    cb: napi_callback,
    data: ?*anyopaque,
    result: *napi_value,
) napi_status;

// --- Error handling ---

pub extern fn napi_throw_error(env: napi_env, code: ?[*:0]const u8, msg: [*:0]const u8) napi_status;
pub extern fn napi_throw_type_error(env: napi_env, code: ?[*:0]const u8, msg: [*:0]const u8) napi_status;
pub extern fn napi_throw_range_error(env: napi_env, code: ?[*:0]const u8, msg: [*:0]const u8) napi_status;

// --- Array ---

pub extern fn napi_create_array(env: napi_env, result: *napi_value) napi_status;
pub extern fn napi_create_array_with_length(env: napi_env, length: usize, result: *napi_value) napi_status;
pub extern fn napi_get_array_length(env: napi_env, value: napi_value, result: *u32) napi_status;
pub extern fn napi_set_element(env: napi_env, object: napi_value, index: u32, value: napi_value) napi_status;
pub extern fn napi_get_element(env: napi_env, object: napi_value, index: u32, result: *napi_value) napi_status;

// --- ThreadSafeFunction (NAPI v4+) ---

pub extern fn napi_create_threadsafe_function(
    env: napi_env,
    func: ?napi_value,
    async_resource: ?napi_value,
    async_resource_name: napi_value,
    max_queue_size: usize,
    initial_thread_count: usize,
    thread_finalize_data: ?*anyopaque,
    thread_finalize_cb: napi_finalize,
    context: ?*anyopaque,
    call_js_cb: napi_threadsafe_function_call_js,
    result: *napi_threadsafe_function,
) napi_status;

pub extern fn napi_call_threadsafe_function(
    func: napi_threadsafe_function,
    data: ?*anyopaque,
    is_blocking: napi_threadsafe_function_call_mode,
) napi_status;

pub extern fn napi_release_threadsafe_function(
    func: napi_threadsafe_function,
    mode: napi_threadsafe_function_release_mode,
) napi_status;

pub extern fn napi_unref_threadsafe_function(env: napi_env, func: napi_threadsafe_function) napi_status;

// --- Helpers ---

pub const NAPI_AUTO_LENGTH: usize = @as(usize, @bitCast(@as(isize, -1)));

/// Sentinel error: the JS error was already thrown at the failure point; the
/// napi_callback wrapper must simply return null.

/// Null napi_value (the C convention for "returned an error"). A plain
/// `null` does not coerce to the non-optional `*opaque` type.
pub inline fn nullValue() napi_value {
    return null;
}

/// Check a napi_status, throw a JS error on failure.
pub inline fn check(env: napi_env, status: napi_status) !void {
    if (status != .ok) {
        _ = napi_throw_error(env, null, statusMsg(status));
        return error.NapiFailed;
    }
}

fn statusMsg(status: napi_status) [*:0]const u8 {
    return switch (status) {
        .ok => "ok",
        .invalid_arg => "invalid argument",
        .object_expected => "object expected",
        .string_expected => "string expected",
        .function_expected => "function expected",
        .number_expected => "number expected",
        .boolean_expected => "boolean expected",
        .generic_failure => "generic failure",
        .pending_exception => "pending exception",
        .queue_full => "queue full",
        .closing => "closing",
        .cancelled => "cancelled",
        else => "napi error",
    };
}

/// Create a JS string from a Zig slice.
pub inline fn createString(env: napi_env, str: []const u8) !napi_value {
    var result: napi_value = undefined;
    try check(env, napi_create_string_utf8(env, str.ptr, str.len, &result));
    return result;
}

/// Set a named property on a JS object.
pub inline fn setProp(env: napi_env, obj: napi_value, name: [*:0]const u8, val: napi_value) !void {
    try check(env, napi_set_named_property(env, obj, name, val));
}

/// Register a function export on the module's exports object.
pub fn registerFn(env: napi_env, exports: napi_value, name: [*:0]const u8, cb: napi_callback) void {
    var func: napi_value = undefined;
    if (napi_create_function(env, name, NAPI_AUTO_LENGTH, cb, null, &func) != .ok) return;
    _ = napi_set_named_property(env, exports, name, func);
}

/// Pull the first `n` callback arguments. Throws a TypeError when missing.
pub fn args(env: napi_env, info: napi_callback_info, comptime n: usize) ![n]napi_value {
    var argv: [n]napi_value = undefined;
    var argc: usize = n;
    try check(env, napi_get_cb_info(env, info, &argc, &argv, null, null));
    if (argc < n) {
        _ = napi_throw_type_error(env, null, "too few arguments");
        return error.Thrown;
    }
    return argv;
}

/// Read a JS string argument into a caller-allocated buffer.
pub fn getString(env: napi_env, value: napi_value, alloc: std.mem.Allocator) ![]const u8 {
    var len: usize = 0;
    // First call with a null buffer returns the byte length EXCLUDING the
    // null terminator (NAPI docs); the second call's result INCLUDES it.
    try check(env, napi_get_value_string_utf8(env, value, null, 0, &len));
    const buf = try alloc.alloc(u8, len + 1);
    var out_len: usize = 0;
    try check(env, napi_get_value_string_utf8(env, value, buf.ptr, buf.len, &out_len));
    // Bun's `result` counts bytes EXCLUDING the null terminator (unlike the
    // Node docs); `len` from the null-buffer probe also excludes it.
    return buf[0..out_len];
}

/// Read a JS array of strings into owned slices.
pub fn getStringArray(env: napi_env, value: napi_value, alloc: std.mem.Allocator) ![][]const u8 {
    var len: u32 = 0;
    try check(env, napi_get_array_length(env, value, &len));
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |s| alloc.free(s);
        out.deinit(alloc);
    }
    for (0..len) |i| {
        var el: napi_value = undefined;
        try check(env, napi_get_element(env, value, @intCast(i), &el));
        try out.append(alloc, try getString(env, el, alloc));
    }
    return out.toOwnedSlice(alloc);
}

/// Borrow a typed array argument as a slice of `T` (lifetime: the call).
pub fn getTypedArray(env: napi_env, value: napi_value, comptime T: type, expected: napi_typedarray_type) ![]const T {
    var t: napi_typedarray_type = undefined;
    var len: usize = 0;
    var data: ?*anyopaque = undefined;
    var ab: napi_value = undefined;
    var off: usize = 0;
    try check(env, napi_get_typedarray_info(env, value, &t, &len, &data, &ab, &off));
    if (t != expected or data == null) {
        _ = napi_throw_type_error(env, null, "expected typed array of unexpected element type");
        return error.Thrown;
    }
    const ptr: [*]T = @ptrCast(@alignCast(data.?));
    return ptr[0..len];
}

pub inline fn getF64Array(env: napi_env, value: napi_value) ![]const f64 {
    return getTypedArray(env, value, f64, .float64);
}

pub inline fn getF32Array(env: napi_env, value: napi_value) ![]const f32 {
    return getTypedArray(env, value, f32, .float32);
}

/// Copy `values` into a fresh JS Float64Array.
pub fn createF64Array(env: napi_env, values: []const f64) !napi_value {
    return createTypedArray(env, f64, values, .float64);
}

/// Copy `values` into a fresh JS Uint32Array.
pub fn createU32Array(env: napi_env, values: []const u32) !napi_value {
    return createTypedArray(env, u32, values, .uint32);
}

fn createTypedArray(env: napi_env, comptime T: type, values: []const T, ttype: napi_typedarray_type) !napi_value {
    var buf: ?*anyopaque = undefined;
    var ab: napi_value = undefined;
    try check(env, napi_create_arraybuffer(env, values.len * @sizeOf(T), &buf, &ab));
    const dst: [*]T = @ptrCast(@alignCast(buf.?));
    @memcpy(dst[0..values.len], values);
    var ta: napi_value = undefined;
    try check(env, napi_create_typedarray(env, ttype, values.len, ab, 0, &ta));
    return ta;
}

pub inline fn getU32(env: napi_env, value: napi_value) !u32 {
    var r: u32 = undefined;
    try check(env, napi_get_value_uint32(env, value, &r));
    return r;
}

pub inline fn getF64(env: napi_env, value: napi_value) !f64 {
    var r: f64 = undefined;
    try check(env, napi_get_value_double(env, value, &r));
    return r;
}
