//! Context sizes for OpenAI models.
//!
//! Port of `get_context_size` from tiktoken-rs (src/model.rs). The order of
//! the prefix checks is significant and must match the Rust reference exactly.

const std = @import("std");

const ContextEntry = struct {
    prefixes: []const []const u8,
    size: usize,
};

/// Rows in this exact order — first matching prefix wins, mirroring the
/// sequential `starts_with_any!` checks in the Rust reference.
const CONTEXT_TABLE = [_]ContextEntry{
    .{ .prefixes = &.{ "gpt-5.4-mini", "gpt-5.4-nano" }, .size = 400_000 },
    .{ .prefixes = &.{ "gpt-5.4" }, .size = 1_050_000 },
    .{ .prefixes = &.{ "gpt-5.3-codex-spark" }, .size = 128_000 },
    .{ .prefixes = &.{ "gpt-5" }, .size = 400_000 },
    .{ .prefixes = &.{ "codex-mini" }, .size = 200_000 },
    .{ .prefixes = &.{ "gpt-oss" }, .size = 131_072 },
    .{ .prefixes = &.{ "o1-mini", "o1-preview" }, .size = 128_000 },
    .{ .prefixes = &.{ "o1", "o3", "o4" }, .size = 200_000 },
    .{ .prefixes = &.{ "gpt-4.1" }, .size = 1_047_576 },
    .{ .prefixes = &.{ "chatgpt-4o", "gpt-4o" }, .size = 128_000 },
    .{ .prefixes = &.{ "gpt-4.5" }, .size = 128_000 },
    .{ .prefixes = &.{ "gpt-4-turbo-" }, .size = 128_000 },
    .{ .prefixes = &.{ "gpt-4-0125" }, .size = 128_000 },
    .{ .prefixes = &.{ "gpt-4-1106" }, .size = 128_000 },
    .{ .prefixes = &.{ "gpt-4-32k" }, .size = 32_768 },
    .{ .prefixes = &.{ "gpt-4" }, .size = 8192 },
    .{ .prefixes = &.{ "gpt-3.5-turbo-0125" }, .size = 16_385 },
    .{ .prefixes = &.{ "gpt-3.5-turbo-1106" }, .size = 16_385 },
    .{ .prefixes = &.{ "gpt-3.5-turbo-16k" }, .size = 16_385 },
    .{ .prefixes = &.{ "gpt-3.5-turbo", "gpt-3.5", "gpt-35-turbo" }, .size = 16_385 },
    .{ .prefixes = &.{ "text-davinci-002", "text-davinci-003" }, .size = 4097 },
    .{ .prefixes = &.{ "ada", "babbage", "curie" }, .size = 2049 },
    .{ .prefixes = &.{ "code-cushman-001" }, .size = 2048 },
    .{ .prefixes = &.{ "code-davinci-002" }, .size = 8001 },
    .{ .prefixes = &.{ "davinci" }, .size = 2049 },
    .{ .prefixes = &.{ "text-ada-001", "text-babbage-001", "text-curie-001" }, .size = 2049 },
    .{ .prefixes = &.{ "text-embedding-ada-002" }, .size = 8192 },
};

/// Returns the context size of a specified model, or null if unrecognized.
pub fn getContextSize(model: []const u8) ?usize {
    if (std.mem.startsWith(u8, model, "ft:")) {
        const rest = model[3..];
        const colon = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
        return getContextSize(rest[0..colon]);
    }
    for (CONTEXT_TABLE) |entry| {
        for (entry.prefixes) |prefix| {
            if (std.mem.startsWith(u8, model, prefix)) return entry.size;
        }
    }
    return null;
}

test "finetuned context size" {
    try std.testing.expectEqual(
        getContextSize("ft:gpt-3.5-turbo-0125:custom"),
        getContextSize("gpt-3.5-turbo-0125"),
    );
    try std.testing.expectEqual(
        getContextSize("ft:gpt-4o:custom"),
        getContextSize("gpt-4o"),
    );
    try std.testing.expectEqual(@as(?usize, 1_050_000), getContextSize("ft:gpt-5.4:org:name:id"));
    try std.testing.expectEqual(@as(?usize, 400_000), getContextSize("ft:gpt-5.4-mini:org"));
}

test "o-series context size" {
    try std.testing.expectEqual(@as(?usize, 200_000), getContextSize("o1"));
    try std.testing.expectEqual(@as(?usize, 200_000), getContextSize("o1-pro"));
    try std.testing.expectEqual(@as(?usize, 128_000), getContextSize("o1-mini"));
    try std.testing.expectEqual(@as(?usize, 128_000), getContextSize("o1-preview"));
    try std.testing.expectEqual(@as(?usize, 200_000), getContextSize("o3"));
    try std.testing.expectEqual(@as(?usize, 200_000), getContextSize("o3-mini"));
    try std.testing.expectEqual(@as(?usize, 200_000), getContextSize("o3-pro"));
    try std.testing.expectEqual(@as(?usize, 200_000), getContextSize("o4-mini"));
}

test "gpt5 context size" {
    try std.testing.expectEqual(@as(?usize, 400_000), getContextSize("gpt-5"));
    try std.testing.expectEqual(@as(?usize, 400_000), getContextSize("gpt-5-mini"));
    try std.testing.expectEqual(@as(?usize, 400_000), getContextSize("gpt-5-nano"));
    try std.testing.expectEqual(@as(?usize, 1_050_000), getContextSize("gpt-5.4"));
    try std.testing.expectEqual(@as(?usize, 1_050_000), getContextSize("gpt-5.4-pro"));
    try std.testing.expectEqual(@as(?usize, 400_000), getContextSize("gpt-5.4-mini"));
    try std.testing.expectEqual(@as(?usize, 400_000), getContextSize("gpt-5.4-nano"));
    // gpt-5.2 / 5.3 / codex variants
    try std.testing.expectEqual(@as(?usize, 400_000), getContextSize("gpt-5.2"));
    try std.testing.expectEqual(@as(?usize, 400_000), getContextSize("gpt-5.2-pro"));
    try std.testing.expectEqual(@as(?usize, 400_000), getContextSize("gpt-5.2-codex"));
    try std.testing.expectEqual(@as(?usize, 400_000), getContextSize("gpt-5.3-codex"));
    try std.testing.expectEqual(@as(?usize, 128_000), getContextSize("gpt-5.3-codex-spark"));
    try std.testing.expectEqual(@as(?usize, 400_000), getContextSize("gpt-5.1-codex"));
    try std.testing.expectEqual(@as(?usize, 400_000), getContextSize("gpt-5.1-codex-mini"));
    try std.testing.expectEqual(@as(?usize, 400_000), getContextSize("gpt-5-codex"));
    try std.testing.expectEqual(@as(?usize, 200_000), getContextSize("codex-mini-latest"));
}

test "gpt4 context size" {
    try std.testing.expectEqual(@as(?usize, 128_000), getContextSize("gpt-4.5-preview"));
    try std.testing.expectEqual(@as(?usize, 1_047_576), getContextSize("gpt-4.1"));
    try std.testing.expectEqual(@as(?usize, 1_047_576), getContextSize("gpt-4.1-mini"));
    try std.testing.expectEqual(@as(?usize, 1_047_576), getContextSize("gpt-4.1-nano"));
    try std.testing.expectEqual(@as(?usize, 128_000), getContextSize("chatgpt-4o-latest"));
    try std.testing.expectEqual(@as(?usize, 128_000), getContextSize("gpt-4o"));
    try std.testing.expectEqual(@as(?usize, 128_000), getContextSize("gpt-4o-mini"));
}

test "gpt35 aliases" {
    // Common shorthand and Azure deployment name should resolve like gpt-3.5-turbo
    try std.testing.expectEqual(@as(?usize, 16_385), getContextSize("gpt-3.5"));
    try std.testing.expectEqual(@as(?usize, 16_385), getContextSize("gpt-35-turbo"));
}

test "unknown model returns null" {
    try std.testing.expectEqual(@as(?usize, null), getContextSize("foo"));
    try std.testing.expectEqual(@as(?usize, null), getContextSize("not-a-model"));
    try std.testing.expectEqual(@as(?usize, null), getContextSize(""));
}
