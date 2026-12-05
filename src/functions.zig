//! Function values in HEAP.
//!
//! A function's code lives in CODE with the rest of the program. Its object describes where that
//! code starts and how a call lays out the stack. The compiler creates it in the permanent region.

const heap_mod = @import("heap.zig");
const Heap = heap_mod.Heap;
const Ref = heap_mod.Ref;

/// `Function.rest` when the function has no rest parameter.
pub const no_rest = 255;

pub const Function = extern struct {
    header: heap_mod.Header,
    /// Where the body starts in CODE.
    code: u32 = 0,
    /// The most stack slots a call can use, counting the function itself and its parameters.
    slots: u16 = 0,
    /// How many parameters there are, counting the rest parameter.
    arity: u8 = 0,
    /// The position of the rest parameter, or `no_rest`.
    rest: u8 = no_rest,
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

pub fn get(heap: *const Heap, ref: Ref) *Function {
    return heap.object(Function, ref);
}
