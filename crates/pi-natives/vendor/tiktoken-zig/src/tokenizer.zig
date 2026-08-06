//! Tokenizer selection for OpenAI models.
//!
//! Port of `get_tokenizer` and the MODEL_TO_TOKENIZER /
//! MODEL_PREFIX_TO_TOKENIZER / EXTRA_MODEL_PREFIX_TO_TOKENIZER tables from
//! tiktoken-rs (src/tokenizer.rs). Lookup order matters: exact map first,
//! then the prefix tables in order.

const std = @import("std");

pub const Tokenizer = enum { o200k_harmony, o200k_base, cl100k_base, p50k_base, r50k_base, p50k_edit, gpt2 };

const TokenizerEntry = struct {
    name: []const u8,
    tokenizer: Tokenizer,
};

// Mirrors MODEL_TO_TOKENIZER in tiktoken-rs. Order is irrelevant for exact
// lookups (keys are unique) but is preserved from the reference.
const MODEL_TO_TOKENIZER = [_]TokenizerEntry{
    // reasoning
    .{ .name = "o1", .tokenizer = .o200k_base },
    .{ .name = "o3", .tokenizer = .o200k_base },
    .{ .name = "o4-mini", .tokenizer = .o200k_base },
    // chat
    .{ .name = "gpt-5", .tokenizer = .o200k_base },
    .{ .name = "gpt-4.1", .tokenizer = .o200k_base },
    .{ .name = "gpt-4o", .tokenizer = .o200k_base },
    .{ .name = "gpt-4", .tokenizer = .cl100k_base },
    .{ .name = "gpt-3.5-turbo", .tokenizer = .cl100k_base },
    .{ .name = "gpt-3.5", .tokenizer = .cl100k_base },      // Common shorthand
    .{ .name = "gpt-35-turbo", .tokenizer = .cl100k_base }, // Azure deployment name
    // base
    .{ .name = "davinci-002", .tokenizer = .cl100k_base },
    .{ .name = "babbage-002", .tokenizer = .cl100k_base },
    // embeddings
    .{ .name = "text-embedding-ada-002", .tokenizer = .cl100k_base },
    .{ .name = "text-embedding-3-small", .tokenizer = .cl100k_base },
    .{ .name = "text-embedding-3-large", .tokenizer = .cl100k_base },
    // DEPRECATED MODELS
    // text (DEPRECATED)
    .{ .name = "text-davinci-003", .tokenizer = .p50k_base },
    .{ .name = "text-davinci-002", .tokenizer = .p50k_base },
    .{ .name = "text-davinci-001", .tokenizer = .r50k_base },
    .{ .name = "text-curie-001", .tokenizer = .r50k_base },
    .{ .name = "text-babbage-001", .tokenizer = .r50k_base },
    .{ .name = "text-ada-001", .tokenizer = .r50k_base },
    .{ .name = "davinci", .tokenizer = .r50k_base },
    .{ .name = "curie", .tokenizer = .r50k_base },
    .{ .name = "babbage", .tokenizer = .r50k_base },
    .{ .name = "ada", .tokenizer = .r50k_base },
    // code (DEPRECATED)
    .{ .name = "code-davinci-002", .tokenizer = .p50k_base },
    .{ .name = "code-davinci-001", .tokenizer = .p50k_base },
    .{ .name = "code-cushman-002", .tokenizer = .p50k_base },
    .{ .name = "code-cushman-001", .tokenizer = .p50k_base },
    .{ .name = "davinci-codex", .tokenizer = .p50k_base },
    .{ .name = "cushman-codex", .tokenizer = .p50k_base },
    // edit (DEPRECATED)
    .{ .name = "text-davinci-edit-001", .tokenizer = .p50k_edit },
    .{ .name = "code-davinci-edit-001", .tokenizer = .p50k_edit },
    // old embeddings (DEPRECATED)
    .{ .name = "text-similarity-davinci-001", .tokenizer = .r50k_base },
    .{ .name = "text-similarity-curie-001", .tokenizer = .r50k_base },
    .{ .name = "text-similarity-babbage-001", .tokenizer = .r50k_base },
    .{ .name = "text-similarity-ada-001", .tokenizer = .r50k_base },
    .{ .name = "text-search-davinci-doc-001", .tokenizer = .r50k_base },
    .{ .name = "text-search-curie-doc-001", .tokenizer = .r50k_base },
    .{ .name = "text-search-babbage-doc-001", .tokenizer = .r50k_base },
    .{ .name = "text-search-ada-doc-001", .tokenizer = .r50k_base },
    .{ .name = "code-search-babbage-code-001", .tokenizer = .r50k_base },
    .{ .name = "code-search-ada-code-001", .tokenizer = .r50k_base },
    // open source
    .{ .name = "gpt2", .tokenizer = .gpt2 },
    .{ .name = "gpt-2", .tokenizer = .gpt2 }, // Maintains consistency with gpt-4
};

// Mirrors MODEL_PREFIX_TO_TOKENIZER. Order matters: first prefix match wins.
const MODEL_PREFIX_TO_TOKENIZER = [_]TokenizerEntry{
    .{ .name = "o1-", .tokenizer = .o200k_base },
    .{ .name = "o3-", .tokenizer = .o200k_base },
    .{ .name = "o4-mini-", .tokenizer = .o200k_base },
    // chat
    .{ .name = "gpt-5-", .tokenizer = .o200k_base },
    .{ .name = "gpt-4.5-", .tokenizer = .o200k_base },
    .{ .name = "gpt-4.1-", .tokenizer = .o200k_base },
    .{ .name = "chatgpt-4o-", .tokenizer = .o200k_base },
    .{ .name = "gpt-4o-", .tokenizer = .o200k_base }, // e.g., gpt-4o-2024-05-13
    .{ .name = "gpt-4-", .tokenizer = .cl100k_base }, // e.g., gpt-4-0314, etc., plus gpt-4-32k
    .{ .name = "gpt-3.5-turbo-", .tokenizer = .cl100k_base }, // e.g, gpt-3.5-turbo-0301, -0401, etc.
    .{ .name = "gpt-35-turbo-", .tokenizer = .cl100k_base }, // Azure deployment name
    .{ .name = "gpt-oss-", .tokenizer = .o200k_harmony },
};

// Mirrors EXTRA_MODEL_PREFIX_TO_TOKENIZER. Checked after the main prefix table.
const EXTRA_MODEL_PREFIX_TO_TOKENIZER = [_]TokenizerEntry{
    .{ .name = "gpt-5.", .tokenizer = .o200k_base },
    .{ .name = "codex-mini", .tokenizer = .o200k_base },
};

/// Returns the tokenizer used by a model, or null if unrecognized.
///
/// First looks for an exact match in MODEL_TO_TOKENIZER, then checks
/// MODEL_PREFIX_TO_TOKENIZER, then EXTRA_MODEL_PREFIX_TO_TOKENIZER.
pub fn getTokenizer(model: []const u8) ?Tokenizer {
    if (std.mem.startsWith(u8, model, "ft:")) {
        const rest = model[3..];
        const colon = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
        return getTokenizer(rest[0..colon]);
    }
    for (MODEL_TO_TOKENIZER) |entry| {
        if (std.mem.eql(u8, model, entry.name)) return entry.tokenizer;
    }
    for (MODEL_PREFIX_TO_TOKENIZER) |entry| {
        if (std.mem.startsWith(u8, model, entry.name)) return entry.tokenizer;
    }
    for (EXTRA_MODEL_PREFIX_TO_TOKENIZER) |entry| {
        if (std.mem.startsWith(u8, model, entry.name)) return entry.tokenizer;
    }
    return null;
}

test "get tokenizer" {
    // GPT-5 series
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("gpt-5"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("gpt-5-mini"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("gpt-5-nano"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("gpt-5.4"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("gpt-5.4-mini"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("gpt-5.4-pro"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("gpt-5.2"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("gpt-5.2-pro"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("gpt-5.2-codex"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("gpt-5.1-codex"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("gpt-5.1-codex-mini"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("gpt-5.3-codex"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("gpt-5.3-codex-spark"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("gpt-5-codex"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("codex-mini"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("codex-mini-latest"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("gpt-5.0"));

    // Reasoning series
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("o4-mini"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("o4-mini-2026-06-02"));
    try std.testing.expectEqual(@as(?Tokenizer, null), getTokenizer("o4"));
    try std.testing.expectEqual(@as(?Tokenizer, null), getTokenizer("o4-pro"));

    // GPT-4 series
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("gpt-4o"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("gpt-4o-2024-05-13"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("chatgpt-4o-latest"));
    try std.testing.expectEqual(@as(?Tokenizer, .cl100k_base), getTokenizer("gpt-4-0125-preview"));
    try std.testing.expectEqual(@as(?Tokenizer, .cl100k_base), getTokenizer("gpt-4-32k-0314"));
    try std.testing.expectEqual(@as(?Tokenizer, .cl100k_base), getTokenizer("gpt-4-1106-preview"));

    // GPT-3.5 series
    try std.testing.expectEqual(@as(?Tokenizer, .cl100k_base), getTokenizer("gpt-3.5-turbo-0125"));
    try std.testing.expectEqual(@as(?Tokenizer, .cl100k_base), getTokenizer("gpt-3.5-turbo-1106"));
    try std.testing.expectEqual(@as(?Tokenizer, .cl100k_base), getTokenizer("gpt-3.5-turbo"));
    try std.testing.expectEqual(@as(?Tokenizer, .cl100k_base), getTokenizer("gpt-3.5-turbo-0301"));

    // gpt-oss
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_harmony), getTokenizer("gpt-oss-20b"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_harmony), getTokenizer("gpt-oss-120b"));

    // Fine-tuned (ft: prefix stripped, then resolved via base model)
    try std.testing.expectEqual(@as(?Tokenizer, .cl100k_base), getTokenizer("ft:gpt-3.5-turbo:XXXXXX:2023-11-11"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("ft:gpt-4o:org:name:id"));
    try std.testing.expectEqual(@as(?Tokenizer, .o200k_base), getTokenizer("ft:gpt-5:org:name"));
    try std.testing.expectEqual(@as(?Tokenizer, .cl100k_base), getTokenizer("ft:davinci-002:org"));

    // Deprecated / legacy
    try std.testing.expectEqual(@as(?Tokenizer, .p50k_base), getTokenizer("text-davinci-003"));
    try std.testing.expectEqual(@as(?Tokenizer, .r50k_base), getTokenizer("code-search-ada-code-001"));

    // Unknown
    try std.testing.expectEqual(@as(?Tokenizer, null), getTokenizer("foo"));
}
