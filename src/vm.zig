const std = @import("std");
const io = @import("io.zig");
const Chunk = @import("chunk.zig").Chunk;
const OpCode = @import("chunk.zig").OpCode;
const CaptureKind = @import("chunk.zig").CaptureKind;
const Compiler = @import("compiler.zig").Compiler;
const debug = @import("debug.zig");
const Value = @import("value.zig").Value;
const disc_mod = @import("disc.zig");
const memory = @import("memory.zig");
const builtins = @import("builtins.zig");
const globals = @import("globals.zig");
const heap_mod = @import("heap.zig");
const Heap = heap_mod.Heap;
const Ref = heap_mod.Ref;
const strings = @import("strings.zig");
const arrays = @import("arrays.zig");
const objects = @import("objects.zig");
const functions = @import("functions.zig");
const report_mod = @import("report.zig");
const Reason = report_mod.Reason;
const gc_stress = @import("build_options").gc_stress;

const debug_print_bytecode = false;
const debug_trace_execution = false;

// ---- machine -----------------------------------------------------------------------------------

pub const Report = report_mod.Report;

const LifecycleFn = enum { init, tick, draw };

/// What a machine is doing after a call from the host.
pub const Status = enum(i32) {
    /// The program is calling `noka_tick` and `noka_draw`.
    running = 0,
    /// The program has no `tick` or `draw`, it ran once and is done.
    finished = 1,
    /// The program has halted due to a compile/runtime error or a bad disc.
    /// `noka_reset` clears this status.
    failed = 2,
};

const Machine = struct {
    // Do not give fields defaults, or `m.* = .{}` will copy the 512 KiB block on every create.
    block: [memory.size]u8 align(16) = undefined,
    chunk: Chunk = undefined,
    heap: Heap = undefined,
    names: globals.Names = undefined,
    globals: *[memory.globals_slots]Value = undefined,
    failed: bool = undefined,
    report: Report = undefined,

    fn create() ?*Machine {
        const m = std.heap.page_allocator.create(Machine) catch return null;
        m.* = .{};
        m.globals = m.slots(memory.globals, Value);
        m.chunk = .{ .code = m.region(memory.code), .constants = m.slots(memory.constants, Value) };
        @memset(m.globals, .nil);
        m.heap.init(m.region(memory.heap));
        m.names.reset();
        m.failed = false;
        m.report.len = 0;

        return m;
    }

    fn destroy(self: *Machine) void {
        std.heap.page_allocator.destroy(self);
    }

    /// Returns one memory map region of this machine's block.
    fn region(self: *Machine, comptime r: memory.Region) *[r.size]u8 {
        return self.block[r.offset..][0..r.size];
    }

    /// Returns a slice of slots of type T in the given region.
    fn slots(self: *Machine, comptime r: memory.Region, comptime T: type) *[r.size / @sizeOf(T)]T {
        return @ptrCast(@alignCast(self.region(r)));
    }

    fn reset(self: *Machine) void {
        // The collector scans every global with a slot.
        @memset(self.globals, .nil);
        self.chunk = .{ .code = self.region(memory.code), .constants = self.slots(memory.constants, Value) };
        self.heap.reset();
        self.names.reset();
        self.failed = false;
        self.report.len = 0;
    }

    fn fail(self: *Machine) Status {
        self.failed = true;
        return .failed;
    }

    fn failWith(self: *Machine, reason: Reason, comptime fmt: []const u8, args: anytype) Status {
        self.report.write(reason, fmt, args);
        return self.fail();
    }

    fn eval(self: *Machine, len: usize) Status {
        if (self.failed) return .failed;
        const disc = self.region(memory.disc);
        if (len > disc.len) return self.failWith(.disc, "source too large", .{});

        return self.compileAndRun(disc[0..len]);
    }

    fn load(self: *Machine, len: usize) Status {
        if (self.failed) return .failed;
        const disc = self.region(memory.disc);
        if (len > disc.len) return self.failWith(.disc, "disc too large", .{});

        const image = disc[0..len];
        const header = disc_mod.parse(image) catch |e| return self.failWith(.disc, "{s}", .{disc_mod.describe(e)});
        const src = header.section(image, .src) orelse return self.failWith(.disc, "disc has no source", .{});

        // TODO: handle the rest of the disc sections

        return self.compileAndRun(src);
    }

    fn compileAndRun(self: *Machine, source: []const u8) Status {
        // The compiler can't collect, so free any garbage an earlier eval left before it allocates
        // permanent strings. The stack is empty between evals.
        if (self.heap.top > self.heap.live) self.collect(&.{});

        // Earlier evals' code stays in CODE
        const start = self.chunk.code_count;
        if (!Compiler.compile(source, &self.chunk, &self.heap, &self.names, &self.report)) return self.fail();
        if (debug_print_bytecode) debug.disassembleChunk(self, &self.heap, &self.chunk, "compiled code");

        var vm = self.newVM();
        vm.ip = start;

        if (!vm.run()) return self.fail();
        if (!self.callIfDeclared(.init)) return self.fail();

        return self.lifecycleStatus();
    }

    fn newVM(self: *Machine) VM {
        return .{
            .machine = self,
            .chunk = &self.chunk,
            .stack = self.slots(memory.stack, Value),
            .frames = self.slots(memory.frames, Frame),
        };
    }

    /// Collects garbage. The roots are `stack` and the globals.
    fn collect(self: *Machine, stack: []Value) void {
        self.heap.collect(&.{ stack, self.globals[0..self.names.pool_count] });
    }

    /// Calls the program's `tick` or `draw` function for one frame.
    fn frame(self: *Machine, comptime function: LifecycleFn) Status {
        if (self.failed) return .failed;
        if (!self.callIfDeclared(function)) return self.fail();
        // The stack is empty between frames.
        if (function == .draw and (gc_stress or self.heap.filled(1, 2))) self.collect(&.{});

        return self.lifecycleStatus();
    }

    /// Returns `running` while the program declares `tick` or `draw`, otherwise `finished`.
    fn lifecycleStatus(self: *Machine) Status {
        if (self.declaredSlot(.tick) != null or self.declaredSlot(.draw) != null) return .running;

        return .finished;
    }

    /// Calls `function` if the program declared it.
    /// Returns false and writes the crash report if the call fails.
    fn callIfDeclared(self: *Machine, comptime function: LifecycleFn) bool {
        const slot = self.declaredSlot(function) orelse return true;
        const value = self.globals[slot];

        if (value != .function) {
            self.report.write(.type, "'" ++ @tagName(function) ++ "' expected function, got {s}", .{value.typeName()});
            return false;
        }

        var vm = self.newVM();
        vm.host_call = true;
        vm.push(value);
        return vm.callFunction(value.function, 0) and vm.run();
    }

    /// Returns the GLOBALS slot of `function`, or null if the program hasn't declared it.
    /// Built-ins are not checked.
    fn declaredSlot(self: *Machine, function: LifecycleFn) ?u16 {
        const name = strings.lookup(&self.heap, @tagName(function)) orelse return null;
        return self.names.findDeclared(name);
    }
};

// ---- exports -----------------------------------------------------------------------------------

/// Creates a machine with an empty program, or returns null if there's no memory for it.
export fn noka_machine_new() ?*Machine {
    return Machine.create();
}

/// Frees machine `m`. It can't be used after this.
export fn noka_machine_free(m: *Machine) void {
    m.destroy();
}

/// Clears a machine's globals and strings, and revives a failed machine.
export fn noka_reset(m: *Machine) void {
    m.reset();
}

/// Returns the start of the machine's 512 KiB memory block, laid out as in memory.zig.
export fn noka_memory(m: *Machine) [*]u8 {
    return &m.block;
}

/// Returns the crash report after a `failed` status, empty otherwise.
export fn noka_report(m: *Machine) [*]const u8 {
    return &m.report.bytes;
}

/// Returns how many bytes of the crash report `noka_report` points at.
export fn noka_report_len(m: *Machine) usize {
    return m.report.len;
}

/// Compiles and runs the `len` bytes of source the host wrote to DISC. Names from earlier evals stay.
export fn noka_eval(m: *Machine, len: usize) Status {
    return m.eval(len);
}

/// Loads the `len`-byte disc the host wrote to DISC and runs its source.
export fn noka_load(m: *Machine, len: usize) Status {
    return m.load(len);
}

/// Calls the program's `tick`, if it declared one.
export fn noka_tick(m: *Machine) Status {
    return m.frame(.tick);
}

/// Calls the program's `draw`, if it declared one.
export fn noka_draw(m: *Machine) Status {
    return m.frame(.draw);
}

/// Runs `source` in a fresh machine, `report` is given the crash report on failure.
pub fn interpretSource(source: []const u8, report: *Report) Status {
    return interpret(source, report, Machine.eval);
}

/// Loads the disc `image` in a fresh machine, `report` is given the crash report on failure.
pub fn interpretDisc(image: []const u8, report: *Report) Status {
    return interpret(image, report, Machine.load);
}

/// Copies `bytes` into DISC of a fresh machine, then runs `entry` on them.
fn interpret(bytes: []const u8, report: *Report, comptime entry: fn (*Machine, usize) Status) Status {
    const m = Machine.create() orelse {
        report.write(.oom, "out of memory", .{});
        return .failed;
    };
    defer m.destroy();

    // Bytes that don't fit stay out of DISC, and `entry` rejects their length.
    if (bytes.len <= memory.disc.size) @memcpy(m.region(memory.disc)[0..bytes.len], bytes);

    const status = entry(m, bytes.len);
    if (status == .failed) report.* = m.report;

    return status;
}

// ---- VM ----------------------------------------------------------------------------------------

const frames_max = 256;

const Frame = extern struct {
    ip: u32,
    base: u32,
};

const VM = struct {
    machine: *Machine,
    chunk: *const Chunk,
    ip: usize = 0,
    stack: *[memory.stack_slots]Value,
    sp: usize = 0,
    /// The current call's slot 0. Local slots count from here.
    base: usize = 0,
    frames: *[memory.frames.size / @sizeOf(Frame)]Frame,
    frame_count: usize = 0,
    /// Whether the host called the function in frame 1, so returning from it ends `run`.
    host_call: bool = false,

    comptime {
        if (Chunk.stack_max > memory.stack_slots) @compileError("STACK must hold the largest chunk the compiler allows");
        if (frames_max * @sizeOf(Frame) > memory.frames.size) @compileError("FRAMES must hold frames_max frames");
    }

    fn push(self: *VM, value: Value) void {
        self.stack[self.sp] = value;
        self.sp += 1;
    }

    fn pop(self: *VM) Value {
        self.sp -= 1;
        return self.stack[self.sp];
    }

    fn peek(self: *VM, distance: usize) Value {
        return self.stack[self.sp - 1 - distance];
    }

    fn readByte(self: *VM) u8 {
        const byte = self.chunk.code[self.ip];
        self.ip += 1;
        return byte;
    }

    fn readShort(self: *VM) u16 {
        const hi: u16 = self.readByte();
        const lo: u16 = self.readByte();

        return (hi << 8) | lo;
    }

    fn readConstant(self: *VM) Value {
        return self.chunk.constants[self.readShort()];
    }

    fn toInt32(self: *VM, n: f64) ?i32 {
        if (@trunc(n) != n) {
            _ = self.runtimeError(.math, "bitwise expected whole number, got {d}", .{Value.printable(n)});
            return null;
        }

        if (n < std.math.minInt(i32) or n > std.math.maxInt(i32)) {
            _ = self.runtimeError(.math, "bitwise expected 32-bit number, got {d}", .{Value.printable(n)});
            return null;
        }

        return @intFromFloat(n);
    }

    fn run(self: *VM) bool {
        while (true) {
            if (debug_trace_execution) {
                _ = debug.disassembleInstruction(self.machine, &self.machine.heap, self.chunk, self.ip);
            }

            const op: OpCode = @fromBackingInt(@intCast(self.readByte()));
            switch (op) {
                .constant => self.push(self.readConstant()),
                .nil => self.push(.nil),
                .true => self.push(Value{ .boolean = true }),
                .false => self.push(Value{ .boolean = false }),
                .pop => {
                    _ = self.pop();
                },
                .equal => {
                    const b = self.pop();
                    const a = self.pop();
                    const equal = a.equals(b, &self.machine.heap) catch return self.tooDeep();
                    self.push(.{ .boolean = equal });
                },
                .greater, .less => {
                    const b = self.pop();
                    const a = self.pop();

                    if (a != .number or b != .number) {
                        return self.runtimeError(.type, "compare expected two numbers, got {s} and {s}", .{ a.typeName(), b.typeName() });
                    }

                    self.push(.{ .boolean = switch (op) {
                        .greater => a.number > b.number,
                        .less => a.number < b.number,
                        else => unreachable,
                    } });
                },
                .add => {
                    if (self.peek(1) == .string and self.peek(0) == .string) {
                        const heap = &self.machine.heap;
                        const len = strings.bytes(heap, self.peek(1).string).len + strings.bytes(heap, self.peek(0).string).len;

                        const ref = self.allocString(@intCast(len)) orelse {
                            return self.runtimeError(.oom, "out of memory", .{});
                        };
                        const a_bytes = strings.bytes(heap, self.peek(1).string);
                        const b_bytes = strings.bytes(heap, self.peek(0).string);
                        const out = strings.buffer(heap, ref);
                        @memcpy(out[0..a_bytes.len], a_bytes);
                        @memcpy(out[a_bytes.len..], b_bytes);
                        strings.seal(heap, ref);

                        self.sp -= 2;
                        self.push(.{ .string = ref });
                        continue;
                    }

                    const b = self.pop();
                    const a = self.pop();

                    if (a != .number or b != .number) {
                        return self.runtimeError(.type, "'add' expected two numbers or strings, got {s} and {s}", .{ a.typeName(), b.typeName() });
                    }

                    self.push(.{ .number = a.number + b.number });
                },
                .subtract, .multiply, .divide, .modulo, .exponent => {
                    const b = self.pop();
                    const a = self.pop();

                    if (a != .number or b != .number) {
                        return self.runtimeError(.type, "'{s}' expected two numbers, got {s} and {s}", .{ @tagName(op), a.typeName(), b.typeName() });
                    }

                    self.push(.{ .number = switch (op) {
                        .add => a.number + b.number,
                        .subtract => a.number - b.number,
                        .multiply => a.number * b.number,
                        .divide => a.number / b.number,
                        .modulo => @rem(a.number, b.number),
                        .exponent => std.math.pow(f64, a.number, b.number),
                        else => unreachable,
                    } });
                },
                .band, .bor, .bxor, .shift_left, .shift_right => {
                    const b = self.pop();
                    const a = self.pop();

                    if (a != .number or b != .number) {
                        return self.runtimeError(.type, "'{s}' expected two numbers, got {s} and {s}", .{ @tagName(op), a.typeName(), b.typeName() });
                    }

                    const ai = self.toInt32(a.number) orelse return false;
                    const bi = self.toInt32(b.number) orelse return false;

                    const sh: u5 = switch (op) {
                        .shift_left, .shift_right => blk: {
                            if (bi < 0 or bi > 31) {
                                return self.runtimeError(.math, "'{s}' expected shift of 0-31, got {d}", .{ @tagName(op), bi });
                            }
                            break :blk @intCast(bi);
                        },
                        else => 0,
                    };

                    self.push(.{ .number = @floatFromInt(switch (op) {
                        .band => ai & bi,
                        .bor => ai | bi,
                        .bxor => ai ^ bi,
                        .shift_left => ai << sh,
                        .shift_right => ai >> sh,
                        else => unreachable,
                    }) });
                },
                .negate => {
                    const v = self.pop();

                    if (v != .number) {
                        return self.runtimeError(.type, "negate expected number, got {s}", .{v.typeName()});
                    }

                    self.push(.{ .number = -v.number });
                },
                .not => {
                    const v = self.pop();

                    if (v != .boolean) {
                        return self.runtimeError(.type, "'not' expected boolean, got {s}", .{v.typeName()});
                    }

                    self.push(.{ .boolean = !v.boolean });
                },
                .in => {
                    const haystack = self.pop();
                    const needle = self.pop();
                    const heap = &self.machine.heap;

                    const found = switch (haystack) {
                        .string => |s| found: {
                            if (needle != .string) {
                                return self.runtimeError(.type, "'in' expected two strings, got {s} and {s}", .{ needle.typeName(), haystack.typeName() });
                            }
                            break :found std.mem.indexOf(u8, strings.bytes(heap, s), strings.bytes(heap, needle.string)) != null;
                        },
                        .array => |a| arrays.contains(heap, a, needle) catch return self.tooDeep(),
                        .object => |o| found: {
                            if (needle != .string) {
                                return self.runtimeError(.type, "object key expected string, got {s}", .{needle.typeName()});
                            }
                            break :found objects.has(heap, o, needle.string);
                        },
                        else => return self.runtimeError(.type, "'in' expected array, object, or string, got {s}", .{haystack.typeName()}),
                    };
                    self.push(.{ .boolean = found });
                },
                .array => {
                    const n = self.readByte();
                    if (!self.reserve(arrays.bytes(n))) return self.runtimeError(.oom, "out of memory", .{});

                    const ref = arrays.alloc(&self.machine.heap, n).?;
                    @memcpy(arrays.items(&self.machine.heap, ref), self.stack[self.sp - n .. self.sp]);
                    self.sp -= n;
                    self.push(.{ .array = ref });
                },
                .array_append => {
                    const n = self.readByte();
                    const heap = &self.machine.heap;

                    // Growing can collect, which moves the array and the values.
                    const bytes = arrays.appendBytes(heap, self.peek(n).array, n);
                    if (bytes > 0 and !self.reserve(bytes)) return self.runtimeError(.oom, "out of memory", .{});
                    arrays.append(heap, self.peek(n).array, self.stack[self.sp - n .. self.sp]);
                    self.sp -= n;
                },
                .array_spread => {
                    const source = self.peek(0);
                    if (source != .array) {
                        return self.runtimeError(.type, "spread expected array, got {s}", .{source.typeName()});
                    }
                    const heap = &self.machine.heap;

                    // Growing can collect, which moves both arrays.
                    const n: u32 = @intCast(arrays.items(heap, source.array).len);
                    const bytes = arrays.appendBytes(heap, self.peek(1).array, n);
                    if (bytes > 0 and !self.reserve(bytes)) return self.runtimeError(.oom, "out of memory", .{});
                    arrays.append(heap, self.peek(1).array, arrays.items(heap, self.peek(0).array));
                    self.sp -= 1;
                },
                .object => {
                    const pairs = self.readByte();
                    if (!self.reserve(objects.bytes(pairs))) return self.runtimeError(.oom, "out of memory", .{});

                    const n = 2 * @as(usize, pairs);
                    const ref = objects.alloc(&self.machine.heap, self.stack[self.sp - n .. self.sp]).?;
                    self.sp -= n;
                    self.push(.{ .object = ref });
                },
                .object_spread => {
                    const pairs = self.readByte();
                    const n = 2 * @as(usize, pairs);
                    const source = self.peek(n);
                    if (source != .object) {
                        return self.runtimeError(.type, "spread expected object, got {s}", .{source.typeName()});
                    }

                    const total: u32 = @intCast(objects.entries(&self.machine.heap, source.object).len / 2 + pairs);
                    if (!self.reserve(objects.bytes(total))) return self.runtimeError(.oom, "out of memory", .{});

                    const ref = objects.spread(&self.machine.heap, self.peek(n).object, self.stack[self.sp - n .. self.sp]).?;
                    self.sp -= n + 1;
                    self.push(.{ .object = ref });
                },
                .get_index => {
                    const key = self.pop();
                    const target = self.pop();

                    switch (target) {
                        .array => |a| {
                            if (key != .number) {
                                return self.runtimeError(.type, "array index expected number, got {s}", .{key.typeName()});
                            }
                            const item = arrays.get(&self.machine.heap, a, key.number) catch |e| return self.indexError(e, a, key.number);
                            self.push(item);
                        },
                        .object => |o| {
                            if (key != .string) {
                                return self.runtimeError(.type, "object key expected string, got {s}", .{key.typeName()});
                            }
                            self.push(objects.get(&self.machine.heap, o, key.string));
                        },
                        else => return self.runtimeError(.type, "index expected array or object, got {s}", .{target.typeName()}),
                    }
                },
                .set_index => {
                    const target = self.peek(2);
                    const key = self.peek(1);

                    switch (target) {
                        .array => |a| {
                            if (key != .number) {
                                return self.runtimeError(.type, "array index expected number, got {s}", .{key.typeName()});
                            }
                            const heap = &self.machine.heap;
                            const at = arrays.writePosition(heap, a, key.number) catch |e| return self.indexError(e, a, key.number);

                            const n = arrays.growBytes(heap, a, at);
                            if (n > 0 and !self.reserve(n)) return self.runtimeError(.oom, "out of memory", .{});
                            arrays.set(heap, self.peek(2).array, at, self.peek(0));
                        },
                        .object => |o| {
                            if (key != .string) {
                                return self.runtimeError(.type, "object key expected string, got {s}", .{key.typeName()});
                            }
                            const heap = &self.machine.heap;

                            // Growing can collect, which moves the object, the key, and the value.
                            const n = objects.growBytes(heap, o, key.string, self.peek(0));
                            if (n > 0 and !self.reserve(n)) return self.runtimeError(.oom, "out of memory", .{});
                            objects.set(heap, self.peek(2).object, self.peek(1).string, self.peek(0));
                        },
                        else => return self.runtimeError(.type, "index expected array or object, got {s}", .{target.typeName()}),
                    }

                    const value = self.pop();
                    self.sp -= 2;
                    self.push(value);
                },
                .get_field => {
                    const key = self.readConstant().string;
                    const target = self.pop();

                    if (target != .object) {
                        return self.runtimeError(.type, "field access expected object, got {s}", .{target.typeName()});
                    }
                    self.push(objects.get(&self.machine.heap, target.object, key));
                },
                .set_field => {
                    const key = self.readConstant().string;
                    const target = self.peek(1);

                    if (target != .object) {
                        return self.runtimeError(.type, "field access expected object, got {s}", .{target.typeName()});
                    }
                    const heap = &self.machine.heap;

                    // Growing can collect, which moves the object and the value, but not the key since it is constant.
                    const n = objects.growBytes(heap, target.object, key, self.peek(0));
                    if (n > 0 and !self.reserve(n)) return self.runtimeError(.oom, "out of memory", .{});
                    objects.set(heap, self.peek(1).object, key, self.peek(0));

                    const value = self.pop();
                    self.sp -= 1;
                    self.push(value);
                },
                .check_array => {
                    const min = self.readByte();
                    const source = self.peek(0);

                    if (source != .array) {
                        return self.runtimeError(.type, "array pattern expected array, got {s}", .{source.typeName()});
                    }
                    const len = arrays.items(&self.machine.heap, source.array).len;
                    if (len < min) {
                        return self.runtimeError(.index, "array pattern expected at least {d} elements, got {d}", .{ min, len });
                    }
                },
                .array_rest => {
                    const before = self.readByte();
                    const heap = &self.machine.heap;

                    const len = arrays.items(heap, self.peek(0).array).len;
                    const n: u32 = @intCast(len -| before);
                    if (!self.reserve(arrays.bytes(n))) return self.runtimeError(.oom, "out of memory", .{});

                    // Reserving can collect, which moves the source.
                    const ref = arrays.alloc(heap, n).?;
                    if (n > 0) @memcpy(arrays.items(heap, ref), arrays.items(heap, self.peek(0).array)[before..][0..n]);
                    self.sp -= 1;
                    self.push(.{ .array = ref });
                },
                .check_object => {
                    const source = self.peek(0);
                    if (source != .object) {
                        return self.runtimeError(.type, "object pattern expected object, got {s}", .{source.typeName()});
                    }
                },
                .check_key => {
                    const key = self.readConstant().string;
                    if (self.peek(0) == .nil) {
                        return self.runtimeError(.index, "missing key '{s}'", .{strings.bytes(&self.machine.heap, key)});
                    }
                },
                .object_rest => {
                    const n = self.readByte();
                    const heap = &self.machine.heap;

                    const pairs: u32 = @intCast(objects.entries(heap, self.peek(n).object).len / 2);
                    if (!self.reserve(objects.bytes(pairs))) return self.runtimeError(.oom, "out of memory", .{});

                    const ref = objects.without(heap, self.peek(n).object, self.stack[self.sp - n .. self.sp]).?;
                    self.sp -= n + 1;
                    self.push(.{ .object = ref });
                },
                .bnot => {
                    const v = self.pop();

                    if (v != .number) {
                        return self.runtimeError(.type, "'bnot' expected number, got {s}", .{v.typeName()});
                    }

                    const vi = self.toInt32(v.number) orelse return false;
                    self.push(.{ .number = @floatFromInt(~vi) });
                },
                .print => {
                    self.pop().print(self.machine, &self.machine.heap);
                    io.print(self.machine, "\n");
                },
                .jump => {
                    const offset = self.readShort();
                    self.ip += offset;
                },
                .jump_if_false => {
                    const offset = self.readShort();
                    const cond = self.peek(0);
                    if (cond != .boolean) {
                        return self.runtimeError(.type, "condition expected boolean, got {s}", .{cond.typeName()});
                    }

                    if (cond.boolean == false) self.ip += offset;
                },
                .jump_if_nil => {
                    const offset = self.readShort();
                    if (self.peek(0) == .nil) self.ip += offset;
                },
                .jump_if_not_nil => {
                    const offset = self.readShort();
                    if (self.peek(0) != .nil) self.ip += offset;
                },
                .jump_if_true => {
                    const offset = self.readShort();
                    const cond = self.peek(0);
                    if (cond != .boolean) {
                        return self.runtimeError(.type, "condition expected boolean, got {s}", .{cond.typeName()});
                    }
                    if (cond.boolean) self.ip += offset;
                },
                .get_builtin => self.push(builtins.common[self.readByte()].value),
                .define_global, .define_const => {
                    const slot = self.readShort();
                    const mutability: globals.Mutability = switch (op) {
                        .define_const => .constant,
                        .define_global => .mutable,
                        else => unreachable,
                    };

                    self.machine.names.declare(slot, mutability) catch {
                        const name = self.machine.names.pool[slot].name;
                        return self.runtimeError(.undefined, "'{s}' has already been declared", .{strings.bytes(&self.machine.heap, name)});
                    };
                    self.machine.globals[slot] = self.pop();
                },
                .get_global => {
                    const slot = self.readShort();
                    _ = self.declaredGlobal(slot) orelse return false;

                    self.push(self.machine.globals[slot]);
                },
                .set_global => {
                    const slot = self.readShort();
                    const global = self.declaredGlobal(slot) orelse return false;

                    if (global.mutability == .constant) {
                        return self.runtimeError(.frozen, "'{s}' is constant and cannot be reassigned", .{strings.bytes(&self.machine.heap, global.name)});
                    }

                    self.machine.globals[slot] = self.peek(0);
                },
                .get_local => {
                    const slot = self.readByte();
                    self.push(self.stack[self.base + slot]);
                },
                .set_local => {
                    const slot = self.readByte();
                    self.stack[self.base + slot] = self.peek(0);
                },
                .loop => {
                    const offset = self.readShort();
                    self.ip -= offset;
                    if (gc_stress or self.machine.heap.filled(3, 4)) self.collectGarbage();
                },
                .collapse => {
                    const n = self.readByte();
                    self.closeUpvalues(self.sp - 1 - n);
                    self.stack[self.sp - 1 - n] = self.stack[self.sp - 1];
                    self.sp -= n;
                },
                .drop => {
                    const n = self.readByte();
                    self.closeUpvalues(self.sp - n);
                    self.sp -= n;
                },
                .call => {
                    const argc = self.readByte();
                    const callee = self.peek(argc);
                    if (callee != .function) {
                        return self.runtimeError(.type, "call expected function, got {s}", .{callee.typeName()});
                    }
                    if (!self.callFunction(callee.function, argc)) return false;
                },
                .@"return" => {
                    if (self.frame_count > 0) {
                        const result = self.pop();
                        self.closeUpvalues(self.base);
                        self.sp = self.base;
                        self.push(result);

                        self.frame_count -= 1;
                        const frame = self.frames[self.frame_count];
                        self.ip = frame.ip;
                        self.base = frame.base;
                        if (self.frame_count == 0 and self.host_call) return true;
                        continue;
                    }

                    // Temporary: print the result of the top-level expression.
                    // TODO: real `return` belongs to function calls; a top-level program should
                    // print via an explicit print statement/op instead of leaning on OP_RETURN.
                    if (self.sp > 0) {
                        self.pop().print(self.machine, &self.machine.heap);
                        io.print(self.machine, "\n");
                    }
                    return true;
                },
                .closure => {
                    const function = self.readConstant().function;
                    const n = functions.get(&self.machine.heap, function).upvalue_count;
                    // Reserving everything first means nothing moves while the closure is built.
                    if (!self.reserve(functions.closureBytes(n) + n * functions.upvalue_bytes)) {
                        return self.runtimeError(.oom, "out of memory", .{});
                    }
                    const heap = &self.machine.heap;

                    const closure = functions.allocClosure(heap, function).?;
                    for (heap.closureUpvalues(closure)) |*upvalue| {
                        const kind: CaptureKind = @enumFromInt(self.readByte());
                        const index = self.readByte();
                        upvalue.* = switch (kind) {
                            .local => self.captureUpvalue(self.base + index),
                            .upvalue => self.currentUpvalues()[index],
                        };
                    }
                    self.push(.{ .function = closure });
                },
                .get_upvalue => {
                    const variable = self.declaredUpvalue(self.readByte()) orelse return false;
                    self.push(variable.*);
                },
                .set_upvalue => {
                    const variable = self.declaredUpvalue(self.readByte()) orelse return false;
                    variable.* = self.peek(0);
                },
                .undeclared => self.push(.{ .undeclared = self.readConstant().string }),
                _ => @panic("unknown opcode"),
            }
        }
    }

    /// Starts a call to `ref`. The function sits below its `argc` arguments on top of the stack.
    fn callFunction(self: *VM, ref: Ref, argc: u8) bool {
        const function = functions.get(&self.machine.heap, ref);

        const base = self.sp - argc - 1;
        if (self.frame_count == frames_max) {
            return self.runtimeError(.stack_overflow, "more than {d} nested calls", .{frames_max});
        }
        if (base + function.slot_count > memory.stack_slots) {
            return self.runtimeError(.stack_overflow, "more than {d} stack slots", .{memory.stack_slots});
        }

        const top = base + 1 + function.arity;
        if (function.rest) {
            if (!self.bindRest(function, base, argc)) return false;
        } else if (self.sp < top) {
            // Missing arguments are nil, extra ones are dropped.
            @memset(self.stack[self.sp..top], .nil);
        }
        self.sp = top;

        self.frames[self.frame_count] = .{ .ip = @intCast(self.ip), .base = @intCast(self.base) };
        self.frame_count += 1;
        self.base = base;
        self.ip = function.code;
        return true;
    }

    /// Lays out the `argc` arguments above `base` for a function with a rest paramter. The
    /// parameters before the rest take arguments from the dtart, and the rest collects the others.
    /// Parameters left without one are nil.
    fn bindRest(self: *VM, function: *const functions.Function, base: usize, argc: u8) bool {
        const before: usize = function.arity - 1;
        const given = @min(argc, before);
        const collected: u32 = @intCast(argc - given);

        // Reserving can collect, which updates the arguments on the stack.
        if (!self.reserve(arrays.bytes(collected))) return self.runtimeError(.oom, "out of memory", .{});
        const heap = &self.machine.heap;
        const rest = arrays.alloc(heap, collected).?;

        const args = self.stack[base + 1 ..];
        @memcpy(arrays.items(heap, rest), args[before..][0..collected]);

        @memset(args[given..before], .nil);
        args[before] = .{ .array = rest };
        return true;
    }

    /// Returns the upvalues of the closure being run. A call keeps it in slot 0.
    fn currentUpvalues(self: *VM) []Ref {
        return self.machine.heap.closureUpvalues(self.stack[self.base].function);
    }

    /// Returns where `upvalue` keeps its variable: on the stack while open, in itself once closed.
    fn upvalueVariable(self: *VM, upvalue: Ref) *Value {
        const heap = &self.machine.heap;
        const slot = heap.object(heap_mod.Upvalue, upvalue).slot;
        if (slot == heap_mod.closed) return heap.upvalueValue(upvalue);
        return &self.stack[slot];
    }

    /// Returns the open upvalue for stack `slot`, making one if there isn't one yet.
    /// The caller must have `functions.upvalue_bytes` free.
    fn captureUpvalue(self: *VM, slot: usize) Ref {
        const heap = &self.machine.heap;

        // The list is sorted highest slot first, so the search can stop at the first one lower.
        var link = &heap.open;
        while (link.* != heap_mod.none) {
            const upvalue = heap.object(heap_mod.Upvalue, link.*);
            if (upvalue.slot == slot) return link.*;
            if (upvalue.slot < slot) break;
            link = &upvalue.next;
        }

        const created = functions.allocUpvalue(heap, @intCast(slot), link.*).?;
        link.* = created;
        return created;
    }

    /// Moves the variables of every open upvalue at or above stack `slot` into the upvalues,
    /// since they're about to leave the stack.
    fn closeUpvalues(self: *VM, slot: usize) void {
        const heap = &self.machine.heap;
        while (heap.open != heap_mod.none) {
            const upvalue = heap.object(heap_mod.Upvalue, heap.open);
            if (upvalue.slot < slot) return;

            heap.upvalueValue(heap.open).* = self.stack[upvalue.slot];
            upvalue.slot = heap_mod.closed;
            heap.open = upvalue.next;
            upvalue.next = heap_mod.none;
        }
    }

    /// Allocates a string of `len` bytes, collecting garbage first if the heap is full.
    fn allocString(self: *VM, len: u32) ?Ref {
        const heap = &self.machine.heap;
        if (gc_stress) self.collectGarbage();
        return strings.alloc(heap, len) orelse {
            self.collectGarbage();
            return strings.alloc(heap, len);
        };
    }

    /// Make sure `n` bytes are free, collecting garbage if they aren't.
    fn reserve(self: *VM, n: u32) bool {
        const heap = &self.machine.heap;
        if (gc_stress or heap.free() < n) self.collectGarbage();
        return heap.free() >= n;
    }

    fn indexError(self: *VM, err: arrays.WriteError, array: Ref, index: f64) bool {
        return switch (err) {
            error.Zero => self.runtimeError(.index, "arrays are 1-based, index 0 is invalid", .{}),
            error.Fractional => self.runtimeError(.index, "array index expected whole number, got {d}", .{Value.printable(index)}),
            error.OutOfRange => self.runtimeError(.index, "array index {d} is out of range for length {d}", .{ index, arrays.items(&self.machine.heap, array).len }),
        };
    }

    fn tooDeep(self: *VM) bool {
        return self.runtimeError(.stack_overflow, "value too deeply nested or cyclic", .{});
    }

    fn collectGarbage(self: *VM) void {
        self.machine.collect(self.stack[0..self.sp]);
    }

    /// Returns the variable of the running closure's upvalue `index`, or null if its declaration
    /// hasn't run yet.
    inline fn declaredUpvalue(self: *VM, index: u8) ?*Value {
        const variable = self.upvalueVariable(self.currentUpvalues()[index]);
        if (variable.* == .undeclared) {
            _ = self.runtimeError(.undefined, "'{s}' used before its declaration", .{strings.bytes(&self.machine.heap, variable.undeclared)});
            return null;
        }

        return variable;
    }

    /// Returns the global in `slot`, or null.
    inline fn declaredGlobal(self: *VM, slot: u16) ?*globals.Global {
        const global = &self.machine.names.pool[slot];
        if (!global.declared) {
            _ = self.runtimeError(.undefined, "undefined variable '{s}'", .{strings.bytes(&self.machine.heap, global.name)});
            return null;
        }

        return global;
    }

    fn runtimeError(self: *VM, reason: Reason, comptime message: []const u8, args: anytype) bool {
        self.machine.report.write(reason, message, args);

        return false;
    }
};

// ---- TESTS -------------------------------------------------------------------------------------

const testing = @import("std").testing;

fn expectOutput(source: []const u8, expected: []const u8) !void {
    io.beginCapture();
    defer io.endCapture();
    var report: Report = .{};
    const code = interpretSource(source, &report);

    // A failed program prints nothing, so show why it failed instead of an empty output.
    if (code == .failed) {
        std.debug.print("program failed:\n{s}\n", .{report.text()});
        return error.TestUnexpectedResult;
    }
    try testing.expectEqualStrings(expected, std.mem.trimEnd(u8, io.captured(), "\n"));
    try testing.expectEqual(Status.finished, code);
}

fn expectFailure(source: []const u8, reason: Reason, message: []const u8) !void {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();

    try testing.expectEqual(Status.failed, evalIn(m, source));
    try expectReport(m, reason, message);
    try testing.expectEqualStrings("", io.captured());
}

fn expectReport(m: *Machine, reason: Reason, message: []const u8) !void {
    var buf: [report_mod.size]u8 = undefined;
    const expected = try std.fmt.bufPrint(&buf, "{s}\n0\n0\n{s}", .{ @tagName(reason), message });
    try testing.expectEqualStrings(expected, noka_report(m)[0..noka_report_len(m)]);
}

fn evalIn(m: *Machine, source: []const u8) Status {
    @memcpy(noka_memory(m)[0x00000..][0..source.len], source);
    return noka_eval(m, source.len);
}

/// Writes a noka program that declares `count` globals, followed by `tail`.
fn declareGlobals(buf: []u8, count: usize, tail: []const u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    for (0..count) |i| try w.print("g{d} : {d}\n", .{ i, i });
    try w.writeAll(tail);

    return w.buffered();
}

/// Writes a noka program where `fn() a0 + ...` captures `count` variables, half declared in each
/// of the two functions around it, with `middle` functions in between. It returns the sum.
fn declareCaptures(buf: []u8, count: usize, middle: usize) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try w.writeAll("fn f0()\n");
    for (0..count / 2) |i| try w.print("a{d} : 1\n", .{i});
    try w.writeAll("fn f1()\n");
    for (count / 2..count) |i| try w.print("a{d} : 1\n", .{i});
    for (0..middle) |_| try w.writeAll("fn()\n");
    try w.writeAll("fn() a0");
    for (1..count) |i| try w.print(" + a{d}", .{i});
    for (0..middle) |_| try w.writeAll("\nend()");
    try w.writeAll("\nend\nf1()\nend\nf0()()");

    return w.buffered();
}

test "debug flags are off" {
    try testing.expect(!debug_print_bytecode);
    try testing.expect(!debug_trace_execution);
}

test "ignore spaces" {
    try expectOutput("2<3", "true");
    try expectOutput("2 < 3", "true");
}

test "literals" {
    try expectOutput("true", "true");
    try expectOutput("false", "false");
    try expectOutput("nil", "nil");
    try expectOutput("42", "42");
    try expectOutput("3.14", "3.14");
}

test "arithmetic" {
    try expectOutput("1 + 2", "3");
    try expectOutput("7 - 9", "-2");
    try expectOutput("6 * 7", "42");
    try expectOutput("10 / 4", "2.5");
}

test "equality" {
    try expectOutput("1 == 1", "true");
    try expectOutput("1 != 2", "true");
    try expectOutput("true == true", "true");
    try expectOutput("nil == nil", "true");
    try expectOutput("nil == false", "false");
    try expectOutput("1 == true", "false");
}

test "comparison" {
    try expectOutput("1 < 2", "true");
    try expectOutput("2 > 1", "true");
    try expectOutput("3 <= 4", "true");
    try expectOutput("4 >= 3", "true");
    try expectOutput("5 <= 5", "true");
    try expectOutput("6 >= 6", "true");
    try expectFailure("1 < true", .type, "compare expected two numbers, got number and boolean");
}

test "boolean logical operators" {
    try expectOutput("not true", "false");
    try expectOutput("not false", "true");
    try expectOutput("true and true", "true");
    try expectOutput("true and false", "false");
    try expectOutput("false and true", "false");
    try expectOutput("false and false", "false");
    try expectOutput("true or true", "true");
    try expectOutput("true or false", "true");
    try expectOutput("false or true", "true");
    try expectOutput("false or false", "false");
    try expectFailure("not 1", .type, "'not' expected boolean, got number");
    try expectFailure("1 and 2", .type, "condition expected boolean, got number");
    try expectFailure("true band 1", .type, "'band' expected two numbers, got boolean and number");
    try expectFailure("1.5 band 2", .math, "bitwise expected whole number, got 1.5");
    try expectFailure("5000000000 bor 1", .math, "bitwise expected 32-bit number, got 5000000000");
    try expectFailure("!true", .compile, "at end: '!' is not an operator, use 'not' for logical negation");
}

test "bitwise logical operators" {
    try expectOutput("12 band 10", "8");
    try expectOutput("12 bor 10", "14");
    try expectOutput("12 bxor 10", "6");
    try expectOutput("bnot -3", "2");
    try expectOutput("bnot 0", "-1");
    try expectOutput("1 bor 2 band 3", "3");
}

test "short-circuiting operators" {
    try expectOutput("false and (1 + true)", "false");
    try expectFailure("true and (1 + true)", .type, "'add' expected two numbers or strings, got number and boolean");
    try expectOutput("true or (1 + true)", "true");
    try expectFailure("false or (1 + true)", .type, "'add' expected two numbers or strings, got number and boolean");
    try expectOutput("3 ?? (1 + true)", "3");
}

test "arithmetic on non-numbers is a runtime error" {
    try expectFailure("1 + true", .type, "'add' expected two numbers or strings, got number and boolean");
    try expectFailure("nil - false", .type, "'subtract' expected two numbers, got nil and boolean");
    try expectFailure("3 * true", .type, "'multiply' expected two numbers, got number and boolean");
    try expectFailure("false / 4", .type, "'divide' expected two numbers, got boolean and number");
}

test "negating a non-number is a runtime error" {
    try expectFailure("-true", .type, "negate expected number, got boolean");
    try expectFailure("-nil", .type, "negate expected number, got nil");
}

test "precedence and grouping" {
    try expectOutput("1 - 2 - 3", "-4");
    try expectOutput("1 + 2 * 3", "7");
    try expectOutput("(1 + 2) * 3", "9");
    try expectOutput("8 / 4 / 2", "1");
    try expectOutput("2 < 3 == true", "true");
    try expectOutput("not true == false", "true");
    try expectOutput("1 << 2 + 1", "8");
    try expectOutput("2 * 3 ** 2", "18");
    //TODO: one case per bitwise level against equality, mirroring LANGUAGE.md's table
}

test "right-associativity" {
    try expectOutput("2 ** 3 ** 2", "512");
}

test "modulo" {
    try expectOutput("8 % 3", "2");
    try expectOutput("-7 % 3", "-1");
}

test "shift" {
    try expectOutput("2 << 3", "16");
    try expectOutput("-8 >> 1", "-4");
}

test "unary minus" {
    try expectOutput("-5", "-5");
    try expectOutput("--5", "5");
    try expectOutput("-2 * 3", "-6");
    try expectOutput("-(0 / 0)", "nan");
}

test "blocks and locals" {
    try expectOutput("do\n  a : 2\n a * 3\nend", "6");
    try expectOutput("x : do\n  a : 2\n  b : 3\n  a + b\nend\nx", "5");
    try expectOutput("do end", "nil");
    try expectOutput("a : 1\ndo\n  a : 2\n  a\nend", "2"); // shadowing
    try expectOutput("a : 1\ndo\n  a : 2\nend\na", "1");
    try expectOutput("1 + do\n  a : 2\n  a\nend", "3");
    try expectOutput("do\n  a : 1\n  a = 2\n  a\nend", "2");
    try expectFailure("do\n  a : 1\n  a : 2\nend", .compile, "at 'a': 'a' has already been declared");
}

test "strings" {
    try expectOutput("\"hello\"", "hello");
    try expectOutput("'hello'", "hello");
    try expectOutput("\"\"", "");
    try expectOutput("'Noka says \"hi\"'", "Noka says \"hi\"");
    try expectOutput("\"it's fine\"", "it's fine");
}

test "string escapes" {
    try expectOutput("\"a\\tb\"", "a\tb");
    try expectOutput("\"a\\nb\"", "a\nb");
    try expectOutput("\"a\\\\b\"", "a\\b");
    try expectOutput("\"a\\\"b\"", "a\"b");
    try expectOutput("'a\\'b'", "a'b");
    try expectFailure("\"a\\qb\"", .compile, "at '\"a\\qb\"': unknown escape '\\q'");
}

test "string concatenation" {
    try expectOutput("\"foo\" + \"bar\"", "foobar");
    try expectOutput("\"a\" + \"b\" + \"c\"", "abc");
    try expectFailure("\"score: \" + 10", .type, "'add' expected two numbers or strings, got string and number");
    try expectFailure("\"a\" - \"b\"", .type, "'subtract' expected two numbers, got string and string");
    try expectFailure("s : \"ab\"\nwhile true\n  s = s + s\nend", .oom, "out of memory");
}

test "a program that makes more garbage than the heap holds keeps running" {
    // `nope` gets a global slot but is never declared.
    try expectOutput("while false\n  nope\nend\ni : 0\ns : \"\"\nwhile i < 10000\n  s = \"ab\" + \"cd\"\n  i = i + 1\nend\ns", "abcd");
}

test "strings in globals, locals and operands survive a collection" {
    try expectOutput(
        \\junk : "x" + "y"
        \\junk = nil
        \\kept : "a" + "b"
        \\last : ""
        \\do
        \\  local : "c" + "d"
        \\  i : 0
        \\  while i < 10000
        \\    last = ("e" + "f") + ("g" + "h")
        \\    i = i + 1
        \\  end
        \\  kept + local + last
        \\end
    , "abcdefgh");
}

test "noka_draw collects garbage once it fills half the heap" {
    // Stress mode collects after every draw.
    if (gc_stress) return error.SkipZigTest;

    const m = noka_machine_new().?;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();

    // Each line doubles `s`, and the strings it replaces become garbage.
    // Every string becomes garbage once `s` is nil.
    try testing.expectEqual(Status.finished, evalIn(m,
        \\s : "ab"
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = nil
    ));
    const free = m.heap.free();
    try testing.expect(m.heap.filled(1, 2));
    _ = noka_draw(m);
    try testing.expect(m.heap.free() > free);
}

test "noka_draw leaves the heap alone when it is less than half filled" {
    // Stress mode collects after every draw.
    if (gc_stress) return error.SkipZigTest;

    const m = noka_machine_new().?;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();

    try testing.expectEqual(Status.finished, evalIn(m, "junk : \"a\" + \"b\"\njunk = nil"));
    const free = m.heap.free();
    _ = noka_draw(m);
    try testing.expectEqual(free, m.heap.free());
}

test "a loop collects garbage before the heap fills" {
    const m = noka_machine_new().?;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();

    try testing.expectEqual(Status.finished, evalIn(m, "i : 0\nwhile i < 10000\n  s : \"ab\" + \"cd\"\n  i = i + 1\nend"));
    try testing.expect(!m.heap.filled(3, 4));
}

test "an eval collects the garbage an earlier eval left before it compiles" {
    const m = noka_machine_new().?;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();

    // Leaves about 96 KiB of garbage.
    try testing.expectEqual(Status.finished, evalIn(m,
        \\s : "ab"
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = s + s
        \\s = nil
    ));

    // A 40 KiB string literal fits only once that garbage is removed.
    var source: [40 * 1024]u8 = undefined;
    @memset(&source, 'x');
    source[0..5].* = "t : \"".*;
    source[source.len - 1] = '"';
    try testing.expectEqual(Status.finished, evalIn(m, &source));
}

test "string equality" {
    try expectOutput("\"a\" == \"a\"", "true");
    try expectOutput("\"a\" == \"b\"", "false");
    try expectOutput("\"a\" != \"b\"", "true");
    try expectOutput("\"ab\" == \"a\" + \"b\"", "true");
    try expectOutput("\"a\" + \"b\" == \"a\" + \"b\"", "true");
    try expectOutput("\"a\" + \"b\" == \"a\" + \"c\"", "false");
    try expectOutput("\"a\" + \"b\" == \"a\" + \"bc\"", "false");
    try expectOutput("\"a\" == 1", "false");
    try expectOutput("\"\" == nil", "false");
}

fn nestArrays(buf: []u8, wraps: usize, tail: []const u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try w.print("a : []\nb : []\ni : 0\nwhile i < {d}\n  a = [a]\n  b = [b]\n  i = i + 1\nend\n", .{wraps});
    try w.writeAll(tail);

    return w.buffered();
}

test "array literals" {
    try expectOutput("[]", "[]");
    try expectOutput("[1, 2, 3]", "[1, 2, 3]");
    try expectOutput("[1, [2, 3], []]", "[1, [2, 3], []]");
    try expectOutput("[1, 2,]", "[1, 2]");
    try expectOutput("[1, nil, 3]", "[1, nil, 3]");
    try expectOutput("[true, 0.5, 1 + 1]", "[true, 0.5, 2]");
    try expectFailure("[1, 2", .compile, "at end: expected ']' after array elements");
    try expectFailure("[,]", .compile, "at ',': expected expression");
}

test "an array literal can hold more than 255 elements" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("a : [");
    for (1..301) |i| try w.print("{d}, ", .{i});
    try w.writeAll("]\n[a[1], a[64], a[65], a[300], a[301]]");

    try expectOutput(w.buffered(), "[1, 64, 65, 300, nil]");
}

test "strings inside arrays print quoted and escaped" {
    try expectOutput("[\"a\", \"b\" + \"c\"]", "[\"a\", \"bc\"]");
    try expectOutput("[\"say \\\"hi\\\"\", \"a\\\\b\", \"a\\nb\", \"a\\tb\"]", "[\"say \\\"hi\\\"\", \"a\\\\b\", \"a\\nb\", \"a\tb\"]");
}

test "array index reads" {
    try expectOutput("[10, 20, 30][1]", "10");
    try expectOutput("[10, 20, 30][3]", "30");
    try expectOutput("[10, 20, 30][4]", "nil");
    try expectOutput("[10, 20, 30][-1]", "30");
    try expectOutput("[10, 20, 30][-3]", "10");
    try expectOutput("[10, 20, 30][-4]", "nil");
    try expectOutput("[10, 20, 30][100000000000000000000]", "nil");
    try expectOutput("[][1]", "nil");
    try expectOutput("[1, nil, 3][2]", "nil");
    try expectOutput("a : [[1, 2], [3]]\na[1][2]", "2");
    try expectOutput("i : 1\n[10, 20][i + 1]", "20");
    try expectOutput("-[5][1]", "-5");
}

test "bad array indices panic" {
    try expectFailure("[1][0]", .index, "arrays are 1-based, index 0 is invalid");
    try expectFailure("[1][-0]", .index, "arrays are 1-based, index 0 is invalid");
    try expectFailure("[1][1.5]", .index, "array index expected whole number, got 1.5");
    try expectFailure("[1][0 / 0]", .index, "array index expected whole number, got nan");
    try expectFailure("[1][\"a\"]", .type, "array index expected number, got string");
    try expectFailure("[1][nil]", .type, "array index expected number, got nil");
    try expectFailure("5[1]", .type, "index expected array or object, got number");
    try expectFailure("nil[1]", .type, "index expected array or object, got nil");
    try expectFailure("\"abc\"[1]", .type, "index expected array or object, got string");
    try expectFailure("[1][1", .compile, "at end: expected ']' after index");
}

test "array equality is deep" {
    try expectOutput("[] == []", "true");
    try expectOutput("[1, 2] == [1, 2]", "true");
    try expectOutput("[1, 2] == [2, 1]", "false");
    try expectOutput("[1] == [1, 2]", "false");
    try expectOutput("[1, nil] != [1, nil]", "false");
    try expectOutput("[[1, \"ab\"]] == [[1, \"a\" + \"b\"]]", "true");
    try expectOutput("[[1]] == [[2]]", "false");
    try expectOutput("[1] == 1", "false");
    try expectOutput("[-0] == [0]", "true");
    try expectOutput("[0 / 0] == [0 / 0]", "false");
    try expectOutput("a : [0 / 0]\na == a", "true");
}

test "array equality goes 64 arrays deep" {
    var buf: [256]u8 = undefined;

    try expectOutput(try nestArrays(&buf, 63, "a == b"), "true");
    try expectFailure(try nestArrays(&buf, 64, "a == b"), .stack_overflow, "value too deeply nested or cyclic");
    try expectFailure(try nestArrays(&buf, 64, "[a] in [[b]]"), .stack_overflow, "value too deeply nested or cyclic");
    try expectOutput(try nestArrays(&buf, 64, "a == a"), "true");
}

test "array printing goes 64 arrays deep" {
    var buf: [256]u8 = undefined;
    var expected: [133]u8 = undefined;

    @memset(expected[0..64], '[');
    @memset(expected[64..128], ']');
    try expectOutput(try nestArrays(&buf, 63, "a"), expected[0..128]);

    @memset(expected[0..64], '[');
    expected[64..69].* = "[...]".*;
    @memset(expected[69..133], ']');
    try expectOutput(try nestArrays(&buf, 64, "a"), &expected);
}

test "array 'in' operator" {
    try expectOutput("2 in [1, 2, 3]", "true");
    try expectOutput("4 in [1, 2, 3]", "false");
    try expectOutput("4 not in [1, 2, 3]", "true");
    try expectOutput("1 in []", "false");
    try expectOutput("nil in [1, nil]", "true");
    try expectOutput("\"ab\" in [\"a\" + \"b\"]", "true");
    try expectOutput("[1] in [[2], [1]]", "true");
    try expectFailure("1 in 5", .type, "'in' expected array, object, or string, got number");
}

test "arrays and what they hold survive a collection" {
    try expectOutput(
        \\keep : ["a" + "b", [1, "c" + "d"]]
        \\i : 0
        \\while i < 10000
        \\  junk : [i, "e" + "f", [i]]
        \\  i = i + 1
        \\end
        \\keep
    , "[\"ab\", [1, \"cd\"]]");
}

test "an array literal collects garbage when the heap is full" {
    // Padding takes up permanent space, so after the last doubling there's room for `s` but not
    // for the array. The array only fits once the previous `s` is collected.
    var source: [40 * 1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&source);
    try w.writeAll("pad : \"");
    for (0..32 * 1024 - 300) |_| try w.writeByte('x');
    try w.writeAll("\"\ns : \"ab\"\n");
    for (0..15) |_| try w.writeAll("s = s + s\n");
    try w.writeAll("[1, 2, 3, 4, 5, 6, 7, 8, 9, 10]");

    try expectOutput(w.buffered(), "[1, 2, 3, 4, 5, 6, 7, 8, 9, 10]");
}

test "arrays that stay reachable fill the heap" {
    try expectFailure("a : []\nwhile true\n  a = [a, a]\nend", .oom, "out of memory");
}

test "array index write" {
    try expectOutput("a : [1, 2, 3]\na[2] = 20\na", "[1, 20, 3]");
    try expectOutput("a : [1, 2, 3]\na[-1] = 30\na", "[1, 2, 30]");
    try expectOutput("a : [1, 2]\na[1] = 5", "5");
    try expectOutput("a : [[1], [2]]\na[2][1] = 9\na", "[[1], [9]]");
    try expectOutput("a : [1]\nb : a\nb[1] = 2\na", "[2]");
    try expectFailure("a : [1]\n1 + a[1] = 2", .compile, "at '=': invalid assignment target");
}

test "writing at length + 1 appends" {
    try expectOutput("items : []\nitems[1] = \"sword\"\nitems", "[\"sword\"]");
    try expectOutput("a : [1, 2, 3]\na[4] = 4\na[5] = 5\na", "[1, 2, 3, 4, 5]");
    try expectOutput(
        \\a: []
        \\i : 1
        \\while i <= 100
        \\  a[i] = i
        \\  i = i + 1
        \\end
        \\[a[1], a[50], a[100], a[101], a[-100]]
    , "[1, 50, 100, nil, 1]");
}

test "bad array index writes panic" {
    try expectFailure("a : [1, 2, 3]\na[5] = 1", .index, "array index 5 is out of range for length 3");
    try expectFailure("a : [1, 2, 3]\na[-4] = 1", .index, "array index -4 is out of range for length 3");
    try expectFailure("a : []\na[0] = 1", .index, "arrays are 1-based, index 0 is invalid");
    try expectFailure("a : [1]\na[1.5] = 1", .index, "array index expected whole number, got 1.5");
    try expectFailure("a : [1]\na[\"x\"] = 1", .type, "array index expected number, got string");
    try expectFailure("x : 5\nx[1] = 1", .type, "index expected array or object, got number");
}

test "an array can hold itself" {
    try expectOutput("a : [1]\na[1] = a\na", "[[...]]");
    try expectOutput("a : [1, 2]\na[2] = [a]\na", "[1, [[...]]]");
    try expectOutput("a : [0]\na[1] = a\na == a", "true");
    try expectOutput("a : [0]\na[1] = a\na in a", "true");
    try expectFailure("a : [0]\nb : [0]\na[1] = a\nb[1] = b\na == b", .stack_overflow, "value too deeply nested or cyclic");
}

test "arrays that grow survive a collection" {
    try expectOutput(
        \\keep : []
        \\i : 1
        \\while i <= 200
        \\  keep[i] = "v" + "w"
        \\  junk : [i, [i]]
        \\  i = i + 1
        \\end
        \\[keep[1], keep[200]]
    , "[\"vw\", \"vw\"]");
}

test "growing an array can move it and the value being written" {
    // `junk` dies just before the write, without another allocation that would collect it first.
    try expectOutput("junk : [1]\nv : \"a\" + \"b\"\nkeep: []\nkeep[1] = (junk = nil) ?? v\nkeep", "[\"ab\"]");
}

test "arrays growing side by side keep their values" {
    try expectOutput(
        \\a : []
        \\b : []
        \\i : 1
        \\while i <= 9
        \\  a[i] = i
        \\  b[i] = -i
        \\  i = i + 1
        \\end
        \\[a, b]
    , "[[1, 2, 3, 4, 5, 6, 7, 8, 9], [-1, -2, -3, -4, -5, -6, -7, -8, -9]]");
}

test "an array that keeps growing fills the heap" {
    try expectFailure("a : []\ni : 1\nwhile true\n  a[i] = i\n  i = i + 1\nend", .oom, "out of memory");
}

test "good object literals" {
    try expectOutput("{}", "{}");
    try expectOutput("{x: 1, y: 2}", "{x: 1, y: 2}");
    try expectOutput("name : \"noka\"\nver : 2\n{name, ver}", "{name: \"noka\", ver: 2}");
    try expectOutput("{\"max-hp\": 100, \"save path\": \"disc0\"}", "{\"max-hp\": 100, \"save path\": \"disc0\"}");
    try expectOutput("{\"plain\": 1, \"_x2\": 2}", "{plain: 1, _x2: 2}");
    try expectOutput("{\"\": 1, \"1a\": 2, \"a\\\"b\": 3}", "{\"\": 1, \"1a\": 2, \"a\\\"b\": 3}");
    try expectOutput("{next: 1, nil: 2}", "{next: 1, nil: 2}");
    try expectOutput("{a: nil, b: 1}", "{b: 1}");
    try expectOutput("{a: nil}", "{}");
    try expectOutput("{a: [1, {b: \"c\"}]}", "{a: [1, {b: \"c\"}]}");
    try expectOutput("{x: 1,}", "{x: 1}");
}

test "bad object literals" {
    try expectFailure("{a: 1, a: 2}", .compile, "at 'a': duplicate key 'a'");
    try expectFailure("{a: 1, \"a\": 2}", .compile, "at '\"a\"': duplicate key 'a'");
    try expectFailure("{next}", .compile, "at '}': expected ':' after key");
    try expectFailure("{\"a\"}", .compile, "at '}': expected ':' after key");
    try expectFailure("{a 1}", .compile, "at '1': expected '}' after object fields");
    try expectFailure("{1: 2}", .compile, "at '1': expected key");
    try expectFailure("x : 1\n{x = 2}", .compile, "at '=': expected '}' after object fields");
    try expectFailure("{a: 1", .compile, "at end: expected '}' after object fields");
}

test "an object literal holds up to 127 keys" {
    var buf: [2048]u8 = undefined;

    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("{");
    for (0..128) |i| try w.print("k{d}: {d}, ", .{ i, i });
    try w.writeAll("}.k127");
    try expectFailure(w.buffered(), .compile, "at 'k127': too many keys in one object literal");

    w = .fixed(&buf);
    try w.writeAll("{");
    for (0..127) |i| try w.print("k{d}: {d}, ", .{ i, i });
    try w.writeAll("}.k126");
    try expectOutput(w.buffered(), "126");
}

test "object field reads" {
    try expectOutput("info : {name: \"noka\", ver: 2}\ninfo.name", "noka");
    try expectOutput("info : {name: \"noka\", ver: 2}\ninfo[\"ver\"]", "2");
    try expectOutput("info : {name: \"noka\"}\n[info.missing, info[\"missing\"]]", "[nil, nil]");
    try expectOutput("info : {name: \"noka\"}\ninfo[\"na\" + \"me\"]", "noka");
    try expectOutput("{next: 1}.next", "1");
    try expectOutput("{a: {b: [5]}}.a.b[1]", "5");
    try expectOutput("o : {a: nil}\no.a", "nil");
    try expectOutput("{a: \"b\"}.b", "nil");
}

test "bad field reads panic" {
    try expectFailure("n : 5\nn.x", .type, "field access expected object, got number");
    try expectFailure("nil.x", .type, "field access expected object, got nil");
    try expectFailure("true.x", .type, "field access expected object, got boolean");
    try expectFailure("[1].x", .type, "field access expected object, got array");
    try expectFailure("{a: 1}[1]", .type, "object key expected string, got number");
    try expectFailure("{a: 1}.1", .compile, "at '1': expected field name after '.'");
}

test "object equality is deep" {
    try expectOutput("{} == {}", "true");
    try expectOutput("{a: 1, b: 2} == {b: 2, a: 1}", "true");
    try expectOutput("{a: 1} == {a: 2}", "false");
    try expectOutput("{a: 1} == {a: 1, b: 2}", "false");
    try expectOutput("{a: 1, b: 2} == {a: 1}", "false");
    try expectOutput("{a: 1} == {b: 1}", "false");
    try expectOutput("{a: [1]} == {a: [1]}", "true");
    try expectOutput("{a: \"x\" + \"y\"} == {a: \"xy\"}", "true");
    try expectOutput("{a: nil} == {}", "true");
    try expectOutput("{} == []", "false");
    try expectOutput("o : {a: 0 / 0}\no == o", "true");
}

/// Returns a program that wraps two empty objects in `wraps` objects each, then runs `tail`.
fn nestObjects(buf: []u8, wraps: usize, tail: []const u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try w.print("a : {{}}\nb : {{}}\ni : 0\nwhile i < {d}\n  a = {{k: a}}\n  b = {{k: b}}\n  i = i + 1\nend\n", .{wraps});
    try w.writeAll(tail);

    return w.buffered();
}

test "object equality goes 64 objects deep" {
    var buf: [256]u8 = undefined;

    try expectOutput(try nestObjects(&buf, 63, "a == b"), "true");
    try expectFailure(try nestObjects(&buf, 64, "a == b"), .stack_overflow, "value too deeply nested or cyclic");
    try expectFailure(try nestObjects(&buf, 63, "[a] == [b]"), .stack_overflow, "value too deeply nested or cyclic");
}

test "object printing goes 64 objects deep" {
    var buf: [256]u8 = undefined;
    var expected: [325]u8 = undefined;

    for (0..63) |i| expected[i * 4 ..][0..4].* = "{k: ".*;
    expected[252..254].* = "{}".*;
    @memset(expected[254..317], '}');
    try expectOutput(try nestObjects(&buf, 63, "a"), expected[0..317]);

    for (0..64) |i| expected[i * 4 ..][0..4].* = "{k: ".*;
    expected[256..261].* = "{...}".*;
    @memset(expected[261..325], '}');
    try expectOutput(try nestObjects(&buf, 64, "a"), &expected);
}

test "object 'in' operator" {
    try expectOutput("\"a\" in {a: 1}", "true");
    try expectOutput("\"b\" in {a: 1}", "false");
    try expectOutput("\"b\" not in {a: 1}", "true");
    try expectOutput("\"a\" in {a: nil}", "false");
    try expectOutput("\"x\" + \"y\" in {xy: 1}", "true");
    try expectFailure("1 in {a: 1}", .type, "object key expected string, got number");
}

test "objects and what they hold survive a collection" {
    try expectOutput(
        \\keep : {name: "a" + "b", inner: {v: "c" + "d"}}
        \\i: 0
        \\while i < 10000
        \\  junk : {i: i, s: "e" + "f", inner: {i: i}}
        \\  i = i + 1
        \\end
        \\keep
    , "{name: \"ab\", inner: {v: \"cd\"}}");
}

test "objects that stay reachable fill the heap" {
    try expectFailure("o: {}\nwhile true\n  o = {x: o, y: o}\nend", .oom, "out of memory");
}

test "object field writes" {
    try expectOutput("info : {}\ninfo.name = \"noka\"\ninfo[\"ver\"] = 2\ninfo", "{name: \"noka\", ver: 2}");
    try expectOutput("o : {a: 1, b: 2}\no.a = 3\no", "{a: 3, b: 2}");
    try expectOutput("o : {a: 1}\no.a = 5", "5");
    try expectOutput("o : {a: {b: 1}}\no.a.b = 2\no", "{a: {b: 2}}");
    try expectOutput("o : {}\np : o\np.x = 1\no", "{x: 1}");
    try expectOutput("o : {}\no[\"na\" + \"me\"] = 1\no.name", "1");
    try expectOutput("o : {}\no.next = 1\no", "{next: 1}");
    try expectOutput("o : {a: [1]}\no.a[1] = 2\no", "{a: [2]}");
    try expectOutput("a : [{}]\na[1].x = 1\na", "[{x: 1}]");
    try expectOutput("do\n  o : {}\n  o.a = 1\n  b : 2\n  b\nend", "2");
    try expectFailure("o : {a: 1}\n1 + o.a = 2", .compile, "at '=': invalid assignment target");
}

test "assigning nil deletes a key" {
    try expectOutput("info : {name: \"noka\", ver: 2}\ninfo.name = nil\n[\"name\" in info, info]", "[false, {ver: 2}]");
    try expectOutput("o : {a: 1, b: 2, c: 3}\no.a = nil\no", "{b: 2, c: 3}");
    try expectOutput("o : {a: 1}\no.zz = nil\no", "{a: 1}");
    try expectOutput("o : {a: 1, b: 2}\no.a = nil\no.a = 3\no", "{b: 2, a: 3}");
    try expectOutput("o : {a: 1, b: 2}\no[\"a\"] = nil\no.b = nil\no == {}", "true");
}

test "bad field writes panic" {
    try expectFailure("n : 5\nn.x = 1", .type, "field access expected object, got number");
    try expectFailure("a : [1]\na.x = 1", .type, "field access expected object, got array");
    try expectFailure("o : {}\no[1] = 2", .type, "object key expected string, got number");
}

test "objects grow as keys are added" {
    try expectOutput(
        \\o : {}
        \\k : "k"
        \\i : 0
        \\while i < 50
        \\  o[k] = i
        \\  k = k + "x"
        \\  i = i + 1
        \\end
        \\[o.k, o["kxx"], o[k], "k" in o]
    , "[0, 2, nil, true]");
}

test "an object can hold itself" {
    try expectOutput("o : {}\no.me = o\no", "{me: {...}}");
    try expectOutput("o : {}\no.me = o\no == o", "true");
    try expectOutput("a : [0]\no : {a}\na[1] = o\na", "[{a: [...]}]");
    try expectFailure("a : {}\nb : {}\na.k = a\nb.k = b\na == b", .stack_overflow, "value too deeply nested or cyclic");
}

test "growing an object can move it, the key and the value being written" {
    // `junk` dies just before the write, without another allocation that would collect it first.
    try expectOutput("junk : [1]\nk : \"a\" + \"b\"\nv : \"c\" + \"d\"\no : {}\no[k] = (junk = nil) ?? v\no", "{ab: \"cd\"}");
    try expectOutput("junk : [1]\nv : \"c\" + \"d\"\no : {}\no.ab = (junk = nil) ?? v\no", "{ab: \"cd\"}");
}

test "growing an object collects garbage when the heap is full" {
    // The growth only fits once the previous `s` is collected.
    for ([_][]const u8{ "o.f = 6", "o[\"f\"] = 6" }) |write| {
        var source: [40 * 1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&source);
        try w.writeAll("o : {a: 1, b: 2, c: 3, d: 4, e: 5}\npad : \"");
        for (0..32 * 1024 - 660) |_| try w.writeByte('x');
        try w.writeAll("\"\ns : \"ab\"\n");
        for (0..15) |_| try w.writeAll("s = s + s\n");
        try w.print("{s}\no", .{write});

        try expectOutput(w.buffered(), "{a: 1, b: 2, c: 3, d: 4, e: 5, f: 6}");
    }
}

test "an object that keeps growing fills the heap" {
    try expectFailure("o : {}\nk : \"k\"\nwhile true\n  o[k] = 1\n  k = k + \"x\"\nend", .oom, "out of memory");
}

test "optional field access" {
    try expectOutput("o : nil\no?.a", "nil");
    try expectOutput("o : {a: 1}\no?.a", "1");
    try expectOutput("o : {a: {b: 2}}\no?.a?.b", "2");
    try expectOutput("o : {}\no?.a?.b", "nil");
    try expectOutput("o : nil\no?.a.b.c", "nil");
    try expectOutput("o : nil\no?.next", "nil");
    try expectOutput("o : nil\n[o?.a, 1]", "[nil, 1]");
    try expectOutput("o : nil\no?.a ?? \"none\"", "none");
    try expectOutput("o : nil\no?.a == nil", "true");
    try expectOutput("o : nil\no?.a?", "false");
    try expectOutput("o : {a: 1}\no?.a?", "true");
    try expectFailure("o : {}\no?.a.b", .type, "field access expected object, got nil");
    try expectFailure("n : 5\nn?.a", .type, "field access expected object, got number");
}

test "optional index access" {
    try expectOutput("a : nil\na?[1]", "nil");
    try expectOutput("a : [10]\na?[1]", "10");
    try expectOutput("o : {k: [1, 2]}\no?.k?[2]", "2");
    try expectOutput("a : nil\na?[1][2]", "nil");
    try expectOutput("a : [nil]\na?[1]?.x", "nil");
    try expectOutput("a : nil\ni : 0\na?[i = 1]\ni", "0");
    try expectOutput("a : [5]\no : nil\na[1 + (o?.x ?? 0)]", "5");
    try expectOutput("a : [5]\no : nil\na[(o?.x ?? 0) + 1]", "5");
}

test "optional chains can't be assigned to" {
    try expectFailure("o : {}\no?.a = 1", .compile, "at '=': invalid assignment target");
    try expectFailure("o : {a: {}}\no?.a.b = 1", .compile, "at '=': invalid assignment target");
    try expectFailure("a : [1]\na?[1] = 2", .compile, "at '=': invalid assignment target");
    try expectFailure("o : {a: [1]}\no?.a[1] = 2", .compile, "at '=': invalid assignment target");
}

test "array spread" {
    try expectOutput("a : [1, 2]\n[*a, 3, 4]", "[1, 2, 3, 4]");
    try expectOutput("a : [1, 2]\n[0, *a, *a, 5]", "[0, 1, 2, 1, 2, 5]");
    try expectOutput("a : [1, 2]\n[0, *a]", "[0, 1, 2]");
    try expectOutput("a : [1]\n[*a, *a, *a]", "[1, 1, 1]");
    try expectOutput("[*[]]", "[]");
    try expectOutput("[*[], 1]", "[1]");
    try expectOutput("a : [1, 2]\n[*a] == a", "true");
    try expectOutput("a : [1, 2]\nb : [*a]\nb[1] = 9\na", "[1, 2]");
    try expectFailure("[*5]", .type, "spread expected array, got number");
    try expectFailure("[1, *{}]", .type, "spread expected array, got object");
}

test "array spread after more than 64 elements" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("a : [\"x\", \"y\"]\nb : [");
    for (1..71) |i| try w.print("{d}, ", .{i});
    try w.writeAll("*a, 71]\n[b[64], b[65], b[70], b[71], b[72], b[73]]");

    try expectOutput(w.buffered(), "[64, 65, 70, \"x\", \"y\", 71]");
}

test "object spread" {
    try expectOutput("p : {name: \"noka\", hp: 100, mp: 50}\n{*p, hp: 50}", "{name: \"noka\", hp: 50, mp: 50}");
    try expectOutput("p : {a: 1}\n{*p}", "{a: 1}");
    try expectOutput("p : {a: 1}\n{*p,}", "{a: 1}");
    try expectOutput("p : {a: 1}\n{*p, b: 2, c: 3}", "{a: 1, b: 2, c: 3}");
    try expectOutput("p : {a: 1, b: 2}\n{*p, a: nil}", "{b: 2}");
    try expectOutput("{*{}}", "{}");
    try expectOutput("p : {a: 1}\nc : {*p}\nc.a = 2\np", "{a: 1}");
    try expectFailure("{*5}", .type, "spread expected object, got number");
    try expectFailure("{*[1]}", .type, "spread expected object, got array");
    try expectFailure("b : {}\n{a: 1, *b}", .compile, "at '*': spread must come first in an object literal");
    try expectFailure("b : {}\n{*b, *b}", .compile, "at '*': spread must come first in an object literal");
    try expectFailure("b : {}\n{*b, a: 1, a: 2}", .compile, "at 'a': duplicate key 'a'");
}

test "spreading can move the values being spread" {
    // `junk` dies just before the copy, without another allocation that would collect it first.
    try expectOutput("junk : [1]\na : [\"a\" + \"b\"]\n[*((junk = nil) ?? a), *a]", "[\"ab\", \"ab\"]");
    try expectOutput("junk : [1]\nv : \"a\" + \"b\"\n[*[], (junk = nil) ?? v]", "[\"ab\"]");
    try expectOutput("junk : [1]\np : {s: \"a\" + \"b\"}\n{*((junk = nil) ?? p), t: 1}", "{s: \"ab\", t: 1}");
}

test "a long array literal collects garbage when the heap is full" {
    // The last element doubles `s`, so appending it to the array only fits once the previous `s` is collected.
    var source: [40 * 1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&source);
    try w.writeAll("pad : \"");
    for (0..64 * 1024 - 35000) |_| try w.writeByte('x');
    try w.writeAll("\"\ns : \"ab\"\n");
    for (0..14) |_| try w.writeAll("s = s + s\n");
    try w.writeAll("a : [");
    for (0..64) |_| try w.writeAll("1, ");
    try w.writeAll("(s = s + s) == nil]\na[65]");

    try expectOutput(w.buffered(), "false");
}

test "spreads that stay reachable fill the heap" {
    try expectFailure("a : [1]\nwhile true\n  a = [*a, *a]\nend", .oom, "out of memory");
    try expectFailure("o : {}\nk : \"k\"\nwhile true\n  o = {*o}\n  o[k] = 1\n  k = k + \"x\"\nend", .oom, "out of memory");
}

test "array destructuring" {
    try expectOutput("[x, y] : [10, 20]\n[y, x]", "[20, 10]");
    try expectOutput("do\n[x, y] : [10, 20]\n[y, x]\nend", "[20, 10]");
    try expectOutput("[a] : [1, 2, 3]\na", "1");
    try expectOutput("[a, b] : [1, nil]\nb", "nil");
    try expectOutput("[_, y] : [1, 2]\ny", "2");
    try expectOutput("[] : [1]\n1", "1");
    try expectOutput("[a, b,] : [1, 2]\nb", "2");
    try expectOutput("[a, b] # [1, 2]\na + b", "3");
    try expectFailure("[a, b] # [1, 2]\na = 3", .frozen, "'a' is constant and cannot be reassigned");
    try expectFailure("do\n[a] # [1]\na = 2\nend", .compile, "at 'a': 'a' is constant and cannot be reassigned");
    try expectFailure("do\n[a, a] : [1, 2]\nend", .compile, "at 'a': 'a' has already been declared");
    try expectFailure("[dt] : [1]", .compile, "at 'dt': 'dt' is a built-in");
    try expectFailure("[a b] : [1]", .compile, "at 'b': expected ']' after pattern");
    try expectFailure("[1] : [1]", .compile, "at '1': expected name or pattern");
}

test "array destructuring panics on short or wrong sources" {
    try expectFailure("[a, b] : [1]", .index, "array pattern expected at least 2 elements, got 1");
    try expectFailure("[a, _] : [1]", .index, "array pattern expected at least 2 elements, got 1");
    try expectFailure("[a] : 5", .type, "array pattern expected array, got number");
    try expectFailure("[a] : {a: 1}", .type, "array pattern expected array, got object");
}

test "array rest" {
    try expectOutput("[first, *rest] : [1, 2, 3, 4, 5]\n[first, rest]", "[1, [2, 3, 4, 5]]");
    try expectOutput("[*all] : [1, 2]\nall", "[1, 2]");
    try expectOutput("[*all] : []\nall", "[]");
    try expectOutput("[_, *r] : [1, 2, 3]\nr", "[2, 3]");
    try expectOutput("[a, *r,] : [1]\n[a, r]", "[1, []]");
    try expectOutput("src : [1, 2]\n[*copy] : src\ncopy[1] = 9\nsrc", "[1, 2]");
    try expectOutput("do\n[a, *r] : [1, 2]\nr\nend", "[2]");
    try expectFailure("[a, b, *r] : [1]", .index, "array pattern expected at least 2 elements, got 1");
    try expectFailure("[*front, last] : [1]", .compile, "at 'last': a rest element must be last");
    try expectFailure("[*a, *b] : [1]", .compile, "at '*': a rest element must be last");
    try expectFailure("[*1] : [1]", .compile, "at '1': expected name after '*'");
}

test "a rest can move the array it copies from" {
    // `junk` dies just before the copy, without another allocation that would collect it first.
    try expectOutput("junk : [1]\na : [1, \"a\" + \"b\"]\n[_, *r] : (junk = nil) ?? a\nr", "[\"ab\"]");
}

test "object destructuring" {
    try expectOutput("info : {name: \"noka\", ver: 2, id: 5}\n{name, ver} : info\n[name, ver]", "[\"noka\", 2]");
    try expectOutput("{name: who} : {name: \"noka\"}\nwho", "noka");
    try expectOutput("{next: n, end: e} : {next: 1, end: 2}\n[n, e]", "[1, 2]");
    try expectOutput("do\n{a, b} # {a: 1, b: 2}\na + b\nend", "3");
    try expectOutput("{} : {a: 1}\n1", "1");
    try expectFailure("{a} : {b: 1}", .index, "missing key 'a'");
    try expectFailure("{a} : {a: nil}", .index, "missing key 'a'");
    try expectFailure("{a: x} : {}", .index, "missing key 'a'");
    try expectFailure("{a} : [1]", .type, "object pattern expected object, got array");
    try expectFailure("{} : nil", .type, "object pattern expected object, got nil");
    try expectFailure("{next} : {next: 1}", .compile, "at '}': expected ':' after keyword key 'next'");
    try expectFailure("{a, a: b} : {a: 1}", .compile, "at 'a': duplicate key 'a'");
    try expectFailure("{\"a\"} : {a: 1}", .compile, "at '\"a\"': expected key");
}

test "object rest" {
    try expectOutput("{name, *rest} : {name: \"noka\", ver: 2, id: 5}\nrest", "{ver: 2, id: 5}");
    try expectOutput("{*all} : {a: 1}\nall", "{a: 1}");
    try expectOutput("{*none} : {}\nnone", "{}");
    try expectOutput("src : {a: 1}\n{*copy} : src\ncopy.a = 9\nsrc", "{a: 1}");
    try expectOutput("{a, *r,} : {a: 1, b: 2}\nr", "{b: 2}");
    try expectFailure("{*rest, id} : {id: 5}", .compile, "at 'id': a rest element must be last");
    try expectFailure("{*a, *b} : {}", .compile, "at '*': a rest element must be last");
}

test "an object rest can move the object it copies from" {
    // `junk` dies just before the copy, without another allocation that would collect it first.
    try expectOutput("junk : [1]\no : {a: 1, s: \"a\" + \"b\"}\n{a, *r} : (junk = nil) ?? o\nr", "{s: \"ab\"}");
}

test "destructuring defaults" {
    try expectOutput("[a, b, c ?? 0] : [1, 2]\nc", "0");
    try expectOutput("[a, b ?? 0] : [1, nil]\nb", "0");
    try expectOutput("[a ?? 9] : [1]\na", "1");
    try expectOutput("[a, b ?? 0, *r] : [1]\n[a, b, r]", "[1, 0, []]");
    try expectOutput("{name, age ?? 0} : {name: \"noka\"}\nage", "0");
    try expectOutput("{name: who ?? \"anon\"} : {}\nwho", "anon");
    try expectOutput("{a ?? [1, 2][2]} : {}\na", "2");
    try expectOutput("{a ?? 0, *rest} : {b: 1}\n[a, rest]", "[0, {b: 1}]");
    try expectOutput("do\n[a, b ?? a] : [1]\nb\nend", "1");
    try expectOutput("[a ?? nil ?? 3] : [nil]\na", "3");
    try expectOutput("{a ?? false or 4} : {}\na", "4");
    try expectOutput("[a ?? false or true] : [false]\na", "false");
    try expectFailure("[a ?? 0, b] : [nil]", .index, "array pattern expected at least 2 elements, got 1");
}

test "nested patterns" {
    try expectOutput("data : {pos: [10, 20], stats: {hp: 100}}\n{pos: [x, y], stats: {hp}} : data\n[x, y, hp]", "[10, 20, 100]");
    try expectOutput("do\n{pos: [x, y], stats: {hp}} # {pos: [10, 20], stats: {hp: 100}}\n[x, y, hp]\nend", "[10, 20, 100]");
    try expectOutput("{pos: [x, y] ?? [0, 0]} : {}\n[x, y]", "[0, 0]");
    try expectOutput("[[a, *b], {c: [d]}] : [[1, 2, 3], {c: [4]}]\n[a, b, d]", "[1, [2, 3], 4]");
    try expectOutput("[[a] ?? [5], b] : [nil, 2]\n[a, b]", "[5, 2]");
    try expectFailure("{pos: [x, y]} : {pos: 1}", .type, "array pattern expected array, got number");
    try expectFailure("{pos: [x]} : {}", .index, "missing key 'pos'");
    try expectFailure("[a, 5] : [1, 2]", .compile, "at '5': expected name or pattern");
}

test "destructuring assignment" {
    try expectOutput("a : 1\nb : 2\n[a, b] = [b, a]\n[a, b]", "[2, 1]");
    try expectOutput("do\na : 1\nb : 2\n[a, b] = [b, a]\n[a, b]\nend", "[2, 1]");
    try expectOutput("x : 0\ny : 0\n{pos: [x, y]} = {pos: [3, 4]}\n[x, y]", "[3, 4]");
    try expectOutput("a : 0\nr : 0\n[a, *r] = [1, 2]\n[a, r]", "[1, [2]]");
    try expectOutput("a : 0\nb : 0\n{a, b ?? 7} = {a: 1}\n[a, b]", "[1, 7]");
    try expectOutput("a : 0\n[a] = [1]", "nil");
    try expectFailure("a # 1\n[a] = [2]", .frozen, "'a' is constant and cannot be reassigned");
    try expectFailure("do\na # 1\n[a] = [2]\nend", .compile, "at 'a': 'a' is constant and cannot be reassigned");
    try expectFailure("[nope] = [1]", .undefined, "undefined variable 'nope'");
    try expectFailure("[dt] = [1]", .compile, "at 'dt': cannot assign to built-in 'dt'");
    try expectFailure("a : 0\n[a, a] = [1, 2]", .compile, "at 'a': 'a' is assigned twice in one pattern");
}

test "a default can use a name bound earlier in the pattern" {
    try expectOutput("[a, b ?? a] : [1]\nb", "1");
    try expectOutput("{a, b: c ?? a} : {a: 2}\nc", "2");
    try expectOutput("{pos: [x, y ?? x]} : {pos: [3]}\ny", "3");
    try expectOutput("a : 5\nb : 0\n[a, b ?? a] = [1]\nb", "1");
    try expectOutput("do\na : 5\nb : 0\n[a, b ?? a] = [1]\nb\nend", "1");
}

test "an error before or inside a pattern's source is reported" {
    try expectFailure("[a] : )", .compile, "at ')': expected expression");
    try expectFailure("{a} : ", .compile, "at end: expected expression");
    try expectFailure("x : 1 +\n[a] : [1]", .compile, "at '\\n': expected expression");
    try expectFailure("[[x] ?? )] : [1]", .compile, "at ')': expected expression");
}

test "functions and calls" {
    try expectOutput("fn add(a, b) a + b\nadd(1, 2)", "3");
    try expectOutput("fn f(x)\ny : x * 2\ny + 1\nend\nf(5)", "11");
    try expectOutput("double : fn(x) x * 2\ndouble(4)", "8");
    try expectOutput("(fn(x) x + 1)(1)", "2");
    try expectOutput("fn fact(n)\ncase\nn <= 1 -> 1\n_ -> n * fact(n - 1)\nend\nend\nfact(5)", "120");
    try expectOutput("x : 1\nfn f()\nx : 2\nx\nend\n[f(), x]", "[2, 1]");
    try expectOutput("do\na : 10\nfn g(b) b + 1\ng(a)\nend", "11");
    try expectOutput("fn f()\nend\nf()", "nil");
    try expectOutput("f : nil\nf?()", "nil");
}

test "a top-level function can be called before its declaration" {
    try expectOutput("r : greet()\nfn greet() 1\nr", "1");
    try expectOutput("r : a()\nfn a() b()\nfn b() 2\nr", "2");
    try expectFailure("r : f()\nx : 1\nfn f() x", .undefined, "undefined variable 'x'");
}

test "hoisting skips over every kind of statement to find the declarations" {
    try expectOutput(
        \\a : case 1
        \\  1 -> 2
        \\  _ -> 3
        \\end
        \\b : case true -> 4
        \\g : fn(x)
        \\  x
        \\end
        \\c : while false
        \\  1
        \\end
        \\d : do
        \\  5
        \\end
        \\fn h(y)
        \\  y
        \\end
        \\r : [f(), a, b, g(6), d, h(7)]
        \\fn f() 1
        \\r
    , "[1, 2, 4, 6, 5, 7]");
    try expectFailure("do\nfn helper(x) x * 2\nend\nhelper(1)", .undefined, "undefined variable 'helper'");
}

test "missing arguments are nil, extra ones are dropped" {
    try expectOutput("fn f(a, b) [a, b]\n[f(1), f(1, 2, 3)]", "[[1, nil], [1, 2]]");
}

test "functions print by name and compare by identity" {
    try expectOutput("fn greet() 1\ngreet", "<fn greet>");
    try expectOutput("fn() 1", "<fn>");
    try expectOutput("[fn() 1]", "[<fn>]");
    try expectOutput("fn f() 1\ng : f\nf == g", "true");
    try expectOutput("a : fn() 1\nb : fn() 1\na == b", "false");
}

test "ret" {
    try expectOutput("fn f(x)\ncase\nx > 0 -> ret \"pos\"\n_ -> nil\nend\n\"neg\"\nend\n[f(1), f(-1)]", "[\"pos\", \"neg\"]");
    try expectOutput("fn f()\nret\n5\nend\nf()", "nil");
    try expectOutput("fn f()\ni : 0\nwhile true\ni = i + 1\ncase\ni == 3 -> ret i\n_ -> nil\nend\nend\nend\nf()", "3");
    try expectFailure("ret 1", .compile, "at 'ret': 'ret' outside of a function");
}

test "call panics" {
    try expectFailure("5()", .type, "call expected function, got number");
    try expectFailure("x : nil\nx()", .type, "call expected function, got nil");
    try expectFailure("fn f() f()\nf()", .stack_overflow, "more than 256 nested calls");
    try expectFailure("fn f(n)\ncase\nn > 0 -> [n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, f(n - 1)]\n_ -> 0\nend\nend\nf(300)", .stack_overflow, "more than 4096 stack slots");
}

test "a bracket at the start of a statement is still a literal without ':', '#', or '='" {
    try expectOutput("[1, 2]", "[1, 2]");
    try expectOutput("{a: 1}", "{a: 1}");
    try expectOutput("a : [1]\n[a][1] = 5\na", "[1]");
    try expectOutput("[1] == [1]", "true");
    try expectOutput("{a: [1]}.a", "[1]");
}

test "string 'in' operator" {
    try expectOutput("\"ok\" in \"it is ok\"", "true");
    try expectOutput("\"no\" in \"it is ok\"", "false");
    try expectOutput("\"ok\" not in \"it is ok\"", "false");
    try expectFailure("1 in \"abc\"", .type, "'in' expected two strings, got number and string");
}

test "unterminated/unsupported strings" {
    try expectFailure("\"abc", .compile, "at '\"abc': unterminated string");
    try expectFailure("\"abc\nx\"", .compile, "at '\"abc': unterminated string");
    try expectFailure("f\"hi\"", .compile, "at 'f': string prefixes are not supported (yet)");
    try expectFailure("m'hi'", .compile, "at 'm': string prefixes are not supported (yet)");
}

test "global declarations" {
    try expectOutput("x : 10\nx", "10");
    try expectOutput("x : 10\nx + 5", "15");
    try expectOutput("greeting : \"hi\"\ngreeting + \" there\"", "hi there");
    try expectOutput("a : 1\nb : 2\na + b", "3");
}

test "assignment is an expression" {
    try expectOutput("x : 10\nx = 20\nx", "20");
    try expectOutput("x : 10\nx = 20", "20");
    try expectOutput("x : 10\ny : x = 5\ny + x", "10");
}

test "constants cannot be reassigned" {
    try expectOutput("PI # 3.14\nPI", "3.14");
    try expectFailure("PI # 3.14\nPI = 0", .frozen, "'PI' is constant and cannot be reassigned");
}

test "undeclared and redeclared are runtime errors" {
    try expectFailure("y", .undefined, "undefined variable 'y'");
    try expectFailure("y = 5", .undefined, "undefined variable 'y'");
    try expectFailure("x : 10\nx : 20", .undefined, "'x' has already been declared");
    try expectFailure("x : 10\nx # 20", .undefined, "'x' has already been declared");
}

test "declarations require an initializer" {
    try expectFailure("x :", .compile, "at end: expected expression");
    try expectFailure("a : 1\nb : 2\nc : 3\na * b = c", .compile, "at '=': invalid assignment target");
}

test "globals reset between runs" {
    io.beginCapture();
    defer io.endCapture();
    var report: Report = .{};
    try testing.expectEqual(Status.finished, interpretSource("x : 1\nx", &report));
    try testing.expectEqual(Status.finished, interpretSource("x : 2\nx", &report));
}

test "program scope holds 1024 globals (built-ins don't count)" {
    var buf: [16 * 1024]u8 = undefined;

    try expectOutput(try declareGlobals(&buf, 1024, "g1023 + dt * 60"), "1024");
    try expectFailure(try declareGlobals(&buf, 1025, ""), .compile, "at 'g1024': too many globals");
}

test "a name from an earlier eval can still be declared later" {
    const m = noka_machine_new().?;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();

    try testing.expectEqual(Status.finished, evalIn(m, "while false\n  y\nend")); // nil
    try testing.expectEqual(Status.finished, evalIn(m, "y : 2")); // nil
    try testing.expectEqual(Status.finished, evalIn(m, "y")); // 2
    try testing.expectEqualStrings("nil\nnil\n2\n", io.captured());
}

test "init, tick, and draw are ordinary names" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();

    try testing.expectEqual(Status.running, evalIn(m, "draw : 1\ndraw"));
    try testing.expectEqual(Status.running, evalIn(m, "tick : draw + 1\ntick"));
    try testing.expectEqualStrings("1\n2\n", io.captured());
    try expectFailure("init + 1", .undefined, "undefined variable 'init'");
}

// TODO: when arrays are added test deep-freeze

test "bare case expression" {
    try expectOutput("case 1 < 2 -> \"yes\"", "yes");
    try expectOutput("case 1 > 2 -> \"yes\"", "nil");
    try expectOutput("case\n  1 > 2 -> \"a\"\n  2 > 1 -> \"b\"\nend", "b");
    try expectOutput("case\n  false -> \"a\"\n  _ -> \"fallback\"\nend", "fallback");
    try expectOutput("x : case\n  true -> 10\nend\nx", "10");
    try expectOutput("case true -> do\n  a : 2\n  a * 3\nend", "6");
    try expectFailure("case 1 -> \"x\"", .type, "condition expected boolean, got number");
}

test "single-pattern case expression" {
    try expectOutput("case \"b\"\n  \"a\" -> 1\n  \"b\" -> 2\nend", "2");
    try expectOutput("case 3\n  1 -> \"one\"\n  _ -> \"other\"\nend", "other");
    try expectOutput("case 75\n  > 50 -> \"healthy\"\n  > 20 -> \"hurt\"\n  _ -> \"critical\"\nend", "healthy");
    try expectOutput("case 5\n  >= 5 -> \"ok\"\nend", "ok");
    try expectOutput("case 9\n  1 -> \"one\"\nend", "nil");
    try expectOutput("x : case \"b\"\n  \"b\" -> 2\nend\nx", "2");
    try expectOutput("1 + case 1\n  1 -> 2\nend", "3");
    try expectFailure("case\n  > 5 -> \"x\"\nend", .compile, "at '>': no left-hand side to compare against");
}

test "multi-pattern case expression" {
    try expectOutput("case \"north\"\n  \"up\", \"north\" -> \"go north\"\n  _ -> \"?\"\nend", "go north");
    try expectOutput("case 3\n  1, 2 -> \"low\"\n  3, 4 -> \"high\"\nend", "high");
}

test "guarded case expression" {
    try expectOutput("case 150\n  > 100 if true -> \"epic\"\n  > 100 -> \"great\"\nend", "epic");
    try expectOutput("case 150\n  > 100 if false -> \"epic\"\n  > 100 -> \"great\"\nend", "great");
    try expectFailure("case 1\n  1 if 2 -> \"x\"\nend", .type, "condition expected boolean, got number");
}

test "case bodies can assign" {
    try expectOutput("status : \"\"\ncase\n  true -> status = \"healthy\"\nend\nstatus", "healthy");
    try expectOutput("x : 0\ncase true -> x = 5\nx", "5");
    try expectOutput("x : 0\ncase\n  false -> 1\n  _ -> x = 9\nend\nx", "9");
    try expectOutput("x : 0\ncase 2\n  2 -> x = 7\nend\nx", "7");
}

test "a broken case subject is a compile error" {
    try expectFailure("case )\n  1 -> 2\nend", .compile, "at ')': expected expression");
}

test "newlines around a lone expression are dropped" {
    try expectOutput("1 + 2\n", "3");
    try expectOutput("\n\n1 + 2", "3");
    try expectOutput("\n  \n1 + 2\n  \n\n", "3");
}

test "newline between expressions separates" {
    try expectOutput("1\n2", "2");
    try expectOutput("1\n  \n2", "2");
    try expectOutput("1 + 1\n2 * 3", "6");
    try expectFailure("1 2", .compile, "at '2': expected end of statement");
}

test "compile errors are reported, not executed" {
    try expectFailure("(1 + 2", .compile, "at end: expected ')' after expression");
    try expectFailure("1 +", .compile, "at end: expected expression");
    try expectFailure("$", .compile, "at '$': unexpected character");
}

test "interpretSource gives back a crash report on failure" {
    io.beginCapture();
    defer io.endCapture();
    var report: Report = .{};
    try testing.expectEqual(Status.finished, interpretSource("1 + 1", &report));
    try testing.expectEqual(Status.failed, interpretSource("1 +", &report));
    try testing.expectEqualStrings("compile\n0\n0\nat end: expected expression", report.text());
}

test "exceeding local and stack limits are compile errors" {
    var buf: [8192]u8 = undefined;

    // 255 locals: ok
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("do\n");
    for (0..255) |i| try w.print("  v{d} : {d}\n", .{ i, i });
    try w.writeAll("  v254\nend");
    try expectOutput(w.buffered(), "254");

    w = .fixed(&buf);
    try w.writeAll("do\n");
    for (0..256) |i| try w.print("  v{d} : {d}\n", .{ i, i });
    try w.writeAll("end");
    try expectFailure(w.buffered(), .compile, "at 'v255': too many locals in scope");

    w = .fixed(&buf);
    for (0..300) |_| try w.writeAll("1 + (");
    try w.writeAll("1");
    for (0..300) |_| try w.writeAll(")");
    try expectFailure(w.buffered(), .compile, "at '1': expression too deep");
}

test "unimplemented syntax is a compile error" {
    try expectFailure("1 + for", .compile, "at 'for': not supported (yet)");
    try expectFailure("this", .compile, "at 'this': not supported (yet)");
    try expectFailure("1 + != 2", .compile, "at '!=': expected expression");
}

test "local constants" {
    try expectOutput("do\n  PI # 3\n  PI * 2\nend", "6");
    try expectFailure("do\n  PI # 3\n  PI = 4\nend", .compile, "at 'PI': 'PI' is constant and cannot be reassigned");
    try expectFailure("do\n  PI # 3\n  PI : 4\nend", .compile, "at 'PI': 'PI' has already been declared");
}

test "every comparison pattern" {
    try expectOutput("case 3\n  == 3 -> \"eq\"\nend", "eq");
    try expectOutput("case 3\n  != 3 -> \"ne\"\n  _ -> \"not ne\"\nend", "not ne");
    try expectOutput("case 3\n  < 5 -> \"lt\"\nend", "lt");
    try expectOutput("case 5\n  <= 5 -> \"le\"\nend", "le");
    try expectOutput("case 5\n  > 5 -> \"gt\"\n  >= 5 -> \"ge\"\nend", "ge");
}

test "case structure" {
    try expectOutput("case 1\nend", "nil");
    try expectOutput("case\nend", "nil");
    try expectOutput("case 2\n  2 -> case 3\n    3 -> \"inner\"\n  end\n  _ -> \"outer\"\nend", "inner");
    try expectOutput("do\n  a : 5\n  b : 7\n  case b\n    > a -> b - a\n    _ -> 0\n  end\nend", "2");
    try expectOutput("do\n  r : case 1\n    1 -> 10\n  end\n  z : 5\n  r + z\nend", "15");
    try expectFailure("case 1\n  _ -> 1\n  2 -> 3\nend", .compile, "at '2': '_' must be the last branch");
    try expectFailure("case 1\n  1 -> 2\n", .compile, "at end: expected 'end' to close 'case'");
    try expectFailure("case 1\n  _ -> 2\n", .compile, "at end: expected 'end' to close 'case'");
}

test "while loops" {
    try expectOutput("i : 0\nwhile i < 3\n  i = i + 1\nend", "3");
    try expectOutput("while false\n  1\nend", "nil");
    try expectOutput("x : while false\n  1\nend\nx", "nil");
    try expectOutput("i : 0\nwhile i < 3\n  j : i * 2\n  i = i + 1\n  j\nend", "4");
    try expectFailure("while 1\n  2\nend", .type, "condition expected boolean, got number");
    try expectFailure("while true 1 end", .compile, "at '1': expected newline after 'while' condition");
    try expectFailure("while true\n  1\n", .compile, "at end: expected 'end' to close 'while'");
}

test "stop statement" {
    try expectOutput("i : 0\nwhile true\n  i = i + 1\n  case i == 5 -> stop i * 10\nend", "50");
    try expectOutput("while true\n  stop\nend", "nil");
    try expectOutput("while true\n  do\n    a : 7\n    case a > 5 -> stop a\n  end\nend", "7");
    try expectOutput("i : 0\nwhile true\n  i = i + 1\n  x : 100 + case i\n    3 -> stop i\n    _ -> 0\n  end\nend", "3");
    try expectFailure("stop", .compile, "at 'stop': 'stop' outside of a loop");
    try expectFailure("1 + stop", .compile, "at 'stop': expected expression");
}

test "next statement" {
    try expectOutput("i : 0\ntotal : 0\nwhile i < 6\n  i = i + 1\n  case i % 2 == 0 -> next\n  total = total + i\nend", "9");
    try expectOutput("i : 0\nwhile i < 3\n  i = i + 1\n  a : i\n  case true -> next\nend", "nil");
    try expectFailure("next", .compile, "at 'next': 'next' outside of a loop");
}

test "nested loops" {
    try expectOutput("count : 0\ni : 0\nwhile i < 3\n  i = i + 1\n  j : 0\n  while true\n    j = j + 1\n    count = count + 1\n    case j == 2 -> stop\n  end\nend\ncount", "6");
    try expectOutput("i : 0\nwhile i < 3\n  i = i + 1\n  while true\n    stop i\n  end\nend", "3");
}

test "built-ins" {
    try expectOutput("dt * 60", "1");
    try expectOutput("do\n  dt : 5\n  dt\nend", "5");
    try expectOutput("x : dt\nx * 60", "1");
    try expectFailure("dt : 1", .compile, "at 'dt': 'dt' is a built-in");
    try expectFailure("dt # 1", .compile, "at 'dt': 'dt' is a built-in");
    try expectFailure("dt = 1", .compile, "at 'dt': cannot assign to built-in 'dt'");
    try expectFailure("do\n  dt = 1\nend", .compile, "at 'dt': cannot assign to built-in 'dt'");
    try expectFailure("while false\n  dt = 1\nend", .compile, "at 'dt': cannot assign to built-in 'dt'");
}

// ---- Machine tests -----------------------------------------------------------------------------

test "a machine made with create runs a program" {
    const m = Machine.create() orelse return error.OutOfMemory;
    defer m.destroy();

    io.beginCapture();
    defer io.endCapture();
    try testing.expectEqual(Status.finished, m.compileAndRun("x : 6\nx * 7"));
    try testing.expectEqualStrings("42\n", io.captured());
}

test "two machines keep separate globals" {
    const a = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(a);
    const b = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(b);

    io.beginCapture();
    defer io.endCapture();

    // declare `x` in both machines, there should not be any redeclaration error
    try testing.expectEqual(Status.finished, evalIn(a, "x : 1"));
    try testing.expectEqual(Status.finished, evalIn(b, "x : 2"));
    try testing.expectEqual(Status.finished, evalIn(a, "y : \"only a\""));

    io.beginCapture();
    try testing.expectEqual(Status.finished, evalIn(a, "x"));
    try testing.expectEqual(Status.finished, evalIn(b, "x"));
    try testing.expectEqual(Status.finished, evalIn(a, "y"));
    try testing.expectEqualStrings("1\n2\nonly a\n", io.captured());

    io.beginCapture();
    try testing.expectEqual(Status.failed, evalIn(b, "y"));
    try expectReport(b, .undefined, "undefined variable 'y'");
}

test "resetting one machine leaves the other intact" {
    const a = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(a);
    const b = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(b);

    io.beginCapture();
    defer io.endCapture();

    try testing.expectEqual(Status.finished, evalIn(a, "x : \"from a\""));
    try testing.expectEqual(Status.finished, evalIn(b, "x : \"from b\""));
    noka_reset(a);

    io.beginCapture();
    try testing.expectEqual(Status.failed, evalIn(a, "x"));
    try testing.expectEqual(Status.finished, evalIn(b, "x"));
    try testing.expectEqualStrings("from b\n", io.captured());
    try expectReport(a, .undefined, "undefined variable 'x'");
}

test "each machine has DISC, STACK, and HEAP at correct offsets in their own block" {
    const a = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(a);
    const b = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(b);

    io.beginCapture();
    defer io.endCapture();

    // DISC at 0x00000
    try testing.expectEqual(Status.finished, evalIn(a, "do\n  n : 42\n  s : \"from \" + \"machine a\"\n  n\nend"));
    try testing.expectEqual(Status.finished, evalIn(b, "do\n  n : 7\n  s : \"from \" + \"machine b\"\n  n\nend"));
    try testing.expectEqualStrings("42\n7\n", io.captured());

    // STACK at 0x47000
    const a_slot0 = std.mem.bytesToValue(Value, noka_memory(a)[0x47000..][0..@sizeOf(Value)]);
    const b_slot0 = std.mem.bytesToValue(Value, noka_memory(b)[0x47000..][0..@sizeOf(Value)]);
    try testing.expectEqual(@as(f64, 42), a_slot0.number);
    try testing.expectEqual(@as(f64, 7), b_slot0.number);

    // HEAP at 0x5F000, 128 KiB
    const a_heap = noka_memory(a)[0x5F000..][0 .. 128 * 1024];
    const b_heap = noka_memory(b)[0x5F000..][0 .. 128 * 1024];
    try testing.expect(std.mem.indexOf(u8, a_heap, "from machine a") != null);
    try testing.expect(std.mem.indexOf(u8, a_heap, "from machine b") == null);
    try testing.expect(std.mem.indexOf(u8, b_heap, "from machine b") != null);
    try testing.expect(std.mem.indexOf(u8, b_heap, "from machine a") == null);
}

test "a failed machine refuses later calls" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);

    io.beginCapture();
    defer io.endCapture();
    try testing.expectEqual(Status.failed, evalIn(m, "y"));

    io.beginCapture();
    try testing.expectEqual(Status.failed, evalIn(m, "1"));
    try testing.expectEqual(Status.failed, noka_load(m, 0));
    try testing.expectEqualStrings("", io.captured());
}

test "a crash report is cut off at 1KiB" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();

    try testing.expectEqual(Status.failed, evalIn(m, "\"" ++ @as([report_mod.size]u8, @splat('a')) ++ "\\q\""));
    try testing.expectEqual(@as(usize, report_mod.size), noka_report_len(m));
    try testing.expect(std.mem.startsWith(u8, noka_report(m)[0..report_mod.size], "compile\n0\n0\nat '\"aaaa"));
}

test "a cut-off crash report never ends partway through a character" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();

    // The report's first 17 bytes are `compile\n0\n0\nat '"`, so 1006 'a's end at byte 1022.
    // The two bytes of 'é' would sit at 1023 and 1024, which would get cut off.
    const source = "\"" ++ @as([1006]u8, @splat('a')) ++ "é" ++ @as([1006]u8, @splat('a')) ++ "\\q\"";
    try testing.expectEqual(Status.failed, evalIn(m, source));
    try testing.expectEqual(@as(usize, report_mod.size - 1), noka_report_len(m));
    try testing.expect(std.unicode.utf8ValidateSlice(noka_report(m)[0..noka_report_len(m)]));
}

test "a program without tick or draw is finished" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();

    try testing.expectEqual(Status.finished, evalIn(m, "x : 1"));
    try testing.expectEqual(Status.finished, noka_tick(m));
    try testing.expectEqual(Status.finished, noka_draw(m));
}

test "a program that declares tick or draw is running" {
    const a = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(a);
    const b = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(b);
    io.beginCapture();
    defer io.endCapture();

    try testing.expectEqual(Status.running, evalIn(a, "tick : 1"));
    try testing.expectEqual(Status.running, evalIn(b, "draw : 1"));
}

test "a name that is only read is not declared" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();

    try testing.expectEqual(Status.finished, evalIn(m, "while false\n  tick\nend"));
}

test "a tick, draw or init that is not a function fails" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();

    try testing.expectEqual(Status.running, evalIn(m, "tick : 1\ndraw : nil"));
    try testing.expectEqual(Status.failed, noka_tick(m));
    try expectReport(m, .type, "'tick' expected function, got number");

    noka_reset(m);
    try testing.expectEqual(Status.running, evalIn(m, "draw : nil"));
    try testing.expectEqual(Status.failed, noka_draw(m));
    try expectReport(m, .type, "'draw' expected function, got nil");

    noka_reset(m);
    try testing.expectEqual(Status.failed, evalIn(m, "init : true"));
    try expectReport(m, .type, "'init' expected function, got boolean");
}

test "two machines print through one import with their own handles" {
    const a = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(a);
    const b = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(b);

    io.beginCaptureFrom(a);
    defer io.endCapture();
    try testing.expectEqual(Status.finished, evalIn(a, "\"from a\""));
    try testing.expectEqual(Status.finished, evalIn(b, "\"from b\""));
    try testing.expectEqualStrings("from a\n", io.captured());

    io.beginCaptureFrom(b);
    try testing.expectEqual(Status.finished, evalIn(a, "1"));
    try testing.expectEqual(Status.finished, evalIn(b, "2"));
    try testing.expectEqualStrings("2\n", io.captured());
}

test "a failed machine refuses tick and draw" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();

    try testing.expectEqual(Status.failed, evalIn(m, "tick : 1\ny"));
    try testing.expectEqual(Status.failed, noka_tick(m));
    try testing.expectEqual(Status.failed, noka_draw(m));
    try expectReport(m, .undefined, "undefined variable 'y'");
}

test "resetting a failed machine lets it run again" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);

    io.beginCapture();
    defer io.endCapture();
    try testing.expectEqual(Status.failed, evalIn(m, "y"));
    noka_reset(m);

    try testing.expectEqual(@as(usize, 0), noka_report_len(m));

    io.beginCapture();
    try testing.expectEqual(Status.finished, evalIn(m, "1"));
    try testing.expectEqualStrings("1\n", io.captured());
}

// ---- Disc tests --------------------------------------------------------------------------------

test "eval rejects a length past the disc size" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);

    io.beginCapture();
    defer io.endCapture();
    try testing.expectEqual(Status.failed, noka_eval(m, memory.disc.size + 1));
    try expectReport(m, .disc, "source too large");
}

test "load rejects a length past the disc size" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);

    io.beginCapture();
    defer io.endCapture();
    try testing.expectEqual(Status.failed, noka_load(m, memory.disc.size + 1));
    try expectReport(m, .disc, "disc too large");
}

test "load runs a disc's source" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);

    @memset(m.region(memory.disc), 0);
    const image = disc_mod.forgeDisc(m.region(memory.disc), "1 + 2 * 3");
    io.beginCapture();
    defer io.endCapture();
    try testing.expectEqual(Status.finished, noka_load(m, image.len));
    try testing.expectEqualStrings("7\n", io.captured());
}

test "corrupt disc fails to run" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);

    @memset(m.region(memory.disc), 0);
    const image = disc_mod.forgeDisc(m.region(memory.disc), "1 + 2 * 3");
    @memcpy(image[0..4], "KANO");
    io.beginCapture();
    defer io.endCapture();
    try testing.expectEqual(Status.failed, noka_load(m, image.len));
    try expectReport(m, .disc, "invalid magic header");
}

test "disc with no source fails to run" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);

    @memset(m.region(memory.disc), 0);
    const image = disc_mod.forgeDisc(m.region(memory.disc), "1 + 2 * 3");
    std.mem.writeInt(u16, image[0x16..0x18], 0, .little);
    io.beginCapture();
    defer io.endCapture();
    try testing.expectEqual(Status.failed, noka_load(m, image.len));
    try expectReport(m, .disc, "disc has no source");
}

test "interpretDisc rejects an image past the disc size" {
    const big: [memory.disc.size + 1]u8 = @splat(0);
    io.beginCapture();
    defer io.endCapture();
    var report: Report = .{};
    try testing.expectEqual(Status.failed, interpretDisc(&big, &report));
    try testing.expectEqualStrings("disc\n0\n0\ndisc too large", report.text());
}

test "a function survives later evals" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();

    try testing.expectEqual(Status.finished, evalIn(m, "fn f() 42"));
    try testing.expectEqual(Status.finished, evalIn(m, "x : 1"));
    try testing.expectEqual(Status.finished, evalIn(m, "f()"));
    try testing.expectEqualStrings("nil\nnil\n42\n", io.captured());
}

test "init runs once after the top level" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();

    try testing.expectEqual(Status.finished, evalIn(m, "n : 1\nfn init()\nn = n * 10\nend\nn = n + 1"));
    try testing.expectEqual(Status.finished, evalIn(m, "n"));
    try testing.expectEqualStrings("2\n20\n", io.captured());
}

test "tick and draw run once per call" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();

    try testing.expectEqual(Status.running, evalIn(m, "ticks : 0\ndraws : 0\nfn tick() ticks = ticks + 1\nfn draw() draws = draws + 1"));
    try testing.expectEqual(Status.running, noka_tick(m));
    try testing.expectEqual(Status.running, noka_tick(m));
    try testing.expectEqual(Status.running, noka_draw(m));
    try testing.expectEqual(Status.running, evalIn(m, "[ticks, draws]"));
    try testing.expectEqualStrings("nil\n[2, 1]\n", io.captured());
}

test "a panic inside tick fails the machine" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();

    try testing.expectEqual(Status.running, evalIn(m, "fn tick() 1 + nil"));
    try testing.expectEqual(Status.failed, noka_tick(m));
    try testing.expectEqual(Status.failed, noka_draw(m));
    try testing.expectEqualStrings("type", noka_report(m)[0..4]);
}

test "a lifecycle function's parameters are nil" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();

    try testing.expectEqual(Status.running, evalIn(m, "seen : 0\nfn tick(a, b) seen = [a, b]"));
    try testing.expectEqual(Status.running, noka_tick(m));
    try testing.expectEqual(Status.running, evalIn(m, "seen"));
    try testing.expectEqualStrings("nil\n[nil, nil]\n", io.captured());
}

test "a collection during a call keeps every frame's values" {
    // The inner loop fills the heap with garbage while each caller holds a string in a local.
    try expectOutput(
        \\fn churn()
        \\  i : 0
        \\  while i < 10000
        \\    junk : "ab" + "cd"
        \\    i = i + 1
        \\  end
        \\end
        \\fn inner(s)
        \\  t : s + "2"
        \\  churn()
        \\  t
        \\end
        \\fn outer()
        \\  s : "x" + "1"
        \\  [s, inner(s)]
        \\end
        \\outer()
    , "[\"x1\", \"x12\"]");
}

test "parameter defaults" {
    try expectOutput("fn box(x, y, w: 8, h: 8) [x, y, w, h]\n[box(1, 2), box(1, 2, 3, 4)]", "[[1, 2, 8, 8], [1, 2, 3, 4]]");
    try expectOutput("fn f(a: 5) a\nf(nil)", "5");
    try expectOutput("fn f(a, b: a * 2) [a, b]\nf(3)", "[3, 6]");
    try expectOutput("n : 0\nfn f(a: n = n + 1) a\n[f(), f(), f(9), n]", "[1, 2, 9, 2]");
    try expectOutput("fn f(a?, b?) [a, b]\nf(1)", "[1, nil]");
    try expectOutput("fn f(a, b: case a\n1 -> \"one\"\n_ -> \"many\"\nend, c) [a, b, c]\n[f(1), f(2, nil, 3)]", "[[1, \"one\", nil], [2, \"many\", 3]]");
    try expectOutput("fn f(g: fn(x) x * 2) g(4)\nf()", "8");
    try expectOutput("f : fn(a: 1) a\nf()", "1");
}

test "nil arguments get defaults" {
    try expectOutput("fn foo(a, b, c, d: 10) [a, b, c, d]\nfoo(1, nil, 3)", "[1, nil, 3, 10]");
    try expectOutput("fn f(a: 1, b) [a, b]\nf(nil, 2)", "[1, 2]");
    try expectOutput("fn f(a, b) [a, b]\nf(1, 2, )", "[1, 2]");
    try expectFailure("fn f(a, b) a\nf(1, , 3)", .compile, "at ',': expected expression");
    try expectFailure("fn f(a) a\nf(, 1)", .compile, "at ',': expected expression");
}

test "rest parameters" {
    try expectOutput("fn f(first, *rest) [first, rest]\nf(1, 2, 3, 4)", "[1, [2, 3, 4]]");
    try expectOutput("fn f(*all) all\n[f(), f(1, 2)]", "[[], [1, 2]]");
    try expectOutput("fn f(a, b, *r) [a, b, r]\nf()", "[nil, nil, []]");
    try expectOutput("fn f(a: 9, *r) [a, r]\n[f(), f(1, 2, 3)]", "[[9, []], [1, [2, 3]]]");
    try expectOutput("fn f(a, *r,) r\nf(1, 2)", "[2]");
    try expectFailure("fn f(*front, last) last", .compile, "at 'last': a rest parameter must be last");
    try expectFailure("fn f(a, *r, z: 9) z", .compile, "at 'z': a rest parameter must be last");
    try expectFailure("fn f(*a, *b) a", .compile, "at '*': a rest parameter must be last");
    try expectFailure("fn f(*r: []) r", .compile, "at ':': a rest parameter can't have a default");
}

test "a rest parameter's array survives a collection" {
    try expectOutput("fn f(*r)\ni : 0\nwhile i < 10000\njunk : \"ab\" + \"cd\"\ni = i + 1\nend\nr\nend\nf(\"x\" + \"y\", 2)", "[\"xy\", 2]");
}

test "a function reads and writes the variables of the functions around it" {
    try expectOutput("fn outer()\nx : 1\nfn inner() x\nx = 2\ninner()\nend\nouter()", "2");
    try expectOutput("fn outer()\nx : 1\nfn set(v) x = v\nset(5)\nx\nend\nouter()", "5");
    try expectOutput("fn outer()\nn : 5\nfn f(a: n) a\nf()\nend\nouter()", "5");
    try expectOutput("fn outer()\nx : 1\nfn mid()\nfn inner() x\ninner()\nend\nmid()\nend\nouter()", "1");
    try expectOutput("fn outer()\nx : 1\nfn named() x\nnamed\nend\nouter()", "<fn named>");
    try expectOutput("do\nx : 7\nf : fn() x\nf()\nend", "7");
    try expectFailure("fn f()\nk # 1\nfn() k = 2\nend", .compile, "at 'k': 'k' is constant and cannot be reassigned");
}

test "a closure keeps its variables after the function returns" {
    try expectOutput("fn makeCounter()\ncount : 0\nfn inc()\ncount = count + 1\ncount\nend\ninc\nend\nc : makeCounter()\nc()\nc()\n[c(), c()]", "[3, 4]");
    try expectOutput("fn adder(n) fn(x) x + n\nadd2 : adder(2)\nadd2(40)", "42");
    try expectOutput("fn pair()\nn : 0\n[fn() n, fn(v) n = v]\nend\n[get, set] : pair()\nset(5)\nget()", "5");
    try expectOutput("h : do\nx : 7\ng : fn() x\nx = 8\ng\nend\nh()", "8");
    try expectOutput("fn outer()\nn : 5\nfn f(a: n) a \nf\nend\nouter()()", "5");
}

test "a closure reaches through the functions around it" {
    try expectOutput("fn outer()\nx : 1\nfn mid()\nfn inner() x\ninner\nend\nmid()\nend\nouter()()", "1");
    try expectOutput("fn outer()\nx : 1\nfn mid()\ny : 10\nfn inner()\nx = x + y\nx\nend\ninner\nend\nm : mid()\nm()\nm()\nx\nend\nouter()", "21");
}

test "each loop iteration captures a fresh variable" {
    try expectOutput("fs : [nil, nil, nil]\ni : 0\nwhile i < 3\ni = i + 1\nj : i\nfs[i] = fn() j\nend\n[fs[1](), fs[2](), fs[3]()]", "[1, 2, 3]");
    try expectOutput("fs : [nil, nil, nil]\ni : 0\nwhile i < 3\ni = i + 1\nj : i * 10\nfs[i] = fn() j\nnext\nend\n[fs[1](), fs[2](), fs[3]()]", "[10, 20, 30]");
    try expectOutput("g : while true\nx : 4\nstop fn() x\nend\ng()", "4");
}

test "captured values survive a collection" {
    try expectOutput("fn make()\nx : \"a\" + \"b\"\nfn() x\nend\nf : make()\ni : 0\nwhile i < 10000\njunk : \"ab\" + \"cd\"\ni = i + 1\nend\nf()", "ab");
}

test "a constant closure still changes the variables it captured" {
    try expectOutput("fn make()\nn : 0\nfn()\nn = n + 1\nn\nend\nend\nc # make()\nc()\nc()", "2");
}

test "a function captures at most 255 variables" {
    var buf: [4096]u8 = undefined;
    try expectOutput(try declareCaptures(&buf, 255, 0), "255");
    try expectFailure(try declareCaptures(&buf, 256, 0), .compile, "at 'a255': too many captured variables in one function");
}

test "a function between a variable and its capture counts the capture too" {
    var buf: [4096]u8 = undefined;
    try expectOutput(try declareCaptures(&buf, 255, 1), "255");
    try expectFailure(try declareCaptures(&buf, 256, 1), .compile, "at 'a255': too many captured variables in one function");
}

test "the disassembler shows each variable a closure captures" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();
    try testing.expectEqual(Status.finished, evalIn(m, "fn adder(n) fn(x) x + n"));

    // Starting again drops the program's own output.
    io.beginCapture();
    debug.disassembleChunk(m, &m.heap, &m.chunk, "adder");
    try testing.expectEqualStrings(
        \\== begin adder ==
        \\0000 OP_JUMP 0 -> 18
        \\0003 OP_JUMP 3 -> 12
        \\0006 OP_GET_LOCAL 1
        \\0008 OP_GET_UPVALUE 0
        \\0010 OP_ADD
        \\0011 OP_RETURN
        \\0012 OP_CLOSURE 0 '<fn>'
        \\0015      | local 1
        \\0017 OP_RETURN
        \\0018 OP_CONSTANT 1 '<fn adder>'
        \\0021 OP_DEFINE_GLOBAL 0
        \\0024 OP_NIL
        \\0025 OP_RETURN
        \\== end adder ==
        \\
        \\
    , io.captured());
}

test "a local function can be called before its declaration" {
    try expectOutput("fn outer()\nr : helper(1)\nfn helper(x) x + 1\nr\nend\nouter()", "2");
    try expectOutput("do\nr : helper(5)\nfn helper(x) x * 2\nr\nend", "10");
    try expectOutput("fn outer()\nfn fact(n)\ncase\nn <= 1 -> 1\n_ -> n * fact(n - 1)\nend\nend\nfact(5)\nend\nouter()", "120");
    try expectOutput(
        \\fn outer()
        \\  fn isEven(n)
        \\    case
        \\      n == 0 -> true
        \\      _ -> isOdd(n - 1)
        \\    end
        \\  end
        \\  fn isOdd(n)
        \\    case
        \\      n == 0 -> false
        \\      _ -> isEven(n - 1)
        \\    end
        \\  end
        \\  [isEven(10), isOdd(7)]
        \\end
        \\outer()
    , "[true, true]");
}

test "a hoisted function sees the block's locals once their declarations run" {
    try expectOutput("fn outer()\nx : 1\nfn f() x\nf()\nend\nouter()", "1");
    try expectOutput("fn outer()\nfn f() x\nx : 1\nf()\nend\nouter()", "1");
    try expectOutput("fn outer()\nfn set() x = 5\nx : 1\nset()\nx\nend\nouter()", "5");
    try expectOutput("fs : [nil, nil]\ni : 0\nwhile i < 2\ni = i + 1\nj : i\nfn f() j\nfs[i] = f\nend\n[fs[1](), fs[2]()]", "[1, 2]");
    try expectFailure("fn outer()\nk # 1\nfn f() k = 2\nend", .compile, "at 'k': 'k' is constant and cannot be reassigned");
}

test "a local is hidden from the rest of the block until its declaration" {
    try expectOutput("fn outer()\nx : 1\ndo\na : x\nx : 2\nfn f() x\n[a, f()]\nend\nend\nouter()", "[1, 2]");
    try expectFailure("fn outer()\ng : fn() x\nx : 1\nfn h() 0\ng()\nend\nouter()", .undefined, "undefined variable 'x'");
    try expectFailure("fn outer()\nf : 1\nfn f() 2\nend", .compile, "at 'f': 'f' has already been declared");
    try expectFailure("fn outer(x)\nx : 1\nfn g() 0\nend", .compile, "at 'x': 'x' has already been declared");
}

test "using a local before its declaration panics" {
    try expectFailure("fn outer()\nr : f()\nx : 1\nfn f() x\nend\nouter()", .undefined, "'x' used before its declaration");
    try expectFailure("fn outer()\nf()\nx : 1\nfn f() x = 2\nend\nouter()", .undefined, "'x' used before its declaration");
    try expectFailure("fn outer()\nret f\nx : 1\nfn f() x\nend\nouter()()", .undefined, "'x' used before its declaration");
}

test "a hoisted function sees names a destructuring declaration binds" {
    try expectOutput("fn outer()\nfn f() a + b\n[a, b] : [1, 2]\nf()\nend\nouter()", "3");
    try expectOutput("fn outer()\nfn f() [a, c, r]\n{a, b: [c] ?? [9], *r} : {a: 1, z: 3}\nf()\nend\nouter()", "[1, 9, {z: 3}]");
    try expectOutput("fn outer()\n[a ?? [1, 2], b ?? f(3, 4)] : [nil, 5]\nfn f(x, y) x + y\n[a, b]\nend\nouter()", "[[1, 2], 5]");
    try expectFailure("fn outer()\nr : f()\n[x] : [1]\nfn f() x\nend\nouter()", .undefined, "'x' used before its declaration");
}

test "the disassembler shows a reserved local's marker" {
    const m = noka_machine_new() orelse return error.OutOfMemory;
    defer noka_machine_free(m);
    io.beginCapture();
    defer io.endCapture();
    try testing.expectEqual(Status.finished, evalIn(m, "fn outer()\nfn f() x\nx : 1\nend"));

    io.beginCapture();
    debug.disassembleChunk(m, &m.heap, &m.chunk, "outer");
    try testing.expectEqualStrings(
        \\== begin outer ==
        \\0000 OP_JUMP 0 -> 33
        \\0003 OP_UNDECLARED 0 'f'
        \\0006 OP_UNDECLARED 1 'x'
        \\0009 OP_JUMP 9 -> 15
        \\0012 OP_GET_UPVALUE 0
        \\0014 OP_RETURN
        \\0015 OP_CLOSURE 2 '<fn f>'
        \\0018      | local 2
        \\0020 OP_SET_LOCAL 1
        \\0022 OP_POP
        \\0023 OP_NIL
        \\0024 OP_POP
        \\0025 OP_CONSTANT 3 '1'
        \\0028 OP_SET_LOCAL 2
        \\0030 OP_POP
        \\0031 OP_NIL
        \\0032 OP_RETURN
        \\0033 OP_CONSTANT 4 '<fn outer>'
        \\0036 OP_DEFINE_GLOBAL 0
        \\0039 OP_NIL
        \\0040 OP_RETURN
        \\== end outer ==
        \\
        \\
    , io.captured());
}

test "every pub or export declaration has a doc comment" {
    var src = try std.Io.Dir.cwd().openDir(testing.io, "src", .{ .iterate = true });
    defer src.close(testing.io);

    var missing: usize = 0;
    var files = src.iterate();
    while (try files.next(testing.io)) |file| {
        if (file.kind != .file or !std.mem.endsWith(u8, file.name, ".zig")) continue;
        const text = try src.readFileAlloc(testing.io, file.name, testing.allocator, .unlimited);
        defer testing.allocator.free(text);

        var lines = std.mem.splitScalar(u8, text, '\n');
        var previous: []const u8 = "";
        var number: usize = 1;
        while (lines.next()) |raw| : (number += 1) {
            const line = std.mem.trimStart(u8, raw, " ");
            if (needsDoc(line) and !std.mem.startsWith(u8, previous, "///")) {
                std.debug.print("src/{s}:{d}: missing doc comment\n", .{ file.name, number });
                missing += 1;
            }
            previous = line;
        }
    }
    try testing.expectEqual(0, missing);
}

fn needsDoc(line: []const u8) bool {
    const rest = for ([_][]const u8{ "pub fn ", "pub const ", "pub var ", "export fn " }) |prefix| {
        if (std.mem.startsWith(u8, line, prefix)) break line[prefix.len..];
    } else return false;
    if (std.mem.indexOf(u8, rest, "@import") != null) return false;

    // A re-export, `pub const X = mod.X;`, ends with the name it declares.
    const name = rest[0 .. std.mem.indexOfAny(u8, rest, " :(") orelse rest.len];
    const reexport = std.mem.endsWith(u8, rest, ";") and rest.len > name.len + 1 and std.mem.endsWith(u8, rest[0 .. rest.len - 1], name) and rest[rest.len - 2 - name.len] == '.';
    return !reexport;
}
