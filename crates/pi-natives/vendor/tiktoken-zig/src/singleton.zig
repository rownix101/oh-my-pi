//! Thread-safe lazy singletons for the six tokenizers.
//!
//! Each singleton is a process-lifetime `*const core_bpe.CoreBPE`: it is built
//! exactly once (the first time a given tokenizer is requested), cached, and
//! never freed. All subsequent calls return the same pointer.
//!
//! The public functions accept an `allocator` argument for interface symmetry
//! with the rest of the library, but it is only a hint: the singleton is always
//! built with `std.heap.smp_allocator`, a thread-safe global allocator. The
//! returned pointer is owned by the process for its entire lifetime and must
//! not be deallocated by the caller.

const std = @import("std");
const core_bpe = @import("core_bpe.zig");
const encodings = @import("encodings.zig");

/// Per-tokenizer slot: a spinlock guarding the cached singleton pointer.
const Slot = struct {
    mutex: std.atomic.Mutex = .unlocked,
    value: ?*const core_bpe.CoreBPE = null,
};

/// Thread-safe lazy initialization of a singleton slot.
///
/// Fast path: if `value` is already published, return it (acquire ordering).
/// Otherwise contend on the slot spinlock. The winner builds the CoreBPE with
/// `std.heap.smp_allocator`, copies it onto the heap so the process owns a
/// stable address, and publishes it with release ordering. The loser re-checks
/// `value` and returns the winner's pointer.
fn once(
    slot: *Slot,
    comptime build: fn (std.mem.Allocator) anyerror!core_bpe.CoreBPE,
) anyerror!*const core_bpe.CoreBPE {
    if (@atomicLoad(?*const core_bpe.CoreBPE, &slot.value, .acquire)) |v| return v;
    while (!slot.mutex.tryLock()) {
        std.atomic.spinLoopHint();
        if (@atomicLoad(?*const core_bpe.CoreBPE, &slot.value, .acquire)) |v| return v;
    }
    defer slot.mutex.unlock();
    if (slot.value == null) {
        const bpe = try build(std.heap.smp_allocator);
        const heap_bpe = try std.heap.smp_allocator.create(core_bpe.CoreBPE);
        heap_bpe.* = bpe;
        @atomicStore(?*const core_bpe.CoreBPE, &slot.value, heap_bpe, .release);
    }
    return slot.value.?;
}

var r50k_slot: Slot = .{};
var p50k_slot: Slot = .{};
var p50k_edit_slot: Slot = .{};
var cl100k_slot: Slot = .{};
var o200k_slot: Slot = .{};
var o200k_harmony_slot: Slot = .{};

/// Singleton for the r50k_base tokenizer (also known as gpt2).
/// Use for GPT-3 models like `davinci`.
pub fn r50kBaseSingleton(allocator: std.mem.Allocator) anyerror!*const core_bpe.CoreBPE {
    _ = allocator; // hint only; the singleton is built with std.heap.smp_allocator
    return once(&r50k_slot, encodings.r50kBase);
}

/// Singleton for the p50k_base tokenizer.
/// Use for Code models, `text-davinci-002`, `text-davinci-003`.
pub fn p50kBaseSingleton(allocator: std.mem.Allocator) anyerror!*const core_bpe.CoreBPE {
    _ = allocator;
    return once(&p50k_slot, encodings.p50kBase);
}

/// Singleton for the p50k_edit tokenizer.
/// Use for edit models like `text-davinci-edit-001`, `code-davinci-edit-001`.
pub fn p50kEditSingleton(allocator: std.mem.Allocator) anyerror!*const core_bpe.CoreBPE {
    _ = allocator;
    return once(&p50k_edit_slot, encodings.p50kEdit);
}

/// Singleton for the cl100k_base tokenizer.
/// Use for ChatGPT models, `text-embedding-ada-002`.
pub fn cl100kBaseSingleton(allocator: std.mem.Allocator) anyerror!*const core_bpe.CoreBPE {
    _ = allocator;
    return once(&cl100k_slot, encodings.cl100kBase);
}

/// Singleton for the o200k_base tokenizer.
/// Use for GPT-5, GPT-4.1, GPT-4o, and other `o` series models like `o1`, `o3`, `o4`.
pub fn o200kBaseSingleton(allocator: std.mem.Allocator) anyerror!*const core_bpe.CoreBPE {
    _ = allocator;
    return once(&o200k_slot, encodings.o200kBase);
}

/// Singleton for the o200k_harmony tokenizer.
/// Use for gpt-oss models like `gpt-oss-20b`, `gpt-oss-120b`.
pub fn o200kHarmonySingleton(allocator: std.mem.Allocator) anyerror!*const core_bpe.CoreBPE {
    _ = allocator;
    return once(&o200k_harmony_slot, encodings.o200kHarmony);
}

test "singletons are process-lifetime singletons (stable identity)" {
    const alloc = std.testing.allocator;

    const r50k_a = try r50kBaseSingleton(alloc);
    const r50k_b = try r50kBaseSingleton(alloc);
    try std.testing.expect(r50k_a == r50k_b);

    const p50k_a = try p50kBaseSingleton(alloc);
    const p50k_b = try p50kBaseSingleton(alloc);
    try std.testing.expect(p50k_a == p50k_b);

    const p50k_edit_a = try p50kEditSingleton(alloc);
    const p50k_edit_b = try p50kEditSingleton(alloc);
    try std.testing.expect(p50k_edit_a == p50k_edit_b);

    const cl100k_a = try cl100kBaseSingleton(alloc);
    const cl100k_b = try cl100kBaseSingleton(alloc);
    try std.testing.expect(cl100k_a == cl100k_b);

    const o200k_a = try o200kBaseSingleton(alloc);
    const o200k_b = try o200kBaseSingleton(alloc);
    try std.testing.expect(o200k_a == o200k_b);

    const harmony_a = try o200kHarmonySingleton(alloc);
    const harmony_b = try o200kHarmonySingleton(alloc);
    try std.testing.expect(harmony_a == harmony_b);
}
