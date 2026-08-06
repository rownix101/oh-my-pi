//! Snapcompact frame rendering — pure core (Zig port of `snapcompact.rs`).
//!
//! Rasterizes pre-normalized conversation text onto a `size`-wide bitmap
//! (height hugs the rows the text actually needs) using one of the bundled
//! public-domain pixel fonts, then encodes it as PNG:
//!
//! - `5x8`  — X.org BDF font (legacy shape).
//! - `8x8`  — unscii-8 hex font (Latin-1 subset), the square cell that won
//!   the snapcompact `SQuAD` evals.
//! - `6x12` / `8x13` — X.org misc BDF fonts (higher-density eval winners).
//! - `silver` — bundled TrueType font. **Deferred to wave 2**: Zig std has no
//!   TTF rasterizer and this port does not vendor one, so `font: "silver"`
//!   reports a clear error (`error.SilverDeferred`) instead of rendering.
//!   The glyph-grid accounting that the TypeScript capacity math mirrors
//!   (`isWide`/`cellUnits`/`placeCell`/`usedRows`) IS ported, so wide-cell
//!   layout stays in lockstep; only the Silver ink is missing (missing glyphs
//!   in bitmap shapes silently skip ink instead of falling back to Silver).
//!
//! Shape controls (mirroring `SnapcompactRenderOptions` in
//! `packages/natives/native/index.d.ts`):
//!
//! - **variant** — `sent` cycles glyph ink through six hues at sentence
//!   boundaries; `bw` prints plain black ink.
//! - **lineRepeat** — prints every text line N times; copies after the first
//!   sit on a pale highlight band.
//! - **cellWidth/cellHeight** — target cell size. When it differs from the
//!   font's natural cell, glyphs are rasterized at native size and the canvas
//!   is Lanczos3-resampled to the target (anisotropic stretch), producing an
//!   anti-aliased RGB frame.
//! - **stretch** — `false` disables resampling: glyphs print at natural size
//!   on the requested cell box while staying indexed. `true`/unset keeps the
//!   auto rule above.
//! - **columns** — `2` flows pre-wrapped `\n`-separated lines down two
//!   newspaper columns.
//! - **dim spans** — `U+000E`/`U+000F` in the text toggle dim gray ink on/off
//!   without occupying a cell.
//! - **line breaks** — `U+2588` (FULL BLOCK) fills its entire cell with pitch
//!   black ink regardless of variant or dim state.
//!
//! Module API (the wave-1b N-API wrapper codes against this):
//!
//! - `RenderOptions` — mirrors `SnapcompactRenderOptions` (all fields optional
//!   except `size`; `font`/`variant` borrow the caller's UTF-8 and must stay
//!   alive for the duration of the call).
//! - `renderPng(alloc, text, options) RenderError![]u8` — PNG bytes for one
//!   frame; the caller owns the returned slice. Base64/JS-string conversion is
//!   the wrapper's job.
//! - `supportedChars(alloc, font, chars) RenderError![]u8` — the subset of
//!   `chars` the named font can render (renderer control codes are considered
//!   renderable because they are interpreted outside font lookup).
//!
//! The `RenderError` members map 1:1 to the Rust addon's JS error messages;
//! the wrapper formats them like the Rust `napi::Error::from_reason` strings:
//!   - `InvalidFrameSize` → `Invalid frame size {size}: expected 1..=16384`
//!   - `UnknownFont` →
//!     `Unknown snapcompact font "{name}": expected "5x8", "8x8", "6x12", "8x13", or "silver"`
//!   - `SilverDeferred` → `Snapcompact font "silver" is not yet supported (TrueType rasterization is deferred to wave 2); use "5x8", "8x8", "6x12", or "8x13"`
//!   - `UnknownVariant` → `Unknown snapcompact variant "{v}": expected "sent" or "bw"`
//!   - `InvalidColumns` → `Invalid snapcompact columns {c}: expected 1 or 2`
//!   - `GridEmpty` → `Frame size {size} cannot fit a {w}x{h} cell grid (repeat {r})`
//!   - `InvalidUtf8` → `text must be valid UTF-8`
//!
//! This module is the hot `text -> PNG bytes` path only; text normalization,
//! frame chunking, and provider shape selection live in the TypeScript caller.
//! The async N-API wrapper (`renderSnapcompactPng`) lands in wave 1b on top of
//! the AsyncInfra tsfn plumbing and calls `renderPng` here.

const std = @import("std");
const flate = std.compress.flate;

// ============================================================================
// Constants
// ============================================================================

/// Upper bound on the frame edge: a hard stop against absurd allocations
/// (`size * size` pixel buffer), far above the 2576px production frame.
pub const MAX_FRAME_SIZE: u32 = 16384;

/// Indexed palette: 0 is the white background, 1-6 are the six dark sentence
/// hues from the eval renderer (HLS l=0.22 s=0.95, h ∈ {0, .08, .3, .5, .62,
/// .78}), 7 is plain black ink (`bw` variant), 8 is the pale highlight band
/// behind repeated line copies, 9 is the dim gray ink for tool-output spans.
pub const PALETTE: [10][3]u8 = .{
    .{ 255, 255, 255 },
    .{ 109, 2, 2 }, // red
    .{ 109, 53, 2 }, // amber
    .{ 24, 109, 2 }, // green
    .{ 2, 109, 109 }, // teal
    .{ 2, 32, 109 }, // blue
    .{ 75, 2, 109 }, // violet
    .{ 0, 0, 0 }, // bw ink
    .{ 255, 247, 194 }, // repeat highlight band
    .{ 128, 128, 128 }, // dim ink (tool-output spans)
};
pub const INK_COLORS: usize = 6;
pub const INK_BLACK: u8 = 7;
pub const BG_REPEAT: u8 = 8;
pub const INK_DIM: u8 = 9;
/// Zero-width ink toggles embedded in the text stream (shift-out/shift-in).
pub const DIM_ON: u32 = 0x0e;
pub const DIM_OFF: u32 = 0x0f;
/// FULL BLOCK: fills its entire cell box with pitch-black ink (`INK_BLACK`,
/// ignoring sentence hue and dim state). The TypeScript normalizer folds
/// newline runs to it.
pub const FULL_BLOCK: u32 = 0x2588;
/// Character cells between the two doc columns (eval `exp14` layout).
const GUTTER: usize = 3;
/// Tallest bitmap row count across the bundled fonts (8x13 BDF glyphs; 5x8,
/// 6x12 and unscii-8 are all shorter). Glyph rows live in a fixed-size array
/// so fonts parse entirely at comptime into static data.
const MAX_GLYPH_ROWS = 13;

// ============================================================================
// Fonts
// ============================================================================

/// One bitmap glyph: `rows` holds one bitmask per bitmap row (MSB-leftmost,
/// the raw BDF/hex row byte), `nrows` of them. `w` is the glyph width in
/// pixels (≤ 8 for the bundled fonts), `h`/`xoff`/`yoff` the BDF BBX
/// geometry. For the unscii-8 hex font every glyph is 8x8 with `yoff = -1`
/// (a one-pixel descender row below the baseline at row 7).
pub const Glyph = struct {
    w: u8,
    h: i32,
    xoff: i32,
    yoff: i32,
    rows: [MAX_GLYPH_ROWS]u8,
    nrows: u8,
};

pub const GlyphEntry = struct {
    code: u32,
    glyph: Glyph,
};

/// A parsed bitmap font: glyphs sorted by code point (binary-searched at
/// lookup), the BDF `FONT_ASCENT`, and the natural cell advance/pitch.
/// `glyphs` is a slice of comptime-known static data — fonts are embedded
/// via `@embedFile` and parsed at comptime, so there is no lazy init, no
/// allocator, and no mutation after build time.
pub const Font = struct {
    glyphs: []const GlyphEntry,
    ascent: i32,
    cell_w: usize,
    cell_h: usize,

    pub fn get(self: Font, code: u32) ?Glyph {
        const entries = self.glyphs;
        var lo: usize = 0;
        var hi: usize = entries.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const e = entries[mid];
            if (e.code < code) {
                lo = mid + 1;
            } else if (e.code > code) {
                hi = mid;
            } else {
                return e.glyph;
            }
        }
        return null;
    }

    pub fn supports(self: Font, code: u32) bool {
        return self.get(code) != null;
    }
};

fn entryLess(_: void, a: GlyphEntry, b: GlyphEntry) bool {
    return a.code < b.code;
}

/// `parseInt` with a fallback default (mirrors the Rust
/// `parse().unwrap_or(default)` calls in `parse_bdf`).
fn parseIntOr(T: type, s: []const u8, default: T) T {
    return std.fmt.parseInt(T, std.mem.trim(u8, s, " \t\r"), 10) catch default;
}

/// Hex parse of one BDF bitmap row byte (Rust `u8::from_str_radix(row, 16)
/// .unwrap_or(0)`); a row wider than 8 bits overflows and yields 0, matching
/// the Rust fallback.
fn parseHexByte(s: []const u8) u8 {
    return std.fmt.parseInt(u8, std.mem.trim(u8, s, " \t\r"), 16) catch 0;
}

/// Parse an X.org BDF font. Mirrors the Rust `parse_bdf` exactly: tracks
/// `FONT_ASCENT`, `ENCODING`, `BBX`, and the `BITMAP`...`ENDCHAR` hex rows;
/// glyphs with `ENCODING -1` are skipped, per-row hex parse failures yield 0.
/// Runs at runtime once per font (the Rust `LazyLock` also parses lazily);
/// the 550KB 6x12/8x13 files made a comptime parse impractical (branch-quota
/// explosions at ~2M branches).
fn parseBdf(alloc: std.mem.Allocator, text: []const u8, cell_w: usize, cell_h: usize) RenderError!Font {
    var entries: std.ArrayListUnmanaged(GlyphEntry) = .empty;
    errdefer entries.deinit(alloc);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var ascent: i32 = 0;
    var enc: i64 = -1;
    var bbx = [4]i32{ 0, 0, 0, 0 };
    var rows: [MAX_GLYPH_ROWS]u8 = [_]u8{0} ** MAX_GLYPH_ROWS;
    var nrows: usize = 0;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "FONT_ASCENT")) {
            ascent = parseIntOr(i32, line["FONT_ASCENT".len..], 0);
        } else if (std.mem.startsWith(u8, line, "ENCODING")) {
            enc = parseIntOr(i64, line["ENCODING".len..], -1);
        } else if (std.mem.startsWith(u8, line, "BBX")) {
            var parts = std.mem.tokenizeAny(u8, line["BBX".len..], " \t\r\x0c");
            var slot: usize = 0;
            while (parts.next()) |part| : (slot += 1) {
                if (slot < bbx.len) bbx[slot] = parseIntOr(i32, part, 0);
            }
        } else if (std.mem.startsWith(u8, line, "BITMAP")) {
            nrows = 0;
            while (lines.next()) |row| {
                if (std.mem.startsWith(u8, row, "ENDCHAR")) break;
                rows[nrows] = parseHexByte(row);
                nrows += 1;
            }
            if (enc >= 0) {
                const glyph = Glyph{
                    .w = @intCast(@min(@max(bbx[0], 0), 8)),
                    .h = bbx[1],
                    .xoff = bbx[2],
                    .yoff = bbx[3],
                    .rows = rows,
                    .nrows = @intCast(nrows),
                };
                try entries.append(alloc, .{ .code = @intCast(enc), .glyph = glyph });
            }
        }
    }
    const items = try entries.toOwnedSlice(alloc);
    std.mem.sort(GlyphEntry, items, {}, entryLess);
    return .{ .glyphs = items, .ascent = ascent, .cell_w = cell_w, .cell_h = cell_h };
}

/// Parse a unifont-style `.hex` font (`CODEPOINT:16-hex-digit bitmap`, one
/// byte per row of an 8x8 glyph). Baseline sits at row 7 (`ascent` 7 with a
/// one-pixel descender row), matching the eval renderer.
fn parseHex(alloc: std.mem.Allocator, text: []const u8) RenderError!Font {
    var entries: std.ArrayListUnmanaged(GlyphEntry) = .empty;
    errdefer entries.deinit(alloc);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const cp_part = std.mem.trim(u8, line[0..colon], " \t\r");
        const enc = std.fmt.parseInt(u32, cp_part, 16) catch continue;
        const bits = std.mem.trim(u8, line[colon + 1 ..], " \t\r");
        if (bits.len != 16) continue;
        var rows: [MAX_GLYPH_ROWS]u8 = [_]u8{0} ** MAX_GLYPH_ROWS;
        var i: usize = 0;
        while (i < 8) : (i += 1) {
            rows[i] = std.fmt.parseInt(u8, bits[i * 2 .. i * 2 + 2], 16) catch 0;
        }
        try entries.append(alloc, .{
            .code = enc,
            .glyph = .{ .w = 8, .h = 8, .xoff = 0, .yoff = -1, .rows = rows, .nrows = 8 },
        });
    }
    const items = try entries.toOwnedSlice(alloc);
    std.mem.sort(GlyphEntry, items, {}, entryLess);
    return .{ .glyphs = items, .ascent = 7, .cell_w = 8, .cell_h = 8 };
}

/// Process-lifetime lazy font singleton: fonts parse once on first use (the
/// Rust `LazyLock` statics), guarded by a double-checked spinlock so the
/// wave-1b tsfn worker threads can render concurrently. Font memory is never
/// freed (addon lifetime), matching the Rust statics.
fn LazyFont(comptime loader: fn () RenderError!Font) type {
    return struct {
        const InitState = enum(u8) { uninitialized, initializing, ready };
        var state: std.atomic.Value(InitState) = std.atomic.Value(InitState).init(.uninitialized);
        var value: Font = undefined;
        var err: ?RenderError = null;

        fn get() RenderError!Font {
            while (state.load(.acquire) != .ready) {
                if (state.cmpxchgStrong(.uninitialized, .initializing, .acquire, .monotonic) == null) {
                    value = loader() catch |e| blk: {
                        err = e;
                        break :blk undefined;
                    };
                    state.store(.ready, .release);
                    break;
                }
                std.atomic.spinLoopHint();
            }
            if (err) |e| return e;
            return value;
        }
    };
}

fn load5x8() RenderError!Font {
    return parseBdf(std.heap.page_allocator, @embedFile("fonts/5x8.bdf"), 5, 8);
}
fn load8x8() RenderError!Font {
    return parseHex(std.heap.page_allocator, @embedFile("fonts/unscii-8.hex"));
}
fn load6x12() RenderError!Font {
    return parseBdf(std.heap.page_allocator, @embedFile("fonts/6x12.bdf"), 6, 12);
}
fn load8x13() RenderError!Font {
    return parseBdf(std.heap.page_allocator, @embedFile("fonts/8x13.bdf"), 8, 13);
}

/// Embedded fonts. `@embedFile` paths are relative to this file
/// (`src/fonts/`), mirroring the Rust `include_str!("fonts/...")`.
const FONT_5X8 = LazyFont(load5x8);
const FONT_8X8 = LazyFont(load8x8);
const FONT_6X12 = LazyFont(load6x12);
const FONT_8X13 = LazyFont(load8x13);

const ResolvedFont = union(enum) {
    bitmap: Font,
    /// Silver.ttf is bundled but TTF rasterization is deferred to wave 2;
    /// carrying the tag here lets `renderPng`/`supportedChars` report a
    /// distinct, honest error instead of `UnknownFont`.
    silver: void,
};

/// Resolve a font name; `error.UnknownFont` for anything but the five known
/// names (lazy-parses the bitmap fonts on first use).
fn resolveFont(name: []const u8) RenderError!ResolvedFont {
    if (std.mem.eql(u8, name, "5x8")) return .{ .bitmap = try FONT_5X8.get() };
    if (std.mem.eql(u8, name, "8x8")) return .{ .bitmap = try FONT_8X8.get() };
    if (std.mem.eql(u8, name, "6x12")) return .{ .bitmap = try FONT_6X12.get() };
    if (std.mem.eql(u8, name, "8x13")) return .{ .bitmap = try FONT_8X13.get() };
    if (std.mem.eql(u8, name, "silver")) return .{ .silver = {} };
    return error.UnknownFont;
}

pub const FontSpec = struct {
    natural_w: usize,
    natural_h: usize,
};

/// Natural cell of a named font, without parsing anything: lets the wrapper
/// reproduce the Rust `Frame size {size} cannot fit a {w}x{h} cell grid`
/// message (resolved target dims = explicit cellWidth/Height or these
/// defaults). `null` for unknown names and for the deferred `"silver"`.
pub fn naturalCell(name: []const u8) ?FontSpec {
    if (std.mem.eql(u8, name, "5x8")) return .{ .natural_w = 5, .natural_h = 8 };
    if (std.mem.eql(u8, name, "8x8")) return .{ .natural_w = 8, .natural_h = 8 };
    if (std.mem.eql(u8, name, "6x12")) return .{ .natural_w = 6, .natural_h = 12 };
    if (std.mem.eql(u8, name, "8x13")) return .{ .natural_w = 8, .natural_h = 13 };
    return null;
}

// ============================================================================
// Grid geometry (shared with the TypeScript caller)
// ============================================================================

/// Frame grid geometry. The cell box (`cell_w` x `cell_h`) is the
/// advance/pitch glyphs are laid out on; it may differ from the font's
/// natural cell (e.g. 8x13 glyphs on an 8x16 pitch).
pub const Grid = struct {
    cols: usize,
    rows: usize,
    repeat: usize,
    cell_w: usize,
    cell_h: usize,
};

/// East Asian Wide / Fullwidth code points that occupy two grid cells when
/// drawn through the Silver fallback in a narrow bitmap shape. The same
/// ranges are mirrored in `packages/snapcompact/src/snapcompact.ts` so the
/// TypeScript capacity/pagination math and this layout never disagree on
/// cell counts.
pub fn isWide(cp: u32) bool {
    return switch (cp) {
        0x1100...0x115F,
        0x2E80...0x2EFF,
        0x2F00...0x2FDF,
        0x3000...0x303E,
        0x3041...0x33FF,
        0x3400...0x4DBF,
        0x4E00...0x9FFF,
        0xA000...0xA4CF,
        0xAC00...0xD7A3,
        0xF900...0xFAFF,
        0xFE30...0xFE4F,
        0xFF00...0xFF60,
        0xFFE0...0xFFE6,
        0x20000...0x2FFFD,
        0x30000...0x3FFFD,
        => true,
        else => false,
    };
}

/// Cells one code point consumes in a grid of `wide_cells`-capable shape:
/// zero for the zero-width dim toggles, two for wide code points when the
/// shape uses a narrow bitmap cell (so CJK draws full-width through Silver),
/// one otherwise.
pub fn cellUnits(code: u32, wide_cells: bool) usize {
    if (code == DIM_ON or code == DIM_OFF) return 0;
    if (wide_cells and isWide(code)) return 2;
    return 1;
}

pub const Placement = struct {
    /// Cell at which to draw.
    at: usize,
    /// Cells consumed.
    units: usize,
    /// Running cursor after this code point.
    next: usize,
};

/// Advance the running cell cursor for one code point, inserting a one-cell
/// pad when a wide glyph would straddle the right edge so it starts the next
/// row. Returns `null` for a zero-width toggle.
pub fn placeCell(cursor: usize, cols: usize, code: u32, wide_cells: bool) ?Placement {
    const units = cellUnits(code, wide_cells);
    if (units == 0) return null;
    var cell = cursor;
    if (units == 2 and cols >= 2 and cell % cols == cols - 1) {
        cell += 1; // pad: never split a wide glyph across two rows
    }
    return .{ .at = cell, .units = units, .next = cell + units };
}

/// Grid rows the text actually occupies, so the canvas height hugs the
/// content instead of padding the frame to a full square. Mirrors the
/// renderers' cell accounting: dim toggles are zero-width, wide code points
/// take two cells in bitmap shapes (with a straddle pad), every other code
/// point one; doc layout fills one row per `\n`-separated line.
/// `text` must be valid UTF-8 (validated by `renderPng`/`supportedChars`).
pub fn usedRows(text: []const u8, grid: Grid, doc: bool, wide_cells: bool) usize {
    const rows: usize = if (doc) blk: {
        var n: usize = 1;
        for (text) |b| {
            if (b == '\n') n += 1;
        }
        break :blk n;
    } else blk: {
        var cursor: usize = 0;
        var it = std.unicode.Utf8View.initUnchecked(text).iterator();
        while (it.nextCodepoint()) |cp| {
            if (placeCell(cursor, grid.cols, cp, wide_cells)) |placed| {
                cursor = placed.next;
            }
        }
        break :blk std.math.divCeil(usize, cursor, grid.cols) catch 0;
    };
    return @min(@max(rows, 1), grid.rows);
}

// ============================================================================
// Bitmap rasterization
// ============================================================================

/// Paint the pale highlight bands behind line copies after the first.
fn fillRepeatBands(pixels: []u8, width: usize, height: usize, grid: Grid) void {
    if (grid.repeat <= 1) return;
    var row: usize = 0;
    while (row < grid.rows) : (row += 1) {
        var copy: usize = 1;
        while (copy < grid.repeat) : (copy += 1) {
            const band_top = (row * grid.repeat + copy) * grid.cell_h;
            var y = band_top;
            while (y < @min(band_top + grid.cell_h, height)) : (y += 1) {
                @memset(pixels[y * width .. y * width + width], BG_REPEAT);
            }
        }
    }
}

/// Blit one glyph's bitmask rows at (`left`, `top`), clipped to the canvas.
fn blitGlyph(pixels: []u8, width: usize, height: usize, glyph: Glyph, left: i32, top: i32, ink: u8) void {
    var r: usize = 0;
    while (r < glyph.nrows) : (r += 1) {
        const bits = glyph.rows[r];
        if (bits == 0) continue;
        const y: i32 = top + @as(i32, @intCast(r));
        if (y < 0 or y >= @as(i32, @intCast(height))) continue;
        const row_base = @as(usize, @intCast(y)) * width;
        var b: u8 = 0;
        while (b < glyph.w) : (b += 1) {
            if (bits & (@as(u8, 0x80) >> @intCast(b)) != 0) {
                const x: i32 = left + @as(i32, b);
                if (x >= 0 and x < @as(i32, @intCast(width))) {
                    pixels[row_base + @as(usize, @intCast(x))] = ink;
                }
            }
        }
    }
}

/// Fill one cell box (every repeat copy) with solid ink, clipped to canvas.
fn fillCell(pixels: []u8, width: usize, height: usize, grid: Grid, x_origin: usize, row: usize, ink: u8) void {
    const x0 = @min(x_origin, width);
    const x1 = @min(x_origin + grid.cell_w, width);
    if (x0 >= x1) return;
    var copy: usize = 0;
    while (copy < grid.repeat) : (copy += 1) {
        const top = (row * grid.repeat + copy) * grid.cell_h;
        var y = top;
        while (y < @min(top + grid.cell_h, height)) : (y += 1) {
            @memset(pixels[y * width + x0 .. y * width + x1], ink);
        }
    }
}

/// Collect the UTF-8 code points of `text` into an owned `u32` slice.
fn codepoints(alloc: std.mem.Allocator, text: []const u8) RenderError![]u32 {
    const view = std.unicode.Utf8View.init(text) catch return error.InvalidUtf8;
    var out: std.ArrayListUnmanaged(u32) = .empty;
    errdefer out.deinit(alloc);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        try out.append(alloc, cp);
    }
    return out.toOwnedSlice(alloc) catch return error.OutOfMemory;
}

/// Rasterize `text` onto a `width` x `height` palette-indexed bitmap on the
/// grid's cell box, row-major with no word wrap. Glyphs keep their natural
/// size with the baseline at the font's ascent from the cell top, so a cell
/// taller than the font pads below the baseline (the "8on16" shapes). Each
/// text line is printed `grid.repeat` times; copies after the first sit on
/// the highlight band. Ink cycles through six hues at sentence boundaries
/// (terminator in `.!?` followed by a space or full block) unless
/// `black_ink` pins it to black; `U+000E`/`U+000F` toggle dim gray ink
/// without occupying a cell, and dim wins over both variants. `U+2588`
/// fills its whole cell with pitch-black ink, ignoring hue and dim state.
/// Characters beyond `cols * rows` are ignored; code points missing from the
/// bitmap font draw nothing (the Rust original falls back to the embedded
/// Silver TrueType here — deferred to wave 2).
fn renderBitmap(
    alloc: std.mem.Allocator,
    text: []const u8,
    width: usize,
    height: usize,
    font: Font,
    grid: Grid,
    black_ink: bool,
) RenderError![]u8 {
    const pixels = try alloc.alloc(u8, width * height); // 0 = white background
    @memset(pixels, 0);
    const capacity = grid.cols * grid.rows;
    if (capacity == 0) return pixels;
    fillRepeatBands(pixels, width, height, grid);
    const codes = try codepoints(alloc, text);
    defer alloc.free(codes);
    var sentence: usize = 0;
    var dim = false;
    var cursor: usize = 0;
    for (codes, 0..) |code, i| {
        if (cursor >= capacity) break;
        if (code == DIM_ON) {
            dim = true;
            continue;
        }
        if (code == DIM_OFF) {
            dim = false;
            continue;
        }
        const ink: u8 = if (dim)
            INK_DIM
        else if (black_ink)
            INK_BLACK
        else
            @intCast(1 + sentence % INK_COLORS);
        if ((code == 0x2e or code == 0x21 or code == 0x3f) and
            i + 1 < codes.len and (codes[i + 1] == 0x20 or codes[i + 1] == FULL_BLOCK))
        {
            sentence += 1;
        }
        const placed = placeCell(cursor, grid.cols, code, true) orelse continue;
        cursor = placed.next;
        if (placed.at >= capacity) break;
        const row = placed.at / grid.cols;
        const col = placed.at - row * grid.cols;
        if (code == FULL_BLOCK) {
            fillCell(pixels, width, height, grid, col * grid.cell_w, row, INK_BLACK);
            continue;
        }
        if (font.get(code)) |glyph| {
            if (glyph.nrows == 0) continue;
            const left: i32 = @as(i32, @intCast(col * grid.cell_w)) + glyph.xoff;
            var copy: usize = 0;
            while (copy < grid.repeat) : (copy += 1) {
                const cell_top: i32 = @intCast((row * grid.repeat + copy) * grid.cell_h);
                const top = cell_top + font.ascent - glyph.h - glyph.yoff;
                blitGlyph(pixels, width, height, glyph, left, top, ink);
            }
        }
        // Missing glyph: Rust draws it through the Silver TrueType fallback
        // (deferred); the cell still consumes its units above.
    }
    return pixels;
}

/// Rasterize pre-wrapped text as a two-column "doc" page onto a `width` x
/// `height` palette-indexed bitmap. Input splits on `'\n'` (zero-width):
/// line `li` lands at column `li / rows`, row `li % rows`; each column is
/// `(cols - GUTTER) / 2` cells wide, the second starts `col_w + GUTTER`
/// cells in, and no rule is drawn between them. Lines longer than the column
/// width are clipped (the TypeScript caller pre-wraps; clipping is the
/// overflow guard) and lines past the second column are ignored. Sentence
/// hues advance on a terminator in `.!?` followed by a space, newline, *or*
/// full block; dim toggles, repeat bands, and the `U+2588` black cell fill
/// behave exactly as in the grid renderer.
fn renderDocBitmap(
    alloc: std.mem.Allocator,
    text: []const u8,
    width: usize,
    height: usize,
    font: Font,
    grid: Grid,
    black_ink: bool,
) RenderError![]u8 {
    const pixels = try alloc.alloc(u8, width * height); // 0 = white background
    @memset(pixels, 0);
    const col_w = (grid.cols -| GUTTER) / 2;
    if (col_w == 0 or grid.rows == 0) return pixels;
    fillRepeatBands(pixels, width, height, grid);
    const codes = try codepoints(alloc, text);
    defer alloc.free(codes);
    var sentence: usize = 0;
    var dim = false;
    var line: usize = 0;
    var col: usize = 0;
    for (codes, 0..) |code, i| {
        if (code == DIM_ON) {
            dim = true;
            continue;
        }
        if (code == DIM_OFF) {
            dim = false;
            continue;
        }
        if (code == 0x0a) {
            line += 1;
            col = 0;
            if (line >= grid.rows * 2) break; // past the second column; the caller paginates
            continue;
        }
        const ink: u8 = if (dim)
            INK_DIM
        else if (black_ink)
            INK_BLACK
        else
            @intCast(1 + sentence % INK_COLORS);
        if ((code == 0x2e or code == 0x21 or code == 0x3f) and
            i + 1 < codes.len and
            (codes[i + 1] == 0x20 or codes[i + 1] == 0x0a or codes[i + 1] == FULL_BLOCK))
        {
            sentence += 1;
        }
        const units = cellUnits(code, true);
        var cell = col;
        if (units == 2 and col_w >= 2 and cell == col_w - 1) {
            cell += 1; // pad: never split a wide glyph across the column edge
        }
        col = cell + units;
        if (cell + units > col_w) continue; // clip past the column width
        const column = line / grid.rows;
        const row = line - column * grid.rows;
        const x_origin = column * (col_w + GUTTER) * grid.cell_w;
        if (code == FULL_BLOCK) {
            fillCell(pixels, width, height, grid, x_origin + cell * grid.cell_w, row, INK_BLACK);
            continue;
        }
        if (font.get(code)) |glyph| {
            if (glyph.nrows == 0) continue;
            const left: i32 = @as(i32, @intCast(x_origin + cell * grid.cell_w)) + glyph.xoff;
            var copy: usize = 0;
            while (copy < grid.repeat) : (copy += 1) {
                const cell_top: i32 = @intCast((row * grid.repeat + copy) * grid.cell_h);
                const top = cell_top + font.ascent - glyph.h - glyph.yoff;
                blitGlyph(pixels, width, height, glyph, left, top, ink);
            }
        }
    }
    return pixels;
}

// ============================================================================
// Lanczos3 resampling (stretch shapes)
// ============================================================================

fn lanczos3(x_in: f32) f32 {
    const x = @abs(x_in);
    if (x < 1e-6) return 1.0;
    if (x >= 3.0) return 0.0;
    const pix = std.math.pi * x;
    return (@sin(pix) / pix) * (@sin(pix / 3.0) / (pix / 3.0));
}

const Contribution = struct {
    begin: usize,
    weights: []f32,
};

/// Per-output-pixel kernel contributions for one axis, PIL-convention
/// (`center = (i + 0.5) * scale`, kernel stretched by `max(scale, 1)`,
/// weights normalized). The returned `weights` slices are owned by `alloc`
/// (free each plus the outer slice).
fn contributions(alloc: std.mem.Allocator, src_len: usize, dst_len: usize) RenderError![]Contribution {
    const scale = @as(f32, @floatFromInt(src_len)) / @as(f32, @floatFromInt(dst_len));
    const filt_scale = @max(scale, 1.0);
    const support = 3.0 * filt_scale;
    const out = try alloc.alloc(Contribution, dst_len);
    errdefer {
        for (out[0..dst_len]) |c| {
            if (c.weights.len != 0) alloc.free(c.weights);
        }
        alloc.free(out);
    }
    for (out, 0..) |*dst, i| {
        const center = (@as(f32, @floatFromInt(i)) + 0.5) * scale;
        const begin_f = center - support;
        const begin: usize = if (begin_f < 0) 0 else @intFromFloat(begin_f);
        const end: usize = @min(@as(usize, @intFromFloat(@ceil(center + support))), src_len);
        var total: f32 = 0.0;
        const n = end -| begin;
        const weights = try alloc.alloc(f32, n);
        for (weights, 0..) |*w, k| {
            const x: f32 = @as(f32, @floatFromInt(begin + k)) + 0.5 - center;
            w.* = lanczos3(x / filt_scale);
            total += w.*;
        }
        if (total != 0.0) {
            for (weights) |*w| w.* /= total;
        }
        dst.* = .{ .begin = begin, .weights = weights };
    }
    return out;
}

/// Separable Lanczos3 resize of an interleaved RGB f32 buffer. The f32
/// accumulate uses `@mulAdd` (a single-rounding fused multiply-add), matching
/// the Rust `f32::mul_add` exactly so stretched frames are bit-identical.
fn resizeRgb(
    alloc: std.mem.Allocator,
    src: []const f32,
    sw: usize,
    sh: usize,
    dw: usize,
    dh: usize,
) RenderError![]f32 {
    const horiz = try contributions(alloc, sw, dw);
    defer {
        for (horiz) |c| alloc.free(c.weights);
        alloc.free(horiz);
    }
    const tmp = try alloc.alloc(f32, dw * sh * 3);
    defer alloc.free(tmp);
    for (0..sh) |y| {
        const src_row = src[y * sw * 3 .. (y + 1) * sw * 3];
        const dst_row = tmp[y * dw * 3 .. (y + 1) * dw * 3];
        for (horiz, 0..) |c, x| {
            var acc = [3]f32{ 0.0, 0.0, 0.0 };
            for (c.weights, 0..) |w, k| {
                const s = (c.begin + k) * 3;
                acc[0] = @mulAdd(f32, src_row[s], w, acc[0]);
                acc[1] = @mulAdd(f32, src_row[s + 1], w, acc[1]);
                acc[2] = @mulAdd(f32, src_row[s + 2], w, acc[2]);
            }
            @memcpy(dst_row[x * 3 ..][0..3], &acc);
        }
    }
    const vert = try contributions(alloc, sh, dh);
    defer {
        for (vert) |c| alloc.free(c.weights);
        alloc.free(vert);
    }
    const out = try alloc.alloc(f32, dw * dh * 3);
    @memset(out, 0.0);
    for (vert, 0..) |c, y| {
        const dst_row = out[y * dw * 3 .. (y + 1) * dw * 3];
        for (c.weights, 0..) |w, k| {
            const src_row = tmp[(c.begin + k) * dw * 3 .. (c.begin + k + 1) * dw * 3];
            for (dst_row, src_row) |*d, s| {
                d.* = @mulAdd(f32, s, w, d.*);
            }
        }
    }
    return out;
}

// ============================================================================
// PNG encoding
// ============================================================================

const png_signature = [_]u8{ 0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a };

/// zlib-compress `data` (raw deflate from `std.compress.flate` + the zlib
/// container framing the std API provides: 2-byte header and adler32
/// footer). Returns an owned slice. The `flate.Compress` writer's only
/// failure mode is `error.WriteFailed`, which here always means OOM, so it
/// is remapped to `error.OutOfMemory`.
fn zlibCompress(alloc: std.mem.Allocator, data: []const u8) RenderError![]u8 {
    var out_w = std.Io.Writer.Allocating.initCapacity(alloc, data.len + data.len / 4 + 256) catch
        return error.OutOfMemory;
    errdefer out_w.deinit();
    const deflate_buf = try alloc.alloc(u8, flate.max_window_len);
    defer alloc.free(deflate_buf);
    var comp = flate.Compress.init(&out_w.writer, deflate_buf, .zlib, .best) catch
        return error.OutOfMemory;
    comp.writer.writeAll(data) catch return error.OutOfMemory;
    comp.finish() catch return error.OutOfMemory;
    return out_w.toOwnedSlice() catch return error.OutOfMemory;
}

/// Append one PNG chunk (length, tag, data, CRC-32 of tag+data) to the
/// output writer.
/// `std.Io.Writer` failure is always `error.WriteFailed`, which for the
/// `Allocating` writer used here means the grow failed: remap to OOM.
fn wAll(w: *std.Io.Writer, bytes: []const u8) RenderError!void {
    w.writeAll(bytes) catch |e| switch (e) {
        error.WriteFailed => return error.OutOfMemory,
    };
}

fn writeChunk(w: *std.Io.Writer, tag: []const u8, data: []const u8) RenderError!void {
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(data.len), .big);
    try wAll(w, &len_buf);
    try wAll(w, tag);
    try wAll(w, data);
    var crc = std.hash.Crc32.init();
    crc.update(tag);
    crc.update(data);
    var crc_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_buf, crc.final(), .big);
    try wAll(w, &crc_buf);
}

fn writeIhdr(w: *std.Io.Writer, width: usize, height: usize, bit_depth: u8, color_type: u8) RenderError!void {
    var data: [13]u8 = undefined;
    std.mem.writeInt(u32, data[0..4], @intCast(width), .big);
    std.mem.writeInt(u32, data[4..8], @intCast(height), .big);
    data[8] = bit_depth;
    data[9] = color_type;
    data[10] = 0; // compression
    data[11] = 0; // filter
    data[12] = 0; // interlace
    try writeChunk(w, "IHDR", &data);
}

/// Pack one-byte-per-pixel palette indices into `bits`-per-pixel PNG
/// scanline data (big-endian within each byte), remapping each global
/// palette index through `remap` to its per-frame slot on the way.
fn packBits(
    alloc: std.mem.Allocator,
    pixels: []const u8,
    width: usize,
    height: usize,
    bits: usize,
    remap: *const [PALETTE.len]u8,
) RenderError![]u8 {
    const per = 8 / bits;
    const row_bytes = (width + per - 1) / per;
    const packed_data = try alloc.alloc(u8, row_bytes * height);
    @memset(packed_data, 0);
    for (0..height) |y| {
        const src = pixels[y * width .. (y + 1) * width];
        const dst = packed_data[y * row_bytes .. (y + 1) * row_bytes];
        for (src, 0..) |px, x| {
            dst[x / per] |= remap[px] << @intCast(bits * (per - 1 - x % per));
        }
    }
    return packed_data;
}

/// Encode a palette-indexed bitmap as an indexed PNG with `None` row
/// filtering (the glyph bitmap is already minimal-entropy; filtering costs
/// encode time without helping deflate).
///
/// The palette is narrowed to the colors the frame actually uses and the bit
/// depth follows: a plain `bw` frame (background + ink) packs 1-bit rows, a
/// dim/banded frame 2-bit, sentence-hue frames 4-bit — bw frames shed
/// another ~half of the pre-deflate stream vs the fixed 4-bit layout.
pub fn encodeIndexedPng(
    alloc: std.mem.Allocator,
    pixels: []const u8,
    width: usize,
    height: usize,
) RenderError![]u8 {
    var used = [_]bool{false} ** PALETTE.len;
    for (pixels) |px| used[px] = true;
    var remap = [_]u8{0} ** PALETTE.len;
    var palette: [PALETTE.len * 3]u8 = undefined;
    var palette_len: usize = 0;
    var count: u8 = 0;
    for (0..PALETTE.len) |global| {
        if (used[global]) {
            remap[global] = count;
            count += 1;
            const color = PALETTE[global];
            palette[palette_len..][0..3].* = color;
            palette_len += 3;
        }
    }
    const bits: u8 = if (count <= 2) 1 else if (count <= 4) 2 else 4;
    const bit_depth: u8 = bits;
    const packed_data = try packBits(alloc, pixels, width, height, bits, &remap);
    defer alloc.free(packed_data);
    const per = 8 / bits;
    const row_bytes = (width + per - 1) / per;
    // Scanlines with a leading filter byte (None).
    const raw = try alloc.alloc(u8, height * (row_bytes + 1));
    defer alloc.free(raw);
    for (0..height) |y| {
        raw[y * (row_bytes + 1)] = 0;
        @memcpy(raw[y * (row_bytes + 1) + 1 ..][0..row_bytes], packed_data[y * row_bytes ..][0..row_bytes]);
    }
    const idat = try zlibCompress(alloc, raw);
    defer alloc.free(idat);

    var out_w = std.Io.Writer.Allocating.initCapacity(alloc, 1024) catch return error.OutOfMemory;
    errdefer out_w.deinit();
    try wAll(&out_w.writer, &png_signature);
    try writeChunk(&out_w.writer, "IHDR", &ihdrBytes(width, height, bit_depth, 3));
    try writeChunk(&out_w.writer, "PLTE", palette[0..palette_len]);
    try writeChunk(&out_w.writer, "IDAT", idat);
    try writeChunk(&out_w.writer, "IEND", &.{});
    return out_w.toOwnedSlice() catch return error.OutOfMemory;
}

/// Encode an interleaved RGB8 buffer as PNG (8-bit truecolor). Stretched
/// frames are continuous-tone, so a light `None` row filter is used here —
/// the Rust original uses the png crate's adaptive filtering, but filter
/// choice does not affect decoded pixels, only size.
pub fn encodeRgbPng(
    alloc: std.mem.Allocator,
    pixels: []const u8,
    width: usize,
    height: usize,
) RenderError![]u8 {
    const raw = try alloc.alloc(u8, height * (width * 3 + 1));
    defer alloc.free(raw);
    for (0..height) |y| {
        raw[y * (width * 3 + 1)] = 0;
        @memcpy(raw[y * (width * 3 + 1) + 1 ..][0 .. width * 3], pixels[y * width * 3 ..][0 .. width * 3]);
    }
    const idat = try zlibCompress(alloc, raw);
    defer alloc.free(idat);

    var out_w = std.Io.Writer.Allocating.initCapacity(alloc, 1024) catch return error.OutOfMemory;
    errdefer out_w.deinit();
    try wAll(&out_w.writer, &png_signature);
    try writeChunk(&out_w.writer, "IHDR", &ihdrBytes(width, height, 8, 2));
    try writeChunk(&out_w.writer, "IDAT", idat);
    try writeChunk(&out_w.writer, "IEND", &.{});
    return out_w.toOwnedSlice() catch return error.OutOfMemory;
}

fn ihdrBytes(width: usize, height: usize, bit_depth: u8, color_type: u8) [13]u8 {
    var data: [13]u8 = undefined;
    std.mem.writeInt(u32, data[0..4], @intCast(width), .big);
    std.mem.writeInt(u32, data[4..8], @intCast(height), .big);
    data[8] = bit_depth;
    data[9] = color_type;
    data[10] = 0; // compression
    data[11] = 0; // filter
    data[12] = 0; // interlace
    return data;
}

// ============================================================================
// Entry points
// ============================================================================

pub const RenderError = error{
    /// `size == 0` or `size > MAX_FRAME_SIZE`.
    InvalidFrameSize,
    /// Font name not in { "5x8", "8x8", "6x12", "8x13", "silver" }.
    UnknownFont,
    /// `"silver"` is recognized but TTF rasterization is deferred to wave 2.
    SilverDeferred,
    /// Variant not in { "sent", "bw" }.
    UnknownVariant,
    /// Columns not in { 1, 2 }.
    InvalidColumns,
    /// The frame cannot fit a single cell of the requested pitch.
    GridEmpty,
    /// `text`/`chars` is not valid UTF-8.
    InvalidUtf8,
    OutOfMemory,
};

/// Shape options for one snapcompact frame. Mirrors
/// `SnapcompactRenderOptions` in `packages/natives/native/index.d.ts`
/// (all fields optional except `size`; `font`/`variant` are borrowed UTF-8
/// slices that must outlive the call).
pub const RenderOptions = struct {
    /// Frame width in pixels; also bounds the grid rows
    /// (`floor(size/cellHeight/lineRepeat)`). Output height hugs the rows the
    /// text actually uses instead of padding to a square.
    size: u32,
    /// Bundled font: `"5x8"`, `"6x12"`, `"8x13"` (X.org BDF), `"8x8"`
    /// (unscii-8), or `"silver"` (embedded TrueType). Default `"5x8"`.
    font: ?[]const u8 = null,
    /// Target cell advance in pixels. Differing from the font's natural cell
    /// triggers the Lanczos stretch path. Default: font natural width.
    cell_width: ?u32 = null,
    /// Target cell pitch in pixels. Default: font natural height.
    cell_height: ?u32 = null,
    /// Ink variant: `"sent"` (six-hue sentence cycling) or `"bw"` (black).
    /// Default `"sent"`.
    variant: ?[]const u8 = null,
    /// Print each text line this many times; copies after the first sit on a
    /// pale highlight band. Default 1.
    line_repeat: ?u32 = null,
    /// Stretch behavior. Unset: auto — Lanczos-stretch whenever the target
    /// cell differs from the font's natural cell. `false`: never stretch —
    /// render indexed with glyphs at natural size on the requested cell box
    /// (e.g. 8x13 glyphs on an 8x16 pitch, the "8on16" shapes). `true`: force
    /// the stretch path (identical to auto; natural cells render indexed).
    stretch: ?bool = null,
    /// Layout columns: `1` (default) row-major grid; `2` two newspaper "doc"
    /// columns of pre-wrapped newline-separated lines.
    columns: ?u32 = null,
};

/// Render one snapcompact frame: print pre-normalized text onto a
/// `size`-wide bitmap and encode it as PNG.
///
/// The bitmap height hugs the rows the text actually occupies
/// (`usedRows * lineRepeat * cellHeight`), so a partially filled frame never
/// pays for blank padding rows. The glyph grid holds
/// `floor(size/cellWidth) * floor(size/cellHeight/lineRepeat)` characters;
/// input beyond that is ignored. Native-cell bitmap-font shapes encode as
/// indexed PNG; stretched bitmap-font shapes (target cell != font cell)
/// encode as RGB after a Lanczos3 resize.
/// `stretch: false` pins bitmap fonts to the indexed path, printing
/// natural-size glyphs on the requested cell box; `columns: 2` flows
/// pre-wrapped newline-separated lines down two newspaper columns.
/// `U+000E`/`U+000F` in `text` toggle dim-gray ink spans without occupying
/// a cell.
///
/// Returns the PNG bytes (base64 is applied by the wrapper later); the
/// caller owns the slice.
pub fn renderPng(alloc: std.mem.Allocator, text: []const u8, options: RenderOptions) RenderError![]u8 {
    const size = options.size;
    if (size == 0 or size > MAX_FRAME_SIZE) return error.InvalidFrameSize;
    const font_name = options.font orelse "5x8";
    const resolved = try resolveFont(font_name);
    const font = switch (resolved) {
        .silver => return error.SilverDeferred,
        .bitmap => |f| f,
    };
    const black_ink = if (std.mem.eql(u8, options.variant orelse "sent", "sent"))
        false
    else if (std.mem.eql(u8, options.variant orelse "sent", "bw"))
        true
    else
        return error.UnknownVariant;
    const natural_w = font.cell_w;
    const natural_h = font.cell_h;
    const target_w = @max(options.cell_width orelse natural_w, 1);
    const target_h = @max(options.cell_height orelse natural_h, 1);
    const repeat = @max(options.line_repeat orelse 1, 1);
    const columns = options.columns orelse 1;
    if (columns != 1 and columns != 2) return error.InvalidColumns;
    const doc = columns == 2;
    const grid = Grid{
        .cols = size / target_w,
        .rows = size / target_h / repeat,
        .repeat = repeat,
        .cell_w = target_w,
        .cell_h = target_h,
    };
    if (grid.cols == 0 or grid.rows == 0) return error.GridEmpty;
    _ = std.unicode.Utf8View.init(text) catch return error.InvalidUtf8;
    // Tight canvas: width stays the frame edge (the reading geometry the
    // caller derives cols from), height hugs the rows the text needs. Bitmap
    // shapes draw wide code points across two cells, so they count double
    // here; every font this port supports is a bitmap shape (Silver — the
    // square-celled shape — is deferred), so `wide_cells` is always true.
    const used = usedRows(text, grid, doc, true);
    const height = used * grid.repeat * grid.cell_h;

    const stretch = (options.stretch orelse true) and
        (target_w != natural_w or target_h != natural_h);
    if (!stretch) {
        // Indexed path: rasterize straight onto the frame at the requested
        // cell box (the natural cell, or natural glyphs on a padded pitch
        // when `stretch: false`).
        const pixels = if (doc)
            try renderDocBitmap(alloc, text, size, height, font, grid, black_ink)
        else
            try renderBitmap(alloc, text, size, height, font, grid, black_ink);
        defer alloc.free(pixels);
        return encodeIndexedPng(alloc, pixels, size, height);
    }

    // Stretch shape: rasterize at the font's natural cell on a tight canvas
    // (layout stays in character cells from the target grid), Lanczos3-
    // resample to the target cell, paste onto the white frame.
    const native = Grid{
        .cell_w = natural_w,
        .cell_h = natural_h,
        .cols = grid.cols,
        .rows = grid.rows,
        .repeat = grid.repeat,
    };
    const src_w = grid.cols * natural_w;
    const src_h = used * grid.repeat * natural_h;
    const dst_w = grid.cols * target_w;
    const dst_h = used * grid.repeat * target_h;
    const indexed = if (doc)
        try renderDocBitmap(alloc, text, src_w, src_h, font, native, black_ink)
    else
        try renderBitmap(alloc, text, src_w, src_h, font, native, black_ink);
    defer alloc.free(indexed);
    const rgb = try alloc.alloc(f32, src_w * src_h * 3);
    defer alloc.free(rgb);
    for (indexed, 0..) |idx, i| {
        const color = PALETTE[idx];
        rgb[i * 3] = @floatFromInt(color[0]);
        rgb[i * 3 + 1] = @floatFromInt(color[1]);
        rgb[i * 3 + 2] = @floatFromInt(color[2]);
    }
    const resized = try resizeRgb(alloc, rgb, src_w, src_h, dst_w, dst_h);
    defer alloc.free(resized);
    const frame = try alloc.alloc(u8, size * dst_h * 3);
    defer alloc.free(frame);
    @memset(frame, 255);
    const copy_w = @min(dst_w, size);
    for (0..dst_h) |y| {
        const src_row = resized[y * dst_w * 3 .. y * dst_w * 3 + copy_w * 3];
        const dst_row = frame[y * size * 3 .. y * size * 3 + copy_w * 3];
        for (src_row, dst_row) |s, *d| {
            d.* = @intFromFloat(std.math.clamp(@round(s), 0.0, 255.0));
        }
    }
    return encodeRgbPng(alloc, frame, size, dst_h);
}

/// Return the subset of `chars` that the named snapcompact font can render.
///
/// The TypeScript normalizer uses this to keep Unicode text intact only when
/// the selected native font has a glyph for it; renderer control codes are
/// considered renderable because they are interpreted outside font lookup.
/// Returns an owned UTF-8 slice.
pub fn supportedChars(alloc: std.mem.Allocator, font_name: []const u8, chars: []const u8) RenderError![]u8 {
    const resolved = try resolveFont(font_name);
    const font = switch (resolved) {
        .silver => return error.SilverDeferred,
        .bitmap => |f| f,
    };
    const view = std.unicode.Utf8View.init(chars) catch return error.InvalidUtf8;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp == DIM_ON or cp == DIM_OFF or cp == FULL_BLOCK or cp == 0x0a or font.supports(cp)) {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
            out.appendSlice(alloc, buf[0..n]) catch return error.OutOfMemory;
        }
    }
    return out.toOwnedSlice(alloc) catch return error.OutOfMemory;
}

// ============================================================================
// Tests (ported from the in-file Rust tests in snapcompact.rs)
// ============================================================================

test "fonts parse ascii coverage" {
    const fonts = [_]Font{ try FONT_5X8.get(), try FONT_8X8.get() };
    for (fonts) |font| {
        try std.testing.expectEqual(@as(i32, 7), font.ascent);
        // Every printable ASCII char must have a glyph.
        var cp: u32 = 0x20;
        while (cp < 0x7f) : (cp += 1) {
            try std.testing.expect(font.get(cp) != null);
        }
    }
}

test "xorg fonts parse and render" {
    const cases = [_]struct { font: Font, ascent: i32, name: []const u8 }{
        .{ .font = try FONT_6X12.get(), .ascent = 10, .name = "6x12" },
        .{ .font = try FONT_8X13.get(), .ascent = 11, .name = "8x13" },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.ascent, case.font.ascent);
        var cp: u32 = 0x20;
        while (cp < 0x7f) : (cp += 1) {
            try std.testing.expect(case.font.get(cp) != null);
        }
    }
    const grid_6x12 = Grid{ .cols = 10, .rows = 5, .repeat = 1, .cell_w = 6, .cell_h = 12 };
    const p6 = try renderBitmap(std.testing.allocator, "Hello", 60, 60, try FONT_6X12.get(), grid_6x12, true);
    defer std.testing.allocator.free(p6);
    try std.testing.expect(std.mem.indexOfScalar(u8, p6, INK_BLACK) != null);
    const grid_8x13 = Grid{ .cols = 8, .rows = 8, .repeat = 1, .cell_w = 8, .cell_h = 13 };
    const p8 = try renderBitmap(std.testing.allocator, "Hello", 64, 104, try FONT_8X13.get(), grid_8x13, true);
    defer std.testing.allocator.free(p8);
    try std.testing.expect(std.mem.indexOfScalar(u8, p8, INK_BLACK) != null);
}

test "bitmap inks sentences and caps capacity" {
    // 40px -> 8 cols x 5 rows = 40 cells (5x8 font).
    const grid = Grid{ .cols = 8, .rows = 5, .repeat = 1, .cell_w = 5, .cell_h = 8 };
    const pixels = try renderBitmap(std.testing.allocator, "Hi. Ok.", 40, 40, try FONT_5X8.get(), grid, false);
    defer std.testing.allocator.free(pixels);
    var has1 = false;
    var has2 = false;
    var has3 = false;
    for (pixels) |p| {
        if (p == 0) continue;
        if (p == 1) has1 = true;
        if (p == 2) has2 = true;
        if (p == 3) has3 = true;
    }
    try std.testing.expect(has1);
    try std.testing.expect(has2);
    try std.testing.expect(!has3);

    // Overflow input renders without panicking and stays in-bounds.
    const overflow = try renderBitmap(std.testing.allocator, "x" ** 100, 40, 40, try FONT_5X8.get(), grid, false);
    defer std.testing.allocator.free(overflow);
    try std.testing.expectEqual(@as(usize, 40 * 40), overflow.len);
}

test "bw variant prints black only" {
    const grid = Grid{ .cols = 8, .rows = 8, .repeat = 1, .cell_w = 8, .cell_h = 8 };
    const pixels = try renderBitmap(std.testing.allocator, "Hi. Ok.", 64, 64, try FONT_8X8.get(), grid, true);
    defer std.testing.allocator.free(pixels);
    var count: usize = 0;
    for (pixels) |p| {
        if (p == 0) continue;
        count += 1;
        try std.testing.expectEqual(INK_BLACK, p);
    }
    try std.testing.expect(count != 0);
}

test "dim markers toggle gray without consuming cells" {
    const grid = Grid{ .cols = 8, .rows = 8, .repeat = 1, .cell_w = 8, .cell_h = 8 };
    const pixels = try renderBitmap(std.testing.allocator, "\x0eAB\x0fCD", 64, 64, try FONT_8X8.get(), grid, true);
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(std.mem.indexOfScalar(u8, pixels, INK_DIM) != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, pixels, INK_BLACK) != null);
    // Markers are zero-width: glyphs land in the same cells as without them.
    const plain = try renderBitmap(std.testing.allocator, "ABCD", 64, 64, try FONT_8X8.get(), grid, true);
    defer std.testing.allocator.free(plain);
    for (pixels, plain) |a, b| {
        try std.testing.expect((a != 0) == (b != 0));
    }
}

test "line repeat duplicates rows on highlight bands" {
    // 64px, 8x8 font, repeat 2 -> 8 cols x 4 unique rows.
    const grid = Grid{ .cols = 8, .rows = 4, .repeat = 2, .cell_w = 8, .cell_h = 8 };
    const pixels = try renderBitmap(std.testing.allocator, "ABCDEFGH", 64, 64, try FONT_8X8.get(), grid, true);
    defer std.testing.allocator.free(pixels);
    // Copy band (rows 8..16) carries the highlight background.
    var band_has = false;
    for (pixels[9 * 64 .. 10 * 64]) |p| {
        if (p == BG_REPEAT) band_has = true;
    }
    try std.testing.expect(band_has);
    // Identical glyph ink in both copies: compare full 8-row bands modulo
    // background.
    for (0..8) |y| {
        for (0..64) |x| {
            const a = pixels[y * 64 + x];
            const b = pixels[(y + 8) * 64 + x];
            try std.testing.expect((a == INK_BLACK) == (b == INK_BLACK));
        }
    }
}

test "full block fills cell pitch black" {
    const grid = Grid{ .cols = 8, .rows = 4, .repeat = 2, .cell_w = 8, .cell_h = 8 };
    // The block's black fill beats both the dim span and the sent hues.
    const pixels = try renderBitmap(std.testing.allocator, "\x0ea\u{2588}b\x0f", 64, 64, try FONT_8X8.get(), grid, false);
    defer std.testing.allocator.free(pixels);
    var copy: usize = 0;
    while (copy < 2) : (copy += 1) {
        var y = copy * 8;
        while (y < (copy + 1) * 8) : (y += 1) {
            var x: usize = 8;
            while (x < 16) : (x += 1) {
                try std.testing.expectEqual(INK_BLACK, pixels[y * 64 + x]);
            }
        }
    }
    try std.testing.expect(std.mem.indexOfScalar(u8, pixels, INK_DIM) != null);
    const hued = try renderBitmap(std.testing.allocator, "Hi.\u{2588}Ok.", 64, 64, try FONT_8X8.get(), grid, false);
    defer std.testing.allocator.free(hued);
    try std.testing.expect(std.mem.indexOfScalar(u8, hued, 2) != null);
}

test "doc full block fills cell" {
    // col_w = (13 - GUTTER) / 2 = 5; block at line 0, cell 1 -> x 8..16.
    const grid = Grid{ .cols = 13, .rows = 2, .repeat = 1, .cell_w = 8, .cell_h = 8 };
    const pixels = try renderDocBitmap(std.testing.allocator, "a\u{2588}b\nc", 104, 16, try FONT_8X8.get(), grid, true);
    defer std.testing.allocator.free(pixels);
    var y: usize = 0;
    while (y < 8) : (y += 1) {
        var x: usize = 8;
        while (x < 16) : (x += 1) {
            try std.testing.expectEqual(INK_BLACK, pixels[y * 104 + x]);
        }
    }
}

test "doc layout flows lines into second column" {
    // 64px, 8x16 cells -> cols 8, rows 4, col_w = (8 - 3) / 2 = 2.
    const grid = Grid{ .cols = 8, .rows = 4, .repeat = 1, .cell_w = 8, .cell_h = 16 };
    const pixels = try renderDocBitmap(std.testing.allocator, "A\nB\nC\nD\nE", 64, 64, try FONT_8X13.get(), grid, true);
    defer std.testing.allocator.free(pixels);
    // Line 4 (the rows+1-th) lands at the second column's x origin:
    // 1 * (col_w + GUTTER) * cell_w = 40, row band 0.
    var col2 = false;
    for (0..13) |y| {
        for (40..48) |x| {
            if (pixels[y * 64 + x] == INK_BLACK) col2 = true;
        }
    }
    try std.testing.expect(col2);
    // '\n' consumes no cell: line 1 starts back at x 0 in row band 1.
    var row1 = false;
    for (16..29) |y| {
        for (0..8) |x| {
            if (pixels[y * 64 + x] == INK_BLACK) row1 = true;
        }
    }
    try std.testing.expect(row1);
    // One-char lines leave the rest of column 0 and the gutter blank.
    for (0..64) |y| {
        for (8..40) |x| {
            try std.testing.expectEqual(@as(u8, 0), pixels[y * 64 + x]);
        }
    }
}

test "doc sentence hue advances across newline boundary" {
    // 152px wide: cols 19, col_w = (19 - 3) / 2 = 8.
    const grid = Grid{ .cols = 19, .rows = 4, .repeat = 1, .cell_w = 8, .cell_h = 16 };
    const pixels = try renderDocBitmap(std.testing.allocator, "Hi.\nOk", 152, 64, try FONT_8X13.get(), grid, false);
    defer std.testing.allocator.free(pixels);
    var has1 = false;
    var has2 = false;
    var has3 = false;
    for (pixels) |p| {
        if (p == 0) continue;
        if (p == 1) has1 = true;
        if (p == 2) has2 = true;
        if (p == 3) has3 = true;
    }
    try std.testing.expect(has1);
    try std.testing.expect(has2);
    try std.testing.expect(!has3);

    // Grid mode keeps the space-only rule: no advance across '\n'.
    const gridmode = try renderBitmap(std.testing.allocator, "Hi.\nOk", 152, 64, try FONT_8X13.get(), grid, false);
    defer std.testing.allocator.free(gridmode);
    var gm1 = false;
    var gm2 = false;
    for (gridmode) |p| {
        if (p == 1) gm1 = true;
        if (p == 2) gm2 = true;
    }
    try std.testing.expect(gm1);
    try std.testing.expect(!gm2);
}

test "wide cells consume two grid cells with straddle padding" {
    // 8x8 font, cols 8: CJK (U+4E60) takes two cells; starting at cell 7 it
    // pads to cell 8 so it never straddles the row edge.
    try std.testing.expect(isWide(0x4e60));
    try std.testing.expect(isWide(0x3042));
    try std.testing.expect(!isWide(0x41));
    try std.testing.expectEqual(@as(usize, 0), cellUnits(DIM_ON, true));
    try std.testing.expectEqual(@as(usize, 2), cellUnits(0x4e60, true));
    try std.testing.expectEqual(@as(usize, 1), cellUnits(0x4e60, false));

    const grid = Grid{ .cols = 8, .rows = 4, .repeat = 1, .cell_w = 8, .cell_h = 8 };
    // Two wide chars back-to-back: 2 + 2 cells, no padding needed.
    const placed = placeCell(0, 8, 0x4e60, true).?;
    try std.testing.expectEqual(@as(usize, 0), placed.at);
    try std.testing.expectEqual(@as(usize, 2), placed.units);
    try std.testing.expectEqual(@as(usize, 2), placed.next);
    // Wide char straddling the right edge pads into the next row.
    const padded = placeCell(7, 8, 0x4e60, true).?;
    try std.testing.expectEqual(@as(usize, 8), padded.at);
    try std.testing.expectEqual(@as(usize, 10), padded.next);
    // used_rows accounts the doubled cells: "A你" = 3 cells on 8 cols -> 1 row.
    try std.testing.expectEqual(@as(usize, 1), usedRows("A\u{4f60}", grid, false, true));
    // A padded wide char spills into a second row: cells 0..7 filled + pad.
    try std.testing.expectEqual(@as(usize, 2), usedRows("ABCDEFG\u{4f60}", grid, false, true));
    // Dim toggles add no row.
    try std.testing.expectEqual(@as(usize, 1), usedRows("\x0eABCDEFG\x0f", grid, false, true));
}

test "stretch false renders natural glyphs on padded pitch" {
    const png = try renderPng(std.testing.allocator, "Hello there. General Kenobi!", .{
        .size = 128,
        .font = "8x13",
        .cell_width = 8,
        .cell_height = 16,
        .stretch = false,
        .variant = "bw",
    });
    defer std.testing.allocator.free(png);
    try std.testing.expectEqual(@as(u8, 3), png[25]);
    // IHDR width/height live at bytes 16..24, big-endian.
    const w = std.mem.readInt(u32, png[16..20], .big);
    const h = std.mem.readInt(u32, png[20..24], .big);
    // "Hello there. General Kenobi!" is 28 chars on a 16-col grid: 2 rows
    // of the 16px pitch — the height hugs them instead of padding to 128.
    try std.testing.expectEqual(@as(u32, 128), w);
    try std.testing.expectEqual(@as(u32, 32), h);

    // Glyph ink must sit in the top 13px of every 16px pitch row.
    const grid = Grid{ .cols = 16, .rows = 8, .repeat = 1, .cell_w = 8, .cell_h = 16 };
    const pixels = try renderBitmap(std.testing.allocator, "Hgjpqy. Mixed descenders!", 128, 128, try FONT_8X13.get(), grid, true);
    defer std.testing.allocator.free(pixels);
    for (pixels, 0..) |p, i| {
        if (p == INK_BLACK) {
            const y = i / 128;
            try std.testing.expect(y % 16 < 13);
        }
    }
}

test "frame height hugs used rows" {
    const opts_8x8 = RenderOptions{ .size = 64, .font = "8x8" };
    // 8 cols of 8x8 cells: 10 chars span 2 rows -> 16px tall.
    try expectDims(try renderPng(std.testing.allocator, "0123456789", opts_8x8), 64, 16);
    // Dim toggles are zero-width and must not add a row.
    try expectDims(try renderPng(std.testing.allocator, "\x0e01234567\x0f", opts_8x8), 64, 8);
    // Capacity-filling text keeps the full grid height.
    try expectDims(try renderPng(std.testing.allocator, "x" ** 64, opts_8x8), 64, 64);
    // Repeat shapes hug `usedRows * repeat` copy bands.
    const repeated = try renderPng(std.testing.allocator, "0123456789", .{ .line_repeat = 2, .size = 64, .font = "8x8" });
    try expectDims(repeated, 64, 32);
    // Doc layout counts `\n` lines down the first column.
    const doc = try renderPng(std.testing.allocator, "Hello there.\nSecond line", .{
        .size = 256,
        .font = "8x13",
        .cell_width = 8,
        .cell_height = 16,
        .stretch = false,
        .columns = 2,
    });
    try expectDims(doc, 256, 32);
    // The stretch path hugs too (RGB output, 6x6 target cells).
    const stretched = try renderPng(std.testing.allocator, "0123456789ab", .{
        .size = 60,
        .font = "8x8",
        .cell_width = 6,
        .cell_height = 6,
    });
    try expectDims(stretched, 60, 12);
}

fn expectDims(png: []const u8, w: u32, h: u32) !void {
    defer std.testing.allocator.free(png);
    try std.testing.expectEqual(w, std.mem.readInt(u32, png[16..20], .big));
    try std.testing.expectEqual(h, std.mem.readInt(u32, png[20..24], .big));
}

test "render native is indexed and stretch is rgb" {
    const native = try renderPng(std.testing.allocator, "Hello world. Again.", .{
        .size = 128,
        .font = "8x8",
        .variant = "bw",
        .line_repeat = 2,
    });
    defer std.testing.allocator.free(native);
    // PNG color type lives at byte 25 of the IHDR: 3 = indexed.
    try std.testing.expectEqual(@as(u8, 3), native[25]);

    const stretched = try renderPng(std.testing.allocator, "Hello world. Again.", .{
        .size = 128,
        .font = "8x8",
        .cell_width = 6,
        .cell_height = 6,
    });
    defer std.testing.allocator.free(stretched);
    // 2 = truecolor RGB.
    try std.testing.expectEqual(@as(u8, 2), stretched[25]);

    const legacy = try renderPng(std.testing.allocator, "Hi. Ok.", .{ .size = 40 });
    defer std.testing.allocator.free(legacy);
    try std.testing.expectEqual(@as(u8, 3), legacy[25]);
}

test "indexed png narrows palette and bit depth" {
    // Plain bw, no dim/band/repeat: background + black ink = 1-bit.
    const bw = try renderPng(std.testing.allocator, "Hello world. Again.", .{
        .size = 128,
        .font = "8x8",
        .variant = "bw",
    });
    defer std.testing.allocator.free(bw);
    try std.testing.expectEqual(@as(usize, 1), depthAndPalette(bw).depth);
    try std.testing.expectEqual(@as(usize, 2), depthAndPalette(bw).colors);

    // bw with a dim span and repeat bands: 4 colors = 2-bit.
    const dim = try renderPng(std.testing.allocator, "Read \x0ethe dim part\x0f now.", .{
        .size = 128,
        .font = "8x8",
        .variant = "bw",
        .line_repeat = 2,
    });
    defer std.testing.allocator.free(dim);
    try std.testing.expectEqual(@as(usize, 2), depthAndPalette(dim).depth);
    try std.testing.expectEqual(@as(usize, 4), depthAndPalette(dim).colors);

    // Two sentence hues + background fit 2-bit, palette still narrowed.
    const sent = try renderPng(std.testing.allocator, "Hi. Ok.", .{
        .size = 128,
        .font = "8x8",
        .variant = "sent",
    });
    defer std.testing.allocator.free(sent);
    const sd = depthAndPalette(sent);
    try std.testing.expectEqual(@as(usize, 2), sd.depth);
    try std.testing.expectEqual(@as(usize, 3), sd.colors);
}

const DepthAndPalette = struct { depth: usize, colors: usize };

/// IHDR bit depth lives at byte 24; PLTE length is the chunk length word 8
/// bytes after the "PLTE" tag position.
fn depthAndPalette(png: []const u8) DepthAndPalette {
    const tag = std.mem.indexOf(u8, png, "PLTE").?;
    const len = std.mem.readInt(u32, png[tag - 4 .. tag][0..4], .big);
    return .{ .depth = png[24], .colors = len / 3 };
}

test "rejects bad shapes" {
    try std.testing.expectError(error.InvalidFrameSize, renderPng(std.testing.allocator, "x", .{ .size = 0 }));
    try std.testing.expectError(error.UnknownFont, renderPng(std.testing.allocator, "x", .{ .size = 64, .font = "9x9" }));
    try std.testing.expectError(error.UnknownVariant, renderPng(std.testing.allocator, "x", .{ .size = 64, .variant = "zebra" }));
    try std.testing.expectError(error.InvalidColumns, renderPng(std.testing.allocator, "x", .{ .size = 64, .columns = 3 }));
    try std.testing.expectError(error.SilverDeferred, renderPng(std.testing.allocator, "x", .{ .size = 64, .font = "silver" }));
    try std.testing.expectError(error.SilverDeferred, supportedChars(std.testing.allocator, "silver", "abc"));
    try std.testing.expectError(error.UnknownFont, supportedChars(std.testing.allocator, "9x9", "abc"));
}

test "supported chars filters by font coverage" {
    const s = try supportedChars(std.testing.allocator, "8x8", "abc\u{2588}\x0eZ\u{4f60}");
    defer std.testing.allocator.free(s);
    // ASCII and control codes survive; CJK (missing from unscii-8) does not.
    try std.testing.expectEqualStrings("abc\u{2588}\x0eZ", s);
}

test "columns validates and renders doc frames" {
    // Indexed doc frame (stretch: false on a padded pitch).
    const doc = try renderPng(std.testing.allocator, "Hello there.\nSecond line", .{
        .size = 256,
        .font = "8x13",
        .cell_width = 8,
        .cell_height = 16,
        .stretch = false,
        .columns = 2,
    });
    defer std.testing.allocator.free(doc);
    try std.testing.expectEqual(@as(u8, 3), doc[25]);
    // Doc layout also applies on the stretch path (RGB output).
    const stretched = try renderPng(std.testing.allocator, "Hello there.\nSecond line", .{
        .size = 256,
        .font = "8x13",
        .cell_width = 6,
        .cell_height = 12,
        .columns = 2,
    });
    defer std.testing.allocator.free(stretched);
    try std.testing.expectEqual(@as(u8, 2), stretched[25]);
}

test "indexed png round-trips through zlib deflate" {
    const grid = Grid{ .cols = 8, .rows = 8, .repeat = 1, .cell_w = 8, .cell_h = 8 };
    const pixels = try renderBitmap(std.testing.allocator, "Hello world. Again.", 64, 64, try FONT_8X8.get(), grid, true);
    defer std.testing.allocator.free(pixels);
    const png = try encodeIndexedPng(std.testing.allocator, pixels, 64, 64);
    defer std.testing.allocator.free(png);

    const idat = try collectChunk(std.testing.allocator, png, "IDAT");
    defer std.testing.allocator.free(idat);
    const raw = try inflateZlib(std.testing.allocator, idat);
    defer std.testing.allocator.free(raw);

    const bits: usize = png[24];
    const per = 8 / bits;
    const row_bytes = (64 + per - 1) / per;
    try std.testing.expectEqual(@as(usize, 64 * (row_bytes + 1)), raw.len);
    // The encoder packs *remapped* (per-frame) palette slots, so rebuild the
    // remap the way encodeIndexedPng does and compare against that.
    var used = [_]bool{false} ** PALETTE.len;
    for (pixels) |px| used[px] = true;
    var remap = [_]u8{0} ** PALETTE.len;
    var count: u8 = 0;
    for (0..PALETTE.len) |global| {
        if (used[global]) {
            remap[global] = count;
            count += 1;
        }
    }
    // Unpack and compare with the remapped source indices.
    for (0..64) |y| {
        try std.testing.expectEqual(@as(u8, 0), raw[y * (row_bytes + 1)]);
        for (0..64) |x| {
            const byte = raw[y * (row_bytes + 1) + 1 + x / per];
            const shift: u3 = @intCast(bits * (per - 1 - x % per));
            const idx = (byte >> shift) & ((@as(u8, 1) << @intCast(bits)) - 1);
            try std.testing.expectEqual(remap[pixels[y * 64 + x]], idx);
        }
    }
}

test "rgb png round-trips through zlib deflate" {
    var pixels: [64 * 64 * 3]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = @truncate(i * 7);
    const png = try encodeRgbPng(std.testing.allocator, &pixels, 64, 64);
    defer std.testing.allocator.free(png);
    try std.testing.expectEqual(@as(u8, 2), png[25]);

    const idat = try collectChunk(std.testing.allocator, png, "IDAT");
    defer std.testing.allocator.free(idat);
    const raw = try inflateZlib(std.testing.allocator, idat);
    defer std.testing.allocator.free(raw);
    try std.testing.expectEqual(@as(usize, 64 * (64 * 3 + 1)), raw.len);
    for (0..64) |y| {
        try std.testing.expectEqual(@as(u8, 0), raw[y * (64 * 3 + 1)]);
        const row = raw[y * (64 * 3 + 1) + 1 ..][0 .. 64 * 3];
        try std.testing.expectEqualSlices(u8, pixels[y * 64 * 3 ..][0 .. 64 * 3], row);
    }
}

/// Concatenate every `tag` chunk's payload in `png` (owned).
fn collectChunk(alloc: std.mem.Allocator, png: []const u8, tag: []const u8) RenderError![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    var off: usize = png_signature.len;
    while (off + 12 <= png.len) {
        const len = std.mem.readInt(u32, png[off..][0..4], .big);
        if (std.mem.eql(u8, png[off + 4 ..][0..4], tag)) {
            out.appendSlice(alloc, png[off + 8 ..][0..len]) catch return error.OutOfMemory;
        }
        off += 12 + len;
    }
    return out.toOwnedSlice(alloc) catch return error.OutOfMemory;
}

/// Inflate a zlib-wrapped stream via `std.compress.flate` (owned).
fn inflateZlib(alloc: std.mem.Allocator, zlib_data: []const u8) RenderError![]u8 {
    var input_r: std.Io.Reader = .fixed(zlib_data);
    var deflate_buf: [flate.max_window_len]u8 = undefined;
    var deflate = flate.Decompress.init(&input_r, .zlib, &deflate_buf);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    while (deflate.reader.peekGreedy(1)) |bytes| {
        out.appendSlice(alloc, bytes) catch return error.OutOfMemory;
        deflate.reader.toss(bytes.len);
    } else |e| switch (e) {
        error.ReadFailed => return error.OutOfMemory,
        error.EndOfStream => {},
    }
    return out.toOwnedSlice(alloc) catch return error.OutOfMemory;
}
