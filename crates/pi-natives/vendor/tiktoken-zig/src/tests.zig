//! Aggregate test root for `zig build test`.
//!
//! Importing each module pulls in its `test` blocks; the golden cross-validation
//! against the Rust reference vectors is in golden_test.zig.

const std = @import("std");

test {
    _ = @import("unicode.zig");
    _ = @import("regex.zig");
    _ = @import("pretok.zig");
    _ = @import("simd_bytes.zig");
    _ = @import("simd_min.zig");
    _ = @import("rank_cache.zig");
    _ = @import("thread_pool.zig");
    _ = @import("core_bpe.zig");
    _ = @import("encodings.zig");
    _ = @import("model.zig");
    _ = @import("tokenizer.zig");
    _ = @import("api.zig");
    _ = @import("singleton.zig");
}

test {
    _ = @import("golden_test.zig");
}
