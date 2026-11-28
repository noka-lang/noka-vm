//! Object values in HEAP.
//!
//! An object is laid out like an array of its keys and values in pairs, in insertion order.
//! Every key is a string, and a key whose value is nil isn't stored.

const std = @import("std");
const heap_mod = @import("heap.zig");
const Heap = heap_mod.Heap;
const Ref = heap_mod.Ref;
const Value = @import("value.zig").Value;
const arrays = @import("arrays.zig");
const strings = @import("strings.zig");

/// Returns how many bytes `alloc` takes for an object of `pairs` keys.
pub fn bytes(pairs: u32) u32 {
    return arrays.bytes(pairs * 2);
}

/// Allocates an object holding each key and value in `pairs` whose value isn't nil.
/// Returns null if it doesn't fit.
pub fn alloc(heap: *Heap, pairs: []const Value) ?Ref {
    const ref = allocEmpty(heap, @intCast(pairs.len / 2)) orelse return null;

    var i: usize = 0;
    while (i < pairs.len) : (i += 2) {
        if (pairs[i + 1] != .nil) arrays.append(heap, ref, pairs[i..][0..2]);
    }

    return ref;
}

/// Allocates a copy of the object at `source` with each key and value in `pairs` set on it.
/// Returns null if it doesn't fit.
pub fn spread(heap: *Heap, source: Ref, pairs: []const Value) ?Ref {
    const ref = allocEmpty(heap, @intCast((entries(heap, source).len + pairs.len) / 2)) orelse return null;
    arrays.append(heap, ref, entries(heap, source));

    var i: usize = 0;
    while (i < pairs.len) : (i += 2) set(heap, ref, pairs[i].string, pairs[i + 1]);
    return ref;
}

/// Allocates a copy of the object at `source` without the keys in `keys`.
/// Returns null if it doesn't fit.
pub fn without(heap: *Heap, source: Ref, keys: []const Value) ?Ref {
    const ref = allocEmpty(heap, @intCast(entries(heap, source).len / 2)) orelse return null;

    const pairs = entries(heap, source);
    var i: usize = 0;
    outer: while (i < pairs.len) : (i += 2) {
        for (keys) |key| {
            if (strings.equal(heap, pairs[i].string, key.string)) continue :outer;
        }
        arrays.append(heap, ref, pairs[i..][0..2]);
    }
    return ref;
}

/// Allocates an object with no keys and room for `pairs` of them, or returns null if it doesn't fit.
fn allocEmpty(heap: *Heap, pairs: u32) ?Ref {
    const ref = arrays.alloc(heap, pairs * 2) orelse return null;
    heap.header(ref).kind = .object;

    const slots = heap.object(heap_mod.Collection, ref).slots;
    if (slots != heap_mod.none) heap.object(heap_mod.Slots, slots).len = 0;
    return ref;
}

/// Returns the keys and values of the object at `ref`, each key followed by its value.
pub fn entries(heap: *const Heap, ref: Ref) []Value {
    return arrays.items(heap, ref);
}

/// Returns the value of `key` in the object at `ref`, or nil if it has none.
pub fn get(heap: *const Heap, ref: Ref, key: Ref) Value {
    const pairs = entries(heap, ref);
    const at = find(heap, pairs, key) orelse return .nil;
    return pairs[at + 1];
}

/// Returns whether the object at `ref` has `key`.
pub fn has(heap: *const Heap, ref: Ref, key: Ref) bool {
    return find(heap, entries(heap, ref), key) != null;
}

/// Returns how many bytes `set` allocates to give `key` the value `value`.
pub fn growBytes(heap: *const Heap, ref: Ref, key: Ref, value: Value) u32 {
    const pairs = entries(heap, ref);
    if (value == .nil or find(heap, pairs, key) != null) return 0;

    return arrays.appendBytes(heap, ref, 2);
}

/// Gives `key` the value `value` in the object at `ref`.
/// Removes the key when `value` is nil.
/// The caller must have `growBytes` free.
pub fn set(heap: *Heap, ref: Ref, key: Ref, value: Value) void {
    const pairs = entries(heap, ref);
    const at = find(heap, pairs, key) orelse {
        if (value == .nil) return;

        arrays.append(heap, ref, &.{ .{ .string = key }, value });
        return;
    };

    if (value != .nil) {
        pairs[at + 1] = value;
        return;
    }

    // Slide the later keys down to keep the insertion order.
    std.mem.copyForwards(Value, pairs[at..], pairs[at + 2 ..]);
    heap.object(heap_mod.Slots, heap.object(heap_mod.Collection, ref).slots).len -= 2;
}

/// Returns where `key` is in `pairs`, or null if it isn't there.
fn find(heap: *const Heap, pairs: []const Value, key: Ref) ?usize {
    var i: usize = 0;
    while (i < pairs.len) : (i += 2) {
        if (strings.equal(heap, pairs[i].string, key)) return i;
    }
    return null;
}
