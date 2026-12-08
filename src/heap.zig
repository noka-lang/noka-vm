//! A machine's HEAP region.
//!
//! GC objects grow up from the bottom, and the permanent region grows down from the top.
//! The heap is out of memory when the two meet.

const std = @import("std");
const memory = @import("memory.zig");
const strings = @import("strings.zig");
const functions = @import("functions.zig");
const Value = @import("value.zig").Value;

/// How many bytes `HEAP` has.
pub const size: u32 = memory.heap.size;

/// An object's offset from the start of HEAP.
pub const Ref = u32;

const alignment = 8;

/// Returns how many bytes an object of `n` bytes takes up in HEAP.
pub fn aligned(n: u32) u32 {
    return std.mem.alignForward(u32, n, alignment);
}

/// What an object is.
pub const Kind = enum(u8) { string, array, object, slots, function, closure, upvalue };

/// The start of every object. `forward` is the object's new ref while a collection moves it.
pub const Header = extern struct {
    size: u32,
    forward: Ref = 0,
    kind: Kind,
    marked: bool = false,
};

/// An array or object.
pub const Collection = extern struct {
    header: Header,
    slots: Ref,
};

/// The values of an array or object.
pub const Slots = extern struct {
    header: Header,
    len: u32,
};

/// A function that captures variables. Its upvalues' refs follow it.
pub const Closure = extern struct {
    header: Header,
    /// The permanent function it runs.
    function: Ref,
    len: u32,
};

/// A variable captured by a closure. Its value follows it, and is only used once it's closed.
pub const Upvalue = extern struct {
    header: Header,
    /// The variable's stack slot while it's open, or `closed`.
    slot: u32,
    /// The next open upvalue down the stack, or `none`.
    next: Ref,
};

/// `Upvalue.slot` once the variable has left the stack.
pub const closed = std.math.maxInt(u32);

/// Where an upvalue's value starts.
pub const upvalue_value_at = std.mem.alignForward(u32, @sizeOf(Upvalue), @alignOf(Value));

/// A ref to no object.
pub const none: Ref = std.math.maxInt(Ref);

/// How many objects the collector can queue for scanning before it falls back to rescanning HEAP.
const mark_max = 1024;

/// A machine's `HEAP` region and the collector's state.
pub const Heap = struct {
    bytes: *[size]u8,
    top: u32,
    /// The permanent region starting point.
    permanent: u32,
    /// Interned strings in the permanent region.
    interned: strings.Index,
    /// The open upvalues, highest slot first, or `none`.
    open: Ref,
    /// `top` location after the last collection.
    live: u32,
    /// Marked objects whose children haven't been marked yet.
    marks: [mark_max]Ref,
    mark_count: usize,
    mark_overflow: bool,

    /// Points the heap at `bytes` and empties it.
    pub fn init(self: *Heap, bytes: *[size]u8) void {
        self.bytes = bytes;
        self.reset();
    }

    /// Frees every object, GC and permanent, including the interned strings.
    pub fn reset(self: *Heap) void {
        self.top = 0;
        self.live = 0;
        self.permanent = size;
        self.open = none;
        self.interned.reset();
    }

    /// Returns the bytes left between the GC objects and the permanent region.
    pub fn free(self: *const Heap) u32 {
        return self.permanent - self.top;
    }

    /// Allocates a GC object of `n` bytes, or returns null if it doesn't fit.
    pub fn alloc(self: *Heap, kind: Kind, n: u32) ?Ref {
        const total = aligned(n);
        if (total > self.free()) return null;

        const ref = self.top;
        self.top += total;
        self.header(ref).* = .{ .size = total, .kind = kind };
        return ref;
    }

    /// Allocates a permanent object of `n` bytes, or returns null if it doesn't fit.
    pub fn allocPermanent(self: *Heap, kind: Kind, n: u32) ?Ref {
        const total = aligned(n);
        if (total > self.free()) return null;

        self.permanent -= total;
        self.header(self.permanent).* = .{ .size = total, .kind = kind };
        return self.permanent;
    }

    /// Frees the permanent object at `ref`, which must be the last one allocated.
    pub fn releasePermanent(self: *Heap, ref: Ref) void {
        std.debug.assert(ref == self.permanent);
        self.permanent += self.header(ref).size;
    }

    /// Frees every GC object that `roots` can't reach, slides the rest down to the bottom.
    /// Rewrites the refs in `roots` to point at the objects' new locations.
    pub fn collect(self: *Heap, roots: []const []Value) void {
        self.mark_count = 0;
        self.mark_overflow = false;
        for (roots) |values| {
            for (values) |*value| {
                if (value.ref()) |ref| self.mark(ref);
            }
        }
        self.mark(&self.open);
        self.drainMarks();

        // An object marked while `marks` was full won't have its children marked.
        while (self.mark_overflow) {
            self.mark_overflow = false;
            var at: u32 = 0;
            while (at < self.top) : (at += self.header(at).size) {
                if (!self.header(at).marked) continue;
                self.visitChildren(at, mark);
                self.drainMarks();
            }
        }

        var to: u32 = 0;
        var at: u32 = 0;
        while (at < self.top) : (at += self.header(at).size) {
            const h = self.header(at);
            if (!h.marked) continue;

            h.forward = to;
            to += h.size;
        }

        for (roots) |values| {
            for (values) |*value| {
                if (value.ref()) |ref| self.update(ref);
            }
        }
        self.update(&self.open);

        at = 0;
        while (at < self.top) : (at += self.header(at).size) {
            if (self.header(at).marked) self.visitChildren(at, update);
        }

        at = 0;
        while (at < self.top) {
            const h = self.header(at);
            const n = h.size;
            if (h.marked) {
                h.marked = false;
                std.mem.copyForwards(u8, self.bytes[h.forward..][0..n], self.bytes[at..][0..n]);
            }
            at += n;
        }

        @memset(self.bytes[to..self.top], undefined);
        self.top = to;
        self.live = to;
    }

    /// Returns whether the GC objects made since the last collection take up more than `num`/`den`
    /// of the space that collection left free.
    pub fn filled(self: *const Heap, num: u32, den: u32) bool {
        return (self.top - self.live) * den > (self.permanent - self.live) * num;
    }

    /// Marks the GC object at `ref.*` and queues it to have its children marked.
    fn mark(self: *Heap, ref: *Ref) void {
        if (ref.* >= self.top) return;
        const h = self.header(ref.*);
        if (h.marked) return;

        h.marked = true;
        if (self.mark_count == mark_max) {
            self.mark_overflow = true;
            return;
        }
        self.marks[self.mark_count] = ref.*;
        self.mark_count += 1;
    }

    fn drainMarks(self: *Heap) void {
        while (self.mark_count > 0) {
            self.mark_count -= 1;
            self.visitChildren(self.marks[self.mark_count], mark);
        }
    }

    /// Points `ref.*` at the place its GC object slides to.
    fn update(self: *Heap, ref: *Ref) void {
        if (ref.* < self.top) ref.* = self.header(ref.*).forward;
    }

    /// Calls `visit` on every ref the object at `at` holds.
    fn visitChildren(self: *Heap, at: Ref, comptime visit: fn (*Heap, *Ref) void) void {
        switch (self.header(at).kind) {
            .string, .function => {},
            .array, .object => visit(self, &self.object(Collection, at).slots),
            .slots => for (self.slotValues(at)) |*value| {
                if (value.ref()) |ref| visit(self, ref);
            },
            .closure => for (self.closureUpvalues(at)) |*upvalue| visit(self, upvalue),
            .upvalue => {
                visit(self, &self.object(Upvalue, at).next);
                if (self.upvalueValue(at).ref()) |ref| visit(self, ref);
            },
        }
    }

    /// Returns the values of the `Slots` object at `ref`.
    pub fn slotValues(self: *const Heap, ref: Ref) []Value {
        const len = self.object(Slots, ref).len;
        const first: [*]Value = @ptrCast(@alignCast(&self.bytes[ref + @sizeOf(Slots)]));
        return first[0..len];
    }

    /// Returns the upvalue refs of the `Closure` at `ref`.
    pub fn closureUpvalues(self: *const Heap, ref: Ref) []Ref {
        const len = self.object(Closure, ref).len;
        const first: [*]Ref = @ptrCast(@alignCast(&self.bytes[ref + @sizeOf(Closure)]));
        return first[0..len];
    }

    /// Returns the value of the `Upvalue` at `ref`.
    pub fn upvalueValue(self: *const Heap, ref: Ref) *Value {
        return @ptrCast(@alignCast(&self.bytes[ref + upvalue_value_at]));
    }

    /// Returns the header of the object at `ref`.
    pub fn header(self: *const Heap, ref: Ref) *Header {
        return self.object(Header, ref);
    }

    /// Returns the object at `ref` as a `T`.
    pub fn object(self: *const Heap, comptime T: type, ref: Ref) *T {
        return @ptrCast(@alignCast(&self.bytes[ref]));
    }
};

/// Allocates an array holding `items`.
fn testArray(heap: *Heap, items: []const Value) Ref {
    const slots = heap.alloc(.slots, @sizeOf(Slots) + @as(u32, @intCast(items.len)) * @sizeOf(Value)).?;
    heap.object(Slots, slots).len = @intCast(items.len);
    @memcpy(heap.slotValues(slots), items);

    const array = heap.alloc(.array, @sizeOf(Collection)).?;
    heap.object(Collection, array).slots = slots;
    return array;
}

fn testHeap(bytes: *align(alignment) [size]u8) Heap {
    var heap: Heap = undefined;
    heap.init(bytes);
    return heap;
}

/// Allocates an upvalue for stack `slot` holding `value`.
fn testUpvalue(heap: *Heap, slot: u32, value: Value) Ref {
    const ref = functions.allocUpvalue(heap, slot, none).?;
    heap.upvalueValue(ref).* = value;
    return ref;
}

test "GC objects grow up from the bottom" {
    var bytes: [size]u8 align(alignment) = undefined;
    var heap = testHeap(&bytes);

    const a = heap.alloc(.string, 12).?;
    const b = heap.alloc(.string, 20).?;

    try std.testing.expectEqual(0, a);
    try std.testing.expectEqual(16, b);
    try std.testing.expectEqual(size - 40, heap.free());
}

test "GC objects and permanent objects meet in the middle" {
    var bytes: [size]u8 align(alignment) = undefined;
    var heap = testHeap(&bytes);

    try std.testing.expect(heap.allocPermanent(.string, size / 2) != null);
    try std.testing.expect(heap.alloc(.string, size / 2) != null);
    try std.testing.expectEqual(0, heap.free());
    try std.testing.expectEqual(null, heap.alloc(.string, 8));
    try std.testing.expectEqual(null, heap.allocPermanent(.string, 8));
}

test "a collection frees the objects the roots can't reach" {
    var bytes: [size]u8 align(alignment) = undefined;
    var heap = testHeap(&bytes);
    _ = heap.alloc(.string, 16).?;
    const b = heap.alloc(.string, 16).?;
    _ = heap.alloc(.string, 16).?;
    var roots = [_]Value{ .{ .string = b }, .{ .string = b }, .{ .number = 1 } };

    heap.collect(&.{&roots});

    try std.testing.expectEqual(size - 16, heap.free());
    try std.testing.expectEqual(0, roots[0].string);
    try std.testing.expectEqual(0, roots[1].string);
}

test "a collection leaves permanent objects alone" {
    var bytes: [size]u8 align(alignment) = undefined;
    var heap = testHeap(&bytes);
    const p = heap.allocPermanent(.string, 16).?;
    _ = heap.alloc(.string, 16).?;
    var roots = [_]Value{.{ .string = p }};

    heap.collect(&.{&roots});

    try std.testing.expectEqual(p, roots[0].string);
    try std.testing.expectEqual(size - 16, heap.free());
}

test "an empty heap is half filled past half of its space" {
    var bytes: [size]u8 align(alignment) = undefined;
    var heap = testHeap(&bytes);

    _ = heap.alloc(.string, size / 2).?;
    try std.testing.expect(!heap.filled(1, 2));

    _ = heap.alloc(.string, 8).?;
    try std.testing.expect(heap.filled(1, 2));
}

test "filled counts only the objects made since the last collection" {
    var bytes: [size]u8 align(alignment) = undefined;
    var heap = testHeap(&bytes);
    var roots = [_]Value{.{ .string = heap.alloc(.string, size / 2).? }};
    heap.collect(&.{&roots});

    _ = heap.alloc(.string, size / 4).?;
    try std.testing.expect(!heap.filled(1, 2));

    _ = heap.alloc(.string, 8).?;
    try std.testing.expect(heap.filled(1, 2));
}

test "a collection keeps the objects an array holds" {
    var bytes: [size]u8 align(alignment) = undefined;
    var heap = testHeap(&bytes);
    _ = heap.alloc(.string, 16).?;
    const inner = testArray(&heap, &.{.{ .number = 7 }});
    var roots = [_]Value{.{ .array = testArray(&heap, &.{ .{ .array = inner }, .nil }) }};
    const used = size - heap.free() - 16;

    heap.collect(&.{&roots});

    try std.testing.expectEqual(used, size - heap.free());
    const outer_values = heap.slotValues(heap.object(Collection, roots[0].array).slots);
    try std.testing.expectEqual(2, outer_values.len);
    const inner_values = heap.slotValues(heap.object(Collection, outer_values[0].array).slots);
    try std.testing.expectEqual(7, inner_values[0].number);
}

test "a collection frees two arrays that only hold each other" {
    var bytes: [size]u8 align(alignment) = undefined;
    var heap = testHeap(&bytes);
    const a = testArray(&heap, &.{.nil});
    const b = testArray(&heap, &.{.{ .array = a }});
    heap.slotValues(heap.object(Collection, a).slots)[0] = .{ .array = b };
    var roots = [_]Value{.{ .array = a }};

    heap.collect(&.{&roots});
    const kept = size - heap.free();
    heap.collect(&.{});

    try std.testing.expect(kept > 0);
    try std.testing.expectEqual(size, heap.free());
}

test "a collection marks every child of an array wider than its mark queue" {
    var bytes: [size]u8 align(alignment) = undefined;
    var heap = testHeap(&bytes);
    var items: [mark_max * 2]Value = undefined;
    for (&items) |*item| item.* = .{ .array = testArray(&heap, &.{}) };
    _ = heap.alloc(.string, 16).?;
    var roots = [_]Value{.{ .array = testArray(&heap, &items) }};
    const used = size - heap.free() - 16;

    heap.collect(&.{&roots});

    try std.testing.expectEqual(used, size - heap.free());
}

test "permanent objects grow down from the top" {
    var bytes: [size]u8 align(alignment) = undefined;
    var heap = testHeap(&bytes);

    const a = heap.allocPermanent(.string, 12).?;
    const b = heap.allocPermanent(.string, 20).?;

    try std.testing.expectEqual(size - 16, a);
    try std.testing.expectEqual(size - 16 - 24, b);
    try std.testing.expectEqual(size - 40, heap.free());
}

test "a permanent object that doesn't fit gets no space" {
    var bytes: [size]u8 align(alignment) = undefined;
    var heap = testHeap(&bytes);

    try std.testing.expect(heap.allocPermanent(.string, size - 8) != null);
    try std.testing.expectEqual(null, heap.allocPermanent(.string, 16));
    try std.testing.expect(heap.allocPermanent(.string, 8) != null);
    try std.testing.expectEqual(0, heap.free());
}

test "releasing the last permanent object gives its space back" {
    var bytes: [size]u8 align(alignment) = undefined;
    var heap = testHeap(&bytes);

    const a = heap.allocPermanent(.string, 12).?;
    heap.releasePermanent(heap.allocPermanent(.string, 100).?);

    try std.testing.expectEqual(a - 16, heap.allocPermanent(.string, 12).?);
}

test "a collection keeps the open upvalues and what closures capture" {
    var bytes: [size]u8 align(alignment) = undefined;
    var heap = testHeap(&bytes);
    _ = heap.alloc(.string, 16).?;
    heap.open = testUpvalue(&heap, 3, .nil);

    const captured = testUpvalue(&heap, closed, .{ .array = testArray(&heap, &.{.{ .number = 7 }}) });
    const closure = heap.alloc(.closure, functions.closureBytes(1)).?;
    heap.object(Closure, closure).function = none;
    heap.object(Closure, closure).len = 1;
    heap.closureUpvalues(closure)[0] = captured;
    var roots = [_]Value{.{ .function = closure }};

    heap.collect(&.{&roots});

    try std.testing.expectEqual(0, heap.open);
    const kept = heap.closureUpvalues(roots[0].function)[0];
    const items = heap.slotValues(heap.object(Collection, heap.upvalueValue(kept).array).slots);
    try std.testing.expectEqual(7, items[0].number);
}
