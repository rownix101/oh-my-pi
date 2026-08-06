//! A backtracking regular-expression engine tailored to the tiktoken
//! token-splitting patterns.
//!
//! Semantics follow Python's `regex` module / the Rust `fancy_regex` crate as
//! used by tiktoken:
//!   * leftmost match — scan forward from `from` and return the first start
//!     position at which the pattern matches;
//!   * at a chosen start position alternatives are tried in order
//!     (leftmost-first / Perl semantics, not POSIX longest), and earlier
//!     alternatives remain reachable through backtracking;
//!   * quantifiers are greedy and backtrack; possessive forms (`*+`, `++`,
//!     `?+`, `{n,m}+`) match as much as possible and never give back;
//!   * lookahead `(?=...)` / `(?!...)`, anchors `^` `$` (`$` = end of text
//!     only, no MULTILINE), inline flags `(?i:...)` and combined forms such as
//!     `(?i-s:...)`; only the `i` flag is semantically applied.
//!
//! The pattern is parsed to an AST in `Regex.init`, then compiled to a small
//! bytecode program. Matching is a backtracking VM with an explicit
//! heap-allocated backtrack stack, so greedy quantifiers over very long runs
//! do not consume the native call stack.
//!
//! Known limitations:
//!   * Case-insensitivity is ASCII-only. The tiktoken patterns only fold ASCII
//!     letters inside `(?i:...)` (`'s`, `'t`, ...), so this is sufficient.
//!   * Bounded greedy quantifiers (`{n,m}`, `m > 1`) are executed with a
//!     mark-list loop. When the quantified body itself contains an alternation
//!     whose alternatives can match different lengths, backtracking into the
//!     body's *internal* alternatives is not re-attempted after the rest of the
//!     pattern fails. None of the tiktoken patterns have such a body; for
//!     unbounded `*`, `+`, `?` the split-based compile is fully general.
//!   * On out-of-memory during a match, `findFrom` degrades to "no match".

const std = @import("std");
const unicode = @import("unicode.zig");

pub const Match = struct { start: usize, end: usize };
pub const RegexError = error{ InvalidPattern, OutOfMemory };

/// Sentinel for an unbounded quantifier maximum.
const UNBOUNDED: u32 = std.math.maxInt(u32);

// ---------------------------------------------------------------------------
// Unicode helpers
// ---------------------------------------------------------------------------

const SetKind = enum { ws, digit, word, cat };

const ClassItem = union(enum) {
    cp: u21,
    range: struct { lo: u21, hi: u21 },
    set: struct { kind: SetKind, cat: unicode.Category = .l, negated: bool = false },
};

const ClassData = struct {
    negated: bool,
    ci: bool,
    items: []const ClassItem,
};

const Decoded = struct { cp: u21, len: u8 };

/// Decode the UTF-8 code point at byte offset `pos`, or null if `pos` is not a
/// valid code-point boundary (end of input, continuation byte, truncated
/// sequence).
fn decodeCp(text: []const u8, pos: usize) ?Decoded {
    if (pos >= text.len) return null;
    const b = text[pos];
    if (b & 0x80 == 0) return .{ .cp = b, .len = 1 };
    const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return null;
    const len: usize = seq_len;
    if (pos + len > text.len) return null;
    const cp = std.unicode.utf8Decode(text[pos .. pos + len]) catch return null;
    return .{ .cp = cp, .len = @intCast(len) };
}

/// ASCII-only case fold: maps `A`..`Z` to lowercase; everything else is
/// unchanged. Used to compare two code points case-insensitively.
fn foldAscii(cp: u21) u21 {
    if (cp >= 'A' and cp <= 'Z') return cp + 32;
    return cp;
}

fn cpEqLiteral(a: u21, b: u21, ci: bool) bool {
    if (a == b) return true;
    if (ci) return foldAscii(a) == foldAscii(b);
    return false;
}

/// Runtime dispatch over `unicode.Category` (which requires a comptime
/// argument), mirroring `unicode.hasCategory`.
fn hasCategoryRuntime(cp: u21, cat: unicode.Category) bool {
    return switch (cat) {
        .l => unicode.hasCategory(cp, .l),
        .lu => unicode.hasCategory(cp, .lu),
        .ll => unicode.hasCategory(cp, .ll),
        .lt => unicode.hasCategory(cp, .lt),
        .lm => unicode.hasCategory(cp, .lm),
        .lo => unicode.hasCategory(cp, .lo),
        .n => unicode.hasCategory(cp, .n),
        .nd => unicode.hasCategory(cp, .nd),
        .nl => unicode.hasCategory(cp, .nl),
        .no => unicode.hasCategory(cp, .no),
        .m => unicode.hasCategory(cp, .m),
        .mn => unicode.hasCategory(cp, .mn),
        .mc => unicode.hasCategory(cp, .mc),
        .me => unicode.hasCategory(cp, .me),
    };
}

/// `\s`, `\d`, `\w`, `\p{...}` membership (Unicode semantics).
fn setMatches(kind: SetKind, cat: unicode.Category, cp: u21) bool {
    return switch (kind) {
        .ws => unicode.isWhiteSpace(cp),
        .digit => unicode.hasCategory(cp, .nd),
        .word => unicode.hasCategory(cp, .l) or
            unicode.hasCategory(cp, .n) or
            cp == '_' or
            unicode.hasCategory(cp, .m),
        .cat => hasCategoryRuntime(cp, cat),
    };
}

/// Character-class membership: OR of all items, inverted for a negated class.
fn classMatches(cd: *const ClassData, cp: u21) bool {
    var m = false;
    for (cd.items) |item| {
        switch (item) {
            .cp => |c| {
                if (cp == c or (cd.ci and foldAscii(cp) == foldAscii(c))) {
                    if (!cd.negated) return true;
                    m = true;
                }
            },
            .range => |rg| {
                if (cp >= rg.lo and cp <= rg.hi) {
                    if (!cd.negated) return true;
                    m = true;
                }
            },
            .set => |s| {
                if (setMatches(s.kind, s.cat, cp) != s.negated) {
                    if (!cd.negated) return true;
                    m = true;
                }
            },
        }
    }
    return if (cd.negated) !m else m;
}

// ---------------------------------------------------------------------------
// AST
// ---------------------------------------------------------------------------

const NodeKind = enum {
    empty,
    literal,
    dot,
    set,
    class,
    seq,
    alt,
    quant,
    lookahead,
    anchor_start,
    anchor_end,
};

const Node = struct {
    kind: NodeKind,
    cp: u21 = 0, // literal code point
    ci: bool = false, // literal / class case-insensitive
    set_kind: SetKind = .ws,
    set_cat: unicode.Category = .l,
    set_negated: bool = false,
    class: ?ClassData = null,
    children: []const *Node = &.{}, // seq items / alt alternatives
    body: ?*Node = null, // quant body / lookahead body
    look_negated: bool = false,
    quant_min: u32 = 0,
    quant_max: u32 = 0,
    quant_possessive: bool = false,
};

const QuantSpec = struct { min: u32, max: u32, possessive: bool };

// ---------------------------------------------------------------------------
// Parser: pattern text -> AST
// ---------------------------------------------------------------------------

const Parser = struct {
    allocator: std.mem.Allocator,
    pat: []const u8,
    pos: usize = 0,
    /// Current case-insensitivity scope (set by `(?i:...)`).
    ci: bool = false,

    fn peek(self: *const Parser) u8 {
        return if (self.pos < self.pat.len) self.pat[self.pos] else 0;
    }

    fn eof(self: *const Parser) bool {
        return self.pos >= self.pat.len;
    }

    fn newNode(self: *Parser, kind: NodeKind) RegexError!*Node {
        const n = try self.allocator.create(Node);
        n.* = .{ .kind = kind };
        return n;
    }

    fn literalNode(self: *Parser, cp: u21) RegexError!*Node {
        const n = try self.newNode(.literal);
        n.cp = cp;
        n.ci = self.ci;
        return n;
    }

    fn setNode(self: *Parser, kind: SetKind, negated: bool) RegexError!*Node {
        const n = try self.newNode(.set);
        n.set_kind = kind;
        n.set_negated = negated;
        return n;
    }

    fn setNodeCat(self: *Parser, cat: unicode.Category, negated: bool) RegexError!*Node {
        const n = try self.newNode(.set);
        n.set_kind = .cat;
        n.set_cat = cat;
        n.set_negated = negated;
        return n;
    }

    fn parseTop(self: *Parser) RegexError!*Node {
        const alts = try self.parseAltList();
        if (!self.eof()) return error.InvalidPattern;
        if (alts.len == 1) return alts[0];
        const n = try self.newNode(.alt);
        n.children = alts;
        return n;
    }

    fn parseAltList(self: *Parser) RegexError![]const *Node {
        var alts: std.ArrayList(*Node) = .empty;
        errdefer alts.deinit(self.allocator);
        try alts.append(self.allocator, try self.parseSeq());
        while (self.peek() == '|') {
            self.pos += 1;
            try alts.append(self.allocator, try self.parseSeq());
        }
        return try alts.toOwnedSlice(self.allocator);
    }

    fn parseSeq(self: *Parser) RegexError!*Node {
        var items: std.ArrayList(*Node) = .empty;
        errdefer items.deinit(self.allocator);
        while (!self.eof()) {
            const c = self.peek();
            if (c == '|' or c == ')') break;
            const atom = try self.parseAtom();
            if (self.parseQuantifier()) |qs| {
                const qn = try self.newNode(.quant);
                qn.body = atom;
                qn.quant_min = qs.min;
                qn.quant_max = qs.max;
                qn.quant_possessive = qs.possessive;
                try items.append(self.allocator, qn);
            } else {
                try items.append(self.allocator, atom);
            }
        }
        if (items.items.len == 0) return self.newNode(.empty);
        if (items.items.len == 1) return items.items[0];
        const n = try self.newNode(.seq);
        n.children = try items.toOwnedSlice(self.allocator);
        return n;
    }

    fn parseAtom(self: *Parser) RegexError!*Node {
        if (self.eof()) return error.InvalidPattern;
        const c = self.peek();
        switch (c) {
            '^' => {
                self.pos += 1;
                return self.newNode(.anchor_start);
            },
            '$' => {
                self.pos += 1;
                return self.newNode(.anchor_end);
            },
            '.' => {
                self.pos += 1;
                return self.newNode(.dot);
            },
            '\\' => return self.parseEscape(),
            '[' => return self.parseClass(),
            '(' => return self.parseGroup(),
            ')', '|', '*', '+', '?' => return error.InvalidPattern,
            '{' => {
                // A `{` that does not begin a valid quantifier is a literal.
                self.pos += 1;
                return self.literalNode('{');
            },
            else => {
                const d = decodeCp(self.pat, self.pos) orelse return error.InvalidPattern;
                self.pos += d.len;
                return self.literalNode(d.cp);
            },
        }
    }

    fn parseEscape(self: *Parser) RegexError!*Node {
        self.pos += 1; // consume '\'
        if (self.eof()) return error.InvalidPattern;
        const c = self.peek();
        self.pos += 1;
        return switch (c) {
            's' => self.setNode(.ws, false),
            'S' => self.setNode(.ws, true),
            'd' => self.setNode(.digit, false),
            'D' => self.setNode(.digit, true),
            'w' => self.setNode(.word, false),
            'W' => self.setNode(.word, true),
            'p' => self.setNodeCat(try self.parseProp(), false),
            'P' => self.setNodeCat(try self.parseProp(), true),
            'n' => self.literalNode('\n'),
            'r' => self.literalNode('\r'),
            't' => self.literalNode('\t'),
            '0' => self.literalNode(0),
            else => self.literalNode(c),
        };
    }

    fn parseProp(self: *Parser) RegexError!unicode.Category {
        if (self.eof() or self.peek() != '{') return error.InvalidPattern;
        self.pos += 1; // consume '{'
        const start = self.pos;
        while (!self.eof() and self.peek() != '}') self.pos += 1;
        if (self.eof()) return error.InvalidPattern;
        const name = self.pat[start..self.pos];
        self.pos += 1; // consume '}'
        return categoryFromName(name) orelse error.InvalidPattern;
    }

    fn parseClass(self: *Parser) RegexError!*Node {
        self.pos += 1; // consume '['
        var negated = false;
        if (self.peek() == '^') {
            negated = true;
            self.pos += 1;
        }
        var items: std.ArrayList(ClassItem) = .empty;
        errdefer items.deinit(self.allocator);
        var first = true;
        while (true) {
            if (self.eof()) return error.InvalidPattern;
            if (self.peek() == ']' and !first) break;
            const item = try self.parseClassAtom();
            // range: lo '-' hi  (a '-' directly before ']' is literal)
            if (self.peek() == '-' and self.pos + 1 < self.pat.len and self.pat[self.pos + 1] != ']') {
                self.pos += 1; // consume '-'
                const high = try self.parseClassAtom();
                switch (item) {
                    .cp => |lo| switch (high) {
                        .cp => |hi| {
                            if (lo > hi) return error.InvalidPattern;
                            try items.append(self.allocator, .{ .range = .{ .lo = lo, .hi = hi } });
                        },
                        else => {
                            try items.append(self.allocator, item);
                            try items.append(self.allocator, .{ .cp = '-' });
                            try items.append(self.allocator, high);
                        },
                    },
                    else => {
                        try items.append(self.allocator, item);
                        try items.append(self.allocator, .{ .cp = '-' });
                        try items.append(self.allocator, high);
                    },
                }
                first = false;
                continue;
            }
            try items.append(self.allocator, item);
            first = false;
        }
        self.pos += 1; // consume ']'
        const n = try self.newNode(.class);
        n.class = .{
            .negated = negated,
            .ci = self.ci,
            .items = try items.toOwnedSlice(self.allocator),
        };
        return n;
    }

    fn parseClassAtom(self: *Parser) RegexError!ClassItem {
        if (self.eof()) return error.InvalidPattern;
        const c = self.peek();
        if (c == '\\') {
            self.pos += 1;
            if (self.eof()) return error.InvalidPattern;
            const e = self.peek();
            self.pos += 1;
            return switch (e) {
                's' => .{ .set = .{ .kind = .ws, .negated = false } },
                'S' => .{ .set = .{ .kind = .ws, .negated = true } },
                'd' => .{ .set = .{ .kind = .digit, .negated = false } },
                'D' => .{ .set = .{ .kind = .digit, .negated = true } },
                'w' => .{ .set = .{ .kind = .word, .negated = false } },
                'W' => .{ .set = .{ .kind = .word, .negated = true } },
                'p' => .{ .set = .{ .kind = .cat, .cat = try self.parseProp(), .negated = false } },
                'P' => .{ .set = .{ .kind = .cat, .cat = try self.parseProp(), .negated = true } },
                'n' => .{ .cp = '\n' },
                'r' => .{ .cp = '\r' },
                't' => .{ .cp = '\t' },
                else => .{ .cp = e },
            };
        }
        const d = decodeCp(self.pat, self.pos) orelse return error.InvalidPattern;
        self.pos += d.len;
        return .{ .cp = d.cp };
    }

    fn parseGroup(self: *Parser) RegexError!*Node {
        self.pos += 1; // consume '('
        if (self.peek() == '?') {
            self.pos += 1;
            const c = self.peek();
            if (c == ':') {
                self.pos += 1;
                const alts = try self.parseAltList();
                if (self.peek() != ')') return error.InvalidPattern;
                self.pos += 1;
                return groupNode(self, alts);
            }
            if (c == '=' or c == '!') {
                self.pos += 1;
                const body = try self.parseAltList();
                if (self.peek() != ')') return error.InvalidPattern;
                self.pos += 1;
                const n = try self.newNode(.lookahead);
                n.look_negated = (c == '!');
                if (body.len == 1) {
                    n.body = body[0];
                } else {
                    const alt = try self.newNode(.alt);
                    alt.children = body;
                    n.body = alt;
                }
                return n;
            }
            // inline flags, e.g. `(?i:...)`, `(?i-s:...)`, `(?im:...)`
            var ci_new = self.ci;
            var minus = false;
            var any = false;
            while (true) {
                if (self.eof()) return error.InvalidPattern;
                const f = self.peek();
                if (f == ':') break;
                if (f == ')') return error.InvalidPattern; // bare `(?i)` unsupported
                if (f == '-') {
                    minus = true;
                } else if (f == 'i') {
                    ci_new = !minus;
                    any = true;
                } else {
                    // `m`, `s`, `u`, `x`, ... parsed but not semantically used
                    any = true;
                }
                self.pos += 1;
            }
            if (!any) return error.InvalidPattern;
            self.pos += 1; // consume ':'
            const saved = self.ci;
            self.ci = ci_new;
            defer self.ci = saved;
            const alts = try self.parseAltList();
            if (self.peek() != ')') return error.InvalidPattern;
            self.pos += 1;
            return groupNode(self, alts);
        }
        // plain capturing group: treated as a transparent (non-capturing) group
        const alts = try self.parseAltList();
        if (self.peek() != ')') return error.InvalidPattern;
        self.pos += 1;
        return groupNode(self, alts);
    }

    fn groupNode(self: *Parser, alts: []const *Node) RegexError!*Node {
        if (alts.len == 1) return alts[0];
        const n = try self.newNode(.alt);
        n.children = alts;
        return n;
    }

    fn parseQuantifier(self: *Parser) ?QuantSpec {
        const c = self.peek();
        switch (c) {
            '*' => {
                self.pos += 1;
                return .{ .min = 0, .max = UNBOUNDED, .possessive = self.takePossessive() };
            },
            '+' => {
                self.pos += 1;
                return .{ .min = 1, .max = UNBOUNDED, .possessive = self.takePossessive() };
            },
            '?' => {
                self.pos += 1;
                return .{ .min = 0, .max = 1, .possessive = self.takePossessive() };
            },
            '{' => {
                const save = self.pos;
                self.pos += 1;
                const n1 = self.parseDigits() orelse {
                    self.pos = save;
                    return null;
                };
                if (self.peek() == '}') {
                    self.pos += 1;
                    return .{ .min = n1, .max = n1, .possessive = self.takePossessive() };
                }
                if (self.peek() == ',') {
                    self.pos += 1;
                    if (self.peek() == '}') {
                        self.pos += 1;
                        return .{ .min = n1, .max = UNBOUNDED, .possessive = self.takePossessive() };
                    }
                    const n2 = self.parseDigits() orelse {
                        self.pos = save;
                        return null;
                    };
                    if (self.peek() == '}') {
                        self.pos += 1;
                        return .{ .min = n1, .max = n2, .possessive = self.takePossessive() };
                    }
                    self.pos = save;
                    return null;
                }
                self.pos = save;
                return null;
            },
            else => return null,
        }
    }

    fn takePossessive(self: *Parser) bool {
        if (self.peek() == '+') {
            self.pos += 1;
            return true;
        }
        return false;
    }

    fn parseDigits(self: *Parser) ?u32 {
        var val: u32 = 0;
        var any = false;
        while (!self.eof()) {
            const d = self.peek();
            if (d < '0' or d > '9') break;
            val = val *% 10 +% (d - '0');
            any = true;
            self.pos += 1;
        }
        return if (any) val else null;
    }
};

fn categoryFromName(name: []const u8) ?unicode.Category {
    if (std.mem.eql(u8, name, "L")) return .l;
    if (std.mem.eql(u8, name, "Lu")) return .lu;
    if (std.mem.eql(u8, name, "Ll")) return .ll;
    if (std.mem.eql(u8, name, "Lt")) return .lt;
    if (std.mem.eql(u8, name, "Lm")) return .lm;
    if (std.mem.eql(u8, name, "Lo")) return .lo;
    if (std.mem.eql(u8, name, "N")) return .n;
    if (std.mem.eql(u8, name, "Nd")) return .nd;
    if (std.mem.eql(u8, name, "Nl")) return .nl;
    if (std.mem.eql(u8, name, "No")) return .no;
    if (std.mem.eql(u8, name, "M")) return .m;
    if (std.mem.eql(u8, name, "Mn")) return .mn;
    if (std.mem.eql(u8, name, "Mc")) return .mc;
    if (std.mem.eql(u8, name, "Me")) return .me;
    return null;
}

// ---------------------------------------------------------------------------
// Compiler: AST -> bytecode program
// ---------------------------------------------------------------------------

const InstKind = enum {
    char,
    any,
    set,
    class,
    assert_start,
    assert_end,
    split,
    jump,
    match,
    lookahead,
    quant_possessive,
    quant_greedy,
};

const Inst = struct {
    kind: InstKind,
    cp: u21 = 0,
    ci: bool = false,
    set_kind: SetKind = .ws,
    set_cat: unicode.Category = .l,
    set_negated: bool = false,
    class_id: usize = 0,
    target: usize = 0,
    other: usize = 0,
    negated: bool = false,
    quant_min: u32 = 0,
    quant_max: u32 = 0,
};

const Compiler = struct {
    allocator: std.mem.Allocator,
    insts: std.ArrayList(Inst),
    classes: std.ArrayList(ClassData),

    fn emit(self: *Compiler, kind: InstKind) RegexError!usize {
        const idx = self.insts.items.len;
        try self.insts.append(self.allocator, .{ .kind = kind });
        return idx;
    }

    fn compileRoot(self: *Compiler, root: *const Node) RegexError!void {
        try self.compileNode(root);
        _ = try self.emit(.match);
    }

    fn compileNode(self: *Compiler, node: *const Node) RegexError!void {
        switch (node.kind) {
            .empty => {},
            .literal => {
                const i = try self.emit(.char);
                self.insts.items[i].cp = node.cp;
                self.insts.items[i].ci = node.ci;
            },
            .dot => _ = try self.emit(.any),
            .set => {
                const i = try self.emit(.set);
                self.insts.items[i].set_kind = node.set_kind;
                self.insts.items[i].set_cat = node.set_cat;
                self.insts.items[i].set_negated = node.set_negated;
            },
            .class => {
                const id = self.classes.items.len;
                try self.classes.append(self.allocator, node.class.?);
                const i = try self.emit(.class);
                self.insts.items[i].class_id = id;
            },
            .seq => {
                for (node.children) |c| try self.compileNode(c);
            },
            .alt => try self.compileAlt(node),
            .quant => try self.compileQuant(node),
            .lookahead => try self.compileLookahead(node),
            .anchor_start => _ = try self.emit(.assert_start),
            .anchor_end => _ = try self.emit(.assert_end),
        }
    }

    fn compileAlt(self: *Compiler, node: *const Node) RegexError!void {
        const n = node.children.len;
        if (n == 0) return;
        var pending_split: ?usize = null;
        var end_jumps: std.ArrayList(usize) = .empty;
        defer end_jumps.deinit(self.allocator);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (i + 1 < n) {
                const si = try self.emit(.split);
                const this_start = self.insts.items.len;
                self.insts.items[si].target = this_start;
                // The previous alternative's fallback enters this alternative
                // through its own Split, which sets up the next fallback.
                if (pending_split) |ps| self.insts.items[ps].other = si;
                try self.compileNode(node.children[i]);
                const ji = try self.emit(.jump);
                try end_jumps.append(self.allocator, ji);
                pending_split = si;
            } else {
                const this_start = self.insts.items.len;
                if (pending_split) |ps| self.insts.items[ps].other = this_start;
                try self.compileNode(node.children[i]);
            }
        }
        const end = self.insts.items.len;
        for (end_jumps.items) |ji| self.insts.items[ji].target = end;
    }

    fn compileQuant(self: *Compiler, node: *const Node) RegexError!void {
        const body = node.body orelse return error.InvalidPattern;
        const min = node.quant_min;
        const max = node.quant_max;
        if (node.quant_possessive) {
            const qi = try self.emit(.quant_possessive);
            const body_start = self.insts.items.len;
            try self.compileNode(body);
            _ = try self.emit(.match); // body success marker
            const resume_at = self.insts.items.len;
            self.insts.items[qi].target = body_start;
            self.insts.items[qi].other = resume_at;
            self.insts.items[qi].quant_min = min;
            self.insts.items[qi].quant_max = max;
            return;
        }
        if (min == max) {
            var k: u32 = 0;
            while (k < min) : (k += 1) try self.compileNode(body);
            return;
        }
        if (max == UNBOUNDED) {
            if (min == 0) {
                const si = try self.emit(.split);
                const body_start = self.insts.items.len;
                try self.compileNode(body);
                const ji = try self.emit(.jump);
                const rest = self.insts.items.len;
                self.insts.items[si].target = body_start;
                self.insts.items[si].other = rest;
                self.insts.items[ji].target = si;
            } else {
                // min >= 1: emit body min times, then the greedy loop
                var k: u32 = 1;
                while (k < min) : (k += 1) try self.compileNode(body);
                const body_start = self.insts.items.len;
                try self.compileNode(body);
                const ji = try self.emit(.jump);
                const si = try self.emit(.split);
                const rest = self.insts.items.len;
                self.insts.items[ji].target = si;
                self.insts.items[si].target = body_start;
                self.insts.items[si].other = rest;
            }
            return;
        }
        if (max == 1) {
            // min == 0 here because min < max and max == 1
            const si = try self.emit(.split);
            const body_start = self.insts.items.len;
            try self.compileNode(body);
            const rest = self.insts.items.len;
            self.insts.items[si].target = body_start;
            self.insts.items[si].other = rest;
            return;
        }
        // bounded greedy {n,m}, m >= 2
        const qi = try self.emit(.quant_greedy);
        const body_start = self.insts.items.len;
        try self.compileNode(body);
        _ = try self.emit(.match);
        const resume_at = self.insts.items.len;
        self.insts.items[qi].target = body_start;
        self.insts.items[qi].other = resume_at;
        self.insts.items[qi].quant_min = min;
        self.insts.items[qi].quant_max = max;
    }

    fn compileLookahead(self: *Compiler, node: *const Node) RegexError!void {
        const li = try self.emit(.lookahead);
        const target = self.insts.items.len;
        try self.compileNode(node.body orelse return error.InvalidPattern);
        _ = try self.emit(.match); // subprogram success marker
        const resume_at = self.insts.items.len;
        self.insts.items[li].target = target;
        self.insts.items[li].other = resume_at;
        self.insts.items[li].negated = node.look_negated;
    }
};

// ---------------------------------------------------------------------------
// Backtracking VM
// ---------------------------------------------------------------------------

const Frame = union(enum) {
    split: struct { pc: usize, pos: usize },
    quant: struct {
        marks: std.ArrayList(usize),
        count: u32,
        min: u32,
        resume_pc: usize,
    },
};

/// Pop a backtrack frame and resume the corresponding alternative. Returns
/// false when the backtrack stack is empty (match failed).
fn pop(r: *const Regex, stack: *std.ArrayList(Frame), pc: *usize, pos: *usize) bool {
    if (stack.items.len == 0) return false;
    var frame = stack.pop() orelse return false;
    switch (frame) {
        .split => |*s| {
            pc.* = s.pc;
            pos.* = s.pos;
            return true;
        },
        .quant => |*q| {
            if (q.count > q.min) {
                const nc = q.count - 1;
                pos.* = q.marks.items[nc];
                pc.* = q.resume_pc;
                stack.append(r.allocator, .{ .quant = .{
                    .marks = q.marks,
                    .count = nc,
                    .min = q.min,
                    .resume_pc = q.resume_pc,
                } }) catch return false;
                return true;
            }
            q.marks.deinit(r.allocator);
            return pop(r, stack, pc, pos);
        },
    }
}

/// Run the program starting at `start_pc`/`start_pos`. Returns the end byte
/// offset on success, or null on failure. A `match` instruction signals
/// success (used both for the whole pattern and for subprograms).
fn run(r: *const Regex, text: []const u8, start_pc: usize, start_pos: usize) ?usize {
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(r.allocator);
    var pc = start_pc;
    var pos = start_pos;
    while (true) {
        if (pc >= r.program.len) return null;
        const inst = r.program[pc];
        switch (inst.kind) {
            .match => {
                // Free quantifier mark buffers still on the backtrack stack.
                while (stack.items.len > 0) {
                    var f = stack.pop().?;
                    switch (f) {
                        .split => {},
                        .quant => |*q| q.marks.deinit(r.allocator),
                    }
                }
                return pos;
            },
            .char => {
                const d = decodeCp(text, pos) orelse {
                    if (!pop(r, &stack, &pc, &pos)) return null;
                    continue;
                };
                if (cpEqLiteral(d.cp, inst.cp, inst.ci)) {
                    pos += d.len;
                    pc += 1;
                } else {
                    if (!pop(r, &stack, &pc, &pos)) return null;
                }
            },
            .any => {
                const d = decodeCp(text, pos) orelse {
                    if (!pop(r, &stack, &pc, &pos)) return null;
                    continue;
                };
                if (d.cp != '\n') {
                    pos += d.len;
                    pc += 1;
                } else {
                    if (!pop(r, &stack, &pc, &pos)) return null;
                }
            },
            .set => {
                const d = decodeCp(text, pos) orelse {
                    if (!pop(r, &stack, &pc, &pos)) return null;
                    continue;
                };
                if (setMatches(inst.set_kind, inst.set_cat, d.cp) != inst.set_negated) {
                    pos += d.len;
                    pc += 1;
                } else {
                    if (!pop(r, &stack, &pc, &pos)) return null;
                }
            },
            .class => {
                const d = decodeCp(text, pos) orelse {
                    if (!pop(r, &stack, &pc, &pos)) return null;
                    continue;
                };
                if (classMatches(&r.classes[inst.class_id], d.cp)) {
                    pos += d.len;
                    pc += 1;
                } else {
                    if (!pop(r, &stack, &pc, &pos)) return null;
                }
            },
            .assert_start => {
                if (pos == 0) {
                    pc += 1;
                } else if (!pop(r, &stack, &pc, &pos)) return null;
            },
            .assert_end => {
                if (pos == text.len) {
                    pc += 1;
                } else if (!pop(r, &stack, &pc, &pos)) return null;
            },
            .jump => pc = inst.target,
            .split => {
                stack.append(r.allocator, .{ .split = .{ .pc = inst.other, .pos = pos } }) catch return null;
                pc = inst.target;
            },
            .lookahead => {
                const inner = run(r, text, inst.target, pos);
                const ok = if (inst.negated) inner == null else inner != null;
                if (ok) {
                    pc = inst.other;
                } else if (!pop(r, &stack, &pc, &pos)) return null;
            },
            .quant_possessive => {
                var p = pos;
                var count: u32 = 0;
                while (count < inst.quant_max) {
                    const np = run(r, text, inst.target, p) orelse break;
                    if (np == p) break;
                    p = np;
                    count += 1;
                }
                if (count < inst.quant_min) {
                    if (!pop(r, &stack, &pc, &pos)) return null;
                } else {
                    pos = p;
                    pc = inst.other;
                }
            },
            .quant_greedy => {
                var marks: std.ArrayList(usize) = .empty;
                marks.append(r.allocator, pos) catch return null;
                var p = pos;
                var count: u32 = 0;
                while (count < inst.quant_max) {
                    const np = run(r, text, inst.target, p) orelse break;
                    if (np == p) break;
                    p = np;
                    count += 1;
                    marks.append(r.allocator, p) catch {
                        marks.deinit(r.allocator);
                        return null;
                    };
                }
                if (count < inst.quant_min) {
                    marks.deinit(r.allocator);
                    if (!pop(r, &stack, &pc, &pos)) return null;
                } else {
                    pos = p;
                    pc = inst.other;
                    stack.append(r.allocator, .{ .quant = .{
                        .marks = marks,
                        .count = count,
                        .min = inst.quant_min,
                        .resume_pc = inst.other,
                    } }) catch {
                        marks.deinit(r.allocator);
                        return null;
                    };
                }
            },
        }
    }
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

pub const Regex = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    program: []const Inst,
    classes: []const ClassData,

    /// Parse and compile `pattern`.
    pub fn init(allocator: std.mem.Allocator, pattern: []const u8) RegexError!Regex {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var p = Parser{ .allocator = a, .pat = pattern };
        const root = try p.parseTop();
        var comp = Compiler{ .allocator = a, .insts = .empty, .classes = .empty };
        try comp.compileRoot(root);
        return .{
            .allocator = allocator,
            .arena = arena,
            .program = try comp.insts.toOwnedSlice(a),
            .classes = try comp.classes.toOwnedSlice(a),
        };
    }

    pub fn deinit(self: *Regex) void {
        self.arena.deinit();
    }

    /// Leftmost match at or after byte offset `from`. Returns null if none.
    pub fn findFrom(self: *const Regex, text: []const u8, from: usize) ?Match {
        if (from > text.len) return null;
        var pos = from;
        while (pos <= text.len) {
            if (pos == text.len or decodeCp(text, pos) != null) {
                if (run(self, text, 0, pos)) |end| {
                    return .{ .start = pos, .end = end };
                }
            }
            if (pos >= text.len) break;
            const d = decodeCp(text, pos) orelse {
                pos += 1;
                continue;
            };
            pos += d.len;
        }
        return null;
    }

    pub const FindIter = struct {
        regex: *const Regex,
        text: []const u8,
        pos: usize = 0,

        pub fn next(self: *FindIter) ?Match {
            const m = self.regex.findFrom(self.text, self.pos) orelse return null;
            if (m.end == m.start) {
                // Empty match: advance one UTF-8 code point so iteration
                // terminates and the next match cannot overlap.
                if (m.end >= self.text.len) {
                    self.pos = self.text.len + 1;
                } else {
                    const adv = if (decodeCp(self.text, m.end)) |d| d.len else 1;
                    self.pos = m.end + adv;
                }
            } else {
                self.pos = m.end;
            }
            return m;
        }
    };

    /// Iterator of non-overlapping leftmost matches.
    pub fn findIter(self: *const Regex, text: []const u8) FindIter {
        return .{ .regex = self, .text = text };
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const GPT2_PAT = "'(?:[sdmt]|ll|ve|re)| ?\\p{L}++| ?\\p{N}++| ?[^\\s\\p{L}\\p{N}]++|\\s++$|\\s+(?!\\S)|\\s";
const CL100K_PAT = "'(?i:[sdmt]|ll|ve|re)|[^\\r\\n\\p{L}\\p{N}]?+\\p{L}++|\\p{N}{1,3}+| ?[^\\s\\p{L}\\p{N}]++[\\r\\n]*+|\\s++$|\\s*[\\r\\n]|\\s+(?!\\S)|\\s";
const O200K_PAT = "[^\\r\\n\\p{L}\\p{N}]?[\\p{Lu}\\p{Lt}\\p{Lm}\\p{Lo}\\p{M}]*[\\p{Ll}\\p{Lm}\\p{Lo}\\p{M}]+(?i:'s|'t|'re|'ve|'m|'ll|'d)?|[^\\r\\n\\p{L}\\p{N}]?[\\p{Lu}\\p{Lt}\\p{Lm}\\p{Lo}\\p{M}]+[\\p{Ll}\\p{Lm}\\p{Lo}\\p{M}]*(?i:'s|'t|'re|'ve|'m|'ll|'d)?|\\p{N}{1,3}| ?[^\\s\\p{L}\\p{N}]+[\\r\\n/]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+";

fn patternForName(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "gpt2")) return GPT2_PAT;
    if (std.mem.eql(u8, name, "cl100k")) return CL100K_PAT;
    if (std.mem.eql(u8, name, "o200k")) return O200K_PAT;
    return null;
}

fn bytesToHex(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, bytes.len * 2);
    const hex = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0x0f];
    }
    return out;
}

fn checkEntry(allocator: std.mem.Allocator, pat_name: []const u8, text: []const u8, expected: *const std.ArrayList([]const u8)) !void {
    const pattern = patternForName(pat_name) orelse return error.TestUnexpectedResult;
    var re = try Regex.init(allocator, pattern);
    defer re.deinit();
    var it = re.findIter(text);
    var idx: usize = 0;
    while (it.next()) |m| {
        const piece = text[m.start..m.end];
        const hex = try bytesToHex(allocator, piece);
        defer allocator.free(hex);
        if (idx >= expected.items.len) {
            std.debug.print("FAIL {s} piece {d}: extra piece {s}\n", .{ pat_name, idx, hex });
            return error.TestUnexpectedResult;
        }
        if (!std.mem.eql(u8, expected.items[idx], hex)) {
            std.debug.print("FAIL {s} piece {d}: got {s} want {s}\n", .{ pat_name, idx, hex, expected.items[idx] });
            return error.TestUnexpectedResult;
        }
        idx += 1;
    }
    if (idx != expected.items.len) {
        std.debug.print("FAIL {s}: got {d} pieces want {d}\n", .{ pat_name, idx, expected.items.len });
        return error.TestUnexpectedResult;
    }
}

test "regex golden data (3 patterns x 29 texts)" {
    const allocator = std.testing.allocator;
    const content = @embedFile("regex_golden.txt");
    var lines = std.mem.splitScalar(u8, content, '\n');
    var current_pat: ?[]const u8 = null;
    var current_text: ?[]u8 = null;
    defer if (current_text) |t| allocator.free(t);
    var entry_count: usize = 0;

    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "# pat ")) {
            current_pat = line[6..];
        } else if (std.mem.startsWith(u8, line, "# text ")) {
            const encoded = line[7..];
            if (current_text) |t| allocator.free(t);
            current_text = null;
            const size = try std.base64.standard.Decoder.calcSizeForSlice(encoded);
            const buf = try allocator.alloc(u8, size);
            try std.base64.standard.Decoder.decode(buf, encoded);
            current_text = buf;
        } else if (std.mem.startsWith(u8, line, "pieces ")) {
            var expected: std.ArrayList([]const u8) = .empty;
            defer expected.deinit(allocator);
            var it = std.mem.splitScalar(u8, line[7..], ',');
            while (it.next()) |hex| {
                if (hex.len == 0) continue;
                try expected.append(allocator, hex);
            }
            try checkEntry(allocator, current_pat.?, current_text.?, &expected);
            entry_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 87), entry_count);
}

fn firstMatch(pattern: []const u8, text: []const u8) ?Match {
    var re = Regex.init(std.testing.allocator, pattern) catch return null;
    defer re.deinit();
    return re.findFrom(text, 0);
}

test "literals and escapes" {
    const m = firstMatch("a\\.b", "xxa.b").?;
    try std.testing.expectEqual(@as(usize, 2), m.start);
    try std.testing.expectEqual(@as(usize, 5), m.end);
    try std.testing.expect(firstMatch("a\\.b", "axb") == null);
    const tab = firstMatch("a\\tb", "a\tb").?;
    try std.testing.expectEqual(@as(usize, 3), tab.end);
}

test "character classes, ranges, negated classes" {
    const mb = firstMatch("[a-c]", "b").?;
    try std.testing.expectEqual(@as(usize, 0), mb.start);
    try std.testing.expectEqual(@as(usize, 1), mb.end);
    const m1 = firstMatch("[^a-c]", "d").?;
    try std.testing.expectEqualStrings("d", "d"[m1.start..m1.end]);
    try std.testing.expect(firstMatch("[^a-c]", "b") == null);
    const m2 = firstMatch("[a-z]+", "hello").?;
    try std.testing.expectEqualStrings("hello", "hello"[m2.start..m2.end]);
}

test "classes with \\p and \\s inside" {
    const m = firstMatch("[\\d]+", "abc123").?;
    try std.testing.expectEqualStrings("123", "abc123"[m.start..m.end]);
    const m2 = firstMatch("[^\\s]+", "a b").?;
    try std.testing.expectEqualStrings("a", "a b"[m2.start..m2.end]);
    const m3 = firstMatch("[\\p{L}]+", "héllo").?;
    try std.testing.expectEqualStrings("héllo", "héllo"[m3.start..m3.end]);
    // negated class with \p and \s (gpt2 shape)
    const pat = "[^\\s\\p{L}\\p{N}]+";
    const m4 = firstMatch(pat, "  !! ").?;
    try std.testing.expectEqualStrings("!!", "  !! "[m4.start..m4.end]);
}

test "Unicode set shorthands" {
    const md = firstMatch("\\d+", "a123b").?;
    try std.testing.expectEqualStrings("123", "a123b"[md.start..md.end]);
    try std.testing.expect(firstMatch("\\d", "abc") == null);
    const m = firstMatch("\\s+", "a \t\n b").?;
    try std.testing.expectEqualStrings(" \t\n ", "a \t\n b"[m.start..m.end]);
    const mw = firstMatch("\\w+", "hé_9").?;
    try std.testing.expectEqualStrings("hé_9", "hé_9"[mw.start..mw.end]);
}

test "possessive vs greedy" {
    // Greedy `a*ab` backtracks: matches the whole "aaab".
    const mg = firstMatch("a*ab", "aaab").?;
    try std.testing.expectEqual(@as(usize, 0), mg.start);
    try std.testing.expectEqual(@as(usize, 4), mg.end);
    // Possessive `a*+ab` consumes all a's then cannot match ab.
    try std.testing.expect(firstMatch("a*+ab", "aaab") == null);
    try std.testing.expect(firstMatch("a++", "aaab").?.end == 3);
}

test "case-insensitive group" {
    const m = firstMatch("(?i:abc)", "xxABC").?;
    try std.testing.expectEqualStrings("ABC", "xxABC"[m.start..m.end]);
    try std.testing.expect(firstMatch("(?i:abc)", "abC") != null);
    try std.testing.expect(firstMatch("abc", "ABC") == null);
    // combined flag form
    try std.testing.expect(firstMatch("(?i-s:xyz)", "XYZ") != null);
}

test "negative and positive lookahead" {
    // \s+(?!\S): whitespace not followed by non-whitespace.
    const m1 = firstMatch("\\s+(?!\\S)", "a b ").?;
    try std.testing.expectEqualStrings(" ", "a b "[m1.start..m1.end]);
    const m2 = firstMatch("\\s+(?!\\S)", "ab  ").?;
    try std.testing.expectEqualStrings("  ", "ab  "[m2.start..m2.end]);
    try std.testing.expect(firstMatch("\\s+(?!\\S)", "a b") == null);
    // positive lookahead: consume "a" only when followed by "b"
    const m3 = firstMatch("a(?=b)", "ab").?;
    try std.testing.expectEqual(@as(usize, 0), m3.start);
    try std.testing.expectEqual(@as(usize, 1), m3.end);
    try std.testing.expect(firstMatch("a(?=b)", "ac") == null);
}

test "bounded quantifier with backtracking" {
    // Greedy {1,3}: tries 3 a's, rest ab fails, backtracks to 2 a's.
    const m = firstMatch("a{1,3}ab", "aaab").?;
    try std.testing.expectEqual(@as(usize, 0), m.start);
    try std.testing.expectEqual(@as(usize, 4), m.end);
    // digit grouping shape used by o200k
    const md = firstMatch("\\p{N}{1,3}", "123456").?;
    try std.testing.expectEqual(@as(usize, 0), md.start);
    try std.testing.expectEqual(@as(usize, 3), md.end);
    // possessive bounded does not backtrack
    try std.testing.expect(firstMatch("a{1,3}+ab", "aaab") == null);
}

test "anchors" {
    const m = firstMatch("\\s++$", "abc  ").?;
    try std.testing.expectEqualStrings("  ", "abc  "[m.start..m.end]);
    try std.testing.expect(firstMatch("\\s++$", "  x") == null);
    try std.testing.expect(firstMatch("^a", "ab") != null);
    try std.testing.expect(firstMatch("^b", "ab") == null);
}

test "alternation order is leftmost-first" {
    const m = firstMatch("a|ab", "ab").?;
    try std.testing.expectEqual(@as(usize, 0), m.start);
    try std.testing.expectEqual(@as(usize, 1), m.end);
}

test "dot matches anything except newline" {
    const m = firstMatch(".", "a").?;
    try std.testing.expectEqual(@as(usize, 1), m.end);
    try std.testing.expect(firstMatch(".", "\n") == null);
}

test "utf-8 multi-byte literals" {
    const m = firstMatch("é", "café").?;
    try std.testing.expectEqual(@as(usize, 3), m.start);
    try std.testing.expectEqual(@as(usize, 5), m.end);
    const m2 = firstMatch("\\p{L}+", "héllo").?;
    try std.testing.expectEqualStrings("héllo", "héllo"[m2.start..m2.end]);
}

test "astral code points" {
    const deseret = "\xF0\x90\x90\x80"; // U+10400 (Deseret capital, Lu)
    const m = firstMatch("\\p{L}+", deseret).?;
    try std.testing.expectEqual(@as(usize, 4), m.end);
    const digits = "\xF0\x9D\x9F\x99\xF0\x9D\x9F\x9A\xF0\x9D\x9F\x9B"; // 𝟙𝟚𝟛 (Nd)
    const md = firstMatch("\\p{N}{1,3}", digits).?;
    try std.testing.expectEqual(@as(usize, 12), md.end);
}

test "greedy quantifier over a long whitespace run" {
    // Large buffer exercises the heap-allocated backtrack stack (no native
    // stack overflow on a long run).
    var buf: [100_000]u8 = undefined;
    @memset(buf[0..], ' ');
    const m = firstMatch("\\s+", buf[0..]).?;
    try std.testing.expectEqual(buf.len, m.end);
    // All spaces with no newline: \s* backtracks to empty then [\r\n] fails.
    // (Short buffer keeps the per-position O(run) backtracking fast.)
    var buf2: [200]u8 = undefined;
    @memset(buf2[0..], ' ');
    const m2 = firstMatch("\\s*[\r\n]", buf2[0..]);
    try std.testing.expect(m2 == null);
}

test "tiktoken cl100k splits punctuation runs like the reference" {
    var re = try Regex.init(std.testing.allocator, CL100K_PAT);
    defer re.deinit();
    const text = "hello, world!";
    var it = re.findIter(text);
    const got0 = it.next().?;
    try std.testing.expectEqualStrings("hello", text[got0.start..got0.end]);
    const got1 = it.next().?;
    try std.testing.expectEqualStrings(",", text[got1.start..got1.end]);
    const got2 = it.next().?;
    try std.testing.expectEqualStrings(" world", text[got2.start..got2.end]);
    const got3 = it.next().?;
    try std.testing.expectEqualStrings("!", text[got3.start..got3.end]);
    try std.testing.expect(it.next() == null);
}

test "tiktoken gpt2 pattern basic split" {
    var re = try Regex.init(std.testing.allocator, GPT2_PAT);
    defer re.deinit();
    const text = "hello world";
    var it = re.findIter(text);
    const m0 = it.next().?;
    try std.testing.expectEqualStrings("hello", text[m0.start..m0.end]);
    const m1 = it.next().?;
    try std.testing.expectEqualStrings(" world", text[m1.start..m1.end]);
    try std.testing.expect(it.next() == null);
}

test "findIter advances past empty matches" {
    var re = try Regex.init(std.testing.allocator, "a*");
    defer re.deinit();
    const text = "ba";
    var it = re.findIter(text);
    const m0 = it.next().?;
    try std.testing.expectEqual(@as(usize, 0), m0.start);
    try std.testing.expectEqual(@as(usize, 0), m0.end);
    const m1 = it.next().?;
    try std.testing.expectEqual(@as(usize, 1), m1.start);
    try std.testing.expectEqual(@as(usize, 2), m1.end);
    const m2 = it.next().?;
    try std.testing.expectEqual(@as(usize, 2), m2.start);
    try std.testing.expectEqual(@as(usize, 2), m2.end);
    try std.testing.expect(it.next() == null);
}

test "possessive bounded quantifier digit grouping (cl100k shape)" {
    var re = try Regex.init(std.testing.allocator, "\\p{N}{1,3}+");
    defer re.deinit();
    const text = "1234";
    var it = re.findIter(text);
    const a = it.next().?;
    try std.testing.expectEqualStrings("123", text[a.start..a.end]);
    const b = it.next().?;
    try std.testing.expectEqualStrings("4", text[b.start..b.end]);
    try std.testing.expect(it.next() == null);
}

test "tiktoken o200k possessive optional commits" {
    // The ` ?[^\s\p{L}\p{N}]+[\r\n/]*` alternative consumes a leading space
    // together with a following punctuation run.
    var re = try Regex.init(std.testing.allocator, O200K_PAT);
    defer re.deinit();
    const text = " ! ";
    var it = re.findIter(text);
    const a = it.next().?;
    try std.testing.expectEqualStrings(" !", text[a.start..a.end]);
    const b = it.next().?;
    try std.testing.expectEqualStrings(" ", text[b.start..b.end]);
    try std.testing.expect(it.next() == null);
}
