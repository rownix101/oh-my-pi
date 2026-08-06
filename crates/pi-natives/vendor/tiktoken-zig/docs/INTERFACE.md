# tiktoken-zig interface contracts

This file pins the module interfaces so that parallel implementation agents can
work against a stable contract. Do not change these signatures without updating
this file and every caller.

Reference: `/home/rownix/Projects/tiktoken-rs` (tiktoken-rs 0.12.0, vendored
`tiktoken` 0.13.0 core).

## Zig conventions (0.16.0)

- `std.ArrayList(T)`: init `var list: std.ArrayList(T) = .empty;`, then
  `try list.append(allocator, item);`, free `list.deinit(allocator)`. There is
  NO `init(allocator)` any more.
- `std.StringHashMap(V)`: `std.StringHashMap(V).init(allocator)`, `.put`,
  `.get`, `.keyIterator`, `.deinit`. Keys are `[]const u8`. Store owned dupes.
- `std.HashMap(K, V, Ctx, 80)`: needed when K is a slice with a custom
  context. For `[]u8` keys use context `BytesContext` (Wyhash + mem.eql).
- `std.AutoHashMap(u32, []u8)`: fine for `u32` keys.
- Base64: `std.base64.standard.Decoder.decode(buf, "IQ==")`.
- Allocator for singletons: `std.heap.smp_allocator` (thread-safe).
- `@embedFile("assets/r50k_base.tiktoken")` — assets live at `src/assets/`
  (inside the module package path, so embeds work under both `zig test` and
  `zig build`). Golden vectors at `src/golden.txt` and `src/regex_golden.txt`.

## src/unicode.zig (DONE)

```zig
pub const Category = enum { l, lu, ll, lt, lm, lo, n, nd, nl, no, m, mn, mc, me };
pub fn hasCategory(cp: u21, comptime cat: Category) bool;
pub fn isWhiteSpace(cp: u21) bool; // Python re \s (Unicode White_Space)
```
Range tables `ranges_l`, `ranges_lu`, ... `ranges_whitespace` are sorted
inclusive `[start,end]` u21 pairs. `\p{L}` = `.l`, `\p{N}` = `.n`, `\p{M}` = `.m`.

## src/regex.zig  (implementer: regex agent)

A backtracking regex engine replicating Python `regex`/Rust `fancy_regex`
semantics for the tiktoken patterns: leftmost match; at each position the
first alternative that matches wins; greedy quantifiers backtrack; possessive
quantifiers (`*+ ++ ?+ {n,m}+`) do not. Must support:

- literals & escapes (`\r \n \t \/ \. \( \) \\ \' \-`)
- `.`
- character classes `[a-z]`, `[^...]`, with escapes and `\p{...}` inside
- `\s \S \d \D \w \W` (Unicode semantics; `\d`=`Nd`, `\w`=`L|N|_|M`)
- `\p{Prop}`, `\P{Prop}` where Prop is a `unicode.Category` name (L, Lu, ...)
- quantifiers `* + ? {n} {n,m}` and possessive `*+ ++ ?+ {n,m}+`
- groups `(?:...)` non-capturing
- inline flags `(?i:...)` (case-insensitive scope), and `(?i-s:...)`-style
  combined flags (parse at least `i`; ignore others but keep parsing)
- negative lookahead `(?!...)`; positive lookahead `(?=...)` (unused, cheap)
- anchors `^ $` (only `$` is used)
- no backreferences, no capturing groups

```zig
pub const Match = struct { start: usize, end: usize };

pub const Regex = struct {
    pub fn init(allocator: std.mem.Allocator, pattern: []const u8) RegexError!Regex;
    pub fn deinit(self: *Regex) void;
    /// Leftmost match at or after `from`. Returns null if none.
    pub fn findFrom(self: *const Regex, text: []const u8, from: usize) ?Match;
    /// findIter-equivalent: non-overlapping matches; after an empty match the
    /// cursor advances one UTF-8 codepoint.
    pub fn findIter(self: *const Regex, text: []const u8, ctx: anytype) ...; // prefer: caller loops findFrom
};
```

`RegexError = error{ InvalidPattern, OutOfMemory }`.

## src/core_bpe.zig  (implementer: core agent)

```zig
pub const Rank = u32;
pub const SpecialSet = std.StringHashMap(void); // allowed special token strings

pub const EncodeResult = struct {
    tokens: std.ArrayList(Rank),
    last_piece_token_len: usize,
};

pub const CoreBPE = struct {
    pub fn init(
        allocator: std.mem.Allocator,
        encoder: std.StringHashMap(Rank),             // ownership transfers
        special_tokens_encoder: std.StringHashMap(Rank), // ownership transfers
        pattern: []const u8,
    ) anyerror!CoreBPE;   // on error, caller's maps must not leak (initInternal cleans up)
    pub fn deinit(self: *CoreBPE) void;

    pub fn decodeBytes(self: *const CoreBPE, allocator: std.mem.Allocator, tokens: []const Rank) error{UnknownToken, OutOfMemory}![]u8;
    pub fn encodeOrdinary(self: *const CoreBPE, allocator: std.mem.Allocator, text: []const u8) !std.ArrayList(Rank);
    pub fn encode(self: *const CoreBPE, allocator: std.mem.Allocator, text: []const u8, allowed_special: *const SpecialSet) !EncodeResult;
    pub fn encodeWithSpecialTokens(self: *const CoreBPE, allocator: std.mem.Allocator, text: []const u8) !std.ArrayList(Rank);
    pub fn specialTokens(self: *const CoreBPE, allocator: std.mem.Allocator) !SpecialSet;
    pub fn splitByToken(...)   // optional, later

    pub fn bytePairEncode(allocator: std.mem.Allocator, ranks: *const std.StringHashMap(Rank), piece: []const u8) !std.ArrayList(Rank);
    pub fn bytePairSplit(allocator: std.mem.Allocator, ranks: *const std.StringHashMap(Rank), piece: []const u8) !std.ArrayList([]const u8);
};

pub const DecodeKeyError = error{ UnknownToken, OutOfMemory };
pub const EncodeError = error{ RegexError, OutOfMemory };
```

Internal algorithm ported from `vendor_tiktoken.rs`:
- `byte_pair_encode`: piece len 1 → `[rank[piece]]`; len < 100 → `_byte_pair_merge`
  (parts-vector, O(mn)); len >= 100 → `_byte_pair_merge_large` (min-heap by
  (rank, start) ascending, tie-break start).
- `_byte_pair_merge`: parts of `(start, rank)`, rank of pair at start;
  repeated remove of min-rank part. Follow the reference exactly.
- `_byte_pair_merge_large`: `State{prev,end,next_end,next_rank,cur_rank}` and a
  min-heap of `Merge{start,rank}`. Follow the reference exactly.
- `encodeOrdinary`: regex findIter over text; per piece: encoder lookup else
  bytePairEncode.
- `encode(text, allowed_special)`: exact port of the special-token loop
  (find_from_pos for specials, filter by allowed_special, encode the
  ordinary span, `last_piece_token_len` bookkeeping).
- `_increase_last_piece_token_len` and `_encode_unstable_native`:
  port these too (they are public in tiktoken-rs; `_encode_unstable_native`
  uses `sorted_token_bytes` partition-point + brute force + the trailing
  whitespace re-encode fix). Keep `sorted_token_bytes` field for it.

## src/encodings.zig  (implementer: encodings agent)

```zig
pub const ENDOFTEXT = "<|endoftext|>";
pub const FIM_PREFIX = "<|fim_prefix|>";
pub const FIM_MIDDLE = "<|fim_middle|>";
pub const FIM_SUFFIX = "<|fim_suffix|>";
pub const ENDOFPROMPT = "<|endofprompt|>";

pub fn r50kBase(allocator) !CoreBPE;
pub fn p50kBase(allocator) !CoreBPE;
pub fn p50kEdit(allocator) !CoreBPE;
pub fn cl100kBase(allocator) !CoreBPE;
pub fn o200kBase(allocator) !CoreBPE;
pub fn o200kHarmony(allocator) !CoreBPE;
```

Asset / pattern / special-token tables (verbatim from openai_public.rs):

| tokenizer   | asset                 | pattern |
|-------------|-----------------------|---------|
| r50k/p50k/p50k_edit | r50k_base.tiktoken / p50k_base.tiktoken | `'(?:[sdmt]|ll|ve|re)| ?\p{L}++| ?\p{N}++| ?[^\s\p{L}\p{N}]++|\s++$|\s+(?!\S)|\s` |
| cl100k      | cl100k_base.tiktoken  | `'(?i:[sdmt]|ll|ve|re)|[^\r\n\p{L}\p{N}]?+\p{L}++|\p{N}{1,3}+| ?[^\s\p{L}\p{N}]++[\r\n]*+|\s++$|\s*[\r\n]|\s+(?!\S)|\s` |
| o200k / o200k_harmony | o200k_base.tiktoken | O200K_BASE_PAT_STR below |

```
O200K_BASE_PAT_STR = "[^\r\n\p{L}\p{N}]?[\p{Lu}\p{Lt}\p{Lm}\p{Lo}\p{M}]*[\p{Ll}\p{Lm}\p{Lo}\p{M}]+(?i:'s|'t|'re|'ve|'m|'ll|'d)?"
  "|[^\r\n\p{L}\p{N}]?[\p{Lu}\p{Lt}\p{Lm}\p{Lo}\p{M}]+[\p{Ll}\p{Lm}\p{Lo}\p{M}]*(?i:'s|'t|'re|'ve|'m|'ll|'d)?"
  "|\p{N}{1,3}| ?[^\s\p{L}\p{N}]+[\r\n/]*|\s*[\r\n]+|\s+(?!\S)|\s+"
```

Special tokens:
- r50k: `{"<|endoftext|>": 50256}`
- p50k: `{"<|endoftext|>": 50256}`
- p50k_edit: adds `{"<|fim_prefix|>":50281,"<|fim_middle|>":50282,"<|fim_suffix|>":50283}`
- cl100k: endoftext=100257, fim_prefix=100258, fim_middle=100259, fim_suffix=100260, endofprompt=100276
- o200k: `{"<|endoftext|>":199999,"<|endofprompt|>":200018}`
- o200k_harmony: startoftext=199998, endoftext=199999, then reserved_200000..200011 (200000-200011), return=200002, constrain=200003, channel=200005, start=200006, end=200007, message=200008, call=200012, then `<|reserved_{i}|>` for i in 200013..=201087 (rank i).

.tiktoken asset line format: `<base64 bytes> <rank>\n`.

## src/model.zig  (implementer: tables agent)

```zig
pub fn getContextSize(model: []const u8) ?usize;
```
Port `get_context_size` exactly, in the same prefix-check order.

## src/tokenizer.zig  (implementer: tables agent)

```zig
pub const Tokenizer = enum { o200k_harmony, o200k_base, cl100k_base, p50k_base, r50k_base, p50k_edit, gpt2 };
pub fn getTokenizer(model: []const u8) ?Tokenizer;
```
Port MODEL_TO_TOKENIZER (exact), MODEL_PREFIX_TO_TOKENIZER, EXTRA_MODEL_PREFIX_TO_TOKENIZER, and the `ft:` strip-then-resolve logic. Order matters: exact map first, then prefix tables.

## src/api.zig  (implementer: api agent)

```zig
pub const FunctionCall = struct { name: []u8, arguments: []u8 };  // owned
pub const ChatCompletionRequestMessage = struct { role: []u8, content: ?[]u8, name: ?[]u8, function_call: ?FunctionCall, tool_calls: []FunctionCall, refusal: ?[]u8 };

pub fn getTextCompletionMaxTokens(allocator, model, prompt) !usize;
pub fn getChatCompletionMaxTokens(allocator, model, messages) !usize;
pub fn numTokensFromMessages(allocator, model, messages) !usize;  // cookbook logic, incl. gpt-3.5-turbo-0301 branch (4,-1)
pub fn bpeForModel(allocator, model) !*const CoreBPE;          // singleton
pub fn bpeForTokenizer(allocator, tokenizer) !*const CoreBPE;  // singleton
```

Singleton pattern (thread-safe lazy init) lives here or in singleton.zig:
global `var` + `std.atomic.Value` / spinlock (`std.atomic.Mutex` tryLock/unlock)
guarding `std.heap.smp_allocator`. Exact encoding must match `cl100k_base()`
built fresh.

## src/lib.zig  (integrated by lead)

Re-export: `CoreBPE`, `Rank`, errors, `bytePairEncode/Split`,
`r50kBase`..`o200kHarmony`, `Tokenizer`, `getTokenizer`, `getContextSize`,
`bpeForModel`, `numTokensFromMessages`, message structs, singletons.

## src/main.zig (CLI, integrated by lead)

`tiktoken-cli <tokenizer> <text...>` → prints tokens, decoded, token count.
Tokenizer names: `r50k`, `p50k`, `p50k_edit`, `cl100k`, `o200k`, `o200k_harmony`.
