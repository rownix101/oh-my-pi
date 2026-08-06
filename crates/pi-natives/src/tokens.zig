//! Token counting via the embedded tiktoken-zig tokenizer (MIT).
//!
//! The cl100k/o200k BPE rank tables are embedded in the addon binary
//! (`vendor/tiktoken-zig/src/assets/`); the tokenizers are process-lifetime,
//! thread-safe singletons built lazily on first use. Counts use ordinary
//! encoding (no special-token parsing), matching tiktoken-rs `encode_ordinary`
//! — the same contract the Rust addon and the previous AGPL-isolated
//! ztok-counter subprocess implemented.
//!
//! This replaced `crates/ztok-counter/` (vendored AGPL ztok + stdio JSON
//! subprocess): the license boundary is gone because tiktoken-zig is MIT, so
//! counting is a direct in-process call.

const std = @import("std");
const napi = @import("napi.zig");
const tik = @import("tiktoken_zig");

const c_alloc = std.heap.c_allocator;

const Encoding = enum { o200k, cl100k };

/// The tokenizer singleton for `encoding`. Thread-safe and process-lifetime
/// (built once under an internal spinlock, never freed).
fn bpeFor(encoding: Encoding) !*const tik.CoreBPE {
    return switch (encoding) {
        .o200k => try tik.o200kBaseSingleton(c_alloc),
        .cl100k => try tik.cl100kBaseSingleton(c_alloc),
    };
}

/// Count one JS string with ordinary encoding.
fn countString(bpe: *const tik.CoreBPE, env: napi.napi_env, value: napi.napi_value) !u64 {
    const s = try napi.getString(env, value, c_alloc);
    defer c_alloc.free(s);
    return @intCast(try bpe.countOrdinary(c_alloc, s));
}

/// Sum the count over a JS string or array of strings (the Rust addon's
/// `count_tokens` contract: an array returns the total across all elements).
fn countInput(bpe: *const tik.CoreBPE, env: napi.napi_env, input: napi.napi_value) !u64 {
    var t: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, input, &t));
    switch (t) {
        .string => return countString(bpe, env, input),
        .object => {
            var len: u32 = 0;
            try napi.check(env, napi.napi_get_array_length(env, input, &len));
            var total: u64 = 0;
            for (0..len) |i| {
                var el: napi.napi_value = undefined;
                try napi.check(env, napi.napi_get_element(env, input, @intCast(i), &el));
                total += try countString(bpe, env, el);
            }
            return total;
        },
        else => {
            _ = napi.napi_throw_type_error(env, null, "input must be a string or an array of strings");
            return error.Thrown;
        },
    }
}

fn countTokensInner(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    var argc: usize = 2;
    var argv: [2]napi.napi_value = undefined;
    try napi.check(env, napi.napi_get_cb_info(env, info, &argc, &argv, null, null));
    if (argc < 1 or argv[0] == null) {
        _ = napi.napi_throw_type_error(env, null, "too few arguments");
        return error.Thrown;
    }

    var encoding: Encoding = .o200k;
    if (argc >= 2 and argv[1] != null) {
        var vt: napi.napi_valuetype = undefined;
        try napi.check(env, napi.napi_typeof(env, argv[1].?, &vt));
        if (vt == .string) {
            const s = try napi.getString(env, argv[1].?, c_alloc);
            defer c_alloc.free(s);
            if (std.mem.eql(u8, s, "Cl100kBase")) {
                encoding = .cl100k;
            } else if (!std.mem.eql(u8, s, "O200kBase")) {
                _ = napi.napi_throw_type_error(env, null, "encoding must be O200kBase or Cl100kBase");
                return error.Thrown;
            }
        } else if (vt != .undefined and vt != .null) {
            _ = napi.napi_throw_type_error(env, null, "encoding must be O200kBase or Cl100kBase");
            return error.Thrown;
        }
    }

    const bpe = bpeFor(encoding) catch {
        _ = napi.napi_throw_error(env, null, "failed to initialize tokenizer");
        return error.Thrown;
    };
    const count = countInput(bpe, env, argv[0].?) catch |err| {
        if (err == error.Thrown) return error.Thrown;
        const msg = std.fmt.allocPrint(c_alloc, "token count failed: {s}", .{@errorName(err)}) catch "token count failed";
        defer c_alloc.free(msg);
        const msgz = c_alloc.dupeZ(u8, msg) catch "token count failed";
        defer c_alloc.free(msgz);
        _ = napi.napi_throw_error(env, null, msgz.ptr);
        return error.Thrown;
    };
    var result: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_uint32(env, @intCast(@min(count, std.math.maxInt(u32))), &result));
    return result;
}

pub fn countTokens(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return countTokensInner(env, info) catch return napi.nullValue();
}

// ─────────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "countOrdinary matches tiktoken reference counts" {
    const o200k = try tik.o200kBaseSingleton(testing.allocator);
    const cl100k = try tik.cl100kBaseSingleton(testing.allocator);

    // cl100k: "hello world" → 2 tokens; "" → 0.
    try testing.expectEqual(@as(usize, 2), try cl100k.countOrdinary(testing.allocator, "hello world"));
    try testing.expectEqual(@as(usize, 0), try cl100k.countOrdinary(testing.allocator, ""));
    // o200k: "hello world" → 2 tokens as well (both split at the space).
    try testing.expectEqual(@as(usize, 2), try o200k.countOrdinary(testing.allocator, "hello world"));

    // A longer sentence: counts are stable reference vectors (tiktoken-rs
    // golden output for the same strings).
    const sentence = "The quick brown fox jumps over the lazy dog";
    try testing.expectEqual(@as(usize, 9), try cl100k.countOrdinary(testing.allocator, sentence));
    try testing.expectEqual(@as(usize, 9), try o200k.countOrdinary(testing.allocator, sentence));
}
