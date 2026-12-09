const std = @import("std");
const scanner_mod = @import("scanner.zig");
const Scanner = scanner_mod.Scanner;
const Token = scanner_mod.Token;
const TokenType = scanner_mod.TokenType;
const chunk_mod = @import("chunk.zig");
const Chunk = chunk_mod.Chunk;
const OpCode = chunk_mod.OpCode;
const CaptureKind = chunk_mod.CaptureKind;
const Value = @import("value.zig").Value;
const Heap = @import("heap.zig").Heap;
const functions = @import("functions.zig");
const heap_mod = @import("heap.zig");
const Ref = heap_mod.Ref;
const strings = @import("strings.zig");
const builtins = @import("builtins.zig");
const globals = @import("globals.zig");
const Report = @import("report.zig").Report;

// Ordered lowest to highest, matching LANGUAGE.md's precedence table.
// TODO: Wire each of these up as operators are added.
const Precedence = enum(u8) {
    none,
    assignment,
    pipe,
    @"or",
    @"and",
    fallback,
    bor,
    bxor,
    band,
    equality,
    comparison,
    shift,
    term,
    factor,
    exponent,
    unary,
    optional,
    call,
    primary,
};

const Mutability = globals.Mutability;

const object_keys_max = 127;
/// How many elements of an array literal go on the stack before they're moved into the array.
const array_batch_max = 64;

/// Compiles NokaScript source into bytecode in one pass.
pub const Compiler = struct {
    scanner: Scanner,
    chunk: *Chunk,
    heap: *Heap,
    names: *globals.Names,
    report: *Report,
    current: Token = undefined,
    previous: Token = undefined,
    had_error: bool = false,
    panic_mode: bool = false,
    can_assign: bool = false,
    locals: [256]Local = undefined,
    local_count: u8 = 0,
    scope_depth: u8 = 0,
    stack_height: i16 = 0,
    /// The highest `stack_height` has been in the function being compiled.
    max_height: i16 = 0,
    loop: ?*Loop = null,
    /// The function being compiled, or null at top level.
    compiling: ?Ref = null,
    /// The variables the function being compiled captures.
    captures: Captures = .{},
    /// The state of the function around the one being compiled, or null at the top level.
    enclosing: ?*Body = null,

    /// Jumps out of the optional accesses in the chains being compiled, innermost chain last.
    chain_jumps: [chain_jump_max]usize = undefined,
    chain_jump_count: usize = 0,

    const ParseFn = *const fn (*Compiler) void;
    const ParseRule = struct {
        prefix: ?ParseFn = null,
        infix: ?ParseFn = null,
        precedence: Precedence = .none,
    };

    const Local = struct {
        name: Token,
        slot: u8,
        depth: u8,
        mut: Mutability,
        /// Whether only the functions its block hoists can see it, because its declaration
        /// hasn't been compiled yet.
        hidden: bool = false,
    };

    /// How a closure finds one variable it captures: a local of the function it's made in, or an
    /// upvalue of that function.
    const Capture = struct {
        index: u8,
        kind: CaptureKind,
        mut: Mutability,
    };

    const Captures = struct {
        items: [std.math.maxInt(u8)]Capture = undefined,
        len: u8 = 0,

        /// Returns the upvalue index of `capture`, adding it if it's new.
        fn add(self: *Captures, capture: Capture) error{TooMany}!u8 {
            for (self.items[0..self.len], 0..) |existing, i| {
                if (existing.index == capture.index and existing.kind == capture.kind) return @intCast(i);
            }
            if (self.len == self.items.len) return error.TooMany;

            self.items[self.len] = capture;
            self.len += 1;
            return self.len - 1;
        }

        fn addFrom(self: *Captures, outer: ?*Body, name: Token) error{TooMany}!?Capture {
            const o = outer orelse return null;
            const c = try o.capture(name) orelse return null;
            return .{ .index = try self.add(c), .kind = .upvalue, .mut = c.mut };
        }
    };

    const Loop = struct {
        enclosing: ?*Loop,
        start: usize,
        base: i16,
        stops: [loop_stop_max]usize = undefined,
        stop_count: usize = 0,
    };

    /// The state that belongs to the function being compiled. A nested function swaps it out.
    const Body = struct {
        locals: [256]Local,
        local_count: u8,
        scope_depth: u8,
        stack_height: i16,
        max_height: i16,
        loop: ?*Loop,
        compiling: ?Ref,
        captures: Captures,
        enclosing: ?*Body,

        /// Returns how a function directly inside this one captures `name`, or null if `name`
        /// isn't a local here or in any function around this one.
        fn capture(self: *Body, name: Token) error{TooMany}!?Capture {
            if (findLocal(self.locals[0..self.local_count], name)) |local| {
                return .{ .index = local.slot, .kind = .local, .mut = local.mut };
            }
            return self.captures.addFrom(self.enclosing, name);
        }
    };

    /// A position in the source to come back to.
    const Position = struct {
        scanner: Scanner,
        current: Token,
        previous: Token,
    };

    /// The values a destructuring statement has pushed so far, and how it binds their names.
    const Destructure = struct {
        mut: ?Mutability,
        /// The name of each value pushed, bottom first. Sources have none.
        names: [std.math.maxInt(u8)]?Token = undefined,
        name_count: u8 = 0,
    };

    const loop_stop_max = 16;
    const chain_jump_max = 32;

    const case_branch_max = 32;
    const case_pattern_max = 16;

    /// Compile `source` into `chunk`. Returns false if there were errors.
    pub fn compile(source: []const u8, chunk: *Chunk, heap: *Heap, names: *globals.Names, report: *Report) bool {
        var parser = Compiler{ .scanner = Scanner.init(source), .chunk = chunk, .heap = heap, .names = names, .report = report };
        parser.advance();

        parser.block(.eof);

        parser.consume(.eof, "expected end of expression");
        // TODO: this is a bit of a hack to make output work until the print keyword is added
        parser.emitOp(.@"return");

        if (chunk.overflow) {
            report.write(.compile, "program too large", .{});
            return false;
        }

        return !parser.had_error;
    }

    fn block(self: *Compiler, terminator: TokenType) void {
        self.hoistFunctions();

        var count: usize = 0;
        while (!self.check(terminator) and !self.check(.eof)) {
            if (count > 0) self.emitOp(.pop);
            self.declaration();
            count += 1;
        }
        if (count == 0) self.emitOp(.nil);
    }

    fn declaration(self: *Compiler) void {
        if (self.check(.identifier)) {
            self.advance();

            switch (self.current.type) {
                .colon => return self.binding(.mutable),
                .pound => return self.binding(.constant),
                else => return self.finishExpressionStatement(),
            }
        }

        if (self.isDestructuring()) return self.destructuring();
        if (self.check(.@"fn") and self.nextIs(.identifier)) {
            self.skipStatement();
            return self.emitOp(.nil);
        }

        self.statement();
    }

    /// Declares the value on top of the stack as the local `name`. If the block reserved a slot
    /// for `name`, the value moves there.
    fn declareLocal(self: *Compiler, name: Token, mut: Mutability) void {
        if (self.had_error) return;

        // re-declaring a var in the same scope is an error
        // shadowing vars from an outer scope is ok
        var i = self.local_count;
        while (i > 0 and self.locals[i - 1].depth == self.scope_depth) : (i -= 1) {
            const local = &self.locals[i - 1];
            if (!std.mem.eql(u8, local.name.lexeme, name.lexeme)) continue;

            if (local.hidden) {
                self.emitOpByte(.set_local, local.slot);
                self.emitOp(.pop);
                local.hidden = false;
                return;
            }
            self.errorAtFmt(name, "'{s}' has already been declared", .{name.lexeme});
            return;
        }

        if (self.local_count == std.math.maxInt(u8)) {
            self.errorAt(name, "too many locals in scope");
            return;
        }

        self.locals[self.local_count] = .{
            .name = name,
            .slot = @intCast(self.stack_height - 1),
            .depth = self.scope_depth,
            .mut = mut,
        };
        self.local_count += 1;
    }

    fn resolveLocal(self: *Compiler, name: Token) ?Local {
        return findLocal(self.locals[0..self.local_count], name);
    }

    /// Returns the upvalue that captures `name` from a function around this one, or null.
    fn resolveUpvalue(self: *Compiler, name: Token) ?Capture {
        return self.captures.addFrom(self.enclosing, name) catch self.tooManyCaptures(name);
    }

    fn tooManyCaptures(self: *Compiler, name: Token) ?Capture {
        self.errorAt(name, "too many captured variables in one function");
        return null;
    }

    fn binding(self: *Compiler, mut: Mutability) void {
        const name = self.previous;
        self.advance(); // consume ':' or '#'

        if (self.scope_depth == 0) {
            self.expression();
            self.endStatement();
            self.defineGlobal(name, mut);
        } else {
            self.expression();
            self.endStatement();
            self.declareLocal(name, mut);
        }

        self.emitOp(.nil);
    }

    /// Compiles the named functions the block at `current` declares, before the rest of the block,
    /// so they can be called from anywhere in it.
    /// Inside a function or `do` block, the functions can capture any local the block declares,
    /// even ones declared after them. So every local the block declares gets its slot first,
    /// holding a marker until its declaration runs.
    fn hoistFunctions(self: *Compiler) void {
        const start = self.save();
        defer self.restore(start);

        // The functions get the first slots. Code can see them from the start of the block.
        var found = false;
        while (!self.check(.end) and !self.check(.eof)) {
            if (self.check(.@"fn") and self.nextIs(.identifier)) {
                found = true;
                if (self.scope_depth > 0) self.reserveLocal(self.tokenAfter(), .mutable);
            }
            self.skipStatement();
        }
        if (!found) return;

        // The other locals get the next slots, and stay hidden until their declarations.
        const hidden_start = self.local_count;
        if (self.scope_depth > 0) {
            self.restore(start);
            while (!self.check(.end) and !self.check(.eof)) {
                self.reserveDeclaration();
                self.skipStatement();
            }
        }

        self.restore(start);
        while (!self.check(.end) and !self.check(.eof)) {
            if (self.check(.@"fn") and self.nextIs(.identifier)) self.hoistFunction() else self.skipStatement();
        }
        for (self.locals[hidden_start..self.local_count]) |*local| local.hidden = true;
    }

    /// Reserves a slot for each local the statement at `current` declares, if it's a binding or
    /// a destructuring declaration.
    fn reserveDeclaration(self: *Compiler) void {
        if (self.check(.identifier)) {
            switch (self.tokenAfter().type) {
                .colon => self.reserveLocal(self.current, .mutable),
                .pound => self.reserveLocal(self.current, .constant),
                else => {},
            }
            return;
        }
        if (!self.isDestructuring()) return;

        const pattern_start = self.save();
        defer self.restore(pattern_start);
        self.skipBrackets();
        const mut: Mutability = switch (self.current.type) {
            .colon => .mutable,
            .pound => .constant,
            else => return,
        };
        self.restore(pattern_start);
        self.reservePattern(mut);
    }

    /// Reserves a slot for each name the pattern at `current` binds, in the order `pattern`
    /// binds them.
    fn reservePattern(self: *Compiler, mut: Mutability) void {
        var depth: usize = 0;
        // The bracket depth of the `??` default being skipped, or null.
        var default_depth: ?usize = null;
        while (!self.check(.eof)) {
            const t = self.current.type;
            if (default_depth) |d| {
                if (depth == d and (t == .comma or closesBracket(t))) default_depth = null;
            } else if (t == .question_question) {
                default_depth = depth;
            } else if (t == .identifier) {
                switch (self.tokenAfter().type) {
                    .comma, .bracket_right, .curly_right, .question_question => self.reserveLocal(self.current, mut),
                    else => {},
                }
            }

            if (opensBracket(t)) depth += 1;
            if (closesBracket(t)) depth -|= 1;
            self.advance();
            if (depth == 0) return;
        }
    }

    /// Reserves a slot for the local `name` before its declaration runs.
    fn reserveLocal(self: *Compiler, name: Token, mut: Mutability) void {
        const ref = self.internName(name) orelse return;
        const slot = self.chunk.addConstant(.{ .string = ref }) orelse return;
        self.emitOpWithIndex(.undeclared, slot);
        self.declareLocal(name, mut);
    }

    /// Compiles the function declaration at `current` and stores the function in its variable.
    fn hoistFunction(self: *Compiler) void {
        self.advance(); // consume `fn`
        self.advance(); // consume the function name
        const name = self.previous;

        self.functionBody(name);
        self.endStatement();
        if (self.scope_depth == 0) return self.defineGlobal(name, .mutable);
        self.storeVariable(name);
        self.emitOp(.pop);
    }

    /// Advances past the statement at `current` without compiling it: to the start of the next
    /// statement, or to the `end` or end of input that closes the block.
    fn skipStatement(self: *Compiler) void {
        // How many brackets and `end`-closed blocks the scan is inside.
        var depth: usize = 0;
        while (!self.check(.eof)) {
            const t = self.current.type;
            if (depth == 0 and t == .end) return;
            if (depth == 0 and t == .newline) return self.advance();

            switch (t) {
                .case => {
                    self.advance();
                    if (self.caseHasEnd()) depth += 1;
                    continue;
                },
                .do, .@"for", .@"while" => depth += 1,
                .end => depth -= 1,
                .@"fn" => {
                    self.advance();
                    if (self.check(.identifier)) self.advance();
                    self.skipBrackets();
                    // Only a body on its own lines ends with `end`.
                    if (self.check(.newline)) depth += 1;
                    continue;
                },
                else => {
                    if (opensBracket(t)) depth += 1;
                    if (closesBracket(t)) depth -|= 1;
                },
            }
            self.advance();
        }
    }

    /// Whether the `case` just before `current` has branches on their own lines, closed by `end`,
    /// instead of being a one-line `case cond -> body`.
    fn caseHasEnd(self: *Compiler) bool {
        const start = self.save();
        defer self.restore(start);

        var depth: usize = 0;
        while (!self.check(.eof)) {
            const t = self.current.type;
            if (depth == 0 and t == .newline) return true;
            if (depth == 0 and t == .case_arrow) return false;

            if (opensBracket(t)) depth += 1;
            if (closesBracket(t)) depth -|= 1;
            self.advance();
        }
        return false;
    }

    /// Compiles the parameters and body at `current`, then pushes the function.
    fn functionBody(self: *Compiler, name: ?Token) void {
        const name_ref = if (name) |n| self.internName(n) orelse return else heap_mod.none;
        const ref = functions.alloc(self.heap, name_ref) orelse return self.errorAtPrevious("out of memory for functions");
        const func = functions.get(self.heap, ref);

        // The body is only run by calls, so the code around it jumps over it.
        const skip = self.emitJump(.jump);
        func.code = @intCast(self.chunk.code_count);

        var outer = self.saveBody();
        self.enclosing = &outer;
        self.captures = .{};
        self.local_count = 0;
        // A body's names are locals.
        self.scope_depth = 1;
        self.loop = null;
        self.compiling = ref;

        // A call puts the function in slot 0 and its arguments above it.
        self.stack_height = 1;
        _ = self.declareSynthetic();
        self.parameters(func);
        self.max_height = self.stack_height;

        if (self.match(.newline)) {
            self.block(.end);
            self.consume(.end, "expected 'end' to close function");
        } else {
            self.expression();
        }
        self.emitOp(.@"return");
        func.slot_count = @intCast(self.max_height);
        func.upvalue_count = self.captures.len;
        const captures = self.captures;

        self.restoreBody(outer);
        self.patchJump(skip);
        if (captures.len == 0) return self.emitConstant(.{ .function = ref });

        // A function that captures variables is wrapped in a new closure each time it's evaluated.
        const slot = self.chunk.addConstant(.{ .function = ref }) orelse return;
        self.emitOpWithIndex(.closure, slot);
        for (captures.items[0..captures.len]) |c| {
            self.emitByte(@intFromEnum(c.kind));
            self.emitByte(c.index);
        }
    }

    /// Declares the parameter list at `current` as locals, and stores its shape in `func`.
    fn parameters(self: *Compiler, func: *functions.Function) void {
        const total = self.countParameters();
        self.consume(.paren_left, "expected '(' before parameters");
        while (!self.check(.paren_right) and !self.check(.eof)) {
            if (func.arity == std.math.maxInt(u8)) return self.errorAtCurrent("too many parameters");

            const rest = self.match(.star);
            func.rest = rest;

            self.consume(.identifier, "expected parameter name");
            self.stack_height += 1;
            self.declareLocal(self.previous, .mutable);
            const slot: u8 = @intCast(self.stack_height - 1);
            func.arity += 1;

            // `?` only documents that the parameter is optional (since all documents are technically optional).
            if (!self.match(.question) and self.match(.colon)) {
                if (rest) self.errorAtPrevious("a rest parameter can't have a default");
                self.parameterDefault(slot, total);
            }

            if (!self.match(.comma)) break;
            if (rest and !self.check(.paren_right)) return self.errorAtCurrent("a rest parameter must be last");
        }
        self.consume(.paren_right, "expected ')' after parameters");
    }

    fn countParameters(self: *Compiler) u8 {
        const start = self.save();
        defer self.restore(start);

        var count: usize = 0;
        var depth: usize = 0;
        // Whether the token at `current` starts a parameter, if it's not the closing ')'.
        var starts = false;
        while (!self.check(.eof)) {
            const t = self.current.type;
            if (starts and t != .paren_right) count += 1;
            starts = (depth == 0 and t == .paren_left) or (depth == 1 and t == .comma);

            if (opensBracket(t)) depth += 1;
            if (closesBracket(t)) depth -= 1;
            self.advance();
            if (depth == 0) break;
        }
        return @intCast(@min(count, std.math.maxInt(u8)));
    }

    /// Emits code that replaces a nil parameter in `slot` with the default at `current`.
    /// This code runs once a call has put all `total` parameters on the stack, so it's compiled
    /// as if they're all there.
    fn parameterDefault(self: *Compiler, slot: u8, total: u8) void {
        const declared = self.stack_height;
        self.stack_height = 1 + @as(i16, total);

        self.emitOpByte(.get_local, slot);
        const end = self.emitJump(.jump_if_not_nil);
        self.emitOp(.pop);
        self.expression();
        self.emitOpByte(.set_local, slot);
        self.patchJump(end);
        self.emitOp(.pop);

        self.stack_height = declared;
    }

    fn saveBody(self: *Compiler) Body {
        return .{
            .locals = self.locals,
            .local_count = self.local_count,
            .scope_depth = self.scope_depth,
            .stack_height = self.stack_height,
            .max_height = self.max_height,
            .loop = self.loop,
            .compiling = self.compiling,
            .captures = self.captures,
            .enclosing = self.enclosing,
        };
    }

    fn restoreBody(self: *Compiler, body: Body) void {
        self.locals = body.locals;
        self.local_count = body.local_count;
        self.scope_depth = body.scope_depth;
        self.stack_height = body.stack_height;
        self.max_height = body.max_height;
        self.loop = body.loop;
        self.compiling = body.compiling;
        self.captures = body.captures;
        self.enclosing = body.enclosing;
    }

    /// Pops the value on top of the stack into a new global.
    fn defineGlobal(self: *Compiler, name: Token, mut: Mutability) void {
        if (builtins.find(name.lexeme) != null) return self.errorAtFmt(name, "'{s}' is a built-in", .{name.lexeme});

        const global = self.globalSlot(name) orelse return;
        self.emitOpWithIndex(switch (mut) {
            .mutable => .define_global,
            .constant => .define_const,
        }, global);
    }

    /// Whether `current` starts a destructuring pattern: a `[` or `{` whose matching bracket is
    /// followed by `:`, `#`, or `=`.
    fn isDestructuring(self: *Compiler) bool {
        if (!self.check(.bracket_left) and !self.check(.curly_left)) return false;

        const start = self.save();
        defer self.restore(start);
        self.skipBrackets();
        return self.check(.colon) or self.check(.pound) or self.check(.equal);
    }

    fn destructuring(self: *Compiler) void {
        // The source is written after the pattern, but has to run first.
        // Skip the pattern, compile the source, then come back for the pattern.
        const pattern_start = self.save();
        self.skipBrackets();

        var d = Destructure{ .mut = switch (self.current.type) {
            .colon => .mutable,
            .pound => .constant,
            else => null,
        } };
        self.advance();
        self.expression();
        const statement_end = self.save();

        self.restore(pattern_start);
        self.pattern(&d);
        self.restore(statement_end);
        self.endStatement();

        self.finishDestructure(&d);
        self.emitOp(.nil);
    }

    /// Takes apart the value on top of the stack with the pattern at `current`.
    fn pattern(self: *Compiler, d: *Destructure) void {
        // After an error the stack height can't be trusted (and the code never runs anyway).
        if (self.had_error) return;

        if (self.match(.bracket_left)) return self.arrayPattern(d);
        if (self.match(.curly_left)) return self.objectPattern(d);
        self.errorAtCurrent("expected '[' or '{' to start a pattern");
    }

    fn arrayPattern(self: *Compiler, d: *Destructure) void {
        const source: u8 = @intCast(self.stack_height - 1);
        // The minimum length is patched in once every element is known.
        self.emitOpByte(.check_array, 0);
        const min_at = self.chunk.code_count - 1;
        self.bindValue(d, null);

        var min: u8 = 0;
        var count: u8 = 0;
        while (!self.check(.bracket_right) and !self.check(.eof)) {
            if (self.match(.star)) {
                self.consume(.identifier, "expected name after '*'");
                const name = self.previous;
                self.emitOpByte(.get_local, source);
                self.emitOpByte(.array_rest, count);
                self.bindValue(d, name);

                _ = self.match(.comma);
                if (!self.check(.bracket_right)) return self.errorAtCurrent("a rest element must be last");
                break;
            }

            if (count == std.math.maxInt(u8)) return self.errorAtCurrent("too many elements in one pattern");
            count += 1;

            if (self.match(.underscore)) {
                min = count;
            } else {
                self.emitOpByte(.get_local, source);
                self.emitConstant(.{ .number = @floatFromInt(count) });
                self.emitOp(.get_index);

                if (!self.patternTarget(d, null)) min = count;
            }

            if (!self.match(.comma)) break;
        }
        self.consume(.bracket_right, "expected ']' after pattern");

        self.chunk.code[min_at] = min;
    }

    fn objectPattern(self: *Compiler, d: *Destructure) void {
        const source: u8 = @intCast(self.stack_height - 1);
        self.emitOp(.check_object);
        self.bindValue(d, null);

        var keys: [object_keys_max]Ref = undefined;
        var count: usize = 0;
        var rest: ?Token = null;
        while (!self.check(.curly_right) and !self.check(.eof)) {
            if (self.match(.star)) {
                self.consume(.identifier, "expected name after '*'");
                rest = self.previous;

                _ = self.match(.comma);
                if (!self.check(.curly_right)) return self.errorAtCurrent("a rest element must be last");
                break;
            }

            if (count == object_keys_max) return self.errorAtCurrent("too many keys in one pattern");
            if (!isName(self.current)) return self.errorAtCurrent("expected key");
            self.advance();

            const name = self.previous;
            const key = self.internName(name) orelse return;
            if (std.mem.indexOfScalar(Ref, keys[0..count], key) != null) {
                return self.errorAtPreviousFmt("duplicate key '{s}'", .{name.lexeme});
            }
            keys[count] = key;
            count += 1;

            const slot = self.chunk.addConstant(.{ .string = key }) orelse return;
            self.emitOpByte(.get_local, source);
            self.emitOpWithIndex(.get_field, slot);

            if (self.match(.colon)) {
                _ = self.patternTarget(d, slot);
            } else if (name.type == .identifier) {
                // Shorthand: `{name}` = `{name: name}`.
                _ = self.patternDefault(slot);
                self.bindValue(d, name);
            } else {
                return self.errorAtCurrentFmt("expected ':' after keyword key '{s}'", .{name.lexeme});
            }

            if (!self.match(.comma)) break;
        }
        self.consume(.curly_right, "expected '}' after pattern");

        // The rest is bound last, since it must have every key the pattern names.
        if (rest) |name| {
            self.emitOpByte(.get_local, source);
            for (keys[0..count]) |key| self.emitConstant(.{ .string = key });
            self.emitOpByte(.object_rest, @intCast(count));
            self.bindValue(d, name);
        }
    }

    /// Binds the value on top of the stack to the name or nested pattern at `current`.
    /// Returns whether it has a default. `key` is the constant slot of the object key the value
    /// came from, if any.
    fn patternTarget(self: *Compiler, d: *Destructure, key: ?u16) bool {
        if (self.match(.identifier)) {
            const name = self.previous;
            const defaulted = self.patternDefault(key);
            self.bindValue(d, name);
            return defaulted;
        }

        if (!self.check(.bracket_left) and !self.check(.curly_left)) {
            self.errorAtCurrent("expected name or pattern");
            return false;
        }

        // A nested pattern's default is written after it but has to run first.
        const nested = self.save();
        self.skipBrackets();
        const defaulted = self.patternDefault(key);
        const end = self.save();

        self.restore(nested);
        self.pattern(d);
        self.restore(end);
        return defaulted;
    }

    /// Replaces a nil value on top of the stack with the `??` default at `current`, if there is one.
    /// Without one, a nil value from the object key `key` panics.
    /// Returns whether there was a default.
    fn patternDefault(self: *Compiler, key: ?u16) bool {
        if (!self.match(.question_question)) {
            if (key) |slot| self.emitOpWithIndex(.check_key, slot);
            return false;
        }

        // Unlike the `??` operator, a default is a whole expression.
        const end = self.emitJump(.jump_if_not_nil);
        self.emitOp(.pop);
        self.expression();
        self.patchJump(end);
        return true;
    }

    /// Records the value on top of the stack as one the pattern binds to `name`, or as a source
    /// when `name` is null. Names are bound right away, so later defaults in the pattern can use
    /// earlier names.
    fn bindValue(self: *Compiler, d: *Destructure, name: ?Token) void {
        if (d.name_count == d.names.len) return self.errorAtPrevious("too many values in one pattern");
        d.names[d.name_count] = name;
        d.name_count += 1;

        // A local is declared as soon as its value is pushed, and its value stays there.
        if (d.mut != null and self.scope_depth > 0) {
            if (name) |n| self.declareLocal(n, d.mut.?) else _ = self.declareSynthetic();
            return;
        }

        // Anything else is bound immediately, and finishDestructure pops the value.
        // `define_global` pops, so it gets a copy. `set_local` and `set_global` peek.
        const n = name orelse return;
        if (d.mut) |mut| {
            self.emitOpByte(.get_local, @intCast(self.stack_height - 1));
            return self.defineGlobal(n, mut);
        }

        for (d.names[0 .. d.name_count - 1]) |earlier| {
            const e = earlier orelse continue;
            if (std.mem.eql(u8, e.lexeme, n.lexeme)) {
                return self.errorAtFmt(n, "'{s}' is assigned twice in one pattern", .{n.lexeme});
            }
        }
        self.storeVariable(n);
    }

    /// Pops the values the pattern pushed, unless they're locals that stay on the stack.
    fn finishDestructure(self: *Compiler, d: *const Destructure) void {
        if (d.mut != null and self.scope_depth > 0) return;
        for (0..d.name_count) |_| self.emitOp(.pop);
    }

    fn statement(self: *Compiler) void {
        // TODO: fn, print, for, if, while, block
        self.branchBody();
        self.endStatement();
    }

    fn branchBody(self: *Compiler) void {
        if (self.match(.ret)) return self.retStatement();
        if (self.match(.stop)) return self.stopStatement();
        if (self.match(.next)) return self.nextStatement();
        self.expression();
    }

    fn stopStatement(self: *Compiler) void {
        const loop = self.loop orelse return self.errorAtPrevious("'stop' outside of a loop");
        if (self.had_error) return;
        const entry = self.stack_height;

        if (self.check(.newline) or self.check(.eof)) self.emitOp(.nil) else self.expression();

        self.emitOpByte(.collapse, @intCast(self.stack_height - loop.base));

        if (loop.stop_count == loop.stops.len) return self.errorAtPrevious("too many 'stop's in one loop");
        loop.stops[loop.stop_count] = self.emitJump(.jump);
        loop.stop_count += 1;

        self.stack_height = entry + 1;
    }

    fn retStatement(self: *Compiler) void {
        if (self.compiling == null) return self.errorAtPrevious("'ret' outside of a function");
        const entry = self.stack_height;

        if (self.check(.newline) or self.check(.eof) or self.check(.end)) self.emitOp(.nil) else self.expression();
        self.emitOp(.@"return");

        self.stack_height = entry + 1;
    }

    fn nextStatement(self: *Compiler) void {
        const loop = self.loop orelse return self.errorAtPrevious("'next' outside of a loop");
        if (self.had_error) return;
        const entry = self.stack_height;

        const n = self.stack_height - loop.base;
        if (n > 0) self.emitOpByte(.drop, @intCast(n));
        self.emitLoop(loop.start);

        self.stack_height = entry + 1;
    }

    fn endStatement(self: *Compiler) void {
        if (self.match(.newline)) return;
        if (self.check(.eof)) return;

        self.errorAtCurrent("expected end of statement");
    }

    fn localsAboveDepth(self: *Compiler, depth: u8) u8 {
        var n: u8 = 0;
        var i = self.local_count;
        while (i > 0 and self.locals[i - 1].depth >= depth) : (i -= 1) n += 1;

        return n;
    }

    fn beginScope(self: *Compiler) void {
        self.scope_depth += 1;
    }

    fn endScope(self: *Compiler) void {
        const n = self.localsAboveDepth(self.scope_depth);
        self.scope_depth -= 1;
        self.local_count -= n;
        if (n > 0) self.emitOpByte(.collapse, n);
    }

    fn expressionStatement(self: *Compiler) void {
        self.expression();
        self.endStatement();
    }

    fn finishExpressionStatement(self: *Compiler) void {
        self.parseFromPrevious(.assignment);
        self.endStatement();
    }

    fn globalSlot(self: *Compiler, name: Token) ?u16 {
        const interned = strings.intern(self.heap, name.lexeme) orelse {
            self.errorAt(name, "out of string memory");
            return null;
        };

        return self.names.slot(interned) orelse {
            self.errorAt(name, "too many globals");
            return null;
        };
    }

    fn expression(self: *Compiler) void {
        self.parsePrecedence(.assignment);
    }

    fn parsePrecedence(self: *Compiler, prec: Precedence) void {
        self.advance();
        self.parseFromPrevious(prec);
    }

    fn parseFromPrevious(self: *Compiler, prec: Precedence) void {
        const can_assign = @backingInt(prec) <= @backingInt(Precedence.assignment);
        const chain_start = self.chain_jump_count;

        const prefix_rule = getRule(self.previous.type).prefix orelse {
            self.errorAtPrevious("expected expression");
            return;
        };
        self.can_assign = can_assign;
        prefix_rule(self);

        while (@backingInt(prec) <= @backingInt(getRule(self.current.type).precedence)) {
            // An operator that isn't an access ends the chain.
            if (getRule(self.current.type).precedence != .call) self.endChain(chain_start);

            self.advance();
            const infix_rule = getRule(self.previous.type).infix.?;
            // Can't assign to a chain with an optional access in it.
            self.can_assign = can_assign and self.chain_jump_count == chain_start;
            infix_rule(self);
        }
        self.endChain(chain_start);
    }

    /// Points the jumps out of the chain that started at `start` here.
    fn endChain(self: *Compiler, start: usize) void {
        for (self.chain_jumps[start..self.chain_jump_count]) |jump| self.patchJump(jump);
        self.chain_jump_count = start;
    }

    // ---- parse rules ---------------------------------------------------------------------------

    /// Placeholder for syntax the scanner can produce but can't be compiled (yet).
    fn unsupported(self: *Compiler) void {
        self.errorAtPrevious("not supported (yet)");
    }

    fn @"and"(self: *Compiler) void {
        const endJump = self.emitJump(.jump_if_false);

        self.emitOp(.pop);
        self.parsePrecedence(.@"and");
        self.patchJump(endJump);
    }

    fn array(self: *Compiler) void {
        // The array is made at the first spread or full batch, and later elements are appended to it.
        var made = false;
        var count: u8 = 0;
        while (!self.check(.bracket_right) and !self.check(.eof)) {
            const spread = self.match(.star);
            if (spread or count == array_batch_max) {
                self.emitElements(made, count);
                made = true;
                count = 0;
            }

            self.expression();
            if (spread) self.emitOp(.array_spread) else count += 1;
            if (!self.match(.comma)) break;
        }
        self.consume(.bracket_right, "expected ']' after array elements");

        self.emitElements(made, count);
    }

    /// Emits the `count` elements on the stack as a new array, or appends them to the array below if it's `made`.
    fn emitElements(self: *Compiler, made: bool, count: u8) void {
        if (!made) {
            self.emitOpByte(.array, count);
        } else if (count > 0) {
            self.emitOpByte(.array_append, count);
        }
    }

    fn assign(self: *Compiler) void {
        self.errorAtPrevious("invalid assignment target");
    }

    fn binary(self: *Compiler) void {
        const op = self.previous.type;
        const rule = getRule(op);
        const next: Precedence = if (op == .star_star)
            rule.precedence
        else
            @fromBackingInt(@intCast(@backingInt(rule.precedence) + 1));

        self.parsePrecedence(next);

        switch (op) {
            .band => self.emitOp(.band),
            .bang_equal => self.emitOps(.equal, .not),
            .bor => self.emitOp(.bor),
            .bxor => self.emitOp(.bxor),
            .equal_equal => self.emitOp(.equal),
            .greater => self.emitOp(.greater),
            .greater_equal => self.emitOps(.less, .not),
            .greater_greater => self.emitOp(.shift_right),
            .in => self.emitOp(.in),
            .less => self.emitOp(.less),
            .less_equal => self.emitOps(.greater, .not),
            .less_less => self.emitOp(.shift_left),
            .minus => self.emitOp(.subtract),
            .modulo => self.emitOp(.modulo),
            .plus => self.emitOp(.add),
            .slash => self.emitOp(.divide),
            .star => self.emitOp(.multiply),
            .star_star => self.emitOp(.exponent),
            else => unreachable,
        }
    }

    fn blockExpr(self: *Compiler) void {
        if (self.match(.end)) {
            self.emitOp(.nil);
            return;
        }

        self.consume(.newline, "expected newline after 'do'");
        self.beginScope();
        self.block(.end);
        self.consume(.end, "expected 'end' to close 'do'");
        self.endScope();
    }

    fn call(self: *Compiler) void {
        self.emitOpByte(.call, self.arguments());
    }

    fn arguments(self: *Compiler) u8 {
        var count: u8 = 0;
        while (!self.check(.paren_right) and !self.check(.eof)) {
            if (count == std.math.maxInt(u8)) {
                self.errorAtCurrent("too many arguments");
                return count;
            }
            self.expression();
            count += 1;

            if (!self.match(.comma)) break;
        }
        self.consume(.paren_right, "expected ')' after arguments");
        return count;
    }

    fn caseBody(self: *Compiler, subject: ?u8) void {
        var ends: [case_branch_max]usize = undefined;
        var end_count: usize = 0;
        var catch_all = false;
        const base = self.stack_height;

        while (!self.check(.end) and !self.check(.eof)) {
            self.expectHeight(base);

            // `_` catch-all
            if (self.match(.underscore)) {
                self.consume(.case_arrow, "expected '->' after '_'");
                self.branchBody();
                self.endBranch();
                catch_all = true;
                if (!self.check(.end) and !self.check(.eof)) self.errorAtCurrent("'_' must be the last branch");
                break;
            }

            // patterns
            var matches: [case_pattern_max]usize = undefined;
            var match_count: usize = 0;
            var fail: usize = undefined;

            while (true) {
                self.casePattern(subject);
                if (!self.check(.comma)) {
                    fail = self.emitJump(.jump_if_false);
                    break;
                }

                if (match_count == matches.len) {
                    self.errorAtCurrent("too many patterns in one branch");
                    return;
                }

                matches[match_count] = self.emitJump(.jump_if_true);
                match_count += 1;
                self.advance();
                self.emitOp(.pop);
            }

            // match
            for (matches[0..match_count]) |j| self.patchJump(j);
            self.emitOp(.pop);

            // optional guard
            var guard_fail: ?usize = null;
            if (self.match(.@"if")) {
                self.parsePrecedence(.pipe);
                guard_fail = self.emitJump(.jump_if_false);
                self.emitOp(.pop);
            }

            // body
            self.consume(.case_arrow, "expected '->' after case pattern");
            self.branchBody();

            if (end_count == ends.len) {
                self.errorAtCurrent("too many case branches");
                return;
            }
            ends[end_count] = self.emitJump(.jump);
            end_count += 1;

            // next
            self.patchJump(fail);
            if (guard_fail) |j| self.patchJump(j);
            self.emitOp(.pop);

            self.endBranch();
        }

        self.consume(.end, "expected 'end' to close 'case'");

        if (!catch_all) self.emitOp(.nil);
        self.expectHeight(base + 1);

        // end
        for (ends[0..end_count]) |j| self.patchJump(j);
    }

    fn caseExpr(self: *Compiler) void {
        if (self.match(.newline)) return self.caseBody(null);

        self.parsePrecedence(.pipe);
        if (self.check(.case_arrow)) return self.caseSingle();

        self.consume(.newline, "expected '->' or a newline after 'case'");
        self.beginScope();
        const subject = self.declareSynthetic();
        self.caseBody(subject);
        self.endScope();
    }

    fn casePattern(self: *Compiler, subject: ?u8) void {
        const op = self.current.type;
        const comparison = switch (op) {
            .greater, .greater_equal, .less, .less_equal, .equal_equal, .bang_equal => true,
            else => false,
        };

        const slot = subject orelse {
            if (comparison) return self.errorAtCurrent("no left-hand side to compare against");
            return self.parsePrecedence(.pipe);
        };

        if (comparison) self.advance();
        self.emitOpByte(.get_local, slot);
        self.parsePrecedence(.pipe);

        switch (if (comparison) op else .equal_equal) {
            .equal_equal => self.emitOp(.equal),
            .bang_equal => self.emitOps(.equal, .not),
            .greater => self.emitOp(.greater),
            .greater_equal => self.emitOps(.less, .not),
            .less => self.emitOp(.less),
            .less_equal => self.emitOps(.greater, .not),
            else => unreachable,
        }
    }

    // `case <cond> -> <body>`
    // The condition is already on the stack.
    fn caseSingle(self: *Compiler) void {
        const base = self.stack_height;

        self.consume(.case_arrow, "expected '->' after case condition");

        const miss = self.emitJump(.jump_if_false);
        self.emitOp(.pop);
        self.branchBody();
        const end = self.emitJump(.jump);

        self.patchJump(miss);
        self.emitOp(.pop);
        self.emitOp(.nil);

        self.patchJump(end);
        self.expectHeight(base);
    }

    /// Reserve whatever is on top of the stack as an unnamed local. Returns its slot.
    fn declareSynthetic(self: *Compiler) u8 {
        if (self.had_error) return 0;

        if (self.local_count == std.math.maxInt(u8)) {
            self.errorAtPrevious("too many locals in scope");
            return 0;
        }

        const slot: u8 = @intCast(self.stack_height - 1);
        self.locals[self.local_count] = .{
            .name = .{ .type = .underscore, .lexeme = "", .line = 0 },
            .slot = slot,
            .depth = self.scope_depth,
            .mut = .constant,
        };
        self.local_count += 1;

        return slot;
    }

    fn decrement(self: *Compiler) void {
        self.unsupported();
    }

    fn dot(self: *Compiler) void {
        const slot = self.fieldName() orelse return;
        if (self.can_assign and self.match(.equal)) {
            self.expression();
            self.emitOpWithIndex(.set_field, slot);
            return;
        }

        self.emitOpWithIndex(.get_field, slot);
    }

    /// Parses the field name after `.` or `?.` and returns its constant slot, or null after an error.
    fn fieldName(self: *Compiler) ?u16 {
        if (!isName(self.current)) {
            self.errorAtCurrentFmt("expected field name after '{s}'", .{self.previous.lexeme});
            return null;
        }
        self.advance();

        const key = self.internName(self.previous) orelse return null;
        return self.chunk.addConstant(.{ .string = key });
    }

    fn endBranch(self: *Compiler) void {
        if (self.check(.eof)) return;
        self.consume(.newline, "expected end of case branch");
    }

    fn fallback(self: *Compiler) void {
        const endJump = self.emitJump(.jump_if_not_nil);

        self.emitOp(.pop);
        self.parsePrecedence(.bor);
        self.patchJump(endJump);
    }

    fn forExpr(self: *Compiler) void {
        self.unsupported();
    }

    fn function(self: *Compiler) void {
        self.functionBody(null);
    }
    fn grouping(self: *Compiler) void {
        self.expression();
        self.consume(.paren_right, "expected ')' after expression");
    }

    fn increment(self: *Compiler) void {
        self.unsupported();
    }

    fn index(self: *Compiler) void {
        const can_assign = self.can_assign;
        self.expression();
        self.consume(.bracket_right, "expected ']' after index");

        if (can_assign and self.match(.equal)) {
            self.expression();
            self.emitOp(.set_index);
            return;
        }

        self.emitOp(.get_index);
    }

    fn literal(self: *Compiler) void {
        switch (self.previous.type) {
            .false => self.emitOp(OpCode.false),
            .nil => self.emitOp(OpCode.nil),
            .true => self.emitOp(OpCode.true),
            else => unreachable,
        }
    }

    fn notIn(self: *Compiler) void {
        self.consume(.in, "expected 'in' after 'not'.");
        self.parsePrecedence(.shift);
        self.emitOps(.in, .not);
    }

    fn number(self: *Compiler) void {
        const v: Value = Value{ .number = std.fmt.parseFloat(f64, self.previous.lexeme) catch {
            self.errorAtPreviousFmt("expected number, got '{s}'", .{self.previous.lexeme});
            return;
        } };

        self.emitConstant(v);
    }

    fn object(self: *Compiler) void {
        var keys: [object_keys_max]Ref = undefined;
        var count: usize = 0;
        var spread = false;
        while (!self.check(.curly_right) and !self.check(.eof)) {
            if (self.match(.star)) {
                if (count > 0 or spread) return self.errorAtPrevious("spread must come first in an object literal");
                spread = true;
                self.expression();
                if (!self.match(.comma)) break;
                continue;
            }

            if (count == object_keys_max) return self.errorAtCurrent("too many keys in one object literal");

            const key = self.objectKey() orelse return;
            if (std.mem.indexOfScalar(Ref, keys[0..count], key) != null) {
                return self.errorAtPreviousFmt("duplicate key '{s}'", .{strings.bytes(self.heap, key)});
            }
            keys[count] = key;
            count += 1;

            if (self.match(.colon)) {
                self.expression();
            } else if (self.previous.type == .identifier) {
                // Shorthand: `{name}` = `{name: name}`.
                self.can_assign = false;
                self.variable();
            } else {
                return self.errorAtCurrent("expected ':' after key");
            }

            if (!self.match(.comma)) break;
        }
        self.consume(.curly_right, "expected '}' after object fields");

        self.emitOpByte(if (spread) .object_spread else .object, @intCast(count));
    }

    fn objectKey(self: *Compiler) ?Ref {
        var key: ?Ref = null;
        if (self.match(.string)) {
            key = self.internString();
        } else if (isName(self.current)) {
            self.advance();
            key = self.internName(self.previous);
        } else {
            self.errorAtCurrent("expected key");
        }

        if (key) |k| self.emitConstant(.{ .string = k });
        return key;
    }

    fn optional(self: *Compiler) void {
        self.emitOp(.nil);
        self.emitOps(.equal, .not);
    }

    fn optionalCall(self: *Compiler) void {
        self.skipChainIfNil();
        self.call();
    }

    fn optionalDot(self: *Compiler) void {
        self.skipChainIfNil();
        const slot = self.fieldName() orelse return;
        self.emitOpWithIndex(.get_field, slot);
    }

    fn optionalIndex(self: *Compiler) void {
        self.skipChainIfNil();
        self.expression();
        self.consume(.bracket_right, "expected ']' after index");
        self.emitOp(.get_index);
    }

    /// Emits a jump out of a chain, taken when the value being accessed is nil.
    fn skipChainIfNil(self: *Compiler) void {
        if (self.chain_jump_count == chain_jump_max) return self.errorAtPrevious("too many optional accesses in one chain");

        self.chain_jumps[self.chain_jump_count] = self.emitJump(.jump_if_nil);
        self.chain_jump_count += 1;
    }

    fn @"or"(self: *Compiler) void {
        const elseJump = self.emitJump(.jump_if_false);
        const endJump = self.emitJump(.jump);

        self.patchJump(elseJump);
        self.emitOp(.pop);

        self.parsePrecedence(.@"or");
        self.patchJump(endJump);
    }

    fn pipe(self: *Compiler) void {
        self.unsupported();
    }

    fn string(self: *Compiler) void {
        const s = self.internString() orelse return;
        self.emitConstant(.{ .string = s });
    }

    /// Returns the interned text of the string literal just consumed, or null on error.
    fn internString(self: *Compiler) ?Ref {
        const body = self.previous.lexeme[1 .. self.previous.lexeme.len - 1];

        // First pass: check the escapes and count the bytes they represent.
        var len: u32 = 0;
        var i: usize = 0;
        while (i < body.len) : (i += 1) {
            if (body[i] == '\\') {
                i += 1;
                if (escape(body[i]) == null) {
                    self.errorAtPreviousFmt("unknown escape '\\{c}'", .{body[i]});
                    return null;
                }
            }
            len += 1;
        }

        const ref = strings.allocPermanent(self.heap, len) orelse {
            self.errorAtPrevious("out of string memory");
            return null;
        };

        // Second pass: write the bytes.
        const out = strings.buffer(self.heap, ref);
        var at: usize = 0;
        i = 0;
        while (i < body.len) : (i += 1) {
            if (body[i] == '\\') {
                i += 1;
                out[at] = escape(body[i]).?;
            } else {
                out[at] = body[i];
            }
            at += 1;
        }
        strings.seal(self.heap, ref);

        return strings.adopt(self.heap, ref) orelse {
            self.errorAtPrevious("out of string memory");
            return null;
        };
    }

    /// Returns the interned text of `name`, or null on error.
    fn internName(self: *Compiler, name: Token) ?Ref {
        return strings.intern(self.heap, name.lexeme) orelse {
            self.errorAt(name, "out of string memory");
            return null;
        };
    }

    /// Returns the byte that `\c` stands for, or null for an unknown escape.
    fn escape(c: u8) ?u8 {
        return switch (c) {
            'n' => '\n',
            't' => '\t',
            '\\' => '\\',
            '"' => '"',
            '\'' => '\'',
            // TODO: '{' and '}'
            else => null,
        };
    }

    fn this(self: *Compiler) void {
        self.unsupported();
    }

    fn unary(self: *Compiler) void {
        const op = self.previous.type;

        self.parsePrecedence(.unary);

        switch (op) {
            .bang => self.errorAtCurrent("'!' is not an operator, use 'not' for logical negation"),
            .bnot => self.emitOp(.bnot),
            .minus => self.emitOp(.negate),
            .not => self.emitOp(.not),
            else => unreachable,
        }
    }

    fn variable(self: *Compiler) void {
        const name = self.previous;

        if (self.can_assign and self.match(.equal)) {
            self.expression();
            return self.storeVariable(name);
        }

        if (self.resolveLocal(name)) |local| return self.emitOpByte(.get_local, local.slot);
        if (self.resolveUpvalue(name)) |upvalue| return self.emitOpByte(.get_upvalue, upvalue.index);
        if (builtins.find(name.lexeme)) |builtin| return self.emitOpByte(.get_builtin, builtin);

        const global = self.globalSlot(name) orelse return;
        self.emitOpWithIndex(.get_global, global);
    }

    /// Stores the value on top of the stack in the variable `name`.
    fn storeVariable(self: *Compiler, name: Token) void {
        if (self.resolveLocal(name)) |local| return self.emitStore(name, local.mut, .set_local, local.slot);
        if (self.resolveUpvalue(name)) |upvalue| return self.emitStore(name, upvalue.mut, .set_upvalue, upvalue.index);

        if (builtins.find(name.lexeme) != null) {
            return self.errorAtFmt(name, "cannot assign to built-in '{s}'", .{name.lexeme});
        }

        const global = self.globalSlot(name) orelse return;
        self.emitOpWithIndex(.set_global, global);
    }

    /// Emits `op` with `operand` to store into the variable `name`, unless it's constant.
    fn emitStore(self: *Compiler, name: Token, mut: Mutability, op: OpCode, operand: u8) void {
        if (mut == .constant) return self.errorAtFmt(name, "'{s}' is constant and cannot be reassigned", .{name.lexeme});
        self.emitOpByte(op, operand);
    }

    fn whileExpr(self: *Compiler) void {
        self.emitOp(.nil);

        const loop_start = self.chunk.code_count;
        var loop = Loop{ .enclosing = self.loop, .start = loop_start, .base = self.stack_height };
        self.loop = &loop;
        defer self.loop = loop.enclosing;

        self.expression();
        const cond_height = self.stack_height;
        const exit = self.emitJump(.jump_if_false);
        self.emitOp(.pop);

        self.consume(.newline, "expected newline after 'while' condition");
        self.beginScope();
        self.block(.end);
        self.consume(.end, "expected 'end' to close 'while'");
        self.endScope();
        self.emitOpByte(.collapse, 1);
        self.emitLoop(loop_start);

        self.stack_height = cond_height;
        self.patchJump(exit);
        self.emitOp(.pop);

        for (loop.stops[0..loop.stop_count]) |j| self.patchJump(j);
        self.expectHeight(loop.base);
    }

    fn getRule(t: TokenType) ParseRule {
        return switch (t) {
            .@"and" => .{ .prefix = null, .infix = &@"and", .precedence = .@"and" },
            .band => .{ .prefix = null, .infix = &binary, .precedence = .band },
            .bang => .{ .prefix = &unary, .infix = null, .precedence = .none },
            .bang_equal => .{ .prefix = null, .infix = &binary, .precedence = .equality },
            .bnot => .{ .prefix = &unary, .infix = null, .precedence = .none },
            .bor => .{ .prefix = null, .infix = &binary, .precedence = .bor },
            .bracket_left => .{ .prefix = &array, .infix = &index, .precedence = .call },
            .bxor => .{ .prefix = null, .infix = &binary, .precedence = .bxor },
            .case => .{ .prefix = &caseExpr, .infix = null, .precedence = .none },
            .curly_left => .{ .prefix = &object, .infix = null, .precedence = .none },
            .do => .{ .prefix = &blockExpr, .infix = null, .precedence = .none },
            .dot => .{ .prefix = null, .infix = &dot, .precedence = .call },
            .equal => .{ .prefix = null, .infix = &assign, .precedence = .assignment },
            .equal_equal => .{ .prefix = null, .infix = &binary, .precedence = .equality },
            .false => .{ .prefix = &literal, .infix = null, .precedence = .none },
            .@"for" => .{ .prefix = &forExpr, .infix = null, .precedence = .none },
            .@"fn" => .{ .prefix = &function, .infix = null, .precedence = .none },
            .greater => .{ .prefix = null, .infix = &binary, .precedence = .comparison },
            .greater_equal => .{ .prefix = null, .infix = &binary, .precedence = .comparison },
            .greater_greater => .{ .prefix = null, .infix = &binary, .precedence = .shift },
            .greater_greater_equal => .{ .prefix = null, .infix = &assign, .precedence = .assignment },
            .identifier => .{ .prefix = &variable, .infix = null, .precedence = .none },
            .in => .{ .prefix = null, .infix = &binary, .precedence = .comparison },
            .less => .{ .prefix = null, .infix = &binary, .precedence = .comparison },
            .less_equal => .{ .prefix = null, .infix = &binary, .precedence = .comparison },
            .less_less => .{ .prefix = null, .infix = &binary, .precedence = .shift },
            .less_less_equal => .{ .prefix = null, .infix = &assign, .precedence = .assignment },
            .minus => .{ .prefix = &unary, .infix = &binary, .precedence = .term },
            .minus_equal => .{ .prefix = null, .infix = &assign, .precedence = .assignment },
            .minus_minus => .{ .prefix = null, .infix = &decrement, .precedence = .assignment },
            .modulo => .{ .prefix = null, .infix = &binary, .precedence = .factor },
            .modulo_equal => .{ .prefix = null, .infix = &assign, .precedence = .assignment },
            .nil => .{ .prefix = &literal, .infix = null, .precedence = .none },
            .not => .{ .prefix = &unary, .infix = &notIn, .precedence = .comparison },
            .number => .{ .prefix = &number, .infix = null, .precedence = .none },
            .@"or" => .{ .prefix = null, .infix = &@"or", .precedence = .@"or" },
            .paren_left => .{ .prefix = &grouping, .infix = &call, .precedence = .call },
            .pipe_arrow => .{ .prefix = null, .infix = &pipe, .precedence = .pipe },
            .plus => .{ .prefix = null, .infix = &binary, .precedence = .term },
            .plus_equal => .{ .prefix = null, .infix = &assign, .precedence = .assignment },
            .plus_plus => .{ .prefix = null, .infix = &increment, .precedence = .assignment },
            .question => .{ .prefix = null, .infix = &optional, .precedence = .optional },
            .question_bracket => .{ .prefix = null, .infix = &optionalIndex, .precedence = .call },
            .question_dot => .{ .prefix = null, .infix = &optionalDot, .precedence = .call },
            .question_paren => .{ .prefix = null, .infix = &optionalCall, .precedence = .call },
            .question_question => .{ .prefix = null, .infix = &fallback, .precedence = .fallback },
            .slash => .{ .prefix = null, .infix = &binary, .precedence = .factor },
            .slash_equal => .{ .prefix = null, .infix = &assign, .precedence = .assignment },
            .star => .{ .prefix = null, .infix = &binary, .precedence = .factor },
            .star_equal => .{ .prefix = null, .infix = &assign, .precedence = .assignment },
            .star_star => .{ .prefix = null, .infix = &binary, .precedence = .exponent },
            .star_star_equal => .{ .prefix = null, .infix = &assign, .precedence = .assignment },
            .string => .{ .prefix = &string, .infix = null, .precedence = .none },
            .this => .{ .prefix = &this, .infix = null, .precedence = .none },
            .true => .{ .prefix = &literal, .infix = null, .precedence = .none },
            .underscore => .{ .prefix = null, .infix = null, .precedence = .none },
            .@"while" => .{ .prefix = &whileExpr, .infix = null, .precedence = .none },
            else => .{},
        };
    }

    // ---- token plumbing ------------------------------------------------------------------------

    fn advance(self: *Compiler) void {
        self.previous = self.current;

        while (true) {
            self.current = self.scanner.next();
            if (!self.check(.@"error")) break;
            self.errorAtCurrent(self.current.message orelse "unexpected character");
        }
    }

    fn check(self: *Compiler, t: TokenType) bool {
        return self.current.type == t;
    }

    fn match(self: *Compiler, t: TokenType) bool {
        if (!self.check(t)) return false;
        self.advance();
        return true;
    }

    fn consume(self: *Compiler, t: TokenType, msg: []const u8) void {
        if (self.match(t)) return;

        self.errorAtCurrent(msg);
    }

    fn save(self: *Compiler) Position {
        return .{ .scanner = self.scanner, .current = self.current, .previous = self.previous };
    }

    fn restore(self: *Compiler, position: Position) void {
        self.scanner = position.scanner;
        self.current = position.current;
        self.previous = position.previous;
    }

    /// Whether the token after `current` is a `t`.
    fn nextIs(self: *Compiler, t: TokenType) bool {
        return self.tokenAfter().type == t;
    }

    /// Returns the token after `current`.
    fn tokenAfter(self: *Compiler) Token {
        const start = self.save();
        defer self.restore(start);
        self.advance();
        return self.current;
    }

    /// Advances past the bracket that opens at `current` and everything up to its match.
    fn skipBrackets(self: *Compiler) void {
        var depth: usize = 0;
        while (!self.check(.eof)) {
            if (opensBracket(self.current.type)) depth += 1;
            if (closesBracket(self.current.type)) depth -= 1;
            self.advance();
            if (depth == 0) return;
        }
    }

    // ---- emit helpers --------------------------------------------------------------------------

    fn emitOp(self: *Compiler, op: OpCode) void {
        self.chunk.writeOp(op);
        self.stack_height += stackEffect(op);
        self.max_height = @max(self.max_height, self.stack_height);

        if (self.stack_height > Chunk.stack_max) self.errorAtPrevious("expression too deep");
    }

    fn emitOpByte(self: *Compiler, op: OpCode, byte: u8) void {
        self.emitOp(op);
        self.emitByte(byte);
        switch (op) {
            .array, .array_append, .call, .collapse, .drop, .object_rest => self.stack_height -= byte,
            .object, .object_spread => self.stack_height -= 2 * @as(i16, byte),
            else => return,
        }
    }

    fn emitByte(self: *Compiler, byte: u8) void {
        self.chunk.writeByte(byte);
    }

    fn emitOps(self: *Compiler, op1: OpCode, op2: OpCode) void {
        self.emitOp(op1);
        self.emitOp(op2);
    }

    fn emitConstant(self: *Compiler, value: Value) void {
        const slot = self.chunk.addConstant(value) orelse return;
        self.emitOpWithIndex(.constant, slot);
    }

    fn emitOpWithIndex(self: *Compiler, op: OpCode, slot: u16) void {
        self.emitOp(op);
        self.emitByte(@intCast((slot >> 8) & 0xff));
        self.emitByte(@intCast(slot & 0xff));
    }

    fn emitLoop(self: *Compiler, start: usize) void {
        self.emitOp(.loop);

        const offset = self.chunk.code_count - start + 2;
        if (offset > 0xffff) self.errorAtPrevious("loop body too large");

        self.emitByte(@truncate(offset >> 8));
        self.emitByte(@truncate(offset));
    }

    fn emitJump(self: *Compiler, op: OpCode) usize {
        self.emitOp(op);
        self.emitByte(0xff);
        self.emitByte(0xff);

        return self.chunk.code_count - 2;
    }

    fn expectHeight(self: *Compiler, h: i16) void {
        if (!self.had_error) std.debug.assert(self.stack_height == h);
    }

    fn patchJump(self: *Compiler, offset: usize) void {
        const jump = self.chunk.code_count - offset - 2;

        if (jump > self.chunk.code.len - 1) {
            self.errorAtCurrentFmt("expected jump under 65535 bytes, got {d}", .{jump});
        }

        self.chunk.code[offset] = @intCast((jump >> 8) & 0xff);
        self.chunk.code[offset + 1] = @intCast(jump & 0xff);
    }

    // ---- error reporting -----------------------------------------------------------------------
    // TODO: include line numbers (once tokens carry them) and recover at statement boundaries
    // (synchronize) instead of bailing on first error.

    fn errorAtCurrent(self: *Compiler, msg: []const u8) void {
        self.errorAt(self.current, msg);
    }

    fn errorAtCurrentFmt(self: *Compiler, comptime fmt: []const u8, args: anytype) void {
        self.errorAtFmt(self.current, fmt, args);
    }

    fn errorAtPrevious(self: *Compiler, msg: []const u8) void {
        self.errorAt(self.previous, msg);
    }

    fn errorAtPreviousFmt(self: *Compiler, comptime fmt: []const u8, args: anytype) void {
        self.errorAtFmt(self.previous, fmt, args);
    }

    fn errorAtFmt(self: *Compiler, token: Token, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        self.errorAt(token, std.fmt.bufPrint(&buf, fmt, args) catch fmt);
    }

    fn errorAt(self: *Compiler, token: Token, msg: []const u8) void {
        if (self.panic_mode) return;
        self.panic_mode = true;
        self.had_error = true;

        if (token.type == .eof) {
            self.report.write(.compile, "at end: {s}", .{msg});
        } else {
            self.report.write(.compile, "at '{s}': {s}", .{ token.lexeme, msg });
        }
    }
};

fn findLocal(locals: []const Compiler.Local, name: Token) ?Compiler.Local {
    var i = locals.len;
    while (i > 0) {
        i -= 1;
        if (locals[i].hidden) continue;
        if (std.mem.eql(u8, locals[i].name.lexeme, name.lexeme)) return locals[i];
    }

    return null;
}

fn isName(t: Token) bool {
    return t.type == .identifier or scanner_mod.keywords.has(t.lexeme);
}

fn opensBracket(t: TokenType) bool {
    return switch (t) {
        .bracket_left, .curly_left, .paren_left, .question_bracket, .question_paren => true,
        else => false,
    };
}

fn closesBracket(t: TokenType) bool {
    return switch (t) {
        .bracket_right, .curly_right, .paren_right => true,
        else => false,
    };
}

fn stackEffect(op: OpCode) i8 {
    return switch (op) {
        .array, .closure, .constant, .false, .get_builtin, .get_global, .get_local, .get_upvalue, .nil, .object, .true, .undeclared => 1, // push one
        .array_spread, .define_const, .define_global, .pop, .print, .@"return" => -1, // pop one
        .add, .band, .bor, .bxor, .divide, .equal, .exponent, .get_index, .greater, .in, .less, .modulo, .multiply, .set_field, .shift_left, .shift_right, .subtract => -1, // pop two, push one
        .array_rest, .bnot, .get_field, .negate, .not => 0, // pop one, push one
        .set_index => -2, // pop three, push one
        .check_array, .check_key, .check_object, .jump, .jump_if_false, .jump_if_nil, .jump_if_not_nil, .jump_if_true, .loop, .set_global, .set_local, .set_upvalue => 0, // peek
        .array_append, .call, .collapse, .drop, .object_rest, .object_spread => 0, // operand-dependent
        _ => 0,
    };
}
