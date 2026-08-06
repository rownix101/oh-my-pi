//! tiktoken-zig: a Zig port of the tiktoken BPE tokenizer (from tiktoken-rs).
//!
//! Public API mirrors tiktoken-rs: build a `CoreBPE` via `r50kBase`..`o200kHarmony`,
//! then `encodeOrdinary` / `encode` / `encodeWithSpecialTokens` / `decode` / `splitByToken`.
//! Model and tokenizer helpers (`getContextSize`, `getTokenizer`, `bpeForModel`) are also exposed.

const std = @import("std");

pub const core_bpe = @import("core_bpe.zig");
pub const regex = @import("regex.zig");
pub const unicode = @import("unicode.zig");
pub const pretok = @import("pretok.zig");
pub const encodings = @import("encodings.zig");
pub const model = @import("model.zig");
pub const tokenizer = @import("tokenizer.zig");
pub const api = @import("api.zig");
pub const singleton = @import("singleton.zig");

// ---- core types ----
pub const Rank = core_bpe.Rank;
pub const SpecialSet = core_bpe.SpecialSet;
pub const freeSpecialSet = core_bpe.freeSpecialSet;
pub const EncodeResult = core_bpe.EncodeResult;
pub const DecodeError = core_bpe.DecodeError;
pub const EncodeError = core_bpe.EncodeError;
pub const CoreBPE = core_bpe.CoreBPE;
pub const Pretok = pretok.Pretok;

// ---- free BPE functions ----
pub const bytePairEncode = core_bpe.bytePairEncode;
pub const bytePairSplit = core_bpe.bytePairSplit;

// ---- batch / parallel ----
pub const thread_pool = @import("thread_pool.zig");
pub const BatchPool = thread_pool.BatchPool;

// ---- tokenizer constructors ----
pub const r50kBase = encodings.r50kBase;
pub const p50kBase = encodings.p50kBase;
pub const p50kEdit = encodings.p50kEdit;
pub const cl100kBase = encodings.cl100kBase;
pub const o200kBase = encodings.o200kBase;
pub const o200kHarmony = encodings.o200kHarmony;

pub const ENDOFTEXT = encodings.ENDOFTEXT;
pub const FIM_PREFIX = encodings.FIM_PREFIX;
pub const FIM_MIDDLE = encodings.FIM_MIDDLE;
pub const FIM_SUFFIX = encodings.FIM_SUFFIX;
pub const ENDOFPROMPT = encodings.ENDOFPROMPT;

// ---- model / tokenizer tables ----
pub const getContextSize = model.getContextSize;
pub const Tokenizer = tokenizer.Tokenizer;
pub const getTokenizer = tokenizer.getTokenizer;

// ---- high-level api ----
pub const FunctionCall = api.FunctionCall;
pub const ChatCompletionRequestMessage = api.ChatCompletionRequestMessage;
pub const getTextCompletionMaxTokens = api.getTextCompletionMaxTokens;
pub const getChatCompletionMaxTokens = api.getChatCompletionMaxTokens;
pub const numTokensFromMessages = api.numTokensFromMessages;
pub const bpeForModel = api.bpeForModel;
pub const bpeForTokenizer = api.bpeForTokenizer;

// ---- singletons ----
pub const r50kBaseSingleton = singleton.r50kBaseSingleton;
pub const p50kBaseSingleton = singleton.p50kBaseSingleton;
pub const p50kEditSingleton = singleton.p50kEditSingleton;
pub const cl100kBaseSingleton = singleton.cl100kBaseSingleton;
pub const o200kBaseSingleton = singleton.o200kBaseSingleton;
pub const o200kHarmonySingleton = singleton.o200kHarmonySingleton;
