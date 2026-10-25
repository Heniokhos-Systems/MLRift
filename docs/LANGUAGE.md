# MLRift Language Reference

**MLRift** is a bare-metal systems programming language and compiler created
by Pantelis Christou. It compiles itself. It runs on Linux, Windows, macOS,
and Android across x86_64 and ARM64 without any C toolchain, runtime, or libc.

This document describes `build/mlrc`'s actual behaviour, including
places where that behaviour is a footgun or is measurably wrong. Such
places are marked in the text where a reader would hit them, and where
the cause is a specific compiler-side bug it is described by its
symptom, on this compiler — never by a private register number a
reader has no way to look up (for example: §2's `(truncated)` warning
that fires and then does not truncate). A discrepancy between this
document and `build/mlrc` is a bug in *one* of the two — worth
reporting either way — since several of the compiler's current
behaviours are documented here on purpose, not by omission.

Version markers in this document (`v2.8.x`, "since v2.8.3") are inherited
from MLRift's KernRift lineage numbering, not an MLRift-specific release
series — `mlrc --version` itself reports
`mlrc 1.1.0 (MLRift — built on KernRift v2.8.33)`.

---

## Table of Contents

1. [File structure and comments](#1-file-structure-and-comments)
2. [Types](#2-types)
3. [Variables and assignment](#3-variables-and-assignment)
4. [Operators](#4-operators)
5. [Control flow](#5-control-flow)
6. [Functions](#6-functions)
7. [Structs, methods, and enums](#7-structs-methods-and-enums)
8. [Arrays](#8-arrays)
9. [Slice parameters](#9-slice-parameters)
10. [Static variables and constants](#10-static-variables-and-constants)
11. [Pointer operations](#11-pointer-operations)
12. [Volatile and atomic](#12-volatile-and-atomic)
13. [Device blocks (MMIO)](#13-device-blocks-mmio)
14. [Inline assembly](#14-inline-assembly)
15. [Floating-point types](#15-floating-point-types)
16. [Allocators and memory management](#16-allocators-and-memory-management)
17. [Imports](#17-imports)
18. [Built-in functions](#18-built-in-functions)
19. [Annotations](#19-annotations)
20. [Compiler CLI](#20-compiler-cli)
21. [Living compiler](#21-living-compiler)
22. [Language profiles (#lang)](#22-language-profiles-lang)
23. [Freestanding mode](#23-freestanding-mode)
24. [Extern functions](#24-extern-functions)
25. [Binary formats](#25-binary-formats)

---

## 1. File structure and comments

MLRift source files use the `.mlr` extension. One file is one module. A
program starts execution at `fn main()` (unless you pass `--freestanding`).

<!-- fence: hello-world -->
```mlr
// Line comment

/* Block comment.
   Can span multiple lines. */

fn main() {
    println("Hello, MLRift!")
    exit(0)
}
```

Statements do not require trailing semicolons. Semicolons are accepted and
ignored — useful when you want to write multiple statements on one line.

Block comments work as shown above, but two real, verified holes remain:

- A function body containing **only** a block comment fails to parse:
  `fn f() { /* only */ }` → `error at line 1: unexpected token in
  expression`. This is specifically about the comment's content, not an
  empty body — `fn f() { }` (nothing at all between the braces) compiles
  clean.
- A `/* ... */` block comment placed anywhere before a file's `import`
  statements silently defeats the import scanner: every import after it is
  never processed, and the only symptom is an unrelated `undefined
  function` error somewhere else in the file, with nothing pointing at the
  comment. §17 covers the full import-placement picture.

---

## 2. Types

### Scalar types

| Type      | Width | Alias | Notes                         |
|-----------|-------|-------|-------------------------------|
| `uint8`   | 1 B   | `u8`  | Unsigned byte                  |
| `uint16`  | 2 B   | `u16` | Unsigned 16-bit               |
| `uint32`  | 4 B   | `u32` | Unsigned 32-bit               |
| `uint64`  | 8 B   | `u64` | Unsigned 64-bit, pointer-sized |
| `int8`    | 1 B   | `i8`  | Signed byte                   |
| `int16`   | 2 B   | `i16` | Signed 16-bit                 |
| `int32`   | 4 B   | `i32` | Signed 32-bit                 |
| `int64`   | 8 B   | `i64` | Signed 64-bit                 |
| `f16`     | 2 B   |              | IEEE 754 half-precision (storage only on ARM64) |
| `f32`     | 4 B   | `float`      | IEEE 754 single-precision — full arithmetic, literals `1.5f` |
| `f64`     | 8 B   | `double`     | IEEE 754 double-precision — full arithmetic, default for float literals (`1.5`, `2e10`, `3.14`) |
| `bool`    | 1 B   |       | `true` / `false` (strict, since v2.8.3) |
| `char`    | 1 B   |       | Single byte holding a character literal (`'A'`, `'\n'`, …); strict since v2.8.3 |

All integer values are stored as 64-bit words in variable slots. The specific
width matters for pointer load/store and for struct field layout. The short
aliases (`u8`, `u64`, `i32`, …) are exact synonyms for the long form.
Floating-point types keep their declared width (f32 in 32-bit slots, f64 in
64-bit slots) and are tracked through the IR with a per-vreg "fkind" tag so
the emitter picks the right load/store/convert instructions.

Full floating-point details (operators, conversions, the `std/math_float.mlr`
library) live in §15.

`byte` and `addr` are **not** type aliases. The lexer explicitly refuses to
reserve either name (`byte b = 5` → `error: use of undeclared identifier
'byte'`; `addr a = 0x1000` → the same for `addr`), specifically so that
ordinary variables named `byte` or `addr` in real programs keep working.
Use `u8` and `u64` respectively.

### Narrow integers do not truncate on arithmetic — only on store

`u8`, `u16`, `u32` (and their signed forms) reserve their declared width
only in **memory** — an array element, a struct field, or a `store8`/
`store16`/`store32` call. As a live local variable, every integer occupies
a full 64-bit register regardless of its declared type, so arithmetic on a
narrow-typed local does **not** wrap at its declared width:

<!-- fence: narrow-int-no-wrap-on-arith -->
```mlr
u8 b = 255
b = b + 1
println(b)              // 256, not 0 -- b lives in a 64-bit slot

u32 x = 0xFFFFFFFF
x = x + 1
println(x)               // 4294967296, not 0
```

The value only gets cut down to its declared width at the point it is
**stored** into a narrower slot:

<!-- fence: narrow-int-store-truncates -->
```mlr
u64 big = 0x123456789ABCDEF0
u8[1] arr
arr[0] = big
println(load8(arr))      // 240 (0xF0) -- the store truncated correctly
```

(The compiler emits a spurious `warning: unused variable 'big'` for the
fence above, even though `big` is read on the very next line as the
right-hand side of `arr[0] = big`. It's a false
positive in the unused-variable check, not a sign the value is wrong.)

If the compiler prints `warning: literal initializer does not fit the
declared type (truncated)`, treat that as informational only: the value is
**not** actually truncated at that point. `uint32 r = 0x100010000` prints
this exact warning and then `println(r)` still prints the full,
untruncated `4295032832` — the warning describes behaviour the compiler
does not implement.

Shift amounts are not range-checked either, and the CPU masks the shift
count to the **64-bit register width** every value actually lives in —
not to the operand's declared type width. `v << 64` behaves like `v << 0`
for a plain `u64`: `u64 v = 1; println(v << 64)` prints `1`, not `0`. But
a narrower declared type is **not** masked at its own width, because it
lives in a full 64-bit register too (see above): `u32 v = 1;
println(v << 32)` prints `4294967296` (2^32), and `u8 c = 1;
println(c << 8)` prints `256` (2^8) — neither wraps back to `1`. Only a
shift count that is an exact multiple of 64 wraps around.

### `bool` (strict since v2.8.3)

<!-- fence: bool-strict-example -->
```mlr
bool ok = true            // ok
bool done = false         // ok
bool b = 1                // ok -- a plain int literal is NOT type-checked, see below
```

Inside `if`/`while`, the compiler still accepts any integer (`0` false,
non-zero true), so `if str_eq(a, b) { ... }` works even though `str_eq`
returns `u64`. The type strictness only bites on a variable **declaration
with an initializer** — it stops `uint64 flag = true` being silently
coerced. It does **not** reach struct fields at all: a field declaration
has no initializer to check in the first place (§7 declares fields with
no `= value`), so once a struct instance exists, `s.flag = 'A'` and
`s.ch = true` both compile with no diagnostic, and so does a struct
literal like `S { flag: 1 }`.

The strictness is narrower than it looks, though: it only rejects a
literal of the **other** tagged literal kind, never a plain (untagged)
integer literal or an integer-typed variable. `bool b = 1` and
`bool c = some_u64_var` both compile clean on every backend. What
genuinely gets rejected is a *char* literal used to initialise a `bool`:
`bool b = 'A'` produces two errors at once — `type mismatch: expected
bool` and `type mismatch: char requires explicit cast` — because the
bool-vs-other-literal check and the char-vs-non-char check both fire on
the same line.

`println(b)` for `bool b = 1` is **backend-dependent**: the default IR
backend prints `true` (any nonzero value reads as true, same as the
`if`/`while` coercion above), but `--legacy` prints the raw integer `1`
instead, on both `--arch=x86_64` and `--arch=arm64`.
The same split applies to `char`, below. Run a claim like this on
all four configs (`--arch=x86_64`/`--arch=arm64`, each with and without
`--legacy`) before trusting a single `println` result.

Despite the wording, there is **no cast operator** to follow that advice
with. `as` is not a general expression keyword here — it only appears
inside the unsafe pointer-cast syntax (§11) — so `u64 y = x as u64`
fails with `error: use of undeclared identifier 'as'`, not a narrower
diagnostic. The actual way around the rejection needs no cast and no
arithmetic: the literal-type tag lives only on a literal AST node
(`src/analysis.mlr:1410`), so any plain variable reference already
carries none — `char tmp = 'A'; bool b = tmp` compiles clean (IR prints
`true`, `--legacy` prints the raw byte `65`, per the backend split
above).

### `char` (strict since v2.8.3)

<!-- fence: char-strict-example -->
```mlr
char c = 'A'               // stored as byte 65
char nl = '\n'             // stored as byte 10
if c == 'A' { ... }        // mixing char with its int value works
char bad = 97              // ok -- a plain int literal is NOT type-checked, see below
```

Same asymmetry as `bool` above: a plain int literal (`char bad = 97`)
compiles clean on every backend — it is only a **bool** literal that a
`char` declaration rejects, and the check is declaration-only, not a
struct-field check either (same as `bool`, above). `println(bad)` is
backend-dependent too, the same split as `bool` above: the default
backend prints `a`, `--legacy` prints the raw `97`. `char bad = true` produces
`type mismatch: bool requires explicit cast` and `type mismatch: expected
char` together, the mirror image of the `bool b = 'A'` case — and the
same "there is no real cast operator" caveat applies (see above).

### `sizeof` and `type` aliases

<!-- fence: sizeof-and-type-alias -->
```mlr
struct Point { u64 x; u64 y }
type Age = u32

fn main() {
    println(sizeof(u64))    // 8
    println(sizeof(u8))     // 1
    println(sizeof(u32))    // 4
    println(sizeof(Point))  // 16
    println(sizeof(Age))    // 8 -- not 4; see below
    u64 v = 5
    println(sizeof(v))      // 8 -- sizeof() also accepts a plain variable
    Age a = 25
    println(a)              // 25
    exit(0)
}
```

`sizeof(TYPE)` gives the byte size of a primitive type keyword or a
struct name — and, shown above, of an ordinary variable too
(`sizeof(v)` works, not just a type name; the compiler emits a spurious
`warning: unused variable 'v'` on that declaration even though `v` is
read as the `sizeof` argument on the very next line — the same false
positive in the unused-variable check as the `narrow-int-store-truncates`
fence above).
Struct sizes are the packed sum of field sizes (§7) — no alignment
padding, **except a narrow float field (`f16` or `f32`)**: `sizeof(f16)`
is `2` and `sizeof(f32)` is `4`, but a struct containing either still
costs a full `8` for that field — `struct { f16 a; u64 b }` and
`struct { f32 a; u64 b }` both size to `16` (not `10`/`12`), and
`struct { f32 a; f32 b }` sizes to `16` (not `8`). Every other narrow
field type packs correctly at its own width: `struct { i16 a; u64 b }`
is `10`, `struct { i32 a; u64 b }` is `12`, `struct { bool a; u64 b }`
is `9` — the exception is specific to the two narrow float types
(this is the struct-padding exception §7 refers back to).

It is **not**, however, a genuine compile-time constant, usable
everywhere a literal is required. `static u64 s = sizeof(u64)` is refused
(`error at line 1: a static initialiser must be an integer, character or
float literal`), `u8[sizeof(u32)] arr` is a parse error
(`expected ']', got '('`), and — worse — `const u64 K = sizeof(u64)`
compiles clean and silently evaluates to **0**, not 8 (the same
silent-zero family as an `0b`-prefixed binary literal evaluating to 0,
below). Use a plain integer literal in any of those three
positions instead of `sizeof`.

`type Alias = TargetType` declares a name-only alias, but it is **not
transparent**: it always resolves to a full 8-byte scalar slot, whatever
its target's real width — `sizeof(Age)` above is `8`, not `u32`'s `4`.
This is not cosmetic. `struct Real { u32 a; u64 b }` sizes to `12`; the
identical layout written through the alias,
`struct Aliased { Age a; u64 b }`, sizes to `16`:

<!-- fence: type-alias-struct-layout-defect -->
```mlr
type Age = u32
struct Real { u32 a; u64 b }
struct Aliased { Age a; u64 b }

fn main() {
    println(sizeof(Real))     // 12
    println(sizeof(Aliased))  // 16
    exit(0)
}
```

And the store-truncation rule two subsections above does not apply to an
aliased field either: assigning `0x100000001` into two otherwise-identical
structs and reading it back gives the correctly-truncated `1` through a
real `u32` field, but the full, untruncated `4294967297` through an
`Age` field (`struct S1 { u32 a }` vs. `struct S2 { Age a }`,
`s1.a = big; println(s1.a)` → `1`, `s2.a = big; println(s2.a)` →
`4294967297`).

The struct case is worse, not better: aliasing a whole **struct type**
also collapses to one 8-byte scalar slot, and every field is lost —
including the **first** one, not merely the ones past it: `q.x = 5;
println(q.x)` on its own already reads back `0`. It doesn't behave like
a `u64` either — a real `u64` keeps a write like that. `struct Pt {
u64 x; u64 y }; type PA = Pt` gives `sizeof(PA)` = `8`, not `16`, and
`PA q; q.x = 1; q.y = 2; println(q.x); println(q.y)` reads back `0` and
`0`, on every one of the four configs. It isn't silent, but the one
diagnostic you get is misleading: the compiler prints
`warning: variable used before initialization 'q'` even though the
warning fires *after* both field writes, not before them — the same
scalar-collapse behind the `u32`-alias case above. Do not treat `type`
as a zero-cost alias for **any** target, wide or
narrow, scalar or struct — it always resolves to a single 64-bit scalar
slot that a real struct-typed variable is not.

A narrow-typed alias does not even get the compiler's own (already
misleading, see above) overflow warning that a real narrow type gets:
`type B = u8; B x = 300` compiles with **no** diagnostic at all and
prints the full `300` — compare the real `u8 x = 300`, which at least
warns, even though the warning is itself false. And an aliased type
cannot be used as an array element type either: `B[2] arr` is a parse
error, `expected identifier, got '['`.

A `bool`/`char` alias rejects its own literal, because to the strictness
check (above) the alias is no longer `bool`/`char`: `type T = bool;
T t = true` and `type K = char; K k = 'Z'` both fail with
`type mismatch: ... requires explicit cast` — the same error a
plain-int-literal-into-a-different-type mismatch gives, and, per the
"no cast operator" note two subsections up, there's no `as` to follow
that advice with either. The workaround from that same note still
applies here: assign the literal to a real `bool`/`char` local first,
then copy it — `bool tmp = true; T t = tmp` and `char tmp = 'Z';
K k = tmp` both compile clean, `println` following the same IR-vs-
`--legacy` split as everywhere else (`true`/`1` for `T`, `Z`/`90` for
`K`).

### Literals

- Decimal: `42`, `1000000`
- Hex: `0x1000`, `0xDEADBEEF`
- An integer literal must **fit in 64 bits**: anything above
  18446744073709551615 (`0xFFFFFFFFFFFFFFFF`, 64 binary ones) -- a 65th
  binary digit, a 17th significant hex digit, a decimal value of 2^64 or more
  -- is a compile error at the literal ("integer literal does not fit in 64
  bits"), never a wrapped value. Leading zeros add no value and are fine.
- Float: `1.5`, `-3.14`, `2e10`, `1.5f` (f32 suffix)
- Bool: `true`, `false` (strict `bool` type)
- String: `"hello"` with `\n`, `\t`, `\r`, `\\`, `\"`, `\'`, `\0`, `\b`,
  `\f`, `\v`, `\a`, `\e`, `\xHH` escapes
- Character: `'A'`, `'\n'`, `'\t'`, `'\r'`, `'\0'`, `'\\'`, `'\''`, `'\"'`
  — evaluates to the byte value of the character (e.g. `'A'` is 65,
  `'\n'` is 10). Use them directly in comparisons and arithmetic:
  `if c == 'a' { ... }`. The same six escapes as the string form above
  are also valid in a char literal: `'\a'` (7, alert/bell), `'\b'` (8,
  backspace), `'\f'` (12, form feed), `'\v'` (11, vertical tab), `'\e'`
  (27, ESC — ANSI colour sequences), and `'\xHH'`, a two-hex-digit byte
  escape (`'\x41'` is `'A'`, 65). A character literal holds exactly one
  character or one escape: `'AB'`, `''` and a multi-byte UTF-8 character
  are errors ("a character literal holds exactly one character or one
  escape"); use a string for more than one byte.
- `\xHH` has four silent failure modes, all unchecked: an invalid hex
  digit pair reads as `0` (`'\xZZ'` → `0`), a
  single-digit form reads the literal's closing quote as the second hex
  digit instead of erroring (`'\x4'` → `64`), a
  `\x00` embedded in a string quietly truncates everything after it when
  printed, and an unrecognized escape letter
  silently drops the backslash and keeps the letter instead of erroring
  (`"a\qb"` prints `aqb`). Modes 1 and 3 combine
  inside a string literal: an invalid hex pair becomes an embedded NUL
  byte, so `println("\xZZ|")` prints an empty line — the `|` after it
  never appears. Always use exactly two valid hex digits and treat every
  other escape as unchecked input.
- f-string: `f"pi = {3.14}, answer = {x}"` — `{expr}` interpolates with type-directed
  formatting (integers, floats, bools, chars, `@string` slots), `{{`/`}}` escape.

### Type alias declarations

<!-- fence: type-alias-declarations -->
```mlr
type Size = uint64         // an alias of a type keyword
type Real = f64            // a float alias carries the float type
type Fwd = Later           // may name an alias declared further down
type Later = uint64
type PA = P                // an alias of a struct (declared before or after)
struct P { u64 a }
```

- `type NAME = TARGET` is a top-level declaration; its name is visible in
  the whole program, imported modules included. TARGET is a type keyword,
  another alias, or a struct name; an alias may name one declared later in
  the program, through any number of aliases. Any other name is accepted
  silently and taken as a 64-bit word (`type J = Nope` compiles).
- A struct's name ends a chain, so `struct P { ... }` followed by
  `type P = P` names the struct.
- A cycle of aliases (`type S = S`, or `type A = B` with `type B = A`) names
  no type and is a compile error at the declaration that closes the cycle:
  `file.mlr:3: error: type alias 'B' is defined in terms of itself`.
- A name is declared once across the program, including imported modules: a
  second `type A = ...` is a compile error that names the first declaration
  (`type alias 'A' is already defined at other.mlr:1`). Before this rule the
  second declaration was silently ignored.
- At most 64 aliases per program (`type_alias_table overflow (max 64)`).
- Known defects:
  - An integer alias is a 64-bit word whatever its target: `sizeof` gives 8
    and nothing narrows, so `type W = uint32` does not wrap at 2^32 (the
    MLRift twin of KernRift #132).
  - A local typed by a struct alias is one 8-byte slot, and its fields read
    back 0 (`sizeof(PA)` is 8; see "`sizeof` and `type` aliases" above). A
    function parameter typed by a struct alias reads its fields as 0 too
    (#753).
  - A plain (not inlined) call passes a float-alias argument as the float's
    bits (#727).

  Use the struct, float or sized integer type directly where these matter.

---

## 3. Variables and assignment

<!-- fence: var-decl-syntax-template -->
```mlr
TYPE name = initializer
TYPE name                    // uninitialized -- see "Uninitialized locals" below
name = new_value
```

The type precedes the name (C-style, not Rust-style).

<!-- fence: var-decl-concrete-example -->
```mlr
u32 status = 0
u64 base   = 0x3F000000
u8  byte   = 0xFF
```

### Uninitialized locals do not reliably read `0`

An uninitialized local (`TYPE name` with no `= initializer`) is **not**
guaranteed to read `0`. In isolation it usually does, on every config —
and on the default (IR) backend, that really is because the declaration
itself zeroes it: lowering a scalar declaration with no initializer
binds the variable to a fresh `IR_CONST 0` value at the point of that
declaration, every time the declaration executes — not once, on entry
to the function. `--legacy` has no equivalent lowering:

<!-- fence: uninit-local-default-backend -->
```mlr
fn dirty() -> u64 {
    u64 a = 0xDEADBEEF
    u64 b = 0xCAFEBABE
    return a + b
}

fn reads_uninit() -> u64 {
    u64 x
    u64 y
    return x + y
}

fn main() {
    println(dirty())
    println(reads_uninit())
    exit(0)
}
```

On the **default (IR) backend**, `reads_uninit()`'s two uninitialized
locals consistently read `0`, printing `0` after `dirty()`'s own
(unrelated) result — each of `x` and `y`'s declarations produces a
fresh constant-zero value at the point it executes; the loop example
below is the same mechanism firing again on every iteration, not a
different one.
**`--legacy` does not** — nothing in its codegen path stores anything
for an uninitialized declaration, so whatever the stack slot already
held survives:

<!-- fence: uninit-local-legacy-leaks-stack -->
```mlr
fn dirty() -> u64 {
    u64 a = 0xDEADBEEF
    u64 b = 0xCAFEBABE
    return a + b
}

fn reads_uninit() -> u64 {
    u64 x
    u64 y
    return x + y
}

fn main() {
    println(dirty())
    println(reads_uninit())
    exit(0)
}
```

Under `--legacy`, `reads_uninit()`'s two uninitialized locals read back
*exactly* the bit pattern `dirty()` left on the stack a moment earlier —
the second `println` prints the same number as the first, not `0`.
Nothing initializes an uninitialized local under `--legacy`; it reads
whatever a previous stack frame happened to leave there, which is
genuine, unpredictable garbage in a real program (this pair of
functions was written specifically to make that garbage reproducible
and worth pinning — a real caller won't get this same number back).

The same split shows up inside a single function, across loop
iterations, and is what "garbage" understates: it isn't just
uninitialized-once garbage, the *pattern* of when it's re-zeroed
differs per backend too — because the zeroing (or lack of it) happens
at the declaration, and a loop body's declaration executes once per
iteration, not once for the whole loop:

<!-- fence: uninit-local-loop-reinit-ir -->
```mlr
u64 iter = 0
while iter < 2 {
    u64 v
    println(v)
    v = 55
    println(v)
    iter = iter + 1
}
```

On the default backend this prints `0`, `55`, `0`, `55` — each loop
iteration re-executes `u64 v`'s declaration, producing a fresh
constant-zero value every time (the first `println(v)` reads `0` on
both iterations), and the write `v = 55` takes effect immediately
afterward (the second `println(v)` reads `55` on both iterations). But
nothing carries either value *into* the next iteration: IR keeps no
persistent stack slot for `v` here, so the second iteration's first
read is `0` again, not the `55` the first iteration just wrote. The
identical source under `--legacy`:

<!-- fence: uninit-local-loop-reinit-legacy -->
```mlr
u64 iter = 0
while iter < 2 {
    u64 v
    println(v)
    v = 55
    println(v)
    iter = iter + 1
}
```

prints `0`, `55`, `55`, `55` — the first iteration matches IR exactly
(nothing dirtied that slot yet, then the write of `55` reads back
correctly), but the *second* iteration's first `println(v)` also reads
`55`, not `0`: `--legacy`'s declaration lowering never stores anything
for an uninitialized local, so that read simply sees whatever the first
iteration's `v = 55` actually left in the real stack slot underneath
it.

**Never rely on an uninitialized local's value, in any form.** Always
write an explicit initializer.

### Compound assignment

| Op | Meaning        |
|----|----------------|
| `+=` | add            |
| `-=` | subtract       |
| `*=` | multiply       |
| `/=` | divide         |
| `%=` | remainder      |
| `&=` | bitwise AND    |
| `\|=` | bitwise OR     |
| `^=` | bitwise XOR    |
| `<<=` | left shift     |
| `>>=` | right shift    |

### Reserved words

MLRift has **50** reserved words — keywords that cannot be used as
identifiers. This list is re-derived directly from `src/lexer.mlr`'s
`classify_keyword` function (the exact set of strings passed to
`match_keyword`), not copied from anywhere else:

`asm`, `at`, `bool`, `break`, `char`, `const`, `continue`, `defer`,
`device`, `double`, `else`, `enum`, `extern`, `f16`, `f32`, `f64`,
`false`, `float`, `fn`, `for`, `i16`, `i32`, `i64`, `i8`, `if`, `import`,
`in`, `int16`, `int32`, `int64`, `int8`, `loop`, `match`, `return`,
`sizeof`, `static`, `struct`, `true`, `type`, `u16`, `u32`, `u64`, `u8`,
`uint16`, `uint32`, `uint64`, `uint8`, `unsafe`, `volatile`, `while`.

`byte` and `addr` are deliberately **not** on this list — see §2's note
on why. `let` is also not on this list, and unlike every word above it,
naming a variable `let` works fine: `u64 let = 42; println(let)` prints
`42`. Reaching for `let` out of habit from another language fails
differently than every other reserved word — not with a parse error at
the declaration, but with `error: use of undeclared identifier 'let'`
wherever `let x = ...` is then written, because the parser reads `let`
as an ordinary (undeclared) identifier in expression position, not as a
keyword it rejects.

### Scoping is two different models, one per backend

`if`, `while`, and `for` bodies are **not** a shared, single scoping
story — the default (IR) backend and `--legacy` disagree about whether
a block scopes a name at all, and this section describes both rather
than picking one. A bare `{ ... }` block on its own (not attached to
`if`/`while`/`for`/`fn`) is not valid syntax at all
(`error at line N: unexpected '{' in expression`) on either backend, so
there is no way to open a scope purely for shadowing, regardless of
which model applies.

**A genuinely new name — one that doesn't already exist in an enclosing
scope — is where the two backends actually differ:**

<!-- fence: block-new-name-refused-on-ir -->
```mlr
if true {
    u64 y = 99
}
println(y)
```

On the **default (IR) backend**, this is a compile-time error —
`error: use of undeclared identifier 'y'` — after a
`warning: unused variable (prefix with _ to suppress) 'y'` on the
declaration (the checker sees the declaration but not the later read).
IR really does pop the block's scope: `y` does not exist once the `if`
body ends.

<!-- fence: block-new-name-visible-on-legacy -->
```mlr
if true {
    u64 y = 99
}
println(y)
```

The identical source compiles clean under **`--legacy`** and prints
`99` — `--legacy` never pops a block's scope at all: every declared
name, new or not, lives in one flat, function-level table from its
declaration point onward, and stays live and readable past the end of
whatever block introduced it.

Don't rely on either behavior: treat a name declared inside a block as
dead once the block ends (matching IR, and forward-compatible if
`--legacy`'s scoping is ever changed to match it), and don't assume
the default backend will catch every such use — the "Assignment to an
undeclared name is accepted" section below has a case (a name that was
never declared anywhere at all, not even inside a block) where the
default backend does *not* catch it.

**A `for` loop's own induction variable is a further exception to "IR
really does pop the block's scope" above — it is not treated as a name
newly declared inside the loop body, and stays readable after the loop
ends, on every config, IR included:**

<!-- fence: for-induction-var-visible-on-ir -->
```mlr
for i in 0..2 {
    println(i)
}
println(i)
```

prints `0`, `1`, `2` on the default (IR) backend — the loop body runs
for `i = 0` and `i = 1` (`0..2` is exclusive), then the trailing
`println(i)` reads `2`, the post-loop value, instead of hitting
`error: use of undeclared identifier 'i'` the way a name newly declared
inside an `if` body would. The identical source under `--legacy`:

<!-- fence: for-induction-var-visible-on-legacy -->
```mlr
for i in 0..2 {
    println(i)
}
println(i)
```

prints the same `0`, `1`, `2` — both backends keep `i` visible past the
end of the loop, so this is not part of the IR-vs-`--legacy` split
above; it is a property of `for`'s induction variable specifically, on
both backends. This is also why the `defer`-inside-a-`for`-loop example
further down (in "Control flow") reads the loop variable as its
post-loop value (`i` is `3` after `for i in 0..3`) rather than hitting
an undeclared-identifier error the way a genuinely block-scoped name
would: the loop variable is visible past the end of the loop on every
config, so there is nothing left to fail to resolve.

**Redeclaring a name that already exists in an enclosing scope is a
separate case, and behaves identically on both backends** — this is
not part of the block-scoping split above:

- Redeclaring the same name **twice at the same level** (e.g. two
  `u64 x = ...` back to back in a function body) is a compile error:
  `redefinition of variable in same scope 'x'`.
- Redeclaring the same name **inside an `if`/`while` body** is *not* an
  error, and it is *not* a new variable — it silently reuses the exact
  same storage slot as the outer variable of that name, on every
  backend and both architectures:

  <!-- fence: if-scope-alias-branch-taken -->
  ```mlr
  u64 x = 10
  if true {
      u64 x = 20    // NOT a new x -- same slot as the outer x
      println(x)    // 20
  }
  println(x)        // 20, not 10 -- the "inner" declaration overwrote it
  ```

  Taking the branch that never runs the redeclaration proves it really
  is the same slot, not a copy made on entry to the block:

  <!-- fence: if-scope-alias-branch-not-taken -->
  ```mlr
  u64 x = 10
  if false {
      u64 x = 20
      println(x)
  }
  println(x)         // 10 -- the branch never ran, so nothing aliased it
  ```

  If you need two variables with the same name in the same function,
  rename one of them.

### Assignment to an undeclared name is accepted

<!-- fence: undeclared-assign-accepted -->
```mlr
some_typo = 42     // no error -- 'some_typo' was never declared
println(some_typo)
```

On the **default (IR) backend**, this compiles and runs, printing `42`
— there is no check that the left-hand side of a bare
assignment refers to an already-declared local. A misspelled variable
name is silently treated as valid code instead of being rejected; watch
for this especially after renaming a variable, since only one of the two
spellings needs a live declaration for the mistake to go unnoticed.

**This "silently accepted" is only true on the default backend, and
even there the full picture is narrower than it first looks.**
`--legacy` does *not* share the gap, but the
rejection is narrower than "the assignment is refused": `some_typo = 42`
on its own, with nothing ever reading `some_typo` afterward, compiles
clean under `--legacy` too. The error only fires **at the read** —
`println(some_typo)` is what triggers
`error: use of undeclared identifier 'some_typo'` under `--legacy`; the
assignment line itself is accepted silently on both backends, and it is
only trying to *use* the never-declared name afterward that `--legacy`
catches. The two backends disagree here in the opposite direction from
the scoping case above — `--legacy` is the stricter one this time, but
only once you try to read the value back. Don't rely on either backend
to catch a typo'd assignment for you; the safe assumption is "the
default backend will let this through, and so will `--legacy` if you
never read the misspelled name again."

The identical source, compiled with `--legacy`, is refused at the read:

<!-- fence: undeclared-assign-refused-on-legacy -->
```mlr
some_typo = 42     // the assignment itself is still accepted here too
println(some_typo) // but --legacy refuses this read: 'some_typo' was never declared
```

---

## 4. Operators

Expressions are parsed with a Pratt parser. The precedence levels below are
read directly off `binop_precedence` in `src/parser.mlr:741-768` — every
`if kind == N { return LEVEL }` branch in that function, not a list copied
from anywhere else — from loosest to tightest:

| Precedence | Operators               | Notes                                                          |
|------------|--------------------------|------------------------------------------------------------------|
| 1 (loosest) | `\|\|`                  | Logical OR                                                        |
| 2          | `&&`                     | Logical AND                                                       |
| 3          | `==`, `!=`               | Equality                                                          |
| 4          | `<`, `<=`, `>`, `>=`     | Comparison — signedness follows operand types, see below         |
| 5          | `+`, `-`                 | Add, subtract                                                     |
| 6          | `*`, `/`, `%`            | Multiply, divide, remainder                                      |
| 7          | `<<`, `>>`               | Shift                                                             |
| 8 (tightest of the binary levels) | `&`, `\|`, `^` | Bitwise AND / OR / XOR — **one shared level**, left-associative |

Prefix `!`, `~`, `-` (logical not, bitwise not, negation) aren't part of
this numbered scheme at all: `parse_primary()` consumes a unary operator's
operand with a direct recursive call to itself before precedence climbing
ever starts (`src/parser.mlr:349-359`), so they bind tighter than every
binary operator above, unconditionally.

This table contradicts what a C background predicts on three points at
once: shift binds *tighter* than every arithmetic operator (not looser);
`&`, `|`, `^` all share **one** precedence level instead of three
progressively looser ones; and — a direct consequence of the second
point — `&`/`|`/`^` end up binding *tighter* than `==`/`!=` and the
relational operators too, the reverse of C, where bitwise AND/OR/XOR are
looser than every comparison — though not the loosest operators in the
table overall there: `&&` and `||` are looser still (`1 | 0 && 0` is
`(1 | 0) && 0` = `0` in real `gcc`, so `&&` binds looser than `|`).
Verify the first point:

<!-- fence: operator-precedence-counterexamples -->
```mlr
fn main() {
    println(1 + 2 << 3)   // << (7) binds tighter than + (5): 1 + (2 << 3)
    println(1 << 2 * 3)   // << (7) binds tighter than * (6): (1 << 2) * 3
    println(4 | 1 ^ 5)    // |, ^ share level 8, left-to-right: (4 | 1) ^ 5
    exit(0)
}
```

A table built on C's rules — `+` binding tighter than `<<`, `*` binding
tighter than `<<`, `^` binding tighter than `|` — reads the same three
lines as `(1+2)<<3` = 24, `1<<(2*3)` = 64, and `4|(1^5)` = 4: none of
those match what the fence above actually prints, and the mismatch is
in the direction that changes a running program's result, not just its
readability. Parenthesize explicitly whenever mixing shift with
`+ - * / %`, or mixing `&`/`|`/`^` in one expression.

> **This differs from C, but not everywhere.** `&`, `|`, `^` binding
> tighter than `==`/`!=` and the relational operators (the third point
> above) is the reverse of C. Shift binding tighter than arithmetic is
> also the reverse of C. Shift binding tighter than *comparison*,
> though, is **not** a reversal: C's own table already puts shift above
> relational, so `1 << 2 < 3` is `0` in both languages — checked against
> a real `gcc`, not inferred from a table.

<!-- fence: operators-differ-from-c -->
```mlr
fn main() {
    println(1 << 2 * 3)   // 12 here: (1 << 2) * 3 -- C reads 1 << (2*3) = 64
    println(2 + 3 & 4)    // 2 here: 2 + (3 & 4) -- C reads (2+3) & 4 = 4
    println(6 & 1 == 0)   // 1 (true) here: (6 & 1) == 0 -- C reads 6 & (1==0) = 0 (false)
    exit(0)
}
```

> Parenthesize when porting C code across `<<`/`>>`, `&`/`|`/`^`,
> arithmetic, or comparisons — this doc's reading (before the `--`) and
> C's reading (after it) disagree on all three lines above.

`<`, `<=`, `>`, `>=` are **type-directed**, but the flag that drives it
is measured to reliably follow at least these operand shapes: a local
variable or a function parameter declared `i8`..`i64`, an expression
built from one (e.g. `a + 0` where `a` is a flagged local), and the
result of `f64_to_int`. The identical declared type does **not** carry
the flag when read back from a `static` variable or an array element —
both compare unsigned despite being `i64`. `==`/`!=` are always a
bitwise compare, unaffected by signedness, in every case in this
section.

<!-- fence: signed-comparison-declaration-site -->
```mlr
static i64 g = -5
static i64[2] sarr

fn main() {
    i64 loc = -5
    sarr[0] = -5
    println(g < 3)                  // 0 -- static i64: no signed flag despite the type
    println(sarr[0] < 3)            // 0 -- i64 array element: same gap
    println(loc < 3)                // 1 -- local i64: flagged, compares correctly
    println(loc + 0 < 3)            // 1 -- arithmetic over a flagged local stays flagged
    println(f64_to_int(-5.0) < 3)   // 1 -- f64_to_int's result is flagged too
    println(signed_lt(g, 3))        // 1 -- forces a signed read regardless of the gap
    exit(0)
}
```

Identical on `--arch=x86_64` and `--arch=arm64`. A
`static` or an array element keeps its declared type for every other
purpose (storage size, arithmetic) but silently loses signed
comparison, which a reader cannot see from the declaration alone.

The gap goes further, and the two backends do not even agree with each
other on where it appears. Verified with a struct field and a
function-call result, both declared `i64`, plus a bare negated literal —
not re-checked by this document's own automated gate, which only
compiles the default IR backend on x86_64 and arm64, so the `--legacy`
column below is a point-in-time measurement, not a continuously-gated
claim:

| expression | default (IR) backend | `--legacy` |
|---|---|---|
| `-5 < 3` (negated literal) | 0 | 1 |
| `b.v < 3` (`i64` struct field) | 1 | 0 |
| `get_neg() < 3` (`i64`-returning call) | 1 | 0 |

All three flip direction between backends — this is not one backend
being a stricter subset of the other. Unary negate is the clearest
single case: the IR backend's `UnaryOp` lowering never calls
`ir_vreg_signed_set` on a negate's result (`src/ir.mlr`), so a negated
value carries no signed flag by default; `--legacy` special-cases
negation to always return signed (`legacy_node_is_signed` in
`src/codegen.mlr`, the `UnaryOp` case) — the same declaration-site
signedness gap as above, just reached a different way.

Given the declaration-site gap above and the backend disagreement here,
the only comparison form measured to be reliably signed — on both
backends, for every operand shape tested in this section — is
`signed_lt` / `signed_gt` / `signed_le` / `signed_ge`. Prefer them over
`<`/`<=`/`>`/`>=` whenever a compared value might be negative and did
not come straight from a local variable or a parameter.

### Evaluation order

Within a single expression, evaluation runs left to right: both
operands of a binary operator, and — for a store — the destination
address before the value. "Destination address" is the *whole* address:
the entire subscript of an indexed store, or the entire address
expression of an `unsafe` deref store, evaluated completely before any
part of the value.

<!-- fence: evaluation-order-examples -->
```mlr
struct Point { u64 x; u64 y }

static u64[4] arr
static u8[16]  raw_buf

fn ai() -> u64  { println(1);  return 0 }
fn fv() -> u64  { println(2);  return 99 }

fn a() -> u64   { println(3);  return 1 }
fn fv2() -> u64 { println(4);  return 10 }
fn b() -> u64   { println(5);  return 5 }

fn fa() -> u64  { println(6);  return raw_buf }
fn fv3() -> u64 { println(7);  return 777 }

fn pi() -> u64  { println(8);  return 3 }
fn fv4() -> u64 { println(9);  return 555 }

fn p() -> u64   { println(10); return 10 }
fn q() -> u64   { println(11); return 20 }
fn r() -> u64   { println(12); return 30 }
fn f(u64 x, u64 y, u64 z) -> u64 { return x + y + z }

fn main() {
    arr[ai()] = fv()                       // destination address (ai) before value (fv)
    arr[a()] = fv2() + b()                 // a(), then fv2(), then b() -- source order
    unsafe { *(fa() as uint32) = fv3() }   // address expr (fa) before value (fv3)
    Point[10] pts
    pts[pi()].x = fv4()                    // pi() before fv4(), same rule through a field
    println(f(p(), q(), r()))              // call arguments: p(), q(), r()

    println(arr[0])
    println(arr[1])
    println(load32(raw_buf))
    println(pts[3].x)
    exit(0)
}
```

Running it prints each call's own marker in source order, then the sum
from `f`, then the four stored values — confirming an indexed store's
subscript runs before its value, an `unsafe` deref store's address
expression runs before its value, and the same holds through a
struct-array field write (`pts[pi()].x = fv4()`). Measured identical on
the four host configurations tested here: `--arch=x86_64`,
`--arch=x86_64 --legacy`, `--arch=arm64` and `--arch=arm64 --legacy`
(the arm64 binaries run under `qemu-aarch64-static`; on a host whose
qemu-user ships only the plain `qemu-aarch64`, as Ubuntu 26.04's does,
`make doc-check` links it under the suffixed name). This repo also
builds `--target=nvptx`, `macos`, `windows`, `android`, `--arch=riscv32`,
`--target=amdgpu-native` (real, `src/main.mlr:7299`, but not run here —
it needs real AMD GPU hardware dispatch, which this reference is never
verified against directly), and `--arch=xtensa` — but only as
`--freestanding`: plain `--arch=xtensa` and `--arch=xtensa --emit=obj`
both fail ("not yet implemented") — and none of these are covered by
this claim. `&&` and `||` still short-circuit (`src/ir.mlr:3612` and
`:3633`) — verified separately: `0==1 && rhs()==1` never calls `rhs()`
— so the right operand of those may not run at all.

The last line above, `f(p(), q(), r())`, shows call arguments running
in source order. That holds even when the callee never reads some of its
parameters:

<!-- fence: evaluation-order-unused-argument -->
```mlr
fn p() -> u64 { println(10); return 10 }
fn q() -> u64 { println(11); return 20 }
fn r() -> u64 { println(12); return 30 }
fn f(u64 x, u64 y, u64 z) -> u64 { return x }   // never reads y or z

fn main() {
    println(f(p(), q(), r()))
    exit(0)
}
```

All three markers print, then `f`'s return value: `10`, `11`, `12`, `10`.
Earlier releases dropped them: a call of a one-expression function was
inlined by substituting each argument where its parameter appears, so an
argument whose parameter the body never read was deleted with its side
effects (`q()` and `r()` above never ran), parameters read out of order
swapped their arguments' evaluation, and a parameter on the right of
`&&`/`||` made its argument conditional. The inliner now inlines a call
only when every argument is free of side effects; otherwise it emits the
real call, which evaluates each argument once, in source order (CHANGELOG,
"The inliner dropped or reordered an argument's side effects").

A second evaluation-order guarantee, verified separately: in
a compound assignment through a subscript, the subscript expression is
evaluated exactly once, not once per read and once per write of
`arr[i]`:

<!-- fence: evaluation-order-subscript-once -->
```mlr
static u64[4] arr

fn idx() -> u64 { println(1); return 0 }
fn val() -> u64 { println(2); return 5 }

fn main() {
    arr[0] = 10
    arr[idx()] += val()
    println(arr[0])
    exit(0)
}
```

`idx()` prints once, not twice, and `arr[0]` ends at `10 + 5`.

---

## 5. Control flow

### if / else

<!-- fence: if-else-basic -->
```mlr
if x > 10 {
    println("big")
} else {
    println("small")
}
```

Parentheses around the condition are optional. `else if` works as a chain:

<!-- fence: if-elseif-chain -->
```mlr
if n < 0 {
    println("negative")
} else if n == 0 {
    println("zero")
} else if n < 10 {
    println("small")
} else {
    println("big")
}
```

### while

<!-- fence: while-loop-basic -->
```mlr
u64 i = 0
while i < 10 {
    println(i)
    i = i + 1
}
```

### for (range)

<!-- fence: for-in-range -->
```mlr
for i in 0..n {
    println(i)
}
```

`0..n` is an **exclusive** range — `i` takes values `0, 1, ..., n-1`.
There is also an **inclusive** form, `0..=n`, which visits `n` as well:

<!-- fence: for-inclusive-range -->
```mlr
for i in 0..=3 {
    println(i)
}
```

Both range endpoints are evaluated exactly once, before the first
iteration — not re-evaluated on every trip. Assigning to a variable the
end bound was computed from does not lengthen or shorten a loop already
in progress:

<!-- fence: for-bound-snapshot -->
```mlr
u64 n = 3
u64 count = 0
for i in 0..n {
    n = 100
    count = count + 1
}
println(count)   // 3, not 100
```

The endpoints can be call expressions too, and each is called exactly
once — not once per iteration, and not zero times if the loop body
never runs:

<!-- fence: for-bounds-called-once -->
```mlr
fn lo() -> u64 {
    println(100)
    return 0
}

fn hi() -> u64 {
    println(200)
    return 3
}

fn main() {
    for i in lo()..hi() {
        println(i)
    }
    exit(0)
}
```

This prints `100`, `200`, `0`, `1`, `2` — `lo()` and `hi()` each run
once, before the loop's first iteration, in that order.

The `in` keyword is optional — `for i 0..3` parses identically to
`for i in 0..3`:

<!-- fence: for-no-in-range -->
```mlr
for i 0..3 {
    println(i)
}
```

Two other spellings that look plausible do **not** parse: a `for` with
no loop variable at all (`for 0..3 { ... }` — `error: expected
identifier, got integer '0'`), and a `for` given a boolean condition
instead of a range (`for i < 3 { ... }` — `error: unexpected token in
expression`, since `for` always expects `IDENT [in] RANGE`, never a
`while`-style condition).

### break and continue

<!-- fence: while-true-break-continue -->
```mlr
while true {
    if done { break }
    if skip { continue }
    // ...
}
```

### loop

`loop { ... }` is *intended* as sugar for `while 1 == 1 { ... }`, but
**its exit test does not actually test `1 == 1` — it reads whatever
token happens to sit at token index 35 (the 36th token, counting from
the start of the compiled token stream, including any imported files),
on every backend and both architectures.**

**Whether the loop runs at all depends on what's sitting at that index,
and the two backends fail in opposite directions when it isn't a
comparison operator — which is the common case**, since nothing about
`loop` controls what token 35 turns out to be:

- On the **default (IR) backend**, the lowering that picks a comparison
  op for the desugared `1 == 1` starts from `IR_CMP_EQ` and only
  overwrites that choice if the token it reads back is one of the six
  comparison operators. When it isn't, that starting choice survives —
  the condition still lowers as `1 == 1`, which is true, so **the loop
  runs**.
- Under **`--legacy`**, the constant-fold path that would evaluate the
  same comparison at compile time starts its result at `0` and only
  sets it to `1` if that same token is recognized as one of the six
  comparison operators. When it isn't, the result stays `0` — **the
  body never runs**.

When token 35 genuinely is a comparison operator, both backends agree
on the value of `1 <op> 1` for whatever operator that token actually
is — not on `1 == 1`, since the token still isn't necessarily the `==`
the desugaring intended (there is no literal `==` in a `loop { ... }`
for it to have come from; the parser synthesizes it). Whether that
agreement makes the loop *behave*
correctly is pure coincidence, and it splits along which operator
happened to land there: `==`, `<=`, and `>=` all make `1 <op> 1` true,
so the loop happens to run exactly as `while 1 == 1` intends
(`loop-token-dependence-true` below uses `>=` and prints `3`, the
right value, for the wrong reason); `!=`, `<`, and `>` all make it
false, so the loop happens to never run at all — wrong, even though
both backends still agree on it (`loop-token-dependence-false` below
uses `<` and prints `0`). That special case — a real comparison
operator landing on token 35, right or wrong depending on which one —
is shown first below; most edits to a file do not happen to land a
comparison operator on that exact position, and an edit that lands
ordinary code there instead is where the two backends disagree, shown
second below.

**Mechanism, in outline** (the parser's `loop`-desugaring function
builds the `Compare` node for `1 == 1` by hand, instead of parsing it
from real source text; it stores the *kind* of the `==` operator where
both the IR lowering and the `--legacy` codegen's constant-folding path
expect a *token index* to look the operator up by. Reading a small
integer that means "the `==` operator" back as "the token at this index
in the file" fetches whatever token really lives there — which has
nothing to do with `loop` at all). The index counts every token from
the start of compilation, including tokens pulled in by `import` —
editing only an imported helper file can move a different token into
position 35 and flip the *importing* file's `loop`, with nothing in the
importing file itself touched (demonstrated below with two calibrated
helper files, so the flip is measured, not just asserted). Any edit
before token 35 (in this file or an import) can shift what lands
there; an edit after token 35 never matters, because the position
being read is already fixed by then.

The comparison-operator case: two files, identical except for one
comparison operator inside a function the loop never calls:

<!-- fence: loop-token-dependence-false -->
```mlr
fn unrelated(u64 a, u64 b) -> u64 {
    u64 _p1 = 0
    u64 _p2 = 0
    u64 _p3 = 0
    u64 _p4 = 0
    u64 _p5 = 0
    0
    if a < b { return 1 }
    return 0
}

fn main() {
    u64 i = 0
    loop {
        i = i + 1
        if i >= 3 { break }
    }
    println(i)
    exit(0)
}
```

<!-- fence: loop-token-dependence-true -->
```mlr
fn unrelated(u64 a, u64 b) -> u64 {
    u64 _p1 = 0
    u64 _p2 = 0
    u64 _p3 = 0
    u64 _p4 = 0
    u64 _p5 = 0
    0
    if a >= b { return 1 }
    return 0
}

fn main() {
    u64 i = 0
    loop {
        i = i + 1
        if i >= 3 { break }
    }
    println(i)
    exit(0)
}
```

The two files are byte-identical except for `<` versus `>=` inside
`unrelated()`, a function `main` never calls. The first prints `0` (the
loop body never runs, `i` stays at its initial value); the second
prints `3` (the loop runs normally). Both results are identical across
all four configs (`--arch=x86_64`/`--arch=arm64`, default backend and
`--legacy`) — because token 35 really is a comparison operator in both
files and both backends read it correctly, this particular pair does
not show the two backends splitting. `unrelated()`'s five padding
locals and the bare `0` statement carry no meaning of their own; they
exist only to move the `<`/`>=` token to the exact position `loop`'s
exit test reads.

**Dropping just one of those padding statements moves token 35 off the
comparison operator and onto ordinary code — and that is where the two
backends actually split**, on every architecture. Same file shape, same
`<`, same five `_pN` declarations — only the bare `0` statement is
removed:

<!-- fence: loop-non-comparison-token-ir -->
```mlr
fn unrelated(u64 a, u64 b) -> u64 {
    u64 _p1 = 0
    u64 _p2 = 0
    u64 _p3 = 0
    u64 _p4 = 0
    u64 _p5 = 0
    if a < b { return 1 }
    return 0
}

fn main() {
    u64 i = 0
    loop {
        i = i + 1
        if i >= 3 { break }
    }
    println(i)
    exit(0)
}
```

On the default (IR) backend this prints `3` — the loop runs, per the
`IR_CMP_EQ` fallback above. The identical source, compiled under
`--legacy`:

<!-- fence: loop-non-comparison-token-legacy -->
```mlr
fn unrelated(u64 a, u64 b) -> u64 {
    u64 _p1 = 0
    u64 _p2 = 0
    u64 _p3 = 0
    u64 _p4 = 0
    u64 _p5 = 0
    if a < b { return 1 }
    return 0
}

fn main() {
    u64 i = 0
    loop {
        i = i + 1
        if i >= 3 { break }
    }
    println(i)
    exit(0)
}
```

prints `0` — the body never runs, per the constant-fold-to-`0` fallback
above. Same file, same token 35, opposite outcome per backend: this is
the actual backend split, reached by removing exactly one padding
statement from the pair above — no comparison operator was touched to
get here.

**The cross-file claim above is pinned directly, not just asserted** —
and pinned with two helpers, not one, because one alone doesn't prove
imported tokens are what matters. Almost any helper file lands token 35
off the comparison operator by default (that's the common case
demonstrated single-file above), so swapping `help.mlr` for nearly
anything else, including one that has nothing to do with this shape at
all, still gives the same `3`/`0` result — that alone would be exactly
as vacuous as the un-pinned prose claim it replaces. What actually
shows imported tokens counting is a *second* helper, calibrated the
same way the single-file pair above is, that moves token 35 from
"ordinary code" onto the comparison operator itself — with `main.mlr`
completely unchanged.

<!-- fence: loop-import-split-help -->
```mlr
fn unrelated(u64 a, u64 b) -> u64 {
    u64 _p1 = 0
    u64 _p2 = 0
    u64 _p3 = 0
    u64 _p4 = 0
    u64 _p5 = 0
    0
    0
    if a < b { return 1 }
    return 0
}
```

Saved as `help.mlr`.

<!-- fence: loop-import-split-help2 -->
```mlr
fn unrelated(u64 a, u64 b) -> u64 {
    u64 _p1 = 0
    u64 _p2 = 0
    u64 _p3 = 0
    u64 _p4 = 0
    u64 _p5 = 0
    0
    if a < b { return 1 }
    return 0
}
```

Saved as `help2.mlr` — identical to `help.mlr` except one fewer bare
`0` statement, which moves `<` itself onto token 35.

<!-- fence: loop-import-split-main -->
```mlr
import "help.mlr"
fn main() {
    u64 i = 0
    loop {
        i = i + 1
        if i >= 3 { break }
    }
    println(i)
    exit(0)
}
```

Saved as `main.mlr`, alongside `help.mlr` and `help2.mlr`, then
compiled and run for real (`--arch=x86_64` passed explicitly — the
default output is a fat binary and can't be executed directly):

<!-- fence: loop-import-split -->
```sh
mlrc main.mlr --arch=x86_64 -o m_ir
mlrc main.mlr --arch=x86_64 --legacy -o m_legacy
sh -c 'test "$(./m_ir)" = 3'
sh -c 'test "$(./m_legacy)" = 0'
cp help2.mlr help.mlr
mlrc main.mlr --arch=x86_64 -o m_ir2
sh -c 'test "$(./m_ir2)" = 0'
```

With `help.mlr` staged, `m_ir` prints `3` and `m_legacy` prints `0` —
the same non-comparison fallback pattern as the single-file case, and
on its own not proof of anything about imports specifically. Then
`help.mlr` is overwritten with `help2.mlr`'s content — `main.mlr` is
never touched — and `main.mlr` is recompiled under the default backend
again: `m_ir2` prints `0`, not `3`. The default backend's own result
flips with nothing but the imported file's content changed, which is
only possible if importing really does prepend `help.mlr`'s (or, after
the overwrite, `help2.mlr`'s) tokens ahead of `main.mlr`'s own and
shift where index 35 lands.

Do not use `loop` for anything you depend on. `while 1 == 1 { ... }`
and `while true { ... }` are both parsed from real source text and are
unaffected by this — verified on all four configs — so prefer either of
those.

### defer

`defer { ... }` schedules a block to run at every exit from the
*enclosing function* — every `return`, the tuple-return forms, and the
implicit fall-through at the end of the body. Multiple defers in one
function run in LIFO order (last registered, first run):

<!-- fence: defer-lifo -->
```mlr
fn work() {
    defer { println(1) }
    defer { println(2) }
    println(0)
}

fn main() {
    work()
    exit(0)
}
```

Calling `work()` prints `0`, `2`, `1`. `defer` is function-scoped, not
block-scoped: one lexically inside an `if` body is still part of the
enclosing function's single defer stack, not tied to that block.

**"Not tied to that block" is stronger than it sounds — `defer` has no
runtime semantics of its own.** Registering one unconditionally
reserves its spot on the function's exit stack when the compiler lowers
that statement to IR — a fixed point during compilation, not the moment
the parser first sees it, and not tied to whether the surrounding
branch is ever taken or the surrounding loop iteration actually runs at
run time:

<!-- fence: defer-fires-in-untaken-branch -->
```mlr
fn work(u64 c) -> u64 {
    if c == 1 {
        defer { println(111) }
    }
    return 5
}

fn main() {
    println(work(0))
    exit(0)
}
```

`work(0)` never takes the `c == 1` branch, yet the `defer` still fires
before `work` returns — prints `111`, then `5`. The same cause means a
`defer` written inside a `for` loop registers/runs **once**, not once
per iteration, using whatever value the loop variable holds *after* the
loop ends rather than the value from any particular iteration:

<!-- fence: defer-fires-once-in-for-loop -->
```mlr
fn work() -> u64 {
    for i in 0..3 {
        defer { println(100 + i) }
    }
    return 999
}

fn main() {
    println(work())
    exit(0)
}
```

This `defer` sits inside a 3-iteration loop, textually, but it fires
once: `100 + i` where `i` is `3` (the post-loop value), not `0`, `1`, or
`2` — prints `103`, then `999`. Both of these are the same underlying
behavior: lowering a function body to IR visits each `defer` statement's
AST node exactly once, structurally, and pushes it onto the function's
exit stack at that point — during compilation, not at parse time — with
no regard for whether the block it's lexically inside actually ran, or
how many times.

There is also a hard capacity limit, unrelated to the hoisting bug
above: only the first **32** defers registered in one function actually
run. A 33rd or 34th is silently dropped — no error, no warning:

<!-- fence: defer-limit-32 -->
```mlr
fn work() {
    defer { println(1) }
    defer { println(2) }
    defer { println(3) }
    defer { println(4) }
    defer { println(5) }
    defer { println(6) }
    defer { println(7) }
    defer { println(8) }
    defer { println(9) }
    defer { println(10) }
    defer { println(11) }
    defer { println(12) }
    defer { println(13) }
    defer { println(14) }
    defer { println(15) }
    defer { println(16) }
    defer { println(17) }
    defer { println(18) }
    defer { println(19) }
    defer { println(20) }
    defer { println(21) }
    defer { println(22) }
    defer { println(23) }
    defer { println(24) }
    defer { println(25) }
    defer { println(26) }
    defer { println(27) }
    defer { println(28) }
    defer { println(29) }
    defer { println(30) }
    defer { println(31) }
    defer { println(32) }
    defer { println(33) }
    defer { println(34) }
    println(0)
}

fn main() {
    work()
    exit(0)
}
```

34 defers are registered; only the first 32 (LIFO: `32`, `31`, ..., `1`)
actually print. `33` and `34` never run and nothing reports that they
were dropped.

`exit(n)` bypasses every pending defer — it is a direct syscall, not a
`return`, so nothing scheduled by `defer` runs:

<!-- fence: defer-bypassed-by-exit -->
```mlr
fn work() {
    defer { println(1) }
    println(0)
    exit(0)
}

fn main() {
    work()
}
```

Calling `work()` prints only `0` — the `defer { println(1) }` never
fires. Defers do run at a tuple return, including the 3-tuple form:

<!-- fence: defer-tuple-return -->
```mlr
fn triple(u64 x) -> u64 {
    defer { println(999) }
    return (x, x * 2, x * 3)
}

fn main() {
    (u64 a, u64 b, u64 c) = triple(5)
    println(a)
    println(b)
    println(c)
    exit(0)
}
```

This prints `999`, `5`, `10`, `15` — the deferred block runs before
`triple` actually hands control back to the caller, and the destructured
values are unaffected by it.

`defer` needs the default IR backend. `--legacy` refuses it outright,
for every form above — there is no partial or silently-wrong behavior
here, unlike `loop` and `defer`'s own hoisting/32-limit footguns above:
it is a clean compile-time refusal,
``error: `defer` requires the IR backend (drop --legacy)``:

<!-- fence: defer-refused-on-legacy -->
```mlr
fn work() {
    defer { println(1) }
    defer { println(2) }
    println(0)
}

fn main() {
    work()
    exit(0)
}
```

### match

<!-- fence: match-basic -->
```mlr
match opcode {
    1 => { println("one") }
    2 => { println("two") }
    3 => { println("three") }
}
```

Arms are tested top-to-bottom. A pattern is an integer literal, a named
integer constant, a range, a comma-separated list, or `_` (all covered
below). If no arm matches and there is no `_` arm, the match is a
no-op — execution falls through to whatever follows the `match`
statement:

<!-- fence: match-noarm-noop -->
```mlr
u64 opcode = 99
match opcode {
    1 => { println("one") }
    2 => { println("two") }
}
println("after")
```

This prints only `after` — neither of the two arms matches `99`, and there
is no default arm here, so the `match` body simply does nothing.

`_` **is** a real default/catch-all arm — it fires whenever nothing
above it matched. A pattern can also be an inclusive or exclusive range
(`lo..=hi` / `lo..hi`), or a comma-separated list of alternatives that
matches if *any* of them does:

<!-- fence: match-wildcard-range-multi -->
```mlr
fn classify(u64 b) -> u64 {
    match b {
        0..=31     => { return 1 }
        32, 33, 34 => { return 2 }
        35..126    => { return 3 }
        _          => { return 9 }
    }
    return 0
}

fn main() {
    println(classify(10))
    println(classify(33))
    println(classify(50))
    println(classify(126))
    println(classify(200))
    exit(0)
}
```

This prints `1`, `2`, `3`, `9`, `9` — `33` hits the comma-list arm
before `35..126` is even tried, and `126` is excluded from `35..126`
because that range is exclusive, so (like `200`) it falls through to
`_`. Comma-separated multi-value arms work on both backends;
**range patterns need the default IR backend** — `--legacy` refuses
them outright, `_` and comma-separated arms unaffected:

<!-- fence: match-range-refused-on-legacy -->
```mlr
fn classify(u64 b) -> u64 {
    match b {
        0..=31     => { return 1 }
        32, 33, 34 => { return 2 }
        35..126    => { return 3 }
        _          => { return 9 }
    }
    return 0
}

fn main() {
    println(classify(10))
    exit(0)
}
```

`match` is a statement only here — there is no `match`-as-expression
form (a `match` cannot appear on the right-hand side of an assignment)
and no bare-statement arm body (every arm's body must be a `{ ... }`
block, even for one statement).

### return

<!-- fence: fn-return-forms -->
```mlr
fn get_value() -> u64 {
    return 42
}

fn do_thing() {
    return    // void return — also fine to just fall off the end
}
```

---

## 6. Functions

<!-- fence: fn-signature-template -->
```mlr
fn name(TYPE param1, TYPE param2) -> RETURN_TYPE {
    // body
    return value
}
```

The return type after `->` is optional; omitting it means the function
returns void. Parameters are `TYPE name` — type first.

<!-- fence: fn-add-greet -->
```mlr
fn add(u64 a, u64 b) -> u64 {
    return a + b
}

fn greet(u64 name) {
    print("Hello, ")
    print_str(name)
    println("!")
}
```

Recursion and mutual recursion work — function order within a file doesn't
matter.

### Calling functions

<!-- fence: fn-call-add-greet -->
```mlr
u64 r = add(2, 3)
greet("world")
```

6 arguments can be passed in integer registers on x86_64 — the same six
registers even when targeting Windows: this compiler does not implement
the real Windows x64 ABI's 4-register convention for MLRift-to-MLRift
calls, it always uses the SysV set. arm64 has 8 integer argument
registers (AAPCS64). Either way, a function with more arguments than
that passes the overflow on the stack, up to a total of 64 arguments:

<!-- fence: ten-arg-overflow -->
```mlr
fn f(u64 a, u64 b, u64 c, u64 d, u64 e, u64 g, u64 h, u64 i, u64 j, u64 k) -> u64 {
    return a + b*2 + c*3 + d*4 + e*5 + g*6 + h*7 + i*8 + j*9 + k*10
}

fn main() {
    println(f(1, 1, 1, 1, 1, 1, 1, 1, 1, 1))   // 55
    exit(0)
}
```

10 arguments cross both thresholds (6 on x86_64, 8 on arm64) in one
program, and the stack-overflow path computes the right answer on
every architecture and backend — pinned separately under `--legacy`
since it's the identical source, not a different program:

<!-- fence: ten-arg-overflow-legacy -->
```mlr
fn f(u64 a, u64 b, u64 c, u64 d, u64 e, u64 g, u64 h, u64 i, u64 j, u64 k) -> u64 {
    return a + b*2 + c*3 + d*4 + e*5 + g*6 + h*7 + i*8 + j*9 + k*10
}

fn main() {
    println(f(1, 1, 1, 1, 1, 1, 1, 1, 1, 1))   // 55
    exit(0)
}
```

The stack-overflow path has its own ceiling: a real call refuses more
than 64 total arguments. A recursive 65-argument function (recursion
blocks inlining, so this is a genuine call, not a substitution) is
refused, with the real error `too many call arguments (max 64)`,
identically on every config:

<!-- fence: call-args-65-refused -->
```mlr
fn f(u64 a0, u64 a1, u64 a2, u64 a3, u64 a4, u64 a5, u64 a6, u64 a7, u64 a8, u64 a9, u64 a10, u64 a11, u64 a12, u64 a13, u64 a14, u64 a15, u64 a16, u64 a17, u64 a18, u64 a19, u64 a20, u64 a21, u64 a22, u64 a23, u64 a24, u64 a25, u64 a26, u64 a27, u64 a28, u64 a29, u64 a30, u64 a31, u64 a32, u64 a33, u64 a34, u64 a35, u64 a36, u64 a37, u64 a38, u64 a39, u64 a40, u64 a41, u64 a42, u64 a43, u64 a44, u64 a45, u64 a46, u64 a47, u64 a48, u64 a49, u64 a50, u64 a51, u64 a52, u64 a53, u64 a54, u64 a55, u64 a56, u64 a57, u64 a58, u64 a59, u64 a60, u64 a61, u64 a62, u64 a63, u64 a64) -> u64 {
    if a0 > 0 { return f(a0 - 1, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15, a16, a17, a18, a19, a20, a21, a22, a23, a24, a25, a26, a27, a28, a29, a30, a31, a32, a33, a34, a35, a36, a37, a38, a39, a40, a41, a42, a43, a44, a45, a46, a47, a48, a49, a50, a51, a52, a53, a54, a55, a56, a57, a58, a59, a60, a61, a62, a63, a64) }
    return a0 + a1 + a2 + a3 + a4 + a5 + a6 + a7 + a8 + a9 + a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18 + a19 + a20 + a21 + a22 + a23 + a24 + a25 + a26 + a27 + a28 + a29 + a30 + a31 + a32 + a33 + a34 + a35 + a36 + a37 + a38 + a39 + a40 + a41 + a42 + a43 + a44 + a45 + a46 + a47 + a48 + a49 + a50 + a51 + a52 + a53 + a54 + a55 + a56 + a57 + a58 + a59 + a60 + a61 + a62 + a63 + a64
}

fn main() {
    println(f(1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1))
    exit(0)
}
```

**This ceiling is silently skipped when the call gets inlined.** A
non-recursive 65-argument function, called exactly once with a body
trivial enough to be inlined, compiles clean and prints `65` — over
the documented ceiling, because the call is inlined away before the
argument-count check would ever see it. Same inlining boundary the
returns and struct-argument sections above keep running into:

<!-- fence: call-args-65-inlined-bypasses-ceiling -->
```mlr
fn g(u64 a0, u64 a1, u64 a2, u64 a3, u64 a4, u64 a5, u64 a6, u64 a7, u64 a8, u64 a9, u64 a10, u64 a11, u64 a12, u64 a13, u64 a14, u64 a15, u64 a16, u64 a17, u64 a18, u64 a19, u64 a20, u64 a21, u64 a22, u64 a23, u64 a24, u64 a25, u64 a26, u64 a27, u64 a28, u64 a29, u64 a30, u64 a31, u64 a32, u64 a33, u64 a34, u64 a35, u64 a36, u64 a37, u64 a38, u64 a39, u64 a40, u64 a41, u64 a42, u64 a43, u64 a44, u64 a45, u64 a46, u64 a47, u64 a48, u64 a49, u64 a50, u64 a51, u64 a52, u64 a53, u64 a54, u64 a55, u64 a56, u64 a57, u64 a58, u64 a59, u64 a60, u64 a61, u64 a62, u64 a63, u64 a64) -> u64 {
    return a0 + a1 + a2 + a3 + a4 + a5 + a6 + a7 + a8 + a9 + a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18 + a19 + a20 + a21 + a22 + a23 + a24 + a25 + a26 + a27 + a28 + a29 + a30 + a31 + a32 + a33 + a34 + a35 + a36 + a37 + a38 + a39 + a40 + a41 + a42 + a43 + a44 + a45 + a46 + a47 + a48 + a49 + a50 + a51 + a52 + a53 + a54 + a55 + a56 + a57 + a58 + a59 + a60 + a61 + a62 + a63 + a64
}

fn main() {
    println(g(1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1))
    exit(0)
}
```

The same program either compiles or doesn't depending on
something as fragile as whether its one call site happens to get
inlined, and there is no way for a reader to predict which side of
that line a given function falls on. No
workaround beyond not relying on argument counts anywhere near the
ceiling.

### Type parameters (generics)

A function may declare type parameters with `<T>` or `<T, U>`:

<!-- fence: generic-max-t -->
```mlr
fn max_t<T>(T a, T b) -> T {
    if a > b { return a }
    return b
}

fn main() {
    exit(max_t(3, 42))   // 42
}
```

Type parameters are **syntactic only** in the current implementation:
every scalar is a 64-bit slot, so `T` is effectively `u64` at codegen
time. There is no monomorphization and no type checking across
instantiations — `max_t(3, 42)` and `max_t(struct_ptr_a, struct_ptr_b)`
compile to the same machine code. Use the syntax when it makes the
caller clearer; don't rely on it for type safety.

### 2-tuple and 3-tuple return and destructure

A function can return a pair or a triple of values, and the caller
can destructure them in one statement. Two elements or three both
work; four is a parse error at the `return (...)` expression itself
(`expected ')', got ','`) — use a struct (or an out-pointer parameter)
past that.

<!-- fence: divmod-tuple -->
```mlr
fn divmod(u64 x, u64 y) -> u64 {
    return (x / y, x % y)
}

fn main() {
    (u64 q, u64 r) = divmod(17, 5)
    println(q)    // 3
    println(r)    // 2
    exit(0)
}
```

<!-- fence: triple-return-destructure -->
```mlr
fn div3(u64 x, u64 y, u64 z) -> u64 {
    return (x, y, z)
}

fn main() {
    (u64 a, u64 b, u64 c) = div3(7, 8, 9)
    println(a)
    println(b)
    println(c)
    exit(0)
}
```

Runtime convention: on x86_64, first value in `rax`, second in `rdx`,
third (if present) in `r8` — all caller-saved on the SysV ABI, so later
values flow through the epilogue untouched. On arm64 (AAPCS64), first
in `x0`, second in `x1`, third (if present) in `x2`.

The 3-tuple example above was compiled and run under both
architectures to confirm the values themselves come back right; it
does not by itself prove which physical register carries which value
in the machine code (that part is a description of the calling
convention, not something a program's stdout can show).

The function's declared return type stays scalar (`-> u64` above) —
the tuple shape lives entirely in the `return (a, b)` / `return (a,
b, c)` expression and the `(T1 a, T2 b) = call(…)` / `(T1 a, T2 b, T3
c) = call(…)` destructure. If you `return (a, b)` or `return (a, b,
c)` from a function but only call it as a scalar expression, you get
the first value and the rest are silently discarded. Calling a
scalar-returning function as a destructure picks up whatever the
callee happened to leave in the second/third return register —
likely garbage. There is no arity check at all: a 3-element
destructure against a 2-tuple-returning function compiles clean and
the first two elements come back correct, the third silently
whatever was already in that register:

<!-- fence: tuple-arity-mismatch -->
```mlr
fn pair(u64 a, u64 b) -> u64 {
    return (a, b)
}

fn main() {
    (u64 a, u64 b, u64 c) = pair(7, 8)
    println(a)
    println(b)
    exit(0)
}
```

(`c` is deliberately never printed — its value is whatever the second
return register held, not a defined one; the point pinned here is
that `a` and `b` still come back correct, on every config, not what
`c` happens to be — pinned again under `--legacy`, identical source:)

<!-- fence: tuple-arity-mismatch-legacy -->
```mlr
fn pair(u64 a, u64 b) -> u64 {
    return (a, b)
}

fn main() {
    (u64 a, u64 b, u64 c) = pair(7, 8)
    println(a)
    println(b)
    exit(0)
}
```

Destructuring is only recognised at statement position. Every element
type keyword is *accepted* syntactically, including `f64`/`f32` — but
a float-typed destructure target is not actually treated as a float:
it copies the raw 64-bit pattern with no float tagging, so it prints
like an integer, not like a float:

<!-- fence: destructure-f64-not-really-float -->
```mlr
fn t(u64 a) -> u64 {
    return (a, a + 1, a + 2)
}

fn main() {
    f64 normal = 1.0
    println(normal)             // 1.000000 -- a real float
    (f64 x, u64 y, u64 z) = t(1)
    println(x)                  // 1 -- NOT 1.000000: no float tagging happened
    exit(0)
}
```

This is IR-backend-only by necessity — `--legacy` refuses to print any
float at all (a pre-existing, unrelated restriction; see §15), so the
same comparison can't be shown under `--legacy`. What *is* true on
every config: the raw bit pattern really is untouched, not converted
or reinterpreted —

<!-- fence: destructure-f64-bits-untouched -->
```mlr
fn t(u64 a) -> u64 {
    return (a, a + 1, a + 2)
}

fn main() {
    (f64 x, u64 y, u64 z) = t(1)
    u64 xbits = x
    if xbits == 1 { println(1) } else { println(0) }
    println(z)
    exit(0)
}
```

— `x`'s bits are exactly the integer `1`, not `f64_to_int`-converted
and not IEEE-754-reinterpreted; declaring `f64` here changes nothing
about what actually moves. Identical on every config, pinned again
under `--legacy`:

<!-- fence: destructure-f64-bits-untouched-legacy -->
```mlr
fn t(u64 a) -> u64 {
    return (a, a + 1, a + 2)
}

fn main() {
    (f64 x, u64 y, u64 z) = t(1)
    u64 xbits = x
    if xbits == 1 { println(1) } else { println(0) }
    println(z)
    exit(0)
}
```

You can't destructure a struct field or an element of a literal
tuple; the RHS must be an expression whose tail evaluates into the
matching return registers — in practice, a call to a tuple-returning
function. A fourth element is refused on both sides:

<!-- fence: quad-return-refused -->
```mlr
fn q(u64 a) -> u64 {
    return (a, a, a, a)
}

fn main() {
    println(q(1))
    exit(0)
}
```

<!-- fence: quad-destructure-refused -->
```mlr
fn t(u64 a) -> u64 {
    return (a, a + 1, a + 2)
}

fn main() {
    (u64 w, u64 x, u64 y, u64 z) = t(1)
    println(w)
    exit(0)
}
```

Both are parse errors, on every config, not a silent truncation — the
second one fails even though its RHS is a legal 3-tuple return;
having a fourth name on the left is enough by itself.

### Struct parameters, returns, and the pointers they carry

Several footguns fall out of struct passing being pointer-based, with
no address-of operator to reason about it explicitly, and with the
default (IR) and `--legacy` backends disagreeing about what a struct
variable's storage even is (next section). This section is IR-backend
behaviour except where a `--legacy` difference is called out by name
and pinned separately — several of the `--legacy` differences are
outright crashes, not just different numbers.

**For a call that survives as a real call, a struct-typed argument is
copied because of the argument's own type, not the parameter's
declared type.** The caller allocates a fresh copy and passes a
pointer to *that* whenever the expression being passed is itself a
struct variable, regardless of whether the callee's parameter is
declared as that struct type or as a plain `u64` — with one
qualification, the same one the returns section further down covers
in depth: a callee trivial enough to be inlined has no real call left
for this to apply to, on either backend, so "copied" is not an
unconditional promise. A one-line `u64` wrapper that just hands its
parameter back shows the original pointer, not a copy, even where the
struct-typed argument would otherwise be copied:

<!-- fence: struct-arg-inlined-bypasses-copy -->
```mlr
struct Point { u64 x  u64 y }

fn show(u64 p) -> u64 {
    return p
}

fn main() {
    Point a
    a.x = 1234
    a.y = 5678
    u64 ra = a
    u64 r = show(a)
    if r == ra { println(1) } else { println(0) }
    exit(0)
}
```

`1` on the default backend, both architectures — pinned again under
`--legacy`, identical source:

<!-- fence: struct-arg-inlined-bypasses-copy-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn show(u64 p) -> u64 {
    return p
}

fn main() {
    Point a
    a.x = 1234
    a.y = 5678
    u64 ra = a
    u64 r = show(a)
    if r == ra { println(1) } else { println(0) }
    exit(0)
}
```

`1` there too — inlining removes the call
boundary itself, so neither the default backend's copy-in nor
`--legacy`'s crash-prone field-reinterpretation (below) ever runs.
With that qualification stated, here is the ordinary, non-inlined
case:

<!-- fence: struct-param-by-copy -->
```mlr
struct Point { u64 x  u64 y }

fn inner_addr(Point p) -> u64 {
    u64 addr = p
    return addr
}

fn main() {
    Point a
    a.x = 111
    a.y = 222
    u64 addr_a = a
    u64 addr_inside = inner_addr(a)
    if addr_a == addr_inside { println(1) } else { println(0) }
    exit(0)
}
```

Always `0` under the default backend — the parameter is a distinct
allocation from `a`. The parameter here is declared `Point p`, but
the same copy fires even when the parameter is declared a plain
`u64`:

<!-- fence: struct-arg-u64-param-copy-ir -->
```mlr
struct Point { u64 x  u64 y }

fn poke(u64 p) {
    store64(p, 77)
}

fn main() {
    Point a
    a.x = 1
    poke(a)
    println(a.x)   // 1 -- poke wrote into a copy, a itself is untouched
    exit(0)
}
```

**Under `--legacy`, the identical source segfaults instead**, on both
architectures. `--legacy` does not copy-and-pass-a-pointer for a
struct argument landing in a `u64` parameter at all — it evaluates the
struct expression as a plain value (the raw content of its first
field) and passes *that*, so `poke`'s `store64(p, 77)` writes to
whatever address `a.x` happens to hold as a number (here, `1`) and
faults:

<!-- fence: struct-arg-u64-param-crash-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn poke(u64 p) {
    store64(p, 77)
}

fn main() {
    Point a
    a.x = 1
    poke(a)
    println(a.x)
    exit(0)
}
```

Reproducible crash, both architectures under `--legacy`: the process
dies to `SIGSEGV` before printing anything. The safe, backend-portable
way to pass a struct's address into a `u64` parameter is to convert it
yourself first, as a separate statement, so both backends see a plain
`u64` argument instead of a struct-typed one:

<!-- fence: struct-arg-u64-param-workaround -->
```mlr
struct Point { u64 x  u64 y }

fn poke(u64 p) {
    store64(p, 77)
}

fn main() {
    Point a
    a.x = 1
    u64 raw = a          // convert first, as its own statement
    poke(raw)             // now a plain u64 argument, safe on both backends
    println(a.x)          // 77
    exit(0)
}
```

Pinned again under `--legacy`, identical source, confirming the
workaround really does fix the crash there too, not just avoid it on
the default backend:

<!-- fence: struct-arg-u64-param-workaround-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn poke(u64 p) {
    store64(p, 77)
}

fn main() {
    Point a
    a.x = 1
    u64 raw = a
    poke(raw)
    println(a.x)          // 77
    exit(0)
}
```

A struct sourced from `alloc()` rather than a bare declaration is
copied on a call the same way — the source of the pointer doesn't
matter, only that the argument expression denotes a struct:

<!-- fence: struct-alloc-arg-also-copied -->
```mlr
struct Point { u64 x  u64 y }

fn poke_struct(Point p) {
    p.x = 77
}

fn main() {
    Point h = alloc(16)
    h.x = 1
    poke_struct(h)
    println(h.x)   // 1 -- still a copy, alloc() vs a bare local makes no difference
    exit(0)
}
```

**The one exception is a method receiver**: `self` is passed by
reference (the same call lowering skips the copy when the callee is a
method and the argument is the receiver), so a method genuinely can
mutate the caller's struct through `self`, on every config:

<!-- fence: method-self-by-reference -->
```mlr
struct Point { u64 x  u64 y }

fn Point.bump(Point self) {
    self.x = self.x + 1
}

fn main() {
    Point a
    a.x = 10
    a.bump()
    println(a.x)   // 11 — self aliased the caller's struct
    exit(0)
}
```

Pinned again under `--legacy`, identical source:

<!-- fence: method-self-by-reference-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn Point.bump(Point self) {
    self.x = self.x + 1
}

fn main() {
    Point a
    a.x = 10
    a.bump()
    println(a.x)   // 11 — self aliased the caller's struct
    exit(0)
}
```

**Assigning a struct-by-value call's result to an already-declared
variable can segfault under `--legacy`** — a separate crash from the
one above, on the default backend's own well-behaved struct-typed
parameter. The simplest case, a plain `s = get(a)` with no binary
operator anywhere, already segfaults:

<!-- fence: struct-call-existing-var-assign-crash-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn main() {
    Point a
    a.x = 1
    u64 s = 0
    s = get(a)
    println(s)
    exit(0)
}
```

— reproducible crash, both architectures under `--legacy`, empty
stdout (the process dies before printing anything).

**There is no known general rule for exactly when this crashes** — it
is not simply "used as a binary operand", and not simply "the struct
call is the last subexpression evaluated"; measured counterexamples
against both ideas follow. This section states only what was directly
measured, as two sets of examples, not a rule. `f`/`f2` below are
ordinary recursive functions with nothing struct-related about their
own parameters — included specifically to rule out "the compiler
happened to inline this one away" as an explanation, and because
nesting a struct-by-value call inside another call's arguments turns
out to matter on its own, independent of arithmetic.

**Confirmed crashing under `--legacy`, both architectures, empty
stdout, every one of these:**

<!-- fence: struct-call-nested-call-crash-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn f(u64 v) -> u64 {
    if v > 1000 { return f(v - 1) }
    return v + 10
}

fn main() {
    Point a
    a.x = 1
    u64 s = 0
    s = f(get(a))
    println(s)
    exit(0)
}
```

<!-- fence: struct-call-nested-call-arg-first-crash-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn f2(u64 v, u64 w) -> u64 {
    if v > 1000 { return f2(v - 1, w) }
    return v + w
}

fn main() {
    Point a
    a.x = 1
    u64 s = 0
    s = f2(get(a), 5)
    println(s)
    exit(0)
}
```

<!-- fence: struct-call-nested-call-arg-second-crash-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn f2(u64 v, u64 w) -> u64 {
    if v > 1000 { return f2(v - 1, w) }
    return v + w
}

fn main() {
    Point a
    a.x = 1
    u64 s = 0
    s = f2(5, get(a))
    println(s)
    exit(0)
}
```

<!-- fence: struct-call-two-calls-crash-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn main() {
    Point a
    a.x = 1
    u64 s = 0
    s = get(a) + get(a)
    println(s)
    exit(0)
}
```

<!-- fence: struct-call-subtract-crash-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn main() {
    Point a
    a.x = 1
    u64 s = 0
    s = 0 - get(a)
    println(s)
    exit(0)
}
```

<!-- fence: struct-call-parens-crash-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn main() {
    Point a
    a.x = 1
    u64 s = 0
    s = (get(a))
    println(s)
    exit(0)
}
```

**Confirmed safe under `--legacy`, both architectures, every one of
these:**

<!-- fence: struct-call-mul-ok-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn main() {
    Point a
    a.x = 1
    u64 s = 0
    s = get(a) * 1
    println(s)
    exit(0)
}
```

<!-- fence: struct-call-eq-ok-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn main() {
    Point a
    a.x = 1
    u64 s = 0
    s = get(a) == 1
    println(s)
    exit(0)
}
```

<!-- fence: struct-call-if-eq-ok-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn main() {
    Point a
    a.x = 1
    if get(a) == 1 { println(1) } else { println(0) }
    exit(0)
}
```

<!-- fence: struct-call-if-var-eq-ok-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn main() {
    Point a
    a.x = 1
    u64 s = 1
    if s == get(a) { println(1) } else { println(0) }
    exit(0)
}
```

<!-- fence: struct-call-while-ok-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn main() {
    Point a
    a.x = 1
    while get(a) == 0 {
        a.x = 1
    }
    println(a.x)
    exit(0)
}
```

<!-- fence: struct-call-arr-store-ok-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn main() {
    Point a
    a.x = 1
    u64[2] arr
    arr[0] = get(a)
    println(arr[0])
    exit(0)
}
```

<!-- fence: struct-call-field-store-ok-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn main() {
    Point a
    a.x = 1
    Point b
    b.x = get(a)
    println(b.x)
    exit(0)
}
```

**Swapping operand order can flip the result, on the identical
expression shape** — `get(a) * 1` is safe (shown above), but
`1 * get(a)`, the same multiplication with the operands reversed, is
not:

<!-- fence: struct-call-mul-reversed-crash-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn main() {
    Point a
    a.x = 1
    u64 s = 0
    s = 1 * get(a)
    println(s)
    exit(0)
}
```

Crashes, both architectures under `--legacy`, empty stdout — the exact
mirror of `struct-call-mul-ok-legacy` above, operands reversed, nothing
else different. Do not read anything into which operator is used, or
into which of the safe/crashing examples above happen to share an
operator: operand order alone is enough to move a given expression
from one list to the other.

**The crash also occurs when a struct-by-value call is nested inside
another call's arguments, in any argument position** — both
`f2(get(a), 5)` (struct call first) and `f2(5, get(a))` (struct call
second) crash, shown above.

**Wrapping the nested call in a fresh declaration does not help.** A
declaration initializer is *not* always safe regardless of what it
contains: `u64 t = f(get(a))` crashes exactly like the assignment
form, even though `t` is a brand new variable declared for the first
time right there:

<!-- fence: struct-call-decl-nested-crash-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn f(u64 v) -> u64 {
    if v > 1000 { return f(v - 1) }
    return v + 10
}

fn main() {
    Point a
    a.x = 1
    u64 t = f(get(a))
    println(t)
    exit(0)
}
```

<!-- fence: struct-call-decl-nested-arg-crash-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn f2(u64 v, u64 w) -> u64 {
    if v > 1000 { return f2(v - 1, w) }
    return v + w
}

fn main() {
    Point a
    a.x = 1
    u64 t = f2(5, get(a))
    println(t)
    exit(0)
}
```

Both reproducible crashes, both architectures under `--legacy`, empty
stdout. **"Use a fresh declaration" is therefore not itself the fix —
only binding the struct-by-value call *directly*, with nothing else on
that line, is measured safe:**

<!-- fence: struct-call-bind-first-ok -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn f(u64 v) -> u64 {
    if v > 1000 { return f(v - 1) }
    return v + 10
}

fn main() {
    Point a
    a.x = 1
    u64 g1 = get(a)
    u64 t = f(g1)
    println(t)
    exit(0)
}
```

<!-- fence: struct-call-bind-first-ok-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn f(u64 v) -> u64 {
    if v > 1000 { return f(v - 1) }
    return v + 10
}

fn main() {
    Point a
    a.x = 1
    u64 g1 = get(a)
    u64 t = f(g1)
    println(t)
    exit(0)
}
```

`11` on every config, including `--legacy`, both architectures —
identical to `struct-call-decl-nested-crash-legacy` above except that
`get(a)` is bound to its own variable (`g1`) on its own line first,
and `f` is then called on `g1` instead of on `get(a)` directly.

The same bind-first pattern is safe when the bound scalar is later
used in arithmetic on an existing variable, not just as another
call's argument:

<!-- fence: struct-call-decl-init-ok -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn main() {
    Point a
    a.x = 1
    u64 s = 0
    u64 t = get(a)
    s = s + t
    println(s)     // 1
    exit(0)
}
```

<!-- fence: struct-call-decl-init-ok-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn get(Point p) -> u64 {
    return p.x
}

fn main() {
    Point a
    a.x = 1
    u64 s = 0
    u64 t = get(a)
    s = s + t
    println(s)     // 1
    exit(0)
}
```

**The one pattern measured safe everywhere, and the only advice this
section gives: bind every struct-by-value call to its own freshly
declared variable, alone on its own line, with nothing else in that
declaration's initializer — then use only the resulting scalar
afterward.** Never write a struct-by-value call as a sub-expression of
anything else — not an assignment to an existing variable, not another
call's argument, not even a fresh declaration's initializer — under
`--legacy`. This is narrower than "declarations are safe": a
declaration is only safe when the struct-by-value call is the entire
initializer and nothing wraps it.

**On the default backend, whether `return p` hands back the caller's
own pointer or a copy depends on inlining, not on how the caller
captures the result.** `return` itself never copies on the default
backend, for any type — the same `return p` statement, unchanged,
returns two different things depending on whether the compiler
inlines the function it's in. (`--legacy` is different again, and adds
its own case where returning a struct-typed expression directly *does*
end up at a different address than returning an already-scalar local
— covered on its own further down, since it is a distinct mechanism
from this one, not the same rule extended.)

<!-- fence: struct-return-inlining-dependent -->
```mlr
struct Point { u64 x  u64 y }

fn ret_direct(Point p) -> u64 {
    return p
}

fn ret_local(Point p) -> u64 {
    u64 q = p
    return q
}

fn ret_direct_ni(Point p, u64 n) -> u64 {
    if n > 0 { return ret_direct_ni(p, n - 1) }
    return p
}

fn main() {
    Point a
    u64 ra = a
    u64 r1 = ret_direct(a)
    u64 r2 = ret_local(a)
    u64 r3 = ret_direct_ni(a, 1)
    if r1 == ra { println(1) } else { println(0) }
    if r2 == ra { println(1) } else { println(0) }
    if r3 == ra { println(1) } else { println(0) }
    exit(0)
}
```

Prints `1`/`0`/`0`, on every config — pinned again under `--legacy`,
identical source:

<!-- fence: struct-return-inlining-dependent-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn ret_direct(Point p) -> u64 {
    return p
}

fn ret_local(Point p) -> u64 {
    u64 q = p
    return q
}

fn ret_direct_ni(Point p, u64 n) -> u64 {
    if n > 0 { return ret_direct_ni(p, n - 1) }
    return p
}

fn main() {
    Point a
    u64 ra = a
    u64 r1 = ret_direct(a)
    u64 r2 = ret_local(a)
    u64 r3 = ret_direct_ni(a, 1)
    if r1 == ra { println(1) } else { println(0) }
    if r2 == ra { println(1) } else { println(0) }
    if r3 == ra { println(1) } else { println(0) }
    exit(0)
}
```

`ret_direct` is a trivial
one-statement wrapper and gets inlined into `main` — once inlined,
there is no real call left to copy an argument for, so `p` *is* `a`,
and `r1` comes back equal to `ra`, the caller's own pointer.
`ret_local` (an extra local in between) and `ret_direct_ni` (blocked
from inlining by its own recursion) both go through a real call, and
both come back at a different address than `ra` — the ordinary
struct-parameter copy from the previous section. **The `u64 q = p`
step in `ret_local` makes no difference by itself** — `ret_direct_ni`
proves that: it does the bare `return p`, no intermediate local at
all, and still returns a copy, because it isn't inlined. Whether a
given call gets inlined is not something this document can promise
either way for an arbitrary function; treat "is this a copy or the
original?" as **undecidable from the source alone** once a trivial
wrapper is involved, and don't rely on either outcome.

**`--legacy` adds a third possibility on top of that.** Returning a
struct-typed *expression* directly (`return p`, where `p` is the
struct-typed parameter itself) comes back at a third address under
`--legacy` — different from both the original and the internal
parameter copy. Returning an already-scalar local instead (`u64 q =
p; return q`) does not show this. This split is **not** about the
function's own declared return type — both functions below are
declared `-> u64`, so the caller captures both results into a plain
`u64` either way, and they still diverge:

<!-- fence: struct-return-legacy-third-address-ir -->
```mlr
struct Point { u64 x  u64 y }

static u64 seen = 0

fn rs(Point p) -> u64 {
    u64 q = p
    seen = q
    return p
}

fn ru(Point p) -> u64 {
    u64 q = p
    seen = q
    return q
}

fn main() {
    Point a
    a.x = 111
    u64 r2 = rs(a)
    u64 s2 = seen
    u64 r3 = ru(a)
    u64 s3 = seen
    if r2 == s2 { println(1) } else { println(0) }
    if r3 == s3 { println(1) } else { println(0) }
    exit(0)
}
```

Under the default backend this prints `1`/`1`: capturing either
function's result lines up exactly with the address `seen` recorded
from inside the callee. Under `--legacy` the identical source prints
`0`/`1`:

<!-- fence: struct-return-legacy-third-address-legacy -->
```mlr
struct Point { u64 x  u64 y }

static u64 seen = 0

fn rs(Point p) -> u64 {
    u64 q = p
    seen = q
    return p
}

fn ru(Point p) -> u64 {
    u64 q = p
    seen = q
    return q
}

fn main() {
    Point a
    a.x = 111
    u64 r2 = rs(a)
    u64 s2 = seen
    u64 r3 = ru(a)
    u64 s3 = seen
    if r2 == s2 { println(1) } else { println(0) }
    if r3 == s3 { println(1) } else { println(0) }
    exit(0)
}
```

`ru` (`return q`, an already-scalar local) still lines up under
`--legacy`; `rs` (`return p`, the struct-typed parameter directly)
does not, even though both are declared `-> u64` — proving the
declared return type is not the factor. `r2` lands at a third address
that is neither `seen`'s nor the original `a`'s. This is only measured
for a `u64`-typed capture at the call site (`u64 r2 = rs(a)`); a
struct-typed capture (`Point r2 = rs(a)`) would itself be a type
mismatch against `rs`'s declared `-> u64` signature here, so a
genuine like-for-like comparison would need a separate
`-> Point`-declared function — not tested here, and whether it shows
the same split is not claimed either way.

**There is no address-of operator.** `&x` is not unary "address of"
here — `&` is only the binary bitwise-AND operator (§4), so `u64 p =
&x` is a parse error, not a way to take a local's address:

<!-- fence: addrof-operator-refused -->
```mlr
fn main() {
    u64 x = 5
    u64 p = &x
    println(p)
    exit(0)
}
```

The only way to read a struct's underlying pointer is the trick used
throughout this section: assign the struct-typed value into a plain
`u64` variable — keeping in mind that doing so as a bare call argument
(rather than as its own statement first) is exactly the `--legacy`
crash shown above.

### Struct locals leak on the default backend

Every struct-typed local without an initializer, every struct literal,
and every struct-argument copy is a fresh allocation that the default
backend never frees — there is no exception for a value that goes out
of scope. A tight loop shows this directly: three iterations produce
three distinct addresses, never the same one twice:

<!-- fence: struct-locals-no-reuse-ir -->
```mlr
struct Point { u64 x  u64 y }

fn main() {
    u64 a0 = 0
    u64 a1 = 0
    u64 a2 = 0
    u64 i = 0
    while i < 3 {
        Point p
        u64 addr = p
        if i == 0 { a0 = addr }
        if i == 1 { a1 = addr }
        if i == 2 { a2 = addr }
        i = i + 1
    }
    u64 all_distinct = 1
    if a0 == a1 { all_distinct = 0 }
    if a1 == a2 { all_distinct = 0 }
    if a0 == a2 { all_distinct = 0 }
    println(all_distinct)
    exit(0)
}
```

`1` under the default backend on both architectures: three iterations,
three addresses, none reused. `--legacy` reuses the same real stack
slot every iteration (next section), so the identical source prints
`0` there — pinned as its own row rather than claimed in prose:

<!-- fence: struct-locals-reused-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn main() {
    u64 a0 = 0
    u64 a1 = 0
    u64 a2 = 0
    u64 i = 0
    while i < 3 {
        Point p
        u64 addr = p
        if i == 0 { a0 = addr }
        if i == 1 { a1 = addr }
        if i == 2 { a2 = addr }
        i = i + 1
    }
    u64 all_distinct = 1
    if a0 == a1 { all_distinct = 0 }
    if a1 == a2 { all_distinct = 0 }
    if a0 == a2 { all_distinct = 0 }
    println(all_distinct)
    exit(0)
}
```

This is not a bounded, cosmetic effect. A 100,000-iteration loop
declaring one `Point` local per iteration reaches about 400 MB of
resident memory on the default backend before exiting cleanly. The
same iteration count passing a struct argument into a real call, and
a recursive version declaring a struct local at each of 100,000 total
stack frames, both reach essentially the same ~400 MB — the source
doesn't matter, only that a struct's storage was ever created. A
100,000-iteration loop built from struct *literals* instead reaches
roughly double that, ~800 MB, because each literal is one allocation
on its own plus a second one when it's copied into its named variable
(`Point q = Point { ... }` allocates once for the literal expression,
then again for `q` itself). A 1,000,000-iteration version of the
plain-declaration loop, run under a 2 GB address-space cap, crashes
with `SIGSEGV` partway through, having reached just under the cap.
`--legacy`'s equivalent loop (a genuine stack slot, reused every
iteration per the previous fence) stays flat. **A function that
declares struct locals, takes struct arguments, or builds struct
literals inside a loop or a deep recursion will eventually exhaust
memory and crash on the default backend** — this is not "no
correctness effect for ordinary use," it is a real ceiling a
long-running program can hit.

### Array parameters don't exist — pass a base pointer or a slice

`fn f(u64[3] arr)` does not parse; there is no array-parameter
syntax at all, on any element type or size. The parser rejects it
immediately at the `[`, not at some later point in the signature:

<!-- fence: array-param-refused -->
```mlr
fn f(u64[3] arr) -> u64 {
    return arr[0]
}

fn main() {
    u64[3] a
    a[0] = 5
    println(f(a))
    exit(0)
}
```

Two real workarounds exist. The first: declare the parameter as a
plain `u64` and pass the array variable itself. **Unlike a struct
variable** (previous section — passing a struct into a `u64`
parameter copies it on the default backend and segfaults under
`--legacy`), an array variable's value really is just its base
pointer with no special handling on either side, so it decays safely
on every config; index with `load8`/`load16`/`load32`/`load64` and
manual offset arithmetic:

<!-- fence: array-param-base-pointer-workaround -->
```mlr
fn sum3(u64 arr_ptr) -> u64 {
    return load64(arr_ptr) + load64(arr_ptr + 8) + load64(arr_ptr + 16)
}

fn main() {
    u64[3] a
    a[0] = 5
    a[1] = 7
    a[2] = 9
    println(sum3(a))
    exit(0)
}
```

Pinned again under `--legacy`, identical source:

<!-- fence: array-param-base-pointer-workaround-legacy -->
```mlr
fn sum3(u64 arr_ptr) -> u64 {
    return load64(arr_ptr) + load64(arr_ptr + 8) + load64(arr_ptr + 16)
}

fn main() {
    u64[3] a
    a[0] = 5
    a[1] = 7
    a[2] = 9
    println(sum3(a))
    exit(0)
}
```

The second, nicer when the length is dynamic: §9's slice-parameter
sugar (`[TYPE] name`), which packages the same base pointer together
with a length the callee can read as `name.len` instead of tracking
it separately.

---

## 7. Structs, methods, and enums

### Structs

<!-- fence: struct-point-decl -->
```mlr
struct Point {
    u64 x
    u64 y
}
```

Field layout is packed — no alignment padding — for every field type
**except** a narrow float (`f16`/`f32`), which costs a full 8 bytes
instead of its own width whenever the struct also has any other
field; see §2's `sizeof` discussion for the measured sizes and the
exact shapes affected. Fields are stored in declaration
order at increasing offsets otherwise. Field sizes are determined by
their type (`u8` = 1 byte, `u32` = 4 bytes, `u64` = 8 bytes, etc.).

<!-- fence: struct-point-usage -->
```mlr
Point p            // storage model is backend-dependent -- see below
p.x = 10
p.y = 20
println(p.x)
```

**A struct-typed local's storage is one of two entirely different
things depending on backend, and the two disagree on both address
*and* zeroing.** Under the default (IR) backend, a struct-typed local
without an initializer is a fresh heap allocation that is never
reused — the previous section's leak fences pin the address side of
this directly (three loop iterations, three distinct addresses); the
zero-initialization side is pinned separately just below
(`struct-local-loop-reads-back-ir`, which reads the field back, not
just the address). Under `--legacy`, the identical declaration is a
genuine stack slot: reused across loop iterations instead of getting a
fresh one, and **not zeroed** — a redeclared local in a loop body reads back
whatever the *previous* iteration left there, and a fresh declaration
in a function that hasn't touched that stack region before can read
back leftover garbage from an entirely different function's frame:

<!-- fence: struct-local-loop-reads-back-ir -->
```mlr
struct Point { u64 x  u64 y }

fn main() {
    u64 i = 0
    while i < 2 {
        Point q
        println(q.x)
        q.x = 55
        i = i + 1
    }
    exit(0)
}
```

<!-- fence: struct-local-loop-reads-back-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn main() {
    u64 i = 0
    while i < 2 {
        Point q
        println(q.x)
        q.x = 55
        i = i + 1
    }
    exit(0)
}
```

The default backend prints `0` both iterations (fresh, zeroed,
allocation every time). `--legacy` prints `0` then `55` (same stack
slot, the first iteration's write survives into the second
iteration's read, since nothing re-zeroes it) — pinned separately
since it's the identical source, not a different program. A fresh
struct local in a function that has never touched that stack region
picks up real leftover bytes under `--legacy`, not just a
previous-iteration value:

<!-- fence: struct-local-fresh-frame-garbage-ir -->
```mlr
struct Point { u64 x  u64 y }

fn dirty() -> u64 {
    u64 a = 7141620141
    u64 b = 7141620141
    u64 c = 7141620141
    u64 d = 7141620141
    u64 e = 7141620141
    u64 f = 7141620141
    return a + b + c + d + e + f
}

fn rd(u64 n) -> u64 {
    if n > 5 { return 0 }
    Point p
    return p.x + p.y
}

fn main() {
    dirty()
    println(rd(1))
    exit(0)
}
```

The default backend prints `0`, on both architectures: a fresh
allocation is always zeroed, regardless of what any other function's
stack frame contained. Under `--legacy` the identical source prints a
real, nonzero, leftover value instead — pinned per architecture, since
the exact number is an artifact of that architecture's own stack
layout on this build, not a general rule (both are still `dirty()`'s
own marker value, `7141620141`, scaled by however many of its six
locals happen to land under `p.x`/`p.y`, never `0`):

<!-- fence: struct-local-fresh-frame-garbage-legacy-x86_64 -->
```mlr
struct Point { u64 x  u64 y }

fn dirty() -> u64 {
    u64 a = 7141620141
    u64 b = 7141620141
    u64 c = 7141620141
    u64 d = 7141620141
    u64 e = 7141620141
    u64 f = 7141620141
    return a + b + c + d + e + f
}

fn rd(u64 n) -> u64 {
    if n > 5 { return 0 }
    Point p
    return p.x + p.y
}

fn main() {
    dirty()
    println(rd(1))
    exit(0)
}
```

`14283240282` on x86_64 under `--legacy` (`7141620141` twice over —
`p.x` and `p.y` both land on stack words `dirty()` left behind):

<!-- fence: struct-local-fresh-frame-garbage-legacy-arm64 -->
```mlr
struct Point { u64 x  u64 y }

fn dirty() -> u64 {
    u64 a = 7141620141
    u64 b = 7141620141
    u64 c = 7141620141
    u64 d = 7141620141
    u64 e = 7141620141
    u64 f = 7141620141
    return a + b + c + d + e + f
}

fn rd(u64 n) -> u64 {
    if n > 5 { return 0 }
    Point p
    return p.x + p.y
}

fn main() {
    dirty()
    println(rd(1))
    exit(0)
}
```

`21424860423` on arm64 under `--legacy` (three times over — this
build's arm64 stack layout puts one more of `dirty()`'s locals under
`p.x`/`p.y` than x86_64's does). This has real correctness
consequences under `--legacy`, not just a performance one: **code that
relies on a struct local defaulting to zero is silently wrong under
`--legacy`.**

### Heap-allocated structs

A struct variable can also be initialized with an expression that
returns a pointer — typically `alloc(size)`. When written this way,
the variable holds the pointer and field access dereferences it:

<!-- fence: struct-node-linked-list -->
```mlr
struct Node {
    u64 value
    u64 next
}

fn main() {
    Node a = alloc(16)        // a holds the heap pointer
    Node b = alloc(16)
    a.value = 10
    a.next  = b               // field store on a pointer-backed struct
    b.value = 20
    b.next  = 0

    Node cur = a
    while cur != 0 {
        println(cur.value)
        cur = cur.next        // reassign pointer variable
    }
    exit(0)
}
```

Pinned again under `--legacy`, identical source — `alloc()` is a real
heap allocator on both backends, unaffected by the struct-local
storage-model split (previous section):

<!-- fence: struct-node-linked-list-legacy -->
```mlr
struct Node {
    u64 value
    u64 next
}

fn main() {
    Node a = alloc(16)
    Node b = alloc(16)
    a.value = 10
    a.next  = b
    b.value = 20
    b.next  = 0

    Node cur = a
    while cur != 0 {
        println(cur.value)
        cur = cur.next
    }
    exit(0)
}
```

This is the idiomatic form for linked lists, BSTs, graph nodes, and
any tree-shaped data. Field size is inferred from the struct
declaration the same way regardless of how the variable was
initialized. An `alloc()`-backed struct is heap storage explicitly and
by the reader's own choice; a bare `Point p` declaration is *also*
heap storage on the default backend (previous section) even though
nothing about the syntax suggests it, and a genuine stack slot only
under `--legacy`. Reassigning the pointer variable is allowed, so
traversal patterns like `cur = cur.next` work as expected, on every
config.

Having allocated it yourself does **not** make passing it around any
cheaper: an `alloc()`-backed struct is copied on a call exactly like a
bare-declared one — §6's struct-parameter section pins this
(`struct-alloc-arg-also-copied`) directly, so a function that walks or
mutates a large heap-backed struct through an ordinary struct
parameter is still paying for a fresh copy on every call, whether or
not you personally called `alloc()` for it.

### Struct literals

`StructName { ... }` allocates and initializes a struct in one
expression — positionally, in field declaration order, or by field
name. A named literal may omit fields; omitted fields stay
zero-initialized, same as a bare `Point p` declaration:

<!-- fence: struct-literal-named-positional -->
```mlr
struct Point { u64 x  u64 y }

fn main() {
    Point a = Point { 10, 20 }        // positional
    Point b = Point { x: 30, y: 40 }  // named
    Point c = Point { x: 7 }          // named, y omitted -> zero-initialized
    println(a.x)
    println(a.y)
    println(b.x)
    println(b.y)
    println(c.y)
    exit(0)
}
```

A struct literal follows the same backend split as a bare struct
local (previous section): on the default backend it is a fresh, always
zero-initialized allocation; under `--legacy` it is a stack slot that
can be reused and is not zeroed. Two separate literal expressions
never alias *each other*, on either backend — they're just two
different local variables:

<!-- fence: struct-literals-dont-alias -->
```mlr
struct Point { u64 x  u64 y }

fn main() {
    Point a = Point { 1, 2 }
    Point b = Point { 1, 2 }
    u64 pa = a
    u64 pb = b
    if pa == pb { println(1) } else { println(0) }
    exit(0)
}
```

`0` on every config — pinned again under `--legacy`, identical source:

<!-- fence: struct-literals-dont-alias-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn main() {
    Point a = Point { 1, 2 }
    Point b = Point { 1, 2 }
    u64 pa = a
    u64 pb = b
    if pa == pb { println(1) } else { println(0) }
    exit(0)
}
```

`a` and `b` are always two distinct storage
locations. That is not the same claim as "a literal declared inside a
loop gets a fresh location on every iteration" — under `--legacy` it
does not, exactly like a bare struct local:

<!-- fence: struct-literal-loop-reuse-ir -->
```mlr
struct Point { u64 x  u64 y }

fn main() {
    u64 first = 0
    u64 i = 0
    while i < 2 {
        Point q = Point { i, 9 }
        u64 pq = q
        if i == 0 { first = pq }
        i = i + 1
    }
    println(load64(first))
    exit(0)
}
```

Under the default backend this prints `0`: iteration 0's allocation is
never reused, so `first` still points at a `Point` whose `x` field
genuinely is `0`. Under `--legacy` the identical source prints `1`:

<!-- fence: struct-literal-loop-reuse-legacy -->
```mlr
struct Point { u64 x  u64 y }

fn main() {
    u64 first = 0
    u64 i = 0
    while i < 2 {
        Point q = Point { i, 9 }
        u64 pq = q
        if i == 0 { first = pq }
        i = i + 1
    }
    println(load64(first))
    exit(0)
}
```

— the loop's two iterations reuse the same stack slot for `q`, so
reading back through `first` (captured during iteration 0, when `q.x`
was `0`) after the loop sees iteration 1's overwrite (`q.x = 1`)
instead.

A named literal's omitted field behaves the same way as a bare
declaration's fields: zeroed on the default backend, real leftover
stack bytes under `--legacy`, per architecture. Pinned directly for
the literal shape, not just inferred from the bare-declaration case:

<!-- fence: struct-literal-omitted-field-garbage-ir -->
```mlr
struct Point { u64 x  u64 y }

fn dirty() -> u64 {
    u64 a = 7141620141
    u64 b = 7141620141
    u64 c = 7141620141
    u64 d = 7141620141
    u64 e = 7141620141
    u64 f = 7141620141
    return a + b + c + d + e + f
}

fn rd() -> u64 {
    Point c = Point { x: 7 }
    return c.y
}

fn main() {
    dirty()
    println(rd())
    exit(0)
}
```

`0` on the default backend, both architectures:

<!-- fence: struct-literal-omitted-field-garbage-legacy-x86_64 -->
```mlr
struct Point { u64 x  u64 y }

fn dirty() -> u64 {
    u64 a = 7141620141
    u64 b = 7141620141
    u64 c = 7141620141
    u64 d = 7141620141
    u64 e = 7141620141
    u64 f = 7141620141
    return a + b + c + d + e + f
}

fn rd() -> u64 {
    Point c = Point { x: 7 }
    return c.y
}

fn main() {
    dirty()
    println(rd())
    exit(0)
}
```

`7141620141` on x86_64 under `--legacy` — `dirty()`'s marker showing
up once in the omitted `y` field:

<!-- fence: struct-literal-omitted-field-garbage-legacy-arm64 -->
```mlr
struct Point { u64 x  u64 y }

fn dirty() -> u64 {
    u64 a = 7141620141
    u64 b = 7141620141
    u64 c = 7141620141
    u64 d = 7141620141
    u64 e = 7141620141
    u64 f = 7141620141
    return a + b + c + d + e + f
}

fn rd() -> u64 {
    Point c = Point { x: 7 }
    return c.y
}

fn main() {
    dirty()
    println(rd())
    exit(0)
}
```

`14283240282` on arm64 under `--legacy` — twice over on this
architecture, same reasoning as the fresh-frame example above (not a
general rule, only that it is `dirty()`'s marker and never `0`).

Default backend: `0` on both architectures — the omitted `y` field is
genuinely zeroed. `--legacy`: `7141620141` on x86_64 and
`14283240282` on arm64 — `dirty()`'s leftover marker (the arm64
multiple differs from the earlier fresh-frame example because the
struct here has one field already written, changing the stack offset
that lands on `dirty()`'s locals; not asserted as a general rule,
only that it is `dirty()`'s marker and not `0`).

### Nested structs

A struct field whose type is itself a struct is stored inline —
packed into the parent's own storage at the field's byte offset, not
as a separate pointer — so `sizeof(Outer)` includes the full size of
every nested field, and chained field assignment reaches straight
through:

<!-- fence: nested-struct-chained-assign -->
```mlr
struct Point { u64 x  u64 y }
struct Line  { Point start  Point end }

fn main() {
    println(sizeof(Point))    // 16
    println(sizeof(Line))     // 32 -- two Points, packed, no padding
    Line l
    l.start.x = 1
    l.start.y = 2
    l.end.x = 3
    l.end.y = 4
    println(l.start.x)
    println(l.start.y)
    println(l.end.x)
    println(l.end.y)
    exit(0)
}
```

### Methods

Attach a function to a struct with `fn StructName.method_name(StructName self, ...)`:

<!-- fence: struct-method-point-sum -->
```mlr
struct Point {
    u64 x
    u64 y
}

fn Point.sum(Point self) -> u64 {
    return self.x + self.y
}

fn main() {
    Point p
    p.x = 10
    p.y = 20
    u64 total = p.sum()   // 30
    println(total)
    exit(0)
}
```

The method receives `self` as a reference to the caller's own
struct storage, not a copy — `self.field` reads and writes reach the
caller directly, on every config, regardless of which of the two
storage models (previous section) applies to that particular struct
variable. §6's struct-parameter section covers why an *ordinary*
struct parameter doesn't get this treatment, and the backend split in
what "the caller's own struct storage" even means.

### Enums

<!-- fence: enum-color-decl -->
```mlr
enum Color {
    Red = 0
    Green = 1
    Blue = 2
}
```

`Color.Red`, `Color.Green`, `Color.Blue` are named integer constants
usable in any integer context — assignment, arithmetic, `match` arms,
and comparison all work the same as a plain integer literal would:

<!-- fence: enum-match-arith-compare -->
```mlr
enum Color {
    Red = 0
    Green = 1
    Blue = 2
}

fn main() {
    u64 c = Color.Blue
    match c {
        Color.Red => { println(10) }
        Color.Blue => { println(12) }
        _ => { println(99) }
    }
    if c == Color.Blue { println(1) }
    println(Color.Green + 5)
    exit(0)
}
```

Members without an explicit `= N` number implicitly starting at 0 and
counting up in declaration order:

<!-- fence: enum-implicit-numbering -->
```mlr
enum Dir {
    North
    East
    South
}

fn main() {
    println(Dir.North)   // 0
    println(Dir.East)    // 1
    println(Dir.South)   // 2
    exit(0)
}
```

Enums are a compile-time convenience; no runtime object is created.

**A misspelled or otherwise undeclared enum reference compiles clean
and silently evaluates to `0`** — the enum type itself doesn't even
need to exist:

<!-- fence: enum-typo-silent-zero -->
```mlr
enum Color {
    Red = 5
    Green = 6
}

fn main() {
    println(Color.Purple)     // no member named Purple -- still 0
    u64 k = Color.Grean       // "Green" misspelled -- still 0, not 6
    println(k)
    println(Nope.Red)         // Nope isn't even a declared enum -- still 0
    exit(0)
}
```

`0`/`0`/`0` — pinned again under `--legacy`, identical source:

<!-- fence: enum-typo-silent-zero-legacy -->
```mlr
enum Color {
    Red = 5
    Green = 6
}

fn main() {
    println(Color.Purple)
    u64 k = Color.Grean
    println(k)
    println(Nope.Red)
    exit(0)
}
```

No diagnostic at any point, on any config — a typo in an enum member
name (or the enum name itself) is indistinguishable from a legitimate
zero-valued member. There is no reliable way to catch this from the
compiler; review enum references by eye.

> **Reminder**: comparisons through `<`, `<=`, `>`, `>=` are
> type-directed (§4), not unconditionally unsigned. Array elements
> are unsigned on both backends regardless of declared type:

<!-- fence: array-compare-unsigned-ir -->
```mlr
fn main() {
    i64[2] arr
    arr[0] = -5
    println(arr[0] < 3)
    exit(0)
}
```

<!-- fence: array-compare-unsigned-legacy -->
```mlr
fn main() {
    i64[2] arr
    arr[0] = -5
    println(arr[0] < 3)
    exit(0)
}
```

> Struct fields split by backend instead — the default (IR) backend
> keeps the signed flag for an `i64` field and compares correctly,
> but `--legacy` does not:

<!-- fence: struct-field-compare-ir -->
```mlr
struct B { i64 v }

fn main() {
    B b
    b.v = -5
    println(b.v < 3)
    exit(0)
}
```

<!-- fence: struct-field-compare-legacy -->
```mlr
struct B { i64 v }

fn main() {
    B b
    b.v = -5
    println(b.v < 3)
    exit(0)
}
```

> `0` for the array on both backends; `1` under the default backend
> for the struct field, `0` under `--legacy` for the identical
> source — see §4's signed-comparison table for the fuller picture
> (statics, negation, and call results included). Neither gap is
> visible from the declaration alone. If you need signed
> comparisons
> — for example when computing an AVL balance factor or a graph
> distance that can go negative — use the `signed_lt`/`signed_le`/
> `signed_gt`/`signed_ge` builtins. This trips people up in tree and
> heap code surprisingly often.

---

## 8. Arrays

### Local arrays

<!-- fence: array-basic-decl -->
```mlr
u8[256]  buffer         // byte buffer
u16[16]  samples        // 16 × 2-byte values
u32[10]  pixels         // 10 × 4-byte values
u64[10]  numbers        // 10 × 8-byte values

buffer[0]  = 0xAA
numbers[2] = 300
u64 first  = numbers[0]
```

The element size follows the declared type — `u64[10]` reserves 80
bytes, `u32[10]` reserves 40, etc. Indexing is scaled automatically
(`numbers[2]` loads 8 bytes from offset `2*8`). The variable holds a
pointer to the first element, so `buffer` alone evaluates to the base
address. Indexing is unchecked.

Where a local array lives depends on the backend, on its size, and on
whether its element type is a struct. `--legacy` puts every local array
on the real stack. The default backend puts a local array whose element
type is a scalar type on the real stack only while `element_size *
count` is **4096 bytes or less** (`u8[4096]` is on the stack; `u8[4097]` is not); past that, and for a
zero-length array, it takes the same heap allocation struct locals use
(§7), a fresh `mmap` for every declaration that is never freed. A
function that declares a small array and returns its address returns
the same address on every call, on both backends:

<!-- fence: array-small-local-reuse-ir -->
```mlr
fn probe() -> u64 {
    u64[64] arr
    arr[0] = 1
    return arr
}

fn main() {
    u64 a0 = probe()
    u64 a1 = probe()
    println(a0 == a1)
    exit(0)
}
```

<!-- fence: array-small-local-reuse-legacy -->
```mlr
fn probe() -> u64 {
    u64[64] arr
    arr[0] = 1
    return arr
}

fn main() {
    u64 a0 = probe()
    u64 a1 = probe()
    println(a0 == a1)
    exit(0)
}
```

`1` on both backends (`u64[64]` is 512 bytes). Past 4096 bytes the two
backends split: the default backend returns a fresh address on every
call, and `--legacy` keeps reusing the one stack slot, as in the
struct-local case in §7:

<!-- fence: array-big-local-noreuse-ir -->
```mlr
fn probe() -> u64 {
    u64[1024] arr
    arr[0] = 1
    return arr
}

fn main() {
    u64 a0 = probe()
    u64 a1 = probe()
    println(a0 != a1)
    exit(0)
}
```

<!-- fence: array-big-local-reused-legacy -->
```mlr
fn probe() -> u64 {
    u64[1024] arr
    arr[0] = 1
    return arr
}

fn main() {
    u64 a0 = probe()
    u64 a1 = probe()
    println(a0 != a1)
    exit(0)
}
```

`u64[1024]` is 8192 bytes, so the default backend prints `1` (fresh
every call) and `--legacy` prints `0` (same slot). The heap path is not
bounded: a 100,000-iteration loop declaring one `u64[1024]` local per
iteration reaches roughly 1.2 GB of resident memory on the default
backend.

Where exactly the line is, for a one-byte element type:

<!-- fence: array-stack-boundary-ir -->
```mlr
fn probe4096() -> u64 {
    u8[4096] arr
    arr[0] = 1
    return arr
}

fn probe4097() -> u64 {
    u8[4097] arr
    arr[0] = 1
    return arr
}

fn main() {
    println(probe4096() != probe4096())
    println(probe4097() != probe4097())
    exit(0)
}
```

<!-- fence: array-stack-boundary-legacy -->
```mlr
fn probe4096() -> u64 {
    u8[4096] arr
    arr[0] = 1
    return arr
}

fn probe4097() -> u64 {
    u8[4097] arr
    arr[0] = 1
    return arr
}

fn main() {
    println(probe4096() != probe4096())
    println(probe4097() != probe4097())
    exit(0)
}
```

`0` and `1` on the default backend (4096 bytes is on the stack, 4097 is
not) and `0` and `0` under `--legacy`.

A struct-element array takes the heap path on the default backend at
every size, not only past 4096 bytes: `P[1]`, `P[256]` and `P[257]`
of a one-field struct all return a fresh address per call, while
`--legacy` reuses one stack slot for all three:

<!-- fence: struct-array-local-storage-ir -->
```mlr
struct P { u64 x }

fn probe1() -> u64 {
    P[1] arr
    return arr
}

fn probe256() -> u64 {
    P[256] arr
    return arr
}

fn probe257() -> u64 {
    P[257] arr
    return arr
}

fn main() {
    println(probe1() != probe1())
    println(probe256() != probe256())
    println(probe257() != probe257())
    exit(0)
}
```

<!-- fence: struct-array-local-storage-legacy -->
```mlr
struct P { u64 x }

fn probe1() -> u64 {
    P[1] arr
    return arr
}

fn probe256() -> u64 {
    P[256] arr
    return arr
}

fn probe257() -> u64 {
    P[257] arr
    return arr
}

fn main() {
    println(probe1() != probe1())
    println(probe256() != probe256())
    println(probe257() != probe257())
    exit(0)
}
```

`--legacy` has a limit of its own. Its locals live on the process stack,
so a large one overflows it. The limit is the process's stack limit
(8 MB by default): a 16 MB local array segfaults at run time under
`--legacy`, and runs with a raised limit (`ulimit -s 65536`). The
compiler warns about it (`warning: large stack frame (16777296 bytes) in
function 'main'`). The default backend heap-allocates the same array and
runs it:

<!-- fence: array-16mb-local-ir -->
```mlr
fn main() {
    u8[16777216] a
    a[0] = 1
    println(a[0])
    exit(0)
}
```

<!-- fence: array-16mb-local-legacy -->
```mlr
fn main() {
    u8[16777216] a
    a[0] = 1
    println(a[0])
    exit(0)
}
```

The `--legacy` fence is pinned on x86_64 only. The arm64 `--legacy`
binary under `qemu-aarch64-static` does not fault reliably: qemu places
the guest stack itself, and in 20 runs 9 exited 0 and printed `1`.

The two stack limits, checked directly:

<!-- fence: array-16mb-legacy-stack-limit -->
```sh
sh -c "printf 'fn main() { u8[16777216] a a[0] = 1 println(a[0]) exit(0) }' > big.mlr"
sh -c "( ulimit -v 2000000; timeout 20 mlrc big.mlr --arch=x86_64 --legacy -o big ) 2>&1 | grep -q 'large stack frame (16777296 bytes)'"
sh -c "( ulimit -s 8192; ./big ) ; test $? -eq 139"
sh -c "( ulimit -s 65536; ./big ) | grep -qx 1"
```

Redeclaring a local array does not carry the old contents over on the
default backend, and does on `--legacy`. One function that reads
`arr[0]` and then writes it, called twice, shows both:

<!-- fence: array-redeclare-contents-ir -->
```mlr
fn probe() -> u64 {
    u64[4] arr
    u64 seen = arr[0]
    arr[0] = 99
    return seen
}

fn main() {
    u64 r0 = probe()
    u64 r1 = probe()
    println(r0)
    println(r1)
    exit(0)
}
```

<!-- fence: array-redeclare-contents-legacy -->
```mlr
fn probe() -> u64 {
    u64[4] arr
    u64 seen = arr[0]
    arr[0] = 99
    return seen
}

fn main() {
    u64 r0 = probe()
    u64 r1 = probe()
    println(r0)
    println(r1)
    exit(0)
}
```

`0` and `0` on the default backend; `0` and `99` under `--legacy`,
where the first call's write is still in the slot.

### Static arrays

At module level, a static array gets storage in the data section:

<!-- fence: static-array-decl -->
```mlr
static u8[1024]  message_buf      // 1024 bytes
static u16[16]   sensor_samples   // 32 bytes
static u32[10]   pixel_row        // 40 bytes
static u64[10]   counters         // 80 bytes

fn main() {
    message_buf[0] = 72   // 'H'
    message_buf[1] = 105  // 'i'
    message_buf[2] = 0
    counters[0] = 1000000
    counters[9] = 2000000
    print_str(message_buf)
    exit(0)
}
```

All integer element widths (`u8`/`u16`/`u32`/`u64`, `i8`/`i16`/`i32`/`i64`)
are supported and indexing is scaled automatically — `counters[5]` reads
8 bytes from offset `5*8`.

Static arrays are zero-initialized by the loader.

### Array sizes: named constants, zero length, and character literals

**An array size must be a literal digit sequence. A `const` name in its
place compiles, and gives an array whose size depends on the letters of
the name.** The declared value of the constant plays no part: `const u64 A = 16`
and `const u64 A = 100` both size an array at the same wrong number. The
size below is the address gap from the array to the next static, which
should be 16 in every case here:

<!-- fence: const-array-size-names-ir -->
```mlr
const u64 N = 16
const u64 AB = 16
const u64 SIZE = 16
static u8[N] a
static u8[AB] b
static u8[SIZE] c
static u8[8] tail

fn main() {
    u64 pa = a
    u64 pb = b
    u64 pc = c
    u64 pt = tail
    println(pb - pa)
    println(pc - pb)
    println(pt - pc)
    exit(0)
}
```

<!-- fence: const-array-size-names-legacy -->
```mlr
const u64 N = 16
const u64 AB = 16
const u64 SIZE = 16
static u8[N] a
static u8[AB] b
static u8[SIZE] c
static u8[8] tail

fn main() {
    u64 pa = a
    u64 pb = b
    u64 pc = c
    u64 pt = tail
    println(pb - pa)
    println(pc - pb)
    println(pt - pc)
    exit(0)
}
```

Gaps of `32`, `192` and `37944` for the names `N`, `AB` and `SIZE`. `QQ`
gives `368`, and `BUF_SIZE` gives `219707944`:

<!-- fence: const-array-size-static-garbage-ir -->
```mlr
const u64 QQ = 16
static u8[QQ] a
static u8[8] marker

fn main() {
    u64 pa = a
    u64 pm = marker
    println(pm - pa)
    exit(0)
}
```

<!-- fence: const-array-size-static-garbage-legacy -->
```mlr
const u64 QQ = 16
static u8[QQ] a
static u8[8] marker

fn main() {
    u64 pa = a
    u64 pm = marker
    println(pm - pa)
    exit(0)
}
```

The array is not the size the source says, so indexing inside the size
you wrote can be indexing outside the array. With `A` the gap is 24, and
`a[24]` lands on the next static:

<!-- fence: const-array-size-overwrite-ir -->
```mlr
const u64 A = 16
static u8[A] a
static u8[8] marker

fn main() {
    a[24] = 200
    println(marker[0])
    exit(0)
}
```

<!-- fence: const-array-size-overwrite-legacy -->
```mlr
const u64 A = 16
static u8[A] a
static u8[8] marker

fn main() {
    a[24] = 200
    println(marker[0])
    exit(0)
}
```

Some names are large enough to be fatal. The size of a `BUF_SIZE` array
is the 219,707,944-byte gap above, and a local `u8[BUF_SIZE]` runs on the
default backend and segfaults at run time under `--legacy`, where the
frame does not fit on the stack:

<!-- fence: const-array-size-bufsize-local-ir -->
```mlr
const u64 BUF_SIZE = 16

fn main() {
    u8[BUF_SIZE] a
    a[0] = 1
    println(a[0])
    exit(0)
}
```

<!-- fence: const-array-size-bufsize-local-legacy -->
```mlr
const u64 BUF_SIZE = 16

fn main() {
    u8[BUF_SIZE] a
    a[0] = 1
    println(a[0])
    exit(0)
}
```

**Some const names, and a character literal, crash the compiler
outright, and the compiler does not stop by itself.** The size is
computed from the letters of the name (or from the quote characters of
the literal) and can come out enormous. `mlrc` then keeps allocating
memory for it until something stops the process. With a memory cap
(`ulimit -v`) the allocation fails and `mlrc` dies with a segfault
(exit status 139, which is a product of the cap, not something the
input does by itself); the resident memory it reaches grows with the
cap (hundreds of MB to over 1 GB under a 2 GB cap). **With no cap it
grows without bound and takes the machine down. Never compile such code
without a cap.** `static u8[MAX_BUFFER_LEN] a` and the character literal
`static u8['A'] buf` both do this on every config, and so does the
lower-case `buf_size`, while `BUF_SIZE`, which has the same length,
compiles (its array needs 219,707,944 bytes of zero-filled memory at
load, per the gap above, while the executable file itself is tiny). What decides it is the computed value, not the length of the
name. Each `mlrc` command below is capped and exits with status 139
where the text says so, which the `test` lines check:

<!-- fence: array-size-compiler-crash -->
```sh
sh -c "printf 'const u64 MAX_BUFFER_LEN = 16 ' > long_name.mlr"
sh -c "printf 'static u8[MAX_BUFFER_LEN] a' >> long_name.mlr"
sh -c "( ulimit -v 2000000; timeout 20 mlrc long_name.mlr --arch=x86_64 -o out ) ; test $? -eq 139"
sh -c "printf 'static u8[\047A\047] buf' > char_lit.mlr"
sh -c "( ulimit -v 2000000; timeout 20 mlrc char_lit.mlr --arch=x86_64 -o out ) ; test $? -eq 139"
sh -c "printf 'const u64 buf_size = 16 static u8[buf_size] a fn main() { exit(0) }' > lower.mlr"
sh -c "( ulimit -v 2000000; timeout 20 mlrc lower.mlr --arch=x86_64 -o out ) ; test $? -eq 139"
sh -c "printf 'const u64 BUF_SIZE = 16 static u8[BUF_SIZE] a fn main() { exit(0) }' > upper.mlr"
sh -c "( ulimit -v 2000000; timeout 20 mlrc upper.mlr --arch=x86_64 -o upper_out ) ; r=$? ; rm -f upper_out ; test $r -eq 0"
```

The character-literal crash is specific to statics. A *local*
`u8['A']` compiles and gets its 65 bytes (the gap to the next local is 72
on the default backend, 65 rounded up to a multiple of 8, and 80 under
`--legacy`, which puts 8 bytes of slack after every local array):

<!-- fence: char-literal-local-size-ir -->
```mlr
fn probe() -> u64 {
    u8['A'] a
    u8[8] marker
    u64 pa = a
    u64 pm = marker
    return pm - pa
}

fn main() {
    println(probe())
    exit(0)
}
```

<!-- fence: char-literal-local-size-legacy -->
```mlr
fn probe() -> u64 {
    u8['A'] a
    u8[8] marker
    u64 pa = a
    u64 pm = marker
    return pm - pa
}

fn main() {
    println(probe())
    exit(0)
}
```

The same 8 bytes of slack are why a `const`-sized *local* array shows a
different gap per backend. With the correct literal size `u8[16]` the
gap is 16 on the default backend and 24 under `--legacy`:

<!-- fence: array-local-literal-gap-ir -->
```mlr
fn probe() -> u64 {
    u8[16] a
    u8[8] marker
    u64 pa = a
    u64 pm = marker
    return pm - pa
}

fn main() {
    println(probe())
    exit(0)
}
```

<!-- fence: array-local-literal-gap-legacy -->
```mlr
fn probe() -> u64 {
    u8[16] a
    u8[8] marker
    u64 pa = a
    u64 pm = marker
    return pm - pa
}

fn main() {
    println(probe())
    exit(0)
}
```

and with `QQ`, the wrong size is `368` on the default backend and `376`
under `--legacy` (`368` plus the same 8):

<!-- fence: const-array-size-local-garbage-ir -->
```mlr
const u64 QQ = 16

fn probe() -> u64 {
    u8[QQ] a
    u8[8] marker
    u64 pa = a
    u64 pm = marker
    return pm - pa
}

fn main() {
    println(probe())
    exit(0)
}
```

<!-- fence: const-array-size-local-garbage-legacy -->
```mlr
const u64 QQ = 16

fn probe() -> u64 {
    u8[QQ] a
    u8[8] marker
    u64 pa = a
    u64 pm = marker
    return pm - pa
}

fn main() {
    println(probe())
    exit(0)
}
```

**A zero-length array declaration is accepted, and what it does depends
on where it is declared.** A *static* `u64[0]` is not an array: the name
becomes a scalar located at the address of the *next* static declared
after it. Reading it reads that static's storage:

<!-- fence: zero-length-static-aliases-next-ir -->
```mlr
static u64[0] a
static u64[4] b

fn main() {
    b[0] = 5
    println(a)
    exit(0)
}
```

<!-- fence: zero-length-static-aliases-next-legacy -->
```mlr
static u64[0] a
static u64[4] b

fn main() {
    b[0] = 5
    println(a)
    exit(0)
}
```

`5`: `a` reads `b[0]`. The declaration also erases the next static's
initializer, which reads `0`; a static declared *before* the zero-length
one is unaffected:

<!-- fence: zero-length-static-erases-next-init-ir -->
```mlr
static u64 before = 777
static u64[0] a
static u64 next = 999

fn main() {
    println(before)
    println(next)
    exit(0)
}
```

<!-- fence: zero-length-static-erases-next-init-legacy -->
```mlr
static u64 before = 777
static u64[0] a
static u64 next = 999

fn main() {
    println(before)
    println(next)
    exit(0)
}
```

`777` and `0`, not `777` and `999`. Writing through the zero-length name
overwrites the next static on the default backend, and crashes the
program under `--legacy`:

<!-- fence: zero-length-static-write-ir -->
```mlr
static u64[0] a
static u64 next = 999

fn main() {
    a[0] = 12345
    println(next)
    exit(0)
}
```

<!-- fence: zero-length-static-write-legacy -->
```mlr
static u64[0] a
static u64 next = 999

fn main() {
    a[0] = 12345
    println(next)
    exit(0)
}
```

A *local* `u64[0]` is an ordinary address: nonzero, fresh on every call
on the default backend (a zero-length array is not on the stack path
there) and the same slot every call under `--legacy`. Do not declare a
zero-length static array.

<!-- fence: zero-length-local-address-ir -->
```mlr
fn probe() -> u64 {
    u64[0] a
    return a
}

fn main() {
    u64 a0 = probe()
    u64 a1 = probe()
    println(a0 != 0)
    println(a0 != a1)
    exit(0)
}
```

<!-- fence: zero-length-local-address-legacy -->
```mlr
fn probe() -> u64 {
    u64[0] a
    return a
}

fn main() {
    u64 a0 = probe()
    u64 a1 = probe()
    println(a0 != 0)
    println(a0 != a1)
    exit(0)
}
```
### Struct arrays

Fixed-size arrays of struct instances work both locally and statically:

<!-- fence: struct-array-decl -->
```mlr
struct Point { u64 x; u64 y }

fn main() {
    Point[10] pts
    pts[0].x = 1
    pts[0].y = 2
    pts[5].x = 50
    println(pts[5].x)
    exit(0)
}
```

Element indexing uses the struct's full size as stride. `pts[i].field` is
a first-class syntax that reads and writes the `field` at the correct
offset within element `i`.

### Array sizes

The size of every array -- local or static, scalar or struct element -- must
be an integer literal (decimal, `0x`, or `0b`) greater than zero. A named
constant is refused, and that includes a `const` (see
[§10](#10-static-variables-and-constants)), even though a `const` is a
compile-time integer constant elsewhere: `const u64 N = 4` then `u8[N] a`
is an error, "array size must be an integer literal (named constants,
including `const`, are not accepted here)". A zero size is refused too
(`u8[0] b`, `u8[0x0] b`: "array size must be greater than zero"). A
declaration whose total size is over 1,000,000,000 bytes is refused as too
large to compile.

---

## 9. Slice parameters

A slice parameter `[TYPE] name` is sugar for a fat pointer: a `(ptr, len)`
pair passed as two separate arguments. Inside the function, `data.len`
reads the length, and `data` is a plain pointer for indexing.

<!-- fence: slice-param-sum-bytes -->
```mlr
fn sum_bytes([u8] data) -> u64 {
    u64 total = 0
    u64 i = 0
    u64 n = data.len
    while i < n {
        total = total + load8(data + i)
        i = i + 1
    }
    return total
}

fn main() {
    u8[6] buf
    buf[0] = 10
    buf[1] = 20
    buf[2] = 30
    // Caller passes (pointer, length) — two arguments
    u64 t = sum_bytes(buf, 3)
    println(t)
    exit(0)
}
```

The caller side explicitly passes the length as a normal second argument.
This is the classic C `(ptr, len)` pattern with a nicer symbolic name for
the length inside the callee.

**Indexing a slice reads one byte, whatever the element type.** The
`[TYPE]` in a slice parameter only supplies the `.len` sugar. `data[i]`
is a one-byte load at byte offset `i`, on every config, so on a `[u64]`
slice it does not select the `i`-th `u64`. With `buf[0] = 0x0102` and
`buf[1] = 1000`, `data[0]` is `2` (the low byte of `0x0102`), `data[1]`
is `1` (its next byte), and `data[8]` is `232` (the low byte of
`1000`). A loop that sums `data[i]` for `i` in `0..data.len` therefore
adds the first few *bytes* of the first element: over `[0x0102, 1000,
1000000]` it gives `3`, and over `[1, 1000, 1000000]` it gives `1`. Read wider elements with the pointer builtins
and an explicit stride: `load64(data + i*8)` gives `1000` for the
`i = 1` element and sums that array to `1001001`:

<!-- fence: slice-wide-element-indexing-ir -->
```mlr
fn probe([u64] data) -> u64 {
    println(data[0])
    println(data[1])
    println(data[8])
    println(load64(data + 8))
    return 0
}

fn sum_indexed([u64] data) -> u64 {
    u64 total = 0
    u64 i = 0
    u64 n = data.len
    while i < n {
        total = total + data[i]
        i = i + 1
    }
    return total
}

fn sum_load64([u64] data) -> u64 {
    u64 total = 0
    u64 i = 0
    u64 n = data.len
    while i < n {
        total = total + load64(data + i*8)
        i = i + 1
    }
    return total
}

fn main() {
    u64[3] vals
    vals[0] = 0x0102
    vals[1] = 1000
    vals[2] = 1000000
    probe(vals, 3)
    println(sum_indexed(vals, 3))
    vals[0] = 1
    println(sum_indexed(vals, 3))
    println(sum_load64(vals, 3))
    exit(0)
}
```

<!-- fence: slice-wide-element-indexing-legacy -->
```mlr
fn probe([u64] data) -> u64 {
    println(data[0])
    println(data[1])
    println(data[8])
    println(load64(data + 8))
    return 0
}

fn sum_indexed([u64] data) -> u64 {
    u64 total = 0
    u64 i = 0
    u64 n = data.len
    while i < n {
        total = total + data[i]
        i = i + 1
    }
    return total
}

fn sum_load64([u64] data) -> u64 {
    u64 total = 0
    u64 i = 0
    u64 n = data.len
    while i < n {
        total = total + load64(data + i*8)
        i = i + 1
    }
    return total
}

fn main() {
    u64[3] vals
    vals[0] = 0x0102
    vals[1] = 1000
    vals[2] = 1000000
    probe(vals, 3)
    println(sum_indexed(vals, 3))
    vals[0] = 1
    println(sum_indexed(vals, 3))
    println(sum_load64(vals, 3))
    exit(0)
}
```

The indexed sums are `3` (the bytes `02`, `01` and `00` of `0x0102`) and
then `1`; the `load64` sum is the real total. A `[u8]` slice, as in the
example above, is unaffected, since a byte is the element.

**Stores through a slice are one byte wide too, and corrupt the
neighbouring element.** With `v[0] = 1` and `v[1] = 1799` in the caller,
`d[1] = 0x0303` on a `[u64]` slice writes the single byte `0x03` at byte
offset 1, so the caller's `v[0]` becomes `769` and `v[1]` is untouched.
Write a whole element with `store64(data + i*8, value)`, which sets
`v[1]` to `771` and leaves `v[0]` alone:

<!-- fence: slice-wide-element-store-ir -->
```mlr
fn put([u64] d) {
    d[1] = 0x0303
}

fn put64([u64] d) {
    store64(d + 8, 0x0303)
}

fn main() {
    u64[2] v
    v[0] = 1
    v[1] = 1799
    put(v, 2)
    println(v[0])
    println(v[1])
    v[0] = 1
    v[1] = 1799
    put64(v, 2)
    println(v[0])
    println(v[1])
    exit(0)
}
```

<!-- fence: slice-wide-element-store-legacy -->
```mlr
fn put([u64] d) {
    d[1] = 0x0303
}

fn put64([u64] d) {
    store64(d + 8, 0x0303)
}

fn main() {
    u64[2] v
    v[0] = 1
    v[1] = 1799
    put(v, 2)
    println(v[0])
    println(v[1])
    v[0] = 1
    v[1] = 1799
    put64(v, 2)
    println(v[0])
    println(v[1])
    exit(0)
}
```

`769` and `1799` after the slice store; `1` and `771` after the `store64`.

---

## 10. Static variables and constants

### static

<!-- fence: static-counter-tick -->
```mlr
static u64 counter = 0
static u64 gpio_base = 0x3F200000

fn tick() {
    counter = counter + 1
}
```

Static variables live in the data section for the lifetime of the
program, zero-filled by the loader before `main` runs. An `= value`
initializer is read by its first token, and it falls into one of
three cases:

**1. A single literal, of the same kind as the static's declared type,
is baked into the data section and read back correctly.** A literal is
not narrowed to the static's width: `static u8 b = 300` reads back
`300`, not `44`.

<!-- fence: static-init-scalar-and-truncation-ir -->
```mlr
static u64 counter = 42
static u64 truncated = 1 + 1
static u8 wide = 300

fn main() {
    println(counter)
    println(truncated)
    println(wide)
    exit(0)
}
```

<!-- fence: static-init-scalar-and-truncation-legacy -->
```mlr
static u64 counter = 42
static u64 truncated = 1 + 1
static u8 wide = 300

fn main() {
    println(counter)
    println(truncated)
    println(wide)
    exit(0)
}
```

**2. Anything after that first literal token is silently dropped, not
evaluated.** `truncated`'s initializer is the expression `1 + 1`; only
the `1` is taken, so it reads `1`, not `2`. A leading `-` belongs to the
literal and is kept, and `true` is accepted and reads `1`:

<!-- fence: static-init-sign-and-bool-ir -->
```mlr
static i64 a = -1 + 3
static i64 b = -7
static bool t = true

fn main() {
    println(a)
    println(b)
    println(t)
    exit(0)
}
```

<!-- fence: static-init-sign-and-bool-legacy -->
```mlr
static i64 a = -1 + 3
static i64 b = -7
static bool t = true

fn main() {
    println(a)
    println(b)
    println(t)
    exit(0)
}
```

`println` prints the bit patterns of `-1` and `-7` as unsigned
numbers, `18446744073709551615` and `18446744073709551609`; `-1 + 3`
reads `-1`.

**3. Anything else is a hard compile error, not a silent zero.** That
covers a first token that is a name (a `const` or another `static`) or
a call, and a literal of the wrong kind for the static's type. Each has
its own diagnostic:

<!-- fence: static-init-identifier-refused -->
```mlr
const u64 SEVEN = 7
static u64 dst = SEVEN

fn main() {
    println(dst)
    exit(0)
}
```

`a static initialiser must be an integer, character or float literal`;
the same message for a call such as `static u64 dst = seven()`:

<!-- fence: static-init-call-refused -->
```mlr
fn seven() -> u64 { return 7 }
static u64 dst = seven()

fn main() {
    println(dst)
    exit(0)
}
```

A string literal, a float literal into an integer static, and an integer
literal into a float static are refused with their own messages:

<!-- fence: static-init-string-refused -->
```mlr
static u64 s = "hello"

fn main() {
    exit(0)
}
```

<!-- fence: static-init-float-into-int-refused -->
```mlr
static u64 f = 5.0

fn main() {
    exit(0)
}
```

<!-- fence: static-init-int-into-float-refused -->
```mlr
static f64 f = 5

fn main() {
    exit(0)
}
```

`a static cannot be initialised with a string literal`, `a float literal
cannot initialise an integer static (its IEEE-754 bits would be stored
verbatim)` and `an integer literal cannot initialise a float static (its
bits would be read back as IEEE-754); write 5.0, not 5`.

A static **array**'s initializer is refused unconditionally, regardless
of what it contains — there is no literal-array-initializer syntax at
all:

<!-- fence: static-array-init-refused -->
```mlr
static u8[4] buf = 5

fn main() {
    exit(0)
}
```

The real diagnostic is `static array initialisers are not
implemented (the array would be silently zero-filled)` — a refusal that
describes what the compiler no longer does.

A scalar static's own **comparison** operators do not follow its
declared signedness the way a local variable's do — see §4's
`signed-comparison-declaration-site` example, which pins `static i64 g
= -5; g < 3` at `0` (false) on every config.

### const

<!-- fence: const-baud-uart -->
```mlr
const u64 BAUD = 115200
const u64 UART_BASE = 0x3F201000
```

`const` creates a compile-time integer constant. At use sites the value is
inlined — there is no runtime storage. Only a single decimal or `0x`
literal is safe as its value. Everything else measured compiles without
a diagnostic and gives a wrong value, and unlike a `static` initializer
none of it is refused. An expression keeps only its first literal:

<!-- fence: const-multiply-first-token-ir -->
```mlr
const u64 X = 5 * 2
const u64 Y = 0x1F

fn main() {
    println(X)
    println(Y)
    exit(0)
}
```

<!-- fence: const-multiply-first-token-legacy -->
```mlr
const u64 X = 5 * 2
const u64 Y = 0x1F

fn main() {
    println(X)
    println(Y)
    exit(0)
}
```

`5`, not `10`; a plain `0x1F` is `31`. A name or a `sizeof` as the value gives `0`, where the
same name as a `static` initializer is a hard error:

<!-- fence: const-name-and-sizeof-silent-zero-ir -->
```mlr
const u64 A = 7
const u64 B = A
const u64 K = sizeof(u64)

fn main() {
    println(B)
    println(K)
    exit(0)
}
```

<!-- fence: const-name-and-sizeof-silent-zero-legacy -->
```mlr
const u64 A = 7
const u64 B = A
const u64 K = sizeof(u64)

fn main() {
    println(B)
    println(K)
    exit(0)
}
```

Malformed literal forms are accepted too, in a `const` and in a
`static` alike, with the same wrong values: `0X1F` (capital `X`) is
`0`, `0b1010` is `0`, `1_0` is `1`, and `0x_1F` is `72`, a value that
reading only the first token does not explain:

<!-- fence: const-malformed-literals-ir -->
```mlr
const u64 A = 0X1F
const u64 B = 0b1010
const u64 C = 1_0
const u64 D = 0x_1F

fn main() {
    println(A)
    println(B)
    println(C)
    println(D)
    exit(0)
}
```

<!-- fence: const-malformed-literals-legacy -->
```mlr
const u64 A = 0X1F
const u64 B = 0b1010
const u64 C = 1_0
const u64 D = 0x_1F

fn main() {
    println(A)
    println(B)
    println(C)
    println(D)
    exit(0)
}
```

<!-- fence: static-malformed-literals-ir -->
```mlr
static u64 A = 0X1F
static u64 B = 0b1010
static u64 C = 1_0
static u64 D = 0x_1F

fn main() {
    println(A)
    println(B)
    println(C)
    println(D)
    exit(0)
}
```

<!-- fence: static-malformed-literals-legacy -->
```mlr
static u64 A = 0X1F
static u64 B = 0b1010
static u64 C = 1_0
static u64 D = 0x_1F

fn main() {
    println(A)
    println(B)
    println(C)
    println(D)
    exit(0)
}
```

In an ordinary local initializer the same three spellings are refused,
each as a stray identifier after a `0` or `1`:

<!-- fence: local-0x1f-refused -->
```mlr
fn main() {
    u64 a = 0X1F
    println(a)
    exit(0)
}
```

<!-- fence: local-1_0-refused -->
```mlr
fn main() {
    u64 a = 1_0
    println(a)
    exit(0)
}
```

<!-- fence: local-0b1010-refused -->
```mlr
fn main() {
    u64 a = 0b1010
    println(a)
    exit(0)
}
```

`use of undeclared identifier 'X1F'`, `'_0'` and `'b1010'`. Write
decimal or lower-case `0x` literals, and put computed values in code.

---

## 11. Pointer operations

MLRift has no dedicated pointer type. Addresses are just `u64` values. To
read or write memory at an address, use the pointer built-ins:

### The easy way

<!-- fence: pointer-load-store -->
```mlr
u64 v = load64(addr)          // read a 64-bit value
u32 x = load32(addr)          // read a 32-bit value
u16 h = load16(addr)          // read a 16-bit value
u8  b = load8(addr)           // read a single byte

store64(addr, 0xDEADBEEF)     // write 64 bits
store32(addr, 0x1234)         // write 32 bits
store16(addr, 0x5678)         // write 16 bits
store8(addr, 0xAA)            // write 1 byte
```

The load builtins zero-extend the read into a full `u64`. The store
builtins write exactly the specified width.

### The verbose way (unsafe blocks)

You can also write the raw pointer syntax:

<!-- fence: unsafe-ptr-load-store -->
```mlr
u64 val = 0
unsafe { *(addr as u32) -> val }     // load
unsafe { *(addr as u8)  = some_byte } // store
```

The cast type determines access width. Supported cast types:
`u8`, `u16`, `u32`, `u64`, `i8`, `i16`, `i32`, `i64` (plus the long
forms `uint8`..`int64`). A signed cast type does not sign-extend a load:
a byte of `0xFF` loaded through `i8` is `255`, and `0xFFFF` through
`i16` is `65535`:

<!-- fence: unsafe-signed-load-no-sign-extend-ir -->
```mlr
fn main() {
    u8[16] scratch
    u64 addr = scratch
    u64 addr2 = addr + 8
    store8(addr, 0xFF)
    store16(addr2, 0xFFFF)
    u64 a = 0
    u64 b = 0
    unsafe { *(addr as i8) -> a }
    unsafe { *(addr2 as i16) -> b }
    println(a)
    println(b)
    exit(0)
}
```

<!-- fence: unsafe-signed-load-no-sign-extend-legacy -->
```mlr
fn main() {
    u8[16] scratch
    u64 addr = scratch
    u64 addr2 = addr + 8
    store8(addr, 0xFF)
    store16(addr2, 0xFFFF)
    u64 a = 0
    u64 b = 0
    unsafe { *(addr as i8) -> a }
    unsafe { *(addr2 as i16) -> b }
    println(a)
    println(b)
    exit(0)
}
```

An `unsafe { ... }` block is not a general scope, and
**it takes exactly one pointer operation, not "one or more" — a second
statement inside the same block is a parse error**, not a second
operation performed:

<!-- fence: unsafe-two-statements-refused -->
```mlr
fn main() {
    u8[64] scratch
    u64 addr = scratch
    u32 v1 = 0
    unsafe {
        *(addr as u32) -> v1
        *(addr as u8) = 5
    }
    println(v1)
    exit(0)
}
```

The real diagnostic: `expected '}', got token`, pointing at the second
statement's own line. An empty block and a statement that is not a
pointer operation are parse errors as well:

<!-- fence: unsafe-empty-refused -->
```mlr
fn main() {
    unsafe { }
    exit(0)
}
```

<!-- fence: unsafe-non-pointer-refused -->
```mlr
fn main() {
    u64 x = 0
    unsafe { x = 5 }
    println(x)
    exit(0)
}
```

`expected token, got '}'` for the empty block, and `expected token, got
identifier 'x'` for the assignment. Write two separate `unsafe { ... }`
blocks where two operations are needed, as the load-and-store example
above does.

There is a third pointer-statement form beyond load (`->`) and store
(`=`): a **compound store**, `*(addr as TYPE) OP= val`, for all ten
compound-assignment operators (`+= -= *= /= %= &= |= ^= <<= >>=`). It
reads, modifies and writes back in one statement, still counting as the
block's one pointer operation:

<!-- fence: unsafe-compound-store-ir -->
```mlr
fn main() {
    u8[64] scratch
    u64 addr = scratch
    unsafe { *(addr as u32) = 10 }
    unsafe { *(addr as u32) += 5 }
    u32 v = 0
    unsafe { *(addr as u32) -> v }
    println(v)
    exit(0)
}
```

<!-- fence: unsafe-compound-store-legacy -->
```mlr
fn main() {
    u8[64] scratch
    u64 addr = scratch
    unsafe { *(addr as u32) = 10 }
    unsafe { *(addr as u32) += 5 }
    u32 v = 0
    unsafe { *(addr as u32) -> v }
    println(v)
    exit(0)
}
```

`15` (`10 + 5`) on every config.

The `load*` / `store*` builtins are equivalent and much easier to read —
prefer them unless you have a reason to use `unsafe` blocks.

---

## 12. Volatile and atomic

### Volatile: MMIO-safe loads and stores

For memory-mapped I/O you want an access that is really performed, at the
width you asked for, and ordered against the accesses around it. MLRift has
two spellings for it: the `vload*` / `vstore*` builtins and the
`volatile { ... }` block. **They are not equivalent, and what either one emits
depends on the architecture and on the backend** — the default backend and
`--legacy` differ on x86_64 and on arm64. This section records what each form
actually emits, as measured on the current compiler, including the places where
that is wrong.

<!-- fence: volatile-load-store -->
```mlr
u32 v = vload32(mmio_addr)
vstore32(mmio_addr, 0x01)
```

All widths are available:
`vload8`, `vload16`, `vload32`, `vload64`, `vstore8`..`vstore64`. The load
builtins zero-extend into a `u64` (`vload8` of a `0x88` byte is `136`, not a
negative number), and the store builtins write exactly the width named —
except on arm64's default backend, covered below.

### What each form emits

Counted from the compiled program with `objdump`, `llvm-objdump` and the
compiler's own `--emit=asm` listing (the fences below do the counting):

| form | x86_64, default | x86_64, `--legacy` | arm64, default | arm64, `--legacy` |
|---|---|---|---|---|
| `vload*` | width-correct load, then `mfence` | same | `LDAR` (always 64-bit), no barrier | width-correct load, then `DSB SY` |
| `vstore*` | `mfence`, then width-correct store | same | `STLR` (always 64-bit), no barrier | `DSB SY`, then width-correct store |
| `volatile { *(a as T) -> v }` | load only | load, then `mfence` | plain load, no barrier | load, then `DSB SY` |
| `volatile { *(a as T) = v }` | store only | `mfence`, then store | plain store, no barrier | `DMB ISH`, then store |
| `volatile { *(a as T) OP= v }` | `mfence` after the load, nothing around the store | same | `LDAR` (64-bit) load, plain store | `DSB SY` after the load, nothing around the store |
| `dsb()` / `dmb()` | `mfence` | `mfence` | `DSB SY` / `DMB ISH` | same |

What to take from it:

- On **x86_64** the builtins emit the same pattern on both backends: a
  width-correct `mov` with an `mfence` after a load and before a store.
- On **arm64 with `--legacy`** the builtins are a width-correct load or store
  bracketed by `DSB SY`, which waits for the access to complete.
- On **arm64 with the default backend** the builtins emit no barrier
  instruction at all. `LDAR` and `STLR` are the acquire and release forms of
  load and store: they order the access against other accesses, but they do not
  wait for it to complete the way `DSB SY` does. If the code needs a device
  write to have *completed* before it goes on — the usual case when it pokes a
  register and then waits for the effect — add an explicit `dsb()`. It emits
  `DSB SY` on arm64 on both backends (and `mfence` on x86_64).

The census, one program per claim:

<!-- fence: volatile-barrier-census -->
```sh
sh -c "printf 'fn main() { u64 a = 4096 u32 v = vload32(a) vstore32(a, 1) exit(v) }' > vol.mlr"
sh -c 'mlrc vol.mlr --arch=x86_64 --emit=asm -o v1.s && grep -ac "mfence" v1.s | grep -qx 2'
sh -c 'mlrc vol.mlr --arch=x86_64 --legacy --emit=asm -o v2.s && grep -ac "mfence" v2.s | grep -qx 2'
sh -c 'mlrc vol.mlr --arch=x86_64 -o v1 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 v1 | grep -oE "mfence|,DWORD PTR|DWORD PTR \[[a-z0-9]*\]," | sed "s/mfence/F/;s/,DWORD PTR/L/;s/DWORD PTR.*/S/" | tr -d "[:space:]" | grep -qx LFFS'
sh -c 'mlrc vol.mlr --arch=x86_64 --legacy -o v2 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 v2 | grep -oE "mfence|,DWORD PTR|DWORD PTR \[[a-z0-9]*\]," | sed "s/mfence/F/;s/,DWORD PTR/L/;s/DWORD PTR.*/S/" | tr -d "[:space:]" | grep -qx LFFS'
sh -c 'mlrc vol.mlr --arch=arm64 -o v3 && llvm-objdump -D --triple=aarch64 v3 | grep -cE "ldar|stlr" | grep -qx 2'
sh -c 'mlrc vol.mlr --arch=arm64 -o v3 && llvm-objdump -D --triple=aarch64 v3 > v3.d && grep -q "svc" v3.d && ! grep -qE "dsb|dmb" v3.d'
sh -c 'mlrc vol.mlr --arch=arm64 --legacy -o v4 && llvm-objdump -D --triple=aarch64 v4 | grep -cE "dsb.sy" | grep -qx 2'
sh -c 'mlrc vol.mlr --arch=arm64 --legacy -o v4 && llvm-objdump -D --triple=aarch64 v4 > v4.d && grep -q "svc" v4.d && ! grep -qE "ldar|stlr" v4.d'
sh -c 'mlrc vol.mlr --arch=arm64 --legacy -o v4 && llvm-objdump -D --triple=aarch64 v4 | grep -oE "ldr.w[0-9]+, \[x[0-9]+\]|dsb|str.w[0-9]+" | sed "s/^ldr.*/L/;s/dsb/F/;s/^str.*/S/" | tr -d "[:space:]" | grep -qx LFFS'
sh -c "printf 'fn main() { dsb() dmb() exit(0) }' > bar.mlr"
sh -c 'mlrc bar.mlr --arch=x86_64 --emit=asm -o b1.s && grep -ac "mfence" b1.s | grep -qx 2'
sh -c 'mlrc bar.mlr --arch=x86_64 --legacy --emit=asm -o b2.s && grep -ac "mfence" b2.s | grep -qx 2'
sh -c 'mlrc bar.mlr --arch=arm64 -o b3 && llvm-objdump -D --triple=aarch64 b3 | grep -cE "dsb.sy|dmb.ish" | grep -qx 2'
sh -c 'mlrc bar.mlr --arch=arm64 --legacy -o b4 && llvm-objdump -D --triple=aarch64 b4 | grep -cE "dsb.sy|dmb.ish" | grep -qx 2'
sh -c 'mlrc bar.mlr --arch=arm64 -o b3 && llvm-objdump -D --triple=aarch64 b3 | grep -oE "dsb|dmb" | sed "s/dsb/D/;s/dmb/M/" | tr -d "[:space:]" | grep -qx DM'
sh -c 'mlrc bar.mlr --arch=arm64 --legacy -o b4 && llvm-objdump -D --triple=aarch64 b4 | grep -oE "dsb|dmb" | sed "s/dsb/D/;s/dmb/M/" | tr -d "[:space:]" | grep -qx DM'
sh -c 'mlrc vol.mlr --arch=arm64 --emit=asm -o v3.s && grep -aq "svc" v3.s && ! grep -aqi ldar v3.s'
```

The `--emit=asm` listing prints no mnemonic for the `LDAR` and `STLR` words
(the last line of the fence pins that: it finds none), which is why the arm64
lines use `llvm-objdump`.

#### arm64, default backend: the width is ignored

Every `vload*` and `vstore*` on arm64's default backend is a **64-bit** access,
whatever the suffix says. `vload8` reads eight bytes and `vstore8` writes eight,
overwriting its seven neighbours. The other three configurations are
width-correct. The fence builds one program four ways: it fills a word with
`0x1122334455667788`, another with all ones, does `vstore8(a + 8, 0xAA)`, and
prints `vload8`, `vload32`, and the second word.

<!-- fence: volatile-width-per-backend -->
```sh
sh -c "printf 'fn main() { u8[16] s u64 a = s store64(a, 0x1122334455667788) store64(a + 8, 0xFFFFFFFFFFFFFFFF) vstore8(a + 8, 0xAA) println(vload8(a)) println(vload32(a)) println(load64(a + 8)) exit(0) }' > w.mlr"
sh -c 'mlrc w.mlr --arch=x86_64 -o w1 && ./w1 | paste -sd" " | grep -qx "136 1432778632 18446744073709551530"'
sh -c 'mlrc w.mlr --arch=x86_64 --legacy -o w2 && ./w2 | paste -sd" " | grep -qx "136 1432778632 18446744073709551530"'
sh -c 'mlrc w.mlr --arch=arm64 --legacy -o w3 && qemu-aarch64-static ./w3 | paste -sd" " | grep -qx "136 1432778632 18446744073709551530"'
sh -c 'mlrc w.mlr --arch=arm64 -o w4 && qemu-aarch64-static ./w4 | paste -sd" " | grep -qx "1234605616436508552 1234605616436508552 170"'
```

x86_64 (either backend) and arm64 `--legacy` print `136`, `1432778632` and
`18446744073709551530` — the low byte, the low four bytes, and the all-ones word
with only its low byte replaced. Arm64's default backend prints
`1234605616436508552` twice (the whole word, `0x1122334455667788`) and `170`
(the whole second word, now `0xAA`). Until this is fixed, `--legacy` is the
only backend choice for which the `vload*` / `vstore*` builtins are
width-correct and barriered on both architectures; the default backend is
correct on x86_64 only.

### The block form is not the same thing

`volatile { *(addr as T) = val }` and `volatile { *(addr as T) -> dest }` look
like the builtins' block spelling. They are not. Measured:

**The barriers differ from the builtins'** — the table above has the rows. On the
default backend (both architectures) the plain block load and store have no
barrier at all; on
`--legacy` the arm64 store barrier is `DMB ISH`, not the builtin's `DSB SY`.
The block form is width-correct on every configuration, including arm64's
default backend, where the builtins are not.

<!-- fence: volatile-block-barrier-census -->
```sh
sh -c "printf 'fn main() { u64 a = 4096 u64 w = 0 volatile { *(a as u32) -> w } volatile { *(a as u32) = 1 } exit(w) }' > blk.mlr"
sh -c 'mlrc blk.mlr --arch=x86_64 --emit=asm -o k1.s && grep -aq "syscall" k1.s && ! grep -aq "mfence" k1.s'
sh -c 'mlrc blk.mlr --arch=x86_64 --legacy --emit=asm -o k2.s && grep -ac "mfence" k2.s | grep -qx 2'
sh -c 'mlrc blk.mlr --arch=x86_64 --legacy -o k2 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 k2 | grep -oE "mfence|,DWORD PTR|DWORD PTR \[[a-z0-9]*\]," | sed "s/mfence/F/;s/,DWORD PTR/L/;s/DWORD PTR.*/S/" | tr -d "[:space:]" | grep -qx LFFS'
sh -c 'mlrc blk.mlr --arch=arm64 -o k3 && llvm-objdump -D --triple=aarch64 k3 > k3.d && grep -q "svc" k3.d && ! grep -qE "ldar|stlr|dsb|dmb" k3.d'
sh -c 'mlrc blk.mlr --arch=arm64 --legacy -o k4 && llvm-objdump -D --triple=aarch64 k4 | grep -cE "dsb.sy" | grep -qx 1'
sh -c 'mlrc blk.mlr --arch=arm64 --legacy -o k4 && llvm-objdump -D --triple=aarch64 k4 | grep -cE "dmb.ish" | grep -qx 1'
sh -c 'mlrc blk.mlr --arch=arm64 --legacy -o k4 && llvm-objdump -D --triple=aarch64 k4 | grep -oE "ldr.w[0-9]+, \[x[0-9]+\]|dsb|dmb|str.w[0-9]+" | sed "s/^ldr.*/L/;s/dsb/D/;s/dmb/M/;s/^str.*/S/" | tr -d "[:space:]" | grep -qx LDMS'
sh -c 'mlrc blk.mlr --arch=arm64 -o k3 && llvm-objdump -D --triple=aarch64 k3 | grep -cE "ldr.w|str.w" | grep -qx 2'
sh -c "printf 'fn main() { u64 a = 4096 u64 w = 0 u64 x = 0 volatile { *(a as u8) -> w } volatile { *(a as u16) -> x } volatile { *(a as u8) = 1 } volatile { *(a as u16) = 2 } exit(w + x) }' > bw.mlr"
sh -c 'mlrc bw.mlr --arch=x86_64 -o n1 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 n1 | grep -v rsp | grep -c "BYTE PTR" | grep -qx 2'
sh -c 'mlrc bw.mlr --arch=x86_64 -o n1 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 n1 | grep -v rsp | grep -cE "[, ]WORD PTR" | grep -qx 2'
sh -c 'mlrc bw.mlr --arch=x86_64 --legacy -o n2 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 n2 | grep -v rsp | grep -c "BYTE PTR" | grep -qx 2'
sh -c 'mlrc bw.mlr --arch=x86_64 --legacy -o n2 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 n2 | grep -v rsp | grep -cE "[, ]WORD PTR" | grep -qx 2'
sh -c 'mlrc bw.mlr --arch=arm64 -o n3 && llvm-objdump -D --triple=aarch64 n3 | grep -cE "ldrb|ldrh|strb|strh" | grep -qx 4'
sh -c 'mlrc bw.mlr --arch=arm64 --legacy -o n4 && llvm-objdump -D --triple=aarch64 n4 | grep -cE "ldrb|ldrh|strb|strh" | grep -qx 4'
```

**The compound form `volatile { *(a as T) OP= v }` barriers only its read half.**
The store half of the read-modify-write has no barrier on any configuration:

<!-- fence: volatile-block-compound-census -->
```sh
sh -c "printf 'fn main() { u64 a = 4096 volatile { *(a as u32) += 5 } exit(0) }' > cmp.mlr"
sh -c 'mlrc cmp.mlr --arch=x86_64 --emit=asm -o c1.s && grep -ac "mfence" c1.s | grep -qx 1'
sh -c 'mlrc cmp.mlr --arch=x86_64 --legacy --emit=asm -o c2.s && grep -ac "mfence" c2.s | grep -qx 1'
sh -c 'mlrc cmp.mlr --arch=arm64 -o c3 && llvm-objdump -D --triple=aarch64 c3 | grep -cE "ldar" | grep -qx 1'
sh -c 'mlrc cmp.mlr --arch=arm64 -o c3 && llvm-objdump -D --triple=aarch64 c3 > c3.d && grep -q "svc" c3.d && ! grep -qE "stlr|dsb|dmb" c3.d'
sh -c 'mlrc cmp.mlr --arch=arm64 --legacy -o c4 && llvm-objdump -D --triple=aarch64 c4 | grep -cE "dsb.sy" | grep -qx 1'
sh -c 'mlrc cmp.mlr --arch=arm64 --legacy -o c4 && llvm-objdump -D --triple=aarch64 c4 > c4.d && grep -q "svc" c4.d && ! grep -qE "dmb|stlr" c4.d'
```

**A non-volatile `unsafe` load can get a volatile barrier on `--legacy`.**
`unsafe { *(a as f64) -> x }` — nothing volatile about it — is followed by a
barrier on `--legacy`: `mfence` on x86_64 and `DSB SY` on arm64. The default
backend emits neither. (Only the `f64` case was measured.)

<!-- fence: unsafe-float-load-legacy-barrier -->
```sh
sh -c "printf 'fn main() { u8[16] s u64 a = s f64 x = 0.0 unsafe { *(a as f64) -> x } exit(0) }' > uf.mlr"
sh -c 'mlrc uf.mlr --arch=x86_64 --emit=asm -o u1.s && grep -aq "syscall" u1.s && ! grep -aq "mfence" u1.s'
sh -c 'mlrc uf.mlr --arch=x86_64 --legacy --emit=asm -o u2.s && grep -ac "mfence" u2.s | grep -qx 1'
sh -c 'mlrc uf.mlr --arch=arm64 -o u3 && llvm-objdump -D --triple=aarch64 u3 > u3.d && grep -q "svc" u3.d && ! grep -qE "ldar|dsb|dmb" u3.d'
sh -c 'mlrc uf.mlr --arch=arm64 --legacy -o u4 && llvm-objdump -D --triple=aarch64 u4 | grep -cE "dsb.sy" | grep -qx 1'
sh -c 'mlrc uf.mlr --arch=arm64 --legacy -o u4 && llvm-objdump -D --triple=aarch64 u4 | grep -cE "ldar|dsb|dmb" | grep -qx 1'
```

**On the default backend, a block load's destination is typed as a float.** The
bits are intact — `exit(w + 1)` exits `6` for a `5` in memory, on every
configuration — but `println(w)` and a plain `u64` copy of it print the value as
an `f64`: `0.000000`. An `unsafe` load of the same word prints `5`, and so does
the block load on `--legacy`:

<!-- fence: volatile-block-dest-f64 -->
```sh
sh -c "printf 'fn main() { u8[16] s u64 a = s store64(a, 5) u64 w = 0 volatile { *(a as u32) -> w } println(w) u64 t = w println(t) exit(0) }' > dst.mlr"
sh -c 'mlrc dst.mlr --arch=x86_64 -o d1 && ./d1 | paste -sd" " | grep -qx "0.000000 0.000000"'
sh -c 'mlrc dst.mlr --arch=x86_64 --legacy -o d2 && ./d2 | paste -sd" " | grep -qx "5 5"'
sh -c 'mlrc dst.mlr --arch=arm64 -o d3 && qemu-aarch64-static ./d3 | paste -sd" " | grep -qx "0.000000 0.000000"'
sh -c 'mlrc dst.mlr --arch=arm64 --legacy -o d4 && qemu-aarch64-static ./d4 | paste -sd" " | grep -qx "5 5"'
sh -c "printf 'fn main() { u8[16] s u64 a = s store64(a, 5) u64 w = 0 volatile { *(a as u32) -> w } exit(w + 1) }' > ex.mlr"
sh -c 'mlrc ex.mlr --arch=x86_64 -o x1 && ./x1; test $? -eq 6'
sh -c 'mlrc ex.mlr --arch=x86_64 --legacy -o x2 && ./x2; test $? -eq 6'
sh -c 'mlrc ex.mlr --arch=arm64 -o x3 && qemu-aarch64-static ./x3; test $? -eq 6'
sh -c 'mlrc ex.mlr --arch=arm64 --legacy -o x4 && qemu-aarch64-static ./x4; test $? -eq 6'
sh -c "printf 'fn main() { u8[16] s u64 a = s store64(a, 5) u64 w = 0 unsafe { *(a as u32) -> w } println(w) exit(0) }' > uns.mlr"
sh -c 'mlrc uns.mlr --arch=x86_64 -o y1 && ./y1 | grep -qx 5'
sh -c 'mlrc uns.mlr --arch=x86_64 --legacy -o y2 && ./y2 | grep -qx 5'
sh -c 'mlrc uns.mlr --arch=arm64 -o y3 && qemu-aarch64-static ./y3 | grep -qx 5'
sh -c 'mlrc uns.mlr --arch=arm64 --legacy -o y4 && qemu-aarch64-static ./y4 | grep -qx 5'
```

**On the default backend, a block load whose destination is never read is
deleted** — the access is not performed, so a load that exists only for its
side effect (reading a status register to clear it, say) silently does nothing.
`unsafe { *(a as T) -> w }` is deleted the same way. `--legacy` performs both
loads, and so does `vload32` on every configuration. The address `4096` is
unmapped in an ordinary process, so a performed load is a segmentation fault
(exit status 139 from the shell) and a deleted one exits 0:

<!-- fence: volatile-block-dead-load -->
```sh
sh -c "printf 'fn main() { u64 a = 4096 u64 w = 0 volatile { *(a as u32) -> w } println(7) exit(0) }' > dead.mlr"
sh -c 'mlrc dead.mlr --arch=x86_64 -o e1 && ./e1 | grep -qx 7'
sh -c 'mlrc dead.mlr --arch=arm64 -o e3 && qemu-aarch64-static ./e3 | grep -qx 7'
sh -c 'mlrc dead.mlr --arch=x86_64 --legacy -o e2 && ./e2; test $? -eq 139'
sh -c 'mlrc dead.mlr --arch=arm64 --legacy -o e4 && qemu-aarch64-static ./e4; test $? -eq 139'
sh -c "printf 'fn main() { u64 a = 4096 u64 w = 0 unsafe { *(a as u32) -> w } println(7) exit(0) }' > deadu.mlr"
sh -c 'mlrc deadu.mlr --arch=x86_64 -o h1 && ./h1 | grep -qx 7'
sh -c 'mlrc deadu.mlr --arch=arm64 -o h3 && qemu-aarch64-static ./h3 | grep -qx 7'
sh -c 'mlrc deadu.mlr --arch=x86_64 --legacy -o h2 && ./h2; test $? -eq 139'
sh -c 'mlrc deadu.mlr --arch=arm64 --legacy -o h4 && qemu-aarch64-static ./h4; test $? -eq 139'
sh -c "printf 'fn main() { u64 a = 4096 u32 v = vload32(a) exit(0) }' > live.mlr"
sh -c 'mlrc live.mlr --arch=x86_64 -o f1 && ./f1; test $? -eq 139'
sh -c 'mlrc live.mlr --arch=arm64 -o f3 && qemu-aarch64-static ./f3; test $? -eq 139'
sh -c 'mlrc live.mlr --arch=x86_64 --legacy -o f2 && ./f2; test $? -eq 139'
sh -c 'mlrc live.mlr --arch=arm64 --legacy -o f4 && qemu-aarch64-static ./f4; test $? -eq 139'
```

**The destination of a block load may be undeclared on the default backend, and
is an error on `--legacy`.** This is the same split as an undeclared assignment
(§3): the default backend declares the name implicitly, as the float above;
`--legacy` refuses it as soon as it is used:

<!-- fence: volatile-block-undeclared-dest -->
```sh
sh -c "printf 'fn main() { u8[16] s u64 a = s volatile { *(a as u32) -> w } println(w) exit(0) }' > und.mlr"
sh -c 'mlrc und.mlr --arch=x86_64 -o g1 && ./g1 | grep -qx 0.000000'
sh -c 'mlrc und.mlr --arch=arm64 -o g3 && qemu-aarch64-static ./g3 | grep -qx 0.000000'
sh -c 'mlrc und.mlr --arch=x86_64 --legacy -o g2 2>&1 | grep -q "undeclared identifier"'
sh -c 'mlrc und.mlr --arch=arm64 --legacy -o g4 2>&1 | grep -q "undeclared identifier"'
```

For MMIO, prefer the builtins, and on arm64's default backend add `dsb()` where
completion matters.

### Atomic operations

Lock-free atomic primitives are available as builtins:

<!-- fence: atomic-ops -->
```mlr
u64 v = atomic_load(addr)
atomic_store(addr, v)
u64 ok  = atomic_cas(addr, expected, desired)   // 1 if swapped, 0 if not
u64 old = atomic_add(addr, delta)               // returns the OLD value
u64 old = atomic_sub(addr, delta)
u64 old = atomic_and(addr, mask)
u64 old = atomic_or(addr, mask)
u64 old = atomic_xor(addr, mask)
```

These compile to `LOCK`-prefixed instructions on x86_64 and `LDAXR`/`STLXR`
exclusive pairs on ARM64, for `atomic_cas` and the read-modify-write family;
`atomic_load` and `atomic_store` are the exceptions, and the table below has
them.

`atomic_cas` returns `1` on success, `0` on
failure.

The two return conventions differ, and mixing them up is silent: `atomic_cas`
returns a *condition* (`1` or `0`), not the previous value, while `atomic_add`,
`atomic_sub`, `atomic_and`, `atomic_or` and `atomic_xor` return the **previous
value**. A failed `atomic_cas` leaves memory unchanged. The fence runs the
builtins on all four configurations. The program prints
`5 1 9 0 9 9 10 7 255 15 63 62`: `atomic_load` (`5`); the successful
`atomic_cas(a, 7, 9)` (`1`), then the word, now `9`; the failed
`atomic_cas(a, 7, 11)` (`0`), then the word, still `9`; `atomic_add(a, 1)`
returning the old `9`; `atomic_sub(a, 3)` returning the old `10`, then the word,
now `7`; and, from `255`, `atomic_and` returning `255`, `atomic_or` returning
`15`, `atomic_xor` returning `63`, then the word, now `62`:

<!-- fence: atomic-results -->
```sh
sh -c "printf 'fn main() { u8[64] s u64 a = s store64(a, 5) println(atomic_load(a)) atomic_store(a, 7) println(atomic_cas(a, 7, 9)) println(load64(a)) println(atomic_cas(a, 7, 11)) println(load64(a)) println(atomic_add(a, 1)) println(atomic_sub(a, 3)) println(load64(a)) store64(a, 255) println(atomic_and(a, 15)) println(atomic_or(a, 48)) println(atomic_xor(a, 1)) println(load64(a)) exit(0) }' > at.mlr"
sh -c 'mlrc at.mlr --arch=x86_64 -o a1 && ./a1 | paste -sd" " | grep -qx "5 1 9 0 9 9 10 7 255 15 63 62"'
sh -c 'mlrc at.mlr --arch=x86_64 --legacy -o a2 && ./a2 | paste -sd" " | grep -qx "5 1 9 0 9 9 10 7 255 15 63 62"'
sh -c 'mlrc at.mlr --arch=arm64 -o a3 && qemu-aarch64-static ./a3 | paste -sd" " | grep -qx "5 1 9 0 9 9 10 7 255 15 63 62"'
sh -c 'mlrc at.mlr --arch=arm64 --legacy -o a4 && qemu-aarch64-static ./a4 | paste -sd" " | grep -qx "5 1 9 0 9 9 10 7 255 15 63 62"'
```

All eight operate on a full 64-bit word: `atomic_add(a, 1)` on a word holding
`0xFFFFFFFF` carries into bit 32, `atomic_load` returns all eight bytes of a
word, and `atomic_store` of `0xAABB` over an all-ones word leaves `0xAABB`, not
`0xFFFFFFFFFFFFAABB`.

<!-- fence: atomic-is-64-bit -->
```sh
sh -c "printf 'fn main() { u8[64] s u64 a = s store64(a, 0xFFFFFFFF) atomic_add(a, 1) println(load64(a)) store64(a + 16, 0x1122334455667788) println(atomic_load(a + 16)) store64(a + 24, 0xFFFFFFFFFFFFFFFF) atomic_store(a + 24, 0xAABB) println(load64(a + 24)) exit(0) }' > wd.mlr"
sh -c 'mlrc wd.mlr --arch=x86_64 -o b1 && ./b1 | paste -sd" " | grep -qx "4294967296 1234605616436508552 43707"'
sh -c 'mlrc wd.mlr --arch=x86_64 --legacy -o b2 && ./b2 | paste -sd" " | grep -qx "4294967296 1234605616436508552 43707"'
sh -c 'mlrc wd.mlr --arch=arm64 -o b3 && qemu-aarch64-static ./b3 | paste -sd" " | grep -qx "4294967296 1234605616436508552 43707"'
sh -c 'mlrc wd.mlr --arch=arm64 --legacy -o b4 && qemu-aarch64-static ./b4 | paste -sd" " | grep -qx "4294967296 1234605616436508552 43707"'
```

What is emitted, by counting instructions in the disassembly:

| builtin | x86_64 | arm64 (both backends) |
|---|---|---|
| `atomic_load` | plain load, then `mfence` (both backends) | `LDAR` |
| `atomic_store` | default backend: `xchg [ptr], reg` through a scratch register, with no `LOCK` prefix (an `xchg` with memory is locked anyway); `--legacy`: `LOCK`-prefixed `xchg` | `STLR` |
| `atomic_cas` | `LOCK CMPXCHG` | `LDAXR` / `STLXR` retry loop |
| `atomic_add`, `atomic_sub` | `LOCK XADD` | `LDAXR` / `STLXR` retry loop |
| `atomic_and`, `atomic_or`, `atomic_xor` | `LOCK CMPXCHG` | `LDAXR` / `STLXR` retry loop |

The arm64 forms are `LDAXR`/`STLXR` — the acquire/release exclusives — not the
plain `LDXR`/`STXR`; the fences count zero of the plain forms.

**Every atomic is sequentially consistent on both architectures**, including
the store→load pattern (store your flag, then load another thread's): on
x86_64 because `atomic_store` is an `xchg`, a full barrier (the suite's
`store_buffering_litmus_atomic_x86_64` row measures it), on ARM64 because a
later `LDAR` cannot pass an earlier `STLR`. **No atomic changes its value
operand**: after `atomic_store(p, v)` or `old = atomic_add(p, v)` the variable
`v` still holds what it held before the call.

**What the `mfence` after an x86_64 `atomic_load` does — and does not.** For
ordinary (write-back) memory it adds nothing: x86 never reorders a load with a
later load or a later store. What it still orders is a load from
write-combining or otherwise weakly-ordered memory before the accesses after
it. It does **not** make an earlier plain store (`store64`, or a store inside
an `asm` block) visible before the load — the fence comes after the load. If a
plain store must be ordered before a later load, make the store an
`atomic_store` or put `dmb()` between them.

<!-- fence: atomic-instruction-census -->
```sh
sh -c "printf 'fn main() { u8[16] s u64 a = s store64(a, 5) u64 v = atomic_load(a) atomic_store(a, 7) u64 c = atomic_cas(a, 7, 9) u64 o = atomic_add(a, 1) exit(0) }' > ac.mlr"
sh -c 'mlrc ac.mlr --arch=x86_64 --emit=asm -o x1.s && grep -ac "mfence" x1.s | grep -qx 1'
sh -c 'mlrc ac.mlr --arch=x86_64 --emit=asm -o x1.s && grep -ac "lock" x1.s | grep -qx 2'
sh -c 'mlrc ac.mlr --arch=x86_64 --legacy --emit=asm -o x2.s && grep -ac "mfence" x2.s | grep -qx 1'
sh -c 'mlrc ac.mlr --arch=x86_64 --legacy --emit=asm -o x2.s && grep -ac "lock" x2.s | grep -qx 3'
sh -c 'mlrc ac.mlr --arch=x86_64 -o z1 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 z1 > z1.d && grep -cE "[[:space:]]xchg +QWORD" z1.d | grep -qx 1 && grep -q "lock cmpxchg" z1.d && ! grep -q "lock xchg" z1.d'
sh -c 'mlrc ac.mlr --arch=x86_64 --legacy -o z2 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 z2 | grep -c "lock xchg QWORD" | grep -qx 1'
sh -c 'mlrc ac.mlr --arch=arm64 -o x3 && llvm-objdump -D --triple=aarch64 x3 | grep -cE "ldar.x|stlr.x" | grep -qx 2'
sh -c 'mlrc ac.mlr --arch=arm64 -o x3 && llvm-objdump -D --triple=aarch64 x3 | grep -cE "ldaxr|stlxr" | grep -qx 4'
sh -c 'mlrc ac.mlr --arch=arm64 -o x3 && llvm-objdump -D --triple=aarch64 x3 > x3.d && grep -q "svc" x3.d && ! grep -qE "ldxr|stxr" x3.d'
sh -c 'mlrc ac.mlr --arch=arm64 --legacy -o x4 && llvm-objdump -D --triple=aarch64 x4 | grep -cE "ldar.x|stlr.x" | grep -qx 2'
sh -c 'mlrc ac.mlr --arch=arm64 --legacy -o x4 && llvm-objdump -D --triple=aarch64 x4 | grep -cE "ldaxr|stlxr" | grep -qx 4'
sh -c 'mlrc ac.mlr --arch=arm64 --legacy -o x4 && llvm-objdump -D --triple=aarch64 x4 > x4.d && grep -q "svc" x4.d && ! grep -qE "ldxr|stxr" x4.d'
sh -c "printf 'fn main() { asm(\"0xC85F7C00\") asm(\"0xC8007C00\") exit(0) }' > plain.mlr"
sh -c 'mlrc plain.mlr --arch=arm64 -o x5 && llvm-objdump -D --triple=aarch64 x5 | grep -cE "ldxr|stxr" | grep -qx 2'
```

<!-- fence: atomic-rmw-instruction-census -->
```sh
sh -c "printf 'fn main() { u8[16] s u64 a = s u64 o1 = atomic_add(a, 1) u64 o2 = atomic_sub(a, 1) u64 o3 = atomic_and(a, 1) u64 o4 = atomic_or(a, 1) u64 o5 = atomic_xor(a, 1) u64 o6 = atomic_cas(a, 1, 2) exit(0) }' > rmw.mlr"
sh -c 'mlrc rmw.mlr --arch=x86_64 -o y1 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 y1 | grep -c "lock xadd QWORD" | grep -qx 2'
sh -c 'mlrc rmw.mlr --arch=x86_64 -o y1 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 y1 | grep -c "lock cmpxchg QWORD" | grep -qx 4'
sh -c 'mlrc rmw.mlr --arch=x86_64 --legacy -o y2 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 y2 | grep -c "lock xadd QWORD" | grep -qx 2'
sh -c 'mlrc rmw.mlr --arch=x86_64 --legacy -o y2 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 y2 | grep -c "lock cmpxchg QWORD" | grep -qx 4'
sh -c 'mlrc rmw.mlr --arch=arm64 -o y3 && llvm-objdump -D --triple=aarch64 y3 | grep -cE "ldaxr.x" | grep -qx 6'
sh -c 'mlrc rmw.mlr --arch=arm64 -o y3 && llvm-objdump -D --triple=aarch64 y3 | grep -cE "stlxr.w[0-9]+, x" | grep -qx 6'
sh -c 'mlrc rmw.mlr --arch=arm64 --legacy -o y4 && llvm-objdump -D --triple=aarch64 y4 | grep -cE "ldaxr.x" | grep -qx 6'
sh -c 'mlrc rmw.mlr --arch=arm64 --legacy -o y4 && llvm-objdump -D --triple=aarch64 y4 | grep -cE "stlxr.w[0-9]+, x" | grep -qx 6'
```

A misaligned address: x86_64 performs the atomic anyway; arm64 faults — a bus
error (exit status 135 from the shell) under `qemu-aarch64-static`, which is
where this was measured:

<!-- fence: atomic-unaligned -->
```sh
sh -c "printf 'fn main() { u8[64] s u64 a = s + 1 atomic_add(a, 1) println(7) exit(0) }' > ua.mlr"
sh -c 'mlrc ua.mlr --arch=x86_64 -o c1 && ./c1 | grep -qx 7'
sh -c 'mlrc ua.mlr --arch=x86_64 --legacy -o c2 && ./c2 | grep -qx 7'
sh -c 'mlrc ua.mlr --arch=arm64 -o c3 && qemu-aarch64-static ./c3; test $? -eq 135'
sh -c 'mlrc ua.mlr --arch=arm64 --legacy -o c4 && qemu-aarch64-static ./c4; test $? -eq 135'
```

---

## 13. Device blocks (MMIO)

For driver code, a `device` block describes a hardware register set at a
fixed base address. A field read or write is a load or store at
`base + offset`, bracketed by the same barriers as `vload*` / `vstore*` —
which, as §12 shows, depends on the architecture and the backend, and is
**wrong in width on arm64's default backend**. These are compile-time
declarations: nothing in this section is executed, because running a register
access would touch whatever lives at that address. The fences only compile the
programs and inspect the machine code.

<!-- fence: device-uart-block -->
```mlr
device UART0 at 0x3F201000 {
    Data   at 0x00 : u32
    Flag   at 0x18 : u32
    IBRD   at 0x24 : u32
    FBRD   at 0x28 : u32
    LCRH   at 0x2C : u32
    Ctrl   at 0x30 : u32 rw
}

fn putc(u8 c) {
    // Spin until TX FIFO has room
    while (UART0.Flag & 0x20) != 0 { }
    UART0.Data = c
}
```

Syntax:

- `device NAME at ADDR { ... }` declares a device rooted at `ADDR`.
- `FIELD at OFFSET : TYPE [rw|ro|wo]` declares a register. The access
  specifier (`rw`, `ro`, `wo`) is parsed and ignored — see below.
- Field types: `u8`, `u16`, `u32`, `u64` (and signed variants). Any other type
  name is **not** refused — see below.

### What a field access emits

One program with four fields (`u8`, `u16`, `u32`, `u64`) and a read and a write
of each:

<!-- fence: device-access-census -->
```sh
sh -c "printf 'device D at 0x100000000 { A at 0 : u8 B at 8 : u16 C at 16 : u32 E at 24 : u64 } fn main() { u64 a = D.A u64 b = D.B u64 c = D.C u64 e = D.E D.A = 1 D.B = 2 D.C = 3 D.E = 4 exit(a + b + c + e) }' > dev.mlr"
sh -c 'mlrc dev.mlr --arch=x86_64 --emit=asm -o d1.s && grep -ac "mfence" d1.s | grep -qx 8'
sh -c 'mlrc dev.mlr --arch=x86_64 --legacy --emit=asm -o d2.s && grep -ac "mfence" d2.s | grep -qx 8'
sh -c 'mlrc dev.mlr --arch=x86_64 -o d1 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 d1 | grep -v rsp | grep -oE "mfence|[a-z0-9]+,[A-Z]+ PTR \[r[a-z0-9+x]*\]|mov +[A-Z]+ PTR \[r[a-z0-9+x]*\]" | sed "s/mfence/F/;s/^mov .*/S/;s/.*,.*PTR.*/L/" | tr -d "[:space:]" | grep -qx LFLFLFLFFSFSFSFS'
sh -c 'mlrc dev.mlr --arch=x86_64 -o d1 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 d1 | grep -v rsp | grep -c "BYTE PTR" | grep -qx 2'
sh -c 'mlrc dev.mlr --arch=x86_64 -o d1 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 d1 | grep -v rsp | grep -cE "[, ]WORD PTR" | grep -qx 2'
sh -c 'mlrc dev.mlr --arch=x86_64 -o d1 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 d1 | grep -v rsp | grep -c "DWORD PTR" | grep -qx 2'
sh -c 'mlrc dev.mlr --arch=x86_64 -o d1 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 d1 | grep -v rsp | grep -c "QWORD PTR" | grep -qx 2'
sh -c 'mlrc dev.mlr --arch=x86_64 -o d1 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 d1 | grep -c "movzx" | grep -qx 2'
sh -c 'mlrc dev.mlr --arch=x86_64 --legacy -o d2 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 d2 | grep -v rsp | grep -oE "mfence|[a-z0-9]+,[A-Z]+ PTR \[r[a-z0-9+x]*\]|mov +[A-Z]+ PTR \[r[a-z0-9+x]*\]" | sed "s/mfence/F/;s/^mov .*/S/;s/.*,.*PTR.*/L/" | tr -d "[:space:]" | grep -qx LFLFLFLFFSFSFSFS'
sh -c 'mlrc dev.mlr --arch=x86_64 --legacy -o d2 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 d2 | grep -v rsp | grep -c "BYTE PTR" | grep -qx 2'
sh -c 'mlrc dev.mlr --arch=x86_64 --legacy -o d2 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 d2 | grep -v rsp | grep -cE "[, ]WORD PTR" | grep -qx 2'
sh -c 'mlrc dev.mlr --arch=x86_64 --legacy -o d2 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 d2 | grep -v rsp | grep -c "DWORD PTR" | grep -qx 2'
sh -c 'mlrc dev.mlr --arch=x86_64 --legacy -o d2 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 d2 | grep -v rsp | grep -c "QWORD PTR" | grep -qx 2'
sh -c 'mlrc dev.mlr --arch=x86_64 --legacy -o d2 && objdump -D -b binary -mi386:x86-64 -M intel --start-address=0x78 d2 | grep -c "movzx" | grep -qx 2'
sh -c 'mlrc dev.mlr --arch=arm64 -o d3 && llvm-objdump -D --triple=aarch64 d3 | grep -cE "ldar.x" | grep -qx 4'
sh -c 'mlrc dev.mlr --arch=arm64 -o d3 && llvm-objdump -D --triple=aarch64 d3 | grep -cE "stlr.x" | grep -qx 4'
sh -c 'mlrc dev.mlr --arch=arm64 -o d3 && llvm-objdump -D --triple=aarch64 d3 > d3.d && grep -q "svc" d3.d && ! grep -qE "ldarb|ldarh|stlrb|stlrh|ldar.w|stlr.w|dsb|dmb" d3.d'
sh -c 'mlrc dev.mlr --arch=arm64 -o d3 && llvm-objdump -D --triple=aarch64 d3 | grep -oE "ldar|stlr" | sed "s/ldar/L/;s/stlr/S/" | tr -d "[:space:]" | grep -qx LLLLSSSS'
sh -c "printf 'fn main() { asm(\"0x08DFFC00\") asm(\"0x48DFFC00\") asm(\"0x889FFC00\") asm(\"0x88DFFC00\") dsb() dmb() exit(0) }' > ctl.mlr"
sh -c 'mlrc ctl.mlr --arch=arm64 -o d5 && llvm-objdump -D --triple=aarch64 d5 | grep -cE "ldarb|ldarh|stlrb|stlrh|ldar.w|stlr.w|dsb|dmb" | grep -qx 6'
sh -c 'mlrc dev.mlr --arch=arm64 --legacy -o d4 && llvm-objdump -D --triple=aarch64 d4 | grep -cE "dsb.sy" | grep -qx 8'
sh -c 'mlrc dev.mlr --arch=arm64 --legacy -o d4 && llvm-objdump -D --triple=aarch64 d4 | grep -cE "ldrb|ldrh|strb|strh" | grep -qx 4'
sh -c 'mlrc dev.mlr --arch=arm64 --legacy -o d4 && llvm-objdump -D --triple=aarch64 d4 | grep -cE "ldr.w|str.w" | grep -qx 2'
sh -c 'mlrc dev.mlr --arch=arm64 --legacy -o d4 && llvm-objdump -D --triple=aarch64 d4 | grep -oE "ldr[bh]?.[wx][0-9]+, \[x[0-9]+\]|str[bh]?.[wx][0-9]+, \[x[0-9]+\]|dsb" | sed "s/^ldr.*/L/;s/^str.*/S/;s/dsb/F/" | tr -d "[:space:]" | grep -qx LFLFLFLFFSFSFSFS'
```

- **x86_64, both backends:** a width-correct access per field (`movzx` for the
  1- and 2-byte loads, so those loads zero-extend) and an `mfence` after every
  read and before every write — eight in all for this program.
- **arm64, `--legacy`:** a width-correct `LDRB`/`LDRH`/`LDR` (w register) for
  the narrower fields, or the `STR` counterpart, with `DSB SY` after every read
  and before every write — eight in all.
- **arm64, default backend:** a 64-bit `LDAR` per read and a 64-bit `STLR` per
  write, **whatever the field's declared width**, and no `DSB`. A `u8` register
  is read and written as eight bytes, which on real hardware means touching its
  seven neighbours. This is the same defect as the `vload*` family in §12 and
  has the same workaround (`--legacy`).

A compound assignment on a field (`D.A += 1`) is one read and one write, each
with its barrier. Declaring a field `ro` does not stop a write to it, and
declaring it `wo` does not stop a read — both compile and both emit the access:

<!-- fence: device-access-specifiers-ignored -->
```sh
sh -c "printf 'device D at 4096 { R at 0 : u32 ro W at 8 : u32 wo } fn main() { D.R = 1 u64 x = D.W exit(x) }' > acc.mlr"
sh -c 'mlrc acc.mlr --arch=x86_64 --emit=asm -o s1.s && grep -ac "mfence" s1.s | grep -qx 2'
sh -c 'mlrc acc.mlr --arch=x86_64 --legacy --emit=asm -o s2.s && grep -ac "mfence" s2.s | grep -qx 2'
sh -c "printf 'device D at 4096 { A at 0 : u32 } fn main() { D.A += 1 exit(0) }' > drmw.mlr"
sh -c 'mlrc drmw.mlr --arch=x86_64 --emit=asm -o t1.s && grep -ac "mfence" t1.s | grep -qx 2'
sh -c 'mlrc drmw.mlr --arch=x86_64 --legacy --emit=asm -o t2.s && grep -ac "mfence" t2.s | grep -qx 2'
sh -c 'mlrc drmw.mlr --arch=arm64 -o t3 && llvm-objdump -D --triple=aarch64 t3 | grep -cE "ldar|stlr" | grep -qx 2'
sh -c 'mlrc drmw.mlr --arch=arm64 --legacy -o t4 && llvm-objdump -D --triple=aarch64 t4 | grep -cE "dsb.sy" | grep -qx 2'
```

### Mistakes that are not errors

**An unknown field emits nothing.** `D.Z` where `D` has no field `Z` is
accepted, and neither the read nor the write of it produces any access or any
barrier, on any configuration: there is no load behind the read and no store
behind the write. The control program, which names a real field, emits two
accesses with their barriers:

<!-- fence: device-unknown-field-no-access -->
```sh
sh -c "printf 'device D at 4096 { A at 0 : u32 } fn main() { u64 x = D.A D.A = 5 exit(x) }' > ok.mlr"
sh -c "printf 'device D at 4096 { A at 0 : u32 } fn main() { u64 x = D.Z D.Z = 5 exit(x) }' > nofield.mlr"
sh -c 'mlrc ok.mlr --arch=x86_64 --emit=asm -o o1.s && grep -ac "mfence" o1.s | grep -qx 2'
sh -c 'mlrc nofield.mlr --arch=x86_64 --emit=asm -o n1.s && grep -aq "syscall" n1.s && ! grep -aq "mfence" n1.s'
sh -c 'mlrc ok.mlr --arch=x86_64 --legacy --emit=asm -o o2.s && grep -ac "mfence" o2.s | grep -qx 2'
sh -c 'mlrc nofield.mlr --arch=x86_64 --legacy --emit=asm -o n2.s && grep -aq "syscall" n2.s && ! grep -aq "mfence" n2.s'
sh -c 'mlrc ok.mlr --arch=arm64 -o o3 && llvm-objdump -D --triple=aarch64 o3 | grep -cE "ldar|stlr" | grep -qx 2'
sh -c 'mlrc nofield.mlr --arch=arm64 -o n3 && llvm-objdump -D --triple=aarch64 n3 > n3.d && grep -q "svc" n3.d && ! grep -qE "ldar|stlr" n3.d'
sh -c 'mlrc ok.mlr --arch=arm64 --legacy -o o4 && llvm-objdump -D --triple=aarch64 o4 | grep -cE "dsb.sy" | grep -qx 2'
sh -c 'mlrc nofield.mlr --arch=arm64 --legacy -o n4 && llvm-objdump -D --triple=aarch64 n4 > n4.d && grep -q "svc" n4.d && ! grep -qE "dsb.sy" n4.d'
```

**A type that is not an integer type becomes a 64-bit access.** `f32`
and even a name that is not a type at all (`bogus`) compile and are read and
written as 8 bytes — the output is byte-identical to a `u64` field's. `bool` is
one byte, like `u8`, and the signed spellings (`i8` here) load exactly like the
unsigned ones — zero-extended, not sign-extended:

<!-- fence: device-field-types -->
```sh
sh -c "printf 'device D at 4096 { A at 0 : f32 } fn main() { u64 x = D.A exit(x) }' > f32.mlr"
sh -c "printf 'device D at 4096 { A at 0 : u64 } fn main() { u64 x = D.A exit(x) }' > u64.mlr"
sh -c "printf 'device D at 4096 { A at 0 : u32 } fn main() { u64 x = D.A exit(x) }' > u32.mlr"
sh -c "printf 'device D at 4096 { A at 0 : bogus } fn main() { u64 x = D.A exit(x) }' > bogus.mlr"
sh -c "printf 'device D at 4096 { A at 0 : bool } fn main() { u64 x = D.A exit(x) }' > bool.mlr"
sh -c "printf 'device D at 4096 { A at 0 : i8 } fn main() { u64 x = D.A exit(x) }' > i8.mlr"
sh -c "printf 'device D at 4096 { A at 0 : u8 } fn main() { u64 x = D.A exit(x) }' > u8.mlr"
sh -c 'mlrc f32.mlr --arch=x86_64 -o q1a && mlrc u64.mlr --arch=x86_64 -o q1b && cmp -s q1a q1b'
sh -c 'mlrc f32.mlr --arch=x86_64 -o q2a && mlrc u32.mlr --arch=x86_64 -o q2b && test -s q2a && test -s q2b && ! cmp -s q2a q2b'
sh -c 'mlrc bogus.mlr --arch=x86_64 -o q3a && mlrc u64.mlr --arch=x86_64 -o q3b && cmp -s q3a q3b'
sh -c 'mlrc bool.mlr --arch=x86_64 -o q4a && mlrc u8.mlr --arch=x86_64 -o q4b && cmp -s q4a q4b'
sh -c 'mlrc i8.mlr --arch=x86_64 -o q5a && mlrc u8.mlr --arch=x86_64 -o q5b && cmp -s q5a q5b'
sh -c 'mlrc f32.mlr --arch=x86_64 --legacy -o q6a && mlrc u64.mlr --arch=x86_64 --legacy -o q6b && cmp -s q6a q6b'
sh -c 'mlrc f32.mlr --arch=x86_64 --legacy -o q7a && mlrc u32.mlr --arch=x86_64 --legacy -o q7b && test -s q7a && test -s q7b && ! cmp -s q7a q7b'
sh -c 'mlrc bogus.mlr --arch=x86_64 --legacy -o q8a && mlrc u64.mlr --arch=x86_64 --legacy -o q8b && cmp -s q8a q8b'
sh -c 'mlrc bool.mlr --arch=x86_64 --legacy -o q9a && mlrc u8.mlr --arch=x86_64 --legacy -o q9b && cmp -s q9a q9b'
sh -c 'mlrc i8.mlr --arch=x86_64 --legacy -o q10a && mlrc u8.mlr --arch=x86_64 --legacy -o q10b && cmp -s q10a q10b'
sh -c 'mlrc f32.mlr --arch=arm64 --legacy -o q11a && mlrc u64.mlr --arch=arm64 --legacy -o q11b && cmp -s q11a q11b'
sh -c 'mlrc f32.mlr --arch=arm64 --legacy -o q12a && mlrc u32.mlr --arch=arm64 --legacy -o q12b && test -s q12a && test -s q12b && ! cmp -s q12a q12b'
sh -c 'mlrc bogus.mlr --arch=arm64 --legacy -o q13a && mlrc u64.mlr --arch=arm64 --legacy -o q13b && cmp -s q13a q13b'
sh -c 'mlrc bool.mlr --arch=arm64 --legacy -o q14a && mlrc u8.mlr --arch=arm64 --legacy -o q14b && cmp -s q14a q14b'
sh -c 'mlrc i8.mlr --arch=arm64 --legacy -o q15a && mlrc u8.mlr --arch=arm64 --legacy -o q15b && cmp -s q15a q15b'
```

**The base address must be a literal, and an identifier is not an error.**
`device D at BASE` with `const u64 BASE = 4096` compiles, but the base it uses
is **not** 4096: the generated code differs from `device D at 4096` on every
configuration.

<!-- fence: device-const-base-ignored -->
```sh
sh -c "printf 'const u64 BASE = 4096 device D at 4096 { A at 0 : u32 } fn main() { u64 x = D.A D.A = 5 exit(x) }' > lit.mlr"
sh -c "printf 'const u64 BASE = 4096 device D at BASE { A at 0 : u32 } fn main() { u64 x = D.A D.A = 5 exit(x) }' > cbase.mlr"
sh -c 'mlrc lit.mlr --arch=x86_64 -o p16a && mlrc cbase.mlr --arch=x86_64 -o p16b && test -s p16a && test -s p16b && ! cmp -s p16a p16b'
sh -c 'mlrc lit.mlr --arch=x86_64 --legacy -o p17a && mlrc cbase.mlr --arch=x86_64 --legacy -o p17b && test -s p17a && test -s p17b && ! cmp -s p17a p17b'
sh -c 'mlrc lit.mlr --arch=arm64 -o p18a && mlrc cbase.mlr --arch=arm64 -o p18b && test -s p18a && test -s p18b && ! cmp -s p18a p18b'
sh -c 'mlrc lit.mlr --arch=arm64 --legacy -o p19a && mlrc cbase.mlr --arch=arm64 --legacy -o p19b && test -s p19a && test -s p19b && ! cmp -s p19a p19b'
```

A binary (`0b…`) or underscore-separated (`0x1_000`) literal is refused,
because the lexer reads `0` and then an identifier; the same holds for a field
offset (`A at 0b100`). The three refusals:

<!-- fence: device-binary-address-refused -->
```mlr
device D at 0b1000 {
    A at 0 : u32
}

fn main() {
    exit(0)
}
```

<!-- fence: device-underscore-address-refused -->
```mlr
device D at 0x1_000 {
    A at 0 : u32
}

fn main() {
    exit(0)
}
```

<!-- fence: device-binary-offset-refused -->
```mlr
device D at 4096 {
    A at 0b100 : u32
}

fn main() {
    exit(0)
}
```

Device blocks sit on top of the volatile builtins — there is no hidden
mechanism, just a convenient named-register syntax.

---

## 14. Inline assembly

The `asm` keyword emits raw machine instructions at the call site. There is no
assembler behind it: a string is looked up in a fixed table of instruction names
for the architecture being compiled for, and anything else must be written as
raw hex bytes. The two tables are separate — only `nop` and `ret` exist in both
— and a name from the other architecture's table is a compile error:

<!-- fence: asm-unrecognized-refused -->
```mlr
fn main() {
    asm("mov rax, rbx")
    exit(0)
}
```

The diagnostic contains `unrecognized asm instruction`, on both backends and
both architectures (`mov rax, rbx` is in neither table). Every x86_64 name below
except `nop` and `ret` is refused when compiling for arm64, and every arm64 form
except those two is refused on x86_64; the fences in "Supported instructions"
check each name in both directions.

### Single instruction

<!-- fence: asm-basic-nop-cli-sti -->
```mlr
asm("nop")
asm("cli")
asm("sti")
```

### Multi-instruction block

<!-- fence: asm-block-form -->
```mlr
asm {
    "cli";
    "mov rax, cr0";
    "sti"
}
```

### Raw hex bytes

When the instruction is not in the table, drop to hex:

<!-- fence: asm-raw-hex-bytes -->
```mlr
asm("0x0F 0x01 0xD9")    // vmmcall (x86_64)
asm("0xD503201F")        // nop (ARM64)
```

**Raw hex is not architecture-aware, and it is not validated.** The two lines
above are each meaningful on one architecture only, and the fence compiles both
on both — the compiler does not object. On x86_64 the string is a sequence of
`0x`-prefixed bytes (so `asm("0xD503201F")` emits the single byte `0xD5`); on
arm64 it is one 32-bit word whose digits are accumulated, spaces skipped, the
`x` of a later `0x` counting as a zero digit, and only the low 32 bits kept (so
`asm("0x0F 0x01 0xD9")` emits the word `0x000100D9`). Beyond that, almost nothing
is checked, on either backend:

- a non-hex digit counts as `0`: `asm("0xZZ")` emits the byte `00` on x86_64 and
  `asm("0xZZZZ")` the word `00000000` on arm64;
- on x86_64 a one-digit byte is mis-read: `asm("0x0F 0x1")` emits `0f 10`, not
  `0f 01`; and trailing text after the bytes (`asm("0x90 junk")`) is ignored;
- on arm64 the digits form one number: `asm("0x50")` is the word `00000050`, and
  a value of more than eight digits keeps only its low 32 bits
  (`asm("0xD503201F00")` emits `03201f00`);
- only a string of at least four characters starting `0x` is hex at all; `0x5`
  is "unrecognized asm instruction".

So write exactly two hex digits per x86_64 byte, and check an arm64 word's digit
count yourself.

<!-- fence: asm-raw-hex-unvalidated -->
```sh
sh -c 'for f in "" --legacy; do printf "fn main() { asm(\"0xDEADBEEF\") asm(\"0x50\") asm(\"0xZZZZ\") asm(\"0x0F 0x01 0xD9\") asm(\"0xD503201F00\") asm(\"0xCAFEBABE\") exit(0) } "  > w.mlr; mlrc w.mlr --arch=arm64 $f -o w1 && od -An -v -tx1 w1 | tr -d "[:space:]" | grep -q efbeadde5000000000000000d9000100001f2003bebafeca || exit 1; done'
sh -c 'for f in "" --legacy; do printf "fn main() { asm(\"0xDE 0xAD 0xBE 0xEF\") asm(\"0x0F 0x1\") asm(\"0xZZ\") asm(\"0x90 junk\") asm(\"0xD503201F\") asm(\"0xCA 0xFE 0xBA 0xBE\") exit(0) } " > w.mlr; mlrc w.mlr --arch=x86_64 $f -o w1 && od -An -v -tx1 w1 | tr -d "[:space:]" | grep -q deadbeef0f100090d5cafebabe || exit 1; done'
sh -c 'for a in x86_64 arm64; do for f in "" --legacy; do printf "fn main() { asm(\"0x5\") exit(0) } " > w.mlr; mlrc w.mlr --arch=$a $f -o w1 2>&1 | grep -q "unrecognized asm instruction" || exit 1; done; done'
```

### Supported instructions

These are the compiler's instruction tables; every name in them is compiled by
the fences below. Both are matched by **prefix** for the
forms that carry an operand — any text after `mov cr0, rax`, `lgdt [rax]`,
`in al, dx`, `dmb ish` or `dsb sy` is silently ignored, so `dmb ishst` assembles
as `dmb ish` and `dsb syfoo` as `dsb sy` — while the single-word names must
match exactly (`nop garbage` and `cli junk` are refused). Names are
case-sensitive.

**x86_64** — 39 names:

- `nop`, `ret`, `hlt`, `int3`, `iretq`, `cli`, `sti`, `cld`, `std`, `pushfq`,
  `popfq`, `syscall`, `cpuid`, `rdtsc`, `rdmsr`, `wrmsr`, `swapgs`;
- `lgdt [rax]`, `lidt [rax]`, `invlpg [rax]`, `ltr ax` — the operand is fixed;
- control-register moves, exactly `mov cr0, rax`, `mov cr3, rax`,
  `mov cr4, rax` and `mov rax, cr0`, `mov rax, cr3`, `mov rax, cr4`;
- port I/O, `in al, dx`, `in ax, dx`, `in eax, dx`, `out dx, al`,
  `out dx, ax`, `out dx, eax`, and the short forms `inb`, `inw`, `ind`, `outb`,
  `outw`, `outd`.

There is no register-to-register `mov`, no `push`/`pop` of a register, and no
`call`/`jmp` through a register — all refused; use raw hex.

<!-- fence: asm-x86-mnemonics -->
```sh
sh -c 'for m in "cld" "cli" "cpuid" "hlt" "in al, dx" "in ax, dx" "inb" "ind" "in eax, dx" "int3" "invlpg [rax]" "inw" "iretq" "lgdt [rax]" "lidt [rax]" "ltr ax" "mov cr0, rax" "mov cr3, rax" "mov cr4, rax" "mov rax, cr0" "mov rax, cr3" "mov rax, cr4" "nop" "outb" "outd" "out dx, al" "out dx, ax" "out dx, eax" "outw" "popfq" "pushfq" "rdmsr" "rdtsc" "ret" "std" "sti" "swapgs" "syscall" "wrmsr"; do printf "fn main() { asm(\"%s\") exit(0) }" "$m" > m.mlr; mlrc m.mlr --arch=x86_64 -o m1 && mlrc m.mlr --arch=x86_64 --legacy -o m2 || exit 1; done'
sh -c 'for m in "mov rax, rbx" "push rax" "pop rax" "call rax" "jmp rax" "pause" "lfence" "rdtscp" "sysret" "int 0x80" "nop garbage" "cli junk" "NOP" "CLI"; do printf "fn main() { asm(\"%s\") exit(0) }" "$m" > m.mlr; mlrc m.mlr --arch=x86_64 -o m1 2>&1 | grep -q "unrecognized asm instruction" && mlrc m.mlr --arch=x86_64 --legacy -o m2 2>&1 | grep -q "unrecognized asm instruction" || exit 1; done'
sh -c 'for m in "cld" "cli" "cpuid" "hlt" "in al, dx" "in ax, dx" "inb" "ind" "in eax, dx" "int3" "invlpg [rax]" "inw" "iretq" "lgdt [rax]" "lidt [rax]" "ltr ax" "mov cr0, rax" "mov cr3, rax" "mov cr4, rax" "mov rax, cr0" "mov rax, cr3" "mov rax, cr4" "outb" "outd" "out dx, al" "out dx, ax" "out dx, eax" "outw" "popfq" "pushfq" "rdmsr" "rdtsc" "std" "sti" "swapgs" "syscall" "wrmsr"; do printf "fn main() { asm(\"%s\") exit(0) }" "$m" > m.mlr; mlrc m.mlr --arch=arm64 -o m1 2>&1 | grep -q "unrecognized asm instruction" && mlrc m.mlr --arch=arm64 --legacy -o m2 2>&1 | grep -q "unrecognized asm instruction" || exit 1; done'
sh -c 'for f in "" --legacy; do printf "fn main() { asm(\"0xDE 0xAD 0xBE 0xEF\") asm(\"mov cr0, rax junk\") asm(\"in al, dx junk\") asm(\"lgdt [rax] junk\") asm(\"0xCA 0xFE 0xBA 0xBE\") exit(0) } " > w.mlr; mlrc w.mlr --arch=x86_64 $f -o w1 && od -An -v -tx1 w1 | tr -d "[:space:]" | grep -q deadbeef0f22c0ec0f0110cafebabe || exit 1; done'
```

**ARM64** — `nop`, `ret`, `eret`, `wfi`, `wfe`, `sev`, `isb`, `dsb sy`,
`dsb ish`, `dmb sy`, `dmb ish`, `svc #N`, `mrs xN, <sysreg>` and
`msr <sysreg>, xN`. Plain `svc 0` (no `#`), `isb sy`, and upper-case names such
as `DSB SY` are refused.

`mrs` and `msr` accept **different** register sets, in lower case only.
`msr` takes 18: `cntfrq_el0`, `cntp_ctl_el0`, `cntp_tval_el0`, `csselr_el1`,
`daif`, `elr_el1`, `esr_el1`, `far_el1`, `mair_el1`, `sctlr_el1`, `sp_el0`,
`spsr_el1`, `tcr_el1`, `tpidr_el0`, `tpidr_el1`, `ttbr0_el1`, `ttbr1_el1`,
`vbar_el1`. `mrs` takes those same 18 **plus four read-only registers**:
`ccsidr_el1`, `clidr_el1`, `currentel` and `mpidr_el1` — 22 in all.

<!-- fence: asm-arm64-mnemonics -->
```sh
sh -c 'for m in "nop" "ret" "eret" "wfi" "wfe" "sev" "isb" "dsb sy" "dsb ish" "dmb sy" "dmb ish"; do printf "fn main() { asm(\"%s\") exit(0) }" "$m" > m.mlr; mlrc m.mlr --arch=arm64 -o m1 && mlrc m.mlr --arch=arm64 --legacy -o m2 || exit 1; done'
sh -c 'printf "fn main() { asm(\"svc \043%s\") exit(0) }" 0 > m.mlr; mlrc m.mlr --arch=arm64 -o m1 && mlrc m.mlr --arch=arm64 --legacy -o m2'
sh -c 'printf "fn main() { asm(\"mrs x0, hcr_el2\") exit(0) }" > ref.mlr; for f in "" --legacy; do rm -f r1 && mlrc ref.mlr --arch=arm64 $f -o r1 || exit 1; for r in ccsidr_el1 clidr_el1 cntfrq_el0 cntp_ctl_el0 cntp_tval_el0 csselr_el1 currentel daif elr_el1 esr_el1 far_el1 mair_el1 mpidr_el1 sctlr_el1 sp_el0 spsr_el1 tcr_el1 tpidr_el0 tpidr_el1 ttbr0_el1 ttbr1_el1 vbar_el1; do printf "fn main() { asm(\"mrs x0, %s\") exit(0) }" "$r" > m.mlr; rm -f m1 && mlrc m.mlr --arch=arm64 $f -o m1 && test -s r1 && test -s m1 && ! cmp -s r1 m1 || exit 1; done; done'
sh -c 'printf "fn main() { asm(\"msr hcr_el2, x0\") exit(0) }" > ref.mlr; for f in "" --legacy; do rm -f r1 && mlrc ref.mlr --arch=arm64 $f -o r1 || exit 1; for r in cntfrq_el0 cntp_ctl_el0 cntp_tval_el0 csselr_el1 daif elr_el1 esr_el1 far_el1 mair_el1 sctlr_el1 sp_el0 spsr_el1 tcr_el1 tpidr_el0 tpidr_el1 ttbr0_el1 ttbr1_el1 vbar_el1; do printf "fn main() { asm(\"msr %s, x0\") exit(0) }" "$r" > m.mlr; rm -f m1 && mlrc m.mlr --arch=arm64 $f -o m1 && test -s r1 && test -s m1 && ! cmp -s r1 m1 || exit 1; done; done'
sh -c 'for m in "eret" "wfi" "wfe" "sev" "isb" "dsb sy" "dsb ish" "dmb sy" "dmb ish" "mrs x0, sctlr_el1" "msr sctlr_el1, x0"; do printf "fn main() { asm(\"%s\") exit(0) }" "$m" > m.mlr; mlrc m.mlr --arch=x86_64 -o m1 2>&1 | grep -q "unrecognized asm instruction" && mlrc m.mlr --arch=x86_64 --legacy -o m2 2>&1 | grep -q "unrecognized asm instruction" || exit 1; done'
sh -c 'printf "fn main() { asm(\"svc \043%s\") exit(0) }" 0 > m.mlr; mlrc m.mlr --arch=x86_64 -o m1 2>&1 | grep -q "unrecognized asm instruction" && mlrc m.mlr --arch=x86_64 --legacy -o m2 2>&1 | grep -q "unrecognized asm instruction"'
sh -c 'for m in "nop garbage" "wfi xyz" "isb sy" "svc 0" "DSB SY" "NOP"; do printf "fn main() { asm(\"%s\") exit(0) }" "$m" > m.mlr; mlrc m.mlr --arch=arm64 -o m1 2>&1 | grep -q "unrecognized asm instruction" && mlrc m.mlr --arch=arm64 --legacy -o m2 2>&1 | grep -q "unrecognized asm instruction" || exit 1; done'
```

**An unknown system-register name is not an error — it assembles to the wrong
instruction.** A name that is not in the table — including the upper-case spelling
(`SCTLR_EL1`), a register in the wrong direction (`msr currentel, x0`), or any
register the table lacks (`hcr_el2`) — is accepted and assembles with a zero
system-register field instead: `mrs x0, hcr_el2` assembles to `d5300000`, which
names no `HCR_EL2` and is not any register in the tables above. And an `svc` immediate is not range-checked: `svc #65536`
overflows into the opcode and assembles to `d4200001`, an unallocated encoding
(the disassembler prints `<unknown>`, and the program dies with SIGILL, exit
status 132 under `qemu-aarch64-static`; a real `brk #0`, `d4200000`, gives
SIGTRAP, 133); a non-numeric immediate (`svc #abc`) is `svc #0`. Register numbers
and system-register names are not range-checked or delimited either: `mrs x32,
sctlr_el1` has its register field overflow into the system-register field and
reads `ACTLR_EL1` into `x0` (`d5381020`); `msr sctlr_el1, x99` writes `x3` to a
different register, `SCTLR2_EL1` (`d5181063`); and a name followed by extra text
is accepted as the name — `mrs x0, sctlr_el1junk` is `sctlr_el1` (`d5381000`).
Both backends, the same words and outcomes:

<!-- fence: asm-arm64-encodings -->
```sh
sh -c 'for f in "" --legacy; do printf "fn main() { asm(\"0xDEADBEEF\") asm(\"mrs x0, sctlr_el1\") asm(\"mrs x0, SCTLR_EL1\") asm(\"mrs x0, hcr_el2\") asm(\"msr SCTLR_EL1, x0\") asm(\"msr currentel, x0\") asm(\"0xCAFEBABE\") exit(0) } "  > w.mlr; mlrc w.mlr --arch=arm64 $f -o w1 && od -An -v -tx1 w1 | tr -d "[:space:]" | grep -q efbeadde001038d5000030d5000030d5000010d5000010d5bebafeca || exit 1; done'
sh -c 'for f in "" --legacy; do printf "fn main() { asm(\"0xDEADBEEF\") asm(\"svc \043%s\") asm(\"svc \043%s\") asm(\"svc \043%s\") asm(\"0xCAFEBABE\") exit(0) } " 5 65536 abc > w.mlr; mlrc w.mlr --arch=arm64 $f -o w1 && od -An -v -tx1 w1 | tr -d "[:space:]" | grep -q efbeaddea10000d4010020d4010000d4bebafeca || exit 1; done'
sh -c 'for f in "" --legacy; do printf "fn main() { asm(\"0xDEADBEEF\") asm(\"dmb ishst\") asm(\"dsb syfoo\") asm(\"0xCAFEBABE\") exit(0) } "  > w.mlr; mlrc w.mlr --arch=arm64 $f -o w1 && od -An -v -tx1 w1 | tr -d "[:space:]" | grep -q efbeaddebf3b03d59f3f03d5bebafeca || exit 1; done'
sh -c 'for f in "" --legacy; do printf "fn main() { asm(\"0xDEADBEEF\") asm(\"mrs x32, sctlr_el1\") asm(\"msr sctlr_el1, x99\") asm(\"mrs x0, sctlr_el1junk\") asm(\"msr sctlr_el1junk, x0\") asm(\"0xCAFEBABE\") exit(0) } "  > w.mlr; mlrc w.mlr --arch=arm64 $f -o w1 && od -An -v -tx1 w1 | tr -d "[:space:]" | grep -q efbeadde201038d5631018d5001038d5001018d5bebafeca || exit 1; done'
sh -c "printf 'fn main() { asm(\"svc \043%s\") exit(0) }' 65536 > svc.mlr"
sh -c "printf 'fn main() { asm(\"0xD4200000\") exit(0) }' > brk.mlr"
sh -c 'mlrc svc.mlr --arch=arm64 -o v1 && qemu-aarch64-static ./v1; test $? -eq 132'
sh -c 'mlrc svc.mlr --arch=arm64 --legacy -o v2 && qemu-aarch64-static ./v2; test $? -eq 132'
sh -c 'mlrc brk.mlr --arch=arm64 -o v3 && qemu-aarch64-static ./v3; test $? -eq 133'
sh -c 'mlrc brk.mlr --arch=arm64 --legacy -o v4 && qemu-aarch64-static ./v4; test $? -eq 133'
sh -c 'mlrc svc.mlr --arch=arm64 -o v1 && llvm-objdump -D --triple=aarch64 v1 | grep -c "d4200001.*unknown" | grep -qx 1'
```

### I/O constraints

Any `asm(...)` or `asm { ... }` may be followed by `in(...)`, `out(...)`,
and/or `clobbers(...)` clauses that describe how registers flow between
the block and MLRift's local variables.

`rdtsc` returns the raw time-stamp-counter value in ticks, not nanoseconds, and
the number the program prints differs on every run:

<!-- fence: asm-rdtsc-out-operands -->
```mlr
import "std/fmt.mlr"

fn rdtsc_ticks() -> u64 {
    u64 lo = 0
    u64 hi = 0
    asm { "rdtsc" } out(rax -> lo, rdx -> hi)
    return (hi << 32) | lo
}

fn main() {
    println_str(fmt_dec(rdtsc_ticks()))
    exit(0)
}
```

A `cpuid` helper with both inputs and outputs. The program prints `1` if the
value it builds from `rbx` and `rcx` is non-zero (on x86 it always is), so the
output does not depend on the CPU:

<!-- fence: asm-cpuid-inout-operands -->
```mlr
fn cpuid_signature() -> u64 {
    u64 leaf = 0
    u64 zero = 0
    u64 a = 0
    u64 b = 0
    u64 c = 0
    u64 d = 0
    asm { "cpuid" }
        in(leaf -> rax, zero -> rcx)
        out(rax -> a, rbx -> b, rcx -> c, rdx -> d)
    return (b << 32) | c
}

fn main() {
    if cpuid_signature() != 0 {
        println(1)
    }
    exit(0)
}
```

That fence is x86_64 only, and it has to *call* the helper. An `asm` string
inside a function that nothing calls is never looked at, on any configuration: an
unknown mnemonic there compiles. A version of the example that merely declares
the helper would therefore compile on arm64, `cpuid` and all, and prove nothing.
Called, the same string is refused:

<!-- fence: asm-uncalled-function-not-checked -->
```sh
sh -c "printf 'fn unused() { asm(\"bogus_mnemonic\") } fn main() { exit(0) }' > unc.mlr"
sh -c "printf 'fn used() { asm(\"bogus_mnemonic\") } fn main() { used() exit(0) }' > cal.mlr"
sh -c 'mlrc unc.mlr --arch=x86_64 -o u1'
sh -c 'mlrc unc.mlr --arch=x86_64 --legacy -o u1'
sh -c 'mlrc unc.mlr --arch=arm64 -o u1'
sh -c 'mlrc unc.mlr --arch=arm64 --legacy -o u1'
sh -c 'mlrc cal.mlr --arch=x86_64 -o c1 2>&1 | grep -q "unrecognized asm instruction"'
sh -c 'mlrc cal.mlr --arch=x86_64 --legacy -o c1 2>&1 | grep -q "unrecognized asm instruction"'
sh -c 'mlrc cal.mlr --arch=arm64 -o c1 2>&1 | grep -q "unrecognized asm instruction"'
sh -c 'mlrc cal.mlr --arch=arm64 --legacy -o c1 2>&1 | grep -q "unrecognized asm instruction"'
```

**Clause semantics**:
- `in(<var> -> <reg>, ...)` — before the block runs, each variable's value is
  copied into its register. Inputs are load-only: the variable is not updated
  after the block, even if the block changed the register.
- `out(<reg> -> <var>, ...)` — after the block runs, each register's value is
  copied into its variable. Outputs are store-only.
- The clauses must come immediately after the asm form (a line break before
  `in` is fine), before any other statement, and each side is a plain register
  name or local variable: a memory operand such as `in([v] -> rax)` is a parse
  error, and so is a statement between the block and its clause.
- `clobbers(<reg>, ...)` — accepted and **ignored**: the names are not even
  checked (`clobbers(bogus_register)` compiles), and listing a register does not
  protect it. See below.

The two parse errors, on all four configurations:

<!-- fence: asm-memory-operand-refused -->
```mlr
fn main() {
    u64 v = 1
    asm("nop") in([v] -> rax)
    exit(0)
}
```

The diagnostic is `expected identifier, got '['`.

<!-- fence: asm-clause-after-statement-refused -->
```mlr
fn main() {
    u64 v = 1
    asm("nop")
    println(7)
    in(v -> rax)
    exit(0)
}
```

The diagnostic is `unexpected 'in' in expression`.

**Register names — and this is where the backends differ.**

- **x86_64**, both backends: `rax` `rcx` `rdx` `rbx` `rsp` `rbp` `rsi` `rdi`
  `r8` … `r15`. No 32-bit or 8-bit aliases (`eax` is refused) and no vector
  registers (`xmm0` is refused). An unknown name is an error, `unknown
  inline-asm constraint register`, as is an operand that is not a local
  variable (`inline-asm constraint variable not found`).
- **ARM64, `--legacy`**: `x0` … `x30`, all of them, as inputs and as outputs.
  An unknown register name or an unknown variable is silently ignored — the
  program in the second fence below prints `7`, the initial value of its output
  variable — so a typo, or an x86 name, leaves the variable untouched.
- **ARM64, default backend**: the clauses take the **x86 register names**, not
  `x0`…: `in(v -> x0)` is refused with the x86 list in the message. The name
  stands for the arm64 register with the same *encoding number* — `rax` is `x0`,
  `rcx` `x1`, `rdx` `x2`, `rbx` `x3`, `rsp` `x4`, `rbp` `x5`, `rsi` `x6`, `rdi`
  `x7`, `r8` … `r15` are `x8` … `x15` — so only `x0` … `x15` can be reached, and
  `x16` … `x30` cannot be named at all.

The same program, `asm("0x91000400") in(v -> rax) out(rax -> r)` (`add x0, x0, #1`)
with `v = 41`, gives `r = 42` on the arm64 default backend and `r = 0` on arm64
`--legacy`, where `rax` is not a name it knows:

<!-- fence: asm-in-out-register-names -->
```sh
sh -c 'for f in "" --legacy; do for r in rax rcx rdx rbx rsi rdi r8 r9 r10 r11 r12 r13 r14 r15; do printf "fn main() { u64 v = 41 u64 r = 0 asm(\"nop\") in(v -> %s) out(%s -> r) println(r) exit(0) } " $r $r > c.mlr; mlrc c.mlr --arch=x86_64 $f -o c1 && ./c1 | grep -qx 41 || exit 1; done; done'
sh -c "printf 'fn main() { u64 v = 41 u64 r = 0 asm(\"nop\") in(v -> x0) out(x0 -> r) println(r) exit(0) }' > xz.mlr"
sh -c 'mlrc xz.mlr --arch=x86_64 -o z1 2>&1 | grep -q "unknown inline-asm constraint register .x0."'
sh -c 'mlrc xz.mlr --arch=x86_64 --legacy -o z2 2>&1 | grep -q "unknown inline-asm constraint register .x0."'
sh -c 'mlrc xz.mlr --arch=arm64 -o z3 2>&1 | grep -q "unknown inline-asm constraint register .x0."'
sh -c 'mlrc xz.mlr --arch=arm64 --legacy -o z4 && qemu-aarch64-static ./z4 | grep -qx 41'
sh -c "printf 'fn main() { u64 v = 41 u64 r = 0 asm(\"nop\") in(v -> x30) out(x30 -> r) println(r) exit(0) }' > x30.mlr"
sh -c 'mlrc x30.mlr --arch=arm64 -o z5 2>&1 | grep -q "unknown inline-asm constraint register .x30."'
sh -c 'mlrc x30.mlr --arch=arm64 --legacy -o z6 && qemu-aarch64-static ./z6 | grep -qx 41'
sh -c 'set -- rcx rdx rbx rsp rbp rsi rdi r8 r9 r10 r11 r12 r13 r14 r15; n=1; for r in "$@"; do printf "fn main() { u64 v = 41 u64 r = 0 asm(\"0x%08X\") in(v -> %s) out(rax -> r) println(r) exit(0) } " $((0xAA0003E0 | (n << 16))) $r > m.mlr; mlrc m.mlr --arch=arm64 -o m1 && qemu-aarch64-static ./m1 | grep -qx 41 || exit 1; n=$((n + 1)); done'
sh -c 'n=1; while [ $n -le 30 ]; do printf "fn main() { u64 v = 41 u64 r = 0 asm(\"0x%08X\") in(v -> x%d) out(x0 -> r) println(r) exit(0) } " $((0xAA0003E0 | (n << 16))) $n > m.mlr; mlrc m.mlr --arch=arm64 --legacy -o m1 && qemu-aarch64-static ./m1 | grep -qx 41 || exit 1; n=$((n + 1)); done'
sh -c 'n=0; while [ $n -le 30 ]; do printf "fn main() { u64 v = 41 u64 r = 0 asm(\"0x%08X\") in(v -> x1) out(x%d -> r) println(r) exit(0) } " $((0xAA0103E0 | n)) $n > m.mlr; mlrc m.mlr --arch=arm64 --legacy -o m1 && qemu-aarch64-static ./m1 | grep -qx 41 || exit 1; n=$((n + 1)); done'
sh -c "printf 'fn main() { u64 v = 41 u64 r = 0 asm(\"0x91000400\") in(v -> rax) out(rax -> r) println(r) exit(0) }' > rx.mlr"
sh -c 'mlrc rx.mlr --arch=arm64 -o r3 && qemu-aarch64-static ./r3 | grep -qx 42'
sh -c 'mlrc rx.mlr --arch=arm64 --legacy -o r4 && test "$(qemu-aarch64-static ./r4)" = 0'
sh -c "printf 'fn main() { u64 v = 41 u64 r = 0 asm(\"0x48 0xFF 0xC0\") in(v -> rax) out(rax -> r) println(v) println(r) exit(0) }' > io.mlr"
sh -c 'mlrc io.mlr --arch=x86_64 -o i1 && ./i1 | paste -sd" " | grep -qx "41 42"'
sh -c 'mlrc io.mlr --arch=x86_64 --legacy -o i2 && ./i2 | paste -sd" " | grep -qx "41 42"'
```

<!-- fence: asm-in-out-errors -->
```sh
sh -c "printf 'fn main() { u64 v = 41 u64 r = 7 asm(\"0x91000400\") in(v -> bogus) out(bogus -> r) println(r) exit(0) }' > bog.mlr"
sh -c 'mlrc bog.mlr --arch=x86_64 -o b1 2>&1 | grep -q "unknown inline-asm constraint register .bogus."'
sh -c 'mlrc bog.mlr --arch=x86_64 --legacy -o b2 2>&1 | grep -q "unknown inline-asm constraint register .bogus."'
sh -c 'mlrc bog.mlr --arch=arm64 -o b3 2>&1 | grep -q "unknown inline-asm constraint register .bogus."'
sh -c 'mlrc bog.mlr --arch=arm64 --legacy -o b4 && qemu-aarch64-static ./b4 | grep -qx 7'
sh -c "printf 'fn main() { u64 v = 41 u64 r = 7 asm(\"nop\") in(nosuch -> rax) out(rax -> r) println(r) exit(0) }' > nov.mlr"
sh -c 'mlrc nov.mlr --arch=x86_64 -o n1 2>&1 | grep -q "constraint variable not found: .nosuch."'
sh -c 'mlrc nov.mlr --arch=x86_64 --legacy -o n2 2>&1 | grep -q "constraint variable not found: .nosuch."'
sh -c 'mlrc nov.mlr --arch=arm64 -o n3 2>&1 | grep -q "constraint variable not found: .nosuch."'
sh -c 'mlrc nov.mlr --arch=arm64 --legacy -o n4 && qemu-aarch64-static ./n4 | grep -qx 7'
sh -c "printf 'fn main() { u64 v = 1 asm(\"nop\") in(v -> xmm0) println(v) exit(0) }' > xmm.mlr"
sh -c 'mlrc xmm.mlr --arch=x86_64 -o x1 2>&1 | grep -q "unknown inline-asm constraint register .xmm0."'
sh -c 'mlrc xmm.mlr --arch=x86_64 --legacy -o x2 2>&1 | grep -q "unknown inline-asm constraint register .xmm0."'
sh -c 'mlrc xmm.mlr --arch=arm64 -o x3 2>&1 | grep -q "unknown inline-asm constraint register .xmm0."'
sh -c 'mlrc xmm.mlr --arch=arm64 --legacy -o x4'
sh -c "printf 'fn main() { u64 v = 1 asm(\"nop\") in(v -> eax) println(v) exit(0) }' > eax.mlr"
sh -c 'mlrc eax.mlr --arch=x86_64 -o e1 2>&1 | grep -q "unknown inline-asm constraint register .eax."'
sh -c 'mlrc eax.mlr --arch=x86_64 --legacy -o e2 2>&1 | grep -q "unknown inline-asm constraint register .eax."'
```

**`clobbers(...)` does nothing.** The compiler keeps live values — parameters
and locals — in callee-saved registers such as `rbx` and `r12`; which register
holds what depends on the backend and on the function. Zeroing a register behind
its back corrupts whatever lives there, **with or without** a `clobbers` clause.
With `f(a, b)` returning `a + b`, zeroing `rbx` makes `f(30, 12)` return `12`,
not `42`, with or without `clobbers(rbx)`, on both backends. The damage is not
uniform: zeroing `r12` loses `b` on the default backend (`30`) and nothing on
`--legacy` (`42`); and on the default backend a local is lost too — with
`u64 s = a * 2` and `return s + b`, zeroing `rbx` gives `12` instead of `84`,
while `--legacy` still gives `84`.
To protect a register, save and restore it yourself inside the block — `push rbx`
is `0x53` and `pop rbx` is `0x5B` as raw hex, and with
`asm { "0x53"; "0x31 0xDB"; "0x5B" }` the same function returns `42`.

<!-- fence: asm-clobbers-ignored -->
```sh
sh -c "printf 'fn main() { u64 v = 1 asm(\"nop\") clobbers(bogus_register) println(v) exit(0) }' > cb.mlr"
sh -c 'mlrc cb.mlr --arch=x86_64 -o a1 && mlrc cb.mlr --arch=x86_64 --legacy -o a2 && mlrc cb.mlr --arch=arm64 -o a3 && mlrc cb.mlr --arch=arm64 --legacy -o a4'
sh -c "printf 'fn f(u64 a, u64 b) -> u64 { asm(\"0x31 0xDB\") clobbers(rbx) return a + b } fn main() { println(f(30, 12)) exit(0) }' > cl.mlr"
sh -c "printf 'fn f(u64 a, u64 b) -> u64 { asm(\"0x31 0xDB\") return a + b } fn main() { println(f(30, 12)) exit(0) }' > nocl.mlr"
sh -c 'mlrc cl.mlr --arch=x86_64 -o c1 && ./c1 | grep -qx 12'
sh -c 'mlrc cl.mlr --arch=x86_64 --legacy -o c2 && ./c2 | grep -qx 12'
sh -c 'mlrc nocl.mlr --arch=x86_64 -o c3 && ./c3 | grep -qx 12'
sh -c 'mlrc nocl.mlr --arch=x86_64 --legacy -o c4 && ./c4 | grep -qx 12'
sh -c "printf 'fn f(u64 a, u64 b) -> u64 { asm { \"0x53\"; \"0x31 0xDB\"; \"0x5B\" } return a + b } fn main() { println(f(30, 12)) exit(0) }' > sv.mlr"
sh -c 'mlrc sv.mlr --arch=x86_64 -o s1 && ./s1 | grep -qx 42'
sh -c 'mlrc sv.mlr --arch=x86_64 --legacy -o s2 && ./s2 | grep -qx 42'
sh -c "printf 'fn f(u64 a, u64 b) -> u64 { u64 s = a * 2 asm(\"0x31 0xDB\") return s + b } fn main() { println(f(36, 12)) exit(0) }' > loc.mlr"
sh -c 'mlrc loc.mlr --arch=x86_64 -o l1 && ./l1 | grep -qx 12'
sh -c 'mlrc loc.mlr --arch=x86_64 --legacy -o l2 && ./l2 | grep -qx 84'
sh -c "printf 'fn f(u64 a, u64 b) -> u64 { asm(\"0x45 0x31 0xE4\") return a + b } fn main() { println(f(30, 12)) exit(0) }' > r12.mlr"
sh -c 'mlrc r12.mlr --arch=x86_64 -o r1 && ./r1 | grep -qx 30'
sh -c 'mlrc r12.mlr --arch=x86_64 --legacy -o r2 && ./r2 | grep -qx 42'
```

**An `in(...)` list is a sequence of moves, not a parallel assignment.** On
x86_64 (both backends), `in(b -> rbx, a -> r12)` in a function whose parameters
are `a` and `b` does not see the original `a` in its second move: with `a = 3`,
`b = 4` and `out(rbx -> r1, r12 -> r2)`, `r1 * 100 + r2` is `404`, not `403`.
The other targets measured were fine (`304` for `in(a -> rdx, b -> rcx)`), and
so was the same program on arm64's default backend (`403`):

<!-- fence: asm-in-pinned-parameter-swap -->
```sh
sh -c "printf 'fn g(u64 a, u64 b) -> u64 { u64 r1 = 0 u64 r2 = 0 asm(\"nop\") in(a -> rdx, b -> rcx) out(rdx -> r1, rcx -> r2) return r1 * 100 + r2 } fn h(u64 a, u64 b) -> u64 { u64 r1 = 0 u64 r2 = 0 asm(\"nop\") in(b -> rbx, a -> r12) out(rbx -> r1, r12 -> r2) return r1 * 100 + r2 } fn main() { println(g(3, 4)) println(h(3, 4)) exit(0) }' > sw.mlr"
sh -c 'mlrc sw.mlr --arch=x86_64 -o s1 && ./s1 | paste -sd" " | grep -qx "304 404"'
sh -c 'mlrc sw.mlr --arch=x86_64 --legacy -o s2 && ./s2 | paste -sd" " | grep -qx "304 404"'
sh -c 'mlrc sw.mlr --arch=arm64 -o s3 && qemu-aarch64-static ./s3 | paste -sd" " | grep -qx "304 403"'
```

### `@naked` bodies

`@naked` (§19) suppresses the prologue and epilogue, so the function body is
whatever you write. Two things the compiler does **not** do for you (measured on x86_64 and arm64,
default backend and `--legacy`):

**It does not add a return.** A naked function must end in its own
`asm("ret")`. Falling off the end of the body, or writing `return`, does not
return to the caller: control runs on into the code that follows it. In the
fence's program that is `second`, the next function in the source, so the
caller's `println(1)` never runs and `second` prints `2`; with `asm("ret")` it
prints `1` then `2`:

<!-- fence: asm-naked-return -->
```sh
sh -c "printf '@naked fn first() { asm(\"ret\") } fn second() { println(2) exit(0) } fn main() { first() println(1) second() exit(0) }' > ok.mlr"
sh -c "printf '@naked fn first() { asm(\"nop\") return } fn second() { println(2) exit(0) } fn main() { first() println(1) second() exit(0) }' > ret.mlr"
sh -c "printf '@naked fn first() { asm(\"nop\") } fn second() { println(2) exit(0) } fn main() { first() println(1) second() exit(0) }' > off.mlr"
sh -c 'for f in "" --legacy; do mlrc ok.mlr --arch=x86_64 $f -o o1 && ./o1 | paste -sd" " | grep -qx "1 2" || exit 1; mlrc ok.mlr --arch=arm64 $f -o o2 && qemu-aarch64-static ./o2 | paste -sd" " | grep -qx "1 2" || exit 1; done'
sh -c 'for f in "" --legacy; do mlrc ret.mlr --arch=x86_64 $f -o o1 && ./o1 | paste -sd" " | grep -qx "2" || exit 1; mlrc ret.mlr --arch=arm64 $f -o o2 && qemu-aarch64-static ./o2 | paste -sd" " | grep -qx "2" || exit 1; done'
sh -c 'for f in "" --legacy; do mlrc off.mlr --arch=x86_64 $f -o o1 && ./o1 | paste -sd" " | grep -qx "2" || exit 1; mlrc off.mlr --arch=arm64 $f -o o2 && qemu-aarch64-static ./o2 | paste -sd" " | grep -qx "2" || exit 1; done'
```

**On `--legacy`, a naked function's own locals and parameters overwrite the
caller's.** The compiler skips only the prologue and epilogue, and the body's
locals still get stack slots — in the caller's frame. A naked function with
three locals overwrote three of the caller's locals, on x86_64 and on arm64
(and on arm64 the first parameter's value landed on a fourth: even a body that is
a lone `asm("ret")` overwrote a caller local when it declared a parameter). The
default backend preserved the caller's locals in every program below. The only
shape measured safe on all four configurations has no parameters and no locals
and a body of `asm("ret")`:

<!-- fence: asm-naked-caller-frame -->
```sh
sh -c "printf '@naked fn clobber(u64 x) { u64 t = 99 u64 u = 98 u64 w = 97 asm(\"ret\") } fn main() { u64 a = 1111 u64 b = 2222 u64 c = 3333 u64 d = 4444 clobber(5) println(a) println(b) println(c) println(d) exit(0) }' > cl.mlr"
sh -c 'mlrc cl.mlr --arch=x86_64 -o k1 && ./k1 | paste -sd" " | grep -qx "1111 2222 3333 4444"'
sh -c 'mlrc cl.mlr --arch=arm64 -o k2 && qemu-aarch64-static ./k2 | paste -sd" " | grep -qx "1111 2222 3333 4444"'
sh -c 'mlrc cl.mlr --arch=x86_64 --legacy -o k3 && ./k3 | paste -sd" " | grep -qx "99 98 97 4444"'
sh -c 'mlrc cl.mlr --arch=arm64 --legacy -o k4 && qemu-aarch64-static ./k4 | paste -sd" " | grep -qx "5 99 98 97"'
sh -c "printf '@naked fn pure() { asm(\"ret\") } fn main() { u64 a = 1111 u64 b = 2222 u64 c = 3333 u64 d = 4444 pure() println(a) println(b) println(c) println(d) exit(0) }' > pure.mlr"
sh -c 'for f in "" --legacy; do mlrc pure.mlr --arch=x86_64 $f -o p1 && ./p1 | paste -sd" " | grep -qx "1111 2222 3333 4444" || exit 1; mlrc pure.mlr --arch=arm64 $f -o p2 && qemu-aarch64-static ./p2 | paste -sd" " | grep -qx "1111 2222 3333 4444" || exit 1; done'
sh -c "printf '@naked fn param(u64 x) { asm(\"ret\") } fn main() { u64 a = 1111 u64 b = 2222 u64 c = 3333 u64 d = 4444 param(5) println(a) println(b) println(c) println(d) exit(0) }' > par.mlr"
sh -c 'mlrc par.mlr --arch=arm64 --legacy -o q1 && qemu-aarch64-static ./q1 | paste -sd" " | grep -qx "5 2222 3333 4444"'
sh -c 'mlrc par.mlr --arch=arm64 -o q2 && qemu-aarch64-static ./q2 | paste -sd" " | grep -qx "1111 2222 3333 4444"'
```

---

## 15. Floating-point types

MLRift supports IEEE 754 floating-point types: `f32` (single, 32-bit),
`f64` (double, 64-bit), and `f16` (half, 16-bit, storage-only — no
arithmetic, use `f16_to_f32` / `f32_to_f16` for conversion).

### Literals

<!-- fence: float-literal-forms -->
```mlr
f64 x = 3.14          // f64 (default)
f64 y = 0.001
f32 w = 3.14f         // f32 (suffix)
```

### Arithmetic

<!-- fence: float-arith-basic -->
```mlr
f64 a = int_to_f64(6)
f64 b = int_to_f64(7)
f64 c = a * b         // 42.0
f64 d = a + b - c / a
```

Operators `+`, `-`, `*`, `/` work on matching float types. Mixing
float and integer in one expression is a compile error — use the
explicit conversion builtins.

### Comparisons

<!-- fence: float-compare-elided -->
```mlr
if a < b { ... }
if a == b { ... }
```

All comparison operators (`<`, `>`, `<=`, `>=`, `==`, `!=`) work.
NaN follows IEEE 754: `NaN == NaN` is false. Test for NaN with
`x != x` (true only for NaN).

### Conversions (explicit, no implicit coercion)

| Builtin | Description |
|---|---|
| `int_to_f64(u64) -> f64` | Integer to double |
| `int_to_f32(u64) -> f32` | Integer to single |
| `f64_to_int(f64) -> u64` | Double to integer (truncates toward zero) |
| `f32_to_int(f32) -> u64` | Single to integer |
| `f32_to_f64(f32) -> f64` | Widen single to double |
| `f64_to_f32(f64) -> f32` | Narrow double to single |
| `f32_to_f16(f32) -> f16` | Single to half (storage) |
| `f16_to_f32(f16) -> f32` | Half to single |

### Math library (`std/math_float.mlr`)

<!-- fence: float-math-import -->
```mlr
import "std/math_float.mlr"

f64 r = sqrt(int_to_f64(49))   // 7.0 (hardware)
f64 s = sin(f64_pi())           // ~0.0
f64 e = exp(int_to_f64(1))     // ~2.718
println_str(fmt_f64(e, 6))     // "2.718281"
```

| Function | Description |
|---|---|
| `sqrt(f64) -> f64` | Square root (hardware) |
| `abs_f(f64) -> f64` | Absolute value |
| `neg_f(f64) -> f64` | Negation |
| `sin(f64) -> f64` | Sine |
| `cos(f64) -> f64` | Cosine |
| `tan(f64) -> f64` | Tangent |
| `exp(f64) -> f64` | Exponential (e^x) |
| `log(f64) -> f64` | Natural logarithm |
| `pow(f64, f64) -> f64` | Power (x^y) |
| `floor(f64) -> f64` | Floor |
| `ceil(f64) -> f64` | Ceiling |
| `fmt_f64(f64, u64) -> u64` | Format as decimal string |
| `fmt_f32(f32, u64) -> u64` | Format f32 as decimal string |

### Function ABI

Float arguments use the float register file independently from
integer arguments:

- **x86_64 SysV**: `xmm0`–`xmm7` for float args, return in `xmm0`
- **ARM64 AAPCS**: `d0`–`d7` for float args, return in `d0`

<!-- fence: float-lerp-fn -->
```mlr
fn lerp(f64 a, f64 b, f64 t) -> f64 {
    return a + (b - a) * t
}
```

### Precision

| Type | Reliable decimal digits | Range |
|---|---|---|
| `f16` | ~3 | ±65504 |
| `f32` | ~7 | ±3.4 × 10³⁸ |
| `f64` | ~15 | ±1.8 × 10³⁰⁸ |

---

## 16. Allocators and memory management

<!-- fence: alloc-import-only -->
```mlr
import "std/alloc.mlr"
```

MLRift ships three allocators in the standard library. All are backed
by `mmap`/`VirtualAlloc` with no libc dependency.

### Low-level: `alloc` / `dealloc`

`alloc(size)` maps a new region and stores an 8-byte size header before
the returned pointer. `dealloc(ptr)` reads that header and calls
`munmap` (Linux/macOS) or `VirtualFree` (Windows) to release the pages.
Previous releases left `dealloc` as a no-op; it now frees for real.

### Arena allocator

Bump-pointer allocator. Fast, no per-object free. Good for
request-scoped or phase-scoped work where you free everything at once.

<!-- fence: arena-allocator-usage -->
```mlr
u64 a = arena_new(65536)          // 64 KiB slab
u64 p1 = arena_alloc(a, 128)     // bump 128 bytes
u64 p2 = arena_alloc(a, 256)     // bump 256 bytes
arena_reset(a)                    // rewind to start (no munmap)
(u64 total, u64 live) = arena_stats(a)
arena_destroy(a)                  // munmap; warns if bytes still live
```

### Pool allocator

Fixed-size slot allocator with an embedded free list. Constant-time
alloc and free. Ideal for many same-sized objects (nodes, handles).

<!-- fence: pool-allocator-usage -->
```mlr
u64 pool = pool_new(64, 1024)     // 1024 slots of 64 bytes each
u64 obj = pool_alloc(pool)
pool_free(pool, obj)
(u64 capacity, u64 used) = pool_stats(pool)
pool_destroy(pool)                // warns if slots still in use
```

### Heap allocator

General-purpose variable-size allocator. First-fit with forward
coalescing on free. Use when allocation sizes vary.

<!-- fence: heap-allocator-usage -->
```mlr
u64 h = heap_new(1048576)         // 1 MiB slab
u64 buf = heap_alloc(h, 4096)
heap_free(h, buf)
(u64 total, u64 freed, u64 live) = heap_stats(h)
heap_destroy(h)                   // warns if blocks still allocated
```

### API summary

| Function | Returns | Description |
|---|---|---|
| `arena_new(capacity)` | arena handle | Create arena with `capacity` bytes |
| `arena_alloc(arena, size)` | pointer | Bump-allocate `size` bytes (8-byte aligned) |
| `arena_reset(arena)` | — | Rewind used offset to 0 |
| `arena_destroy(arena)` | — | Release slab; leak warning if bytes live |
| `arena_stats(arena)` | `(total, live)` | Cumulative allocated bytes, currently live bytes |
| `pool_new(obj_size, count)` | pool handle | Create pool of `count` fixed-size slots |
| `pool_alloc(pool)` | pointer | Pop a slot from the free list |
| `pool_free(pool, ptr)` | — | Return slot; poisons + sets canary |
| `pool_destroy(pool)` | — | Release slab; leak warning if slots in use |
| `pool_stats(pool)` | `(capacity, used)` | Total slots, currently used slots |
| `heap_new(capacity)` | heap handle | Create heap with `capacity` bytes |
| `heap_alloc(heap, size)` | pointer | First-fit allocate (8-byte aligned) |
| `heap_free(heap, ptr)` | — | Free + forward coalesce; poisons + canary |
| `heap_destroy(heap)` | — | Release slab; leak warning if blocks allocated |
| `heap_stats(heap)` | `(total, freed, live)` | Bytes allocated, bytes freed, bytes live |

### Safety features

All three allocators share the same hardening:

- **Guard pages** — A `PROT_NONE` page is mapped at the end of every
  slab. Buffer overruns hit an immediate `SIGSEGV` instead of silently
  corrupting adjacent memory.
- **Double-free detection** — Pool and heap write a `0xDEADBEEFDEADBEEF`
  canary into freed slots/blocks. A second free of the same pointer
  prints a diagnostic and calls `exit(1)`.
- **Use-after-free poison** — Freed memory is filled with `0xEF` bytes
  (pool) or the canary pattern (heap). Reads of freed data return
  obviously wrong values instead of stale data.
- **Leak warnings** — `arena_destroy`, `pool_destroy`, and
  `heap_destroy` walk their metadata and print to stderr if any
  allocations were not freed (or not reset, for arenas).

---

## 17. Imports

Bring functions and declarations from another file into the current
compilation unit:

<!-- fence: import-syntax-examples -->
```mlr
import "std/io.mlr"
import "std/string.mlr"
import "utils.mlr"
```

Import paths are resolved:

1. Relative to the importing file's directory
2. Then in the standard library location: `~/.local/share/kernrift/`
   (or `%LOCALAPPDATA%\MLRift\share\` on Windows)

Circular imports are detected and rejected. Each file is compiled at most
once regardless of how many files import it.

---

## 18. Built-in functions

All of these are compiler intrinsics — no runtime library, no imports
needed.

### I/O

| Function | Description |
|---|---|
| `print(a, b, ...)` | Typed, variadic (v2.8.3). Each arg is formatted according to its type: string literals emitted as-is, integers as decimal, floats via `fmt_f64`/`fmt_f32`, bools as `true`/`false`, chars as a single byte. Args are space-separated; no trailing newline. |
| `println(a, b, ...)` | Same, plus a newline. |
| `print_str(s)` | Print a null-terminated string from a pointer variable (for results of `int_to_str`, `fmt_hex`, etc.). |
| `println_str(s)` | Same, plus a newline. |
| `write(fd, buf, len)` | Write `len` bytes from `buf` to file descriptor `fd`. |
| `file_open(path, flags)` | Open a file. Returns a descriptor. |
| `file_read(fd, buf, len)` | Read up to `len` bytes. Returns bytes read. |
| `file_write(fd, buf, len)` | Write `len` bytes. Returns bytes written. |
| `file_close(fd)` | Close a descriptor. |
| `file_size(fd)` | Return the size of an open file. |

**f-strings** (v2.8.3): `f"x = {x}, pi ≈ {3.14}"` interpolates each
`{expr}` with the same type-directed formatter `print` uses. `{{` and
`}}` escape braces. The surrounding string segments are emitted
verbatim, so f-strings compose with variadic `println`:

<!-- fence: fstring-println -->
```mlr
println(f"result = {answer} ({percent}%)")
```

**When to prefer `*_str`:** `print(variable)` formats the variable as a
decimal integer (or float/bool/char, based on its static type). If your
variable holds a string *pointer* — e.g. the return of `int_to_str` or a
manually-built buffer — reach for `print_str` / `println_str`.

### Memory

| Function | Description |
|---|---|
| `alloc(size)` | Heap-allocate `size` bytes. Returns a pointer. |
| `dealloc(ptr)` | Free a previously allocated block. |
| `memcpy(dst, src, len)` | Copy `len` bytes. |
| `memset(dst, val, len)` | Fill `len` bytes with `val`. |
| `str_len(s)` | Length of a null-terminated string. |
| `str_eq(a, b)` | 1 if two null-terminated strings are equal, 0 otherwise. |

### Pointer load/store

| Function | Description |
|---|---|
| `load8/16/32/64(addr)` | Read a value of the given width, zero-extended to `u64`. |
| `store8/16/32/64(addr, val)` | Write a value of the given width. |
| `vload8/16/32/64(addr)` | Volatile load with barrier — for MMIO. |
| `vstore8/16/32/64(addr, val)` | Volatile store with barrier — for MMIO. |

### Atomic

| Function | Description |
|---|---|
| `atomic_load(ptr)` | Sequentially-consistent load. |
| `atomic_store(ptr, val)` | Sequentially-consistent store. |
| `atomic_cas(ptr, exp, new)` | Compare-and-swap. Returns 1 on success. |
| `atomic_add/sub/and/or/xor(ptr, val)` | RMW, returns old value. |

### Bit manipulation

| Function | Description |
|---|---|
| `bit_get(v, n)` | Bit `n` of `v` (0 or 1). |
| `bit_set(v, n)` | Return `v` with bit `n` set. |
| `bit_clear(v, n)` | Return `v` with bit `n` cleared. |
| `bit_range(v, start, width)` | Extract `width` bits starting at `start`. |
| `bit_insert(v, start, width, bits)` | Insert `bits` into `v` at position `start`. |

### Signed comparison

The normal `<`, `<=`, `>`, `>=` operators are unsigned. For signed
comparisons:

<!-- fence: signed-compare-builtins -->
```mlr
signed_lt(a, b)    signed_gt(a, b)
signed_le(a, b)    signed_ge(a, b)
```

### Platform and process

| Function | Description |
|---|---|
| `exit(code)` | Terminate the process with an exit code. |
| `get_target_os()` | Host OS: `0`=Linux, `1`=macOS, `2`=Windows, `3`=Android. |
| `get_arch_id()` | Compile-time arch ID: `1` Linux x86_64, `2` Linux arm64, `3` Win x86_64, `4` Win arm64, `5` macOS x86_64, `6` macOS arm64, `7` Android arm64, `8` Android x86_64. |
| `exec_process(path)` | Spawn and wait for a process. Returns exit code. |
| `set_executable(path)` | `chmod +x` equivalent. |
| `time_ns()` | Monotonic clock reading in nanoseconds (`CLOCK_MONOTONIC` on Linux and Android, `QueryPerformanceCounter` on Windows). On macOS: `mach_absolute_time` scaled by the timebase (KernRift #621), so it also stops while the machine sleeps, like `CLOCK_MONOTONIC`; it needs macOS 10.12 or later (an older kernel does not report `mach_absolute_time`, and time_ns returns 0), and it returns 0 if either trap fails. `std/time.mlr`'s `time_now()` is this same clock. |
| `get_module_path(buf, size)` | Write the current binary's path into `buf`. |
| `fmt_uint(buf, val)` | Format `val` as decimal into `buf`. Returns length. |
| `syscall_raw(nr, a1, a2, a3, a4, a5, a6)` | Raw syscall with up to 6 args. |

### Function pointers

| Function | Description |
|---|---|
| `fn_addr(name)` | Get the address of a named function. The name is a string literal, resolved at link time. |
| `call_ptr(addr, ...)` | Call a function by address with any number of arguments (max 64). The caller's signature must match the target's or the result is undefined. |
| `call_ptr_win64(addr, ...)` | Same, but places arguments per the **Microsoft x64 ABI** (rcx/rdx/r8/r9, then `[rsp+32+n*8]`, with the mandatory 32-byte shadow space). For **foreign** Win64 code only — a DLL entry point from `win_get_proc_address`. Integer and pointer arguments only (max 64); a float argument is refused at compile time on every backend. |
| `win_load_library(name)` | `LoadLibraryA(name)`. `name` is a pointer to a NUL-terminated string. Returns the module handle, or `0`. |
| `win_get_proc_address(hmod, name)` | `GetProcAddress(hmod, name)`. Returns the export's address, or `0` when it is not exported. |

**ABI caveat — read before using `call_ptr_win64`.** Which builtin you write
*is* the ABI selection, and both ways of getting it wrong are silent:

* MLRift's own functions use the SysV convention **internally, on Windows
  too**, so `call_ptr_win64(fn_addr("f"), …)` under `--emit=pe` passes
  arguments in the wrong registers. Use plain `call_ptr` for MLRift targets.
* Plain `call_ptr` through a foreign Win64 pointer is wrong the other way.

`call_ptr_win64` reads its **result out of the integer return register**, like
`call_ptr` does. A callee that returns `float`/`double` in xmm0 is therefore
not supported by either builtin — the value read back is garbage.

`win_load_library` / `win_get_proc_address` call `LoadLibraryA` /
`GetProcAddress` on **x86-64 Windows (`--emit=pe`)**, on both backends (the
default one and `--legacy`). Everywhere else — ELF, Mach-O, ARM64 Windows —
they evaluate their arguments and return `0`, so a fat binary containing them
still builds and the null check a caller must write anyway is the portable
guard. A Windows COFF object (`--emit=obj --target=windows`) accepts them, but
the import calls in such an object are not relocated yet (#678), so it does
not run. Off `--emit=pe` on x86-64, `call_ptr_win64` is exactly `call_ptr`.

Example — passing a comparator to a generic sort-ish loop:

<!-- fence: call-ptr-sorted-example -->
```mlr
fn asc(u64 a, u64 b) -> u64 { return a < b }
fn desc(u64 a, u64 b) -> u64 { return a > b }

fn sorted(u64 a, u64 b, u64 cmp) -> u64 {
    if call_ptr(cmp, a, b) != 0 { return a }
    return b
}

fn main() {
    u64 c = fn_addr("asc")
    exit(sorted(3, 7, c))        // → 3
}
```

### Cache and memory-ordering builtins (ARM64 / x86)

| Function | ARM64 | x86_64 | Description |
|---|---|---|---|
| `isb()` | `ISB` | nop | Instruction-sync barrier. |
| `dsb()` | `DSB SY` | `MFENCE` | Full data-sync barrier — waits for completion. |
| `dmb()` | `DMB ISH` | `MFENCE` | Data-memory barrier (inner-shareable). |
| `dcache_flush(addr)` | `DC CIVAC + DSB ISH + ISB` | `CLFLUSH + MFENCE` | Writeback + invalidate one cache line. |
| `icache_invalidate(addr)` | `IC IVAU + DSB ISH + ISB` | nop (coherent) | Invalidate one I-cache line. |

---

## 19. Annotations

Annotations appear immediately before a function or struct declaration.

### `@export`

Marks a function for inclusion in the output binary's symbol table (for
linking or ELF object introspection).

<!-- fence: annotation-export -->
```mlr
@export
fn my_entry() { }
```

### `@section("name")`

Places the function in a named section for kernel / bare-metal
layouts. Under `--emit=asm` the listing emits a gas-style directive
(`.section .text.init,"ax",@progbits`) before the function's label,
so the output round-trips through GNU as + ld with a user-supplied
linker script. The name is a string literal, escapes decoded
(`".text.a\x62c"` is `.text.abc`); a NUL, line feed or carriage
return in it is refused, since it is written on one line of the listing.

<!-- fence: annotation-section-text-init -->
```mlr
@section(".text.init")
fn _start() {
    // placed in a separate section
}
```

Under `--emit=obj` the name is captured but the ELF relocatable still
groups all code into `.text` — full multi-section object emit is on
the roadmap.

### `@naked`

Emits a function with no prologue/epilogue. Useful for interrupt handlers
and low-level entry points that manage their own stack.

<!-- fence: annotation-naked-isr -->
```mlr
@naked fn isr() {
    asm { "cli"; "nop"; "iretq" }
}
```

### `@noreturn`

Marks a function that never returns (e.g. `panic`, infinite loops).
The compiler omits the epilogue.

<!-- fence: annotation-noreturn-panic -->
```mlr
@noreturn fn panic() {
    write(2, "panic\n", 6)
    while true { asm("hlt") }
}
```

### `@builtin_fallback`

A function whose name is a built-in's (`str_len`, `memcpy`, ...) is an error:
the built-in wins at every call site, so the body would never run where the
source suggests it does. `@builtin_fallback` marks such a body as deliberate
-- a fallback for a bootstrap compiler that lacks the built-in -- and turns
the error off for that function. It does not make the body win: calls still
reach the built-in. The name must be spelt exactly.

```kr
@builtin_fallback
fn str_len(uint64 s) -> uint64 {
    // used only when an older compiler builds this file
    uint64 n = 0
    return n
}
```

### `@packed`

Accepted on struct declarations. MLRift structs are *already* packed
(no alignment padding), so this annotation is currently a no-op that
documents intent.

<!-- fence: annotation-packed-struct -->
```mlr
@packed struct Header {
    u8  kind
    u32 length
    u8  flags
}
```

### `@section("name")`

Parses and records a linker section name. Used with `--emit=obj` output.

<!-- fence: annotation-section-early-start -->
```mlr
@section(".text.init") fn early_start() { }
```

---

## 20. Compiler CLI

<!-- fence: cli-flags-full-reference -->
```sh
mlrc <file.mlr>                        # compile to <stem>.mlrbo (fat binary, all 8 slices)
mlrc <file.mlr> -o out                 # specify output name
mlrc <file.mlr> --arch=x86_64 -o out   # single-arch native ELF
mlrc <file.mlr> --arch=arm64 -o out    # single-arch ARM64 ELF
mlrc <file.mlr> --targets=linux-x64,macos-arm64 -o out.mlrbo   # custom fat subset (v2.8.x)

# Emit format (aliased since v2.8.4):
#   linux / linux-x86_64 / linux-arm64 / elfexe / elf   → Linux ELF
#   windows / pe                                        → Windows PE
#   macos / darwin / macho                              → macOS Mach-O
#   android                                             → Android PIE ELF
#   obj                                                 → ELF relocatable (.o)
#   asm                                                 → disassembled listing
mlrc <file.mlr> --emit=pe -o out.exe
mlrc <file.mlr> --emit=macho -o out
mlrc <file.mlr> --emit=android -o out
mlrc <file.mlr> --arch=x86_64 --emit=android -o out

# Codegen backend
mlrc <file.mlr> --arch=arm64           # default: IR (SSA + optimizer + regalloc)
mlrc --legacy --arch=arm64 <file.mlr>  # legacy direct-walking codegen
mlrc --ir <file.mlr>                   # force IR even where the release recipe falls back to legacy (e.g. ARM64 fat slices)
mlrc -O0 <file.mlr>                    # disable IR optimizer (useful for debugging miscompiles)
mlrc --debug <file.mlr>                # enable runtime div-by-zero + bounds traps

# Non-compile modes
mlrc --freestanding <file.mlr> -o out  # no main trampoline, no auto-exit
mlrc check <file.mlr>                  # run semantic checks only
mlrc fmt   <file.mlr>                  # auto-format the file in place
mlrc lc <file.mlr>                     # living compiler report (section 21)
mlrc lc --fix <file.mlr>               # apply auto-fixes in place
mlrc lc --fix --dry-run <file.mlr>     # preview auto-fixes without writing
mlrc lc --ci <file.mlr>                # CI gate: exit non-zero if patterns fire
mlrc lc --min-fitness=N <file.mlr>     # filter: only patterns with fitness >= N
mlrc lc --list-proposals              # print the proposal registry
mlrc lc --promote <name>              # promote a proposal to stable
mlrc lc --deprecate <name>            # mark a proposal as deprecated
mlrc lc --reject <name>               # revert a proposal to experimental
mlrc --emit=ir <file.mlr>              # dump the SSA IR for a single function
mlrc --version                        # print the compiler version
mlrc --help                           # usage info
```

### How the output file is written

The output (`-o`, or the default name) is written to a temporary file
`.mlrc-<pid>-<n>` in the same directory and renamed over the target only
once it is complete. So:

- A **failed** compile (or any error exit) leaves an existing `-o` exactly
  as it was and exits non-zero; only the unfinished temporary file is
  removed. A **crash** also leaves `-o` untouched, but may leave a
  `.mlrc-<pid>-<n>` file behind (and a crash during `lc --fix`'s write-back
  may leave its `<file>.lc-backup-<pid>` backup, mode `0600`, which holds the
  original source).
- Replacing by rename means: a symlink at `-o` becomes a regular file (the
  link's target is not written), and other hardlinks to the old file keep
  the old contents. On Windows a read-only `-o` cannot be replaced.
- Permissions: an executable output is always `0755`, whatever was at
  `-o` before (never world-writable, never setuid/setgid/sticky; an
  existing mode-`000` file, which earlier compilers could not open at all,
  also becomes `0755`). Any other output: a new file is `0644 & ~umask`,
  and an existing `-o` keeps its permission bits `& 0777`.
- `mlrc lc --fix` is different: it edits your source file IN PLACE, on the
  path as given, so a symlinked source keeps its link (the file it points
  to is updated) and a hardlinked source keeps its inode. It first saves
  the original to `<file>.lc-backup-<pid>`; if the rewrite fails it writes
  the original back, and if even that fails it keeps the backup and says
  where it is. Only lc's own scratch files use the temporary-file path.
- A pipe, a terminal, `/dev/null` or another device (`CON`, `NUL` on
  Windows) is written directly, with no temporary file.
- The output may not be one of the source files -- the input or any
  import, however it is spelled (`./x.mlr`, a symlink, a hardlink):
  `mlrc` refuses with exit status 2 before writing anything.

### `mlr` runner

<!-- fence: cli-mlr-runner -->
```sh
mlr program.mlrbo                    # run a fat binary on any platform
mlr program.mlrbo arg1 arg2          # forward args to the child
mlr --version
mlr --help
```

The `mlr` runner auto-detects the host architecture (x86_64 / arm64 / Linux
/ Windows / macOS / Android), extracts the matching slice from `.mlrbo`,
BCJ-unfilters the decompressed code, and executes it -- through a name no
other run shares, so any number of `mlr` runs can happen at once:

- Linux and Android: from an anonymous `memfd_create` descriptor with
  `execveat(AT_EMPTY_PATH)`, so no file is written. Failing that, from a
  file created exclusively under `$TMPDIR` (else `/tmp`, or
  `/data/local/tmp` on Android) as `.mlr-exec.<pid>.<n>`, which is unlinked
  before the exec. Where no descriptor exec works (a kernel without
  `execveat`, or qemu-user), the macOS route below.
- macOS: the same exclusive file under `$TMPDIR`, run as a child; `mlr`
  waits, removes the file, and exits with the program's status (or dies of
  its signal). `SIGCHLD` is set to its default in `mlr` while it waits (the
  program gets the disposition it inherited back), so an ignored `SIGCHLD`
  cannot turn the program's status into 0; a fork or wait that fails is an
  error (exit 1), never a status.
- Windows: `.\mlr-run-<n>.exe` for the first of 64 slots whose lock,
  `.\mlr-run-<n>.lock`, `mlr` can open for writing. `mlr` holds the lock
  until it exits -- after the program does -- so no other run can rewrite
  the `.exe` before the program has started. Neither file is removed
  afterwards: the runner has no way to delete a file there, and
  `exec_process` ends the runner with the child's exit code; the next runs
  reuse the slots.
- Termux, where SELinux refuses the runner's own exec: the `mlr` shell
  wrapper (`packaging/mlr.sh`) makes a per-run file with `mktemp` and names
  it in `MLR_EXEC_FALLBACK`; the runner writes the slice there and exits
  120, and the wrapper runs the file and removes it.

`MLR_RUNNER_EXEC=file` or `=fork` forces the file or the child route on
Linux, and `MLR_RUNNER_TRACE=1` makes `mlr` name each route on stderr as it
tries it (the last one named is the one that ran); the suite uses both to
test the routes (row `runner_exec_paths_are_per_run`).

---

## 21. Living compiler

`mlrc lc` analyses MLRift source and produces a two-layer report. The
living compiler separates concerns into a **stable semantic core**
(correctness and structural issues) and an **adaptive surface layer**
(ergonomic migrations that lower to the same IR). This lets the language
evolve without destroying compatibility.

### Basic report

<!-- fence: lc-basic-report -->
```sh
mlrc lc file.mlr
```

Output has three sections: a telemetry summary, a fitness score
(layer-weighted, 0–100), and the patterns detected in each layer.
Patterns tagged `(auto-fix available)` can be rewritten mechanically.

### CI gating

<!-- fence: lc-min-fitness-ci -->
```sh
mlrc lc --min-fitness=60 file.mlr     # filter: only patterns with fitness >= 60
mlrc lc --ci file.mlr                 # exit non-zero if any pattern fires
mlrc lc --ci --min-fitness=50 file.mlr  # gate only on patterns >= 50
```

### Migration engine (auto-fix)

<!-- fence: lc-fix-dry-run -->
```sh
mlrc lc --fix file.mlr                # rewrite in place
mlrc lc --fix --dry-run file.mlr      # preview the rewritten source
```

The migration engine currently handles the `legacy_ptr_ops` pattern:

- `unsafe { *(addr as T) -> dest }`  →  `dest = loadN(addr)`
- `unsafe { *(addr as T) = val }`    →  `storeN(addr, val)`

Both forms lower to identical code at the codegen level, so the rewrite
is safe by construction.

### Proposal registry

The living compiler ships with a registry of candidate syntax evolutions,
each tagged with a lifecycle state (`experimental`, `stable`, or
`deprecated`):

<!-- fence: lc-list-proposals -->
```sh
mlrc lc --list-proposals
```

Proposals with triggers that match the current file fire inline in the
report. Under `#lang stable` (the default), only stable proposals fire.
Under `#lang experimental`, experimental proposals also fire as
"coming-soon" hints.

### Governance: persistent per-project state

Each project can override the compiler's baseline proposal states and
store them in a `.kernrift/proposals` file at the project root:

<!-- fence: lc-promote-deprecate-reject -->
```sh
mlrc lc --promote <name>     # move a proposal to `stable`
mlrc lc --deprecate <name>   # move a proposal to `deprecated`
mlrc lc --reject <name>      # revert to `experimental`
```

The first invocation creates `.kernrift/proposals`. Subsequent runs of
`mlrc lc` in that directory automatically load the overrides. The format
is one line per proposal:

<!-- fence: lc-proposal-registry-output -->
```text
slice_for_buffer_params stable
tail_call_intrinsic experimental
extern_fn_decls deprecated
```

This is how the governance layer actually works — the compiler has a
baseline, each project can pin its own decisions, and everything is
version-controlled alongside the source.

See [`docs/LIVING_COMPILER.md`](LIVING_COMPILER.md) for the full
blueprint and the pipeline design.

---

## 22. Language profiles (`#lang`)

A source file may pin its required language profile on the first line:

<!-- fence: lang-profile-stable -->
```mlr
#lang stable

fn main() {
    // only features promoted to the stable surface are allowed
    println("hello")
    exit(0)
}
```

<!-- fence: lang-profile-experimental -->
```mlr
#lang experimental

fn main() {
    // experimental features are also allowed
    exit(0)
}
```

Recognized profiles:

| Profile | Meaning |
|---|---|
| `stable` | Default. All stable features. Safe for production code. |
| `experimental` | Also allows features under active development. |

The directive must be the first non-empty line of the file. If absent,
the profile defaults to `stable`.

Profiles are part of the Living Compiler's two-layer model: the stable
semantic core doesn't change, but the adaptive surface layer may gate
certain features (like `tail_call()` or `extern fn` when those are added)
behind `#lang experimental`. This lets the language evolve without
breaking existing files — pin a file to `stable` and it keeps compiling
forever, even as new experimental features enter the language.

---

## 23. Freestanding mode

`mlrc --freestanding` produces a binary suitable for bare-metal:

- No automatic `exit(0)` at the end of `main`.
- No OS-specific syscall wrappers injected.
- The ELF entry point (`e_entry`) still points at `main` — you must
  provide `fn main()`. If you want a different name (e.g. `_start`),
  keep `fn main()` as the trampoline and have it call into your
  entry function.

<!-- fence: freestanding-build-command -->
```sh
mlrc --freestanding --arch=arm64 kernel.mlr -o kernel.elf
```

Use this for kernel entry points, bootloaders, and embedded firmware.
The programmer is responsible for setting up the stack and handling
any return from `main`. Mark functions that never return with
`@noreturn` so the compiler skips the return-path check; annotate
interrupt handlers with `@naked` to suppress the prologue/epilogue.

Freestanding example:

<!-- fence: freestanding-kernel-vga -->
```mlr
@noreturn
fn main() {
    // kernel entry — set up your own state, never returns
    u64 vga = 0xB8000
    store16(vga + 0, 0x0F48)  // 'H' bright white
    store16(vga + 2, 0x0F69)  // 'i'
    while true { }
}
```

### Stack size warnings

The compiler prints a warning to stderr when a function's stack frame
exceeds 32768 bytes:

<!-- fence: freestanding-stack-warning-text -->
```text
warning: large stack frame (49000 bytes) in function 'parse_module'
```

This catches accidental large local arrays that could overflow a kernel
stack. Big dispatch functions with many mutually exclusive branches
legitimately allocate slots across branches; the threshold is set high
enough to let those pass.

---

## 24. Extern functions

`extern fn` declares a function that is resolved by the platform linker at
link time. It has no body — the signature names an external symbol (typically
from libc or another static library):

<!-- fence: extern-libc-strlen-write -->
```mlr
extern fn strlen(u64 s) -> u64
extern fn write(u64 fd, u64 buf, u64 len) -> u64

fn main() {
    u64 msg = "hello from MLRift via libc!\n"
    write(1, msg, strlen(msg))
    exit(0)
}
```

Compile to a relocatable object and link with the platform toolchain:

<!-- fence: extern-libc-link-recipes -->
```sh
# Linux
mlrc --emit=obj extern_libc.mlr -o extern_libc.o
gcc extern_libc.o -o extern_libc -no-pie

# macOS
mlrc --target=macos --emit=obj extern_libc.mlr -o extern_libc.o
clang extern_libc.o -o extern_libc

# Windows
mlrc --target=windows --emit=obj extern_libc.mlr -o extern_libc.obj
link extern_libc.obj msvcrt.lib /ENTRY:main /SUBSYSTEM:console
```

The compiler emits relocations in the native format of each target:

| Target        | Format  | Relocation                |
|---------------|---------|---------------------------|
| Linux x86_64  | ELF     | `R_X86_64_PLT32`          |
| Linux ARM64   | ELF     | `R_AARCH64_CALL26`        |
| macOS x86_64  | Mach-O  | `X86_64_RELOC_BRANCH`     |
| macOS ARM64   | Mach-O  | `ARM64_RELOC_BRANCH26`    |
| Windows x64   | COFF    | `IMAGE_REL_AMD64_REL32`   |
| Windows ARM64 | COFF    | `IMAGE_REL_ARM64_BRANCH26`|

`extern fn` names shadow built-ins: if you declare `extern fn write(...)`,
calls to `write` resolve to the libc symbol instead of the `write` syscall
built-in. This lets you opt into the platform runtime on demand.

Note that programs that call buffered libc functions (like `printf` or
`puts`) from `main()` should exit via a libc `exit()` rather than the
built-in `exit()` — the built-in uses a raw syscall that bypasses libc's
stdio flush on exit. The safest pattern is to declare `extern fn exit`
and use that:

<!-- fence: extern-libc-exit-puts -->
```mlr
extern fn exit(u64 code)
extern fn puts(u64 s) -> u64

fn main() {
    puts("flushed through stdio")
    exit(0)
}
```

### `@dynamic extern fn`

`@dynamic extern fn name(...)` declares a function that the produced
executable binds at load time from a shared library (libc, libm, libcuda,
libamdhip64 ...): `mlrc --arch=x86_64` writes a dynamically linked Linux ELF
with a PLT, a `DT_NEEDED` entry per library and a glibc start stub. No
external linker is involved.

- Known defects:
  - `@dynamic extern` is not supported for arm64 yet (#770; the arm64
    PLT/GOT emitter is #772). An `--arch=arm64` Linux build of a program that
    declares one, directly or through an import, is refused with
    `error: @dynamic extern is not supported for arm64 yet (known defect #770;
    the arm64 PLT/GOT emitter is #772)`. Before the refusal it silently wrote
    an x86-64 executable.
  - Only the x86-64 Linux ELF executable links the calls (#774). Every
    other output -- `--emit=pe`, `--emit=macho`, `--emit=android` and
    `--emit=obj` on either arch, and every slice of a fat build -- compiles,
    and a `@dynamic extern` call in it is left unresolved: the program runs
    and gets a wrong value or crashes when it reaches the call (an x86-64
    `--emit=pe` or fat build of `examples/libm_smoke.mlr` prints
    `tanhf(0.5) = 0.5000000`). These are not refused, because a program that
    reaches its `@dynamic` calls only on x86-64 Linux (`std/exe_path.mlr`
    guards `readlink` by `get_arch_id()`) works in the other formats. Use
    `--arch=x86_64` for any program that calls one.

---

## 25. Binary formats

| Format | Produced by | Use |
|---|---|---|
| `.mlrbo` fat binary | default (no `--arch`) | Cross-platform distribution — `mlr` picks the right slice |
| ELF executable | `--arch=x86_64` / `--arch=arm64` on Linux | Native Linux binary |
| ELF relocatable | `--emit=obj` | Link into an external object (`.o`) |
| Mach-O | `--emit=macho` | macOS executable (x86_64 or arm64) |
| PE | `--emit=pe` | Windows `.exe` |
| Android PIE ELF | `--emit=android` | Android ARM64 (default) or x86_64 (`--arch=x86_64`) |
| Assembly listing | `--emit=asm` | Human-readable disassembly with labels |

A `.mlrbo` fat binary packs up to 8 platform slices (Linux x86_64, Linux
ARM64, Windows x86_64, Windows ARM64, macOS x86_64, macOS ARM64, Android
ARM64, Android x86_64), each BCJ+LZ4 compressed. The `mlr` runner
extracts and executes the slice matching the current host at startup.

---

## Appendix A. ABI reference

This is a quick reference for anyone reading the code `mlrc` generates or
linking it against other toolchains. It's the minimum you need to
reason about register allocation, interoperate with C, or write
`@naked` functions.

### x86_64

| Target  | Arg regs (1..6/8)                   | Return | Callee-saved                    | Stack align at CALL |
|---------|-------------------------------------|--------|---------------------------------|---------------------|
| Linux   | `rdi rsi rdx rcx r8 r9` (then stack) | `rax`  | `rbx rbp r12 r13 r14 r15 rsp`   | 16                  |
| macOS   | same (System V)                     | `rax`  | same                            | 16                  |
| Windows | `rcx rdx r8 r9` (then stack, +32 shadow) | `rax` | `rbx rbp rdi rsi rsp r12..r15 xmm6..xmm15` | 16 |

- MLRift currently allocates only GPRs — no XMM usage in generated
  code, so the caller-saved XMM registers are irrelevant to user code
  but matter when you link against C.
- On Windows, the first 32 bytes of the stack below `rsp` at call time
  are a **shadow** area owned by the callee. `mlrc` allocates it for you.
- `@naked` functions get no prologue/epilogue — you're responsible for
  stack alignment if you call into user code.

### arm64 (AArch64)

| Target       | Arg regs  | Return | Callee-saved       | Syscall nr in |
|--------------|-----------|--------|--------------------|---------------|
| Linux        | `x0..x7`  | `x0`   | `x19..x28 sp fp lr` | `x8`          |
| macOS        | `x0..x7`  | `x0`   | same               | `x16`         |
| Android      | `x0..x7`  | `x0`   | same               | `x8`          |
| Windows arm64| `x0..x7`  | `x0`   | same               | (no syscalls; uses kernel32 IAT) |

## Appendix B. Syscall numbers

`mlrc`'s builtins lower to real kernel syscalls. The table below is the
number used by each builtin on each supported (OS × arch) target.
Useful when reading `--emit=asm` output, stepping through with a
debugger, or writing portable code that uses `syscall_raw`.

### Linux x86_64

| Builtin    | nr  | C name          |
|------------|-----|-----------------|
| `write`    | 1   | `write`         |
| `read`     | 0   | `read`          |
| `exit`     | 231 | `exit_group`    |
| `alloc`    | 9   | `mmap`          |
| `dealloc`  | 11  | `munmap`        |
| `file_open`| 2   | `open`          |
| `file_read`| 0   | `read`          |
| `file_write`|1   | `write`         |
| `file_close`|3   | `close`         |
| `time_ns`  | 228 | `clock_gettime` |
| `set_executable` | 90 | `chmod` |

`syscall_raw(nr, a1, a2, a3, a4, a5, a6)` passes `nr` in `rax` and the
arguments in `rdi rsi rdx r10 r8 r9` (standard Linux x86_64 ABI). The
table above covers every `mlrc` builtin that lowers to a syscall — for
anything else you're calling directly, get the number from the kernel's
own table at
[`arch/x86/entry/syscalls/syscall_64.tbl`](https://github.com/torvalds/linux/blob/master/arch/x86/entry/syscalls/syscall_64.tbl).
Example: `getpid` is syscall 39 — `uint64 pid = syscall_raw(39, 0, 0, 0, 0, 0, 0)`.

### Linux arm64

| Builtin    | nr  |
|------------|-----|
| `write`    | 64  |
| `read`     | 63  |
| `exit`     | 93  |
| `alloc`    | 222 (`mmap`)  |
| `dealloc`  | 215 (`munmap`) |
| `file_open`| 56  (`openat`) |
| `time_ns`  | 113 (`clock_gettime`) |
| `set_executable` | 53 (`fchmodat`) |

`syscall_raw` passes nr in `x8` and args in `x0..x5`. Complete numbering
list: Linux kernel
[`include/uapi/asm-generic/unistd.h`](https://github.com/torvalds/linux/blob/master/include/uapi/asm-generic/unistd.h)
(arm64 uses the generic table).

### macOS x86_64

macOS syscall numbers use the high nibble to encode the syscall class
(2 = Unix class). The numbers below are the full 32-bit values passed
in `rax`; arguments go in `rdi rsi rdx rcx r8 r9` like Linux.

| Builtin    | nr          | C name   |
|------------|-------------|----------|
| `exit`     | `0x2000001` | `exit`   |
| `write`    | `0x2000004` | `write`  |
| `read`     | `0x2000003` | `read`   |
| `alloc`    | `0x20000C5` | `mmap`   |
| `time_ns`  | `0x2000074`, then `0x1000059` | `gettimeofday(NULL, NULL, &mach_absolute_time)`, then Mach trap 89 `mach_timebase_info_trap` |

A Mach trap is class 1 (`0x1000000 | n`) and reports failure as a non-zero
`kern_return_t` in `rax`, without the carry flag. (MLRift adds no errno
fix-up after any macOS trap yet, KernRift #622; none will ever follow a Mach
trap.)

### macOS arm64

On arm64 macOS, the syscall number goes in **`x16`** (not `x8` as on
Linux). Numbers are the plain Darwin numbers, not the class-tagged form.

| Builtin    | nr  |
|------------|-----|
| `exit`     | 1   |
| `write`    | 4   |
| `read`     | 3   |
| `alloc`    | 197 |
| `time_ns`  | 116 (`gettimeofday`), then -89 (Mach trap 89, `mach_timebase_info_trap`) |

A Mach trap's number is negative in `x16` (`movn x16, #88` is -89).

Darwin syscall table (both arches): xnu
[`bsd/kern/syscalls.master`](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/kern/syscalls.master).
On x86_64 macOS, OR the base number with `0x2000000` to form the `rax`
value (e.g. `exit` = `1 | 0x2000000 = 0x2000001`).

### Windows

Windows x86_64 and arm64 do not use direct syscalls — every I/O and
process-control builtin lowers to a call through the binary's Import
Address Table (IAT) against `kernel32.dll`:

| Builtin            | kernel32 import            |
|--------------------|----------------------------|
| `exit`             | `ExitProcess`              |
| `write`            | `GetStdHandle` + `WriteFile` |
| `read`             | `GetStdHandle` + `ReadFile` |
| `alloc`            | `VirtualAlloc`             |
| `dealloc`          | `VirtualFree`              |
| `file_open`        | `CreateFileA`              |
| `file_read`        | `ReadFile`                 |
| `file_write`       | `WriteFile`                |
| `file_close`       | `CloseHandle`              |
| `exec_process`     | `CreateProcessA` + `WaitForSingleObject` + `GetExitCodeProcess` + `ExitProcess` |
| `set_executable`   | no-op (Windows has no executable bit) |

`syscall_raw` is **not supported** on Windows — the platform has no
stable syscall numbering. The `--target=windows` PE output uses IAT
imports exclusively.

## Appendix C. `--emit=obj` section layout

A relocatable object file (`.o` on Linux/macOS, `.obj` on Windows) produced
by `--emit=obj` contains the minimum set of sections the platform linker
needs. No `.rodata`, no `.bss`, no `.data` — string literals and static
scalars are placed at the end of `.text` and referenced with RIP-relative
addressing.

### Linux x86_64 / arm64 (ELF)

| Index | Name              | Type      | Purpose |
|-------|-------------------|-----------|---------|
| 0     | (null)            | NULL      | required by ELF |
| 1     | `.text`           | PROGBITS  | code + string literals + static scalars |
| 2     | `.data`           | PROGBITS  | (emitted empty — static data lives inside `.text`) |
| 3     | `.symtab`         | SYMTAB    | every `fn` is a symbol; `main` is `GLOBAL`, others `LOCAL` |
| 4     | `.strtab`         | STRTAB    | symbol name strings |
| 5     | `.shstrtab`       | STRTAB    | section header names |
| 6     | `.note.GNU-stack` | PROGBITS (flags=0) | marks the binary as non-exec-stack so `ld` doesn't warn |
| 7     | `.rela.text`      | RELA      | only present if the program uses `extern fn` |

Relocation types for `extern fn` call sites:
- **x86_64**: `R_X86_64_PLT32` (disp32 = -4 addend)
- **arm64**: `R_AARCH64_CALL26` (addend 0)

### macOS x86_64 / arm64 (Mach-O)

One `__TEXT,__text` section containing code + string literals. Symbol
names are prefixed with an underscore (`_main`, `_write`) as required
by the Darwin C ABI. `extern fn` call sites use relocations
`X86_64_RELOC_BRANCH` (x86_64) and `ARM64_RELOC_BRANCH26` (arm64).

### Windows x86_64 / arm64 (COFF `.obj`)

One `.text` section, one COFF symbol table. No underscore prefix on
x86_64. `extern fn` call sites use relocations
`IMAGE_REL_AMD64_REL32` (x86_64) and `IMAGE_REL_ARM64_BRANCH26` (arm64).

### Linking with gcc or clang

<!-- fence: appendix-c-emit-obj-recipe -->
```sh
# Linux
mlrc --emit=obj prog.mlr -o prog.o
gcc prog.o -o prog -no-pie

# No more "missing .note.GNU-stack" warning as of v2.6.3 — the compiler
# emits the section by default so linked binaries get a non-executable
# stack.
```

## Appendix D. `.mlrbo` fat-binary format (v2)

The runtime format for `.mlrbo` files — directly parseable without any
MLRift toolchain.

**Layout**:
<!-- fence: mlrbo-header-layout-table -->
```text
offset  size  field
0x00    8     magic:        "MLRBOFAT"
0x08    4     version:      u32 = 2
0x0C    4     arch_count:   u32 (currently emitted as 8)
0x10    (arch_count × 48)   arch descriptor table
...     compressed slice blobs (per arch)
```

> **Note**: the descriptor reserves `runtime_offset` / `runtime_len`
> for per-arch mlr-runner blobs, but the current emitter writes them
> as `0` and the runner ignores them. Decoders should treat those
> fields as informational only.

**Arch descriptor** (48 bytes each, one per slice):
<!-- fence: mlrbo-slice-descriptor-table -->
```text
offset  size  field
+0x00   4     arch_id:           u32 (see table below)
+0x04   4     compression:       u32 (1 = LZ4 frame, preceded by BCJ filter)
+0x08   8     slice_offset:      u64 (from start of file)
+0x10   8     slice_comp_size:   u64
+0x18   8     slice_uncomp_size: u64
+0x20   8     runtime_offset:    u64 (reserved, emitted as 0)
+0x28   8     runtime_len:       u64 (reserved, emitted as 0)
```

**Arch IDs**:

| id | OS       | arch   |
|----|----------|--------|
| 1  | Linux    | x86_64 |
| 2  | Linux    | arm64  |
| 3  | Windows  | x86_64 |
| 4  | Windows  | arm64  |
| 5  | macOS    | x86_64 |
| 6  | macOS    | arm64  |
| 7  | Android  | arm64  |
| 8  | Android  | x86_64 |

**Decompression**: each slice is LZ4-compressed with a BCJ filter
applied *before* compression. On extraction the runner first LZ4-
decompresses, then runs the matching BCJ filter in reverse to restore
the original call/jmp offsets. BCJ filter selection:
- x86-family arch_ids (1, 3, 5, 8): x86_64 BCJ filter (rewrites `E8`/`E9`
  disp32 offsets to absolute, for better compression).
- arm-family arch_ids (2, 4, 6, 7): AArch64 BCJ filter (rewrites `BL`
  imm26 fields).

Edge case: the x86_64 BCJ filter is a no-op when the slice is shorter
than 5 bytes (the minimum length of an `E8`/`E9` disp32 instruction),
and the arm64 filter is a no-op on slices shorter than 4 bytes. Both
conditions happen only for pathologically tiny test programs and are
safe — there is nothing to rewrite in either direction, so
encode+decode remains a perfect round-trip.

**Minimal Python decoder**:
<!-- fence: mlrbo-python-parser -->
```python
import struct, lz4.frame

def parse_mlrbo(path):
    d = open(path, 'rb').read()
    assert d[:8] == b'MLRBOFAT'
    ver, n = struct.unpack_from('<II', d, 8)
    assert ver == 2
    slices = []
    for i in range(n):
        off = 16 + i * 48
        (arch_id, compression,
         slice_off, comp_sz, uncomp_sz,
         rt_off, rt_len) = struct.unpack_from('<IIQQQQQ', d, off)
        raw_lz4 = d[slice_off:slice_off + comp_sz]
        # NOTE: you still need to reverse the BCJ filter after lz4 decode
        decompressed = lz4.frame.decompress(raw_lz4)
        slices.append((arch_id, decompressed))
    return slices
```

`arch_count` is currently 8 (Linux x86_64, Linux arm64, Windows x86_64,
Windows arm64, macOS x86_64, macOS arm64, Android arm64, Android x86_64).
The descriptor table is fixed-stride so decoders can skip ahead by
`16 + arch_count × 48` to locate the first compressed blob. Future
targets (e.g. FreeBSD) can be added by bumping `arch_count` without
format-version changes.

---

*See the `examples/` directory for runnable programs demonstrating every
feature in this reference.*
