//! Kitty keyboard sequence matching utilities (Zig port of `keys.rs`).
//!
//! Parses Kitty keyboard protocol sequences and matches codepoints plus
//! modifiers. Pure terminal-input parsing: no allocation on the parsing
//! paths — assembled key names are written into a caller-provided buffer.

const std = @import("std");
const napi = @import("napi.zig");

const c_alloc = std.heap.c_allocator;

const LOCK_MASK: u32 = 64 + 128;

// Internal sentinel codes for CSI 1;mod <letter> forms:
const ARROW_UP: i32 = -1;
const ARROW_DOWN: i32 = -2;
const ARROW_RIGHT: i32 = -3;
const ARROW_LEFT: i32 = -4;

const FUNC_DELETE: i32 = -10;
const FUNC_INSERT: i32 = -11;
const FUNC_PAGE_UP: i32 = -12;
const FUNC_PAGE_DOWN: i32 = -13;
const FUNC_HOME: i32 = -14;
const FUNC_END: i32 = -15;
const FUNC_CLEAR: i32 = -16;

const FUNC_F1: i32 = -20;
const FUNC_F2: i32 = -21;
const FUNC_F3: i32 = -22;
const FUNC_F4: i32 = -23;
const FUNC_F5: i32 = -24;
const FUNC_F6: i32 = -25;
const FUNC_F7: i32 = -26;
const FUNC_F8: i32 = -27;
const FUNC_F9: i32 = -28;
const FUNC_F10: i32 = -29;
const FUNC_F11: i32 = -30;
const FUNC_F12: i32 = -31;

const CP_ESCAPE: i32 = 27;
const CP_TAB: i32 = 9;
const CP_ENTER: i32 = 13;
const CP_SPACE: i32 = 32;
const CP_BACKSPACE: i32 = 127;
const CP_KP_0: i32 = 57399;
const CP_KP_1: i32 = 57400;
const CP_KP_2: i32 = 57401;
const CP_KP_3: i32 = 57402;
const CP_KP_4: i32 = 57403;
const CP_KP_5: i32 = 57404;
const CP_KP_6: i32 = 57405;
const CP_KP_7: i32 = 57406;
const CP_KP_8: i32 = 57407;
const CP_KP_9: i32 = 57408;
const CP_KP_DECIMAL: i32 = 57409;
const CP_KP_DIVIDE: i32 = 57410;
const CP_KP_MULTIPLY: i32 = 57411;
const CP_KP_SUBTRACT: i32 = 57412;
const CP_KP_ADD: i32 = 57413;
const CP_KP_ENTER: i32 = 57414;
const CP_KP_EQUALS: i32 = 57415;

const MOD_SHIFT: u32 = 1;
const MOD_ALT: u32 = 2;
const MOD_CTRL: u32 = 4;
const MOD_SUPER: u32 = 8;
const MOD_NUM_LOCK: u32 = 128;

/// Parsed Kitty keyboard protocol sequence (subset we care about).
const ParsedKittySequence = struct {
    codepoint: i32,
    shifted_key: ?i32,
    base_layout_key: ?i32,
    text_codepoint: ?i32,
    modifier: u32,
    event_type: ?u32,
};

/// xterm modifyOtherKeys parse result.
const Mok = struct { mod: u32, keycode: i32 };

fn mapKeypadNav(codepoint: i32) ?i32 {
    return switch (codepoint) {
        CP_KP_0 => FUNC_INSERT,
        CP_KP_1 => FUNC_END,
        CP_KP_2 => ARROW_DOWN,
        CP_KP_3 => FUNC_PAGE_DOWN,
        CP_KP_4 => ARROW_LEFT,
        CP_KP_5 => FUNC_CLEAR,
        CP_KP_6 => ARROW_RIGHT,
        CP_KP_7 => FUNC_HOME,
        CP_KP_8 => ARROW_UP,
        CP_KP_9 => FUNC_PAGE_UP,
        CP_KP_DECIMAL => FUNC_DELETE,
        else => null,
    };
}

fn keypadNumLockTextCodepoint(codepoint: i32) ?i32 {
    return switch (codepoint) {
        CP_KP_0 => 48,
        CP_KP_1 => 49,
        CP_KP_2 => 50,
        CP_KP_3 => 51,
        CP_KP_4 => 52,
        CP_KP_5 => 53,
        CP_KP_6 => 54,
        CP_KP_7 => 55,
        CP_KP_8 => 56,
        CP_KP_9 => 57,
        CP_KP_DECIMAL => 46,
        else => null,
    };
}

fn keypadOperatorTextCodepoint(codepoint: i32) ?i32 {
    return switch (codepoint) {
        CP_KP_DIVIDE => 47,
        CP_KP_MULTIPLY => 42,
        CP_KP_SUBTRACT => 45,
        CP_KP_ADD => 43,
        CP_KP_EQUALS => 61,
        else => null,
    };
}

/// Legacy sequence table (replaces the Rust `phf_map!`). Comptime-sorted and
/// binary-searched; byte-sequence keys, key-id values.
const LegacyEntry = struct { seq: []const u8, name: []const u8 };

fn legacyLessThan(_: void, a: LegacyEntry, b: LegacyEntry) bool {
    return std.mem.lessThan(u8, a.seq, b.seq);
}

const legacy_entries: [67]LegacyEntry = blk: {
    @setEvalBranchQuota(1_000_000);
    var entries = [_]LegacyEntry{
        // Arrow keys (SS3 and CSI)
        .{ .seq = "\x1bOA", .name = "up" },            .{ .seq = "\x1bOB", .name = "down" },
        .{ .seq = "\x1bOC", .name = "right" },         .{ .seq = "\x1bOD", .name = "left" },
        .{ .seq = "\x1b[A", .name = "up" },            .{ .seq = "\x1b[B", .name = "down" },
        .{ .seq = "\x1b[C", .name = "right" },         .{ .seq = "\x1b[D", .name = "left" },
        // Home/End (multiple terminal variants)
        .{ .seq = "\x1bOH", .name = "home" },          .{ .seq = "\x1bOF", .name = "end" },
        .{ .seq = "\x1b[H", .name = "home" },          .{ .seq = "\x1b[F", .name = "end" },
        .{ .seq = "\x1b[1~", .name = "home" },         .{ .seq = "\x1b[7~", .name = "home" },
        .{ .seq = "\x1b[4~", .name = "end" },          .{ .seq = "\x1b[8~", .name = "end" },
        // Clear
        .{ .seq = "\x1b[E", .name = "clear" },         .{ .seq = "\x1bOE", .name = "clear" },
        .{ .seq = "\x1bOe", .name = "ctrl+clear" },    .{ .seq = "\x1b[e", .name = "shift+clear" },
        // Insert/Delete
        .{ .seq = "\x1b[2~", .name = "insert" },       .{ .seq = "\x1b[2$", .name = "shift+insert" },
        .{ .seq = "\x1b[2^", .name = "ctrl+insert" },  .{ .seq = "\x1b[3~", .name = "delete" },
        .{ .seq = "\x1b[3$", .name = "shift+delete" }, .{ .seq = "\x1b[3^", .name = "ctrl+delete" },
        // Page Up/Down
        .{ .seq = "\x1b[5~", .name = "pageUp" },       .{ .seq = "\x1b[6~", .name = "pageDown" },
        .{ .seq = "\x1b[[5~", .name = "pageUp" },      .{ .seq = "\x1b[[6~", .name = "pageDown" },
        // Shift+arrow
        .{ .seq = "\x1b[a", .name = "shift+up" },      .{ .seq = "\x1b[b", .name = "shift+down" },
        .{ .seq = "\x1b[c", .name = "shift+right" },   .{ .seq = "\x1b[d", .name = "shift+left" },
        // Ctrl+arrow
        .{ .seq = "\x1bOa", .name = "ctrl+up" },       .{ .seq = "\x1bOb", .name = "ctrl+down" },
        .{ .seq = "\x1bOc", .name = "ctrl+right" },    .{ .seq = "\x1bOd", .name = "ctrl+left" },
        // Shift+page/home/end
        .{ .seq = "\x1b[5$", .name = "shift+pageUp" }, .{ .seq = "\x1b[6$", .name = "shift+pageDown" },
        .{ .seq = "\x1b[7$", .name = "shift+home" },   .{ .seq = "\x1b[8$", .name = "shift+end" },
        // Ctrl+page/home/end
        .{ .seq = "\x1b[5^", .name = "ctrl+pageUp" },  .{ .seq = "\x1b[6^", .name = "ctrl+pageDown" },
        .{ .seq = "\x1b[7^", .name = "ctrl+home" },    .{ .seq = "\x1b[8^", .name = "ctrl+end" },
        // Function keys (SS3, CSI tilde, Linux console)
        .{ .seq = "\x1bOP", .name = "f1" },            .{ .seq = "\x1bOQ", .name = "f2" },
        .{ .seq = "\x1bOR", .name = "f3" },            .{ .seq = "\x1bOS", .name = "f4" },
        .{ .seq = "\x1b[11~", .name = "f1" },          .{ .seq = "\x1b[12~", .name = "f2" },
        .{ .seq = "\x1b[13~", .name = "f3" },          .{ .seq = "\x1b[14~", .name = "f4" },
        .{ .seq = "\x1b[[A", .name = "f1" },           .{ .seq = "\x1b[[B", .name = "f2" },
        .{ .seq = "\x1b[[C", .name = "f3" },           .{ .seq = "\x1b[[D", .name = "f4" },
        .{ .seq = "\x1b[[E", .name = "f5" },           .{ .seq = "\x1b[15~", .name = "f5" },
        .{ .seq = "\x1b[17~", .name = "f6" },          .{ .seq = "\x1b[18~", .name = "f7" },
        .{ .seq = "\x1b[19~", .name = "f8" },          .{ .seq = "\x1b[20~", .name = "f9" },
        .{ .seq = "\x1b[21~", .name = "f10" },         .{ .seq = "\x1b[23~", .name = "f11" },
        .{ .seq = "\x1b[24~", .name = "f12" },
    };
    std.mem.sort(LegacyEntry, &entries, {}, legacyLessThan);
    break :blk entries;
};

/// O(log n) lookup in the comptime-sorted legacy sequence table.
fn legacyLookup(bytes: []const u8) ?[]const u8 {
    var lo: usize = 0;
    var hi: usize = legacy_entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, bytes, legacy_entries[mid].seq)) {
            .lt => hi = mid,
            .gt => lo = mid + 1,
            .eq => return legacy_entries[mid].name,
        }
    }
    return null;
}

/// Pre-allocated single ASCII printable characters (33-126)
const ASCII_PRINTABLE = blk: {
    var arr: [94][]const u8 = undefined;
    for (0..94) |i| {
        const c: u8 = @intCast(33 + i);
        arr[i] = &[_]u8{c};
    }
    break :blk arr;
};

/// Pre-allocated modifier+letter combinations
const CTRL_LETTERS = [_][]const u8{
    "ctrl+a", "ctrl+b", "ctrl+c", "ctrl+d", "ctrl+e", "ctrl+f", "ctrl+g", "ctrl+h", "ctrl+i",
    "ctrl+j", "ctrl+k", "ctrl+l", "ctrl+m", "ctrl+n", "ctrl+o", "ctrl+p", "ctrl+q", "ctrl+r",
    "ctrl+s", "ctrl+t", "ctrl+u", "ctrl+v", "ctrl+w", "ctrl+x", "ctrl+y", "ctrl+z",
};

const ALT_LETTERS = [_][]const u8{
    "alt+a", "alt+b", "alt+c", "alt+d", "alt+e", "alt+f", "alt+g", "alt+h", "alt+i", "alt+j",
    "alt+k", "alt+l", "alt+m", "alt+n", "alt+o", "alt+p", "alt+q", "alt+r", "alt+s", "alt+t",
    "alt+u", "alt+v", "alt+w", "alt+x", "alt+y", "alt+z",
};

const CTRL_ALT_LETTERS = [_][]const u8{
    "ctrl+alt+a", "ctrl+alt+b", "ctrl+alt+c", "ctrl+alt+d", "ctrl+alt+e", "ctrl+alt+f",
    "ctrl+alt+g", "ctrl+alt+h", "ctrl+alt+i", "ctrl+alt+j", "ctrl+alt+k", "ctrl+alt+l",
    "ctrl+alt+m", "ctrl+alt+n", "ctrl+alt+o", "ctrl+alt+p", "ctrl+alt+q", "ctrl+alt+r",
    "ctrl+alt+s", "ctrl+alt+t", "ctrl+alt+u", "ctrl+alt+v", "ctrl+alt+w", "ctrl+alt+x",
    "ctrl+alt+y", "ctrl+alt+z",
};

const ALT_SHIFT_LETTERS = [_][]const u8{
    "alt+shift+a", "alt+shift+b", "alt+shift+c", "alt+shift+d", "alt+shift+e", "alt+shift+f",
    "alt+shift+g", "alt+shift+h", "alt+shift+i", "alt+shift+j", "alt+shift+k", "alt+shift+l",
    "alt+shift+m", "alt+shift+n", "alt+shift+o", "alt+shift+p", "alt+shift+q", "alt+shift+r",
    "alt+shift+s", "alt+shift+t", "alt+shift+u", "alt+shift+v", "alt+shift+w", "alt+shift+x",
    "alt+shift+y", "alt+shift+z",
};

const LETTERS = [_][]const u8{
    "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "q", "r",
    "s", "t", "u", "v", "w", "x", "y", "z",
};

// =============================================================================
// Public API
// =============================================================================

/// Match Kitty protocol input against a codepoint and modifier mask.
///
/// Returns true when the parsed sequence matches the expected codepoint (or
/// base layout key) and modifier bits.
fn matchesKittySequenceInner(data: []const u8, expected_codepoint: i32, expected_modifier: u32) bool {
    const parsed = parseKittySequenceBytes(data) orelse return false;

    const actual_mod = parsed.modifier & ~LOCK_MASK;
    const expected_mod = expected_modifier & ~LOCK_MASK;
    if (actual_mod != expected_mod) {
        return false;
    }

    if (parsed.codepoint == expected_codepoint) {
        return true;
    }

    // Only fall back to a base-layout key for modified shortcuts whose
    // codepoint is not already a recognized ASCII letter or symbol.
    if (actual_mod != 0) {
        if (parsed.base_layout_key) |base| {
            if (base == expected_codepoint) {
                const cp = parsed.codepoint;
                const is_ascii_letter = std.math.cast(u8, cp) != null and std.ascii.isAlphabetic(@intCast(cp));
                const is_known_symbol = isSymbolKey(cp);
                if (!is_ascii_letter and !is_known_symbol) {
                    return true;
                }
            }
        }
    }

    return false;
}

/// Check if a codepoint corresponds to a known symbol key.
fn isSymbolKey(cp: i32) bool {
    return switch (cp) {
        96, // `
        34, // "
        45, // -
        61, // =
        91, // [
        93, // ]
        92, // \
        59, // ;
        39, // '
        44, // ,
        46, // .
        47, // /
        33, // !
        64, // @
        35, // #
        36, // $
        37, // %
        94, // ^
        38, // &
        42, // *
        40, // (
        41, // )
        95, // _
        43, // +
        124, // |
        126, // ~
        123, // {
        125, // }
        58, // :
        60, // <
        62, // >
        63, // ?
        => true,
        else => false,
    };
}

/// Check if input matches a legacy escape sequence for the given key name.
///
/// Returns true only when the byte sequence maps to the exact key identifier.
fn matchesLegacySequenceInner(data: []const u8, key_name: []const u8) bool {
    const id = legacyLookup(data) orelse return false;
    return std.mem.eql(u8, id, key_name);
}

/// Match input data against a key identifier string.
///
/// Returns true when the bytes represent the specified key with modifiers.
fn matchesKeyInner(bytes: []const u8, key_id: []const u8, kitty_protocol_active: bool) bool {
    const parsed_id = parseKeyId(key_id) orelse return false;
    const key = parsed_id.key;
    const modifier = parsed_id.modifier;

    // ESC-prefixed sequences (terminals with metaSendsEscape / "Use Option as
    // Meta"): \x1b\x1b[...] = Alt + inner-key. Strip the ESC prefix and match
    // the inner sequence against the base key (without alt modifier).
    if (modifier & MOD_ALT != 0 and bytes.len > 2 and bytes[0] == 0x1b and bytes[1] == 0x1b and (bytes[2] == '[' or bytes[2] == 'O')) {
        const inner_modifier = modifier & ~MOD_ALT;
        var inner_buf: [64]u8 = undefined;
        var inner_id: []const u8 = undefined;
        if (inner_modifier == 0) {
            inner_id = key;
        } else {
            var n: usize = 0;
            if (inner_modifier & MOD_SHIFT != 0) {
                @memcpy(inner_buf[n..][0..6], "shift+");
                n += 6;
            }
            if (inner_modifier & MOD_CTRL != 0) {
                @memcpy(inner_buf[n..][0..5], "ctrl+");
                n += 5;
            }
            @memcpy(inner_buf[n..][0..key.len], key);
            n += key.len;
            inner_id = inner_buf[0..n];
        }
        return matchesKeyInner(bytes[1..], inner_id, true);
    }

    // Parse Kitty once (avoid repeated parsing in branches).
    const kitty_parsed = parseKittySequenceBytes(bytes);
    // Parse modifyOtherKeys once.
    const mok = parseModifyOtherKeys(bytes);

    // Named keys (case-insensitive)
    if (std.ascii.eqlIgnoreCase(key, "escape") or std.ascii.eqlIgnoreCase(key, "esc")) {
        if (modifier != 0) {
            return false;
        }
        return std.mem.eql(u8, bytes, "\x1b") or kittyMatches(kitty_parsed, CP_ESCAPE, 0);
    }

    if (std.ascii.eqlIgnoreCase(key, "space")) {
        // legacy ctrl+space
        if (modifier == MOD_CTRL and std.mem.eql(u8, bytes, "\x00")) {
            return true;
        }
        // legacy alt+space (only reliable when not disambiguated)
        if (modifier == MOD_ALT and !kitty_protocol_active and std.mem.eql(u8, bytes, "\x1b ")) {
            return true;
        }

        if (modifier == 0) {
            return std.mem.eql(u8, bytes, " ") or kittyMatches(kitty_parsed, CP_SPACE, 0);
        }
        return kittyMatches(kitty_parsed, CP_SPACE, modifier) or mokMatches(mok, CP_SPACE, modifier);
    }

    if (std.ascii.eqlIgnoreCase(key, "tab")) {
        // shift+tab classic
        if (modifier == MOD_SHIFT) {
            return std.mem.eql(u8, bytes, "\x1b[Z") or kittyMatches(kitty_parsed, CP_TAB, MOD_SHIFT) or mokMatches(mok, CP_TAB, MOD_SHIFT);
        }

        // alt+tab stays ESC+TAB in many legacy/kitty-disambiguate scenarios.
        if (modifier == MOD_ALT and std.mem.eql(u8, bytes, "\x1b\t")) {
            return true;
        }

        // plain tab (treat LF/CR elsewhere)
        if (modifier == 0) {
            return std.mem.eql(u8, bytes, "\t") or kittyMatches(kitty_parsed, CP_TAB, 0);
        }

        // ctrl+tab etc are only distinguishable in enhanced modes (CSI-u /
        // modifyOtherKeys)
        return kittyMatches(kitty_parsed, CP_TAB, modifier) or mokMatches(mok, CP_TAB, modifier);
    }

    if (std.ascii.eqlIgnoreCase(key, "enter") or std.ascii.eqlIgnoreCase(key, "return")) {
        // alt+enter is commonly ESC + CR/LF even when kitty disambiguation is
        // on (Enter is an exception).
        if (modifier == MOD_ALT and (std.mem.eql(u8, bytes, "\x1b\r") or std.mem.eql(u8, bytes, "\x1b\n"))) {
            return true;
        }

        // unmodified enter
        if (modifier == 0) {
            return std.mem.eql(u8, bytes, "\r") or std.mem.eql(u8, bytes, "\n") or std.mem.eql(u8, bytes, "\x1bOM") or
                kittyMatches(kitty_parsed, CP_ENTER, 0) or kittyMatches(kitty_parsed, CP_KP_ENTER, 0);
        }

        // modified enter is only reliably representable when encoded (CSI-u /
        // modifyOtherKeys)
        return kittyMatches(kitty_parsed, CP_ENTER, modifier) or
            kittyMatches(kitty_parsed, CP_KP_ENTER, modifier) or
            mokMatches(mok, CP_ENTER, modifier) or mokMatches(mok, CP_KP_ENTER, modifier);
    }

    if (std.ascii.eqlIgnoreCase(key, "backspace")) {
        // alt+backspace is commonly ESC + (DEL or BS) even in kitty
        // disambiguate mode (Backspace is an exception).
        if (modifier == MOD_ALT) {
            return std.mem.eql(u8, bytes, "\x1b\x7f") or std.mem.eql(u8, bytes, "\x1b\x08") or
                kittyMatches(kitty_parsed, CP_BACKSPACE, MOD_ALT) or mokMatches(mok, CP_BACKSPACE, MOD_ALT);
        }

        if (modifier == 0) {
            return std.mem.eql(u8, bytes, "\x7f") or std.mem.eql(u8, bytes, "\x08") or kittyMatches(kitty_parsed, CP_BACKSPACE, 0);
        }

        return kittyMatches(kitty_parsed, CP_BACKSPACE, modifier) or mokMatches(mok, CP_BACKSPACE, modifier);
    }

    if (std.ascii.eqlIgnoreCase(key, "insert")) {
        if (modifier == 0) {
            return matchesLegacyKey(bytes, "insert") or kittyMatches(kitty_parsed, FUNC_INSERT, 0);
        }
        return matchesLegacyModifierSequence(bytes, "insert", modifier) or kittyMatches(kitty_parsed, FUNC_INSERT, modifier);
    }

    if (std.ascii.eqlIgnoreCase(key, "delete")) {
        if (modifier == 0) {
            return matchesLegacyKey(bytes, "delete") or kittyMatches(kitty_parsed, FUNC_DELETE, 0);
        }
        return matchesLegacyModifierSequence(bytes, "delete", modifier) or kittyMatches(kitty_parsed, FUNC_DELETE, modifier);
    }

    if (std.ascii.eqlIgnoreCase(key, "clear")) {
        if (modifier == 0) {
            return matchesLegacyKey(bytes, "clear") or kittyMatches(kitty_parsed, FUNC_CLEAR, 0);
        }
        return matchesLegacyModifierSequence(bytes, "clear", modifier) or kittyMatches(kitty_parsed, FUNC_CLEAR, modifier);
    }

    if (std.ascii.eqlIgnoreCase(key, "home")) {
        if (modifier == 0) {
            return matchesLegacyKey(bytes, "home") or kittyMatches(kitty_parsed, FUNC_HOME, 0);
        }
        return matchesLegacyModifierSequence(bytes, "home", modifier) or kittyMatches(kitty_parsed, FUNC_HOME, modifier);
    }

    if (std.ascii.eqlIgnoreCase(key, "end")) {
        if (modifier == 0) {
            return matchesLegacyKey(bytes, "end") or kittyMatches(kitty_parsed, FUNC_END, 0);
        }
        return matchesLegacyModifierSequence(bytes, "end", modifier) or kittyMatches(kitty_parsed, FUNC_END, modifier);
    }

    if (std.ascii.eqlIgnoreCase(key, "pageup")) {
        if (modifier == 0) {
            return matchesLegacyKey(bytes, "pageUp") or kittyMatches(kitty_parsed, FUNC_PAGE_UP, 0);
        }
        return matchesLegacyModifierSequence(bytes, "pageUp", modifier) or kittyMatches(kitty_parsed, FUNC_PAGE_UP, modifier);
    }

    if (std.ascii.eqlIgnoreCase(key, "pagedown")) {
        if (modifier == 0) {
            return matchesLegacyKey(bytes, "pageDown") or kittyMatches(kitty_parsed, FUNC_PAGE_DOWN, 0);
        }
        return matchesLegacyModifierSequence(bytes, "pageDown", modifier) or kittyMatches(kitty_parsed, FUNC_PAGE_DOWN, modifier);
    }

    if (std.ascii.eqlIgnoreCase(key, "up")) {
        if (modifier == MOD_ALT) {
            return kittyMatches(kitty_parsed, ARROW_UP, MOD_ALT);
        }
        if (modifier == 0) {
            return matchesLegacyKey(bytes, "up") or kittyMatches(kitty_parsed, ARROW_UP, 0);
        }
        return matchesLegacyModifierSequence(bytes, "up", modifier) or kittyMatches(kitty_parsed, ARROW_UP, modifier);
    }

    if (std.ascii.eqlIgnoreCase(key, "down")) {
        if (modifier == MOD_ALT) {
            return kittyMatches(kitty_parsed, ARROW_DOWN, MOD_ALT);
        }
        if (modifier == 0) {
            return matchesLegacyKey(bytes, "down") or kittyMatches(kitty_parsed, ARROW_DOWN, 0);
        }
        return matchesLegacyModifierSequence(bytes, "down", modifier) or kittyMatches(kitty_parsed, ARROW_DOWN, modifier);
    }

    if (std.ascii.eqlIgnoreCase(key, "left")) {
        if (modifier == MOD_ALT) {
            return std.mem.eql(u8, bytes, "\x1b[1;3D") or
                (!kitty_protocol_active and std.mem.eql(u8, bytes, "\x1bB")) or
                kittyMatches(kitty_parsed, ARROW_LEFT, MOD_ALT);
        }
        if (modifier == MOD_CTRL) {
            return std.mem.eql(u8, bytes, "\x1b[1;5D") or
                matchesLegacyModifierSequence(bytes, "left", MOD_CTRL) or
                kittyMatches(kitty_parsed, ARROW_LEFT, MOD_CTRL);
        }
        if (modifier == 0) {
            return matchesLegacyKey(bytes, "left") or kittyMatches(kitty_parsed, ARROW_LEFT, 0);
        }
        return matchesLegacyModifierSequence(bytes, "left", modifier) or kittyMatches(kitty_parsed, ARROW_LEFT, modifier);
    }

    if (std.ascii.eqlIgnoreCase(key, "right")) {
        if (modifier == MOD_ALT) {
            return std.mem.eql(u8, bytes, "\x1b[1;3C") or
                (!kitty_protocol_active and std.mem.eql(u8, bytes, "\x1bF")) or
                kittyMatches(kitty_parsed, ARROW_RIGHT, MOD_ALT);
        }
        if (modifier == MOD_CTRL) {
            return std.mem.eql(u8, bytes, "\x1b[1;5C") or
                matchesLegacyModifierSequence(bytes, "right", MOD_CTRL) or
                kittyMatches(kitty_parsed, ARROW_RIGHT, MOD_CTRL);
        }
        if (modifier == 0) {
            return matchesLegacyKey(bytes, "right") or kittyMatches(kitty_parsed, ARROW_RIGHT, 0);
        }
        return matchesLegacyModifierSequence(bytes, "right", modifier) or kittyMatches(kitty_parsed, ARROW_RIGHT, modifier);
    }

    // Function keys (now allow modifiers via CSI forms too)
    var f_code: ?i32 = null;
    if (key.len == 2 and (key[0] == 'f' or key[0] == 'F') and key[1] >= '1' and key[1] <= '9') {
        f_code = FUNC_F1 + @as(i32, @intCast(key[1] - '1'));
    } else if (key.len == 3 and (key[0] == 'f' or key[0] == 'F')) {
        if (std.mem.eql(u8, key[1..], "10")) {
            f_code = FUNC_F10;
        } else if (std.mem.eql(u8, key[1..], "11")) {
            f_code = FUNC_F11;
        } else if (std.mem.eql(u8, key[1..], "12")) {
            f_code = FUNC_F12;
        }
    }

    if (f_code) |cp| {
        if (modifier == 0) {
            return matchesLegacyKey(bytes, key);
        }
        return kittyMatches(kitty_parsed, cp, modifier);
    }

    // Single-character keys: accept any ASCII graphic char (0x21..=0x7E).
    if (key.len == 1) {
        var ch = key[0];
        if (ch < 0x21 or ch > 0x7E) {
            return false;
        }

        ch = std.ascii.toLower(ch);
        const codepoint: i32 = ch;
        const is_letter = std.ascii.isLower(ch);

        // Legacy ctrl+alt+letter is ESC followed by the control character.
        if (modifier == (MOD_CTRL | MOD_ALT) and is_letter) {
            const ctrl_char = rawCtrlChar(ch);
            if (bytes.len == 2 and bytes[0] == 0x1b and bytes[1] == ctrl_char and !isNamedKeyLegacyByte(ctrl_char)) {
                return true;
            }
        }

        // alt+letter can remain ESC+letter inside tmux/Kitty mixed modes.
        if (modifier == MOD_ALT and is_letter and bytes.len == 2 and bytes[0] == 0x1b and bytes[1] == ch) {
            return true;
        }

        // alt+shift+letter can remain ESC+UPPERCASE inside tmux/Kitty mixed modes.
        if (modifier == (MOD_ALT | MOD_SHIFT) and is_letter and bytes.len == 2 and bytes[0] == 0x1b and bytes[1] == std.ascii.toUpper(ch)) {
            return true;
        }

        // ctrl+key
        if (modifier == MOD_CTRL) {
            if (is_letter) {
                const raw = rawCtrlChar(ch);
                if (bytes.len == 1 and bytes[0] == raw and !isNamedKeyLegacyByte(raw)) {
                    return true;
                }
                return mokMatches(mok, codepoint, MOD_CTRL) or kittyMatches(kitty_parsed, codepoint, MOD_CTRL);
            }

            // ctrl+symbol legacy mapping (layout dependent).
            if (ctrlSymbolToByte(ch)) |legacy_ctrl| {
                if (bytes.len == 1 and bytes[0] == legacy_ctrl and !isNamedKeyLegacyByte(legacy_ctrl)) {
                    return true;
                }
            }

            return mokMatches(mok, codepoint, MOD_CTRL) or kittyMatches(kitty_parsed, codepoint, MOD_CTRL);
        }

        // ctrl+shift
        if (modifier == (MOD_CTRL | MOD_SHIFT)) {
            return kittyMatches(kitty_parsed, codepoint, MOD_SHIFT + MOD_CTRL) or
                mokMatches(mok, codepoint, MOD_SHIFT + MOD_CTRL);
        }

        // shift+key (letters can match uppercase in plain legacy mode)
        if (modifier == MOD_SHIFT) {
            if (is_letter and bytes.len == 1 and bytes[0] == std.ascii.toUpper(ch)) {
                return true;
            }
            return kittyMatches(kitty_parsed, codepoint, MOD_SHIFT) or mokMatches(mok, codepoint, MOD_SHIFT);
        }

        // other modifier combinations
        if (modifier != 0) {
            return kittyMatches(kitty_parsed, codepoint, modifier) or mokMatches(mok, codepoint, modifier);
        }

        // plain key
        return (bytes.len == 1 and bytes[0] == ch) or kittyMatches(kitty_parsed, codepoint, 0);
    }

    return false;
}

/// Check if bytes match a legacy key sequence
fn matchesLegacyKey(bytes: []const u8, key: []const u8) bool {
    const id = legacyLookup(bytes) orelse return false;
    return std.mem.eql(u8, id, key);
}

/// Check if bytes match a legacy modifier sequence (shift/ctrl variants)
fn matchesLegacyModifierSequence(bytes: []const u8, key: []const u8, modifier: u32) bool {
    if (modifier == MOD_SHIFT) {
        const expected = legacyShiftName(key) orelse return false;
        const id = legacyLookup(bytes) orelse return false;
        return std.mem.eql(u8, id, expected);
    } else if (modifier == MOD_CTRL) {
        const expected = legacyCtrlName(key) orelse return false;
        const id = legacyLookup(bytes) orelse return false;
        return std.mem.eql(u8, id, expected);
    }
    return false;
}

fn legacyShiftName(key: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, key, "up")) return "shift+up";
    if (std.mem.eql(u8, key, "down")) return "shift+down";
    if (std.mem.eql(u8, key, "right")) return "shift+right";
    if (std.mem.eql(u8, key, "left")) return "shift+left";
    if (std.mem.eql(u8, key, "clear")) return "shift+clear";
    if (std.mem.eql(u8, key, "insert")) return "shift+insert";
    if (std.mem.eql(u8, key, "delete")) return "shift+delete";
    if (std.mem.eql(u8, key, "pageUp")) return "shift+pageUp";
    if (std.mem.eql(u8, key, "pageDown")) return "shift+pageDown";
    if (std.mem.eql(u8, key, "home")) return "shift+home";
    if (std.mem.eql(u8, key, "end")) return "shift+end";
    return null;
}

fn legacyCtrlName(key: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, key, "up")) return "ctrl+up";
    if (std.mem.eql(u8, key, "down")) return "ctrl+down";
    if (std.mem.eql(u8, key, "right")) return "ctrl+right";
    if (std.mem.eql(u8, key, "left")) return "ctrl+left";
    if (std.mem.eql(u8, key, "clear")) return "ctrl+clear";
    if (std.mem.eql(u8, key, "insert")) return "ctrl+insert";
    if (std.mem.eql(u8, key, "delete")) return "ctrl+delete";
    if (std.mem.eql(u8, key, "pageUp")) return "ctrl+pageUp";
    if (std.mem.eql(u8, key, "pageDown")) return "ctrl+pageDown";
    if (std.mem.eql(u8, key, "home")) return "ctrl+home";
    if (std.mem.eql(u8, key, "end")) return "ctrl+end";
    return null;
}

// =============================================================================
// Core Parsing
// =============================================================================

/// Parse terminal input and return a normalized key identifier (e.g.
/// "escape" or "ctrl+c"), or null if unrecognized. Assembled names are
/// written into `buf`; static names are returned directly.
fn parseKeyInner(bytes: []const u8, kitty_protocol_active: bool, buf: *[64]u8) ?[]const u8 {
    // Fast path: single byte (most common for typing)
    if (bytes.len == 1) {
        return parseSingleByte(bytes[0]);
    }

    // All escape sequences start with ESC
    if (bytes.len == 0 or bytes[0] != 0x1b) {
        return null;
    }

    // Two-byte ESC sequences are legacy Meta/Alt keypresses.
    if (bytes.len == 2) {
        if (parseEscPair(bytes[1], kitty_protocol_active)) |key| {
            return key;
        }
    }

    // Binary search in the legacy sequence table
    if (legacyLookup(bytes)) |key_id| {
        return key_id;
    }

    // xterm modifyOtherKeys (CSI 27;...;...~)
    if (parseModifyOtherKeys(bytes)) |mok_res| {
        const key_name = formatKeyName(mok_res.keycode) orelse return null;
        if (mok_res.mod == 0) {
            return key_name;
        }
        return formatWithMods(mok_res.mod & ~LOCK_MASK, key_name, buf);
    }

    // Try Kitty protocol sequences (including enhanced CSI-u with optional
    // text field)
    if (parseKittySequenceBytes(bytes)) |parsed| {
        if (parsed.event_type == 3) {
            return null;
        }
        return formatKittyKey(&parsed, buf);
    }

    // ESC-prefixed sequences (terminals with metaSendsEscape / "Use Option as
    // Meta"): \x1b + inner-sequence = Alt modifier on that key.
    if (bytes.len > 2 and bytes[0] == 0x1b and bytes[1] == 0x1b and (bytes[2] == '[' or bytes[2] == 'O')) {
        if (parseKeyInner(bytes[1..], true, buf)) |inner_key| {
            return formatAlt(inner_key, buf);
        }
    }

    // Fixed CSI / SS3 sequences not covered by LEGACY_SEQUENCES
    if (std.mem.eql(u8, bytes, "\x1b[Z")) return "shift+tab";
    if (std.mem.eql(u8, bytes, "\x1bOM")) return "enter"; // keypad enter (SS3 M)
    return null;
}

fn parseSingleByte(code: u8) ?[]const u8 {
    return switch (code) {
        0x1b => "escape",
        '\t' => "tab",
        '\r', '\n' => "enter",
        0x00 => "ctrl+space",
        ' ' => "space",
        0x7f, 0x08 => "backspace",
        28 => "ctrl+\\",
        29 => "ctrl+]",
        30 => "ctrl+^",
        31 => "ctrl+_",
        // 1..=26 in Rust minus the named-key bytes 8 (BS), 9 (tab), 10 (LF)
        // and 13 (CR), which the earlier arms resolve to backspace/tab/enter.
        1...7, 11, 12, 14...26 => CTRL_LETTERS[code - 1],
        'a'...'z' => LETTERS[code - 'a'],
        // 33..=126 in Rust minus letters (97-122), which the arm above owns.
        33...96, 123...126 => ASCII_PRINTABLE[code - 33],
        else => null,
    };
}

fn parseEscPair(code: u8, kitty_protocol_active: bool) ?[]const u8 {
    // These remain ESC-prefixed even in kitty "disambiguate" mode in many
    // terminals.
    switch (code) {
        0x7f, 0x08 => return "alt+backspace",
        '\r', '\n' => return "alt+enter",
        '\t' => return "alt+tab",
        else => {},
    }

    // Historical cursor-key aliases used by some legacy terminals. Keep them
    // in legacy mode only.
    if (!kitty_protocol_active) {
        switch (code) {
            ' ' => return "alt+space",
            'B' => return "alt+left",
            'F' => return "alt+right",
            else => {},
        }
    }

    return switch (code) {
        // 1..=26 in Rust minus the named-key bytes 8 (BS), 9 (tab), 10 (LF)
        // and 13 (CR), which the earlier arms resolve to alt+backspace /
        // alt+tab / alt+enter.
        1...7, 11, 12, 14...26 => CTRL_ALT_LETTERS[code - 1],
        'a'...'z' => ALT_LETTERS[code - 'a'],
        'A'...'Z' => ALT_SHIFT_LETTERS[code - 'A'],
        else => null,
    };
}

// =============================================================================
// Key Matching helpers
// =============================================================================

const ParsedKeyId = struct {
    key: []const u8,
    modifier: u32,
};

fn parseKeyId(key_id: []const u8) ?ParsedKeyId {
    const s = std.mem.trim(u8, key_id, &std.ascii.whitespace);
    if (s.len == 0) {
        return null;
    }

    // Support plus key as "++" or "ctrl++" etc.
    // In this case the trailing "++" means: delimiter '+' + key '+'
    var prefix: []const u8 = s;
    var forced_key_plus = false;
    if (std.mem.eql(u8, s, "+")) {
        prefix = "";
        forced_key_plus = true;
    } else if (std.mem.endsWith(u8, s, "++")) {
        prefix = s[0 .. s.len - 2];
        forced_key_plus = true;
    }

    var modifier: u32 = 0;
    var key: ?[]const u8 = if (forced_key_plus) "+" else null;

    var it = std.mem.splitScalar(u8, prefix, '+');
    while (it.next()) |part_raw| {
        const p = std.mem.trim(u8, part_raw, &std.ascii.whitespace);
        if (p.len == 0) continue;

        if (std.ascii.eqlIgnoreCase(p, "ctrl")) {
            modifier |= MOD_CTRL;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(p, "shift")) {
            modifier |= MOD_SHIFT;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(p, "super")) {
            modifier |= MOD_SUPER;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(p, "alt")) {
            modifier |= MOD_ALT;
            continue;
        }

        // Treat this as the key token (last non-modifier wins)
        key = p;
    }

    var k = key orelse return null;
    // Optional aliases
    if (std.ascii.eqlIgnoreCase(k, "plus")) {
        k = "+";
    } else if (std.ascii.eqlIgnoreCase(k, "esc")) {
        k = "esc";
    }

    return .{ .key = k, .modifier = modifier };
}

fn rawCtrlChar(letter: u8) u8 {
    return (std.ascii.toLower(letter) - 'a') + 1;
}

/// Control bytes that legacy terminals send for named keys (Backspace, Tab,
/// LF, CR/Enter, Escape, DEL).
fn isNamedKeyLegacyByte(b: u8) bool {
    return switch (b) {
        0x08, 0x09, 0x0a, 0x0d, 0x1b, 0x7f => true,
        else => false,
    };
}

/// CTRL+symbol legacy mappings
fn ctrlSymbolToByte(symbol: u8) ?u8 {
    return switch (symbol) {
        '@', '[', '\\', ']', '^', '_' => symbol - 0x40,
        '-' => 0x1f,
        else => null,
    };
}

/// Parse xterm "modifyOtherKeys" format:
///   CSI 27 ; modifiers ; keycode ~
/// Some implementations omit the trailing '~':
///   CSI 27 ; modifiers ; keycode
fn parseModifyOtherKeys(bytes: []const u8) ?Mok {
    if (bytes.len < 7 or !std.mem.startsWith(u8, bytes, "\x1b[27;")) {
        return null;
    }

    var end = bytes.len;
    if (bytes[bytes.len - 1] == '~') {
        end -= 1;
    }
    if (end <= 5) {
        return null;
    }

    var idx: usize = 5; // after "\x1b[27;"
    const mod_digits = parseDigits(bytes, idx, end) orelse return null;
    const mod_value = mod_digits.value;
    idx = mod_digits.next;

    if (idx >= end or bytes[idx] != ';') {
        return null;
    }
    idx += 1;

    const key_digits = parseDigits(bytes, idx, end) orelse return null;
    const keycode_u32 = key_digits.value;
    idx = key_digits.next;

    if (idx != end or mod_value == 0) {
        return null;
    }

    const modifier = mod_value - 1;
    const keycode = std.math.cast(i32, keycode_u32) orelse return null;
    return .{ .mod = modifier, .keycode = keycode };
}

/// kitty parse match helper: match a parsed kitty sequence against a
/// codepoint and modifier mask, applying keypad/text normalization.
fn kittyMatches(parsed: ?ParsedKittySequence, codepoint: i32, m: u32) bool {
    const p = parsed orelse return false;
    if (p.event_type == 3) {
        return false;
    }
    const actual_mod = p.modifier & ~LOCK_MASK;
    const expected_mod = m & ~LOCK_MASK;
    if (actual_mod != expected_mod) {
        return false;
    }
    var parsed_codepoint = p.codepoint;
    var parsed_base = p.base_layout_key;
    if (p.text_codepoint == null) {
        if (keypadOperatorTextCodepoint(parsed_codepoint)) |text_codepoint| {
            parsed_codepoint = text_codepoint;
            parsed_base = null;
        } else if (actual_mod == 0) {
            if (keypadNumLockTextCodepoint(parsed_codepoint)) |text_codepoint| {
                parsed_codepoint = text_codepoint;
                parsed_base = null;
            } else if (p.modifier & MOD_NUM_LOCK != 0) {
                if (mapKeypadNav(parsed_codepoint)) |mapped| {
                    parsed_codepoint = mapped;
                }
                if (parsed_base) |base| {
                    if (mapKeypadNav(base)) |mapped| {
                        parsed_base = mapped;
                    }
                }
            }
        } else {
            if (mapKeypadNav(parsed_codepoint)) |mapped| {
                parsed_codepoint = mapped;
            }
            if (parsed_base) |base| {
                if (mapKeypadNav(base)) |mapped| {
                    parsed_base = mapped;
                }
            }
        }
    }
    if (parsed_codepoint == codepoint) {
        return true;
    }
    if (actual_mod != 0) {
        if (parsed_base) |base| {
            if (base == codepoint) {
                const is_ascii_letter = std.math.cast(u8, parsed_codepoint) != null and std.ascii.isAlphabetic(@intCast(parsed_codepoint));
                const is_known_symbol = isSymbolKey(parsed_codepoint);
                if (!is_ascii_letter and !is_known_symbol) {
                    return true;
                }
            }
        }
    }
    return false;
}

fn mokMatches(mok: ?Mok, keycode: i32, m: u32) bool {
    const mm = mok orelse return false;
    return mm.keycode == keycode and mm.mod == m;
}

// =============================================================================
// Kitty Protocol Parsing
// =============================================================================

fn parseKittySequenceBytes(bytes: []const u8) ?ParsedKittySequence {
    if (bytes.len < 4 or bytes[0] != 0x1b or bytes[1] != '[') {
        return null;
    }

    return switch (bytes[bytes.len - 1]) {
        'u' => parseCsiU(bytes),
        '~' => parseFunctional(bytes),
        // CSI 1;mod <letter>
        'A', 'B', 'C', 'D', 'E', 'F', 'H', 'P', 'Q', 'R', 'S' => parseCsi1Letter(bytes),
        else => null,
    };
}

fn parseCsiU(bytes: []const u8) ?ParsedKittySequence {
    const end = bytes.len - 1; // index of 'u'
    var idx: usize = 2;

    // unicode-key-code
    const cp_digits = parseDigits(bytes, idx, end) orelse return null;
    const codepoint = std.math.cast(i32, cp_digits.value) orelse return null;
    idx = cp_digits.next;

    // :alternate-key-codes (shifted[:base_layout])
    var shifted_key: ?i32 = null;
    var base_layout_key: ?i32 = null;
    if (idx < end and bytes[idx] == ':') {
        idx += 1;

        const shifted = parseOptionalDigits(bytes, idx, end);
        if (shifted.value) |v| {
            shifted_key = std.math.cast(i32, v);
        }
        idx = shifted.next;

        if (idx < end and bytes[idx] == ':') {
            idx += 1;
            const base = parseDigits(bytes, idx, end) orelse return null;
            base_layout_key = std.math.cast(i32, base.value) orelse return null;
            idx = base.next;
        }
    }

    // ;modifiers:event-type   (modifiers field may be omitted OR empty if
    // followed by ;text)
    var mod_value: u32 = 1;
    var event_type: ?u32 = null;

    if (idx < end and bytes[idx] == ';') {
        idx += 1;

        // modifiers digits may be absent (e.g. CSI 0;;229u)
        if (idx < end and std.ascii.isDigit(bytes[idx])) {
            const v = parseDigits(bytes, idx, end) orelse return null;
            mod_value = v.value;
            idx = v.next;
        } else {
            mod_value = 1;
        }

        // :event-type (allow even if modifiers were empty -> treat as
        // modifiers=1)
        if (idx < end and bytes[idx] == ':') {
            idx += 1;
            const ev = parseDigits(bytes, idx, end) orelse return null;
            event_type = ev.value;
            idx = ev.next;
        }
    }

    // ;text-as-codepoints (optional, may be empty)
    var text_codepoint: ?i32 = null;
    var text_count: u32 = 0;
    if (idx < end and bytes[idx] == ';') {
        idx += 1;
        // validate "digits(:digits)*" but allow empty and ignore values
        while (idx < end) {
            if (bytes[idx] == ':') {
                idx += 1;
                continue;
            }
            const tcp = parseDigits(bytes, idx, end) orelse return null;
            text_count += 1;
            if (text_count == 1) {
                if (tcp.value >= 32) {
                    if (std.math.cast(i32, tcp.value)) |cp_i32| {
                        if (isValidUnicodeScalar(tcp.value)) {
                            text_codepoint = cp_i32;
                        }
                    }
                }
            } else {
                text_codepoint = null;
            }
            idx = tcp.next;
            if (idx < end and bytes[idx] == ':') {
                idx += 1;
            }
        }
    }

    if (idx != end or mod_value == 0) {
        return null;
    }

    return .{
        .codepoint = codepoint,
        .shifted_key = shifted_key,
        .base_layout_key = base_layout_key,
        .text_codepoint = text_codepoint,
        .modifier = mod_value - 1,
        .event_type = event_type,
    };
}

fn parseCsi1Letter(bytes: []const u8) ?ParsedKittySequence {
    if (!std.mem.startsWith(u8, bytes, "\x1b[1;")) {
        return null;
    }

    const end = bytes.len;
    var idx: usize = 4;
    const mv = parseDigits(bytes, idx, end) orelse return null;
    const mod_value = mv.value;
    idx = mv.next;

    var event_type: ?u32 = null;
    if (idx < end and bytes[idx] == ':') {
        idx += 1;
        const ev = parseDigits(bytes, idx, end) orelse return null;
        event_type = ev.value;
        idx = ev.next;
    }

    if (idx + 1 != end or mod_value == 0) {
        return null;
    }

    const codepoint: i32 = switch (bytes[idx]) {
        'A' => ARROW_UP,
        'B' => ARROW_DOWN,
        'C' => ARROW_RIGHT,
        'D' => ARROW_LEFT,
        'H' => FUNC_HOME,
        'F' => FUNC_END,
        'E' => FUNC_CLEAR,
        'P' => FUNC_F1,
        'Q' => FUNC_F2,
        'R' => FUNC_F3,
        'S' => FUNC_F4,
        else => return null,
    };

    return .{
        .codepoint = codepoint,
        .shifted_key = null,
        .base_layout_key = null,
        .text_codepoint = null,
        .modifier = mod_value - 1,
        .event_type = event_type,
    };
}

fn parseFunctional(bytes: []const u8) ?ParsedKittySequence {
    const end = bytes.len - 1; // index of '~'
    var idx: usize = 2;
    const kn = parseDigits(bytes, idx, end) orelse return null;
    const key_num = kn.value;
    idx = kn.next;

    var mod_value: u32 = 1;
    if (idx < end and bytes[idx] == ';') {
        idx += 1;
        const v = parseDigits(bytes, idx, end) orelse return null;
        mod_value = v.value;
        idx = v.next;
    }

    var event_type: ?u32 = null;
    if (idx < end and bytes[idx] == ':') {
        idx += 1;
        const ev = parseDigits(bytes, idx, end) orelse return null;
        event_type = ev.value;
        idx = ev.next;
    }

    if (idx != end or mod_value == 0) {
        return null;
    }

    const codepoint: i32 = switch (key_num) {
        // Common functional keys
        2 => FUNC_INSERT,
        3 => FUNC_DELETE,
        5 => FUNC_PAGE_UP,
        6 => FUNC_PAGE_DOWN,

        // Home/End variants
        1, 7 => FUNC_HOME,
        4, 8 => FUNC_END,

        // Function keys (terminfo-style)
        11 => FUNC_F1,
        12 => FUNC_F2,
        13 => FUNC_F3,
        14 => FUNC_F4,
        15 => FUNC_F5,
        17 => FUNC_F6,
        18 => FUNC_F7,
        19 => FUNC_F8,
        20 => FUNC_F9,
        21 => FUNC_F10,
        23 => FUNC_F11,
        24 => FUNC_F12,

        else => return null,
    };

    return .{
        .codepoint = codepoint,
        .shifted_key = null,
        .base_layout_key = null,
        .text_codepoint = null,
        .modifier = mod_value - 1,
        .event_type = event_type,
    };
}

// =============================================================================
// Formatting
// =============================================================================

fn formatKittyKey(parsed: *const ParsedKittySequence, buf: *[64]u8) ?[]const u8 {
    const effective_mod = parsed.modifier & ~LOCK_MASK;
    if (effective_mod & ~(MOD_SHIFT | MOD_CTRL | MOD_ALT | MOD_SUPER) != 0) {
        return null;
    }
    var effective_codepoint: i32 = undefined;
    if (keypadOperatorTextCodepoint(parsed.codepoint)) |text_codepoint| {
        effective_codepoint = text_codepoint;
    } else {
        const cp = parsed.codepoint;
        const is_ascii_letter = std.math.cast(u8, cp) != null and std.ascii.isAlphabetic(@intCast(cp));
        const is_known_symbol = isSymbolKey(cp);
        if (effective_mod == 0 or is_ascii_letter or is_known_symbol) {
            effective_codepoint = cp;
        } else {
            effective_codepoint = parsed.base_layout_key orelse cp;
        }
    }

    if (effective_mod == 0) {
        if (parsed.text_codepoint) |text_codepoint| {
            if (formatKeyName(text_codepoint)) |key_name| {
                return key_name;
            }
        }
        if (keypadNumLockTextCodepoint(parsed.codepoint)) |text_codepoint| {
            if (formatKeyName(text_codepoint)) |key_name| {
                return key_name;
            }
        }
        return formatKeyName(effective_codepoint);
    }

    const key_name = formatKeyName(effective_codepoint) orelse return null;
    return formatWithMods(effective_mod, key_name, buf);
}

fn formatKeyName(codepoint: i32) ?[]const u8 {
    return switch (codepoint) {
        CP_ESCAPE => "escape",
        CP_TAB => "tab",
        CP_ENTER, CP_KP_ENTER => "enter",
        CP_SPACE => "space",
        CP_BACKSPACE => "backspace",
        CP_KP_0 => "insert",
        CP_KP_1 => "end",
        CP_KP_2 => "down",
        CP_KP_3 => "pageDown",
        CP_KP_4 => "left",
        CP_KP_5 => "clear",
        CP_KP_6 => "right",
        CP_KP_7 => "home",
        CP_KP_8 => "up",
        CP_KP_9 => "pageUp",
        CP_KP_DECIMAL => "delete",

        FUNC_DELETE => "delete",
        FUNC_INSERT => "insert",
        FUNC_HOME => "home",
        FUNC_END => "end",
        FUNC_PAGE_UP => "pageUp",
        FUNC_PAGE_DOWN => "pageDown",
        FUNC_CLEAR => "clear",

        ARROW_UP => "up",
        ARROW_DOWN => "down",
        ARROW_LEFT => "left",
        ARROW_RIGHT => "right",

        FUNC_F1 => "f1",
        FUNC_F2 => "f2",
        FUNC_F3 => "f3",
        FUNC_F4 => "f4",
        FUNC_F5 => "f5",
        FUNC_F6 => "f6",
        FUNC_F7 => "f7",
        FUNC_F8 => "f8",
        FUNC_F9 => "f9",
        FUNC_F10 => "f10",
        FUNC_F11 => "f11",
        FUNC_F12 => "f12",

        // Any printable ASCII can be represented without allocation via the
        // static table.
        33...126 => ASCII_PRINTABLE[@intCast(codepoint - 33)],
        else => null,
    };
}

fn formatWithMods(mods: u32, key_name: []const u8, buf: *[64]u8) []const u8 {
    var n: usize = 0;
    if (mods & MOD_SHIFT != 0) {
        @memcpy(buf[n..][0..6], "shift+");
        n += 6;
    }
    if (mods & MOD_CTRL != 0) {
        @memcpy(buf[n..][0..5], "ctrl+");
        n += 5;
    }
    if (mods & MOD_ALT != 0) {
        @memcpy(buf[n..][0..4], "alt+");
        n += 4;
    }
    if (mods & MOD_SUPER != 0) {
        @memcpy(buf[n..][0..6], "super+");
        n += 6;
    }
    @memcpy(buf[n..][0..key_name.len], key_name);
    n += key_name.len;
    return buf[0..n];
}

/// Prepend "alt+" to an inner key name. `inner` may alias `buf` (assembled
/// names from a recursive parse); shifted up with a backward copy in that
/// case.
fn formatAlt(inner: []const u8, buf: *[64]u8) []const u8 {
    if (@intFromPtr(inner.ptr) == @intFromPtr(buf)) {
        std.mem.copyBackwards(u8, buf[4 .. 4 + inner.len], inner);
    } else {
        @memcpy(buf[4 .. 4 + inner.len], inner);
    }
    @memcpy(buf[0..4], "alt+");
    return buf[0 .. 4 + inner.len];
}

// =============================================================================
// Digit Parsing Helpers
// =============================================================================

const Digits = struct { value: u32, next: usize };

fn parseDigits(bytes: []const u8, start: usize, end: usize) ?Digits {
    if (start >= end or !std.ascii.isDigit(bytes[start])) {
        return null;
    }

    var value: u32 = 0;
    var idx = start;
    while (idx < end and std.ascii.isDigit(bytes[idx])) : (idx += 1) {
        value = std.math.mul(u32, value, 10) catch return null;
        value = std.math.add(u32, value, bytes[idx] - '0') catch return null;
    }

    return .{ .value = value, .next = idx };
}

const OptionalDigits = struct { value: ?u32, next: usize };

fn parseOptionalDigits(bytes: []const u8, idx: usize, end: usize) OptionalDigits {
    if (idx >= end or !std.ascii.isDigit(bytes[idx])) {
        return .{ .value = null, .next = idx };
    }
    if (parseDigits(bytes, idx, end)) |d| {
        return .{ .value = d.value, .next = d.next };
    }
    return .{ .value = null, .next = idx };
}

fn isValidUnicodeScalar(cp: u32) bool {
    return cp <= 0x10FFFF and !(cp >= 0xD800 and cp <= 0xDFFF);
}

// =============================================================================
// N-API surface
// =============================================================================

/// parseKey(data: string, kittyProtocolActive: boolean): string | null
pub fn parseKey(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return parseKeyImpl(env, info) catch return napi.nullValue();
}

fn parseKeyImpl(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 2);
    const data = try napi.getString(env, argv[0], c_alloc);
    defer c_alloc.free(data);
    const kitty_active = try napi.getBool(env, argv[1]);
    var buf: [64]u8 = undefined;
    const result = parseKeyInner(data, kitty_active, &buf) orelse return try napi.createNull(env);
    return try napi.createString(env, result);
}

/// parseKittySequence(data: string): ParsedKittyResult | null
pub fn parseKittySequence(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return parseKittySequenceImpl(env, info) catch return napi.nullValue();
}

fn parseKittySequenceImpl(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 1);
    const data = try napi.getString(env, argv[0], c_alloc);
    defer c_alloc.free(data);
    const parsed = parseKittySequenceBytes(data) orelse return try napi.createNull(env);

    var obj: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_object(env, &obj));
    try napi.setProp(env, obj, "codepoint", try napi.createInt32(env, parsed.codepoint));
    if (parsed.shifted_key) |sk| {
        try napi.setProp(env, obj, "shiftedKey", try napi.createInt32(env, sk));
    }
    if (parsed.base_layout_key) |bl| {
        try napi.setProp(env, obj, "baseLayoutKey", try napi.createInt32(env, bl));
    }
    try napi.setProp(env, obj, "modifier", try napi.createUint32(env, parsed.modifier));
    if (parsed.event_type) |ev| {
        if (ev == 1 or ev == 2 or ev == 3) {
            try napi.setProp(env, obj, "eventType", try napi.createUint32(env, ev));
        }
    }
    return obj;
}

/// matchesKittySequence(data: string, expectedCodepoint: number,
/// expectedModifier: number): boolean
pub fn matchesKittySequence(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return matchesKittySequenceImpl(env, info) catch return napi.nullValue();
}

fn matchesKittySequenceImpl(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 3);
    const data = try napi.getString(env, argv[0], c_alloc);
    defer c_alloc.free(data);
    const expected_codepoint = try napi.getInt32(env, argv[1]);
    const expected_modifier = try napi.getU32(env, argv[2]);
    return try napi.createBoolean(env, matchesKittySequenceInner(data, expected_codepoint, expected_modifier));
}

/// matchesLegacySequence(data: string, keyName: string): boolean
pub fn matchesLegacySequence(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return matchesLegacySequenceImpl(env, info) catch return napi.nullValue();
}

fn matchesLegacySequenceImpl(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 2);
    const data = try napi.getString(env, argv[0], c_alloc);
    defer c_alloc.free(data);
    const key_name = try napi.getString(env, argv[1], c_alloc);
    defer c_alloc.free(key_name);
    return try napi.createBoolean(env, matchesLegacySequenceInner(data, key_name));
}

/// matchesKey(data: string, keyId: string, kittyProtocolActive: boolean):
/// boolean
pub fn matchesKey(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return matchesKeyImpl(env, info) catch return napi.nullValue();
}

fn matchesKeyImpl(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 3);
    const data = try napi.getString(env, argv[0], c_alloc);
    defer c_alloc.free(data);
    const key_id = try napi.getString(env, argv[1], c_alloc);
    defer c_alloc.free(key_id);
    const kitty_active = try napi.getBool(env, argv[2]);
    return try napi.createBoolean(env, matchesKeyInner(data, key_id, kitty_active));
}

/// KeyEventType enum object (mirrors the Rust `#[napi]` enum: plain object
/// with non-enumerable, non-writable, non-configurable properties).
pub fn registerKeyEventType(env: napi.napi_env, exports: napi.napi_value) void {
    var obj: napi.napi_value = undefined;
    if (napi.napi_create_object(env, &obj) != .ok) return;

    var press_v: napi.napi_value = undefined;
    var repeat_v: napi.napi_value = undefined;
    var release_v: napi.napi_value = undefined;
    if (napi.napi_create_int32(env, 1, &press_v) != .ok) return;
    if (napi.napi_create_int32(env, 2, &repeat_v) != .ok) return;
    if (napi.napi_create_int32(env, 3, &release_v) != .ok) return;

    const props = [_]napi.napi_property_descriptor{
        .{ .utf8name = "Press", .name = null, .method = null, .getter = null, .setter = null, .value = press_v, .attributes = .none, .data = null },
        .{ .utf8name = "Repeat", .name = null, .method = null, .getter = null, .setter = null, .value = repeat_v, .attributes = .none, .data = null },
        .{ .utf8name = "Release", .name = null, .method = null, .getter = null, .setter = null, .value = release_v, .attributes = .none, .data = null },
    };
    if (napi.napi_define_properties(env, obj, props.len, &props) != .ok) return;
    _ = napi.napi_set_named_property(env, exports, "KeyEventType", obj);
}

// =============================================================================
// Tests (ported from keys.rs #[cfg(test)] mod tests)
// =============================================================================

const testing = std.testing;

test "esc prefix alt arrows mixed mode" {
    var buf: [64]u8 = undefined;
    // Mixed mode: legacy Alt sequences must parse even when kitty is active
    try testing.expect(matchesKeyInner("\x1b\x1b[A", "alt+up", true));
    try testing.expect(matchesKeyInner("\x1b\x1b[B", "alt+down", true));
    try testing.expect(matchesKeyInner("\x1b\x1b[C", "alt+right", true));
    try testing.expect(matchesKeyInner("\x1b\x1b[D", "alt+left", true));
    try testing.expectEqualStrings("alt+up", parseKeyInner("\x1b\x1b[A", true, &buf).?);
    try testing.expectEqualStrings("alt+down", parseKeyInner("\x1b\x1b[B", true, &buf).?);
    // Bare double ESC should NOT be parsed as alt
    try testing.expect(parseKeyInner("\x1b\x1b", true, &buf) == null);
}

test "esc pair alt letters mixed mode" {
    var buf: [64]u8 = undefined;
    for ([_]bool{ false, true }) |active| {
        try testing.expectEqualStrings("alt+p", parseKeyInner("\x1bp", active, &buf).?);
        try testing.expectEqualStrings("alt+h", parseKeyInner("\x1bh", active, &buf).?);
        try testing.expectEqualStrings("alt+shift+p", parseKeyInner("\x1bP", active, &buf).?);
        try testing.expectEqualStrings("ctrl+alt+p", parseKeyInner("\x1b\x10", active, &buf).?);
        try testing.expect(matchesKeyInner("\x1bp", "alt+p", active));
        try testing.expect(matchesKeyInner("\x1bh", "alt+h", active));
        try testing.expect(matchesKeyInner("\x1bP", "alt+shift+p", active));
        try testing.expect(matchesKeyInner("\x1b\x10", "ctrl+alt+p", active));
        try testing.expect(!matchesKeyInner("\x1bp", "alt+up", active));
        try testing.expect(!matchesKeyInner("\x1bn", "alt+down", active));
        try testing.expect(!matchesKeyInner("\x1bb", "alt+left", active));
        try testing.expect(!matchesKeyInner("\x1bf", "alt+right", active));
    }
    try testing.expect(matchesKeyInner("\x1b[1;3A", "alt+up", true));
    try testing.expect(matchesKeyInner("\x1b[112;3u", "alt+p", true));
    try testing.expect(matchesKeyInner("\x1b[27;3;112~", "alt+p", false));
    for ([_]bool{ false, true }) |active| {
        try testing.expectEqualStrings("alt+enter", parseKeyInner("\x1b\n", active, &buf).?);
        try testing.expect(matchesKeyInner("\x1b\n", "alt+enter", active));
    }
}

test "uppercase meta b f stay legacy arrow aliases only without kitty" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("alt+left", parseKeyInner("\x1bB", false, &buf).?);
    try testing.expectEqualStrings("alt+right", parseKeyInner("\x1bF", false, &buf).?);
    try testing.expectEqualStrings("alt+shift+b", parseKeyInner("\x1bB", true, &buf).?);
    try testing.expectEqualStrings("alt+shift+f", parseKeyInner("\x1bF", true, &buf).?);
    try testing.expect(matchesKeyInner("\x1bB", "alt+left", false));
    try testing.expect(matchesKeyInner("\x1bF", "alt+right", false));
    try testing.expect(!matchesKeyInner("\x1bB", "alt+left", true));
    try testing.expect(!matchesKeyInner("\x1bF", "alt+right", true));
}

test "esc prefix csi only" {
    var buf: [64]u8 = undefined;
    // Only CSI and SS3 inner sequences parse as Alt; other double-ESC does not
    try testing.expect(parseKeyInner("\x1b\x1bX", true, &buf) == null);
    try testing.expect(parseKeyInner("\x1b\x1bX", false, &buf) == null);
}

test "matches key ignores kitty release events" {
    try testing.expect(matchesKeyInner("\x1b[127u", "backspace", true));
    try testing.expect(matchesKeyInner("\x1b[127;1:2u", "backspace", true));
    try testing.expect(!matchesKeyInner("\x1b[127;1:3u", "backspace", true));
}

test "unmodified non latin text does not match base layout shortcuts" {
    var buf: [64]u8 = undefined;
    const plain_cyrillic_c = "\x1b[1089::99u";
    try testing.expect(!matchesKeyInner(plain_cyrillic_c, "c", true));
    try testing.expect(parseKeyInner(plain_cyrillic_c, true, &buf) == null);
    try testing.expect(!matchesKittySequenceInner(plain_cyrillic_c, 'c', 0));

    const ctrl_cyrillic_c = "\x1b[1089::99;5u";
    try testing.expect(matchesKeyInner(ctrl_cyrillic_c, "ctrl+c", true));
    try testing.expectEqualStrings("ctrl+c", parseKeyInner(ctrl_cyrillic_c, true, &buf).?);
    try testing.expect(matchesKittySequenceInner(ctrl_cyrillic_c, 'c', MOD_CTRL));
}

test "parse key ignores kitty sequences with unsupported modifiers" {
    var buf: [64]u8 = undefined;
    // Hyper (16) and meta (32) are kitty modifier bits we do not surface.
    // Wire mod 17 = mask 16 = hyper.
    try testing.expect(parseKeyInner("\x1b[99;17u", true, &buf) == null);
    // Wire mod 33 = mask 32 = meta.
    try testing.expect(parseKeyInner("\x1b[99;33u", true, &buf) == null);
}

test "parse key ignores kitty release events" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("backspace", parseKeyInner("\x1b[127u", true, &buf).?);
    try testing.expectEqualStrings("backspace", parseKeyInner("\x1b[127;1:2u", true, &buf).?);
    try testing.expect(parseKeyInner("\x1b[127;1:3u", true, &buf) == null);
}

test "keypad digits stay text with or without num lock modifier" {
    var buf: [64]u8 = undefined;
    for ([_][]const u8{ "\x1b[57400u", "\x1b[57400;129u" }) |bytes| {
        try testing.expectEqualStrings("1", parseKeyInner(bytes, true, &buf).?);
        try testing.expect(matchesKeyInner(bytes, "1", true));
        try testing.expect(!matchesKeyInner(bytes, "end", true));
    }
    try testing.expectEqualStrings("5", parseKeyInner("\x1b[57404u", true, &buf).?);
    try testing.expect(matchesKeyInner("\x1b[57404u", "5", true));
    try testing.expect(!matchesKeyInner("\x1b[57404u", "clear", true));
}

test "keypad operators stay text" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("/", parseKeyInner("\x1b[57410u", true, &buf).?);
    try testing.expect(matchesKeyInner("\x1b[57410u", "/", true));
    try testing.expectEqualStrings("ctrl++", parseKeyInner("\x1b[57413;5u", true, &buf).?);
    try testing.expect(matchesKeyInner("\x1b[57413;5u", "ctrl++", true));
}

test "modified num lock keypad keys still match navigation" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("ctrl+end", parseKeyInner("\x1b[57400;133u", true, &buf).?);
    try testing.expect(matchesKeyInner("\x1b[57400;133u", "ctrl+end", true));
    try testing.expect(!matchesKeyInner("\x1b[57400;133u", "1", true));
}

test "ctrl alt letter falls through to csi u and mok" {
    // Legacy ESC+ctrl-char form (tmux without modifyOtherKeys) keeps matching.
    try testing.expect(matchesKeyInner("\x1b\x01", "ctrl+alt+a", false));
    // CSI-u form: \x1b[<codepoint>;<mod>u, mod = (ctrl|alt)+1 = 7.
    try testing.expect(matchesKeyInner("\x1b[97;7u", "ctrl+alt+a", false));
    // modifyOtherKeys form: \x1b[27;<mod>;<codepoint>~, mod = 7.
    try testing.expect(matchesKeyInner("\x1b[27;7;97~", "ctrl+alt+a", false));
    // Unrelated bytes still do not match.
    try testing.expect(!matchesKeyInner("\x1b[97;7u", "ctrl+alt+b", false));
}

test "ctrl letter does not steal named key legacy bytes" {
    // Issue #1354: pressing Enter sends `\r` (0x0d) and that byte is also
    // the legacy encoding of Ctrl+M. In legacy mode the two are physically
    // indistinguishable, so `\r` MUST resolve to Enter and MUST NOT match
    // ctrl+m. Same goes for the other named-key collisions.
    try testing.expect(matchesKeyInner("\r", "enter", false));
    try testing.expect(!matchesKeyInner("\r", "ctrl+m", false));

    try testing.expect(matchesKeyInner("\n", "enter", false));
    try testing.expect(!matchesKeyInner("\n", "ctrl+j", false));

    try testing.expect(matchesKeyInner("\t", "tab", false));
    try testing.expect(!matchesKeyInner("\t", "ctrl+i", false));

    try testing.expect(matchesKeyInner("\x08", "backspace", false));
    try testing.expect(!matchesKeyInner("\x08", "ctrl+h", false));

    try testing.expect(matchesKeyInner("\x1b", "escape", false));
    try testing.expect(!matchesKeyInner("\x1b", "ctrl+[", false));

    // Non-colliding ctrl+letter still works through the legacy fast-path.
    try testing.expect(matchesKeyInner("\x03", "ctrl+c", false));
    try testing.expect(matchesKeyInner("\x18", "ctrl+x", false));

    // Enhanced encodings still let ctrl+<colliding-letter> match — that's
    // the whole point of the protocol upgrade.
    try testing.expect(matchesKeyInner("\x1b[109;5u", "ctrl+m", true));
    try testing.expect(matchesKeyInner("\x1b[27;5;109~", "ctrl+m", false));
    try testing.expect(matchesKeyInner("\x1b[105;5u", "ctrl+i", true));
    try testing.expect(matchesKeyInner("\x1b[27;5;91~", "ctrl+[", false));
}

test "ctrl alt letter does not steal alt enter" {
    // `\x1b\r` is Alt+Enter in legacy mode; it must not also satisfy
    // ctrl+alt+m. Enhanced encodings still match.
    try testing.expect(matchesKeyInner("\x1b\r", "alt+enter", false));
    try testing.expect(!matchesKeyInner("\x1b\r", "ctrl+alt+m", false));
    try testing.expect(!matchesKeyInner("\x1b\t", "ctrl+alt+i", false));
    try testing.expect(!matchesKeyInner("\x1b\x08", "ctrl+alt+h", false));

    // CSI-u / modifyOtherKeys forms still resolve ctrl+alt+<colliding>.
    try testing.expect(matchesKeyInner("\x1b[109;7u", "ctrl+alt+m", true));
    try testing.expect(matchesKeyInner("\x1b[27;7;109~", "ctrl+alt+m", false));
}

test "super alt backspace matches ghostty default" {
    var buf: [64]u8 = undefined;
    // Issue #2064: Ghostty on macOS reports Option+Backspace as kitty
    // modifier 11 (wire) = 10 (mask) = super(8)|alt(2).
    try testing.expect(matchesKeyInner("\x1b[127;11u", "super+alt+backspace", true));
    try testing.expect(matchesKeyInner("\x1b[127;11u", "alt+super+backspace", true));
    try testing.expectEqualStrings("alt+super+backspace", parseKeyInner("\x1b[127;11u", true, &buf).?);
    // Plain alt+backspace must still NOT match — the modifier really is
    // super|alt.
    try testing.expect(!matchesKeyInner("\x1b[127;11u", "alt+backspace", true));
    // And plain backspace (mod 0) must still not match a super+alt-modified
    // press.
    try testing.expect(!matchesKeyInner("\x1b[127;11u", "backspace", true));
    // Release events stay ignored: super+alt+backspace release must not match
    // a press.
    try testing.expect(!matchesKeyInner("\x1b[127;11:3u", "super+alt+backspace", true));
    try testing.expect(parseKeyInner("\x1b[127;11:3u", true, &buf) == null);
}

test "super modifier parses for arbitrary keys" {
    var buf: [64]u8 = undefined;
    // Cmd+letter on macOS under kitty flag=1+: super(8)+'a'(97) → wire mod 9.
    try testing.expect(matchesKeyInner("\x1b[97;9u", "super+a", true));
    try testing.expectEqualStrings("super+a", parseKeyInner("\x1b[97;9u", true, &buf).?);
    // Cmd+Shift+letter: super(8)|shift(1) = 9 mask, wire 10.
    try testing.expect(matchesKeyInner("\x1b[97;10u", "super+shift+a", true));
    try testing.expect(matchesKeyInner("\x1b[97;10u", "shift+super+a", true));
    try testing.expectEqualStrings("shift+super+a", parseKeyInner("\x1b[97;10u", true, &buf).?);
}
