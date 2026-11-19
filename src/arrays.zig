//! Array objects in HEAP.
//!
//! An array is a `Collection` whose `Slots` hold its values in order.

const std = @import("std");
const heap_mod = @import("heap.zig");
const Heap = heap_mod.Heap;
const Ref = heap_mod.Ref;
const Value = @import("value.zig").Value;

pub const IndexError = error{ Zero, Fractional };

/// Returns how many bytes `alloc` takes for an array of `len` values.
pub fn bytes(len: u32) u32 {
    const array = heap_mod.aligned(@sizeOf(heap_mod.Collection));
    if (len == 0) return array;

    return array + heap_mod.aligned(@sizeOf(heap_mod.Slots) + len * @sizeOf(Value));
}

/// Allocates an array of `len` values for the caller to fill, or returns null if it doesn't fit.
pub fn alloc(heap: *Heap, len: u32) ?Ref {
    if (heap.free() < bytes(len)) return null;

    var slots = heap_mod.none;
    if (len > 0) {
        slots = heap.alloc(.slots, @sizeOf(heap_mod.Slots) + len * @sizeOf(Value)).?;
        heap.object(heap_mod.Slots, slots).len = len;
    }

    const ref = heap.alloc(.array, @sizeOf(heap_mod.Collection)).?;
    heap.object(heap_mod.Collection, ref).slots = slots;
    return ref;
}

/// Returns the values of the array at `ref`.
pub fn items(heap: *const Heap, ref: Ref) []Value {
    const slots = heap.object(heap_mod.Collection, ref).slots;
    if (slots == heap_mod.none) return &.{};

    return heap.slotValues(slots);
}

/// Returns the value at `index` (1-based), counting from the end when it's negative.
/// Returns nil past either end.
pub fn get(heap: *const Heap, ref: Ref, index: f64) IndexError!Value {
    const values = items(heap, ref);
    const at = try position(index, values.len) orelse return .nil;
    return values[at];
}

/// Returns whether some value of the array at `ref` equals `needle`.
pub fn contains(heap: *const Heap, ref: Ref, needle: Value) error{TooDeep}!bool {
    for (items(heap, ref)) |item| {
        if (try needle.equals(item, heap)) return true;
    }
    return false;
}

fn position(index: f64, len: usize) IndexError!?usize {
    if (@trunc(index) != index) return error.Fractional;
    if (index == 0) return error.Zero;

    const n: f64 = @floatFromInt(len);
    if (index > n or index < -n) return null;

    const i: usize = @intFromFloat(@abs(index));
    return if (index > 0) i - 1 else len - i;
}
