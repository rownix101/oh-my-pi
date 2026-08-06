# tiktoken-zig

A Zig port of [tiktoken](https://github.com/openai/tiktoken) / [tiktoken-rs](https://github.com/zurawiki/tiktoken-rs) —
the BPE tokenizer used by OpenAI's models. Pure Zig, no external dependencies at runtime.

## Features

- Core BPE encoding/decoding (`CoreBPE`) with byte-level merge algorithm: a
  SIMD min-scan small-piece path (SoA state, on-stack scratch) plus the
  O(1)-per-merge heap path for long pieces.
- L1d-resident hot table in front of the rank map (ported from ztok's 1.15
  design): short merge keys (<= 7 bytes) resolve in ~10 instructions without
  touching the 644 KB hash map.
- Specialized pre-tokenizers for the three canonical patterns (GPT-2, cl100k,
  o200k) with SIMD ASCII byte-class scanning — bit-identical splits to the
  backtracking regex engine, ~3x end-to-end throughput. The regex VM remains
  for arbitrary user patterns and special-token matching.
- Faithful port of the pre-tokenization regexes (GPT-2, cl100k, o200k) via a
  small backtracking regex engine with Unicode property support
  (`\p{L}`, `\p{N}`, …).
- Six tokenizers: `r50k` (GPT-2), `p50k`, `p50k_edit`, `cl100k`, `o200k`, `o200k_harmony`.
- Model → tokenizer resolution (`getTokenizer`) and context-size table (`getContextSize`).
- High-level API: `bpeForModel`, `numTokensFromMessages`, chat/text completion max-token helpers.
- Batch encode: `encodeOrdinaryBatch` (sequential) and
  `encodeOrdinaryBatchParallel` (thread pool, ~5-6x on 6 cores).
- Lossy `decode` (invalid UTF-8 → U+FFFD) alongside `decodeBytes`.
- Thread-safe lazy singletons.

Tokenizer data assets are embedded from `assets/*.tiktoken` (copied from tiktoken-rs).

## Build

Requires Zig 0.16.0.

```sh
zig build            # build the static library + CLI
zig build test       # run all unit tests + golden cross-validation
zig run src/main.zig -- cl100k "hello world"
zig build bench --   # end-to-end throughput (MB/s per tokenizer)
zig build bench -- --merge   # raw BPE merge path only
zig build bench -- --batch   # sequential vs parallel batch encode
```

The `zig build test` step validates the implementation against golden vectors generated
from the reference tiktoken-rs crate (`src/golden.txt`, `src/regex_golden.txt`),
so any divergence from the reference is caught.

## Performance

Measured with `zig build -Doptimize=ReleaseFast bench --` on a Ryzen 5 5500
(6C/12T), against the embedded public-domain corpus (~4.4 MB, 8 iterations).
`encode` is end-to-end `encodeOrdinary` (pre-tokenization + BPE merge); `decode`
is a full encode+decode round-trip.

![tiktoken-zig throughput: single-thread encode and parallel batch encode](docs/perf.svg)

The wins come from three layers, all ported from / adapted after ztok:

1. **Specialized pre-tokenizers** (`pretok.zig` + `simd_bytes.zig`): hand-rolled
   leftmost-first scanners for the GPT-2 / cl100k / o200k patterns replace the
   backtracking regex VM on the hot path. ASCII runs are scanned with
   `@Vector` byte-class tests (`vpcmpeqb` on AVX2); non-ASCII codepoints use the
   same `unicode.zig` predicates as the regex engine, so splits are bit-identical
   (verified against the golden regex vectors, a Unicode fuzz corpus, and the
   full BPE golden output). This is the bulk of the gain.
2. **SoA merge loop + SIMD min-scan** (`simd_min.zig`): the small-piece merge
   keeps `(start, len, pair-rank)` in parallel arrays; each merge's minimum comes
   from `@Vector(16/32, u32)` `@reduce(.Min)` (`vpminud`), and only the two
   affected neighbour pair-ranks are refreshed (O(n) lookups per chunk instead
   of O(n^2)). Chunks up to 256 bytes run on the stack.
3. **L1d hot table** (`rank_cache.zig`): a 2048 x 16 B direct-mapped cache in
   front of the rank map; short keys hit in ~10 instructions without touching the
   hash map.

`encodeOrdinaryBatchParallel` spreads texts across a small thread pool
(`thread_pool.zig`, dynamic work grabbing, per-worker scratch arenas) and scales
~5-6x on the 6 physical cores; SMT siblings add little (the path is
latency-bound).

## Usage

```zig
const std = @import("std");
const tik = @import("tiktoken_zig");

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const a = gpa.allocator();

    var bpe = try tik.cl100kBase(a);
    defer bpe.deinit();

    var tokens = try bpe.encodeWithSpecialTokens(a, "hello world");
    defer tokens.deinit(a);
    std.debug.print("count: {d}\n", .{tokens.items.len});

    const bytes = try bpe.decodeBytes(a, tokens.items);
    defer a.free(bytes);
    std.debug.print("decoded: {s}\n", .{bytes});
}
```

The tokenizers are heap-allocated and must be `deinit`-ed. For a process-lifetime
tokenizer use the singletons, e.g. `tik.cl100kBaseSingleton(a)`.

### Using as a dependency

Add it to `build.zig.zon` (a path dependency, or a git URL in the same shape),
then import the published `tiktoken_zig` module:

```zig
// build.zig
const dep = b.dependency("tiktoken_zig", .{ .target = target, .optimize = optimize });
exe_mod.addImport("tiktoken_zig", dep.module("tiktoken_zig"));
```

```zig
// build.zig.zon
.dependencies = .{
    .tiktoken_zig = .{ .path = "vendor/tiktoken-zig" },
},
```

`zig build` also installs a static archive (`zig-out/lib/libtiktoken.a`), and the
module name above is published for `zig build.zig.zon` consumers.

## Layout

```
src/
  unicode.zig     Unicode general-category + whitespace range tables (generated)
  regex.zig       backtracking regex engine (the tiktoken pre-tokenization patterns)
  pretok.zig      specialized pre-tokenizers (GPT-2 / cl100k / o200k) + pattern constants
  simd_bytes.zig  SIMD ASCII byte-class scanners (ws/letter/digit/punct runs)
  simd_min.zig    SIMD min-rank scan for the merge loop
  rank_cache.zig  L1d hot table (direct-mapped front cache over the rank map)
  core_bpe.zig    CoreBPE: byte_pair_encode / merge / decode / special tokens / batch
  thread_pool.zig lean worker pool for parallel batch encode
  encodings.zig   asset loading + the six tokenizer constructors
  model.zig       getContextSize model table
  tokenizer.zig   getTokenizer model → tokenizer table
  api.zig         bpe_for_model, num_tokens_from_messages, max-token helpers
  singleton.zig   thread-safe lazy singletons
  lib.zig         public API re-exports
  golden_test.zig cross-validation against tiktoken-rs golden vectors
  golden.txt      BPE golden vectors (generated from tiktoken-rs)
  regex_golden.txt regex pre-tokenization golden vectors
assets/           r50k/p50k/cl100k/o200k .tiktoken data files
bench/            throughput benchmark (bench.zig) + public-domain corpus (corpus.txt)
tools/            gen_unicode.py (regenerates src/unicode.zig)
```

## License

MIT.
