# Coding standards

Rules for the Zig source in `src/`. Each rule has a code so reviews can cite it.

Every rule here is hard: a diff that breaks one is wrong. The smell baseline a review carries is a judgement call, and [smell overrides](#smell-overrides) lists where this repo has already decided against a smell.

## Naming

**N1. Counts.** Pick the first case that fits:

1. A type that is a list, meaning its items plus a count and nothing else that varies, names the count `len` (`Collection`, `Closure`, `Captures`).
2. A count kept beside an array in a bigger struct is the array's singular plus `_count` (`locals` and `local_count`, `stops` and `stop_count`).
3. Any other count is `<noun>_count` (`slot_count`, `upvalue_count`).

`arity` is a domain term and stays.

## Doc comments

**D1. Every `pub` declaration and `export fn` has a `///` doc comment on the line directly above it.** Imports (`pub const X = @import(...)`) and re-exports that keep the name (`pub const Report = report_mod.Report;`) are exempt. A private declaration gets one when its name and signature don't explain it. A test in `zig build test` enforces D1.

**D2. Fixed phrasing.** Use these forms for ideas that repeat:

| Idea | Wording |
|---|---|
| Function | Starts with a verb: "Returns...", "Allocates...", "Emits..." |
| Boolean field or function | Starts with "Whether..." |
| Field or constant | Noun phrase: "The function being compiled..." |
| Allocation can fail | "..., or returns null if it doesn't fit." |
| Optional value | "..., or null." with the condition when it isn't obvious ("or null if it isn't there") |
| Ref that can be empty | "..., or `none`." |
| Space the caller reserves | "The caller must have `X` free." |
| Size helper | "Returns how many bytes ... needs." |

## Layout

**L1. Switch prongs are alphabetical**, and so are the tags inside a multi-tag prong (`.array, .call, .drop =>`). A diff that edits a prong list sorts that list. Enums are not sorted: `OpCode`'s order is its byte encoding, so it stays grouped by meaning.

**L2. Constants sit beside their type.** A constant about a type comes right after that type, with a blank line on each side (`closed` and `upvalue_value_at` after `Upvalue`).

## Bytecode

**B1. A switch meant to cover every opcode ends in `_ =>`, never `else =>`.** These are the VM dispatch loop, `disassembleInstruction`, and `stackEffect`. `OpCode` is non-exhaustive, so with `_` the compiler rejects a switch that misses a named opcode. A switch over a few opcodes inside one prong (`.equal, .greater, .less`) keeps `else => unreachable`.

**B2. Operand bytes with encoded meaning get a named enum in `chunk.zig`**, like `CaptureKind`. Compiler, VM, and disassembler convert with `@intFromEnum` and `@enumFromInt`. No magic numbers such as `== 1`.

## Errors

**E1. One message, one place.** Each error message is written once in the compiler and once in the VM at most. A check that repeats goes through one helper, like `emitStore` for "is constant and cannot be reassigned".

## Tests

**T1. Start capture before any eval.** Call `io.beginCapture()` before `evalIn` or `interpretSource`. Under `zig build test`, stdout is the channel the test binary uses to talk to the build runner, so an uncaptured print hangs the run with no output. To drop a program's output before capturing something else, call `io.beginCapture()` again.

**T2. Test helpers build objects with the real functions.** Use the module's alloc functions and size helpers (`functions.allocUpvalue`, `functions.closureBytes`), not hand-written copies of their layout.

**T3. Debug flags are off in every commit.** `debug_print_bytecode` and `debug_trace_execution` in `vm.zig` stay `false`. A test enforces T3.

## Smell overrides

Repo decisions that suppress a baseline smell. A review doesn't report these.

- **Feature Envy, VM stack code.** Code that reads or writes VM stack slots stays in `vm.zig`, even when it mostly touches heap objects (`captureUpvalue`, `closeUpvalues`). The VM owns the stack layout.
