//! Always-on circular buffer profiler for work scheduling (Zig port of
//! `crates/pi-natives/src/prof.rs`).
//!
//! Samples are continuously collected into a fixed-size circular buffer
//! (10k entries, ~60s at high activity). Call `getWorkProfile()` to retrieve
//! the last N seconds of profiling data as a JS object with:
//!   - `folded`      — folded-stack format for flamegraph tools (`a;b;c N` per
//!                     line, sorted by aggregated duration, µs)
//!   - `summary`     — markdown summary (window, total, per-region table)
//!   - `svg`         — flamegraph SVG (when samples exist), undefined otherwise
//!   - `totalMs`     — sum of sample durations (µs → ms, f64)
//!   - `sampleCount` — number of samples in the window (u32)
//!
//! Region recording mirrors the Rust side's `profile_region` guard: nested
//! regions accumulate on a thread-local stack and each sample snapshots the
//! full stack (root → leaf) at drop time. A `region(name, durationNs)` helper
//! is also provided for callers that already know their own duration.

const std = @import("std");
const napi = @import("napi.zig");

const c_alloc = std.heap.c_allocator;

/// Maximum samples to keep (roughly 60s at high activity).
const MAX_SAMPLES: usize = 10_000;

/// Maximum nesting depth for the thread-local region stack.
const MAX_DEPTH: usize = 16;

/// Monotonic timestamp in nanoseconds (CLOCK_MONOTONIC).
fn nowMonotonicNs() i128 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts) != 0) return 0;
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

/// Process start time (monotonic ns) for relative timestamps. Initialized
/// lazily under `g_buffer_mutex`, so it is race-free.
var process_start_ns: i128 = 0;
var process_start_set = false;

fn ensureProcessStartLocked() void {
    if (!process_start_set) {
        process_start_ns = nowMonotonicNs();
        process_start_set = true;
    }
}

/// A single profiling sample with timing data. `stack` is an owned array of
/// owned region-name strings (root → leaf); `freeSample` releases it.
const Sample = struct {
    stack: []const []const u8,
    duration_us: u64,
    timestamp_us: u64,
};

fn buildSample(
    alloc: std.mem.Allocator,
    names: []const []const u8,
    leaf: ?[]const u8,
    duration_us: u64,
    timestamp_us: u64,
) !Sample {
    const extra: usize = if (leaf != null) 1 else 0;
    const stack = try alloc.alloc([]const u8, names.len + extra);
    var filled: usize = 0;
    errdefer {
        for (stack[0..filled]) |nm| alloc.free(nm);
        alloc.free(stack);
    }
    for (names, 0..) |nm, i| {
        stack[i] = try alloc.dupe(u8, nm);
        filled += 1;
    }
    if (leaf) |l| {
        stack[names.len] = try alloc.dupe(u8, l);
        filled += 1;
    }
    return .{ .stack = stack, .duration_us = duration_us, .timestamp_us = timestamp_us };
}

fn freeSample(alloc: std.mem.Allocator, s: Sample) void {
    for (s.stack) |nm| alloc.free(nm);
    alloc.free(s.stack);
}

/// Circular buffer of profiling samples.
const CircularBuffer = struct {
    samples: std.ArrayList(Sample) = .empty,
    write_pos: usize = 0,
    count: usize = 0,

    fn push(self: *CircularBuffer, sample: Sample) void {
        if (self.samples.items.len < MAX_SAMPLES) {
            self.samples.append(c_alloc, sample) catch {
                // Out of memory: drop the sample, free its stack.
                freeSample(c_alloc, sample);
            };
        } else {
            freeSample(c_alloc, self.samples.items[self.write_pos]);
            self.samples.items[self.write_pos] = sample;
        }
        self.write_pos = (self.write_pos + 1) % MAX_SAMPLES;
        self.count +|= 1;
    }
};

var g_buffer: CircularBuffer = .{};
var g_buffer_mutex: std.c.pthread_mutex_t = .{};

fn lockBuffer() void {
    _ = std.c.pthread_mutex_lock(&g_buffer_mutex);
}

fn unlockBuffer() void {
    _ = std.c.pthread_mutex_unlock(&g_buffer_mutex);
}

// ─────────────────────────────────────────────────────────────────────────────
// Record API (for future Zig modules)
// ─────────────────────────────────────────────────────────────────────────────

threadlocal var region_stack: [MAX_DEPTH][]const u8 = undefined;
threadlocal var region_depth: usize = 0;

/// RAII guard that records a timing sample when `deinit` is called. Mirrors
/// Rust's `ProfileGuard`: `begin` pushes the region onto the thread-local
/// stack, `deinit` snapshots the full stack with the elapsed duration and
/// pops. `name` must outlive `deinit` (pass a string literal, mirroring
/// Rust's `&'static str`).
pub const ProfileGuard = struct {
    region: []const u8,
    start_ns: i128,
    recorded: bool,

    pub fn begin(name: []const u8) ProfileGuard {
        if (region_depth < region_stack.len) {
            region_stack[region_depth] = name;
            region_depth += 1;
        }
        return .{ .region = name, .start_ns = nowMonotonicNs(), .recorded = false };
    }

    /// Record the region's duration and pop the thread-local stack. Safe to
    /// call multiple times (only the first records).
    pub fn deinit(self: *ProfileGuard) void {
        if (self.recorded) return;
        self.recorded = true;
        const elapsed_ns = nowMonotonicNs() - self.start_ns;
        const duration_us: u64 = @intCast(@max(elapsed_ns, 0) / std.time.ns_per_us);
        recordSample(region_stack[0..region_depth], null, duration_us);
        if (region_depth > 0 and std.mem.eql(u8, region_stack[region_depth - 1], self.region)) {
            region_depth -= 1;
        }
    }
};

/// Mirror of Rust's `profile_region`: returns a guard that records timing on
/// drop. Use `var g = prof.profileRegion("work"); defer g.deinit();`.
pub fn profileRegion(name: []const u8) ProfileGuard {
    return ProfileGuard.begin(name);
}

/// Record a region with a caller-supplied duration in nanoseconds. The
/// sample's stack is the current thread-local region stack plus `name` as the
/// leaf, so calls inside an active `ProfileGuard` scope nest correctly.
/// `name` only needs to live for the duration of the call.
pub fn region(name: []const u8, duration_ns: u64) void {
    recordSample(region_stack[0..region_depth], name, duration_ns / std.time.ns_per_us);
}

/// Append a sample to the process-global buffer. `names` are borrowed
/// thread-local stack entries; they are copied into the sample.
fn recordSample(names: []const []const u8, leaf: ?[]const u8, duration_us: u64) void {
    lockBuffer();
    defer unlockBuffer();
    ensureProcessStartLocked();
    const now_us: u64 = @intCast(@divTrunc(nowMonotonicNs() - process_start_ns, std.time.ns_per_us));
    const sample = buildSample(c_alloc, names, leaf, duration_us, now_us) catch return;
    g_buffer.push(sample);
}

/// Test helper: clear the global buffer. Only used by this module's tests.
fn resetBufferForTest() void {
    lockBuffer();
    defer unlockBuffer();
    for (g_buffer.samples.items) |*s| freeSample(c_alloc, s.*);
    g_buffer.samples.items.len = 0;
    g_buffer.write_pos = 0;
    g_buffer.count = 0;
}

// ─────────────────────────────────────────────────────────────────────────────
// Work Profile Results
// ─────────────────────────────────────────────────────────────────────────────

/// One aggregated folded-stack line (key = `;`-joined frames).
const FoldedEntry = struct { key: []const u8, value: u64 };

/// One region-table row (leaf frame of each stack).
const RegionEntry = struct { region: []const u8, time_us: u64, calls: usize };

/// Folded stack format for flamegraph tools: one `stack;joined;frames value`
/// line per distinct stack, sorted by aggregated µs descending. Empty-stack
/// samples are skipped (they carry no region information).
fn generateFolded(alloc: std.mem.Allocator, samples: []const Sample) ![]u8 {
    var agg = std.StringHashMap(u64).init(alloc);
    defer agg.deinit();
    var keys = std.ArrayList([]const u8).empty;
    defer {
        for (keys.items) |k| alloc.free(k);
        keys.deinit(alloc);
    }

    for (samples) |s| {
        if (s.stack.len == 0) continue;
        const key = try std.mem.join(alloc, ";", s.stack);
        errdefer alloc.free(key);
        const gop = try agg.getOrPut(key);
        if (gop.found_existing) {
            alloc.free(key);
        } else {
            gop.key_ptr.* = key;
            gop.value_ptr.* = 0;
            try keys.append(alloc, key);
        }
        gop.value_ptr.* += s.duration_us;
    }

    var entries = std.ArrayList(FoldedEntry).empty;
    defer entries.deinit(alloc);
    var it = agg.iterator();
    while (it.next()) |e| {
        try entries.append(alloc, .{ .key = e.key_ptr.*, .value = e.value_ptr.* });
    }
    std.mem.sort(FoldedEntry, entries.items, {}, foldedLessThan);

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    for (entries.items) |e| {
        try out.print(alloc, "{s} {d}\n", .{ e.key, e.value });
    }
    return out.toOwnedSlice(alloc);
}

fn foldedLessThan(_: void, a: FoldedEntry, b: FoldedEntry) bool {
    return a.value > b.value;
}

/// Markdown summary of profiling results, matching the Rust side's exact
/// structure: header, window, total work time, sample count, then a
/// per-region table (leaf frame of each stack) sorted by time descending.
fn generateSummary(alloc: std.mem.Allocator, samples: []const Sample, window_ms: f64) ![]u8 {
    const RegionAgg = struct { time_us: u64, calls: usize };
    var by_region = std.StringHashMap(RegionAgg).init(alloc);
    defer by_region.deinit();

    for (samples) |s| {
        if (s.stack.len == 0) continue;
        const leaf = s.stack[s.stack.len - 1];
        const gop = try by_region.getOrPut(leaf);
        if (!gop.found_existing) {
            gop.key_ptr.* = leaf;
            gop.value_ptr.* = .{ .time_us = 0, .calls = 0 };
        }
        gop.value_ptr.*.time_us += s.duration_us;
        gop.value_ptr.*.calls += 1;
    }

    var entries = std.ArrayList(RegionEntry).empty;
    defer entries.deinit(alloc);
    var it = by_region.iterator();
    while (it.next()) |e| {
        try entries.append(alloc, .{
            .region = e.key_ptr.*,
            .time_us = e.value_ptr.*.time_us,
            .calls = e.value_ptr.*.calls,
        });
    }
    std.mem.sort(RegionEntry, entries.items, {}, summaryLessThan);

    var total_us: u64 = 0;
    for (entries.items) |e| total_us += e.time_us;
    const total_ms: f64 = @as(f64, @floatFromInt(total_us)) / 1000.0;

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "# Work Profile Summary\n\n");
    try out.print(alloc, "Window: {d:.1}ms\n", .{window_ms});
    try out.print(alloc, "Total work time: {d:.1}ms\n", .{total_ms});
    try out.print(alloc, "Samples: {d}\n", .{samples.len});
    try out.appendSlice(alloc, "\n## Time by Region\n\n");
    try out.appendSlice(alloc, "| Region | Time (ms) | % | Calls |\n");
    // Rust builds an array of lines joined by "\n" — no trailing newline.
    try out.appendSlice(alloc, "|--------|-----------|---|-------|");
    for (entries.items) |e| {
        const time_ms: f64 = @as(f64, @floatFromInt(e.time_us)) / 1000.0;
        const pct: f64 = if (total_us > 0)
            (@as(f64, @floatFromInt(e.time_us)) / @as(f64, @floatFromInt(total_us))) * 100.0
        else
            0.0;
        try out.print(alloc, "\n| {s} | {d:.2} | {d:.1}% | {d} |", .{ e.region, time_ms, pct, e.calls });
    }
    return out.toOwnedSlice(alloc);
}

fn summaryLessThan(_: void, a: RegionEntry, b: RegionEntry) bool {
    return a.time_us > b.time_us;
}

// ─────────────────────────────────────────────────────────────────────────────
// Flamegraph SVG writer (minimal stand-in for the Rust side's inferno crate)
// ─────────────────────────────────────────────────────────────────────────────

const svg_canvas_width: f64 = 1200;
const svg_frame_height: f64 = 15;
const svg_frame_top: f64 = 17; // below the title text
const svg_min_width: f64 = 0.1; // inferno's `min_width` option on the Rust side
const svg_text_threshold: f64 = 12; // draw a label only above this width

const Frame = struct {
    name: []const u8,
    value: u64,
    children: std.ArrayList(*Frame) = .empty,
    x: f64 = 0,
    depth: usize = 0,
    width: f64 = 0,
};

/// Parse folded-stack text into a frame tree (arena-allocated). Every node on
/// a stack path accumulates the line's value, so parent values equal their
/// subtree's total and the root value is the grand total.
fn buildTree(a: std.mem.Allocator, folded: []const u8) !*Frame {
    const root = try a.create(Frame);
    root.* = .{ .name = "", .value = 0, .children = .empty };
    var lines = std.mem.splitScalar(u8, folded, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const sp = std.mem.lastIndexOfScalar(u8, line, ' ') orelse continue;
        const path = line[0..sp];
        if (path.len == 0) continue;
        const value = std.fmt.parseUnsigned(u64, line[sp + 1 ..], 10) catch continue;
        root.value += value;
        var node: *Frame = root;
        var frames = std.mem.splitScalar(u8, path, ';');
        while (frames.next()) |fname| {
            if (fname.len == 0) continue;
            node = try findOrAddChild(a, node, fname);
            node.value += value;
        }
    }
    return root;
}

fn findOrAddChild(a: std.mem.Allocator, node: *Frame, name: []const u8) !*Frame {
    for (node.children.items) |c| {
        if (std.mem.eql(u8, c.name, name)) return c;
    }
    const child = try a.create(Frame);
    child.* = .{ .name = try a.dupe(u8, name), .value = 0, .children = .empty };
    try node.children.append(a, child);
    return child;
}

fn frameLessThan(_: void, a: *Frame, b: *Frame) bool {
    return a.value > b.value;
}

/// Assign depth/x/width to every frame: children are sorted by value
/// descending and laid out left-to-right within their parent's box, each
/// width proportional to its share of the parent's value (min-clamped like
/// inferno's `min_width`).
fn layout(node: *Frame, depth: usize, x: f64, width: f64) void {
    node.depth = depth;
    node.x = x;
    node.width = @max(width, svg_min_width);
    std.mem.sort(*Frame, node.children.items, {}, frameLessThan);
    const total: f64 = @floatFromInt(node.value);
    var offset: f64 = 0;
    for (node.children.items) |child| {
        const w: f64 = if (total > 0)
            (@as(f64, @floatFromInt(child.value)) / total) * node.width
        else
            0;
        layout(child, depth + 1, x + offset, w);
        offset += w;
    }
}

fn maxDepth(f: *const Frame) usize {
    var m = f.depth;
    for (f.children.items) |c| m = @max(m, maxDepth(c));
    return m;
}

/// Deterministic palette pick keyed by a hash of the frame name, mirroring
/// inferno's name-hash coloring (the classic "hot" flamegraph colormap).
fn colorFor(name: []const u8) []const u8 {
    const palette = [_][]const u8{
        "rgb(165,0,38)",
        "rgb(215,48,39)",
        "rgb(244,109,67)",
        "rgb(253,174,97)",
        "rgb(254,224,139)",
        "rgb(217,239,139)",
        "rgb(166,217,106)",
        "rgb(102,189,99)",
        "rgb(26,152,80)",
        "rgb(0,104,55)",
    };
    const h = std.hash.Wyhash.hash(0, name);
    return palette[h % palette.len];
}

fn escapeXml(out: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| switch (c) {
        '&' => try out.appendSlice(alloc, "&amp;"),
        '<' => try out.appendSlice(alloc, "&lt;"),
        '>' => try out.appendSlice(alloc, "&gt;"),
        else => try out.append(alloc, c),
    };
}

/// Truncate a frame label to fit `width` without splitting a UTF-8 code
/// point (~6.2px per character at font-size 12).
fn truncateLabel(name: []const u8, width: f64) []const u8 {
    const max_bytes: usize = @intFromFloat(width / 6.2);
    if (name.len <= max_bytes) return name;
    var end: usize = 0;
    var count: usize = 0;
    while (count < max_bytes and end < name.len) {
        const cl = std.unicode.utf8ByteSequenceLength(name[end]) catch 1;
        if (count + cl > max_bytes) break;
        end += cl;
        count += cl;
    }
    return name[0..end];
}

fn emitFrame(alloc: std.mem.Allocator, out: *std.ArrayList(u8), path: *std.ArrayList(u8), f: *const Frame, total: f64) !void {
    const x = f.x;
    const w = f.width;
    const y = svg_frame_top + @as(f64, @floatFromInt(f.depth)) * svg_frame_height;
    const pct: f64 = if (total > 0)
        (@as(f64, @floatFromInt(f.value)) / total) * 100.0
    else
        0.0;

    const saved = path.items.len;
    defer path.items.len = saved;
    if (saved > 0) try path.append(alloc, ';');
    try path.appendSlice(alloc, f.name);

    try out.appendSlice(alloc, "    <g class=\"frame\">\n");
    try out.appendSlice(alloc, "      <title>");
    try escapeXml(out, alloc, path.items);
    try out.print(alloc, " ({d}μs, {d:.1}%)</title>\n", .{ f.value, pct });
    try out.print(alloc, "      <rect x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\" fill=\"{s}\" rx=\"2\" ry=\"2\"/>\n", .{ x, y, w, svg_frame_height, colorFor(f.name) });
    if (w >= svg_text_threshold) {
        try out.print(alloc, "      <text x=\"{d:.1}\" y=\"{d:.1}\">", .{ x + 3, y + 12 });
        try escapeXml(out, alloc, truncateLabel(f.name, w));
        try out.appendSlice(alloc, "</text>\n");
    }
    try out.appendSlice(alloc, "    </g>\n");
    for (f.children.items) |child| {
        try emitFrame(alloc, out, path, child, total);
    }
}

/// Render a flamegraph SVG from folded-stack text. Returns null when there is
/// nothing to draw (mirroring the Rust side's `Option<String>`).
fn generateSvg(alloc: std.mem.Allocator, folded: []const u8) !?[]u8 {
    if (folded.len == 0) return null;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const root = try buildTree(a, folded);
    if (root.children.items.len == 0) return null;

    layout(root, 0, 0, svg_canvas_width);
    const height: f64 = svg_frame_top + @as(f64, @floatFromInt(maxDepth(root) + 1)) * svg_frame_height + 20;

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);

    try out.print(alloc, "<svg version=\"1.1\" xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\" width=\"1200\" height=\"{d:.1}\" viewBox=\"0 0 1200 {d:.1}\">\n", .{ height, height });
    try out.appendSlice(alloc,
        \\  <defs>
        \\    <linearGradient id="background" y1="0" y2="1" x1="0" x2="0">
        \\      <stop stop-color="#eeeeee" offset="5%"/>
        \\      <stop stop-color="#eeeeb0" offset="95%"/>
        \\    </linearGradient>
        \\  </defs>
        \\  <style type="text/css">
        \\    text { font-family: Verdana, sans-serif; font-size: 12px; fill: rgb(0,0,0); }
        \\    .frame:hover { stroke: rgb(0,0,0); stroke-width: 1; }
        \\  </style>
        \\
    );
    try out.print(alloc, "  <rect x=\"0\" y=\"0\" width=\"1200\" height=\"{d:.1}\" fill=\"url(#background)\"/>\n", .{height});
    try out.appendSlice(alloc, "  <text x=\"10\" y=\"14\">Work Profile</text>\n");
    try out.print(alloc, "  <text x=\"1190\" y=\"14\" text-anchor=\"end\">Total: {d}μs</text>\n", .{root.value});
    try out.appendSlice(alloc, "  <g id=\"frames\">\n");

    var path = std.ArrayList(u8).empty;
    defer path.deinit(alloc);
    const total: f64 = @floatFromInt(root.value);
    for (root.children.items) |child| {
        try emitFrame(alloc, &out, &path, child, total);
    }

    try out.appendSlice(alloc, "  </g>\n</svg>\n");
    const bytes = try out.toOwnedSlice(alloc);
    return @as(?[]u8, bytes);
}

// ─────────────────────────────────────────────────────────────────────────────
// N-API Exports
// ─────────────────────────────────────────────────────────────────────────────

const ProfileResult = struct {
    folded: []u8,
    summary: []u8,
    svg: ?[]u8,
    total_ms: f64,
    sample_count: u32,

    fn deinit(self: ProfileResult, alloc: std.mem.Allocator) void {
        alloc.free(self.folded);
        alloc.free(self.summary);
        if (self.svg) |s| alloc.free(s);
    }
};

/// Gather the work profile for the last `last_seconds`, mirroring the Rust
/// side's `get_work_profile`. The window is a suffix of the buffer filtered
/// by `timestamp_us >= now - window`; empty-stack samples still count toward
/// `total_ms` and `sample_count` (matching Rust).
fn collectProfile(alloc: std.mem.Allocator, last_seconds: f64) !ProfileResult {
    const window_us: u64 = blk: {
        const raw = last_seconds * 1_000_000.0;
        if (std.math.isNan(raw) or raw <= 0) break :blk 0;
        const max_u64_f: f64 = @floatFromInt(std.math.maxInt(u64));
        break :blk if (raw >= max_u64_f) std.math.maxInt(u64) else @intFromFloat(raw);
    };

    lockBuffer();
    defer unlockBuffer();
    ensureProcessStartLocked();
    const now_us: u64 = @intCast(@divTrunc(nowMonotonicNs() - process_start_ns, std.time.ns_per_us));
    const cutoff_us = now_us -| window_us;

    // Shallow views into the buffer (valid while the mutex is held; the
    // buffer's samples own their stacks).
    var views = std.ArrayList(Sample).empty;
    defer views.deinit(alloc);
    for (g_buffer.samples.items) |*s| {
        if (s.timestamp_us >= cutoff_us) try views.append(alloc, s.*);
    }
    const samples: []const Sample = views.items;

    const folded = try generateFolded(alloc, samples);
    errdefer alloc.free(folded);
    const summary = try generateSummary(alloc, samples, last_seconds * 1000.0);
    errdefer alloc.free(summary);

    const svg: ?[]u8 = blk: {
        if (folded.len == 0) break :blk null;
        break :blk try generateSvg(alloc, folded);
    };
    errdefer if (svg) |s| alloc.free(s);

    var total_ms: f64 = 0;
    for (samples) |s| total_ms += @as(f64, @floatFromInt(s.duration_us)) * 0.001;

    return .{
        .folded = folded,
        .summary = summary,
        .svg = svg,
        .total_ms = total_ms,
        .sample_count = @intCast(samples.len),
    };
}

fn getWorkProfileInner(env: napi.napi_env, info: napi.napi_callback_info) !napi.napi_value {
    const argv = try napi.args(env, info, 1);
    const last_seconds = try napi.getF64(env, argv[0]);

    const profile = collectProfile(c_alloc, last_seconds) catch |err| {
        const msg = std.fmt.allocPrint(c_alloc, "getWorkProfile failed: {s}", .{@errorName(err)}) catch "getWorkProfile failed";
        defer c_alloc.free(msg);
        const msgz = c_alloc.dupeZ(u8, msg) catch "getWorkProfile failed";
        defer c_alloc.free(msgz);
        _ = napi.napi_throw_error(env, null, msgz.ptr);
        return error.Thrown;
    };
    defer profile.deinit(c_alloc);

    var obj: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_object(env, &obj));
    try napi.setProp(env, obj, "folded", try napi.createString(env, profile.folded));
    try napi.setProp(env, obj, "summary", try napi.createString(env, profile.summary));
    // napi-rs omits the `svg` field entirely when it is None.
    if (profile.svg) |svg| {
        try napi.setProp(env, obj, "svg", try napi.createString(env, svg));
    }
    var total: napi.napi_value = undefined;
    try napi.check(env, napi.napi_create_double(env, profile.total_ms, &total));
    try napi.setProp(env, obj, "totalMs", total);
    try napi.setProp(env, obj, "sampleCount", try napi.createUint32(env, profile.sample_count));
    return obj;
}

/// Get work profile data from the last N seconds. Always-on profiling — no
/// need to start/stop.
pub fn getWorkProfile(env: napi.napi_env, info: napi.napi_callback_info) callconv(.c) napi.napi_value {
    return getWorkProfileInner(env, info) catch return napi.nullValue();
}

// ─────────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "generateFolded matches the Rust folded syntax and sorts by value" {
    const samples = [_]Sample{
        .{ .stack = &.{ "a", "b" }, .duration_us = 100, .timestamp_us = 1 },
        .{ .stack = &.{ "a", "b" }, .duration_us = 50, .timestamp_us = 2 },
        .{ .stack = &.{ "a", "c" }, .duration_us = 25, .timestamp_us = 3 },
        // Empty stack is skipped by the aggregator.
        .{ .stack = &.{}, .duration_us = 5000, .timestamp_us = 4 },
    };
    const folded = try generateFolded(testing.allocator, &samples);
    defer testing.allocator.free(folded);
    try testing.expectEqualStrings("a;b 150\na;c 25\n", folded);
}

test "generateSummary matches the Rust markdown shape" {
    const samples = [_]Sample{
        .{ .stack = &.{ "a", "b" }, .duration_us = 100, .timestamp_us = 1 },
        .{ .stack = &.{ "a", "c" }, .duration_us = 10, .timestamp_us = 2 },
        // Empty stack: counted in `Samples:` but not in the region table.
        .{ .stack = &.{}, .duration_us = 777, .timestamp_us = 3 },
    };
    const summary = try generateSummary(testing.allocator, &samples, 60_000.0);
    defer testing.allocator.free(summary);
    try testing.expectEqualStrings(
        "# Work Profile Summary\n\n" ++
            "Window: 60000.0ms\n" ++
            "Total work time: 0.1ms\n" ++
            "Samples: 3\n" ++
            "\n## Time by Region\n\n" ++
            "| Region | Time (ms) | % | Calls |\n" ++
            "|--------|-----------|---|-------|" ++
            "\n| b | 0.10 | 90.9% | 1 |" ++
            "\n| c | 0.01 | 9.1% | 1 |",
        summary,
    );
}

test "empty profile yields empty folded and zero-count summary" {
    const samples = [_]Sample{};
    const folded = try generateFolded(testing.allocator, &samples);
    defer testing.allocator.free(folded);
    try testing.expectEqualStrings("", folded);

    const summary = try generateSummary(testing.allocator, &samples, 0.0);
    defer testing.allocator.free(summary);
    try testing.expectEqualStrings(
        "# Work Profile Summary\n\n" ++
            "Window: 0.0ms\n" ++
            "Total work time: 0.0ms\n" ++
            "Samples: 0\n" ++
            "\n## Time by Region\n\n" ++
            "| Region | Time (ms) | % | Calls |\n" ++
            "|--------|-----------|---|-------|",
        summary,
    );
}

test "flamegraph layout keeps every frame inside the canvas" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const root = try buildTree(a, "a;b 100\na;c 25\nx 10\n");
    try testing.expectEqual(@as(u64, 135), root.value);
    layout(root, 0, 0, svg_canvas_width);

    // Depth ordering: root (the canvas) is depth 0; its children are the
    // first visible row; grandchildren are the second row.
    try testing.expectEqual(@as(usize, 0), root.depth);
    try testing.expectEqual(@as(usize, 2), root.children.items.len);
    for (root.children.items) |child| {
        try testing.expectEqual(@as(usize, 1), child.depth);
        try testing.expect(child.x >= 0);
        try testing.expect(child.x + child.width <= svg_canvas_width + 0.01);
        for (child.children.items) |grand| {
            try testing.expectEqual(@as(usize, 2), grand.depth);
            try testing.expect(grand.x >= child.x);
            try testing.expect(grand.x + grand.width <= child.x + child.width + 0.01);
        }
    }
}

test "generateSvg produces a well-formed flamegraph" {
    const folded = "a;b 100\na;c 25\n";
    const svg = (try generateSvg(testing.allocator, folded)).?;
    defer testing.allocator.free(svg);

    try testing.expect(std.mem.startsWith(u8, svg, "<svg"));
    try testing.expect(std.mem.endsWith(u8, svg, "</svg>\n"));
    try testing.expect(std.mem.indexOf(u8, svg, "<g id=\"frames\">") != null);
    try testing.expect(std.mem.indexOf(u8, svg, "width=\"1200\"") != null);
    try testing.expect(std.mem.indexOf(u8, svg, "Work Profile") != null);
    // a, b, c → three frame rects (the background rect is excluded via `rx`).
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, svg, "rx=\"2\""));

    // Deterministic: same input produces byte-identical output.
    const svg2 = (try generateSvg(testing.allocator, folded)).?;
    defer testing.allocator.free(svg2);
    try testing.expectEqualStrings(svg, svg2);
}

test "generateSvg escapes XML metacharacters in frame names" {
    const folded = "a&<b> 100\n";
    const svg = (try generateSvg(testing.allocator, folded)).?;
    defer testing.allocator.free(svg);
    try testing.expect(std.mem.indexOf(u8, svg, "a&amp;&lt;b&gt;") != null);
    try testing.expect(std.mem.indexOf(u8, svg, "<b>") == null);
}

test "generateSvg returns null for empty or unparseable input" {
    try testing.expectEqual(@as(?[]u8, null), try generateSvg(testing.allocator, ""));
    try testing.expectEqual(@as(?[]u8, null), try generateSvg(testing.allocator, "\n\n"));
}

test "record API feeds the full pipeline; idle profile has the Rust shape" {
    // Touches the process-global buffer, so all buffer state lives in this
    // single test block (test blocks run in parallel across threads).
    resetBufferForTest();
    defer resetBufferForTest();

    // 1. Idle profile: fields present, zero counts, empty folded, no SVG.
    {
        const p = try collectProfile(testing.allocator, 60.0);
        defer p.deinit(testing.allocator);
        try testing.expectEqual(@as(u32, 0), p.sample_count);
        try testing.expectEqual(@as(f64, 0), p.total_ms);
        try testing.expectEqualStrings("", p.folded);
        try testing.expect(p.svg == null);
        try testing.expectEqualStrings(
            "# Work Profile Summary\n\n" ++
                "Window: 60000.0ms\n" ++
                "Total work time: 0.0ms\n" ++
                "Samples: 0\n" ++
                "\n## Time by Region\n\n" ++
                "| Region | Time (ms) | % | Calls |\n" ++
                "|--------|-----------|---|-------|",
            p.summary,
        );
    }

    // 2. Feed synthetic regions through the record API: two guards (nested)
    //    and one explicit-duration region.
    {
        var g = profileRegion("parse");
        defer g.deinit();
    }
    region("misc", 500 * std.time.ns_per_us);
    {
        var g2 = profileRegion("outer");
        {
            var g3 = profileRegion("inner");
            g3.deinit();
        }
        g2.deinit();
    }

    const p = try collectProfile(testing.allocator, 3600.0);
    defer p.deinit(testing.allocator);

    try testing.expectEqual(@as(u32, 4), p.sample_count);
    try testing.expect(p.total_ms >= 0.5); // 0.5ms from `misc` + real guard times

    // Folded syntax: `frames value` per line, one line per distinct stack.
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, p.folded, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const sp = std.mem.lastIndexOfScalar(u8, line, ' ') orelse {
            try testing.expect(false); // every line must have a value
            break;
        };
        _ = std.fmt.parseUnsigned(u64, line[sp + 1 ..], 10) catch {
            try testing.expect(false);
            break;
        };
        n += 1;
    }
    try testing.expectEqual(@as(usize, 4), n);
    try testing.expect(std.mem.indexOf(u8, p.folded, "outer;inner ") != null);

    // Summary: leaf-only regions, correct structure.
    try testing.expect(std.mem.startsWith(u8, p.summary, "# Work Profile Summary\n\nWindow: 3600000.0ms\n"));
    for ([_][]const u8{ "| parse |", "| misc |", "| inner |", "| outer |" }) |row| {
        try testing.expect(std.mem.indexOf(u8, p.summary, row) != null);
    }
    try testing.expect(std.mem.indexOf(u8, p.summary, "| outer;") == null);

    // SVG generated because samples exist.
    try testing.expect(p.svg != null);
    try testing.expect(std.mem.startsWith(u8, p.svg.?, "<svg"));
}
