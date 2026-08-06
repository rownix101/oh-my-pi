//! N-API wrapper (wave 1c) for the snapcompact core — async
//! `renderSnapcompactPng` and sync `snapcompactSupportedChars`.
//!
//! Argument coercion and error messages are Rust-addon-parity (napi-rs
//! `#[napi(object)]` + `Error::from_reason` semantics), verified against
//! `packages/natives/native/pi_natives.linux-x64-modern.node`:
//!
//! - `renderSnapcompactPng(text, options)` — `options.size` is required
//!   (missing/`undefined` → plain `Error` "Missing field `size`"); absent or
//!   `undefined` optional fields fall back to the core's defaults
//!   (`"5x8"`/`"sent"`/natural cell/1/1/auto); `null` or wrong-typed fields
//!   fail with the exact napi-rs conversion messages
//!   (`Failed to convert … on SnapcompactRenderOptions.{field}`); a
//!   `null`/`undefined` options object surfaces the host's own
//!   "X is not an object" TypeError. Renders on a libuv worker; resolves
//!   with the base64 (ASCII) of the PNG, rejects with the documented
//!   `RenderError` messages from `snapcompact.zig`.
//! - `snapcompactSupportedChars(font, chars)` — sync; the subset of `chars`
//!   the font renders, or the same error messages thrown synchronously.
//!   `font: "silver"` rejects with the deferred message (wave-2 TTF
//!   rasterization, per the core's contract).
//!
//! Zig unit tests for the pure helpers (message mapping, defaults) live at
//! the bottom; they run via `zig test` (tests.zig is the project test root
//! and is owned by the main agent — this module is not imported there).

const std = @import("std");
const napi = @import("napi.zig");
const task = @import("task.zig");
const snapcompact = @import("snapcompact.zig");

/// Rust struct name used in napi-rs's per-field conversion errors.
const STRUCT_NAME = "SnapcompactRenderOptions";

// ============================================================================
// Args / result types
// ============================================================================

/// Parsed call arguments. `text`, `font`, `variant` are owned; the core's
/// `RenderOptions` borrows `font`/`variant` for the duration of `execute`
/// (this struct lives for the whole async work).
const Args = struct {
    text: []const u8,
    size: u32,
    font: ?[]const u8 = null,
    cell_width: ?u32 = null,
    cell_height: ?u32 = null,
    variant: ?[]const u8 = null,
    line_repeat: ?u32 = null,
    stretch: ?bool = null,
    columns: ?u32 = null,

    pub fn deinit(self: *const Args, alloc: std.mem.Allocator) void {
        alloc.free(self.text);
        if (self.font) |f| alloc.free(f);
        if (self.variant) |v| alloc.free(v);
    }
};

/// Worker result: either the PNG bytes or an already-formatted rejection
/// message. A `.reject_msg` is transferred to the `Settle` machinery (which
/// frees it after creating the JS error), so it is NOT freed here.
const RenderResult = union(enum) {
    png: []const u8,
    reject_msg: []const u8,

    pub fn deinit(self: *const RenderResult, alloc: std.mem.Allocator) void {
        switch (self.*) {
            .png => |p| alloc.free(p),
            .reject_msg => {},
        }
    }
};

// ============================================================================
// Error helpers (napi-rs parity)
// ============================================================================

/// Throw a JS `Error` (plain, not TypeError — napi-rs conversion failures
/// are generic `Error`s) with `msg`, and signal the callback to return null.
fn throwMsg(env: napi.napi_env, msg: []const u8) error{Thrown} {
    const err_value = napi.createString(env, msg) catch return error.Thrown;
    var err: napi.napi_value = undefined;
    if (napi.napi_create_error(env, null, err_value, &err) != .ok) return error.Thrown;
    _ = napi.napi_throw(env, err);
    return error.Thrown;
}

fn throwFmt(env: napi.napi_env, alloc: std.mem.Allocator, comptime fmt: []const u8, fmt_args: anytype) error{Thrown} {
    const msg = std.fmt.allocPrint(alloc, fmt, fmt_args) catch return error.Thrown;
    defer alloc.free(msg);
    return throwMsg(env, msg);
}

/// napi-rs `get_named_property_raw`: a missing/`undefined` property is
/// reported by the caller; a `null`/`undefined` *receiver* makes the host
/// throw its own "X is not an object" TypeError (pending exception), which
/// we surface. Hosts that reject primitive receivers outright behave as if
/// the property were missing.
fn readNamed(env: napi.napi_env, obj: napi.napi_value, name: [*:0]const u8) !napi.napi_value {
    var value: napi.napi_value = undefined;
    switch (napi.napi_get_named_property(env, obj, name, &value)) {
        .ok => return value,
        .pending_exception => return error.Thrown,
        else => return throwMsg(env, "Missing field `size`"),
    }
}

fn valueTypeName(t: napi.napi_valuetype) []const u8 {
    return switch (t) {
        .undefined => "Undefined",
        .null => "Null",
        .boolean => "Boolean",
        .number => "Number",
        .string => "String",
        .symbol => "Symbol",
        .object => "Object",
        .function => "Function",
        .external => "External",
        .bigint => "BigInt",
    };
}

/// napi-rs `FromNapiValue for u32` failure:
/// `Failed to convert napi value {ValueType:?} into rust type `u32` on …`
fn u32ConversionError(env: napi.napi_env, alloc: std.mem.Allocator, value: napi.napi_value, t: napi.napi_valuetype, field: []const u8) ![]const u8 {
    _ = env;
    _ = value;
    return std.fmt.allocPrint(alloc, "Failed to convert napi value {s} into rust type `u32` on {s}.{s}", .{ valueTypeName(t), STRUCT_NAME, field });
}

/// napi-rs `FromNapiValue for String` failure — the `{v}` display mirrors
/// `check_status_and_type` (booleans/numbers/bigints coerce to strings with
/// a trailing space, objects render via `JSON.stringify`, functions show
/// their `name`). `field == null` → top-level argument (no decoration).
fn stringConversionError(env: napi.napi_env, alloc: std.mem.Allocator, value: napi.napi_value, field: ?[]const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "Failed to convert JavaScript value `");

    var t: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, value, &t));
    if (t == .function) {
        var name: napi.napi_value = undefined;
        if (napi.napi_get_named_property(env, value, "name", &name) != .ok) return error.Thrown;
        var nt: napi.napi_valuetype = undefined;
        try napi.check(env, napi.napi_typeof(env, name, &nt));
        if (nt != .string) {
            // napi-rs `Function::name()` fails on a missing `name` property
            // and that inner error replaces the whole display message.
            out.clearRetainingCapacity();
            try out.appendSlice(alloc, "Failed to convert JavaScript value `Undefined` into rust type `String`");
        } else {
            const s = try napi.getString(env, name, alloc);
            defer alloc.free(s);
            if (s.len == 0) {
                try out.appendSlice(alloc, "function anonymous(..) ");
            } else {
                try out.appendSlice(alloc, "function ");
                try out.appendSlice(alloc, s);
                try out.appendSlice(alloc, "(..) ");
            }
        }
    } else {
        const display = try valueDisplay(env, alloc, value, t);
        defer alloc.free(display);
        try out.appendSlice(alloc, display);
    }

    try out.appendSlice(alloc, "` into rust type `String`");
    if (field) |f| {
        try out.appendSlice(alloc, " on ");
        try out.appendSlice(alloc, STRUCT_NAME);
        try out.appendSlice(alloc, ".");
        try out.appendSlice(alloc, f);
    }
    return out.toOwnedSlice(alloc);
}

/// The `{v}` part of the string conversion message for a non-function value.
/// Boolean/Number/BigInt displays come from the host's `String(value)`
/// coercion — exactly what napi-rs does (`check_status_and_type`), so the
/// output is pixel-parity regardless of host number formatting.
fn valueDisplay(env: napi.napi_env, alloc: std.mem.Allocator, value: napi.napi_value, t: napi.napi_valuetype) ![]const u8 {
    switch (t) {
        .null => return alloc.dupe(u8, "Null"),
        .undefined => return alloc.dupe(u8, "Undefined"),
        .boolean, .number, .bigint => {
            var coerced: napi.napi_value = undefined;
            try napi.check(env, napi.napi_coerce_to_string(env, value, &coerced));
            const s = try napi.getString(env, coerced, alloc);
            defer alloc.free(s);
            return std.fmt.allocPrint(alloc, "{s} {s} ", .{ valueTypeName(t), s });
        },
        .symbol => return alloc.dupe(u8, "Symbol"),
        .external => return alloc.dupe(u8, "External"),
        .object => {
            const json = try jsonStringify(env, alloc, value);
            defer alloc.free(json);
            return std.fmt.allocPrint(alloc, "Object {s}", .{json});
        },
        .string => return alloc.dupe(u8, "String"), // unreachable: callers check
        .function => unreachable, // handled by stringConversionError
    }
}

/// `JSON.stringify(value)` via the host — pixel-parity with napi-rs (which
/// does exactly this), including `NaN`→null and circular-structure TypeErrors
/// (the host's pending exception then surfaces).
fn jsonStringify(env: napi.napi_env, alloc: std.mem.Allocator, value: napi.napi_value) ![]const u8 {
    var global: napi.napi_value = undefined;
    try napi.check(env, napi.napi_get_global(env, &global));
    var json: napi.napi_value = undefined;
    try napi.check(env, napi.napi_get_named_property(env, global, "JSON", &json));
    var stringify: napi.napi_value = undefined;
    try napi.check(env, napi.napi_get_named_property(env, json, "stringify", &stringify));
    var out: napi.napi_value = undefined;
    const argv = [_]napi.napi_value{value};
    try napi.check(env, napi.napi_call_function(env, json, stringify, 1, &argv, &out));
    return napi.getString(env, out, alloc);
}

/// Rust `{:?}` string Debug formatting used by the addon's messages: quoted,
/// with `\`, `"`, `\n`, `\r`, `\t`, `\0` escaped and other control
/// characters as `\u{…}`.
fn rustDebugString(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(alloc, "\\\""),
            '\\' => try out.appendSlice(alloc, "\\\\"),
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            0 => try out.appendSlice(alloc, "\\0"),
            else => {
                if (c < 0x20 or c == 0x7f) {
                    var hex_buf: [8]u8 = undefined;
                    const hex = try std.fmt.bufPrint(&hex_buf, "\\u{{{x}}}", .{c});
                    try out.appendSlice(alloc, hex);
                } else {
                    try out.append(alloc, c);
                }
            },
        }
    }
    try out.append(alloc, '"');
    return out.toOwnedSlice(alloc);
}

// ============================================================================
// Option parsing (main thread, Rust-addon coercion parity)
// ============================================================================

fn readRequiredU32(env: napi.napi_env, alloc: std.mem.Allocator, obj: napi.napi_value, name: [*:0]const u8) !u32 {
    const value = try readNamed(env, obj, name);
    var t: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, value, &t));
    if (t == .undefined) return throwMsg(env, "Missing field `size`");
    if (t != .number) {
        const msg = try u32ConversionError(env, alloc, value, t, std.mem.span(name));
        defer alloc.free(msg);
        return throwMsg(env, msg);
    }
    return napi.getU32(env, value);
}

fn readOptionalU32(env: napi.napi_env, alloc: std.mem.Allocator, obj: napi.napi_value, name: [*:0]const u8) !?u32 {
    const value = try readNamed(env, obj, name);
    var t: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, value, &t));
    if (t == .undefined) return null;
    if (t != .number) {
        const msg = try u32ConversionError(env, alloc, value, t, std.mem.span(name));
        defer alloc.free(msg);
        return throwMsg(env, msg);
    }
    return @as(?u32, try napi.getU32(env, value));
}

fn readOptionalBool(env: napi.napi_env, alloc: std.mem.Allocator, obj: napi.napi_value, name: [*:0]const u8) !?bool {
    const value = try readNamed(env, obj, name);
    var t: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, value, &t));
    if (t == .undefined) return null;
    if (t != .boolean) return throwFmt(env, alloc, "Failed to convert napi value into rust type `bool` on {s}.{s}", .{ STRUCT_NAME, name });
    return @as(?bool, try napi.getBool(env, value));
}

fn readOptionalString(env: napi.napi_env, alloc: std.mem.Allocator, obj: napi.napi_value, name: [*:0]const u8) !?[]const u8 {
    const value = try readNamed(env, obj, name);
    var t: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, value, &t));
    if (t == .undefined) return null;
    if (t != .string) {
        const msg = try stringConversionError(env, alloc, value, std.mem.span(name));
        defer alloc.free(msg);
        return throwMsg(env, msg);
    }
    return @as(?[]const u8, try napi.getString(env, value, alloc));
}

/// Top-level `String` argument conversion (no field decoration), matching
/// `FromNapiValue for String` at the function-arg level.
fn getParamString(env: napi.napi_env, alloc: std.mem.Allocator, value: napi.napi_value) ![]const u8 {
    var t: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, value, &t));
    if (t != .string) {
        const msg = try stringConversionError(env, alloc, value, null);
        defer alloc.free(msg);
        return throwMsg(env, msg);
    }
    return napi.getString(env, value, alloc);
}

fn buildArgs(env: napi.napi_env, info: napi.napi_callback_info, alloc: std.mem.Allocator) anyerror!Args {
    const argv = try napi.args(env, info, 2); // "too few arguments" TypeError
    var args = Args{ .text = try getParamString(env, alloc, argv[0]), .size = 0 };
    errdefer args.deinit(alloc);

    // Options object: `undefined` property values fall back to the core's
    // defaults; `null`/wrong types fail with the napi-rs messages above; a
    // null/undefined options object surfaces the host's "X is not an object".
    const obj = argv[1];
    args.size = try readRequiredU32(env, alloc, obj, "size");
    args.font = try readOptionalString(env, alloc, obj, "font");
    args.cell_width = try readOptionalU32(env, alloc, obj, "cellWidth");
    args.cell_height = try readOptionalU32(env, alloc, obj, "cellHeight");
    args.variant = try readOptionalString(env, alloc, obj, "variant");
    args.line_repeat = try readOptionalU32(env, alloc, obj, "lineRepeat");
    args.stretch = try readOptionalBool(env, alloc, obj, "stretch");
    args.columns = try readOptionalU32(env, alloc, obj, "columns");
    return args;
}

// ============================================================================
// Async render
// ============================================================================

/// Natural cell pitch of each bundled bitmap font (used to format the
/// `GridEmpty` message exactly like the Rust addon, whose target cells fall
/// back to the font's natural pitch). Delegates to the core's table —
/// `snapcompact.naturalCell` — which returns null for unknown names and the
/// deferred Silver (both unreachable here: the core validates the font
/// before any grid math, so a fallback to the 5x8 pitch is purely
/// defensive).
fn gridMessageCells(font: []const u8) snapcompact.FontSpec {
    return snapcompact.naturalCell(font) orelse .{ .natural_w = 5, .natural_h = 8 };
}

/// Format a core `RenderError` into the Rust addon's exact JS message
/// (templates documented in `snapcompact.zig`). `error.OutOfMemory` is
/// re-raised (the reject path falls back to the bare error name).
fn formatRenderError(alloc: std.mem.Allocator, err: snapcompact.RenderError, args: *const Args) anyerror![]const u8 {
    return switch (err) {
        error.InvalidFrameSize => std.fmt.allocPrint(alloc, "Invalid frame size {d}: expected 1..={d}", .{ args.size, snapcompact.MAX_FRAME_SIZE }),
        error.UnknownFont => blk: {
            const quoted = try rustDebugString(alloc, args.font orelse "5x8");
            defer alloc.free(quoted);
            break :blk std.fmt.allocPrint(alloc, "Unknown snapcompact font {s}: expected \"5x8\", \"8x8\", \"6x12\", \"8x13\", or \"silver\"", .{quoted});
        },
        error.SilverDeferred => alloc.dupe(u8, "Snapcompact font \"silver\" is not yet supported (TrueType rasterization is deferred to wave 2); use \"5x8\", \"8x8\", \"6x12\", or \"8x13\""),
        error.UnknownVariant => blk: {
            const quoted = try rustDebugString(alloc, args.variant orelse "sent");
            defer alloc.free(quoted);
            break :blk std.fmt.allocPrint(alloc, "Unknown snapcompact variant {s}: expected \"sent\" or \"bw\"", .{quoted});
        },
        error.InvalidColumns => std.fmt.allocPrint(alloc, "Invalid snapcompact columns {d}: expected 1 or 2", .{args.columns orelse 1}),
        error.GridEmpty => blk: {
            const natural = gridMessageCells(args.font orelse "5x8");
            const target_w = @max(@as(usize, args.cell_width orelse @intCast(natural.natural_w)), 1);
            const target_h = @max(@as(usize, args.cell_height orelse @intCast(natural.natural_h)), 1);
            const repeat = @max(@as(usize, args.line_repeat orelse 1), 1);
            break :blk std.fmt.allocPrint(alloc, "Frame size {d} cannot fit a {d}x{d} cell grid (repeat {d})", .{ args.size, target_w, target_h, repeat });
        },
        error.InvalidUtf8 => alloc.dupe(u8, "text must be valid UTF-8"),
        error.OutOfMemory => return error.OutOfMemory,
    };
}

/// Same mapping for the sync `snapcompactSupportedChars` path (only font/
/// text errors are reachable there).
fn formatSupportedCharsError(alloc: std.mem.Allocator, err: snapcompact.RenderError, font_name: []const u8) anyerror![]const u8 {
    return switch (err) {
        error.UnknownFont => blk: {
            const quoted = try rustDebugString(alloc, font_name);
            defer alloc.free(quoted);
            break :blk std.fmt.allocPrint(alloc, "Unknown snapcompact font {s}: expected \"5x8\", \"8x8\", \"6x12\", \"8x13\", or \"silver\"", .{quoted});
        },
        error.SilverDeferred => alloc.dupe(u8, "Snapcompact font \"silver\" is not yet supported (TrueType rasterization is deferred to wave 2); use \"5x8\", \"8x8\", \"6x12\", or \"8x13\""),
        error.InvalidUtf8 => alloc.dupe(u8, "text must be valid UTF-8"),
        error.OutOfMemory => return error.OutOfMemory,
        else => |e| alloc.dupe(u8, @errorName(e)),
    };
}

fn renderBlocking(alloc: std.mem.Allocator, args: *const Args) anyerror!RenderResult {
    const options = snapcompact.RenderOptions{
        .size = args.size,
        .font = args.font,
        .cell_width = args.cell_width,
        .cell_height = args.cell_height,
        .variant = args.variant,
        .line_repeat = args.line_repeat,
        .stretch = args.stretch,
        .columns = args.columns,
    };
    if (snapcompact.renderPng(alloc, args.text, options)) |png| {
        return .{ .png = png };
    } else |e| {
        return .{ .reject_msg = try formatRenderError(alloc, e, args) };
    }
}

fn renderComplete(env: napi.napi_env, result: *RenderResult) anyerror!task.Settle {
    switch (result.*) {
        .png => |png| {
            const b64_len = std.base64.standard.Encoder.calcSize(png.len);
            const buf = try std.heap.c_allocator.alloc(u8, b64_len);
            defer std.heap.c_allocator.free(buf);
            const encoded = std.base64.standard.Encoder.encode(buf, png);
            return .{ .resolve = try napi.createString(env, encoded) };
        },
        .reject_msg => |msg| return .{ .reject = msg },
    }
}

pub fn renderSnapcompactPng(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return task.runAsyncSettle(env, info, Args, RenderResult, buildArgs, renderBlocking, renderComplete);
}

// ============================================================================
// Sync supportedChars
// ============================================================================

pub fn snapcompactSupportedChars(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    const alloc = std.heap.c_allocator;
    const argv = napi.args(env, info, 2) catch return napi.nullValue();
    const font = getParamString(env, alloc, argv[0]) catch return napi.nullValue();
    defer alloc.free(font);
    const chars = getParamString(env, alloc, argv[1]) catch return napi.nullValue();
    defer alloc.free(chars);

    const subset = snapcompact.supportedChars(alloc, font, chars) catch |e| {
        const msg = formatSupportedCharsError(alloc, e, font) catch return napi.nullValue();
        defer alloc.free(msg);
        throwMsg(env, msg) catch {};
        return napi.nullValue();
    };
    defer alloc.free(subset);
    return napi.createString(env, subset) catch napi.nullValue();
}

// ============================================================================
// Unit tests (pure helpers; run via `zig test` — tests.zig owns the project
// test root and is not editable here)
// ============================================================================

const testing = std.testing;

fn testArgs() Args {
    return .{ .text = "hello", .size = 128 };
}

test "formatRenderError maps every RenderError to the documented message" {
    const alloc = testing.allocator;
    var args = testArgs();

    // InvalidFrameSize — size as parsed (u32 wrap included).
    {
        const msg = try formatRenderError(alloc, error.InvalidFrameSize, &args);
        defer alloc.free(msg);
        try testing.expectEqualStrings("Invalid frame size 128: expected 1..=16384", msg);
    }
    args.size = 0;
    {
        const msg = try formatRenderError(alloc, error.InvalidFrameSize, &args);
        defer alloc.free(msg);
        try testing.expectEqualStrings("Invalid frame size 0: expected 1..=16384", msg);
    }

    // UnknownFont — defaults (font null → "5x8" never errors, so use a real name).
    args.size = 128;
    const nine = try alloc.dupe(u8, "9x9");
    defer alloc.free(nine);
    args.font = nine;
    {
        const msg = try formatRenderError(alloc, error.UnknownFont, &args);
        defer alloc.free(msg);
        try testing.expectEqualStrings("Unknown snapcompact font \"9x9\": expected \"5x8\", \"8x8\", \"6x12\", \"8x13\", or \"silver\"", msg);
    }

    // SilverDeferred — exact deferred message.
    {
        const msg = try formatRenderError(alloc, error.SilverDeferred, &args);
        defer alloc.free(msg);
        try testing.expectEqualStrings("Snapcompact font \"silver\" is not yet supported (TrueType rasterization is deferred to wave 2); use \"5x8\", \"8x8\", \"6x12\", or \"8x13\"", msg);
    }

    // UnknownVariant — default variant spelling.
    args.font = null;
    const zebra = try alloc.dupe(u8, "zebra");
    defer alloc.free(zebra);
    args.variant = zebra;
    {
        const msg = try formatRenderError(alloc, error.UnknownVariant, &args);
        defer alloc.free(msg);
        try testing.expectEqualStrings("Unknown snapcompact variant \"zebra\": expected \"sent\" or \"bw\"", msg);
    }
    args.variant = null;

    // InvalidColumns — parsed value.
    args.columns = 3;
    {
        const msg = try formatRenderError(alloc, error.InvalidColumns, &args);
        defer alloc.free(msg);
        try testing.expectEqualStrings("Invalid snapcompact columns 3: expected 1 or 2", msg);
    }
    args.columns = null;

    // GridEmpty — defaults resolve to the 5x8 natural cell and repeat 1.
    args.size = 1;
    {
        const msg = try formatRenderError(alloc, error.GridEmpty, &args);
        defer alloc.free(msg);
        try testing.expectEqualStrings("Frame size 1 cannot fit a 5x8 cell grid (repeat 1)", msg);
    }

    // GridEmpty — explicit cells/repeat, clamped like the core.
    args.size = 128;
    args.cell_width = 0;
    args.cell_height = 9;
    args.line_repeat = 2;
    {
        const msg = try formatRenderError(alloc, error.GridEmpty, &args);
        defer alloc.free(msg);
        try testing.expectEqualStrings("Frame size 128 cannot fit a 1x9 cell grid (repeat 2)", msg);
    }

    // InvalidUtf8.
    {
        const msg = try formatRenderError(alloc, error.InvalidUtf8, &args);
        defer alloc.free(msg);
        try testing.expectEqualStrings("text must be valid UTF-8", msg);
    }
}

test "formatSupportedCharsError maps font errors" {
    const alloc = testing.allocator;
    {
        const msg = try formatSupportedCharsError(alloc, error.UnknownFont, "9x9");
        defer alloc.free(msg);
        try testing.expectEqualStrings("Unknown snapcompact font \"9x9\": expected \"5x8\", \"8x8\", \"6x12\", \"8x13\", or \"silver\"", msg);
    }
    {
        const msg = try formatSupportedCharsError(alloc, error.SilverDeferred, "silver");
        defer alloc.free(msg);
        try testing.expectEqualStrings("Snapcompact font \"silver\" is not yet supported (TrueType rasterization is deferred to wave 2); use \"5x8\", \"8x8\", \"6x12\", or \"8x13\"", msg);
    }
}

test "empty options default to the core's 5x8/sent/1 defaults" {
    // An all-null Args (the parse result of `{}` plus a size) maps onto a
    // RenderOptions where the core applies font "5x8", variant "sent",
    // natural cells, repeat 1, stretch auto, columns 1 — it must render
    // without UnknownFont/UnknownVariant errors.
    const alloc = testing.allocator;
    const args = testArgs();
    const options = snapcompact.RenderOptions{
        .size = args.size,
        .font = args.font,
        .cell_width = args.cell_width,
        .cell_height = args.cell_height,
        .variant = args.variant,
        .line_repeat = args.line_repeat,
        .stretch = args.stretch,
        .columns = args.columns,
    };
    const png = try snapcompact.renderPng(alloc, args.text, options);
    defer alloc.free(png);
    try testing.expect(png.len > 8);
    try testing.expectEqualSlices(u8, &.{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' }, png[0..8]);

    // The wrapper's grid-message defaults agree with the core's defaults.
    try testing.expectEqual(@as(usize, 5), snapcompact.naturalCell("5x8").?.natural_w);
    try testing.expectEqual(@as(usize, 8), snapcompact.naturalCell("5x8").?.natural_h);
    try testing.expectEqual(@as(usize, 8), snapcompact.naturalCell("8x8").?.natural_w);
    try testing.expectEqual(@as(usize, 6), snapcompact.naturalCell("6x12").?.natural_w);
    try testing.expectEqual(@as(usize, 13), snapcompact.naturalCell("8x13").?.natural_h);
}

test "base64 encoding matches the Rust addon transport" {
    const alloc = testing.allocator;
    const args = testArgs();
    const options = snapcompact.RenderOptions{ .size = args.size, .font = args.font };
    const png = try snapcompact.renderPng(alloc, args.text, options);
    defer alloc.free(png);

    // Same encode step renderComplete applies to the PNG bytes.
    const b64_len = std.base64.standard.Encoder.calcSize(png.len);
    const buf = try alloc.alloc(u8, b64_len);
    defer alloc.free(buf);
    const encoded = std.base64.standard.Encoder.encode(buf, png);

    // Round-trips to the exact PNG bytes (the Rust addon returns base64 of
    // the same PNG payload).
    const decoded = try alloc.alloc(u8, png.len);
    defer alloc.free(decoded);
    try std.base64.standard.Decoder.decode(decoded, encoded);
    try testing.expectEqualSlices(u8, png, decoded);
}

test "rustDebugString quotes like Rust {:?}" {
    const alloc = testing.allocator;
    const s = try rustDebugString(alloc, "9x9");
    defer alloc.free(s);
    try testing.expectEqualStrings("\"9x9\"", s);

    const s2 = try rustDebugString(alloc, "a\"b\\c\nd");
    defer alloc.free(s2);
    try testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\"", s2);
}
