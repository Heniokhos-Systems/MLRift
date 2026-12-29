# Float type-flow defects in MLRift: register, root causes, evidence

**Eighteen defects — fifteen fixed, three queued.** Read the register at the
end of this file before touching float handling in any backend; it exists so a
future session does not re-derive any of this.

The work started as two legacy-backend defects (float statics not reading their
own slot; unary minus on f64 silently dropped) and grew, because chasing them
kept surfacing the same shape: **a float's type failing to propagate through an
aggregate, a unary operator, a comparison, or a print.** Four of the eighteen
were wrong in the DEFAULT backend, not only under `--legacy` — and because both
backends were usually *equally* wrong, the differential harness could not see
them. They were found by writing bit-exact value gates, not by comparing
backends.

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
(`static_set_fkind_last`, `static_fkind_of`, codegen.mlr:1801-1828). Before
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
`src/ir.mlr:2128-2136` lowers float negate as `IR_FSUB(float_zero, src)`, with
an explicit comment that `IR_NEG` would corrupt IEEE bits. A sign-bit flip
disagrees with that on `-0.0` (`0.0 - 0.0` is `+0.0`; a flip gives `-0.0`) and
on NaN payloads. Backend *agreement* is the property under test, so the legacy
backends copy the IR lowering exactly. The `-0.0` case is pinned as a row in
both new gates so the choice is visible rather than accidental; §7 records it as
a deliberate non-fix.

## 3. The four-backend sweep

One sentence each, as required.

* **x86_64 IR (`src/ir.mlr` → `src/ir.mlr` x86 lowering)** — has **neither**
  defect: it reads `static_fkind_of` at `ir.mlr:4474` (scalar statics) and
  `arr_elem_fkind_lookup` at `ir.mlr:3954` (arrays), and lowers float negate as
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

This is the EXPECTED result, and it is **not evidence that the fixes work**. The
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

*(Correction from review: an earlier draft called these hashes "load-bearing".
They are not. Because the frozen source has no float static, no float array and
no unary minus on a float, four unchanged hashes prove only that **nothing else
moved** — they are a blast-radius check, not a correctness check. What proves
the fixes work is §6: the pre-fix emitters failing the new rows, and the
perturbation sweep.)*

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

The legacy `print`/`println` handler (`src/codegen.mlr:7440`) has exactly two
paths, string and integer; the integer path formats whatever is in `rax`. The IR
backend routes floats through `IR_FMT_F64` (`src/ir.mlr:2937`), a lowered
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

`src/codegen.mlr:5083` produces an **f64** in `xmm0` for a literal without the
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
paths (`ir.mlr:3954`, `codegen.mlr` kind 37, `codegen_aarch64.mlr` kind 37) read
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

---

# Review round 2 — four further defects

Everything below was found by the reviewer and fixed here. Three of the four are
in the **default** backend as well as the legacy ones, which makes them a harder
class than the two this branch started with: both backends agree on the wrong
answer, so no differential harness can see them.

| commit | what |
| --- | --- |
| `15fe2ac` | fix(legacy/arm64): struct literals stored `x0` for float fields |
| `1ed54b2` | fix: local float arrays carried no element type, in all four backends |
| `d9b70a3` | fix(legacy): refuse `print`/`println` of a float instead of printing junk |
| `f24eed7` | test: rows for the struct-literal, local-array and float-print findings |
| `04d2881` | chore: refresh committed bootstrap |

Gates: `make test` **772/772** · `make bootstrap` PASS (fixed point, 1870789
bytes) · byte identity **4/4 unchanged** · `tests/diff/run.sh` 12/0/1 backend,
15/0 crossarch.

## R1. arm64 legacy struct literals stored `x0` for every field

`src/codegen_aarch64.mlr`, the StructLit arm of `gen_expr_a64`. It stored `x0`
for every field regardless of class. A float field's value is in `d0`/`s0` and
`x0` holds junk, so the field took whatever `x0` last held:

```
                            x86 IR / x86 legacy / arm64 IR      arm64 legacy
P { x: b, y: 3 }  -> p.x    4612811918334230528                 1
Q { y: 4, x: 1.25 } -> q.x  4608308318706860032                 100
P { x: 2.5, .. }  -> p.x    4612811918334230528                 10
R { v: 1.5f, .. } -> r.v    1069547520                          10
p.x = 7.5         -> p.x    4620130267728707584                 4620130267738707584 (correct)
```

The x86 twin at `codegen.mlr` (StructLit) has crossed from `xmm0` since it was
written; this backend never had the equivalent. A later *direct* `p.x = 7.5` was
always right, which is what kept it out of sight.

**This corrects §1 of the first report.** It said arm64 legacy "does not
reproduce the stale-flag shape". That was true but for the wrong reason: this
path does not consult `expr_is_float_a64` **at all**, so there was nothing stale
to consume — the value was wrong for a simpler and worse reason. Fixed with one
call to the existing `emit_a64_float_bits_to_x0`, which emits `fmov x0, d0` for
f64 and `fmov w0, s0` for f32, the latter feeding the 4-byte `str32` case
correctly.

**Why the row-17 probe missed it:** row 17 reads `sp.y`, the *integer* field. The
new rows 36-39 read the float field, in both positions and both widths.

## R2. Local float arrays carried no element type — in all four backends

`static_fkinds` has recorded a float kind for **static** arrays since the parser
was taught to fill it in. A local `f64[N]` recorded its element **size**
(`arr_elem_table`) and nothing about its class, in every backend. So `la[i]`
produced an integer-typed value and everything downstream lowered as integer
arithmetic:

```
f64[4] la; la[0] = 1.25; la[1] = 2.75          IR (default)            want
la[0]                    4608308318706860032                           4608308318706860032
la[0] * 2.0              0                                             4612811918334230528
-la[0]                   13838435755002691584  (two's complement)      13831680355561635840
la[0] + la[1]            9221683186994511872   (a NaN)                 4616189618054758400
println(la[0])           raw bits                                      1.250000
```

`0x3FF4000000000000 + 0x4006000000000000 = 0x7FFA…`, which is why the sum is a
NaN — the two IEEE bit patterns are being added as integers. **Both IR backends
agreed with both legacy backends on every one of those**, so no differential
harness could ever have seen it. The legacy backends were worse still: even
`bits64(la[0])` returned the `xmm0`/`d0` leftover, so the first report's "going
through a named local is correct" held for the IR backends only.

**Fix — propagation, not structure.** The element kind now travels with the
element size. `arr_elem_register` takes a third argument and parks it in the
4-byte column at `+12` that the 16-byte entry has always had and nothing has
ever used. `arr_elem_fkind_lookup` is the exact mirror of `arr_elem_lookup` —
local declarations first, falling through to `static_fkind_of` — so the two
cannot disagree about which table wins for a name that is in both. The three
Index READ paths (`ir.mlr`, `codegen.mlr`, `codegen_aarch64.mlr`) read it where
they previously read `static_fkind_of` directly. Struct-array registrations pass
0. Per-function reset was already handled (`arr_elem_count = 0`).

**The STORE half had its own silent zero, also in the default backend.**
`IR_STORE` writes the vreg payload at the given width with no coercion, so an
f64 value going into an f32 element stored the low 32 bits of the f64 — zero for
any ordinary value. `f32[N] a; a[0] = 1.5` therefore read back **0 under the IR
backends too**, and the same held for a `static f32[N]`. The IR path now runs the
value through the existing `ir_coerce_float_store`; the two legacy paths gain a
matching `emit_float_store_convert` / `emit_a64_float_store_convert`
(`cvtsd2ss`/`cvtss2sd`, `fcvt s0,d0`/`fcvt d0,s0`), so all four narrow and widen
alike. ~40 lines across three files, as scoped.

## R3. The unsuffixed-f32 gap is NOT legacy-only — §8b corrected

The first report's §8b called this a legacy-only gap. That was wrong. Measured
position by position, with an unsuffixed `1.5`:

| position | IR (default) | legacy | status |
| --- | --- | --- | --- |
| scalar static `static f32 x = 1.5` | 1069547520 | 1069547520 | fine (the parser packs the initialiser) |
| local array `f32[N] ls; ls[0] = 1.5` | **0** | **0** | **FIXED by R2** |
| static array `static f32[N] gs; gs[0] = 1.5` | **0** | **0** | **FIXED by R2** |
| scalar local `f32 a = 1.5` | 1069547520 | **0** | open, legacy only |
| direct field `s.v = 1.5` | 1069547520 | **0** | open, legacy only |
| struct literal `S32 { v: 1.5 }` | **0** | **0** | **open, ALL FOUR** |
| pointer store `unsafe { *(p as f32) = 1.5 }` | 1069547520 | **0** | **FIXED (#809)**: the legacy backends now convert to the cast's float kind, as IR does |
| f16 pointer store `unsafe { *(p as f16) = 1.5 }` (want 15872 = 0x3E00) | **0** | **0** | **FIXED (#810)**: all four backends convert to f16 bits, as `f32_to_f16` does |
| f16 compound store `*(p as f16) += 1.0` on 1.5 (want 16640 = 0x4100) | **15872** | **15360** | **FIXED (#105 IR, #106 legacy)**: the read half becomes the f16's f32 value; the f32 half of #106 (`*(p as f32) += 1.0` under legacy) was fixed by #809 |
| f16 conversions themselves (`f32_to_f16(0.0f)`, a store of 0.0 / 1e-5 / 100000.0 through `as f16`) | **16384 / 31038 / 32282** | arm64 right (fcvt), x86_64 as IR | **FIXED (#813)**: IEEE round to nearest even on every backend (x86_64 software sequence, arm64 fcvt), checked against gcc's `_Float16` over all 2^32 f32 inputs |
| f16 destinations other than a pointer store: local init/assign, field, static init/assign, array element, struct literal, f16 parameter, `->` destination (`f16 h = 1.5`, want 15872) | **f64 bits** (0x3FF8000000000000) at all nine | **a wrong integer** (locals, arm64 fields) or **f64 bits** (the rest) | **FIXED (#814)**: every f16 destination converts through the #813 conversion on all four backends; `f16_destinations_convert` checks 13 positions at 1.5, 0.0, a subnormal and overflow, and a local f16 array element (which stored 0 on every backend) |
| f16 operand in `+ - * /` / `OP=` (`h = 1.5; h += 1.0`, want 16640) on a local, field, static, array element, parameter | **f64 bits** of the sum of the bit pattern (or 0 for `*=`) | **a wrong f16** (15360) | **FIXED (#814/#106)**: the operand reads as its value (`f16_to_f32`), as the pointer compound read half does; `f16_arith_is_value` |
| f16 operand in a comparison (`g = 2.5`: `g > 1.0`, `g == 2.5`; `-1.5 < 1.5`) | right on main (the f16 held f64 bits), **bit patterns** from a2ecce0: `g > 1.0` false, negatives reversed | **bit patterns**: `g < 3.0` false, negatives reversed | **FIXED (#814)**: an f16 operand compares on its value with IEEE rules; `f16_compare_is_value` |
| struct literal float field after a narrower field (`{uint32 a, f16 h, uint16 z}`, `B { 7, 1.5, 9 }`) | right | **arm64 only: a = the float, h = 0** (x86 right) | **FIXED (#820)**: arm64's scaled load/store helpers truncated an offset that was not a multiple of the access size; they now take the register-offset form |

So §8b understated it twice over: two of the six positions were wrong in the
**default** backend, and one still is.

The corpus header is corrected too. It claimed "every f32 literal here is
written with the `f` suffix", which `static f32 fs = 1.5` already contradicted.
It now names the positions that narrow — exercised **unsuffixed on purpose**,
since that is the interesting case — and the two that do not.

### What remains open on the struct-field half

**`S32 { v: 1.5 }` stores 0 in all four backends.** The struct *literal* path is
the only field-write position with no coercion. A direct `s.v = 1.5` already
coerces under IR: `ir.mlr` calls `ir_coerce_float_store(val_v, ftk)` at three
field-write sites (nested field, struct-array field, plain field), with `ftk`
from `struct_field_type_kind_by_tok`. The StructLit loop, in all three files,
lowers the field expression and stores it at `struct_field_size` bytes without
consulting the field's type kind at all.

**The fix is known and small** — the field type kind is already in the struct
table at `fentry + 12`, with both accessors present (`struct_field_type_kind` for
positional fields, `struct_field_type_kind_by_tok` for named ones), so it is one
`ir_coerce_float_store` call in `ir.mlr` and one
`emit_float_store_convert` / `emit_a64_float_store_convert` call in each legacy
backend, at the point each already computes `foff`/`fsize`. It is left undone
only because it was outside the scope this round set (item 3 was explicitly
scoped as wording), **not** because it is hard or unclear, and it is recorded
here rather than parked silently.

The legacy scalar-local and direct-field half (`f32 a = 1.5`, `s.v = 1.5` under
`--legacy`) is the residue of the original §8b: the legacy backends still never
narrow on a scalar declaration or a field assignment. That one is the genuine
type-flow feature §8b described, and it stays as described.

## R4. `println` of a float under `--legacy` — refusal taken

Confirmed as reported: `println(1.5)` printed `10`, `println(-10.5)` printed
`10`, `println(0.0 - 0.5)` printed `10` — three different values, one wrong
number, silently. The variadic print path has a string arm and an integer arm,
and the integer arm formats whatever is in `rax`/`x0`.

The first report recommended a compile-time refusal and did not take it. Taken
now, in its own commit, ~10 lines at each backend's value arm gated on
`expr_is_float != 0`:

```
error: print/println of a float is not supported by the --legacy backend
note: the default (IR) backend prints floats; --legacy has no float formatter
```

Writing the formatter still means hand-emitting a second `IR_FMT_F64` in two
instruction sets, bit-compatible down to rounding and the `1e18` case; that
remains a feature and remains undone. The refusal is the honest interim: it
cannot be mistaken for a number, `--legacy` is an explicit opt-out, and the
default backend prints floats correctly.

**It cannot be a corpus row.** `tests/diff/run.sh` SKIPs a program the legacy
backend refuses, so the corpus would go *quiet* rather than fail. It is checked
in `tests/run_tests.sh` as `legacy_refuses_float_print`, from both directions —
refused under `--legacy`, and still printing the right decimal under the default
backend — plus a guard that integer and string printing are byte-for-byte
unchanged, or a too-wide refusal would pass unnoticed.

## R5. Evidence for round 2

**Against the branch-base emitters.** `src/codegen.mlr`, `src/codegen_aarch64.mlr`
and `src/ir.mlr` all restored to `9a005a2` in a git-free scratch copy (`cp -a`,
then `rm -rf .git`, then `git -C <copy> status` confirmed
`fatal: not a git repository`), recompiled, then run against the **new** gates:

```
float_static_bits_ir       FAIL rc=7   rows 42 43 44 45 46 48 49   (x86 and arm64, identical)
float_static_bits_legacy   FAIL rc=35  x86    /  rc=37 arm64
diff_corpus_backend        FAIL        33 of 58 rows differ x86, 35 of 58 arm64
legacy_refuses_float_print FAIL        all four shapes accepted
Results: 768/772
```

The `float_static_bits_ir` line is the important one: this is the first time the
IR arm has failed anything in this file, and it fails exactly the seven
local-array and f32-narrowing rows. The arm64-legacy row failing two more than
x86 (rows 36-38) is R1, which is arm64-legacy-only.

**Perturbation, every member.** All 49 expected values in
`tests/float_static_bits.mlr` perturbed one at a time across all four backend
configs — **196 perturbations, zero inert**, each producing a non-zero exit code
*and* the FAIL marker. All five expected-output references inside the
`legacy_refuses_float_print` row perturbed one at a time — all five turn it red
(the first attempt at one of them was a `sed` quoting mistake that silently
matched nothing and reported PASS; redone in Python, which is why every
perturbation is now applied programmatically and its effect asserted rather than
eyeballed).

**Byte identity, four configs, unchanged — and stated plainly: that is EXPECTED
and is not evidence any of this works.** The frozen source declares no float
array of any kind, no float static, and no unary minus on a float, so unchanged
hashes are a blast-radius check only. R2 touched `ir.mlr`, the default backend's
lowering, which is the one change this round with real reach; the hashes did not
move, which is the result that would have stopped the work had it gone the other
way.

## R6. Queue — recorded, deliberately not fixed

Left alone at the reviewer's explicit instruction, listed so they are not lost:

* **`println(-iv)` diverges** — IR prints `18446744073709551609`, legacy `-7`.
  `ir.mlr` never calls `ir_vreg_signed_set` on the `IR_NEG` dest, while
  `codegen.mlr` forces signed for a UnaryOp negate. The gates use `0 - iv`, which
  sidesteps it; a `println(-iv)` row would fail today.
* **The checker types `!x`/`~x` as the operand's kind** (`analysis.mlr`), so
  `if !z` on an f64 is rejected even though all four backends now treat the
  result as an integer.
* **Runtime `fd = 3` / `fa[0] = 3` / `f64 l = 3`** store the raw bits `3`, a
  denormal, in all four backends. Not a divergence, but the parser refuses
  `static f64 x = 5` while the same thing at runtime is silently accepted.

Plus, from R3 above: the **struct-literal f32 field** (all four backends) and the
**legacy scalar-local / direct-field f32 narrowing** (legacy only).

## R7. Files changed this round

```
src/codegen.mlr             type_tok_fkind, arr_elem_fkind_lookup,
                            emit_float_store_convert, Index read/write,
                            array decl, print refusal
src/codegen_aarch64.mlr     the same, plus the StructLit float crossing (R1)
src/ir.mlr                  array decl kind, Index read kind, Index store coercion
tests/float_static_bits.mlr 35 -> 49 rows
tests/diff/corpus/static_init.mlr  45 -> 58 rows, header corrected
tests/run_tests.sh          legacy_refuses_float_print, row-count label
build/mlrc                  refreshed bootstrap, at fixed point
```

---

# Review round 3 — the last two, and the closing register

| commit | what |
| --- | --- |
| `bece0c2` | fix: struct literals never coerced a float field to its declared type |
| `b41c99e` | fix(legacy): unify float kinds on every store, binary op and comparison |
| `648d464` | test: rows for the struct-literal coercion and the legacy float-kind unification |
| `d8c2f76` | chore: refresh committed bootstrap |

Gates: `make test` **772/772** · `make bootstrap` PASS (fixed point, 1873621
bytes) · byte identity **4/4 unchanged** · `tests/diff/run.sh` 12/0/1 backend,
15/0 crossarch.

## S1. Struct literals — all four backends

`S32 { v: 1.5 }` with an f32 `v` stored **0 in all four backends**. The struct
literal was the one field-write position with no coercion: `ir.mlr` already
called `ir_coerce_float_store` at three field-write sites, so `s.v = 1.5` was
right under IR while `S32 { v: 1.5 }` two lines away was zero. The literal loop
computed `foff`/`fsize` and stored, and never looked at the field's type.

Everything needed was present — the struct table has carried the field type kind
at `fentry + 12` since it was written, with `struct_field_type_kind` (positional)
and `struct_field_type_kind_by_tok` (named). One coercion call per backend at the
point each already computes `foff`/`fsize`. `fkind_from_type_kind` is the bridge
between the compiler's two conventions (the struct table stores type *kinds*
95/96; `static_fkinds`, `arr_elem_table` and `expr_is_float` use *fkinds* 2/1).

## S2. The legacy f32 residue — FIXED, not refused

**Chosen landing: fix.** The earlier report called this "the genuine type-flow
feature" and recommended a refusal if it stayed large. That assessment rested on
a wrong measurement: I assumed call arguments and returns would need new
plumbing. For **scalar** float locals they do not — the type checker rejects a
float-kind mismatch there:

```
error: argument float kind does not match parameter type      (analysis.mlr:2605-2609)
error: return value float kind does not match declared type   (analysis.mlr:2992-2996)
```

> **CORRECTION (round 4).** The sentence this section originally carried —
> "the type checker already refuses a float-kind mismatch there in every
> backend" — is **FALSE as a general claim**, and it was load-bearing for the
> scoping argument. It holds only for scalar operands. `analysis.mlr:2517` types
> **every Index expression as uint64** (`if wkind == 37 { return 83 }`), so
> `tc_is_float_kind(actual)` is false for `a[0]` and neither check above ever
> fires. `call_ptr` is unchecked by design. See defect **#16** in the register:
> it is a **DEFAULT-backend silent wrong value** that this section's reasoning
> caused me to overlook. So "everything left was stores plus two operand sites"
> was wrong — one more position was left, in all four backends.

With the scalar positions guarded, what this round then fixed was (a) a store
into a slot whose declared kind is known at the site, and (b) the two
operand-pair sites — the conversion helpers already existed from round 2.

**Why fix rather than refuse, correctly stated.** The original wording said a
refusal would be "the wrong shape" because it makes `--legacy` reject programs
the default backend compiles. That argument is wrong, or rather it proves too
much: it applies *equally* to the `println(float)` refusal I kept, which creates
exactly the same class of divergence. The real distinction is **implementation
cost**. Narrowing and unification are a handful of calls to conversion helpers
that already existed. A float formatter is a second hand-emitted `IR_FMT_F64` —
today an IR op only (`ir.mlr:243/2937/2943/4106`), refused outright by the
legacy backends (`codegen.mlr:7560`, `codegen_aarch64.mlr:2991`) — reimplemented
in x86-64 and again in AArch64 machine code and kept bit-compatible down to
rounding and the `1e18` case. Cost, not shape, is what separates the two
decisions.

**Stores.** Every legacy store position now converts to the destination's
declared kind: local declaration, local assignment, static assignment, plain
field write, nested field write, struct-array field write. That last one had **no
float crossing at all**, so `pts[i].x = 1.5` parked whatever `rax`/`x0` held. Two
positions park the value's bits before the destination is known, so they get
`emit_rax_float_convert` / `emit_a64_x0_float_convert`, converting in place at
the reload; callers hold the address in `rcx`/`x10` by then and the helpers touch
only `rax`/`xmm0`.

**Operand pairs — found by the fix, not by inspection.** Fixing the store half
turned two *pre-existing* rows red:

```
FAIL: callptr_f32_mixed_args_legacy (expected 42, got 1)
FAIL: a64_callptr_f32_mixed_args_legacy (expected 42, got 1)
```

That test writes `f32 a = 1.5` and the callee checks `if a != 1.5`. It had been
passing **because two defects cancelled**: the store wrote 0, and the compare
read the same unsuffixed f64 literal at the wrong width, so `0 == 0`. Fixing one
half exposed the other. The same gap ran through binary arithmetic — both binop
and compare picked `addsd`/`ucomisd` (or the `ss` forms) from the LHS alone and
loaded the RHS at the LHS's width, so `f32 a; a + 2.5` gave 1.5 instead of 4.0.
`emit_unify_float_pair` / `emit_a64_unify_float_pair` promote the f32 side to
f64, matching `ir.mlr`'s `IR_F32TOF64`-before-a-mixed-compare exactly: six sites
on x86 (three binop copies, three compare copies), two on arm64, plus moving the
arm64 RHS into `d1`/`s1` with the RHS's own kind rather than the LHS's.

Those two rows now pass **for the right reason**, and fail if either half
regresses.

## S3. A row gap found by auditing rows against fixes

Reviewing the row list against the fix list showed rows 36-39 use `f`-suffixed
struct-literal fields — so they pass even against the pre-fix emitters, and the
**all-four-backends** half of S1 had no row at all. Rows 62-64 (unsuffixed,
named and positional) close it: the IR arm now fails **9** rows against the base
emitters instead of 7, and those two are the difference. Worth stating plainly:
the gate was green, the fix was real, and the row that proved it did not exist
until it was looked for.

## S4. Evidence for round 3

**Perturbation, with the effect asserted.** Per the `sed` finding, the sweep is
now fully programmatic and checks three things per perturbation rather than one:
a non-zero exit code, the `FLOAT_STATIC_BITS FAIL` marker, **and** the specific
perturbed row id appearing in the output. It also asserts up front that the
*unperturbed* file passes in all four configs, so a later FAIL is attributable to
the perturbation rather than to a broken baseline. **64 rows × 4 configs = 256
perturbations, zero inert.**

**Against the branch-base emitters** (`codegen.mlr`, `codegen_aarch64.mlr`,
`ir.mlr` all restored to `9a005a2` in a git-free copy — `cp -a`, `rm -rf .git`,
`git -C <copy> status` confirming `fatal: not a git repository`):

```
float_static_bits_ir       FAIL  9 rows  (42-46, 48, 49, 62, 63) — same on both arches
float_static_bits_legacy   FAIL 49 rows x86 / 51 arm64
diff_corpus_backend        FAIL  45 of 73 rows differ x86 / 49 arm64
legacy_refuses_float_print FAIL  all four shapes accepted
Results: 768/772
```

**A process note worth keeping.** A self-hosted compiler needs iterating to the
**fixed point** before a probe means anything, and `make build >/dev/null 2>&1`
hides a failed stage — `mv build/mlrc.new build/mlrc` silently leaves the old
binary. Twice this round I read a mid-stage binary and briefly believed a fix had
regressed. Every probe in this section was taken after `md5sum build/mlrc`
stopped changing across repeated builds, with build output visible.

**Byte identity, four configs, unchanged — EXPECTED, and not evidence.** The
frozen compiler source never mixes f32 and f64 in one expression, never narrows
on a store, and has no struct literal with a float field. Unchanged hashes are a
blast-radius check only. `b41c99e` is the widest change on this branch — it adds
a call on *every* legacy declaration, assignment, binop and comparison — so this
was the round where a moved hash was most likely; it did not move.

---

# CLOSING REGISTER — every float type-flow defect this branch found

Read this instead of re-deriving the branch. **Eighteen** defects: fifteen
fixed here, three found and queued. Every one is a *silent wrong value*; the
ones marked **DEFAULT** were wrong in the shipped IR backend too, so no
differential harness could have found them.

### Fixed — the two originally assigned

| # | defect | backends | commit |
| --- | --- | --- | --- |
| 1 | Float statics loaded with the integer instruction; consumers read `xmm0`/`d0`, so reads returned register leftovers | legacy x86 + arm64 | `64ddbf5` |
| 2 | Unary minus on a float silently dropped (`neg` on a register nothing reads) | legacy x86 + arm64 | `8a82b21` |

### Fixed — found while mapping those two

| # | defect | backends | commit |
| --- | --- | --- | --- |
| 3 | `!` and `~` on a float ran on junk; `!2.5` was 1 and `!0.0` was 0, exactly inverted | legacy x86 + arm64 | `8a82b21` |
| 4 | Static float **arrays** — same missing crossing on read and write | legacy x86 + arm64 | `64ddbf5` |
| 5 | `expr_is_float` never cleared on the integer-static path; `S { a: <float>, b: <int static> }` read `b` as the bits of `a` | legacy x86 | `64ddbf5` |
| 6 | `print`/`println` of a float printed a register leftover (`println(1.5)` → `10`) | legacy x86 + arm64 | `d9b70a3` (refusal) |

### Fixed — found by review, round 2

| # | defect | backends | commit |
| --- | --- | --- | --- |
| 7 | arm64 struct literals stored `x0` for **every** field, so a float field took whatever `x0` held | legacy arm64 | `15fe2ac` |
| 8 | Local float arrays carried no element type: `la[0]+la[1]` added two IEEE bit patterns → NaN; `la[0]*2.0` → 0; `-la[0]` → two's complement | **DEFAULT** + legacy, all four | `1ed54b2` |
| 9 | Array element stores never narrowed: `f32[N] a; a[0] = 1.5` stored 0, local and static | **DEFAULT** + legacy, all four | `1ed54b2` |

### Fixed — found by review, round 3

| # | defect | backends | commit |
| --- | --- | --- | --- |
| 10 | Struct **literal** fields never coerced: `S32 { v: 1.5 }` stored 0 | **DEFAULT** + legacy, all four — *but see the arm64 caveat below* | `bece0c2` |
| 11 | No narrowing on a legacy scalar declaration or assignment (`f32 a = 1.5` → 0) | legacy x86 + arm64 | `b41c99e` |
| 12 | No narrowing on a legacy field write — plain, nested, and struct-array (the last had no float crossing at all) | legacy x86 + arm64 | `b41c99e` |
| 13 | No narrowing on a legacy static assignment | legacy x86 + arm64 | `b41c99e` |
| 14 | Mixed-kind float **arithmetic** taken at the LHS's width (`f32 a; a + 2.5` → 1.5) | legacy x86 + arm64 | `b41c99e` |
| 15 | Mixed-kind float **comparison** taken at the LHS's width (`f32 a = 1.5f; a == 1.5` FALSE) | legacy x86 + arm64 | `b41c99e` |

### Found and QUEUED — not fixed on this branch (3)

| # | defect | backends | where |
| --- | --- | --- | --- |
| 16 | An Index expression is typed uint64, so a float argument or return read from an array element is neither checked nor coerced: `take(a[0])` passes the f32 bits as an f64 denormal | **DEFAULT** + legacy, all four | `analysis.mlr:2517`, checks at `:2605-2609` / `:2992-2996`; or coerce at `IR_ARG` in `ir.mlr` |
| 17 | An integer initialiser or assignment for a float local stores a stale float register under legacy: `f64 l = 3` → IR `3`, legacy `0` | legacy x86 + arm64 | `codegen.mlr:11095-11111` (assignment: `:11384-11392`), `codegen_aarch64.mlr:5482-5496` |
| 18 | Float-vs-integer comparison copies the LHS into `xmm1`, so `f64 x = 1.5; x == 1` is TRUE under legacy | legacy x86 + arm64 | `codegen.mlr:6661/6711/6764`, arm64 `2316-2328` |

All three are pre-existing (each reproduces on `9a005a2`) and all three are
detailed with reproducers and fix shapes under **Still open** below. #16 is the
one that matters most: it is a default-backend wrong value, and the reasoning in
§S2 that made me overlook it is corrected there.

Separately, and not float-specific: **arm64 legacy packs struct literals**
(misaligned fields are stored at a truncated scaled offset), which is why the
struct-literal rows pass on that backend only because their float fields are
aligned. Detailed below. Also queued.

### Refused rather than implemented (1)

**`print`/`println` of a float under `--legacy`** is a compile-time error:

```
error: print/println of a float is not supported by the --legacy backend
note: the default (IR) backend prints floats; --legacy has no float formatter
```

Implementing it means hand-emitting a second `IR_FMT_F64` in x86-64 and again in
AArch64, bit-compatible down to rounding and the `1e18` overflow case. That is a
feature. The refusal cannot be mistaken for a number, `--legacy` is an explicit
opt-out, and nothing shipped is built with it. Checked from both directions by
`legacy_refuses_float_print`, which also guards that integer and string printing
are byte-for-byte unchanged.

### An arm64-legacy caveat on #10, #7 and every struct-literal row

**arm64 legacy packs struct literals**, and it is not float-specific.
`codegen_aarch64.mlr:1295-1301` hands a **byte** offset to
`emit_a64_str` / `emit_a64_str32` / `emit_a64_strh`, which encode
`offset/8`, `offset/4`, `offset/2` into a scaled imm12 (`:217-223`, `:280`,
`:266`) — integer division that **silently truncates** a misaligned offset:

```
struct T2 { u8 a; u64 y }   T2 { 1, 2 }
    x86 ir / x86 legacy / arm64 ir : a=1  y=2
    arm64 legacy                   : a=2  y=0

struct T { u8 a; f32 v; u64 y }   T { 1, 1.5, 2 }
    arm64 legacy : a=0  bits32(v)=4177920  y=0
                        (= 1069547520 >> 8, the f32 shifted one byte)
```

Field *assignment* is unaffected — those stores are register-addressed
(`w.a = 1; w.y = 2` is correct in all four). And a struct whose float field is
naturally aligned is correct: `struct Al { f32 v; u64 y }; Al { 1.5, 2 }` reads
back right on arm64 legacy.

**That last sentence is the caveat.** Register rows 36-39 and 62-64, and the
corpus rows for #10, put their float field at an aligned offset — so they pass
on arm64 legacy *because of the alignment*, not because that backend stores
struct literals correctly. #10 is genuinely fixed in all four backends for the
coercion it is about; a struct literal with a **misaligned** field is still
wrong on arm64 legacy for an unrelated reason. Pre-existing, not float-specific,
not a regression from this branch. Code is QUEUED, not fixed here.

### Still open — recorded, with locations

None of these is a regression from this branch; all were found by it. Numbers
16-18 are *defects* and belong to the register above as much as to this list;
they are here because their code is queued rather than landed.

1. **`println(-iv)` diverges.** IR prints `18446744073709551609`, legacy `-7`.
   `ir.mlr` never calls `ir_vreg_signed_set` on the `IR_NEG` dest; `codegen.mlr`
   forces signed for a UnaryOp negate. The gates use `0 - iv`, which sidesteps
   it; a `println(-iv)` row would fail today. *Location: `ir.mlr` UnaryOp
   lowering, the `IR_NEG` arm.*
2. **The checker types `!x`/`~x` as the operand's kind** (`analysis.mlr`), so
   `if !z` on an f64 is rejected even though all four backends now agree the
   result is an integer. A refusal, not a wrong value.
3. **The checker types a mixed float binop as the LHS's kind**, so
   `bits64(f32expr + f64expr)` is refused even though all four backends now
   produce an f64. The gates bind through an `f64` local, which is what real
   code writes. A refusal, not a wrong value — but the checker and the backends
   now disagree about the type of a mixed binop, and the checker is the narrower
   of the two. *Location: `analysis.mlr` binop type rule.*
4. **#16 — an Index expression is typed uint64, so float args and returns from
   an array element are never checked OR coerced. DEFAULT-backend silent wrong
   value.** `analysis.mlr:2517` returns kind 83 for every Index node, so the
   float-kind checks at `:2605-2609` (argument) and `:2992-2996` (return) cannot
   fire, and nothing coerces afterwards:

   ```
   fn take(f64 v) …    f32[2] a    a[0] = 1.5f    take(a[0])
       all four backends : callee sees 1069547520   want 4609434218613702656
   fn getf() -> f64 { f32[2] a; …; return a[0] }   same, all four
   call_ptr(fp, a) with an f32 into an f64 parameter — unchecked by design
   ```

   `1069547520` is the f32 bit pattern read as an f64: a denormal ≈ 5.3e-315.
   Both backends agree on it, so no differential harness can see it. Pre-existing
   and not a regression. *Fix shape: either give `analysis.mlr` a type rule for
   AST kind 37 — the exported `arr_elem_fkind_lookup` and `static_fkind_of` are
   exactly the lookups it needs — or coerce at the argument site in `ir.mlr`,
   where `IR_ARG` emits the vreg raw.* **Code QUEUED.**

5. **#17 — an integer initialiser for a float local or a float assignment is a
   DIVERGENCE, not merely a language wart.** This entry previously said the raw
   bits are stored "consistently across backends". **That was wrong**:

   ```
   f64 l = 3   bits64(l)   IR: 3    legacy: 0   (both arches, and on base)
   f64 m; m = 3            IR: 3    legacy: 0
   fa[0] = 3  /  fs = 3    IR: 3    legacy: 3   (these two do agree)
   ```

   `codegen.mlr:11095-11111` (an assignment: `:11384-11392`) and the arm64 twin
   at `codegen_aarch64.mlr:5482-5496` store `xmm0`/`d0` for a float-declared
   slot, while an integer initialiser only ever wrote `rax`/`x0` — so the slot
   gets a stale float register. **This is the same class as defect #1**, a value
   read from the register the other class lives in. Both behaviours are
   questionable (IR stores the integer's bits, a denormal, rather than
   converting; the parser refuses `static f64 x = 5` while accepting the same
   thing at runtime) — but the divergence is the defect, and it is real.
   Pre-existing. **Code QUEUED.**

6. **#18 — legacy float-vs-integer comparison compares the LHS to itself.**

   ```
   f64 x = 1.5     if x == 1   IR: false   legacy: TRUE    (both arches, and on base)
                   if x == 2   IR: false   legacy: TRUE
                   if x > 1    IR: true    legacy: false
   ```

   When the LHS is a float and the RHS lands in `rax`/`x0` as an integer, the
   compare arms still do `movsd xmm1, xmm0` (`codegen.mlr:6661/6711/6764`; arm64
   twin `2316-2328`), so `xmm1` gets a copy of the LHS and every `==` is a
   comparison of the LHS with itself. `b41c99e` edited exactly these arms to
   unify f32 against f64 and **left `rhs_fk == 0` unhandled** — the fix is
   almost certainly one more branch in `emit_unify_float_pair`'s callers, either
   converting the integer in `rax` to a float or refusing the mixed compare the
   way the checker refuses a mixed call argument. Pre-existing (it reproduces on
   `9a005a2`), but adjacent enough to `b41c99e` that it is called out rather than
   buried. **Code QUEUED.**

Items 1-3 are checker/backend disagreements that produce *refusals*, not wrong
values. Items 4-6 (#16, #17, #18) are silent wrong values, #16 in the default
backend; all three are queued for a follow-up branch rather than taken here.

### What guards all of this now

* `tests/float_static_bits.mlr` — **64 absolute-value rows**, run under both
  backends. Every expected value derived from the IEEE-754 encoding, never from
  the compiler under test, because a differential row passes whenever the two
  backends agree *including on the same wrong answer* — the shape that hid
  defects 1, 8, 9 and 10.
* `tests/diff/corpus/static_init.mlr` — **73 differential rows**, legacy vs IR in
  `backend` mode and x86 vs arm64 in `crossarch` mode.
* `tests/run_tests.sh` — `legacy_refuses_float_print`, checked from both
  directions.
* `tests/perturb_float_static_bits.py` — the falsification sweep, now **in the
  tree and wired into `make test`** as `float_static_bits_perturb`. It perturbs
  every expected value in the bit-pattern gate across all four backends (256
  perturbations, about a second) and fails if any row does not go red. It
  previously lived only in a review session's scratch directory, which made its
  result a claim rather than a check. Demonstrated blind spot it covers: with one
  row made structurally unable to fail, both `float_static_bits_*` rows still
  report PASS and only this row catches it.
* The frozen four-config byte-identity baseline — a blast-radius check on the
  compiler's own code generation, and **not** evidence any of these fixes work.

---

# Review round 4 — correcting the register

Review returned **spec compliance PASS, code quality GOOD, DO NOT MERGE as-is**,
with the block being the closing register rather than the code. The register is
the artefact a future session reads *instead of* re-deriving this branch, so a
false premise in it is worse than a false premise in a commit message: it
propagates. Two code items, five register corrections.

| commit | what |
| --- | --- |
| `f4e4f85` | fix(legacy): `emit_rax_float_convert` left `rax_cache` claiming a stale value |
| `b47218c` | test: commit the falsification sweep, and run it on every `make test` |
| `a640171` | docs: the register corrections |
| `5cf682e` | chore: refresh committed bootstrap |

Gates: `make test` **773/773** (772 + the new `float_static_bits_perturb` row) ·
`make bootstrap` PASS (fixed point, 1873629 bytes) · byte identity **4/4
unchanged** · `tests/diff/run.sh` 12/0/1 backend, 15/0 crossarch.

## R4.1 — every claim re-verified before being written down

I did not take the review's four findings on trust; each was reproduced here, at
a forced fixed point, before a word of the register changed. All four hold
exactly as reported:

| claim | verified |
| --- | --- |
| Index expressions bypass the arg/return float-kind check | `take(a[0])` and `return a[0]` yield `1069547520` in **all four** backends (want `4609434218613702656`); `analysis.mlr:2517` is `if wkind == 37 { return 83 }` |
| `f64 l = 3` diverges | IR `3 3 3 3`, legacy `0 0 3 3` on **both** arches — the declaration and the assignment diverge, the array-element and static forms agree |
| arm64 legacy packs struct literals | `T2 { 1, 2 }` → `a=2 y=0`; `T { 1, 1.5, 2 }` → `bits32(v) = 4177920` = `1069547520 >> 8`; aligned `Al { 1.5, 2 }` correct; field *assignment* correct in all four |
| float-vs-integer compare | `f64 x = 1.5`: `x == 1` and `x == 2` both TRUE under legacy, FALSE under IR; `x > 1` FALSE under legacy, TRUE under IR — both arches |

## R4.2 — the five corrections

1. **§S2's premise was false and load-bearing.** "The type checker already
   refuses a float-kind mismatch there in every backend" holds only for *scalar*
   operands. It does not hold for array elements or `call_ptr`, and that gap is a
   **default-backend silent wrong value** the register did not list. It is now
   defect **#16**, marked DEFAULT, with both candidate fix shapes. The scoping
   sentence it supported ("everything left was stores plus two operand sites") is
   struck and replaced.
2. **Open item 4 said "consistent across backends". It is a divergence** —
   `f64 l = 3` gives IR `3`, legacy `0` — and it is the same stale-register class
   as defect #1. Now **#17**, with the two emitter locations.
3. **A caveat now sits on #10.** arm64 legacy truncates a misaligned struct
   field's scaled imm12 offset, so the struct-literal rows pass on that backend
   *because their float fields happen to be aligned*. #10 is genuinely fixed for
   the coercion it is about; the packing defect is separate, pre-existing, not
   float-specific, and queued.
4. **A defect was missing entirely:** float-vs-integer comparison compares the
   LHS to itself under legacy. Now **#18**. Worth being blunt about the
   provenance — `b41c99e` edited exactly those compare arms to unify f32 against
   f64 and left `rhs_fk == 0` unhandled. It reproduces on `9a005a2`, so it is not
   a regression, but "I was in this function and did not notice" is the honest
   description.
5. **The fix-versus-refuse argument was wrong.** "A refusal would be the wrong
   shape because it makes `--legacy` reject what the default backend compiles"
   proves too much: it applies identically to the `println(float)` refusal I
   kept. The real distinction is **implementation cost** — conversion helpers
   that already existed, versus a second hand-emitted `IR_FMT_F64` in two
   instruction sets kept bit-compatible down to rounding and the `1e18` case.
   Reworded to say that.

## R4.3 — the sweep is in the tree now

The perturbation sweep existed only in a session scratch directory. Its result
was true — the reviewer rewrote the tool independently and also got 256/0 — but
a falsification tool nobody else can run is a claim, not a check, and it is
self-defeating in a report whose whole purpose is "read this instead of
re-deriving it".

`tests/perturb_float_static_bits.py` is committed, and at ~1s it is a **suite
row** rather than a manual tool: `float_static_bits_perturb` runs on every
`make test`. Each perturbation asserts three things — non-zero exit, the FAIL
marker, **and the perturbed row's own id in the output** — the third being what
catches an edit that did not land, which is the exact failure mode of the `sed`
sweep that silently matched nothing and reported PASS.

Proven able to fail in three shapes, each in a git-free scratch copy:

* an **unparsable** check row → exit 2, rather than silently skipping it;
* a row made **structurally unable to fail** (an early `return` in `check()` for
  one id) → reported INERT in all four configs, exit 1 — **while both
  `float_static_bits_*` rows still report PASS.** That is the blind spot this
  row exists to cover, demonstrated rather than asserted;
* a **broken baseline** → exit 2 with "fix the gate before trusting this sweep",
  rather than reporting success against an already-red gate.

## R4.4 — the one code change, and the hashes

`emit_rax_float_convert` rewrote `rax` without `rax_invalidate()`, leaving
`rax_cache` claiming `rax == [rsp+slot]`. Harmless with today's callers — their
scratch slots are never reused and `temp_slot_0` is always stored before it is
loaded — but a cache that lies is a defect whether or not anything currently
reads the lie. One call (`f4e4f85`).

That touches `codegen.mlr`, so the four hashes were re-confirmed after it:

```
x86_64 ir        13c70804a997f908ca4016a7db327c6f   OK
x86_64 --legacy  bd3d15f665a13f8a3b28de1c96ded224   OK
arm64  ir        7507b0321fec3b5540641f64ccd3e30c   OK
arm64  --legacy  15aa10aefa681b5eeb3cd062f38e9fbf   OK
```

Unchanged — **expected, and still not evidence any fix works**: the frozen source
never reaches that helper. The byte-identity harness itself was re-proven able to
fail this round (one unused local added to the frozen source moves all four rows
and exits 1), because the scratch copy of it had not survived the session and a
re-created gate is an unproven gate.

**Process, confirmed from outside.** The reviewer needed `rm build/mlrc.mlr;
make build` three times to reach md5 `6c259055…` before it could trust a
measurement — independently reproducing the note from round 3. Every probe in
this section was taken after `md5sum build/mlrc` stopped changing, with build
output visible rather than sent to `/dev/null`, where a failed `mv` leaves the
previous binary in place and silently invalidates the next measurement.
