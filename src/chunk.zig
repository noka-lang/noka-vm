const std = @import("std");
const Value = @import("value.zig").Value;
const memory = @import("memory.zig");

// TODO: add remaining opcodes
/// One bytecode instruction. The order of the tags is their byte encoding.
pub const OpCode = enum(u8) {
    constant,
    nil,
    // booleans
    true,
    false,
    // TODO: label
    pop,
    // operators
    equal,
    greater,
    less,
    add,
    subtract,
    multiply,
    divide,
    modulo,
    exponent,
    not,
    in,
    negate,
    // binary operators
    band,
    bnot,
    bor,
    bxor,
    shift_left,
    shift_right,
    // arrays and objects
    array,
    array_append,
    array_spread,
    object,
    object_spread,
    get_index,
    set_index,
    get_field,
    set_field,
    // destructuring
    check_array,
    array_rest,
    check_object,
    check_key,
    object_rest,
    // TODO: label
    jump,
    jump_if_false,
    jump_if_nil,
    jump_if_not_nil,
    jump_if_true,
    // built-ins
    get_builtin,
    // globals
    define_global,
    define_const,
    get_global,
    set_global,
    get_local,
    set_local,
    collapse,
    drop,
    loop,
    print,
    // functions
    call,
    closure,
    get_upvalue,
    set_upvalue,
    @"return",
    undeclared,
    _,
};

/// Where a variable a `closure` instruction captures lives. It's the first byte of each capture,
/// before the variable's index.
pub const CaptureKind = enum(u8) {
    upvalue,
    local,
};

/// The program's bytecode and constants, in the CODE and CONST regions.
pub const Chunk = struct {
    /// How many butes of bytecode fit in CODE.
    pub const code_max = memory.code.size;
    /// How many constants fit in CONST
    pub const const_max = memory.const_slots;
    /// The most stack slots one function's code can use at once.
    pub const stack_max = 256;

    code: *[code_max]u8,
    code_count: usize = 0,
    constants: *[const_max]Value,
    const_count: usize = 0,
    overflow: bool = false,

    /// Appends `byte` to the code, or sets `overflow` if CODE is full.
    pub fn writeByte(self: *Chunk, byte: u8) void {
        if (self.code_count >= code_max) {
            self.overflow = true;
            return;
        }
        self.code[self.code_count] = byte;
        self.code_count += 1;
    }

    /// Appends `op` to the code.
    pub fn writeOp(self: *Chunk, op: OpCode) void {
        self.writeByte(@backingInt(op));
    }

    /// Add a constant and return its index, reusing an existing slot when an identical value is
    /// already in the pool. On overflow return null.
    pub fn addConstant(self: *Chunk, value: Value) ?u16 {
        // NOTE: this loop is definitely not efficient but should be fine for now.
        // If it starts to get out of hand replace it with a hash map.
        for (self.constants[0..self.const_count], 0..) |existing, i| {
            if (std.meta.eql(existing, value)) return @intCast(i);
        }

        if (self.const_count >= const_max) {
            self.overflow = true;
            return null;
        }
        self.constants[self.const_count] = value;
        defer self.const_count += 1;
        return @intCast(self.const_count);
    }
};
