//! ANSI-aware text measurement and slicing — Zig port of
//! `crates/pi-natives/src/text.rs`.
//!
//! Optimized for JS string interop (UTF-16 code units end to end):
//! - Single-pass ANSI scanning (no O(n^2) rescans)
//! - ASCII fast-path (no grapheme segmentation)
//! - Non-ASCII uses a scratch codepoint buffer for grapheme segmentation
//! - Width checks early-exit
//! - `truncateToWidth` returns the original JS string handle when possible
//!
//! Unicode data lives in `unicode_tables.zig` (generated from the vendored
//! UCD 17.0.0 files, validated per-codepoint against unicode-width 0.2.2 and
//! unicode-segmentation 1.13.3 — the crates the Rust addon used).

const std = @import("std");
const napi = @import("napi.zig");
const ut = @import("unicode_tables.zig");

const c_alloc = std.heap.c_allocator;

const MIN_TAB_WIDTH: u32 = 1;
const MAX_TAB_WIDTH: u32 = 16;
pub const DEFAULT_TAB_WIDTH: usize = 3;
const ESC: u16 = 0x1b;
const OSC8_CLOSE: [6]u16 = .{ ESC, ']', '8', ';', ';', 0x07 };

fn clampTabWidthForOps(width: u32) usize {
    return @intCast(@min(@max(width, MIN_TAB_WIDTH), MAX_TAB_WIDTH));
}

fn clampU32(w: usize) u32 {
    return @intCast(@min(w, 0xFFFF_FFFF));
}

/// Saturating multiply (Rust `usize::saturating_mul`).
fn mulSaturating(a: usize, b: usize) usize {
    return std.math.mul(usize, a, b) catch std.math.maxInt(usize);
}

/// Saturating `value * mul + add` (Rust `saturating_mul` / `saturating_add`).
fn mulAddSaturating(value: usize, mul: usize, add: usize) usize {
    return std.math.add(usize, std.math.mul(usize, value, mul) catch std.math.maxInt(usize), add) catch std.math.maxInt(usize);
}

fn mulAddSaturatingU32(value: u32, mul: u32, add: u32) u32 {
    return std.math.add(u32, std.math.mul(u32, value, mul) catch std.math.maxInt(u32), add) catch std.math.maxInt(u32);
}

/// Ellipsis strategy for `truncateToWidth`.
pub const Ellipsis = enum(u32) {
    Unicode = 0,
    Ascii = 1,
    Omit = 2,
};

// ═══════════════════════════════════════════════════════════════════════════
// ANSI state tracking — zero allocation
// ═══════════════════════════════════════════════════════════════════════════

const ATTR_BOLD: u16 = 1 << 0;
const ATTR_DIM: u16 = 1 << 1;
const ATTR_ITALIC: u16 = 1 << 2;
const ATTR_UNDERLINE: u16 = 1 << 3;
const ATTR_BLINK: u16 = 1 << 4;
const ATTR_INVERSE: u16 = 1 << 6;
const ATTR_HIDDEN: u16 = 1 << 7;
const ATTR_STRIKE: u16 = 1 << 8;

const COLOR_NONE: u32 = 0;

const AnsiState = struct {
    attrs: u16 = 0,
    fg: u32 = COLOR_NONE,
    bg: u32 = COLOR_NONE,

    fn is_empty(self: *const AnsiState) bool {
        return self.attrs == 0 and self.fg == COLOR_NONE and self.bg == COLOR_NONE;
    }

    fn reset(self: *AnsiState) void {
        self.attrs = 0;
        self.fg = COLOR_NONE;
        self.bg = COLOR_NONE;
    }

    fn applySgr(self: *AnsiState, params: []const u16) void {
        if (params.len == 0) {
            self.reset();
            return;
        }

        var i: usize = 0;
        while (i < params.len) {
            const parsed = parseSgrNumU16(params, i);
            i = parsed[1];
            const code = parsed[0];

            switch (code) {
                0 => self.reset(),
                1 => self.attrs |= ATTR_BOLD,
                2 => self.attrs |= ATTR_DIM,
                3 => self.attrs |= ATTR_ITALIC,
                4 => self.attrs |= ATTR_UNDERLINE,
                5 => self.attrs |= ATTR_BLINK,
                7 => self.attrs |= ATTR_INVERSE,
                8 => self.attrs |= ATTR_HIDDEN,
                9 => self.attrs |= ATTR_STRIKE,

                21 => self.attrs &= ~ATTR_BOLD,
                22 => self.attrs &= ~(ATTR_BOLD | ATTR_DIM),
                23 => self.attrs &= ~ATTR_ITALIC,
                24 => self.attrs &= ~ATTR_UNDERLINE,
                25 => self.attrs &= ~ATTR_BLINK,
                27 => self.attrs &= ~ATTR_INVERSE,
                28 => self.attrs &= ~ATTR_HIDDEN,
                29 => self.attrs &= ~ATTR_STRIKE,

                30...37 => self.fg = code - 29,
                39 => self.fg = COLOR_NONE,
                40...47 => self.bg = code - 39,
                49 => self.bg = COLOR_NONE,
                90...97 => self.fg = code - 81,
                100...107 => self.bg = code - 91,

                38, 48 => {
                    const mode = parseSgrNumU16(params, i);
                    i = mode[1];

                    var color: u32 = 0;
                    switch (mode[0]) {
                        5 => {
                            const idx = parseSgrNumU16(params, i);
                            i = idx[1];
                            color = 0x100 | (idx[0] & 0xff);
                        },
                        2 => {
                            const r = parseSgrNumU16(params, i);
                            const g = parseSgrNumU16(params, r[1]);
                            const b = parseSgrNumU16(params, g[1]);
                            i = b[1];
                            color = 0x1000000 | ((r[0] & 0xff) << 16) | ((g[0] & 0xff) << 8) | (b[0] & 0xff);
                        },
                        else => continue,
                    }

                    if (code == 38) {
                        self.fg = color;
                    } else {
                        self.bg = color;
                    }
                },

                else => {},
            }
        }
    }

    fn writeRestore(self: *const AnsiState, out: *std.ArrayList(u16)) void {
        if (self.is_empty()) return;

        out.append(c_alloc, ESC) catch unreachable;
        out.append(c_alloc, '[') catch unreachable;
        var first = true;

        if (self.attrs & ATTR_BOLD != 0) {
            pushCode(out, &first, 1);
        }
        if (self.attrs & ATTR_DIM != 0) {
            pushCode(out, &first, 2);
        }
        if (self.attrs & ATTR_ITALIC != 0) {
            pushCode(out, &first, 3);
        }
        if (self.attrs & ATTR_UNDERLINE != 0) {
            pushCode(out, &first, 4);
        }
        if (self.attrs & ATTR_BLINK != 0) {
            pushCode(out, &first, 5);
        }
        if (self.attrs & ATTR_INVERSE != 0) {
            pushCode(out, &first, 7);
        }
        if (self.attrs & ATTR_HIDDEN != 0) {
            pushCode(out, &first, 8);
        }
        if (self.attrs & ATTR_STRIKE != 0) {
            pushCode(out, &first, 9);
        }

        writeColorU16(out, self.fg, 38, &first);
        writeColorU16(out, self.bg, 48, &first);

        out.append(c_alloc, 'm') catch unreachable;
    }
};

fn pushCode(out: *std.ArrayList(u16), first: *bool, code: u32) void {
    if (!first.*) {
        out.append(c_alloc, ';') catch unreachable;
    }
    first.* = false;
    writeU32U16(out, code);
}

const WrapState = struct {
    sgr: AnsiState = .{},
    hyperlink: ?std.ArrayList(u16) = null,

    fn applyAnsi(self: *WrapState, seq: []const u16) void {
        if (isSgrU16(seq)) {
            self.sgr.applySgr(seq[2 .. seq.len - 1]);
        } else if (osc8UriU16(seq)) |uri| {
            if (uri.len == 0) {
                if (self.hyperlink) |*h| {
                    h.deinit(c_alloc);
                    self.hyperlink = null;
                }
            } else {
                if (self.hyperlink) |*h| {
                    h.clearRetainingCapacity();
                } else {
                    self.hyperlink = std.ArrayList(u16).empty;
                }
                self.hyperlink.?.appendSlice(c_alloc, seq) catch unreachable;
            }
        }
    }

    fn writeRestore(self: *const WrapState, out: *std.ArrayList(u16)) void {
        self.sgr.writeRestore(out);
        if (self.hyperlink) |*h| {
            out.appendSlice(c_alloc, h.items) catch unreachable;
        }
    }

    fn deinit(self: *WrapState) void {
        if (self.hyperlink) |*h| {
            h.deinit(c_alloc);
            self.hyperlink = null;
        }
    }
};

fn writeColorU16(out: *std.ArrayList(u16), color: u32, base: u32, first: *bool) void {
    if (color == COLOR_NONE) return;

    if (!first.*) {
        out.append(c_alloc, ';') catch unreachable;
    }
    first.* = false;

    if (color < 0x100) {
        var code: u32 = if (color <= 8) color + 29 else color + 81;
        if (base == 48) code += 10;
        writeU32U16(out, code);
    } else if (color < 0x1000000) {
        writeU32U16(out, base);
        out.appendSlice(c_alloc, &.{ ';', '5', ';' }) catch unreachable;
        writeU32U16(out, color & 0xff);
    } else {
        writeU32U16(out, base);
        out.appendSlice(c_alloc, &.{ ';', '2', ';' }) catch unreachable;
        writeU32U16(out, (color >> 16) & 0xff);
        out.append(c_alloc, ';') catch unreachable;
        writeU32U16(out, (color >> 8) & 0xff);
        out.append(c_alloc, ';') catch unreachable;
        writeU32U16(out, color & 0xff);
    }
}

fn parseSgrNumU16(params: []const u16, start: usize) [2]u32 {
    var i = start;
    while (i < params.len and params[i] == ';') i += 1;

    var val: u32 = 0;
    while (i < params.len) {
        const b = params[i];
        if (b == ';') {
            i += 1;
            break;
        }
        if (b >= '0' and b <= '9') {
            val = mulAddSaturatingU32(val, 10, b - '0');
        }
        i += 1;
    }
    return .{ val, @intCast(i) };
}

fn writeU32U16(out: *std.ArrayList(u16), val_in: u32) void {
    var val = val_in;
    if (val == 0) {
        out.append(c_alloc, '0') catch unreachable;
        return;
    }
    const start = out.items.len;
    while (val > 0) {
        out.append(c_alloc, @as(u16, @intCast(@as(u32, '0') + (val % 10)))) catch unreachable;
        val /= 10;
    }
    std.mem.reverse(u16, out.items[start..]);
}

// ═══════════════════════════════════════════════════════════════════════════
// ANSI sequence detection — UTF-16
// ═══════════════════════════════════════════════════════════════════════════

/// Length of the ANSI escape sequence starting at `pos`, or `null`.
fn ansiSeqLenU16(data: []const u16, pos: usize) ?usize {
    if (pos >= data.len or data[pos] != ESC) return null;
    if (pos + 1 >= data.len) return null;

    const b1 = data[pos + 1];
    if (b1 == 0x5b) { // '[' CSI
        for (data[pos + 2 ..], 0..) |b, i| {
            if (b >= 0x40 and b <= 0x7e) return i + 3;
        }
        return null;
    }
    if (b1 == 0x5d) { // ']' OSC
        for (data[pos + 2 ..], 0..) |b, i| {
            if (b == 0x07) return i + 3;
            if (b == ESC and pos + 2 + i + 1 < data.len and data[pos + 2 + i + 1] == 0x5c) {
                return i + 4;
            }
        }
        return null;
    }
    if (b1 == 0x50 or b1 == 0x58 or b1 == 0x5e or b1 == 0x5f) { // 'P' DCS, 'X' SOS, '^' PM, '_' APC — string sequences terminated by ST or BEL
        for (data[pos + 2 ..], 0..) |b, i| {
            if (b == 0x07) return i + 3;
            if (b == ESC and pos + 2 + i + 1 < data.len and data[pos + 2 + i + 1] == 0x5c) {
                return i + 4;
            }
        }
        return null;
    }
    if (b1 >= 0x20 and b1 <= 0x2f) { // ESC + intermediates + final byte
        for (data[pos + 2 ..], 0..) |b, i| {
            if (b >= 0x30 and b <= 0x7e) return i + 3;
        }
        return null;
    }
    if (b1 >= 0x40 and b1 <= 0x7e) return 2;
    return null;
}

fn isSgrU16(seq: []const u16) bool {
    return seq.len >= 3 and seq[1] == '[' and seq[seq.len - 1] == 'm';
}

fn osc8UriU16(seq: []const u16) ?[]const u16 {
    if (seq.len < OSC8_CLOSE.len or seq[0] != ESC or seq[1] != ']' or seq[2] != '8' or seq[3] != ';') {
        return null;
    }

    const body_end = if (seq[seq.len - 1] == 0x07)
        seq.len - 1
    else if (seq.len >= 2 and seq[seq.len - 2] == ESC and seq[seq.len - 1] == '\\')
        seq.len - 2
    else
        return null;

    var uri_start: usize = 0;
    var found = false;
    for (seq[4..body_end], 0..) |u, i| {
        if (u == ';') {
            uri_start = i + 5;
            found = true;
            break;
        }
    }
    if (!found) return null;
    return seq[uri_start..body_end];
}

const Osc66Info = struct {
    payload: []const u16,
    scale: usize,
    width: usize,
};

fn parseAsciiUsizeU16(data: []const u16) ?usize {
    if (data.len == 0) return null;
    var value: usize = 0;
    for (data) |u| {
        if (!(u >= '0' and u <= '9')) return null;
        value = mulAddSaturating(value, 10, u - '0');
    }
    return value;
}

fn osc66MetaPayloadU16(seq: []const u16) ?struct { meta: []const u16, payload: []const u16 } {
    if (seq.len < 7 or seq[0] != ESC or seq[1] != ']' or seq[2] != '6' or seq[3] != '6' or seq[4] != ';') {
        return null;
    }

    const payload_end = if (seq[seq.len - 1] == 0x07)
        seq.len - 1
    else if (seq.len >= 8 and seq[seq.len - 2] == ESC and seq[seq.len - 1] == '\\')
        seq.len - 2
    else
        return null;

    var sep: usize = 5;
    while (sep < payload_end) {
        if (seq[sep] == ';') {
            return .{ .meta = seq[5..sep], .payload = seq[sep + 1 .. payload_end] };
        }
        sep += 1;
    }
    return null;
}

fn parseOsc66MetaU16(meta: []const u16) struct { scale: usize, explicit_width: ?usize } {
    var scale: usize = 1;
    var explicit_width: ?usize = null;
    var part_start: usize = 0;
    var i: usize = 0;

    while (i <= meta.len) {
        if (i == meta.len or meta[i] == ':') {
            const part = meta[part_start..i];
            if (std.mem.indexOfScalar(u16, part, '=')) |eq| {
                const key = part[0..eq];
                const value = part[eq + 1 ..];
                if (key.len == 1) {
                    switch (key[0]) {
                        0x73 => { // 's'
                            if (parseAsciiUsizeU16(value)) |parsed| {
                                if (parsed >= 1 and parsed <= 7) scale = parsed;
                            }
                        },
                        0x77 => { // 'w'
                            if (parseAsciiUsizeU16(value)) |parsed| {
                                explicit_width = parsed;
                            }
                        },
                        else => {},
                    }
                }
            }
            part_start = i + 1;
        }
        i += 1;
    }

    if (explicit_width != null and explicit_width.? == 0) explicit_width = null;
    return .{ .scale = scale, .explicit_width = explicit_width };
}

fn osc66InfoU16(seq: []const u16, tab_width: usize) ?Osc66Info {
    const mp = osc66MetaPayloadU16(seq) orelse return null;
    const parsed = parseOsc66MetaU16(mp.meta);
    const base_width = parsed.explicit_width orelse visibleWidthU16(mp.payload, tab_width);
    return .{ .payload = mp.payload, .scale = parsed.scale, .width = mulSaturating(parsed.scale, base_width) };
}

pub fn osc66VisibleWidthU16(seq: []const u16, tab_width: usize) ?usize {
    const info = osc66InfoU16(seq, tab_width) orelse return null;
    return info.width;
}

fn divCeilUsize(n: usize, d: usize) usize {
    if (n == 0) return 0;
    return 1 + (n - 1) / d;
}

fn osc66PayloadRange(
    visual_start: usize,
    visual_len: usize,
    scale: usize,
    strict: bool,
) struct { usize, usize } {
    const visual_end = visual_start +| visual_len;
    const payload_start = if (strict) divCeilUsize(visual_start, scale) else visual_start / scale;
    const payload_end = if (strict) visual_end / scale else divCeilUsize(visual_end, scale);
    return .{ payload_start, payload_end -| payload_start };
}

fn isAsciiGraphemeExtenderU16(u: u16) bool {
    return switch (u) {
        0x0300...0x036f, 0x1ab0...0x1aff, 0x1dc0...0x1dff, 0x200d, 0x20d0...0x20ff, 0xfe00...0xfe0f => true,
        else => false,
    };
}

// ═══════════════════════════════════════════════════════════════════════════
// Unicode width (port of unicode-width 0.2.2)
// ═══════════════════════════════════════════════════════════════════════════

const WI = struct {
    const default_: u16 = 0x0000;
    const line_feed: u16 = 0x0001;
    const emoji_modifier: u16 = 0x0002;
    const regional_indicator: u16 = 0x0003;
    const several_regional_indicator: u16 = 0x0004;
    const emoji_presentation: u16 = 0x0005;
    const zwj_emoji_presentation: u16 = 0x1006;
    const vs16_zwj_emoji_presentation: u16 = 0x9006;
    const keycap_zwj_emoji_presentation: u16 = 0x1007;
    const vs16_keycap_zwj_emoji_presentation: u16 = 0x9007;
    const regional_indicator_zwj_presentation: u16 = 0x0009;
    const even_regional_indicator_zwj_presentation: u16 = 0x000a;
    const odd_regional_indicator_zwj_presentation: u16 = 0x000b;
    const tag_end_zwj_emoji_presentation: u16 = 0x0010;
    const tag_d1_end_zwj_emoji_presentation: u16 = 0x0011;
    const tag_d2_end_zwj_emoji_presentation: u16 = 0x0012;
    const tag_d3_end_zwj_emoji_presentation: u16 = 0x0013;
    const tag_a1_end_zwj_emoji_presentation: u16 = 0x0019;
    const tag_a2_end_zwj_emoji_presentation: u16 = 0x001a;
    const tag_a3_end_zwj_emoji_presentation: u16 = 0x001b;
    const tag_a4_end_zwj_emoji_presentation: u16 = 0x001c;
    const tag_a5_end_zwj_emoji_presentation: u16 = 0x001d;
    const tag_a6_end_zwj_emoji_presentation: u16 = 0x001e;
    const kirat_rai_vowel_sign_e: u16 = 0x0020;
    const kirat_rai_vowel_sign_ai: u16 = 0x0021;
    const variation_selector_1_2_or_3: u16 = 0x0200;
    const variation_selector_15: u16 = 0x4000;
    const variation_selector_16: u16 = 0x8000;
    const joining_group_alef: u16 = 0x30ff;
    const hebrew_letter_lamed: u16 = 0x3800;
    const zwj_hebrew_letter_lamed: u16 = 0x3c00;
    const buginese_letter_ya: u16 = 0x3801;
    const zwj_buginese_letter_ya: u16 = 0x3c01;
    const buginese_vowel_sign_i_zwj_letter_ya: u16 = 0x3c02;
    const tifinagh_consonant: u16 = 0x3803;
    const zwj_tifinagh_consonant: u16 = 0x3c03;
    const tifinagh_joiner_consonant: u16 = 0x3c04;
    const lisu_tone_letter_mya_na_jeu: u16 = 0x3c05;
    const old_turkic_letter_orkhon_i: u16 = 0x3806;
    const zwj_old_turkic_letter_orkhon_i: u16 = 0x3c06;
    const khmer_coeng_eligible_letter: u16 = 0x3c07;
    const ligature_transparent_mask: u16 = 0x2000;

    fn isLigatureTransparent(v: u16) bool {
        return (v & 0x0800) == 0x0800;
    }
    fn setZwjBit(v: u16) u16 {
        return v | 0x0400;
    }
    fn isEmojiPresentation(v: u16) bool {
        return (v & WI.variation_selector_16) == WI.variation_selector_16;
    }
    fn isZwjEmojiPresentation(v: u16) bool {
        return (v & 0xb000) == 0x9000;
    }
    fn setEmojiPresentation(v: u16) u16 {
        if ((v & WI.ligature_transparent_mask) == WI.ligature_transparent_mask or
            (v & 0x9000) == 0x1000)
        {
            return v | WI.variation_selector_16 & ~WI.variation_selector_15 & ~WI.variation_selector_1_2_or_3;
        }
        return WI.variation_selector_16;
    }
    fn unsetEmojiPresentation(v: u16) u16 {
        if ((v & WI.ligature_transparent_mask) == WI.ligature_transparent_mask) {
            return v & ~WI.variation_selector_16;
        }
        return WI.default_;
    }
    fn isTextPresentation(v: u16) bool {
        return (v & WI.variation_selector_15) == WI.variation_selector_15;
    }
    fn setTextPresentation(v: u16) u16 {
        if ((v & WI.ligature_transparent_mask) == WI.ligature_transparent_mask) {
            return v | WI.variation_selector_15 & ~WI.variation_selector_16 & ~WI.variation_selector_1_2_or_3;
        }
        return WI.variation_selector_15;
    }
    fn unsetTextPresentation(v: u16) u16 {
        return v & ~WI.variation_selector_15;
    }
    fn isVs1_2_3(v: u16) bool {
        return (v & WI.variation_selector_1_2_or_3) == WI.variation_selector_1_2_or_3;
    }
    fn setVs1_2_3(v: u16) u16 {
        if ((v & WI.ligature_transparent_mask) == WI.ligature_transparent_mask) {
            return v | WI.variation_selector_1_2_or_3 & ~WI.variation_selector_15 & ~WI.variation_selector_16;
        }
        return WI.variation_selector_1_2_or_3;
    }
    fn unsetVs1_2_3(v: u16) u16 {
        return v & ~WI.variation_selector_1_2_or_3;
    }
};

fn widthInRangeTable(cp: u32, table: []const ut.WidthRange) ?u8 {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const r = table[mid];
        const rlo: u32 = r.lo;
        const rhi: u32 = r.hi;
        if (cp < rlo) {
            hi = mid;
        } else if (cp > rhi) {
            lo = mid + 1;
        } else {
            return r.v;
        }
    }
    return null;
}

fn inRangeTable(cp: u32, table: []const ut.Range) bool {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const r = table[mid];
        const rlo: u32 = r.lo;
        const rhi: u32 = r.hi;
        if (cp < rlo) {
            hi = mid;
        } else if (cp > rhi) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

/// Port of unicode-width `lookup_width`: packed width + WidthInfo.
fn lookupWidth(c: u32) struct { u8, u16 } {
    const w = widthInRangeTable(c, &ut.WIDTH) orelse 1;
    if (w < 3) return .{ w, WI.default_ };

    switch (c) {
        0xA => return .{ 1, WI.line_feed },
        0x5DC => return .{ 1, WI.hebrew_letter_lamed },
        0x622...0x882 => return .{ 1, WI.joining_group_alef },
        0x1780...0x17AF => return .{ 1, WI.khmer_coeng_eligible_letter },
        0x17D8 => return .{ 3, WI.default_ },
        0x1A10 => return .{ 1, WI.buginese_letter_ya },
        0x2D31...0x2D6F => return .{ 1, WI.tifinagh_consonant },
        0xA4FC...0xA4FD => return .{ 1, WI.lisu_tone_letter_mya_na_jeu },
        0xFE01 => return .{ 0, WI.variation_selector_1_2_or_3 },
        0xFE0E => return .{ 0, WI.variation_selector_15 },
        0xFE0F => return .{ 0, WI.variation_selector_16 },
        0x10C03 => return .{ 1, WI.old_turkic_letter_orkhon_i },
        0x16D67 => return .{ 1, WI.kirat_rai_vowel_sign_e },
        0x16D68 => return .{ 1, WI.kirat_rai_vowel_sign_ai },
        0x1F1E6...0x1F1FF => return .{ 1, WI.regional_indicator },
        0x1F3FB...0x1F3FF => return .{ 2, WI.emoji_modifier },
        else => return .{ 2, WI.emoji_presentation },
    }
}

/// Port of unicode-width `single_char_width`.
fn singleCharWidth(c: u32) ?usize {
    if (c < 0x7F) {
        return if (c >= 0x20) 1 else null;
    }
    if (c >= 0xA0) {
        return lookupWidth(c)[0];
    }
    return null;
}

fn startsEmojiPresentationSeq(c: u32) bool {
    return inRangeTable(c, &ut.EMOJI_PRESENTATION_SEQ);
}

fn startsNonIdeographicTextPresentationSeq(c: u32) bool {
    return inRangeTable(c, &ut.TEXT_PRESENTATION_SEQ);
}

fn isEmojiModifierBase(c: u32) bool {
    return inRangeTable(c, &ut.EMOJI_MODIFIER_BASE);
}

fn isLigatureTransparent(c: u32) bool {
    return switch (c) {
        0x34F, 0x17B4...0x17B5, 0x180B...0x180D, 0x180F, 0x200D, 0xFE00...0xFE0F, 0xE0100...0xE01EF => true,
        else => false,
    };
}

fn isTransparentZeroWidth(c: u32) bool {
    if (lookupWidth(c)[0] != 0) return false;
    return !inRangeTable(c, &ut.NON_TRANSPARENT_ZERO_WIDTH);
}

/// Port of unicode-width `width_in_str`: (width delta, next WidthInfo).
fn widthInStr(c: u32, next_info_in: u16) struct { i8, u16 } {
    var next_info = next_info_in;

    if (WI.isEmojiPresentation(next_info)) {
        if (startsEmojiPresentationSeq(c)) {
            const width: i8 = if (WI.isZwjEmojiPresentation(next_info)) 0 else 2;
            return .{ width, WI.emoji_presentation };
        }
        next_info = WI.unsetEmojiPresentation(next_info);
    }

    if (c <= 0xA0) {
        if (c == '\n') return .{ 1, WI.line_feed };
        if (c == '\r' and next_info == WI.line_feed) return .{ 0, WI.default_ };
        return .{ 1, WI.default_ };
    }

    if (next_info != WI.default_) {
        if (c == 0xFE0F) return .{ 0, WI.setEmojiPresentation(next_info) };
        if (c == 0xFE01) return .{ 0, WI.setVs1_2_3(next_info) };
        if (c == 0xFE0E) return .{ 0, WI.setTextPresentation(next_info) };

        if (WI.isTextPresentation(next_info)) {
            if (startsNonIdeographicTextPresentationSeq(c)) {
                return .{ 1, WI.default_ };
            }
            next_info = WI.unsetTextPresentation(next_info);
        } else if (WI.isVs1_2_3(next_info)) {
            if (c == 0x2018 or c == 0x2019 or c == 0x201C or c == 0x201D) {
                return .{ 2, WI.default_ };
            }
            next_info = WI.unsetVs1_2_3(next_info);
        }

        if (WI.isLigatureTransparent(next_info)) {
            if (c == 0x200D) {
                return .{ 0, WI.setZwjBit(next_info) };
            }
            if (isLigatureTransparent(c)) {
                return .{ 0, next_info };
            }
        }

        // Arabic Lam-Alef ligature
        if (next_info == WI.joining_group_alef) {
            if (c == 0x644 or (c >= 0x6B5 and c <= 0x6B8) or c == 0x76A or c == 0x8A6 or c == 0x8C7) {
                return .{ 0, WI.default_ };
            }
            if (isTransparentZeroWidth(c)) {
                return .{ 0, WI.joining_group_alef };
            }
        }
        // Hebrew Alef-ZWJ-Lamed ligature
        if (next_info == WI.zwj_hebrew_letter_lamed and c == 0x05D0) {
            return .{ 0, WI.default_ };
        }
        // Khmer coeng signs
        if (next_info == WI.khmer_coeng_eligible_letter and c == 0x17D2) {
            return .{ -1, WI.default_ };
        }
        // Buginese <a, -i> ZWJ ya ligature
        if (next_info == WI.zwj_buginese_letter_ya and c == 0x1A17) {
            return .{ 0, WI.buginese_vowel_sign_i_zwj_letter_ya };
        }
        if (next_info == WI.buginese_vowel_sign_i_zwj_letter_ya and c == 0x1A15) {
            return .{ 0, WI.default_ };
        }
        // Tifinagh bi-consonants
        if ((next_info == WI.tifinagh_consonant or next_info == WI.zwj_tifinagh_consonant) and c == 0x2D7F) {
            return .{ 1, WI.tifinagh_joiner_consonant };
        }
        if (next_info == WI.zwj_tifinagh_consonant and ((c >= 0x2D31 and c <= 0x2D65) or c == 0x2D6F)) {
            return .{ 0, WI.default_ };
        }
        if (next_info == WI.tifinagh_joiner_consonant and ((c >= 0x2D31 and c <= 0x2D65) or c == 0x2D6F)) {
            return .{ -1, WI.default_ };
        }
        // Lisu tone letter combinations
        if (next_info == WI.lisu_tone_letter_mya_na_jeu and c >= 0xA4F8 and c <= 0xA4FB) {
            return .{ 0, WI.default_ };
        }
        // Old Turkic ligature
        if (next_info == WI.zwj_old_turkic_letter_orkhon_i and c == 0x10C32) {
            return .{ 0, WI.default_ };
        }
        // Emoji modifier
        if (next_info == WI.emoji_modifier and isEmojiModifierBase(c)) {
            return .{ 0, WI.emoji_presentation };
        }
        // Regional indicator
        if ((next_info == WI.regional_indicator or next_info == WI.several_regional_indicator) and
            c >= 0x1F1E6 and c <= 0x1F1FF)
        {
            return .{ 1, WI.several_regional_indicator };
        }
        // ZWJ emoji
        if ((next_info == WI.emoji_presentation or next_info == WI.several_regional_indicator or
            next_info == WI.even_regional_indicator_zwj_presentation or
            next_info == WI.odd_regional_indicator_zwj_presentation or next_info == WI.emoji_modifier) and
            c == 0x200D)
        {
            return .{ 0, WI.zwj_emoji_presentation };
        }
        if (next_info == WI.zwj_emoji_presentation and c == 0x20E3) {
            return .{ 0, WI.keycap_zwj_emoji_presentation };
        }
        if (next_info == WI.vs16_zwj_emoji_presentation and startsEmojiPresentationSeq(c)) {
            return .{ 0, WI.emoji_presentation };
        }
        if (next_info == WI.vs16_keycap_zwj_emoji_presentation and
            ((c >= '0' and c <= '9') or c == '#' or c == '*'))
        {
            return .{ 0, WI.emoji_presentation };
        }
        if (next_info == WI.zwj_emoji_presentation and c >= 0x1F1E6 and c <= 0x1F1FF) {
            return .{ 1, WI.regional_indicator_zwj_presentation };
        }
        if ((next_info == WI.regional_indicator_zwj_presentation or
            next_info == WI.odd_regional_indicator_zwj_presentation) and
            c >= 0x1F1E6 and c <= 0x1F1FF)
        {
            return .{ -1, WI.even_regional_indicator_zwj_presentation };
        }
        if (next_info == WI.even_regional_indicator_zwj_presentation and c >= 0x1F1E6 and c <= 0x1F1FF) {
            return .{ 3, WI.odd_regional_indicator_zwj_presentation };
        }
        if (next_info == WI.zwj_emoji_presentation and c >= 0x1F3FB and c <= 0x1F3FF) {
            return .{ 0, WI.emoji_modifier };
        }
        if (next_info == WI.zwj_emoji_presentation and c == 0xE007F) {
            return .{ 0, WI.tag_end_zwj_emoji_presentation };
        }
        if (next_info == WI.tag_end_zwj_emoji_presentation and c >= 0xE0061 and c <= 0xE007A) {
            return .{ 0, WI.tag_a1_end_zwj_emoji_presentation };
        }
        if (next_info == WI.tag_a1_end_zwj_emoji_presentation and c >= 0xE0061 and c <= 0xE007A) {
            return .{ 0, WI.tag_a2_end_zwj_emoji_presentation };
        }
        if (next_info == WI.tag_a2_end_zwj_emoji_presentation and c >= 0xE0061 and c <= 0xE007A) {
            return .{ 0, WI.tag_a3_end_zwj_emoji_presentation };
        }
        if (next_info == WI.tag_a3_end_zwj_emoji_presentation and c >= 0xE0061 and c <= 0xE007A) {
            return .{ 0, WI.tag_a4_end_zwj_emoji_presentation };
        }
        if (next_info == WI.tag_a4_end_zwj_emoji_presentation and c >= 0xE0061 and c <= 0xE007A) {
            return .{ 0, WI.tag_a5_end_zwj_emoji_presentation };
        }
        if (next_info == WI.tag_a5_end_zwj_emoji_presentation and c >= 0xE0061 and c <= 0xE007A) {
            return .{ 0, WI.tag_a6_end_zwj_emoji_presentation };
        }
        if ((next_info == WI.tag_end_zwj_emoji_presentation or
            next_info == WI.tag_a1_end_zwj_emoji_presentation or
            next_info == WI.tag_a2_end_zwj_emoji_presentation or
            next_info == WI.tag_a3_end_zwj_emoji_presentation or
            next_info == WI.tag_a4_end_zwj_emoji_presentation) and
            c >= 0xE0030 and c <= 0xE0039)
        {
            return .{ 0, WI.tag_d1_end_zwj_emoji_presentation };
        }
        if (next_info == WI.tag_d1_end_zwj_emoji_presentation and c >= 0xE0030 and c <= 0xE0039) {
            return .{ 0, WI.tag_d2_end_zwj_emoji_presentation };
        }
        if (next_info == WI.tag_d2_end_zwj_emoji_presentation and c >= 0xE0030 and c <= 0xE0039) {
            return .{ 0, WI.tag_d3_end_zwj_emoji_presentation };
        }
        if ((next_info == WI.tag_a3_end_zwj_emoji_presentation or
            next_info == WI.tag_a4_end_zwj_emoji_presentation or
            next_info == WI.tag_a5_end_zwj_emoji_presentation or
            next_info == WI.tag_a6_end_zwj_emoji_presentation or
            next_info == WI.tag_d3_end_zwj_emoji_presentation) and c == 0x1F3F4)
        {
            return .{ 0, WI.emoji_presentation };
        }
        if (next_info == WI.zwj_emoji_presentation and lookupWidth(c)[1] == WI.emoji_presentation) {
            return .{ 0, WI.emoji_presentation };
        }
        if (next_info == WI.kirat_rai_vowel_sign_e and c == 0x16D63) {
            return .{ 0, WI.default_ };
        }
        if (next_info == WI.kirat_rai_vowel_sign_e and c == 0x16D67) {
            return .{ 0, WI.kirat_rai_vowel_sign_ai };
        }
        if (next_info == WI.kirat_rai_vowel_sign_e and c == 0x16D68) {
            return .{ 1, WI.kirat_rai_vowel_sign_e };
        }
        if (next_info == WI.kirat_rai_vowel_sign_e and c == 0x16D69) {
            return .{ 0, WI.default_ };
        }
        if (next_info == WI.kirat_rai_vowel_sign_ai and c == 0x16D63) {
            return .{ 0, WI.default_ };
        }
    }

    const r = lookupWidth(c);
    return .{ @intCast(r[0]), r[1] };
}

/// Port of unicode-width `str_width`: width of a codepoint sequence.
fn strWidth(chars: []const u32) usize {
    var sum: i64 = 0;
    var next_info: u16 = WI.default_;
    var i = chars.len;
    while (i > 0) {
        i -= 1;
        const r = widthInStr(chars[i], next_info);
        sum += r[0];
        next_info = r[1];
    }
    return @intCast(@max(sum, 0));
}

// ═══════════════════════════════════════════════════════════════════════════
// Hangul Compatibility Jamo override
// ═══════════════════════════════════════════════════════════════════════════

const HANGUL_COMPAT_JAMO_NARROW_WIDTH: usize = 1;

/// Runtime override for Hangul Compatibility Jamo (U+3131..=U+318E) cell width.
///   0 = unset -> platform default (macOS: narrow 1 cell; otherwise UAX#11)
///   1 = force narrow (1 cell)
///   2 = force wide (2 cells)
///   3 = force Unicode width (no correction)
var hangul_compat_jamo_width_override: std.atomic.Value(u8) = std.atomic.Value(u8).init(0);

fn isHangulCompatJamo(c: u32) bool {
    return c >= 0x3131 and c <= 0x318e;
}

fn hangulCompatJamoTargetWidth() ?usize {
    return switch (hangul_compat_jamo_width_override.load(.monotonic)) {
        1 => 1,
        2 => 2,
        3 => null,
        else => if (builtin_os_is_macos) HANGUL_COMPAT_JAMO_NARROW_WIDTH else null,
    };
}

const builtin_os_is_macos = @import("builtin").os.tag == .macos;

fn applyHangulCompatJamoDelta(width: usize, c: u32) usize {
    if (!isHangulCompatJamo(c)) return width;
    const target = hangulCompatJamoTargetWidth() orelse return width;
    const unicode_width = singleCharWidth(c) orelse 0;
    // The zero-width filler (U+3164 HANGUL FILLER) is an invisible placeholder;
    // only the narrow correction (target 1) applies to it.
    if (unicode_width == 0 and target > 1) return width;
    if (unicode_width > target) {
        return width - (unicode_width - target);
    }
    return width + (target - unicode_width);
}

fn charWidthCorrected(c: u32) ?usize {
    if (isHangulCompatJamo(c)) {
        if (hangulCompatJamoTargetWidth()) |target| {
            const unicode_width = singleCharWidth(c) orelse 0;
            if (unicode_width == 0 and target > 1) {
                return unicode_width;
            }
            return target;
        }
    }
    return singleCharWidth(c);
}

fn graphemeWidthStr(g: []const u32, tab_width: usize) usize {
    if (g.len == 1 and g[0] == '\t') {
        return tab_width;
    }
    if (g.len == 1) {
        return charWidthCorrected(g[0]) orelse 0;
    }
    // Multi-char grapheme: UnicodeWidthStr is the source of truth for
    // sequence-level width rules (VS16 emoji presentation, keycaps, ZWJ emoji,
    // CRLF, script ligatures). A per-char sum is not equivalent. Apply only the
    // same local Compatibility Jamo delta that charWidthCorrected applies to
    // standalone code points.
    var width = strWidth(g);
    for (g) |c| {
        width = applyHangulCompatJamoDelta(width, c);
    }
    return width;
}

// ═══════════════════════════════════════════════════════════════════════════
// Grapheme segmentation (port of unicode-segmentation 1.13.3, extended mode)
// ═══════════════════════════════════════════════════════════════════════════

const G = struct {
    const any: u8 = 0;
    const cr: u8 = 1;
    const control: u8 = 2;
    const extend: u8 = 3;
    const extended_pictographic: u8 = 4;
    const incb_consonant: u8 = 5;
    const l: u8 = 6;
    const lf: u8 = 7;
    const lv: u8 = 8;
    const lvt: u8 = 9;
    const prepend: u8 = 10;
    const regional_indicator: u8 = 11;
    const spacing_mark: u8 = 12;
    const t: u8 = 13;
    const v: u8 = 14;
    const zwj: u8 = 15;
};

fn graphemeClass(cp: u32) u8 {
    if (cp <= 0x7E) {
        if (cp >= 0x20) return G.any;
        if (cp == 0xA) return G.lf;
        if (cp == 0xD) return G.cr;
        return G.control;
    }
    var lo: usize = 0;
    var hi: usize = ut.GRAPHEME.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const r = ut.GRAPHEME[mid];
        const rlo: u32 = r.lo;
        const rhi: u32 = r.hi;
        if (cp < rlo) {
            hi = mid;
        } else if (cp > rhi) {
            lo = mid + 1;
        } else {
            return r.v;
        }
    }
    return G.any;
}

fn isIncbLinker(cp: u32) bool {
    return inRangeTable(cp, &ut.INCB_LINKER);
}

fn isIncbExtend(cp: u32) bool {
    return inRangeTable(cp, &ut.INCB_EXTEND);
}

/// Whether there is a grapheme cluster boundary between `cps[i-1]` and `cps[i]`.
fn graphemeBreak(cps: []const u32, i: usize) bool {
    const prev = cps[i - 1];
    const cur = cps[i];
    const pc = graphemeClass(prev);
    const cc = graphemeClass(cur);

    // GB3
    if (pc == G.cr and cc == G.lf) return false;
    // GB4
    if (pc == G.control or pc == G.cr or pc == G.lf) return true;
    // GB5
    if (cc == G.control or cc == G.cr or cc == G.lf) return true;
    // GB6
    if (pc == G.l and (cc == G.l or cc == G.v or cc == G.lv or cc == G.lvt)) return false;
    // GB7
    if ((pc == G.lv or pc == G.v) and (cc == G.v or cc == G.t)) return false;
    // GB8
    if ((pc == G.lvt or pc == G.t) and cc == G.t) return false;
    // GB9
    if (cc == G.extend or cc == G.zwj) return false;
    // GB9a
    if (cc == G.spacing_mark) return false;
    // GB9b
    if (pc == G.prepend) return false;
    // GB9c: no break iff preceded by InCB_Consonant (InCB_Linker | InCB_Extend)*
    if (cc == G.incb_consonant) {
        var j: isize = @intCast(i - 1);
        var linker_count: usize = 0;
        while (j >= 0) : (j -= 1) {
            const c = cps[@intCast(j)];
            if (isIncbLinker(c)) {
                linker_count += 1;
                continue;
            }
            if (isIncbExtend(c)) continue;
            return !(linker_count > 0 and graphemeClass(c) == G.incb_consonant);
        }
        return true;
    }
    // GB11: \p{Extended_Pictographic} Extend* ZWJ x \p{Extended_Pictographic}
    if (pc == G.zwj and cc == G.extended_pictographic) {
        var j: isize = @intCast(i - 2);
        while (j >= 0) : (j -= 1) {
            const cls = graphemeClass(cps[@intCast(j)]);
            if (cls == G.extend) continue;
            if (cls == G.extended_pictographic) return false;
            return true;
        }
        return true;
    }
    // GB12/13: regional indicator pairs
    if (pc == G.regional_indicator and cc == G.regional_indicator) {
        var count: usize = 0;
        var j: isize = @intCast(i - 1);
        while (j >= 0) : (j -= 1) {
            if (graphemeClass(cps[@intCast(j)]) != G.regional_indicator) break;
            count += 1;
        }
        return count % 2 == 0;
    }
    return true;
}

fn utf16LenOfCp(c: u32) usize {
    return if (c > 0xFFFF) 2 else 1;
}

/// Decode UTF-16 code units to codepoints, replacing unpaired surrogates with
/// U+FFFD (exactly Rust's `char::decode_utf16` behavior).
fn decodeUtf16(segment: []const u16, out: *std.ArrayList(u32)) void {
    var i: usize = 0;
    while (i < segment.len) {
        const u = segment[i];
        if (u >= 0xD800 and u <= 0xDBFF and i + 1 < segment.len and
            segment[i + 1] >= 0xDC00 and segment[i + 1] <= 0xDFFF)
        {
            out.append(c_alloc, 0x10000 + (@as(u32, u) - 0xD800) * 0x400 + (segment[i + 1] - 0xDC00)) catch unreachable;
            i += 2;
        } else {
            out.append(c_alloc, if (u >= 0xD800 and u <= 0xDFFF) 0xFFFD else u) catch unreachable;
            i += 1;
        }
    }
}

/// Iterate graphemes in a non-ASCII UTF-16 segment. `visitor.visit(slice,
/// width)` returns `true` to continue, `false` to stop early.
fn forEachGraphemeU16Slow(segment: []const u16, tab_width: usize, visitor: anytype) bool {
    if (segment.len == 0) return true;

    var cps = std.ArrayList(u32).empty;
    defer cps.deinit(c_alloc);
    decodeUtf16(segment, &cps);

    var i: usize = 0;
    var u16_pos: usize = 0;
    while (i < cps.items.len) {
        var j = i + 1;
        while (j < cps.items.len and !graphemeBreak(cps.items, j)) j += 1;

        const g = cps.items[i..j];
        const w = graphemeWidthStr(g, tab_width);

        var u16_len: usize = 0;
        for (g) |c| u16_len += utf16LenOfCp(c);
        const slice = segment[u16_pos .. u16_pos + u16_len];
        u16_pos += u16_len;

        if (!visitor.visit(slice, w)) return false;
        i = j;
    }
    return true;
}

// ═══════════════════════════════════════════════════════════════════════════
// Width measurement
// ═══════════════════════════════════════════════════════════════════════════

fn asciiCellWidthU16(u: u16, tab_width: usize) usize {
    const b: u8 = @intCast(u & 0x7f);
    return switch (b) {
        '\t' => tab_width,
        0x20...0x7e => 1,
        else => 0,
    };
}

/// Visible width, with early-exit if width exceeds `limit`.
pub fn visibleWidthU16UpTo(data: []const u16, limit: usize, tab_width: usize) struct { usize, bool } {
    var width: usize = 0;
    var i: usize = 0;
    const len = data.len;

    while (i < len) {
        if (data[i] == ESC) {
            if (ansiSeqLenU16(data, i)) |seq_len| {
                const seq = data[i .. i + seq_len];
                if (osc66VisibleWidthU16(seq, tab_width)) |seq_width| {
                    width = width +| seq_width;
                    if (width > limit) return .{ width, true };
                }
                i += seq_len;
                continue;
            }
            i += 1;
            continue;
        }

        const start = i;
        var is_ascii = true;
        while (i < len and data[i] != ESC) {
            if (data[i] > 0x7f) is_ascii = false;
            i += 1;
        }
        const seg = data[start..i];

        if (is_ascii) {
            for (seg) |u| {
                width += asciiCellWidthU16(u, tab_width);
                if (width > limit) return .{ width, true };
            }
        } else {
            const SumVisitor = struct {
                width: usize,
                limit: usize,
                fn visit(self: *@This(), _: []const u16, w: usize) bool {
                    self.width += w;
                    return self.width <= self.limit;
                }
            };
            var v = SumVisitor{ .width = width, .limit = limit };
            const ok = forEachGraphemeU16Slow(seg, tab_width, &v);
            width = v.width;
            if (!ok) return .{ width, true };
        }
    }

    return .{ width, width > limit };
}

pub fn visibleWidthU16(data: []const u16, tab_width: usize) usize {
    return visibleWidthU16UpTo(data, std.math.maxInt(usize), tab_width)[0];
}

const BeforeFirstWrite = *const fn (user: *anyopaque) void;

/// Append the visible range [start_col, start_col+length) of `data` to `out`,
/// skipping ANSI escapes. Returns (written width, wrote anything).
pub fn appendVisibleRangePlainU16(
    out: *std.ArrayList(u16),
    data: []const u16,
    start_col: usize,
    length: usize,
    strict: bool,
    tab_width: usize,
    before_first_write: ?BeforeFirstWrite,
    bfw_user: ?*anyopaque,
) struct { usize, bool } {
    if (length == 0) return .{ 0, false };

    const end_col = start_col +| length;
    var out_w: usize = 0;
    var wrote = false;
    var current_col: usize = 0;
    var i: usize = 0;

    while (i < data.len and current_col < end_col) {
        const start = i;
        var is_ascii = data[i] <= 0x7f;
        i += 1;
        if (is_ascii) {
            while (i < data.len and data[i] <= 0x7f) i += 1;
            if (i < data.len and isAsciiGraphemeExtenderU16(data[i])) {
                const safe_end = i -% 1;
                if (safe_end > start) {
                    i = safe_end;
                } else {
                    is_ascii = false;
                    i += 1;
                }
            }
        }
        if (!is_ascii) {
            while (i < data.len and data[i] > 0x7f) i += 1;
        }
        const seg = data[start..i];

        if (is_ascii) {
            for (seg) |u| {
                if (current_col >= end_col) break;
                const gw = asciiCellWidthU16(u, tab_width);
                const in_range = current_col >= start_col;
                const fits = !strict or current_col + gw <= end_col;
                if (in_range and fits) {
                    if (!wrote) {
                        if (before_first_write) |bfw| bfw(bfw_user.?);
                        wrote = true;
                    }
                    out.append(c_alloc, u) catch unreachable;
                    out_w += gw;
                }
                current_col += gw;
            }
        } else {
            const RangeVisitor = struct {
                out: *std.ArrayList(u16),
                data: []const u16,
                start_col: usize,
                end_col: usize,
                strict: bool,
                current_col: *usize,
                out_w: *usize,
                wrote: *bool,
                before_first_write: ?BeforeFirstWrite,
                bfw_user: ?*anyopaque,

                fn visit(self: *@This(), gu16: []const u16, gw: usize) bool {
                    if (self.current_col.* >= self.end_col) return false;
                    const in_range = self.current_col.* >= self.start_col;
                    const fits = !self.strict or self.current_col.* + gw <= self.end_col;
                    if (in_range and fits) {
                        if (!self.wrote.*) {
                            if (self.before_first_write) |bfw| bfw(self.bfw_user.?);
                            self.wrote.* = true;
                        }
                        self.out.appendSlice(c_alloc, gu16) catch unreachable;
                        self.out_w.* += gw;
                    }
                    self.current_col.* += gw;
                    return self.current_col.* < self.end_col;
                }
            };
            var v = RangeVisitor{
                .out = out,
                .data = data,
                .start_col = start_col,
                .end_col = end_col,
                .strict = strict,
                .current_col = &current_col,
                .out_w = &out_w,
                .wrote = &wrote,
                .before_first_write = before_first_write,
                .bfw_user = bfw_user,
            };
            _ = forEachGraphemeU16Slow(seg, tab_width, &v);
        }
    }

    return .{ out_w, wrote };
}

const PendingAnsi = struct {
    ranges: std.ArrayList(struct { usize, usize }),
    source: []const u16,

    fn init(source: []const u16) PendingAnsi {
        return .{ .ranges = std.ArrayList(struct { usize, usize }).empty, .source = source };
    }

    fn deinit(self: *PendingAnsi) void {
        self.ranges.deinit(c_alloc);
    }

    fn push(self: *PendingAnsi, pos: usize, len: usize) void {
        self.ranges.append(c_alloc, .{ pos, len }) catch unreachable;
    }

    fn flush(self: *PendingAnsi, out: *std.ArrayList(u16)) void {
        for (self.ranges.items) |r| {
            out.appendSlice(c_alloc, self.source[r[0] .. r[0] + r[1]]) catch unreachable;
        }
        self.ranges.clearRetainingCapacity();
    }
};

fn flushPendingAnsiOut(out: *std.ArrayList(u16), source: []const u16, pending: *std.ArrayList(struct { usize, usize })) void {
    for (pending.items) |r| {
        out.appendSlice(c_alloc, source[r[0] .. r[0] + r[1]]) catch unreachable;
    }
    pending.clearRetainingCapacity();
}

/// Context for the `before_first_write` callback in sliceWithWidthImpl.
const FlushCtx = struct {
    out: *std.ArrayList(u16),
    source: []const u16,
    pending: *std.ArrayList(struct { usize, usize }),
};

fn flushPendingCtx(user: *anyopaque) void {
    const ctx: *FlushCtx = @ptrCast(@alignCast(user));
    flushPendingAnsiOut(ctx.out, ctx.source, ctx.pending);
}

/// Context for the `before_first_write` callback in extractSegmentsImpl.
const RestoreCtx = struct {
    state: *AnsiState,
    after_started: *bool,
    after: *std.ArrayList(u16),
};

fn writeRestoreCtx(user: *anyopaque) void {
    const ctx: *RestoreCtx = @ptrCast(@alignCast(user));
    if (!ctx.after_started.*) {
        ctx.state.writeRestore(ctx.after);
        ctx.after_started.* = true;
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// wrapTextWithAnsi
// ═══════════════════════════════════════════════════════════════════════════

fn writeActiveCodes(state: *const WrapState, out: *std.ArrayList(u16)) void {
    state.writeRestore(out);
}

fn writeHyperlinkClose(state: *const WrapState, out: *std.ArrayList(u16)) void {
    if (state.hyperlink != null) {
        out.appendSlice(c_alloc, &OSC8_CLOSE) catch unreachable;
    }
}

fn writeLineEndReset(state: *const WrapState, out: *std.ArrayList(u16)) void {
    const has_underline = state.sgr.attrs & ATTR_UNDERLINE != 0;
    const has_strike = state.sgr.attrs & ATTR_STRIKE != 0;
    if (has_underline or has_strike) {
        out.appendSlice(c_alloc, &.{ ESC, '[' }) catch unreachable;
        if (has_underline) {
            out.appendSlice(c_alloc, &.{ '2', '4' }) catch unreachable;
            if (has_strike) {
                out.append(c_alloc, ';') catch unreachable;
            }
        }
        if (has_strike) {
            out.appendSlice(c_alloc, &.{ '2', '9' }) catch unreachable;
        }
        out.append(c_alloc, 'm') catch unreachable;
    }
    writeHyperlinkClose(state, out);
}

fn updateStateFromText(data: []const u16, state: *WrapState) void {
    var i: usize = 0;
    while (i < data.len) {
        if (data[i] == ESC) {
            if (ansiSeqLenU16(data, i)) |seq_len| {
                state.applyAnsi(data[i .. i + seq_len]);
                i += seq_len;
                continue;
            }
        }
        i += 1;
    }
}

fn tokenIsWhitespace(token: []const u16) bool {
    var i: usize = 0;
    while (i < token.len) {
        if (token[i] == ESC) {
            if (ansiSeqLenU16(token, i)) |seq_len| {
                const seq = token[i .. i + seq_len];
                if (osc66MetaPayloadU16(seq)) |mp| {
                    for (mp.payload) |u| {
                        if (u != ' ') return false;
                    }
                }
                i += seq_len;
                continue;
            }
        }
        if (token[i] != ' ') return false;
        i += 1;
    }
    return true;
}

fn trimEndSpacesInPlace(line: *std.ArrayList(u16)) void {
    while (line.items.len > 0 and line.items[line.items.len - 1] == ' ') {
        _ = line.pop();
    }
}

fn splitIntoTokensWithAnsi(line: []const u16) std.ArrayList(std.ArrayList(u16)) {
    var tokens = std.ArrayList(std.ArrayList(u16)).empty;
    var current = std.ArrayList(u16).empty;
    var pending_ansi = std.ArrayList(u16).empty;
    var in_whitespace = false;
    var i: usize = 0;

    while (i < line.len) {
        if (line[i] == ESC) {
            if (ansiSeqLenU16(line, i)) |seq_len| {
                pending_ansi.appendSlice(c_alloc, line[i .. i + seq_len]) catch unreachable;
                i += seq_len;
                continue;
            }
        }

        const ch = line[i];
        const char_is_space = ch == ' ';
        if (char_is_space != in_whitespace and current.items.len > 0) {
            tokens.append(c_alloc, current) catch unreachable;
            current = std.ArrayList(u16).empty;
        }

        if (pending_ansi.items.len > 0) {
            current.appendSlice(c_alloc, pending_ansi.items) catch unreachable;
            pending_ansi.clearRetainingCapacity();
        }

        in_whitespace = char_is_space;
        current.append(c_alloc, ch) catch unreachable;
        i += 1;
    }

    if (pending_ansi.items.len > 0) {
        current.appendSlice(c_alloc, pending_ansi.items) catch unreachable;
    }

    if (current.items.len > 0) {
        tokens.append(c_alloc, current) catch unreachable;
    } else {
        current.deinit(c_alloc);
    }
    pending_ansi.deinit(c_alloc);

    return tokens;
}

fn deinitTokenList(tokens: *std.ArrayList(std.ArrayList(u16))) void {
    for (tokens.items) |*t| t.deinit(c_alloc);
    tokens.deinit(c_alloc);
}

fn breakLongWord(
    word: []const u16,
    width: usize,
    tab_width: usize,
    state: *WrapState,
) std.ArrayList(std.ArrayList(u16)) {
    var lines = std.ArrayList(std.ArrayList(u16)).empty;
    var current_line = std.ArrayList(u16).empty;
    writeActiveCodes(state, &current_line);
    var current_width: usize = 0;
    var i: usize = 0;

    while (i < word.len) {
        if (word[i] == ESC) {
            if (ansiSeqLenU16(word, i)) |seq_len| {
                const seq = word[i .. i + seq_len];
                if (osc66VisibleWidthU16(seq, tab_width)) |seq_width| {
                    if (current_width +| seq_width > width) {
                        writeLineEndReset(state, &current_line);
                        lines.append(c_alloc, current_line) catch unreachable;
                        current_line = std.ArrayList(u16).empty;
                        writeActiveCodes(state, &current_line);
                        current_width = 0;
                    }
                    current_line.appendSlice(c_alloc, seq) catch unreachable;
                    current_width = current_width +| seq_width;
                    i += seq_len;
                    continue;
                }
                current_line.appendSlice(c_alloc, seq) catch unreachable;
                state.applyAnsi(seq);
                i += seq_len;
                continue;
            }
            // An ESC that ansiSeqLenU16 could not classify (truncated or unknown
            // sequence). Emit it as a zero-width byte and advance.
            current_line.append(c_alloc, word[i]) catch unreachable;
            i += 1;
            continue;
        }

        const start = i;
        var is_ascii = true;
        while (i < word.len and word[i] != ESC) {
            if (word[i] > 0x7f) is_ascii = false;
            i += 1;
        }
        const seg = word[start..i];

        if (is_ascii) {
            for (seg) |u| {
                const gw = asciiCellWidthU16(u, tab_width);
                if (current_width + gw > width) {
                    writeLineEndReset(state, &current_line);
                    lines.append(c_alloc, current_line) catch unreachable;
                    current_line = std.ArrayList(u16).empty;
                    writeActiveCodes(state, &current_line);
                    current_width = 0;
                }
                current_line.append(c_alloc, u) catch unreachable;
                current_width += gw;
            }
        } else {
            const WrapVisitor = struct {
                current_line: *std.ArrayList(u16),
                current_width: *usize,
                width: usize,
                lines: *std.ArrayList(std.ArrayList(u16)),
                state: *WrapState,

                fn visit(self: *@This(), gu16: []const u16, gw: usize) bool {
                    if (self.current_width.* + gw > self.width) {
                        writeLineEndReset(self.state, self.current_line);
                        self.lines.append(c_alloc, self.current_line.*) catch unreachable;
                        self.current_line.* = std.ArrayList(u16).empty;
                        writeActiveCodes(self.state, self.current_line);
                        self.current_width.* = 0;
                    }
                    self.current_line.appendSlice(c_alloc, gu16) catch unreachable;
                    self.current_width.* += gw;
                    return true;
                }
            };
            var v = WrapVisitor{
                .current_line = &current_line,
                .current_width = &current_width,
                .width = width,
                .lines = &lines,
                .state = state,
            };
            _ = forEachGraphemeU16Slow(seg, tab_width, &v);
        }
    }

    if (current_line.items.len > 0) {
        lines.append(c_alloc, current_line) catch unreachable;
    } else {
        current_line.deinit(c_alloc);
    }

    return lines;
}

fn wrapSingleLine(line: []const u16, width: usize, tab_width: usize) std.ArrayList(std.ArrayList(u16)) {
    var wrapped = std.ArrayList(std.ArrayList(u16)).empty;

    if (line.len == 0) {
        wrapped.append(c_alloc, std.ArrayList(u16).empty) catch unreachable;
        return wrapped;
    }

    if (visibleWidthU16(line, tab_width) <= width) {
        var only = std.ArrayList(u16).empty;
        only.appendSlice(c_alloc, line) catch unreachable;
        var state = WrapState{};
        updateStateFromText(line, &state);
        writeHyperlinkClose(&state, &only);
        state.deinit();
        wrapped.append(c_alloc, only) catch unreachable;
        return wrapped;
    }

    var tokens = splitIntoTokensWithAnsi(line);
    defer deinitTokenList(&tokens);

    var current_line = std.ArrayList(u16).empty;
    var current_width: usize = 0;
    var state = WrapState{};

    for (tokens.items) |*token_ptr| {
        const token = token_ptr.items;
        const token_width = visibleWidthU16(token, tab_width);
        const is_whitespace = tokenIsWhitespace(token);

        if (token_width > width and !is_whitespace) {
            if (current_line.items.len > 0) {
                writeLineEndReset(&state, &current_line);
                wrapped.append(c_alloc, current_line) catch unreachable;
                current_line = std.ArrayList(u16).empty;
                current_width = 0;
            }

            var broken = breakLongWord(token, width, tab_width, &state);
            if (broken.items.len > 0) {
                const last = broken.pop().?;
                for (broken.items) |*l| wrapped.append(c_alloc, l.*) catch unreachable;
                broken.deinit(c_alloc);
                current_line = last;
                current_width = visibleWidthU16(current_line.items, tab_width);
            } else {
                broken.deinit(c_alloc);
            }
            updateStateFromText(token, &state);
            continue;
        }

        const total_needed = current_width + token_width;
        if (total_needed > width and current_width > 0) {
            var line_to_wrap = current_line;
            trimEndSpacesInPlace(&line_to_wrap);
            writeLineEndReset(&state, &line_to_wrap);
            wrapped.append(c_alloc, line_to_wrap) catch unreachable;

            current_line = std.ArrayList(u16).empty;
            writeActiveCodes(&state, &current_line);
            if (is_whitespace) {
                current_width = 0;
            } else {
                current_line.appendSlice(c_alloc, token) catch unreachable;
                current_width = token_width;
            }
        } else {
            current_line.appendSlice(c_alloc, token) catch unreachable;
            current_width += token_width;
        }

        updateStateFromText(token, &state);
    }

    if (current_line.items.len > 0) {
        writeHyperlinkClose(&state, &current_line);
        wrapped.append(c_alloc, current_line) catch unreachable;
    } else {
        current_line.deinit(c_alloc);
    }

    for (wrapped.items) |*wline| {
        trimEndSpacesInPlace(wline);
    }

    if (wrapped.items.len == 0) {
        wrapped.append(c_alloc, std.ArrayList(u16).empty) catch unreachable;
    }

    return wrapped;
}

fn wrapTextWithAnsiImpl(text: []const u16, width: usize, tab_width: usize) std.ArrayList(std.ArrayList(u16)) {
    var result = std.ArrayList(std.ArrayList(u16)).empty;

    if (text.len == 0) {
        result.append(c_alloc, std.ArrayList(u16).empty) catch unreachable;
        return result;
    }

    var state = WrapState{};
    var line_start: usize = 0;

    var i: usize = 0;
    while (i <= text.len) {
        if (i == text.len or text[i] == '\n') {
            const line = text[line_start..i];
            var line_with_prefix = std.ArrayList(u16).empty;
            if (result.items.len > 0) {
                writeActiveCodes(&state, &line_with_prefix);
            }
            line_with_prefix.appendSlice(c_alloc, line) catch unreachable;

            var wrapped = wrapSingleLine(line_with_prefix.items, width, tab_width);
            line_with_prefix.deinit(c_alloc);
            for (wrapped.items) |*wl| result.append(c_alloc, wl.*) catch unreachable;
            wrapped.deinit(c_alloc);

            updateStateFromText(line, &state);
            line_start = i + 1;
        }
        i += 1;
    }
    state.deinit();

    if (result.items.len == 0) {
        result.append(c_alloc, std.ArrayList(u16).empty) catch unreachable;
    }

    return result;
}

fn deinitLineList(lines: *std.ArrayList(std.ArrayList(u16))) void {
    for (lines.items) |*l| l.deinit(c_alloc);
    lines.deinit(c_alloc);
}

// ═══════════════════════════════════════════════════════════════════════════
// truncateToWidth
// ═══════════════════════════════════════════════════════════════════════════

fn truncateToWidthImpl(
    text: []const u16,
    max_width: usize,
    ellipsis_kind: Ellipsis,
    pad: bool,
    tab_width: usize,
    out: *std.ArrayList(u16),
) void {
    const ELLIPSIS_UNICODE = [_]u16{0x2026};
    const ELLIPSIS_ASCII = [_]u16{ 0x2e, 0x2e, 0x2e };

    const ellipsis: []const u16 = switch (ellipsis_kind) {
        .Unicode => &ELLIPSIS_UNICODE,
        .Ascii => &ELLIPSIS_ASCII,
        .Omit => &[_]u16{},
    };
    const ellipsis_w: usize = switch (ellipsis_kind) {
        .Unicode => 1,
        .Ascii => 3,
        .Omit => 0,
    };

    const target_w = max_width -| ellipsis_w;

    // If ellipsis alone doesn't fit, return ellipsis cut to max_width
    if (target_w == 0) {
        const EVisitor = struct {
            out: *std.ArrayList(u16),
            w: *usize,
            max_width: usize,
            fn visit(self: *@This(), gu16: []const u16, gw: usize) bool {
                if (self.w.* + gw > self.max_width) return false;
                self.out.appendSlice(c_alloc, gu16) catch unreachable;
                self.w.* += gw;
                return true;
            }
        };
        var w: usize = 0;
        var v = EVisitor{ .out = out, .w = &w, .max_width = max_width };
        _ = forEachGraphemeU16Slow(ellipsis, tab_width, &v);

        if (pad and w < max_width) {
            out.appendNTimes(c_alloc, ' ', max_width - w) catch unreachable;
        }
        return;
    }

    // Main truncation
    var w: usize = 0;
    var i: usize = 0;
    const text_len = text.len;
    var saw_sgr = false;

    while (i < text_len) {
        if (text[i] == ESC) {
            if (ansiSeqLenU16(text, i)) |seq_len| {
                const seq = text[i .. i + seq_len];
                if (osc66InfoU16(seq, tab_width)) |osc66| {
                    const span_end = w +| osc66.width;
                    if (span_end <= target_w) {
                        out.appendSlice(c_alloc, seq) catch unreachable;
                        w = span_end;
                        i += seq_len;
                        if (w >= target_w) break;
                        continue;
                    }

                    if (w < target_w) {
                        const remaining = target_w - w;
                        const payload_w = appendVisibleRangePlainU16(
                            out,
                            osc66.payload,
                            0,
                            remaining,
                            true,
                            tab_width,
                            null,
                            null,
                        )[0];
                        w = w +| payload_w;
                    }
                    break;
                }
                out.appendSlice(c_alloc, seq) catch unreachable;
                if (isSgrU16(seq)) {
                    saw_sgr = true;
                }
                i += seq_len;
                continue;
            }
            out.append(c_alloc, ESC) catch unreachable;
            i += 1;
            continue;
        }

        const start = i;
        var is_ascii = true;
        while (i < text_len and text[i] != ESC) {
            if (text[i] > 0x7f) is_ascii = false;
            i += 1;
        }
        const seg = text[start..i];

        if (is_ascii) {
            for (seg) |u| {
                const gw = asciiCellWidthU16(u, tab_width);
                if (w + gw > target_w) break;
                out.append(c_alloc, u) catch unreachable;
                w += gw;
            }
            if (w >= target_w) break;
        } else {
            const KeepVisitor = struct {
                out: *std.ArrayList(u16),
                w: *usize,
                target_w: usize,
                fn visit(self: *@This(), gu16: []const u16, gw: usize) bool {
                    if (self.w.* + gw > self.target_w) return false;
                    self.out.appendSlice(c_alloc, gu16) catch unreachable;
                    self.w.* += gw;
                    return true;
                }
            };
            var v = KeepVisitor{ .out = out, .w = &w, .target_w = target_w };
            const keep_going = forEachGraphemeU16Slow(seg, tab_width, &v);
            if (!keep_going) break;
        }
    }

    // Only reset if we actually copied SGR codes into the output.
    if (saw_sgr) {
        out.appendSlice(c_alloc, &.{ ESC, '[', '0', 'm' }) catch unreachable;
    }
    out.appendSlice(c_alloc, ellipsis) catch unreachable;

    if (pad) {
        const out_w = w + ellipsis_w;
        if (out_w < max_width) {
            out.appendNTimes(c_alloc, ' ', max_width - out_w) catch unreachable;
        }
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// sliceWithWidth
// ═══════════════════════════════════════════════════════════════════════════

pub fn sliceWithWidthImpl(
    line: []const u16,
    start_col: usize,
    length: usize,
    strict: bool,
    tab_width: usize,
) struct { std.ArrayList(u16), usize } {
    const end_col = start_col +| length;

    var out = std.ArrayList(u16).empty;
    var out_w: usize = 0;

    var current_col: usize = 0;
    var i: usize = 0;
    const line_len = line.len;

    var pending_ansi = PendingAnsi.init(line);
    defer pending_ansi.deinit();

    while (i < line_len and current_col < end_col) {
        if (line[i] == ESC) {
            if (ansiSeqLenU16(line, i)) |seq_len| {
                const seq = line[i .. i + seq_len];
                if (osc66InfoU16(seq, tab_width)) |osc66| {
                    const span_start = current_col;
                    const span_end = current_col +| osc66.width;
                    if (span_start >= start_col and span_end <= end_col) {
                        flushPendingAnsiOut(&out, line, &pending_ansi.ranges);
                        out.appendSlice(c_alloc, seq) catch unreachable;
                        out_w = out_w +| osc66.width;
                    } else if (span_start < end_col and span_end > start_col) {
                        const overlap_start = start_col -% span_start;
                        const overlap_end = @min(span_end, end_col) - span_start;
                        const overlap_len = overlap_end -| overlap_start;
                        const pr = osc66PayloadRange(overlap_start, overlap_len, osc66.scale, strict);
                        const flush_ctx = FlushCtx{ .out = &out, .source = line, .pending = &pending_ansi.ranges };
                        const payload_w = appendVisibleRangePlainU16(
                            &out,
                            osc66.payload,
                            pr[0],
                            pr[1],
                            strict,
                            tab_width,
                            flushPendingCtx,
                            @constCast(&flush_ctx),
                        )[0];
                        out_w = out_w +| payload_w;
                    }
                    current_col = span_end;
                    i += seq_len;
                    continue;
                }

                if (current_col >= start_col) {
                    out.appendSlice(c_alloc, line[i .. i + seq_len]) catch unreachable;
                } else {
                    pending_ansi.push(i, seq_len);
                }
                i += seq_len;
                continue;
            }
            if (current_col >= start_col) {
                out.append(c_alloc, ESC) catch unreachable;
            }
            i += 1;
            continue;
        }

        const start = i;
        var is_ascii = true;
        while (i < line_len and line[i] != ESC) {
            if (line[i] > 0x7f) is_ascii = false;
            i += 1;
        }
        const seg = line[start..i];

        if (is_ascii) {
            for (seg) |u| {
                if (current_col >= end_col) break;
                const gw = asciiCellWidthU16(u, tab_width);
                const in_range = current_col >= start_col;
                const fits = !strict or current_col + gw <= end_col;

                if (in_range and fits) {
                    flushPendingAnsiOut(&out, line, &pending_ansi.ranges);
                    out.append(c_alloc, u) catch unreachable;
                    out_w += gw;
                }
                current_col += gw;
            }
        } else {
            const SliceVisitor = struct {
                out: *std.ArrayList(u16),
                line: []const u16,
                pending: *PendingAnsi,
                current_col: *usize,
                start_col: usize,
                end_col: usize,
                strict: bool,
                out_w: *usize,

                fn visit(self: *@This(), gu16: []const u16, gw: usize) bool {
                    if (self.current_col.* >= self.end_col) return false;

                    const in_range = self.current_col.* >= self.start_col;
                    const fits = !self.strict or self.current_col.* + gw <= self.end_col;

                    if (in_range and fits) {
                        flushPendingAnsiOut(self.out, self.line, &self.pending.ranges);
                        self.out.appendSlice(c_alloc, gu16) catch unreachable;
                        self.out_w.* += gw;
                    }

                    self.current_col.* += gw;
                    return self.current_col.* < self.end_col;
                }
            };
            var v = SliceVisitor{
                .out = &out,
                .line = line,
                .pending = &pending_ansi,
                .current_col = &current_col,
                .start_col = start_col,
                .end_col = end_col,
                .strict = strict,
                .out_w = &out_w,
            };
            _ = forEachGraphemeU16Slow(seg, tab_width, &v);
        }
    }

    // Include trailing ANSI sequences (e.g., reset codes) that immediately follow
    while (i < line.len) {
        if (line[i] == ESC) {
            if (ansiSeqLenU16(line, i)) |len| {
                const seq = line[i .. i + len];
                if (osc66VisibleWidthU16(seq, tab_width) == null) {
                    out.appendSlice(c_alloc, seq) catch unreachable;
                }
                i += len;
                continue;
            }
        }
        break;
    }

    return .{ out, out_w };
}

// ═══════════════════════════════════════════════════════════════════════════
// extractSegments
// ═══════════════════════════════════════════════════════════════════════════

fn extractSegmentsImpl(
    line: []const u16,
    before_end: usize,
    after_start: usize,
    after_len: usize,
    strict_after: bool,
    tab_width: usize,
) struct { std.ArrayList(u16), usize, std.ArrayList(u16), usize } {
    const after_end = after_start +| after_len;

    var before = std.ArrayList(u16).empty;
    var before_w: usize = 0;

    var after = std.ArrayList(u16).empty;
    var after_w: usize = 0;

    var current_col: usize = 0;
    var i: usize = 0;
    const line_len = line.len;

    var pending_before_ansi = PendingAnsi.init(line);
    defer pending_before_ansi.deinit();

    var after_started = false;
    var state = AnsiState{};

    const done_col = if (after_len == 0) before_end else after_end;

    while (i < line_len and current_col < done_col) {
        if (line[i] == ESC) {
            if (ansiSeqLenU16(line, i)) |seq_len| {
                const seq = line[i .. i + seq_len];
                if (osc66InfoU16(seq, tab_width)) |osc66| {
                    const span_start = current_col;
                    const span_end = current_col +| osc66.width;

                    if (span_start < before_end) {
                        if (span_end <= before_end) {
                            flushPendingAnsiOut(&before, line, &pending_before_ansi.ranges);
                            before.appendSlice(c_alloc, seq) catch unreachable;
                            before_w = before_w +| osc66.width;
                        } else {
                            const overlap_len = before_end - span_start;
                            const pr = osc66PayloadRange(0, overlap_len, osc66.scale, true);
                            const payload_w = appendVisibleRangePlainU16(
                                &before,
                                osc66.payload,
                                pr[0],
                                pr[1],
                                true,
                                tab_width,
                                null,
                                null,
                            )[0];
                            before_w = before_w +| payload_w;
                        }
                    }

                    if (after_len != 0 and span_start < after_end and span_end > after_start) {
                        const overlap_start = after_start -% span_start;
                        const overlap_end = @min(span_end, after_end) - span_start;
                        const overlap_len = overlap_end -| overlap_start;

                        if (span_start >= after_start and span_end <= after_end) {
                            if (!after_started) {
                                state.writeRestore(&after);
                                after_started = true;
                            }
                            after.appendSlice(c_alloc, seq) catch unreachable;
                            after_w = after_w +| osc66.width;
                        } else {
                            const pr = osc66PayloadRange(overlap_start, overlap_len, osc66.scale, strict_after);
                            const restore_ctx = RestoreCtx{ .state = &state, .after_started = &after_started, .after = &after };
                            const r = appendVisibleRangePlainU16(
                                &after,
                                osc66.payload,
                                pr[0],
                                pr[1],
                                strict_after,
                                tab_width,
                                writeRestoreCtx,
                                @constCast(&restore_ctx),
                            );
                            if (r[1]) {
                                after_w = after_w +| r[0];
                            }
                        }
                    }

                    current_col = span_end;
                    i += seq_len;
                    continue;
                }

                if (isSgrU16(seq)) {
                    state.applySgr(seq[2 .. seq_len - 1]);
                }

                if (current_col < before_end) {
                    pending_before_ansi.push(i, seq_len);
                } else if (current_col >= after_start and current_col < after_end and after_started) {
                    after.appendSlice(c_alloc, seq) catch unreachable;
                }

                i += seq_len;
                continue;
            }

            if (current_col < before_end) {
                before.append(c_alloc, ESC) catch unreachable;
            } else if (current_col >= after_start and current_col < after_end and after_started) {
                after.append(c_alloc, ESC) catch unreachable;
            }
            i += 1;
            continue;
        }

        const start = i;
        var is_ascii = true;
        while (i < line_len and line[i] != ESC) {
            if (line[i] > 0x7f) is_ascii = false;
            i += 1;
        }
        const seg = line[start..i];

        if (is_ascii) {
            for (seg) |u| {
                if (current_col >= done_col) break;
                const gw = asciiCellWidthU16(u, tab_width);

                if (current_col < before_end) {
                    flushPendingAnsiOut(&before, line, &pending_before_ansi.ranges);
                    before.append(c_alloc, u) catch unreachable;
                    before_w += gw;
                } else if (current_col >= after_start and current_col < after_end) {
                    const fits = !strict_after or current_col + gw <= after_end;
                    if (fits) {
                        if (!after_started) {
                            state.writeRestore(&after);
                            after_started = true;
                        }
                        after.append(c_alloc, u) catch unreachable;
                        after_w += gw;
                    }
                }
                current_col += gw;
            }
        } else {
            const SegVisitor = struct {
                before: *std.ArrayList(u16),
                after: *std.ArrayList(u16),
                line: []const u16,
                pending: *PendingAnsi,
                current_col: *usize,
                before_end: usize,
                after_start: usize,
                after_end: usize,
                strict_after: bool,
                before_w: *usize,
                after_w: *usize,
                state: *AnsiState,
                after_started: *bool,
                done_col: usize,

                fn visit(self: *@This(), gu16: []const u16, gw: usize) bool {
                    if (self.current_col.* >= self.done_col) return false;

                    if (self.current_col.* < self.before_end) {
                        flushPendingAnsiOut(self.before, self.line, &self.pending.ranges);
                        self.before.appendSlice(c_alloc, gu16) catch unreachable;
                        self.before_w.* += gw;
                    } else if (self.current_col.* >= self.after_start and self.current_col.* < self.after_end) {
                        const fits = !self.strict_after or self.current_col.* + gw <= self.after_end;
                        if (fits) {
                            if (!self.after_started.*) {
                                self.state.writeRestore(self.after);
                                self.after_started.* = true;
                            }
                            self.after.appendSlice(c_alloc, gu16) catch unreachable;
                            self.after_w.* += gw;
                        }
                    }

                    self.current_col.* += gw;
                    return true;
                }
            };
            var v = SegVisitor{
                .before = &before,
                .after = &after,
                .line = line,
                .pending = &pending_before_ansi,
                .current_col = &current_col,
                .before_end = before_end,
                .after_start = after_start,
                .after_end = after_end,
                .strict_after = strict_after,
                .before_w = &before_w,
                .after_w = &after_w,
                .state = &state,
                .after_started = &after_started,
                .done_col = done_col,
            };
            _ = forEachGraphemeU16Slow(seg, tab_width, &v);
        }
    }

    return .{ before, before_w, after, after_w };
}

// ═══════════════════════════════════════════════════════════════════════════
// N-API exports
// ═══════════════════════════════════════════════════════════════════════════

/// Mirror of napi-rs `JsString::into_utf16`: the returned slice INCLUDES the
/// trailing NUL terminator unit. The Rust addon's text functions operate on it
/// as zero-width trailing content (observable in `truncateToWidth`'s pad path,
/// where the NUL lands before the padding spaces).
fn getStringUtf16WithNul(env: napi.napi_env, value: napi.napi_value) ![]const u16 {
    // Own probe + len+1 buffer, mirroring napi-rs `JsString::into_utf16`:
    // the returned slice includes the trailing NUL terminator unit.
    var len: usize = 0;
    try napi.check(env, napi.napi_get_value_string_utf16(env, value, null, 0, &len));
    const buf = try c_alloc.alloc(u16, len + 1);
    var out_len: usize = 0;
    try napi.check(env, napi.napi_get_value_string_utf16(env, value, buf.ptr, buf.len, &out_len));
    return buf[0 .. len + 1];
}

/// Strip trailing NULs like the Rust `build_utf16_string`/`Utf16String`
/// conversion does, then create the JS string.
fn buildUtf16String(env: napi.napi_env, data: *std.ArrayList(u16)) !napi.napi_value {
    var items = data.items;
    while (items.len > 0 and items[items.len - 1] == 0) {
        items = items[0 .. items.len - 1];
    }
    return napi.createStringUtf16(env, items);
}

pub fn visibleWidth(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return visibleWidthInner(env, info) catch return napi.nullValue();
}

fn visibleWidthInner(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 2);
    const text = try getStringUtf16WithNul(env, argv[0]);
    defer c_alloc.free(text);
    const tab_width = clampTabWidthForOps(try napi.getU32(env, argv[1]));
    const w = visibleWidthU16(text, tab_width);
    return napi.createUint32(env, clampU32(w));
}

pub fn sliceWithWidth(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return sliceWithWidthInner(env, info) catch return napi.nullValue();
}

fn sliceWithWidthInner(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 5);
    const line = try getStringUtf16WithNul(env, argv[0]);
    defer c_alloc.free(line);

    var strict = false;
    var vt: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, argv[3], &vt));
    if (vt == .boolean) {
        try napi.check(env, napi.napi_get_value_bool(env, argv[3], &strict));
    }

    const start_col = try napi.getU32(env, argv[1]);
    const length = try napi.getU32(env, argv[2]);

    if (length == 0) {
        var obj: napi.napi_value = undefined;
        try napi.check(env, napi.napi_create_object(env, &obj));
        try napi.setProp(env, obj, "text", try napi.createStringUtf16(env, &.{}));
        try napi.setProp(env, obj, "width", try napi.createUint32(env, 0));
        return obj;
    }

    const tab_width = clampTabWidthForOps(try napi.getU32(env, argv[4]));
    const r = sliceWithWidthImpl(line, start_col, length, strict, tab_width);
    var text_list = r[0];
    defer text_list.deinit(c_alloc);

    var obj: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_object(env, &obj));
    try napi.setProp(env, obj, "text", try buildUtf16String(env, &text_list));
    try napi.setProp(env, obj, "width", try napi.createUint32(env, clampU32(r[1])));
    return obj;
}

pub fn truncateToWidth(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return truncateToWidthInner(env, info) catch return napi.nullValue();
}

fn truncateToWidthInner(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 5);
    const text = try getStringUtf16WithNul(env, argv[0]);
    defer c_alloc.free(text);
    const original = argv[0];

    const max_width = try napi.getU32(env, argv[1]);

    var ellipsis_kind: Ellipsis = .Unicode;
    var vt: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, argv[2], &vt));
    if (vt == .number) {
        const v = try napi.getU32(env, argv[2]);
        ellipsis_kind = switch (v) {
            0 => .Unicode,
            1 => .Ascii,
            2 => .Omit,
            else => .Unicode,
        };
    }

    var pad = false;
    try napi.check(env, napi.napi_typeof(env, argv[3], &vt));
    if (vt == .boolean) {
        try napi.check(env, napi.napi_get_value_bool(env, argv[3], &pad));
    }

    const tab_width = clampTabWidthForOps(try napi.getU32(env, argv[4]));

    // Fast path: early-exit width check
    const r = visibleWidthU16UpTo(text, max_width, tab_width);
    const text_w = r[0];
    if (!r[1]) {
        if (!pad) {
            // Return original JS string handle: zero output allocation.
            return original;
        }
        if (text_w < max_width) {
            var out = std.ArrayList(u16).empty;
            defer out.deinit(c_alloc);
            out.appendSlice(c_alloc, text) catch unreachable;
            out.appendNTimes(c_alloc, ' ', max_width - text_w) catch unreachable;
            return buildUtf16String(env, &out);
        }
        // Exactly fits and padding requested: returning the original is fine.
        return original;
    }

    var out = std.ArrayList(u16).empty;
    defer out.deinit(c_alloc);
    truncateToWidthImpl(text, max_width, ellipsis_kind, pad, tab_width, &out);
    return buildUtf16String(env, &out);
}

pub fn wrapTextWithAnsi(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return wrapTextWithAnsiInner(env, info) catch return napi.nullValue();
}

fn wrapTextWithAnsiInner(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 3);
    const text = try getStringUtf16WithNul(env, argv[0]);
    defer c_alloc.free(text);
    const width = try napi.getU32(env, argv[1]);
    const tab_width = clampTabWidthForOps(try napi.getU32(env, argv[2]));

    var lines = wrapTextWithAnsiImpl(text, width, tab_width);
    defer deinitLineList(&lines);

    var arr: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_array_with_length(env, lines.items.len, &arr));
    for (lines.items, 0..) |*line, idx| {
        try napi.check(env, napi.napi_set_element(env, arr, @intCast(idx), try buildUtf16String(env, line)));
    }
    return arr;
}

pub fn extractSegments(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return extractSegmentsInner(env, info) catch return napi.nullValue();
}

fn extractSegmentsInner(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 6);
    const line = try getStringUtf16WithNul(env, argv[0]);
    defer c_alloc.free(line);

    const before_end = try napi.getU32(env, argv[1]);
    const after_start = try napi.getU32(env, argv[2]);
    const after_len = try napi.getU32(env, argv[3]);

    var strict_after = false;
    var vt: napi.napi_valuetype = undefined;
    try napi.check(env, napi.napi_typeof(env, argv[4], &vt));
    if (vt == .boolean) {
        try napi.check(env, napi.napi_get_value_bool(env, argv[4], &strict_after));
    }

    const tab_width = clampTabWidthForOps(try napi.getU32(env, argv[5]));

    const r = extractSegmentsImpl(line, before_end, after_start, after_len, strict_after, tab_width);
    var before = r[0];
    var after = r[2];
    defer before.deinit(c_alloc);
    defer after.deinit(c_alloc);

    var obj: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_object(env, &obj));
    try napi.setProp(env, obj, "before", try buildUtf16String(env, &before));
    try napi.setProp(env, obj, "beforeWidth", try napi.createUint32(env, clampU32(r[1])));
    try napi.setProp(env, obj, "after", try buildUtf16String(env, &after));
    try napi.setProp(env, obj, "afterWidth", try napi.createUint32(env, clampU32(r[3])));
    return obj;
}

pub fn setHangulCompatJamoWidthOverride(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return setHangulCompatJamoWidthOverrideInner(env, info) catch return napi.nullValue();
}

fn setHangulCompatJamoWidthOverrideInner(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 1);
    const value = try napi.getU32(env, argv[0]);
    hangul_compat_jamo_width_override.store(@intCast(@min(value, 3)), .monotonic);
    var out: napi.napi_value = undefined;
    try napi.check(env, napi.napi_get_undefined(env, &out));
    return out;
}

/// The `Ellipsis` enum export. The Rust addon's napi-rs export is an EMPTY
/// object at runtime (verified against the reference addon); the JS loader
/// (`packages/natives/native/index.js`) defines the usable
/// `{Unicode: 0, Ascii: 1, Omit: 2}` enum itself. Mirror the runtime shape
/// exactly for parity.
pub fn createEllipsisObject(env: napi.napi_env) !napi.napi_value {
    var obj: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_object(env, &obj));
    return obj;
}

// ═══════════════════════════════════════════════════════════════════════════
// Tests (ported from text.rs)
// ═══════════════════════════════════════════════════════════════════════════

fn toU16(s: []const u8) []const u16 {
    return std.unicode.utf8ToUtf16LeAlloc(c_alloc, s) catch unreachable;
}

test "visible width" {
    const t = std.testing;
    const w = visibleWidthU16;
    try t.expectEqual(@as(usize, 5), w(toU16("hello"), DEFAULT_TAB_WIDTH));
    try t.expectEqual(@as(usize, 5), w(toU16("\x1b[31mhello\x1b[0m"), DEFAULT_TAB_WIDTH));
    try t.expectEqual(@as(usize, 3), w(toU16("\x1b[38;5;196mred\x1b[0m"), DEFAULT_TAB_WIDTH));
    try t.expectEqual(@as(usize, 1 + DEFAULT_TAB_WIDTH + 1), w(toU16("a\tb"), DEFAULT_TAB_WIDTH));
}

test "visible width vs16 emoji presentation" {
    const t = std.testing;
    const w = visibleWidthU16;
    // Variation-selector-16 (U+FE0F) promotes a default-text-presentation
    // symbol to emoji presentation, which renders as 2 cells.
    try t.expectEqual(@as(usize, 2), w(toU16("\u{26A0}\u{FE0F}"), DEFAULT_TAB_WIDTH)); // ⚠️
    try t.expectEqual(@as(usize, 2), w(toU16("\u{2139}\u{FE0F}"), DEFAULT_TAB_WIDTH)); // ℹ️
    try t.expectEqual(@as(usize, 2), w(toU16("\u{2764}\u{FE0F}"), DEFAULT_TAB_WIDTH)); // ❤️
    try t.expectEqual(@as(usize, 2), w(toU16("0\u{FE0F}\u{20E3}"), DEFAULT_TAB_WIDTH)); // 0️⃣ keycap
    // Bare symbol without VS16 keeps text-presentation width (1 cell).
    try t.expectEqual(@as(usize, 1), w(toU16("\u{26A0}"), DEFAULT_TAB_WIDTH));
    // Intrinsically wide emoji are unaffected.
    try t.expectEqual(@as(usize, 2), w(toU16("\u{2705}"), DEFAULT_TAB_WIDTH)); // ✅
    try t.expectEqual(@as(usize, 2), w(toU16("\u{274C}"), DEFAULT_TAB_WIDTH)); // ❌
}

test "visible width jamo correction inside combining cluster" {
    const t = std.testing;
    const w = visibleWidthU16;
    const jamo_cells: usize = if (builtin_os_is_macos) 1 else 2;
    const filler_cells: usize = if (builtin_os_is_macos) 1 else 0;
    try t.expectEqual(jamo_cells, w(toU16("\u{3141}\u{0301}"), DEFAULT_TAB_WIDTH));
    try t.expectEqual(filler_cells, w(toU16("\u{3164}\u{0301}"), DEFAULT_TAB_WIDTH));
}

test "osc66 visible width helper" {
    const t = std.testing;
    try t.expectEqual(@as(?usize, 4), osc66VisibleWidthU16(toU16("\x1b]66;s=2;Hi\x1b\\"), DEFAULT_TAB_WIDTH));
    try t.expectEqual(@as(?usize, 5), osc66VisibleWidthU16(toU16("\x1b]66;w=5;Hi\x07"), DEFAULT_TAB_WIDTH));
    try t.expectEqual(@as(?usize, 12), osc66VisibleWidthU16(toU16("\x1b]66;s=3:w=4;X\x1b\\"), DEFAULT_TAB_WIDTH));
    try t.expectEqual(@as(?usize, 1 + DEFAULT_TAB_WIDTH + 2), osc66VisibleWidthU16(toU16("\x1b]66;;a\t界\x1b\\"), DEFAULT_TAB_WIDTH));
    try t.expectEqual(@as(?usize, null), osc66VisibleWidthU16(toU16("\x1b]8;;https://example.com\x07"), DEFAULT_TAB_WIDTH));
}

test "visible width counts osc66 lines" {
    const t = std.testing;
    const w = visibleWidthU16;
    try t.expectEqual(@as(usize, 4), w(toU16("\x1b]66;s=2;Hi\x1b\\"), DEFAULT_TAB_WIDTH));
    try t.expectEqual(@as(usize, 5), w(toU16("\x1b]66;w=5;Hi\x1b\\"), DEFAULT_TAB_WIDTH));
    try t.expectEqual(@as(usize, 12), w(toU16("\x1b]66;s=3:w=4;X\x1b\\"), DEFAULT_TAB_WIDTH));
    try t.expectEqual(@as(usize, 3), w(toU16("\x1b]66;;abc\x1b\\"), DEFAULT_TAB_WIDTH));
    try t.expectEqual(@as(usize, 1 + 4 + 1), w(toU16("A\x1b]66;s=2;Hi\x1b\\Z"), DEFAULT_TAB_WIDTH));
    try t.expectEqual(@as(usize, 4), w(toU16("\x1b[31m\x1b]66;s=2;Hi\x1b\\\x1b[0m"), DEFAULT_TAB_WIDTH));
}

test "osc66 scaled partial slices map to payload cells" {
    const t = std.testing;
    const data = toU16("\x1b]66;s=2;Hi\x1b\\");

    var head = sliceWithWidthImpl(data, 0, 2, true, DEFAULT_TAB_WIDTH);
    defer head[0].deinit(c_alloc);
    try t.expectEqualStrings("H", std.unicode.utf16LeToUtf8Alloc(c_alloc, head[0].items) catch unreachable);
    try t.expectEqual(@as(usize, 1), head[1]);

    var tail = sliceWithWidthImpl(data, 2, 2, true, DEFAULT_TAB_WIDTH);
    defer tail[0].deinit(c_alloc);
    try t.expectEqualStrings("i", std.unicode.utf16LeToUtf8Alloc(c_alloc, tail[0].items) catch unreachable);
    try t.expectEqual(@as(usize, 1), tail[1]);

    var segs = extractSegmentsImpl(toU16("A\x1b]66;s=2;Hi\x1b\\Z"), 1, 3, 2, true, DEFAULT_TAB_WIDTH);
    defer segs[0].deinit(c_alloc);
    defer segs[2].deinit(c_alloc);
    try t.expectEqualStrings("A", std.unicode.utf16LeToUtf8Alloc(c_alloc, segs[0].items) catch unreachable);
    try t.expectEqual(@as(usize, 1), segs[1]);
    try t.expectEqualStrings("i", std.unicode.utf16LeToUtf8Alloc(c_alloc, segs[2].items) catch unreachable);
    try t.expectEqual(@as(usize, 1), segs[3]);
}

test "plain range keeps ascii base with combining mark" {
    const t = std.testing;
    var out = std.ArrayList(u16).empty;
    defer out.deinit(c_alloc);
    const data = toU16("ab\u{0301}c界");
    const r = appendVisibleRangePlainU16(&out, data, 1, 1, true, DEFAULT_TAB_WIDTH, null, null);
    try t.expect(r[1]);
    try t.expectEqual(@as(usize, 1), r[0]);
    try t.expectEqualStrings("b\u{0301}", std.unicode.utf16LeToUtf8Alloc(c_alloc, out.items) catch unreachable);
}

test "ansi detection" {
    const t = std.testing;
    const data = toU16("\x1b[31mred\x1b[0m");
    try t.expectEqual(@as(?usize, 5), ansiSeqLenU16(data, 0)); // \x1b[31m
    try t.expectEqual(@as(?usize, 4), ansiSeqLenU16(data, 8)); // \x1b[0m
}

test "slice basic" {
    const t = std.testing;
    var r = sliceWithWidthImpl(toU16("hello world"), 0, 5, false, DEFAULT_TAB_WIDTH);
    defer r[0].deinit(c_alloc);
    try t.expectEqualStrings("hello", std.unicode.utf16LeToUtf8Alloc(c_alloc, r[0].items) catch unreachable);
    try t.expectEqual(@as(usize, 5), r[1]);
}

test "slice with ansi" {
    const t = std.testing;
    var r = sliceWithWidthImpl(toU16("\x1b[31mhello\x1b[0m world"), 0, 5, false, DEFAULT_TAB_WIDTH);
    defer r[0].deinit(c_alloc);
    try t.expectEqualStrings("\x1b[31mhello\x1b[0m", std.unicode.utf16LeToUtf8Alloc(c_alloc, r[0].items) catch unreachable);
    try t.expectEqual(@as(usize, 5), r[1]);
}

test "early exit" {
    const t = std.testing;
    const data = toU16("a]b");
    var data2 = std.ArrayList(u16).empty;
    defer data2.deinit(c_alloc);
    for (0..1000) |_| data2.appendSlice(c_alloc, data) catch unreachable;
    const r = visibleWidthU16UpTo(data2.items, 10, DEFAULT_TAB_WIDTH);
    try t.expect(r[1]);
    try t.expect(r[0] > 10);
}

test "wrap text with ansi preserves color" {
    const t = std.testing;
    var lines = wrapTextWithAnsiImpl(toU16("\x1b[38;2;156;163;176mhello world\x1b[0m"), 5, DEFAULT_TAB_WIDTH);
    defer deinitLineList(&lines);
    try t.expectEqual(@as(usize, 2), lines.items.len);
    const first = std.unicode.utf16LeToUtf8Alloc(c_alloc, lines.items[0].items) catch unreachable;
    defer c_alloc.free(first);
    const second = std.unicode.utf16LeToUtf8Alloc(c_alloc, lines.items[1].items) catch unreachable;
    defer c_alloc.free(second);
    try t.expect(std.mem.startsWith(u8, first, "\x1b[38;2;156;163;176m"));
    try t.expect(std.mem.startsWith(u8, second, "\x1b[38;2;156;163;176m"));
    try t.expect(std.mem.indexOf(u8, second, "world") != null);
}

test "wrap text with ansi resets strike without resetting colors" {
    const t = std.testing;
    var lines = wrapTextWithAnsiImpl(
        toU16("\x1b[38;5;196m\x1b[48;5;236m\x1b[9mstrikethrough content wraps\x1b[29m\x1b[0m"),
        12,
        DEFAULT_TAB_WIDTH,
    );
    defer deinitLineList(&lines);
    try t.expect(lines.items.len > 1);

    for (lines.items[0 .. lines.items.len - 1]) |*line| {
        const line_text = std.unicode.utf16LeToUtf8Alloc(c_alloc, line.items) catch unreachable;
        defer c_alloc.free(line_text);
        if (std.mem.indexOf(u8, line_text, "\x1b[9m") != null) {
            try t.expect(std.mem.endsWith(u8, line_text, "\x1b[29m"));
            try t.expect(!std.mem.endsWith(u8, line_text, "\x1b[0m"));
        }
    }

    for (lines.items[1..]) |*line| {
        const line_text = std.unicode.utf16LeToUtf8Alloc(c_alloc, line.items) catch unreachable;
        defer c_alloc.free(line_text);
        try t.expect(std.mem.indexOf(u8, line_text, "38;5;196") != null);
        try t.expect(std.mem.indexOf(u8, line_text, "48;5;236") != null);
    }
}

test "wrap text with ansi bel terminated apc is zero width" {
    const t = std.testing;
    var lines = wrapTextWithAnsiImpl(toU16("\x1b_pi:c\x07root-overflowx1界🙂한"), 24, DEFAULT_TAB_WIDTH);
    defer deinitLineList(&lines);
    try t.expectEqual(@as(usize, 1), lines.items.len);
    const only = std.unicode.utf16LeToUtf8Alloc(c_alloc, lines.items[0].items) catch unreachable;
    defer c_alloc.free(only);
    try t.expect(std.mem.indexOf(u8, only, "\x1b_pi:c\x07") != null);
    try t.expect(std.mem.indexOf(u8, only, "root-overflowx1界🙂한") != null);
}

test "wrap text with ansi apc in overflowing word terminates" {
    const t = std.testing;
    var lines = wrapTextWithAnsiImpl(toU16("\x1b_pi:c\x07abcdefghijklmnopqrstuvwxyz0123456789"), 10, DEFAULT_TAB_WIDTH);
    defer deinitLineList(&lines);
    try t.expect(lines.items.len > 1);
    for (lines.items) |*line| {
        try t.expect(visibleWidthU16(line.items, DEFAULT_TAB_WIDTH) <= 10);
    }
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(c_alloc);
    for (lines.items) |*line| {
        const s = std.unicode.utf16LeToUtf8Alloc(c_alloc, line.items) catch unreachable;
        defer c_alloc.free(s);
        joined.appendSlice(c_alloc, s) catch unreachable;
    }
    try t.expect(std.mem.indexOf(u8, joined.items, "\x1b_pi:c\x07") != null);
}

test "wrap text with ansi unclassified escape in long word terminates" {
    const t = std.testing;
    var lines = wrapTextWithAnsiImpl(toU16("aaaaaaaaaa\x1b\u{1}bbbbbbbbbb"), 4, DEFAULT_TAB_WIDTH);
    defer deinitLineList(&lines);
    try t.expect(lines.items.len > 0);
}

test "truncate to width basic" {
    const t = std.testing;
    var out = std.ArrayList(u16).empty;
    defer out.deinit(c_alloc);
    truncateToWidthImpl(toU16("hello world"), 5, .Unicode, false, DEFAULT_TAB_WIDTH, &out);
    try t.expectEqualStrings("hell…", std.unicode.utf16LeToUtf8Alloc(c_alloc, out.items) catch unreachable);
}

test "truncate to width ascii ellipsis and pad" {
    const t = std.testing;
    var out = std.ArrayList(u16).empty;
    defer out.deinit(c_alloc);
    truncateToWidthImpl(toU16("hello world"), 8, .Ascii, true, DEFAULT_TAB_WIDTH, &out);
    try t.expectEqualStrings("hello...", std.unicode.utf16LeToUtf8Alloc(c_alloc, out.items) catch unreachable);
}

test "truncate to width omit ellipsis" {
    const t = std.testing;
    var out = std.ArrayList(u16).empty;
    defer out.deinit(c_alloc);
    truncateToWidthImpl(toU16("hello world"), 5, .Omit, false, DEFAULT_TAB_WIDTH, &out);
    try t.expectEqualStrings("hello", std.unicode.utf16LeToUtf8Alloc(c_alloc, out.items) catch unreachable);
}
