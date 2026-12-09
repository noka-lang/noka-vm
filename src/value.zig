const std = @import("std");
const io = @import("io.zig");
const heap_mod = @import("heap.zig");
const strings = @import("strings.zig");
const arrays = @import("arrays.zig");
const objects = @import("objects.zig");
const functions = @import("functions.zig");

/// How many arrays and objects deep `equals` and `print` go.
pub const depth_max = 64;

/// A NokaScript value. Strings, arrays, objects, and functions are refs into HEAP.
pub const Value = union(enum) {
    boolean: bool,
    nil,
    number: f64,
    string: heap_mod.Ref,
    array: heap_mod.Ref,
    object: heap_mod.Ref,
    function: heap_mod.Ref,
    undeclared: heap_mod.Ref,
    // TODO: error

    /// Returns the name of the value's type, as error messages show it.
    pub fn typeName(self: Value) []const u8 {
        return switch (self) {
            .boolean => "boolean",
            .nil => "nil",
            .number => "number",
            .string => "string",
            .array => "array",
            .object => "object",
            .function => "function",
            .undeclared => "undeclared",
            // TODO: error
        };
    }

    /// Returns whether `self` and `b` have the same contents.
    /// Fails if it has to look more than `depth_max` arrays/objects deep.
    pub fn equals(self: Value, b: Value, heap: *const heap_mod.Heap) error{TooDeep}!bool {
        return self.equalsAt(b, heap, 0);
    }

    fn equalsAt(self: Value, b: Value, heap: *const heap_mod.Heap, depth: u32) error{TooDeep}!bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(b)) return false;

        return switch (self) {
            .boolean => self.boolean == b.boolean,
            .nil => true,
            .number => self.number == b.number,
            .string => strings.equal(heap, self.string, b.string),
            .array => {
                if (self.array == b.array) return true;

                const xs = arrays.items(heap, self.array);
                const ys = arrays.items(heap, b.array);
                if (xs.len != ys.len) return false;
                if (depth == depth_max) return error.TooDeep;

                for (xs, ys) |x, y| {
                    if (!try x.equalsAt(y, heap, depth + 1)) return false;
                }
                return true;
            },
            .object => {
                if (self.object == b.object) return true;

                const xs = objects.entries(heap, self.object);
                const ys = objects.entries(heap, b.object);
                if (xs.len != ys.len) return false;
                if (depth == depth_max) return error.TooDeep;

                // Stored values are never nil.
                var i: usize = 0;
                while (i < xs.len) : (i += 2) {
                    const y = objects.get(heap, b.object, xs[i].string);
                    if (!try xs[i + 1].equalsAt(y, heap, depth + 1)) return false;
                }
                return true;
            },
            .function => self.function == b.function,
            .undeclared => self.undeclared == b.undeclared,
            // TODO: error
        };
    }

    /// Returns the ref inside this value if it points into HEAP, otherwise null.
    pub fn ref(self: *Value) ?*heap_mod.Ref {
        return switch (self.*) {
            .string, .array, .object, .function => |*r| r,
            else => null,
        };
    }

    /// Returns `n` ready for `{d}`. A NaN's sign bit depends on the CPU.
    pub fn printable(n: f64) f64 {
        return if (std.math.isNan(n)) std.math.nan(f64) else n;
    }

    /// Prints the value for machine `m`, the way `print` shows it to programs.
    pub fn print(self: Value, m: io.Handle, heap: *const heap_mod.Heap) void {
        switch (self) {
            .boolean => |b| io.printf(m, "{}", .{b}),
            .nil => io.print(m, "nil"),
            .number => |n| io.printf(m, "{d}", .{printable(n)}),
            .string => |s| io.print(m, strings.bytes(heap, s)),
            .array, .object => {
                var path: Path = .{};
                self.printInside(m, heap, &path);
            },
            .function => |f| {
                const name = functions.get(heap, f).name;
                if (name == heap_mod.none) return io.print(m, "<fn>");
                io.printf(m, "<fn {s}>", .{strings.bytes(heap, name)});
            },
            .undeclared => |name| io.printf(m, "<undeclared {s}>", .{strings.bytes(heap, name)}),
            // TODO: error
        }
    }

    /// Prints this value as it would be written in source, inside the arrays and objects in `path`.
    fn printInside(self: Value, m: io.Handle, heap: *const heap_mod.Heap, path: *Path) void {
        switch (self) {
            .string => |s| printQuoted(m, strings.bytes(heap, s)),
            .array => |a| {
                if (path.len == depth_max or path.contains(a)) return io.print(m, "[...]");
                path.refs[path.len] = a;
                path.len += 1;
                defer path.len -= 1;

                io.print(m, "[");
                for (arrays.items(heap, a), 0..) |item, i| {
                    if (i > 0) io.print(m, ", ");
                    item.printInside(m, heap, path);
                }
                io.print(m, "]");
            },
            .object => |o| {
                if (path.len == depth_max or path.contains(o)) return io.print(m, "{...}");
                path.refs[path.len] = o;
                path.len += 1;
                defer path.len -= 1;

                io.print(m, "{");
                const pairs = objects.entries(heap, o);
                var i: usize = 0;
                while (i < pairs.len) : (i += 2) {
                    if (i > 0) io.print(m, ", ");
                    printKey(m, strings.bytes(heap, pairs[i].string));
                    io.print(m, ": ");
                    pairs[i + 1].printInside(m, heap, path);
                }
                io.print(m, "}");
            },
            else => self.print(m, heap),
        }
    }
};

/// The arrays and objects that `printInside` is inside, outermost first.
const Path = struct {
    refs: [depth_max]heap_mod.Ref = undefined,
    len: usize = 0,

    fn contains(self: *const Path, ref: heap_mod.Ref) bool {
        return std.mem.indexOfScalar(heap_mod.Ref, self.refs[0..self.len], ref) != null;
    }
};

/// Prints an object key, in quotes if it couldn't be written bare in source.
fn printKey(m: io.Handle, key: []const u8) void {
    if (key.len > 0 and !std.ascii.isDigit(key[0]) and isWord(key)) return io.print(m, key);
    printQuoted(m, key);
}

fn isWord(text: []const u8) bool {
    for (text) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

/// Prints `text` in double quotes, escaping `"`, `\`, and newlines.
fn printQuoted(m: io.Handle, text: []const u8) void {
    io.print(m, "\"");
    var start: usize = 0;
    for (text, 0..) |c, i| {
        const escaped = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            else => continue,
        };
        io.print(m, text[start..i]);
        io.print(m, escaped);
        start = i + 1;
    }
    io.print(m, text[start..]);
    io.print(m, "\"");
}
