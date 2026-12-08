//! Function values in HEAP.
//!
//! A function's code lives in CODE with the rest of the program. Its object describes where that
//! code starts and how a call lays out the stack. The compiler creates it in the permanent region.

const heap_mod = @import("heap.zig");
const Heap = heap_mod.Heap;
const Ref = heap_mod.Ref;
const Value = @import("value.zig").Value;

/// A compiled function: where its code starts and how a call lays out the stack.
pub const Function = extern struct {
    header: heap_mod.Header,
    /// Where the body starts in CODE.
    code: u32 = 0,
    /// The most stack slots a call can use, counting the function itself and its parameters.
    slot_count: u16 = 0,
    /// How many parameters there are, counting the rest parameter.
    arity: u8 = 0,
    /// Whether the last parameter is a rest parameter.
    rest: bool = false,
    /// How many variables it captures from the functions around it.
    upvalue_count: u8 = 0,
    /// The function's name as a string, or `heap_mod.none` if it's anonymous.
    name: Ref,
};

/// Allocates a permanent function called `name`, or returns null if it doesn't fit.
pub fn alloc(heap: *Heap, name: Ref) ?Ref {
    const ref = heap.allocPermanent(.function, @sizeOf(Function)) orelse return null;
    const function = get(heap, ref);
    function.* = .{ .header = function.header, .name = name };
    return ref;
}

/// Returns the function at `ref`, or the function the closure at `ref` runs.
pub fn get(heap: *const Heap, ref: Ref) *Function {
    if (heap.header(ref).kind == .closure) return heap.object(Function, heap.object(heap_mod.Closure, ref).function);
    return heap.object(Function, ref);
}

/// Returns how many bytes a closure with `n` upvalues needs.
pub fn closureBytes(n: u32) u32 {
    return heap_mod.aligned(@sizeOf(heap_mod.Closure) + n * @sizeOf(Ref));
}

/// How many bytes an upvalue needs, counting its value.
pub const upvalue_bytes = heap_mod.aligned(heap_mod.upvalue_value_at + @sizeOf(Value));

/// Allocates a closure of `function` with room for its upvalues, or returns null if it doesn't fit.
pub fn allocClosure(heap: *Heap, function: Ref) ?Ref {
    const n = get(heap, function).upvalue_count;
    const ref = heap.alloc(.closure, closureBytes(n)) orelse return null;
    const closure = heap.object(heap_mod.Closure, ref);
    closure.function = function;
    closure.len = n;
    return ref;
}

/// Allocates an open upvalue for stack `slot`, or returns null if it doesn't fit.
pub fn allocUpvalue(heap: *Heap, slot: u32, next: Ref) ?Ref {
    const ref = heap.alloc(.upvalue, upvalue_bytes) orelse return null;
    const upvalue = heap.object(heap_mod.Upvalue, ref);
    upvalue.slot = slot;
    upvalue.next = next;
    heap.upvalueValue(ref).* = .nil;
    return ref;
}
