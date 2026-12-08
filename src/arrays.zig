//! Array objects in HEAP.
//!
//! An array is a `Collection` whose `Slots` hold its values in order.

const std = @import("std");
const heap_mod = @import("heap.zig");
const Heap = heap_mod.Heap;
const Ref = heap_mod.Ref;
const Value = @import("value.zig").Value;

/// Why a number can't index an array. Indexes start at 1 and are whole numbers.
pub const IndexError = error{ Zero, Fractional };
/// Why a write to an array fails.
pub const WriteError = IndexError || error{OutOfRange};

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

/// Returns where a write at the 1-based `index` lands.
pub fn writePosition(heap: *const Heap, ref: Ref, index: f64) WriteError!usize {
    const len = items(heap, ref).len;
    if (try position(index, len)) |at| return at;
    if (index == @as(f64, @floatFromInt(len + 1))) return len;
    return error.OutOfRange;
}

/// Returns how many bytes `set` allocates to write at `at` (0 unless it appends to a full array).
pub fn growBytes(heap: *const Heap, ref: Ref, at: usize) u32 {
    if (at < items(heap, ref).len) return 0;

    return appendBytes(heap, ref, 1);
}

/// Returns how many bytes `append` allocates to add `n` values to the array at `ref`.
pub fn appendBytes(heap: *const Heap, ref: Ref, n: u32) u32 {
    const len: u32 = @intCast(items(heap, ref).len);
    if (len + n <= capacity(heap, ref)) return 0;

    return heap_mod.aligned(slotsSize(grownCapacity(len, n)));
}

/// Writes `value` at the 0-based `at`.
/// The caller must have `growBytes` free.
pub fn set(heap: *Heap, ref: Ref, at: usize, value: Value) void {
    const values = items(heap, ref);
    if (at < values.len) {
        values[at] = value;
        return;
    }

    append(heap, ref, &.{value});
}

/// Adds `values` to the end of the array at `ref`.
/// The caller must have `appendBytes` free.
pub fn append(heap: *Heap, ref: Ref, values: []const Value) void {
    if (values.len == 0) return;

    const len: u32 = @intCast(items(heap, ref).len);
    const n: u32 = @intCast(values.len);
    if (len + n > capacity(heap, ref)) grow(heap, ref, grownCapacity(len, n));

    const slots = heap.object(heap_mod.Collection, ref).slots;
    heap.object(heap_mod.Slots, slots).len = len + n;
    @memcpy(heap.slotValues(slots)[len..], values);
}

/// Moves the values of the array at `ref` to new slots with room for `room` values.
fn grow(heap: *Heap, ref: Ref, room: u32) void {
    const old = items(heap, ref);
    const len: u32 = @intCast(old.len);

    const slots = heap.alloc(.slots, slotsSize(room)).?;
    heap.object(heap_mod.Slots, slots).len = len;
    @memcpy(heap.slotValues(slots), old);
    heap.object(heap_mod.Collection, ref).slots = slots;
}

/// Returns how many values the array at `ref` has room for.
fn capacity(heap: *const Heap, ref: Ref) u32 {
    const slots = heap.object(heap_mod.Collection, ref).slots;
    if (slots == heap_mod.none) return 0;

    return (heap.header(slots).size - @sizeOf(heap_mod.Slots)) / @sizeOf(Value);
}

/// Returns how many values an array of `len` values has room for after it grows to fit `n` more.
fn grownCapacity(len: u32, n: u32) u32 {
    return @max(4, len * 2, len + n);
}

/// Returns how many bytes a `Slots` object with room for `n` values takes, before alignment.
fn slotsSize(n: u32) u32 {
    return @sizeOf(heap_mod.Slots) + n * @sizeOf(Value);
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
