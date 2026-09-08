# Two legacy-backend float defects: root cause, fix, evidence

Branch `legacy-float-fix`, based on `main` @ `9a005a2`.

| commit | what |
| --- | --- |
| `8a82b21` | fix(legacy): stop dropping unary minus on float expressions |
| `64ddbf5` | fix(legacy): read and write float statics through the float register |
| `8cee732` | test(diff): add the float-static and negative-float rows the corpus promised |
| `7ec72d8` | chore: refresh committed bootstrap |

Gates: `make test` **771/771** (769 baseline + the 2 new rows), `make bootstrap`
**PASS** (fixed point, 1867779 bytes), byte identity **4/4 unchanged**,
`tests/diff/run.sh` **12 pass / 0 fail / 1 skip** in `backend` mode and
**15 pass / 0 fail** in `crossarch` mode.

---

## 1. Root cause — defect A: float statics

**Not placement, and not the data.** The static data section was correct the
whole time; a hexdump of a pre-fix legacy binary with `static f64 f1 = 1.5,
f2 = 2.5, f3 = 3.5` shows `...f83f ...0440 ...0c40` at the tail, i.e. the exact
IEEE-754 bytes. Nothing ever loaded them.

`src/codegen.mlr` and `src/codegen_aarch64.mlr` have a table,
`static_fkinds`, that the parser fills in for `static f64 x` / `static f32 x`
(`static_set_fkind_last`, `static_fkind_of`, codegen.mlr:1469-1493). Before
this change **only `src/ir.mlr` and `src/analysis.mlr` ever read it** — grep for
`static_fkind_of` on `9a005a2` returns exactly those two consumers. Both legacy
backends went straight to `emit_static_load` / `emit_a64_static_load`, which is
an integer `mov rax, [rip+d]` / `ldr x0, [x16]`, and then fell out of the branch
**without setting `expr_is_float`**.

So the value arrived in the integer register and was announced as an integer,
while every consumer of a float expression in these backends reads `xmm0` /
`d0`. `bits64(fd)` therefore passed **an untouched `xmm0`**, and `fd == 5.0`
compared `xmm0` against the literal. The bits were never involved.

That single fact explains every part of the symptom, including the parts that
looked contradictory:

* **"reads 0"** — alone in a file nothing has touched `xmm0` yet, so the callee
  reads zero.
* **"integer statics at the same offset read fine"** — `rax` is where an
  integer belongs, so the missing crossing costs nothing.
* **"a store to one float static makes a *different* one read back the value
  written to the first"** — the store was the last thing to load that register.
  The reads are returning the store's leftover.
* **The context dependence, which is the trap.** Nothing about the *number* of
  preceding statics matters; what matters is whether **any float work has
  happened**. In the corpus-shaped file the five integer statics are followed by
  `f64 a = 5.0 … if a > c`, which leaves 5.0 in `xmm0`; a `bits64(fd)` appended
  after that prints `4617315517961601024` and looks perfectly correct, while
  `fd == 5.0` two lines later is still wrong. Reproduced verbatim before
  touching anything (§4).

The same missing crossing appears at four more places in each backend, all
found by walking every `static_lookup` call site:

* **scalar static WRITE** — `emit_static_store` writes `rax`, so a float value
  sitting in `xmm0` was never brought across and the store wrote junk.
* **static float ARRAY read** — the scaled SIB / `ldr` load lands in the integer
  register with no `expr_is_float`.
* **static float ARRAY write** — the value is parked through `rax`, so
  `arr[i] = 2.75` parked junk and stored it.
* **`expr_is_float` was never CLEARED on the integer-static path.** It kept
  whatever the previous expression set. On x86 legacy,
  `S { x: <float local>, y: <integer static> }` read `y` as **the bits of x**:
  the struct-literal path saw a stale `1` and emitted `movq rax, xmm0` over the
  value it had just loaded. Same silent-wrong-value class, same code site, so it
  is fixed here rather than filed. (arm64 legacy does not reproduce this shape;
  the clear is added there defensively and costs nothing — byte identity
  unchanged.)

**Fix**: consult `static_fkind_of` on the read paths and cross into
`xmm0`/`d0` via the existing `emit_rax_bits_to_xmm0` /
`emit_a64_x0_bits_to_float`; cross the other way on the write paths via the
existing `emit_float_bits_to_rax` / `emit_a64_float_bits_to_x0`; clear
`expr_is_float` on the integer path. Five sites per backend, no new helpers.

## 2. Root cause — defect B: unary minus on floats

`src/codegen.mlr` (kind 34) and `src/codegen_aarch64.mlr` (kind 34) ran the
**integer** arm unconditionally:

```
} else if wok == 31 {
    emit_byte(0x48); emit_byte(0xF7); emit_byte(0xD8)   // neg rax
}
```

For a float operand the value is in `xmm0`/`d0` and `rax`/`x0` holds junk. So
`neg` negated something no consumer reads, and the register the caller *does*
read came back **unchanged**: the sign was silently dropped. Not "lost at the
declaration" — the declaration is just where it is most visible. Confirmed on a
literal (`f64 c = -2.5` → bits `4612811918334230528`, i.e. `+2.5`), on a
variable (`-b` a no-op), on a float static (`-fd`), inside a product
(`b * 2.0` = `+5.0`) and in comparison (`b < 0.0` false). `b == -2.5` compared
equal in both backends *because the right-hand literal lost its sign too* —
which is exactly why a naive differential row would have passed on it.
Runtime `0.0 - x` was always correct, because that is a BinOp and takes the
float path.

**Fix**: lower `-x` on a float as `0.0 - x` — `movsd xmm1,xmm0 / xorpd xmm0,xmm0
/ subsd xmm0,xmm1` on x86, `fmov d1,d0 / fmov d0,xzr / fsub d0,d0,d1` on arm64,
and the `ss`/`s` forms for f32.

**Why subtraction and not a sign-bit flip**, which would be one instruction:
`src/ir.mlr:2016-2024` lowers float negate as `IR_FSUB(float_zero, src)`, with
an explicit comment that `IR_NEG` would corrupt IEEE bits. A sign-bit flip
disagrees with that on `-0.0` (`0.0 - 0.0` is `+0.0`; a flip gives `-0.0`) and
on NaN payloads. Backend *agreement* is the property under test, so the legacy
backends copy the IR lowering exactly. The `-0.0` case is pinned as a row in
both new gates so the choice is visible rather than accidental; §7 records it as
a deliberate non-fix.

## 3. The four-backend sweep

One sentence each, as required.

* **x86_64 IR (`src/ir.mlr` → `src/ir.mlr` x86 lowering)** — has **neither**
  defect: it reads `static_fkind_of` at `ir.mlr:4278` (scalar statics) and
  `ir.mlr:3804` (static arrays), and lowers float negate as
  `IR_FSUB(0.0, src)`; pre-fix it scores 35/35 on the new absolute-value gate.
* **aarch64 IR (`src/ir_aarch64.mlr`)** — has **neither** defect, and cannot:
  it consumes the same architecture-independent IR that `src/ir.mlr` builds, so
  the fkind and FSUB decisions are made once upstream; pre-fix it is
  byte-identical to the x86 IR backend on the gate (verified, not assumed) and
  also scores 35/35.
* **x86_64 legacy (`src/codegen.mlr`)** — had **both** defects plus the stale
  `expr_is_float` variant; pre-fix it fails **27 of the 35** absolute-value rows
  and diverges on **28 of the 45** corpus rows. Fixed at five sites.
* **aarch64 legacy (`src/codegen_aarch64.mlr`)** — had **both** defects, in
  structurally identical code; pre-fix it fails **26 of the 35** rows and
  diverges on **27 of the 45** corpus rows. The one row it did **not** fail is
  the stale-flag probe (row 17), which is x86-legacy-only. Fixed at the same
  five sites.

The `--legacy` flag is the only difference between rows 1/3 and 2/4, and each
backend was tested separately in all four `{arch} × {backend}` combinations
rather than inferred from its sibling.

## 4. Both context shapes of defect A, proven

Built **before** any source change, per the brief, and kept:

**Shape 1 — alone in a file** (`A_alone.mlr`): the reproducer from the brief.

```
before   IR: 4617315517961601024 / 1      legacy: 0 / 0
after    IR: 4617315517961601024 / 1      legacy: 4617315517961601024 / 1
```

**Shape 2 — reached after other float work** (`A_ctx.mlr`, the corpus file's own
shape with a float static appended). This is the trap: the first line reads
**correctly by accident** even before the fix, because `if a > c` left 5.0 in
`xmm0`.

```
before   line 10 (bits64(fd)):  IR 4617315517961601024   legacy 4617315517961601024   AGREE (by accident)
         line 11 (fd == 5.0):   IR 1                     legacy 0                     DIVERGE
after    all 11 lines identical in all four configs
```

A fix validated only on shape 1 would have missed nothing here, but a fix
validated only on shape 2 would have been graded on a line that was already
passing. Both shapes are now rows in `tests/diff/corpus/static_init.mlr`
(rows 10-12 are shape 1, rows 19-20 the same reads after float work, rows 22-23 the same reads after a store to a different float static) and in
`tests/float_static_bits.mlr` (checks 1-3 and 4-5).

## 5. Mirrors — asked explicitly, and tested

| mirror | verdict |
| --- | --- |
| **f32 as well as f64, defect A** | Yes, same defect. `static f32 fs = 1.5` read back 0. Fixed; the parser stores f32 statics as f32 bits, verified `1069547520` = `0x3FC00000` in all four backends. |
| **f32 as well as f64, defect B** | Yes. `-1.5f` stored `+1.5f`. Fixed via `subss`/`fsub s`. Must be written `1.5f`: see §7 on the unsuffixed-f32 gap. |
| **static float ARRAYS** | Yes, both defects, both element widths. `static f64[3]` and `static f32[3]` read and write correctly now; pinned as rows. |
| **unary minus on INTEGERS** | Unaffected — the new code is gated on `expr_is_float != 0`, and `-iv` / `0 - iv` on an `i64` gives `-7` in all four backends before and after. Pinned as a row. |
| **`~` on floats** | Was broken at the same site (`not rax` on junk gave `~1`). Now complements the raw IEEE bits, matching `IR_NOT` on the vreg payload: `~2.5` = `13833932155375321087`, `~1.5f` = `18446744072640004095`. Pinned. |
| **`!` on floats** | Was broken at the same site — pre-fix legacy answered `!2.5 = 1` and `!0.0 = 0`, i.e. exactly inverted. Now tests the raw bits like `IR_CMP_EQ` against integer zero: `!2.5 = 0`, `!0.0 = 1`. Pinned. |
| **`-0.0`** | Both lowerings are defensible and they disagree, so it is pinned rather than left to chance: `bits64(-0.0)` is `0` (`+0.0`) in all four backends, because all four lower `-x` as `0.0 - x`. |
| **compound `+=` on a float static** | Works; pinned. |

## 6. How each new gate was proven able to fail

Nothing below was assumed. Every perturbation was applied in a **git-free**
copy (`cp -a` then `rm -rf .git`; `git -C <copy> status` confirmed
`fatal: not a git repository`, so no `checkout` could reach the real worktree
through the `.git` pointer file), and every perturbation touched the **input or
the reference**, never the gate's own logic.

**1. `tests/float_static_bits.mlr` (new, 35 absolute-value rows, both backends).**
   * Against the **pre-fix emitters** (both codegen files restored from
     `9a005a2` in the scratch copy, recompiled): `float_static_bits_legacy`
     FAILS with `rc=27` and prints `FLOAT_STATIC_BITS FAIL`, on x86 and arm64
     alike, while `float_static_bits_ir` still PASSES. The IR arm passing is
     what makes this a comparison rather than a self-fulfilling row.
   * **Every** expected value perturbed, one at a time: 35 rows × 4 backend
     configs = **140 perturbations, zero inert**. Each one produced a non-zero
     exit code *and* the FAIL marker. Not a sample — the whole set.
   * The verdict and the exit code are structurally tied: the program exits with
     the number of mismatches and prints `FLOAT_STATIC_BITS OK` only at zero, and
     the harness requires **both** `rc == 0` and the marker.
   * **Every `want` was computed from the IEEE-754 encoding** (by hand and
     cross-checked with `python3 struct.pack`), never by running the compiler
     under test. This is the specific hole that let the float-static defect hide:
     a differential row passes whenever the two backends agree, *including when
     they agree on the same wrong answer*, so a purely differential corpus could
     never have caught it and a reference taken from either backend would have
     baked the defect in.

**2. `tests/diff/corpus/static_init.mlr` (45 rows, legacy vs IR).**
   A differential row cannot be perturbed through its input — a change to the
   source moves both backends together — so it is perturbed through the
   **compiler**: against the pre-fix emitters `diff_corpus_backend` FAILS
   (`rc=1`), with **28 of 45** rows differing on x86 and **27 of 45** on arm64.
   Every printed value was additionally checked against the same independent
   IEEE-754 references, so the file is not merely "the two agree".

**3. The byte-identity harness.** Proven able to fail before being trusted:
   inserting one unused local into the frozen source made **all four** rows
   report MOVED and the script exit 1; restoring it returned all four to OK and
   exit 0. Again all four members, not one.

**4. `make test`, not `bash tests/run_tests.sh`.** Every run in this report used
   `make test`, which builds `/tmp/mlrc-test` around the freshly built
   `./build/mlrc`. Baseline on this branch is 769/769 and is now 771/771; the
   main checkout's 770 is the KernRift `krc` row and was not chased.

## 7. Byte identity — the four hashes

Unchanged in all four configs, before and after every commit:

```
x86_64 ir        13c70804a997f908ca4016a7db327c6f
x86_64 --legacy  bd3d15f665a13f8a3b28de1c96ded224
arm64  ir        7507b0321fec3b5540641f64ccd3e30c
arm64  --legacy  15aa10aefa681b5eeb3cd062f38e9fbf
```

This is the expected result and it is load-bearing rather than a formality. The
compiler's own source (`build/mlrc.mlr`, the concatenation of `SRCS`) contains
**no float static, no float array, and no unary minus on a float** — checked, not
assumed. It *does* contain f64 locals and float arithmetic (`src/runtime.mlr`
`fmt_f64`, `src/parser.mlr` float-literal packing, `src/format_ptx.mlr`), so the
gate is not vacuous on floats generally; it is specifically insensitive to the
two constructs being fixed.

The one change with wider reach was clearing `expr_is_float` on the integer
static path, which runs on **every** static read and so could in principle have
moved the legacy hashes. It was committed separately from defect B for exactly
that attribution, measured, and did not move them. Nothing was landed on a
moved hash.

The known gap the frozen baseline does not cover — PE output — is unchanged by
this work: no PE-specific code was touched, and `tests/pe/win_io_freeze.mlr`
(inside `make test`) still passes.

## 8. Found and NOT fixed, with reasoning

These are stated rather than silently parked. None is a regression from this
change; all three are pre-existing and all three were found while mapping the
defect surface.

### 8a. `println()` of a float under `--legacy` — missing feature, not a miscompile

```
f64 v = 0.0 - 10.5
println(v)     // IR: -10.500000        legacy: 10
println(10.5)  // IR:  10.500000        legacy: 10
```

The legacy `print`/`println` handler (`src/codegen.mlr:6245`) has exactly two
paths, string and integer; the integer path formats whatever is in `rax`. The IR
backend routes floats through `IR_FMT_F64` (`src/ir.mlr:2789`), a lowered
runtime routine that the legacy backends have no equivalent of.

**Why elsewhere:** this is not a missing register crossing, it is a missing
float-to-decimal formatter that would have to be **hand-emitted twice**, once in
x86-64 machine code and once in AArch64 — several hundred bytes of emitter each,
with its own rounding and `1e18` overflow behaviour to keep bit-compatible with
`IR_FMT_F64`. That is a feature, not a bug fix, and the brief is explicit that a
partial fix which looks correct is worse than a documented defect. It is also
why the new corpus rows inspect float **bits** and never print a float.

A cheap mitigation exists and I deliberately did **not** take it: refuse
`print`/`println` of a float expression under `--legacy` at compile time, which
turns silent garbage into a hard error. It is out of scope, it turns
currently-compiling programs into compile errors on an opt-out backend, and it
would make the corpus SKIP rather than pass — it should be a decision, not a
side effect of this task. Recommended as the next step if the formatter is not
wanted.

### 8b. Unsuffixed f32 literals under `--legacy` — missing narrowing conversion

```
f32 a = 1.5           // IR: 1069547520      legacy: 0
f32 a = 1.5f          // both: 1069547520
```

`src/codegen.mlr:4001` produces an **f64** in `xmm0` for a literal without the
`f` suffix (only the suffix emits `cvtsd2ss`), and the `f32` declaration then
stores with `movss`, which writes the **low 32 bits of the f64** — zero for any
ordinary value. The legacy backends never insert an f64→f32 narrowing (or an
f32→f64 widening) on a declaration, an assignment, a call argument or a return.

**Why elsewhere:** the honest fix is conversion insertion at all four of those
positions in both legacy backends, driven by declared types the backends only
partially track (`var_type_lookup` covers locals and parameters; struct fields
and array elements would need new plumbing). That is a type-flow feature spanning
the whole backend, not a localised emitter bug, and guessing at it is exactly the
failure mode the brief warns about. It is disclosed in the corpus header, and
every f32 literal in both new gates is `f`-suffixed so no row passes *because of*
it.

### 8c. LOCAL float arrays carry no element type — in **both** backends

```
f64[4] la
la[0] = 1.25
la[1] = 2.75
println(bits64(la[0] + la[1]))
// x86 IR 9221683186994511872 (NaN)   arm64 IR 9221683186994511872 (NaN)
// expected 4616189618054758400 (4.0)
```

`0x3FF4000000000000 + 0x4006000000000000 = 0x7FFA000000000000`, a NaN — the two
element bit patterns are being added as **integers**. `static_fkinds` records a
float kind for *static* arrays only; a local `f64[N]` records its element
**size** (`arr_elem_table`) and nothing about its class, in every backend. So
`la[i]` produces an integer-typed value and `+` lowers to `IR_ADD` /
`add rax, rcx`. Going through a named local (`f64 t0 = la[0]`) is correct,
which is why this has stayed invisible.

**Why elsewhere, and why it is genuinely a different bug:** this is **not** a
backend divergence — both IR backends produce the same NaN, so it is not in the
class this task addresses, and no differential harness can see it. It is a defect
in the **default** backend, which makes it higher-stakes than anything above, and
the fix is a new per-local-array element-kind table threaded through the parser
and all four backends. Fixing the default backend's type flow under a
legacy-backend ticket, on the same branch, would be the exact scope creep that
makes a change hard to review. My static-array write fix is value-driven and so
already makes the *store* land correctly for local float arrays; the *read* still
returns an integer-typed value, unchanged.

Suggested landing spot: extend `arr_elem_table` with a fkind column beside
`elem_size`, set it from the declaration's type token, and have the three Index
paths (`ir.mlr:3804`, `codegen.mlr` kind 37, `codegen_aarch64.mlr` kind 37) read
it the way they already read `static_fkind_of`.

## 9. Files changed

```
src/codegen.mlr                    +81 -2    5 emitter sites (legacy x86_64)
src/codegen_aarch64.mlr            +57 -2    the same 5 sites (legacy aarch64)
tests/diff/corpus/static_init.mlr  +140 -25  the rows the header promised
tests/float_static_bits.mlr        +156      new absolute-value gate, 35 rows
tests/run_tests.sh                 +42       drives it under both backends
build/mlrc                                   refreshed bootstrap, at fixed point
```
