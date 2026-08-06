//! Glob pattern normalization, fast-path classification, and a globset-
//! compatible matcher (Zig port of `glob_util.rs` + the `globset` crate
//! semantics used by `pi-walker`).
//!
//! All matchers here compile with `literal_separator` semantics: `*`, `?`
//! and character classes never cross `/` (with the same caveat as globset:
//! a *negated* class such as `[^a]` still matches `/`, and a class may
//! explicitly contain `/`). `**` matches across separators.
//!
//! Matching is byte-based, mirroring globset's byte-regex engine: `?`
//! matches a single byte, literals match their UTF-8 encoding, and
//! `[a-z]` ranges are byte ranges.
//!
//! Ownership model: `GlobSet` and `CompiledGlob` own all of their
//! allocations (an internal arena over the `backing` allocator passed to
//! `init`/`compile`). Call `deinit` to release everything.

const std = @import("std");

/// Patterns that fail to parse (unclosed `[`, dangling escape, ...).
pub const GlobError = error{ InvalidPattern, OutOfMemory };

// ---------------------------------------------------------------------------
// NFA internals
// ---------------------------------------------------------------------------

const TransKind = union(enum) {
    /// Consume exactly this byte.
    byte: u8,
    /// Consume any byte (used by `**` fragments).
    any,
    /// Consume any byte except `/` (used by `*` and `?`).
    no_slash,
    /// Consume a byte in (or, when negated, not in) the class at index
    /// `cls` of the matcher's `classes` list.
    cls: u32,
};

const Trans = struct {
    kind: TransKind,
    target: u32,
};

const State = struct {
    eps: std.ArrayListUnmanaged(u32) = .empty,
    trans: std.ArrayListUnmanaged(Trans) = .empty,
    is_end: bool = false,
};

const Range = struct { lo: u8, hi: u8 };

const Class = struct {
    negated: bool = false,
    ranges: std.ArrayListUnmanaged(Range) = .empty,
};

/// A compiled single glob pattern (token stream kept only for `**` special
/// casing; the actual work happens on the NFA).
const Matcher = struct {
    states: []State = &.{}, // arena-owned
    classes: []Class = &.{}, // arena-owned
    start: u32 = 0,
    /// Pattern is exactly `**` (or `**/`): matches everything, including
    /// the empty path.
    match_all: bool = false,

    fn compile(arena: std.mem.Allocator, pattern: []const u8, opts: CompileOptions) GlobError!Matcher {
        const tokens = try parseTokens(arena, pattern, opts);
        var builder = NfaBuilder{ .arena = arena, .states = .empty };
        defer builder.states.deinit(arena);
        if (tokens.len == 1 and tokens[0] == .rec_prefix) {
            // globset special case: `**` and `**/` both compile to `.*`.
            // (matchWith short-circuits on `match_all`, but keep the NFA
            // well-formed in case the flag is ever bypassed.)
            const st = try builder.emitState();
            try builder.addTrans(st, .any, st);
            builder.states.items[st].is_end = true;
            const states = try arena.dupe(State, builder.states.items);
            return .{ .states = states, .classes = builder.classes.items, .start = st, .match_all = true };
        }
        const frag = try buildFrag(&builder, tokens);
        for (frag.ends) |end| builder.states.items[end].is_end = true;
        const states = try arena.dupe(State, builder.states.items);
        const classes = try arena.dupe(Class, builder.classes.items);
        return .{ .states = states, .classes = classes, .start = frag.start };
    }

    fn matchWith(self: *const Matcher, path: []const u8, scratch: *Scratch) bool {
        if (self.match_all) return true;
        scratch.ensureCapacity(self.states.len) catch return false;
        scratch.active.clearRetainingCapacity();
        closure(scratch, self, &[_]u32{self.start});
        for (path) |b| {
            if (scratch.active.items.len == 0) return false;
            scratch.next.clearRetainingCapacity();
            for (scratch.active.items) |s| {
                for (self.states[s].trans.items) |t| {
                    if (transMatches(self, t.kind, b)) {
                        // No dedup here: closure() below dedups via `seen`.
                        scratch.next.append(std.heap.page_allocator, t.target) catch {};
                    }
                }
            }
            std.mem.swap(std.ArrayListUnmanaged(u32), &scratch.active, &scratch.next);
            closure(scratch, self, scratch.active.items);
        }
        for (scratch.active.items) |s| {
            if (self.states[s].is_end) return true;
        }
        return false;
    }
};

fn transMatches(self: *const Matcher, kind: TransKind, b: u8) bool {
    return switch (kind) {
        .byte => |want| want == b,
        .any => true,
        .no_slash => b != '/',
        .cls => |idx| classMatches(self.classes[idx], b),
    };
}

fn classMatches(class: Class, b: u8) bool {
    var in_class = false;
    for (class.ranges.items) |r| {
        if (b >= r.lo and b <= r.hi) {
            in_class = true;
            break;
        }
    }
    return if (class.negated) !in_class else in_class;
}

/// Reusable NFA simulation buffers (one per matcher set; owned by the
/// GlobSet). All fields are sized to the state count.
const Scratch = struct {
    states: usize = 0,
    active: std.ArrayListUnmanaged(u32) = .empty,
    next: std.ArrayListUnmanaged(u32) = .empty,
    stack: std.ArrayListUnmanaged(u32) = .empty,
    seen: []u32 = &.{},
    gen: u32 = 0,

    fn init(arena: std.mem.Allocator, state_count: usize) !Scratch {
        return .{
            .states = state_count,
            .seen = try arena.alloc(u32, state_count),
        };
    }

    fn ensureCapacity(self: *Scratch, state_count: usize) !void {
        if (self.states >= state_count) return;
        const gpa = std.heap.page_allocator;
        if (self.seen.len > 0) gpa.free(self.seen);
        self.seen = try gpa.alloc(u32, state_count);
        self.states = state_count;
    }
};

/// Add the epsilon closure of `seeds` to `scratch.active`. Each call bumps
/// the generation so its marking never collides with a previous call.
fn closure(scratch: *Scratch, self: *const Matcher, seeds: []const u32) void {
    scratch.gen +%= 1;
    if (scratch.gen == 0) {
        // generation wrap: wipe the seen table once
        @memset(scratch.seen, 0);
        scratch.gen = 1;
    }
    const gen = scratch.gen;
    const stack = &scratch.stack;
    stack.clearRetainingCapacity();
    for (seeds) |s| {
        if (s < scratch.states and scratch.seen[s] != gen) {
            scratch.seen[s] = gen;
            stack.append(std.heap.page_allocator, s) catch {};
        }
    }
    while (stack.pop()) |s| {
        scratch.active.append(std.heap.page_allocator, s) catch {};
        for (self.states[s].eps.items) |e| {
            if (e < scratch.states and scratch.seen[e] != gen) {
                scratch.seen[e] = gen;
                stack.append(std.heap.page_allocator, e) catch {};
            }
        }
    }
}

const NfaBuilder = struct {
    arena: std.mem.Allocator,
    states: std.ArrayListUnmanaged(State),
    classes: std.ArrayListUnmanaged(Class) = .empty,

    fn emitState(self: *NfaBuilder) GlobError!u32 {
        const idx: u32 = @intCast(self.states.items.len);
        try self.states.append(self.arena, .{});
        return idx;
    }

    fn emitClass(self: *NfaBuilder, class: Class) GlobError!u32 {
        const idx: u32 = @intCast(self.classes.items.len);
        try self.classes.append(self.arena, class);
        return idx;
    }

    fn addTrans(self: *NfaBuilder, from: u32, kind: TransKind, target: u32) GlobError!void {
        try self.states.items[from].trans.append(self.arena, .{ .kind = kind, .target = target });
    }

    fn addEps(self: *NfaBuilder, from: u32, target: u32) GlobError!void {
        try self.states.items[from].eps.append(self.arena, target);
    }
};

const Frag = struct {
    start: u32,
    /// All states that may reach the fragment's continuation; patched with
    /// epsilon transitions when concatenating.
    ends: []u32,
};

fn buildFrag(builder: *NfaBuilder, tokens: []const Token) GlobError!Frag {
    var overall_start: ?u32 = null;
    var frag: ?Frag = null;
    for (tokens) |tok| {
        const next = try buildToken(builder, tok);
        if (frag) |f| {
            for (f.ends) |end| try builder.addEps(end, next.start);
        } else {
            overall_start = next.start;
        }
        frag = next;
    }
    if (frag) |f| {
        return .{ .start = overall_start orelse f.start, .ends = f.ends };
    }
    const start = try builder.emitState();
    return .{ .start = start, .ends = try dupEnds(builder, &[_]u32{start}) };
}

fn buildToken(builder: *NfaBuilder, tok: Token) GlobError!Frag {
    switch (tok) {
        .lit => |b| {
            const s0 = try builder.emitState();
            const s1 = try builder.emitState();
            try builder.addTrans(s0, .{ .byte = b }, s1);
            return .{ .start = s0, .ends = try dupEnds(builder, &[_]u32{s1}) };
        },
        .any => {
            const s0 = try builder.emitState();
            const s1 = try builder.emitState();
            try builder.addTrans(s0, .no_slash, s1);
            return .{ .start = s0, .ends = try dupEnds(builder, &[_]u32{s1}) };
        },
        .star => {
            // `*` = zero or more non-separator bytes: s0 -> loop, loop loops
            // on no_slash; s0 epsilon to loop.
            const s0 = try builder.emitState();
            const loop = try builder.emitState();
            try builder.addEps(s0, loop);
            try builder.addTrans(loop, .no_slash, loop);
            return .{ .start = s0, .ends = try dupEnds(builder, &[_]u32{loop}) };
        },
        .rec_prefix => {
            // `(?:/?|.*/)` : empty | "/" | anything ending in "/".
            const s0 = try builder.emitState();
            const loop = try builder.emitState();
            const end = try builder.emitState();
            try builder.addEps(s0, end); // empty
            try builder.addTrans(s0, .{ .byte = '/' }, end); // "/"
            try builder.addTrans(s0, .any, loop); // .*
            try builder.addTrans(loop, .any, loop);
            try builder.addTrans(loop, .{ .byte = '/' }, end);
            return .{ .start = s0, .ends = try dupEnds(builder, &[_]u32{end}) };
        },
        .rec_suffix => {
            // `/.*` : "/" followed by anything.
            const s0 = try builder.emitState();
            const loop = try builder.emitState();
            try builder.addTrans(s0, .{ .byte = '/' }, loop);
            try builder.addTrans(loop, .any, loop);
            return .{ .start = s0, .ends = try dupEnds(builder, &[_]u32{loop}) };
        },
        .rec_zz => {
            // `(?:/|/.*/)` : "/" | "/" + anything + "/".
            const s0 = try builder.emitState();
            const loop = try builder.emitState();
            const end = try builder.emitState();
            try builder.addTrans(s0, .{ .byte = '/' }, end);
            try builder.addTrans(s0, .{ .byte = '/' }, loop);
            try builder.addTrans(loop, .any, loop);
            try builder.addTrans(loop, .{ .byte = '/' }, end);
            return .{ .start = s0, .ends = try dupEnds(builder, &[_]u32{end}) };
        },
        .class => |c| {
            const s0 = try builder.emitState();
            const s1 = try builder.emitState();
            const idx = try builder.emitClass(c);
            try builder.addTrans(s0, .{ .cls = idx }, s1);
            return .{ .start = s0, .ends = try dupEnds(builder, &[_]u32{s1}) };
        },
        .alts => |alternatives| {
            const s0 = try builder.emitState();
            var ends = std.ArrayListUnmanaged(u32).empty;
            defer ends.deinit(builder.arena);
            for (alternatives) |alt| {
                if (alt.len == 0) {
                    // globset drops empty alternatives unless
                    // `empty_alternates` is set (`foo{,.txt}` does not match
                    // `foo`).
                    continue;
                }
                const f = try buildFrag(builder, alt);
                try builder.addEps(s0, f.start);
                try ends.appendSlice(builder.arena, f.ends);
            }
            if (ends.items.len == 0) {
                // All alternatives were empty: `{}` / `{,}` compile to an
                // empty regex — matches only the empty string.
                const end = try builder.emitState();
                try builder.addEps(s0, end);
                try ends.append(builder.arena, end);
            }
            return .{ .start = s0, .ends = try ends.toOwnedSlice(builder.arena) };
        },
    }
}

fn dupEnds(builder: *NfaBuilder, ends: []const u32) GlobError![]u32 {
    return builder.arena.dupe(u32, ends);
}

// ---------------------------------------------------------------------------
// Tokenizer (port of globset's Parser)
// ---------------------------------------------------------------------------

const Token = union(enum) {
    lit: u8,
    any,
    star,
    rec_prefix,
    rec_suffix,
    rec_zz,
    class: Class,
    /// Slice of token lists (arena-owned).
    alts: []const []const Token,
};

const CompileOptions = struct {
    /// `\x` escapes to a literal `x` (globset default on Unix).
    backslash_escape: bool = true,
    /// Treat unclosed `[` as a literal instead of erroring (gitignore
    /// semantics).
    allow_unclosed_class: bool = false,
};

const Parser = struct {
    arena: std.mem.Allocator,
    bytes: []const u8,
    pos: usize = 0,
    prev: ?u8 = null,
    cur: ?u8 = null,
    branches: std.ArrayListUnmanaged(TokenList) = .empty,
    alt_stack: std.ArrayListUnmanaged(usize) = .empty,
    found_unclosed_class: bool = false,
    opts: CompileOptions,

    const TokenList = std.ArrayListUnmanaged(Token);

    fn bump(self: *Parser) ?u8 {
        self.prev = self.cur;
        self.cur = if (self.pos < self.bytes.len) self.bytes[self.pos] else null;
        if (self.cur != null) self.pos += 1;
        return self.cur;
    }

    fn peek(self: *Parser) ?u8 {
        return if (self.pos < self.bytes.len) self.bytes[self.pos] else null;
    }

    fn haveTokens(self: *Parser) bool {
        return self.branches.items.len > 0 and self.branches.items[self.branches.items.len - 1].items.len > 0;
    }

    fn pushToken(self: *Parser, tok: Token) GlobError!void {
        const last = self.branches.items.len - 1;
        try self.branches.items[last].append(self.arena, tok);
    }

    fn popToken(self: *Parser) GlobError!Token {
        const last = self.branches.items.len - 1;
        return self.branches.items[last].pop() orelse return error.InvalidPattern;
    }

    fn parse(self: *Parser) GlobError![]const Token {
        try self.branches.append(self.arena, .empty);
        while (self.bump()) |c| {
            switch (c) {
                '?' => try self.pushToken(.any),
                '*' => try self.parseStar(),
                '[' => {
                    if (!self.found_unclosed_class) try self.parseClass();
                },
                '{' => try self.pushAlternate(),
                '}' => try self.popAlternate(),
                ',' => try self.parseComma(),
                '\\' => try self.parseBackslash(),
                else => try self.pushToken(.{ .lit = c }),
            }
        }
        if (self.branches.items.len > 1) return error.InvalidPattern; // unclosed alternate
        // NOTE: the token buffer stays arena-owned; never deinit it here —
        // ArenaAllocator.free() rewinds the bump pointer for the most recent
        // allocation and would reuse this memory while `toks` still points
        // into it.
        return self.branches.items[0].items;
    }

    fn pushAlternate(self: *Parser) GlobError!void {
        try self.alt_stack.append(self.arena, self.branches.items.len);
        try self.branches.append(self.arena, .empty);
    }

    fn popAlternate(self: *Parser) GlobError!void {
        const start = self.alt_stack.pop() orelse return error.InvalidPattern;
        var alts = std.ArrayListUnmanaged([]const Token).empty;
        defer alts.deinit(self.arena);
        for (self.branches.items[start..]) |*branch| {
            // Keep each branch's buffer arena-owned: the `alts` slices point
            // into it, and ArenaAllocator.free would reclaim the most recent
            // allocation (see `parse`).
            try alts.append(self.arena, branch.items);
        }
        self.branches.shrinkRetainingCapacity(start);
        try self.pushToken(.{ .alts = try alts.toOwnedSlice(self.arena) });
    }

    fn parseComma(self: *Parser) GlobError!void {
        if (self.alt_stack.items.len == 0) {
            try self.pushToken(.{ .lit = ',' });
        } else {
            try self.branches.append(self.arena, .empty);
        }
    }

    fn parseBackslash(self: *Parser) GlobError!void {
        if (self.opts.backslash_escape) {
            const c = self.bump() orelse return error.InvalidPattern; // dangling escape
            try self.pushToken(.{ .lit = c });
        } else {
            try self.pushToken(.{ .lit = '\\' });
        }
    }

    fn parseStar(self: *Parser) GlobError!void {
        const prev = self.prev;
        if (self.peek() != '*') {
            try self.pushToken(.star);
            return;
        }
        _ = self.bump(); // second '*'
        if (!self.haveTokens()) {
            // globset: `!peek.map_or(true, is_separator)` — only a non-
            // separator after `**` produces two plain stars; end-of-input
            // and `/` produce a recursive prefix.
            if (self.peek() != null and self.peek().? != '/') {
                // `**a`, `***`, `**` followed by a non-separator: two stars.
                try self.pushToken(.star);
                try self.pushToken(.star);
            } else {
                try self.pushToken(.rec_prefix);
                _ = self.bump(); // consume '/' (or None at end-of-input)
            }
            return;
        }
        if (prev == null or prev.? != '/') {
            if (self.branches.items.len <= 1 or (prev != ',' and prev != '{')) {
                try self.pushToken(.star);
                try self.pushToken(.star);
                return;
            }
        }
        const is_suffix = blk: {
            const p = self.peek();
            if (p == null) {
                _ = self.bump();
                break :blk true;
            }
            if ((p == ',' or p == '}') and self.branches.items.len >= 2) break :blk true;
            if (p == '/') {
                _ = self.bump();
                break :blk false;
            }
            try self.pushToken(.star);
            try self.pushToken(.star);
            return;
        };
        const popped = try self.popToken();
        switch (popped) {
            .rec_prefix => try self.pushToken(.rec_prefix),
            .rec_suffix => try self.pushToken(.rec_suffix),
            else => {
                if (is_suffix) {
                    try self.pushToken(.rec_suffix);
                } else {
                    try self.pushToken(.rec_zz);
                }
            },
        }
    }

    fn parseClass(self: *Parser) GlobError!void {
        // Rollback point for allow_unclosed_class.
        const saved_pos = self.pos;
        const saved_prev = self.prev;
        const saved_cur = self.cur;

        var class = Class{};
        var negated = false;
        if (self.peek()) |p| {
            if (p == '!' or p == '^') {
                negated = true;
                _ = self.bump();
            }
        }
        var first = true;
        var in_range = false;
        while (self.bump()) |c| {
            switch (c) {
                ']' => {
                    if (first) {
                        try class.ranges.append(self.arena, .{ .lo = ']', .hi = ']' });
                    } else {
                        break;
                    }
                },
                '-' => {
                    if (first) {
                        try class.ranges.append(self.arena, .{ .lo = '-', .hi = '-' });
                    } else if (in_range) {
                        const r = &class.ranges.items[class.ranges.items.len - 1];
                        r.hi = '-';
                        if (r.hi < r.lo) return error.InvalidPattern; // invalid range
                        in_range = false;
                    } else {
                        in_range = true;
                    }
                },
                else => {
                    if (in_range) {
                        const r = &class.ranges.items[class.ranges.items.len - 1];
                        r.hi = c;
                        if (r.hi < r.lo) return error.InvalidPattern;
                        in_range = false;
                    } else {
                        try class.ranges.append(self.arena, .{ .lo = c, .hi = c });
                    }
                },
            }
            first = false;
        } else {
            // Ran out of input before `]`.
            if (!self.opts.allow_unclosed_class) return error.InvalidPattern;
            self.pos = saved_pos;
            self.prev = saved_prev;
            self.cur = saved_cur;
            self.found_unclosed_class = true;
            class.ranges.deinit(self.arena);
            try self.pushToken(.{ .lit = '[' });
            return;
        }
        if (in_range) {
            // trailing '-' is a literal
            try class.ranges.append(self.arena, .{ .lo = '-', .hi = '-' });
        }
        class.negated = negated;
        try self.pushToken(.{ .class = class });
    }
};

fn parseTokens(arena: std.mem.Allocator, pattern: []const u8, opts: CompileOptions) GlobError![]const Token {
    var parser = Parser{
        .arena = arena,
        .bytes = pattern,
        .opts = opts,
    };
    return parser.parse();
}

// ---------------------------------------------------------------------------
// GlobSet: a compiled set of patterns (globset GlobSet equivalent)
// ---------------------------------------------------------------------------

/// Minimal spinlock (Zig 0.16 removed `std.Thread.Mutex`; the std.Io.Mutex
/// requires an Io handle, which this pure module must not depend on).
/// Contention is rare: matches are normally performed from one thread per
/// walk, and the lock only serializes concurrent matcher users.
pub const SpinLock = struct {
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    pub fn lock(self: *SpinLock) void {
        while (self.state.swap(1, .acquire) != 0) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *SpinLock) void {
        _ = self.state.swap(0, .release);
    }
};

pub const GlobSet = struct {
    arena: std.heap.ArenaAllocator,
    matchers: std.ArrayListUnmanaged(Matcher) = .empty,
    scratch: Scratch = .{},
    mutex: SpinLock = .{},

    pub fn init(backing: std.mem.Allocator) GlobSet {
        return .{ .arena = std.heap.ArenaAllocator.init(backing), .matchers = .empty };
    }

    pub fn deinit(self: *GlobSet) void {
        if (self.scratch.states > 0) {
            std.heap.page_allocator.free(self.scratch.seen);
            self.scratch.states = 0;
        }
        self.matchers.deinit(self.arena.allocator());
        self.arena.deinit();
    }

    /// Compile and add a pattern. `literal_separator` semantics are always
    /// on; `opts` controls escaping and unclosed-class tolerance.
    pub fn addWithOptions(self: *GlobSet, pattern: []const u8, opts: CompileOptions) GlobError!void {
        const m = try Matcher.compile(self.arena.allocator(), pattern, opts);
        try self.matchers.append(self.arena.allocator(), m);
    }

    /// Compile and add a pattern with walker defaults (backslash escapes,
    /// unclosed classes rejected).
    pub fn add(self: *GlobSet, pattern: []const u8) GlobError!void {
        try self.addWithOptions(pattern, .{});
    }

    pub fn isEmpty(self: *const GlobSet) bool {
        return self.matchers.items.len == 0;
    }

    pub fn len(self: *const GlobSet) usize {
        return self.matchers.items.len;
    }

    pub fn isMatch(self: *const GlobSet, path: []const u8) bool {
        var indices = std.ArrayListUnmanaged(u32).empty;
        defer indices.deinit(std.heap.page_allocator);
        _ = self.matchIndices(path, &indices);
        return indices.items.len > 0;
    }

    /// Append the index of every pattern that matches `path`, in pattern
    /// order. Used by the gitignore matcher, which needs "last match wins"
    /// semantics (iterate the result in reverse).
    pub fn matchIndices(self: *const GlobSet, path: []const u8, out: *std.ArrayListUnmanaged(u32)) bool {
        // The only mutable state (lock + simulation scratch) is serialized by
        // the spinlock below; const-casting here keeps the matcher usable
        // through shared/const references, matching globset's `&self` API.
        const self_mut: *GlobSet = @constCast(self);
        self_mut.mutex.lock();
        defer self_mut.mutex.unlock();
        var any = false;
        for (self.matchers.items, 0..) |*m, i| {
            if (m.matchWith(path, &self_mut.scratch)) {
                any = true;
                out.append(std.heap.page_allocator, @intCast(i)) catch {};
            }
        }
        return any;
    }
};

// ---------------------------------------------------------------------------
// glob_util.rs port: normalization, depth bounds, fast paths
// ---------------------------------------------------------------------------

pub const FastPath = union(enum) {
    /// Matches any path regardless of depth or name (`**`, `**/*`).
    all,
    /// Matches only root-level paths (no `/`), regardless of name (`*`).
    root_only,
    /// Matches by extension at any depth (`**/*.ext`, `**/*.{a,b}`).
    extension: []const []const u8,
    /// Matches by extension only at the root level (`*.ext`, `*.{a,b}`).
    root_extension: []const []const u8,
    /// Matches a literal basename at any depth (`**/name`).
    basename: []const u8,
    /// Matches a literal basename only at the root level (bare `name`).
    root_basename: []const u8,
    /// Falls back to full glob matching.
    full,
};

/// Compiled glob filter with cheap paths for common basename/extension
/// queries (port of `glob_util::CompiledGlob`).
pub const CompiledGlob = struct {
    arena: std.heap.ArenaAllocator,
    fast: FastPath,
    set: GlobSet,

    pub fn compile(backing: std.mem.Allocator, glob_pattern: []const u8, recursive: bool) GlobError!CompiledGlob {
        var self = CompiledGlob{
            .arena = std.heap.ArenaAllocator.init(backing),
            .fast = .full,
            .set = GlobSet.init(backing),
        };
        errdefer {
            self.set.deinit();
            self.arena.deinit();
        }
        const pattern = try buildGlobPattern(backing, glob_pattern, recursive);
        defer backing.free(pattern);
        try self.set.add(pattern);
        self.fast = try classifyFastPath(self.arena.allocator(), pattern);
        return self;
    }

    pub fn deinit(self: *CompiledGlob) void {
        self.set.deinit();
        self.arena.deinit();
    }

    /// Return whether the normalized relative path matches this glob.
    pub fn isMatch(self: *CompiledGlob, path: []const u8) bool {
        switch (self.fast) {
            .all => return true,
            .root_only => return !containsSlash(path),
            .extension => |exts| return extInList(pathExtension(path), exts),
            .root_extension => |exts| {
                if (containsSlash(path)) return false;
                return extInList(pathExtension(path), exts);
            },
            .basename => |name| {
                const base = lastComponent(path);
                return std.mem.eql(u8, base, name);
            },
            .root_basename => |name| return std.mem.eql(u8, path, name),
            .full => return self.set.isMatch(path),
        }
    }
};

/// Compile a glob pattern string into a `CompiledGlob`.
///
/// When `recursive` is true, simple patterns (no path separators, no leading
/// `**`) are automatically prefixed with `**/`.
pub fn compileGlob(alloc: std.mem.Allocator, glob_pattern: []const u8, recursive: bool) GlobError!CompiledGlob {
    return CompiledGlob.compile(alloc, glob_pattern, recursive);
}

/// Like `compileGlob`, but accepts an optional pattern — returns null when
/// the input is null, empty, or whitespace-only.
pub fn tryCompileGlob(alloc: std.mem.Allocator, maybe_glob: ?[]const u8, recursive: bool) GlobError!?CompiledGlob {
    const trimmed = trimWhitespace(maybe_glob orelse return null);
    if (trimmed.len == 0) return null;
    return try compileGlob(alloc, trimmed, recursive);
}

/// Normalize a raw glob string: fix path separators, optionally prepend `**/`
/// for recursive matching, and close any unclosed `{` alternation groups.
pub fn buildGlobPattern(alloc: std.mem.Allocator, glob_pattern: []const u8, recursive: bool) ![]u8 {
    var normalized = std.ArrayListUnmanaged(u8).empty;
    defer normalized.deinit(alloc);
    try normalized.appendSlice(alloc, glob_pattern);
    // Replace `\` with `/` (path separator normalization).
    if (std.mem.indexOfScalar(u8, normalized.items, '\\')) |_| {
        for (normalized.items) |*b| {
            if (b.* == '\\') b.* = '/';
        }
    }
    const has_slash = std.mem.indexOfScalar(u8, normalized.items, '/') != null;
    const starts_doublestar = normalized.items.len >= 2 and normalized.items[0] == '*' and normalized.items[1] == '*';
    const pattern = if (!recursive or has_slash or starts_doublestar or isExactBraceUnion(normalized.items))
        normalized.items
    else blk: {
        const full = try alloc.alloc(u8, normalized.items.len + 3);
        full[0] = '*';
        full[1] = '*';
        full[2] = '/';
        @memcpy(full[3..], normalized.items);
        break :blk full;
    };
    defer if (pattern.ptr != normalized.items.ptr) alloc.free(pattern);
    return fixUnclosedBraces(alloc, pattern);
}

/// Maximum walk depth (path components) a normalized glob pattern can match,
/// or `maxInt(usize)` when unbounded.
///
/// `**` matches any number of components and `{...}` alternations may contain
/// `/`, so both disable the bound.
pub fn walkDepthBound(pattern: []const u8) usize {
    if (std.mem.indexOf(u8, pattern, "**") != null or std.mem.indexOfScalar(u8, pattern, '{') != null) {
        return std.math.maxInt(usize);
    }
    var segments: usize = 0;
    var iter = std.mem.splitScalar(u8, pattern, '/');
    while (iter.next()) |seg| {
        if (seg.len > 0) segments += 1;
    }
    return @max(segments, 1);
}

/// Close unclosed `{` alternation groups in a glob pattern: append the
/// missing closing braces.
fn fixUnclosedBraces(alloc: std.mem.Allocator, pattern: []const u8) ![]u8 {
    var opens: usize = 0;
    var closes: usize = 0;
    for (pattern) |c| {
        if (c == '{') opens += 1 else if (c == '}') closes += 1;
    }
    if (opens <= closes) return alloc.dupe(u8, pattern);
    const out = try alloc.alloc(u8, pattern.len + (opens - closes));
    @memcpy(out[0..pattern.len], pattern);
    @memset(out[pattern.len..], '}');
    return out;
}

/// True when the pattern is exactly `{literal,...}` with no glob
/// metacharacters in the inner list.
fn isExactBraceUnion(pattern: []const u8) bool {
    if (pattern.len < 2 or pattern[0] != '{' or pattern[pattern.len - 1] != '}') return false;
    const inner = pattern[1 .. pattern.len - 1];
    if (inner.len == 0) return false;
    for (inner) |c| {
        switch (c) {
            '*', '?', '[', ']', '{', '}' => return false,
            else => {},
        }
    }
    return true;
}

fn classifyFastPath(arena: std.mem.Allocator, pattern: []const u8) GlobError!FastPath {
    if (std.mem.eql(u8, pattern, "**") or std.mem.eql(u8, pattern, "**/*")) {
        return .all;
    }
    if (std.mem.eql(u8, pattern, "*")) {
        return .root_only;
    }
    if (std.mem.startsWith(u8, pattern, "**/*.")) {
        const ext = pattern["**/*.".len..];
        if (isLiteralComponent(ext)) {
            return .{ .extension = try singleList(arena, ext) };
        }
    } else if (std.mem.startsWith(u8, pattern, "*.")) {
        const ext = pattern["*.".len..];
        if (isLiteralComponent(ext)) {
            return .{ .root_extension = try singleList(arena, ext) };
        }
    }
    if (std.mem.startsWith(u8, pattern, "**/*.{")) {
        if (std.mem.endsWith(u8, pattern, "}")) {
            const inner = pattern["**/*.{".len .. pattern.len - 1];
            if (try literalCsv(arena, inner)) |exts| {
                return .{ .extension = exts };
            }
        }
    } else if (std.mem.startsWith(u8, pattern, "*.{")) {
        if (std.mem.endsWith(u8, pattern, "}")) {
            const inner = pattern["*.{".len .. pattern.len - 1];
            if (try literalCsv(arena, inner)) |exts| {
                return .{ .root_extension = exts };
            }
        }
    }
    if (std.mem.startsWith(u8, pattern, "**/")) {
        const name = pattern["**/".len..];
        if (isLiteralPath(name)) {
            return .{ .basename = try arena.dupe(u8, name) };
        }
    } else if (isLiteralPath(pattern)) {
        return .{ .root_basename = try arena.dupe(u8, pattern) };
    }
    return .full;
}

fn singleList(arena: std.mem.Allocator, item: []const u8) GlobError![]const []const u8 {
    const outer = try arena.alloc([]const u8, 1);
    outer[0] = try arena.dupe(u8, item);
    return outer;
}

/// Split `inner` on `,`; returns the list only when every element is
/// non-empty and a literal component.
fn literalCsv(arena: std.mem.Allocator, inner: []const u8) GlobError!?[]const []const u8 {
    var parts = std.ArrayListUnmanaged([]const u8).empty;
    defer parts.deinit(arena);
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, inner, ',');
    while (it.next()) |part| {
        count += 1;
        if (part.len == 0 or !isLiteralComponent(part)) return null;
        try parts.append(arena, try arena.dupe(u8, part));
    }
    if (parts.items.len == 0 or parts.items.len != count) return null;
    return try parts.toOwnedSlice(arena);
}

/// Extension of the last path component (without the dot), or null.
/// Mirrors glob_util's `path_extension` — a name of `.rs` yields `rs`.
fn pathExtension(path: []const u8) ?[]const u8 {
    const base = lastComponent(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return null;
    const ext = base[dot + 1 ..];
    if (ext.len == 0) return null;
    return ext;
}

fn extInList(ext: ?[]const u8, exts: []const []const u8) bool {
    const e = ext orelse return false;
    for (exts) |candidate| {
        if (std.mem.eql(u8, e, candidate)) return true;
    }
    return false;
}

fn lastComponent(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    return if (slash) |i| path[i + 1 ..] else path;
}

fn containsSlash(path: []const u8) bool {
    return std.mem.indexOfScalar(u8, path, '/') != null;
}

/// True when `value` is a non-empty literal component: no glob
/// metacharacters and no path separator.
fn isLiteralComponent(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |c| {
        switch (c) {
            '*', '?', '[', ']', '{', '}', '/', '\\' => return false,
            else => {},
        }
    }
    return true;
}

/// True when `value` is a literal single path component (basename fast path
/// safety check).
fn isLiteralPath(value: []const u8) bool {
    return isLiteralComponent(value);
}

fn trimWhitespace(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectMatch(pattern: []const u8, path: []const u8) !void {
    var set = GlobSet.init(testing.allocator);
    defer set.deinit();
    try set.add(pattern);
    try testing.expect(set.isMatch(path));
}

fn expectNoMatch(pattern: []const u8, path: []const u8) !void {
    var set = GlobSet.init(testing.allocator);
    defer set.deinit();
    try set.add(pattern);
    try testing.expect(!set.isMatch(path));
}

// -- glob_util.rs ported tests ----------------------------------------------

test "simple pattern gets recursive prefix" {
    const out = try buildGlobPattern(testing.allocator, "*.ts", true);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("**/*.ts", out);
}

test "pattern with path stays as is" {
    const out = try buildGlobPattern(testing.allocator, "src/*.ts", true);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("src/*.ts", out);
}

test "already recursive pattern unchanged" {
    const out = try buildGlobPattern(testing.allocator, "**/*.rs", true);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("**/*.rs", out);
}

test "non recursive keeps simple pattern" {
    const out = try buildGlobPattern(testing.allocator, "*.ts", false);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("*.ts", out);
}

test "walk depth bound counts segments for bounded patterns" {
    try testing.expectEqual(@as(usize, 1), walkDepthBound("*"));
    try testing.expectEqual(@as(usize, 1), walkDepthBound("*.json"));
    try testing.expectEqual(@as(usize, 2), walkDepthBound("dir/*.ts"));
    try testing.expectEqual(@as(usize, 3), walkDepthBound("a/*/c.txt"));
}

test "walk depth bound unbounded for recursive and brace patterns" {
    try testing.expectEqual(std.math.maxInt(usize), walkDepthBound("**/*"));
    try testing.expectEqual(std.math.maxInt(usize), walkDepthBound("src/**/*.ts"));
    try testing.expectEqual(std.math.maxInt(usize), walkDepthBound("{a/b,c}/d.txt"));
}

test "compiled non-recursive extension glob matches only root files" {
    var g = try compileGlob(testing.allocator, "*.rs", false);
    defer g.deinit();
    try testing.expect(g.isMatch("lib.rs"));
    try testing.expect(!g.isMatch("src/lib.rs"));
    try testing.expect(!g.isMatch("lib.ts"));
}

test "compiled recursive extension glob matches nested files" {
    var g = try compileGlob(testing.allocator, "*.rs", true);
    defer g.deinit();
    try testing.expect(g.isMatch("lib.rs"));
    try testing.expect(g.isMatch("src/lib.rs"));
    try testing.expect(g.isMatch("src/nested/lib.rs"));
    try testing.expect(!g.isMatch("src/lib.ts"));
}

test "backslashes normalized" {
    const out = try buildGlobPattern(testing.allocator, "src\\**\\*.ts", true);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("src/**/*.ts", out);
}

test "unclosed brace gets closed" {
    const out = try buildGlobPattern(testing.allocator, "*.{ts,tsx,js", true);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("**/*.{ts,tsx,js}", out);
}

test "deeply unclosed braces all closed" {
    const out = try buildGlobPattern(testing.allocator, "{a,{b,c}", true);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("**/{a,{b,c}}", out);
}

test "balanced braces unchanged" {
    const out = try buildGlobPattern(testing.allocator, "*.{ts,js}", true);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("**/*.{ts,js}", out);
}

test "exact brace union stays non recursive" {
    const out = try buildGlobPattern(testing.allocator, "{alpha.txt,beta.txt}", true);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("{alpha.txt,beta.txt}", out);
}

test "glob brace union still gets recursive prefix" {
    const out = try buildGlobPattern(testing.allocator, "{*.ts,*.tsx}", true);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("**/{*.ts,*.tsx}", out);
}

test "compile glob accepts valid pattern and fixes unclosed brace" {
    var g = try compileGlob(testing.allocator, "*.{ts,tsx,js", true);
    defer g.deinit();
    try testing.expect(g.isMatch("a.ts"));
}

test "try compile glob rejects empty and whitespace" {
    try testing.expect((try tryCompileGlob(testing.allocator, null, true)) == null);
    try testing.expect((try tryCompileGlob(testing.allocator, "", true)) == null);
    try testing.expect((try tryCompileGlob(testing.allocator, "   ", true)) == null);
    var g = (try tryCompileGlob(testing.allocator, "*.ts", true)).?;
    defer g.deinit();
    try testing.expect(g.isMatch("x/y.ts"));
}

// -- globset semantics (oracle-verified against globset 0.4.20) -------------

test "star does not cross separator" {
    try expectMatch("*.rs", "lib.rs");
    try expectNoMatch("*.rs", "src/lib.rs");
    try expectMatch("src/*.ts", "src/foo.ts");
    try expectNoMatch("src/*.ts", "src/a/b.ts");
    try expectNoMatch("some/*/needle.txt", "some/needle.txt");
    try expectMatch("some/*/needle.txt", "some/one/needle.txt");
    try expectNoMatch("some/*/needle.txt", "some/one/two/needle.txt");
}

test "question mark matches single byte" {
    try expectMatch("a?c", "abc");
    try expectNoMatch("a?c", "ac");
    try expectNoMatch("a?c", "a/c");
}

test "doublestar recursive prefix" {
    try expectMatch("**/test", "test");
    try expectMatch("**/test", "one/test");
    try expectMatch("**/test", "one/two/test");
    try expectNoMatch("**/test", "one/two/notest");
    try expectNoMatch("**/foo", "foofoo");
}

test "doublestar recursive infix" {
    try expectMatch("some/**/needle.txt", "some/needle.txt");
    try expectMatch("some/**/needle.txt", "some/one/needle.txt");
    try expectMatch("some/**/needle.txt", "some/one/two/needle.txt");
    try expectNoMatch("some/**/needle.txt", "some/other/notthis.txt");
    try expectMatch("a/**/b", "a/b");
    try expectMatch("a/**/b", "a/x/b");
    try expectMatch("a/**/b", "a/x/y/b");
    try expectNoMatch("a/**/b", "ab");
    try expectMatch("a/**/**/b", "a/x/y/b");
}

test "doublestar recursive suffix" {
    try expectMatch("a/**", "a/");
    try expectMatch("a/**", "a/one");
    try expectMatch("a/**", "a/one/two");
    try expectNoMatch("a/**", "a");
    try expectMatch("test/**", "test/");
    try expectMatch("test/**", "test/one");
    try expectNoMatch("foo/**", "foo");
}

test "bare doublestar matches everything" {
    try expectMatch("**", "abcde");
    try expectMatch("**", "");
    try expectMatch("**", "/x/.asdf");
    try expectMatch("**/", "anything");
    try expectMatch("**/*", "abc");
    try expectMatch("**/*", "a/b/c");
}

test "consecutive stars behave like globset" {
    try expectMatch("a**b", "ab");
    try expectMatch("a**b", "aXYb");
    try expectNoMatch("a**b", "aX/Yb");
    try expectMatch("***", "abc");
    try expectMatch("**a", "ba");
}

test "character classes" {
    try expectMatch("a[0-9]b", "a0b");
    try expectMatch("a[0-9]b", "a9b");
    try expectNoMatch("a[0-9]b", "a_b");
    try expectMatch("a[!0-9]b", "a_b");
    try expectNoMatch("a[!0-9]b", "a0b");
    try expectMatch("[a-z123]", "1");
    try expectMatch("[abc-]", "-");
    try expectMatch("[-abc]", "-");
    try expectMatch("[-a-c]", "b");
    try expectMatch("[a-c-]", "b");
    try expectMatch("[-]", "-");
    try expectMatch("[*]", "*");
    try expectMatch("[+]", "+");
}

test "class can match separator, negated class matches separator" {
    // globset: `abc[/]def` matches `abc/def` even with literal_separator,
    // and a negated class matches `/` too.
    try expectMatch("abc[/]def", "abc/def");
    try expectNoMatch("abc?def", "abc/def");
    try expectMatch("a[^0-9]b", "a/b");
}

test "alternation" {
    try expectMatch("{a,b}", "a");
    try expectMatch("{a,b}", "b");
    try expectNoMatch("{a,b}", "c");
    try expectMatch("{a,{b,c}}", "a");
    try expectMatch("{a,{b,c}}", "b");
    try expectMatch("{a,{b,c}}", "c");
    try expectNoMatch("{a,{b,c}}", "bc");
    try expectMatch("{a,b{c,d}}", "bc");
    try expectMatch("{a,b{c,d}}", "bd");
    try expectMatch("{a,b{c,d}}", "a");
    try expectMatch("{**/src/**,foo}", "abc/src/bar");
    try expectMatch("{**/src/**,foo}", "foo");
    try expectMatch("{*.foo,*.bar,*.wat}", "test.foo");
    try expectMatch("{*.foo,*.bar,*.wat}", "test.wat");
    try expectNoMatch("{*.foo,*.bar,*.wat}", "test.baz");
    try expectMatch("foo{,.txt}", "foo.txt");
    try expectNoMatch("foo{,.txt}", "foo");
    try expectMatch("{foo}", "foo");
    try expectMatch("{}", "");
    try expectMatch("{,}", "");
    try expectMatch("{a,b{c,d}}", "bc");
    try expectMatch("{a,b{c,d}}", "bd");
}

test "escapes" {
    try expectMatch("\\[", "[");
    try expectMatch("\\?", "?");
    try expectMatch("\\*", "*");
    try expectMatch("_\\[_\\]_\\?_\\*_!_", "_[_]_?_*_!_");
    try expectMatch("\\a", "a");
}

test "unclosed class rejected by default" {
    var set = GlobSet.init(testing.allocator);
    defer set.deinit();
    try testing.expectError(error.InvalidPattern, set.add("[abc"));
}

test "unclosed class literal under gitignore options" {
    var set = GlobSet.init(testing.allocator);
    defer set.deinit();
    try set.addWithOptions("[abc", .{ .allow_unclosed_class = true });
    try testing.expect(set.isMatch("[abc"));
    try testing.expect(!set.isMatch("abc"));
}

test "unclosed alternate rejected" {
    var set = GlobSet.init(testing.allocator);
    defer set.deinit();
    try testing.expectError(error.InvalidPattern, set.add("{a,b"));
}

test "empty pattern matches only empty path" {
    var set = GlobSet.init(testing.allocator);
    defer set.deinit();
    try set.add("");
    try testing.expect(set.isMatch(""));
    try testing.expect(!set.isMatch("a"));
}

test "globset byte semantics for non-ascii literals" {
    // `?` matches one byte; a three-byte UTF-8 char needs three `?`.
    try expectMatch("☃", "☃");
    try expectNoMatch("?", "☃");
    try expectNoMatch("??", "☃");
    try expectMatch("???", "☃");
}

test "fast path and full matcher agree" {
    const patterns = [_][]const u8{
        "**",         "**/*",      "*",       "*.rs",         "**/*.rs",
        "**/*.{a,b}", "*.{ts,js}", "**/name", "name",         "src/*.ts",
        "a/*/c.txt",  "**/a/**/b", "{x,y}/z", "*.{ts,jsx,js",
    };
    const paths = [_][]const u8{ "lib.rs", "src/lib.rs", "name", "a/b/name", "deep/thing.a", "deep/thing.b", "deep/thing.c", "top.ts", "top.jsx", "a/x/c.txt", "x/z", "y/z", "x", "src/foo.txt", "" };
    for (patterns) |p| {
        var cg = try compileGlob(testing.allocator, p, false);
        defer cg.deinit();
        // Recompile the exact same pattern into a plain GlobSet for comparison.
        const normalized = try buildGlobPattern(testing.allocator, p, false);
        defer testing.allocator.free(normalized);
        var set = GlobSet.init(testing.allocator);
        defer set.deinit();
        try set.add(normalized);
        for (paths) |path| {
            try testing.expectEqual(set.isMatch(path), cg.isMatch(path));
        }
    }
}

test "globset: gitignore-style patterns" {
    // The `ignore` crate translates a gitignore line `ignored.txt` to
    // `**/ignored.txt`; `ignored/` to `**/ignored` (dir-only).
    try expectMatch("**/ignored.txt", "ignored.txt");
    try expectMatch("**/ignored.txt", "sub/ignored.txt");
    try expectMatch("**/ignored", "ignored");
    try expectMatch("**/ignored", "sub/ignored");
    try expectNoMatch("**/ignored", "sub/notignored");
    // Anchored: `/foo.txt` -> `foo.txt` matches only at the root.
    try expectMatch("foo.txt", "foo.txt");
    try expectNoMatch("foo.txt", "sub/foo.txt");
    // `abc/**` -> `abc/*` appended: matches contents but not `abc` itself.
    try expectMatch("abc/*", "abc/def");
    try expectNoMatch("abc/*", "abc");
    // `**/foo` must not match `foofoo`.
    try expectNoMatch("**/foo", "foofoo");
}
