//! Noka Machine memory map.
//!
//! Every machine owns one 512 KiB block, and each region below lives at a fixed offset inside it.
//! Hosts should import these offsets as a source of truth.

const std = @import("std");
const Value = @import("value.zig").Value;

/// A fixed span of a machine's memory block.
pub const Region = struct {
    offset: usize,
    size: usize,

    /// Returns the offset just past the region.
    pub fn end(self: Region) usize {
        return self.offset + self.size;
    }
};

const KiB = 1024;

/// How many bytes every machine's memory block has.
pub const size = 512 * KiB;

// zig fmt: off
/// DISC: the loaded cart image, verbatim.
pub const disc =       Region{ .offset = 0x00000, .size = 64 * KiB };
/// CODE: the bytecode.
pub const code =       Region{ .offset = 0x10000, .size = 64 * KiB };
/// CONST: the constant pool.
pub const constants =  Region{ .offset = 0x20000, .size = 64 * KiB };
/// VRAM: the 192x224 screen, one byte per pixel.
pub const vram =       Region{ .offset = 0x30000, .size = 48 * KiB };
/// SPRITES: the 128x128 sprite sheet, one byte per pixel.
pub const sprites =    Region{ .offset = 0x3C000, .size = 16 * KiB };
/// MAP: the 128x64 tile map, one byte per tile.
pub const map =        Region{ .offset = 0x40000, .size = 8 * KiB };
/// SFX: the sound effects.
pub const sfx =        Region{ .offset = 0x42000, .size = 16 * KiB };
/// PALETTE: the palette, draw state, and IO registers.
pub const palette_io = Region{ .offset = 0x46000, .size = 4 * KiB };
/// STACK: the value stack.
pub const stack =      Region{ .offset = 0x47000, .size = 64 * KiB };
/// FRAMES: the call frames.
pub const frames =     Region{ .offset = 0x57000, .size = 16 * KiB };
/// GLOBALS: the values of top-level names.
pub const globals =    Region{ .offset = 0x5B000, .size = 16 * KiB };
/// HEAP: strings, arrays, objects, and functions.
pub const heap =       Region{ .offset = 0x5F000, .size = 128 * KiB };
/// FONT: 256 glyphs of 8 rows, one bit per pixel.
pub const font =       Region{ .offset = 0x7F000, .size = 2 * KiB };
/// Unused, kept for later.
pub const reserved =   Region{ .offset = 0x7F800, .size = 2 * KiB };
// zig fmt: on

/// How many values CONST holds.
pub const const_slots = constants.size / @sizeOf(Value); // 4096
/// How many values STACK holds.
pub const stack_slots = stack.size / @sizeOf(Value); // 4096
/// How many values GLOBALS holds.
pub const globals_slots = globals.size / @sizeOf(Value); // 1024

comptime {
    const all = [_]Region{ disc, code, constants, vram, sprites, map, sfx, palette_io, stack, frames, globals, heap, font, reserved };

    var at: usize = 0;
    for (all) |r| {
        if (r.offset != at) @compileError(std.fmt.comptimePrint("region at 0x{X} should start at 0x{X}", .{ r.offset, at }));
        at = r.end();
    }
    if (at != size) @compileError(std.fmt.comptimePrint("regions end at 0x{X}, not 0x{X}", .{ at, size }));
    if (@sizeOf(Value) != 16) @compileError(std.fmt.comptimePrint("Value is {d} B, the memory map assumes 16", .{@sizeOf(Value)}));
}
