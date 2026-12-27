# MLRift problems found while building nd-nav's GPU homing kernel

Found while using MLRift from nd-nav (`../nd-nav/mlrift/`). Each entry: what happens, a reproducer, status.
Cross-checked against the main bug register (`project_known_unfixed_defects.md`); duplicates are marked.

## N1. Kernel argument table must end with a null entry, and forgetting it fails silently (OPEN)

Kernels from the general lowering read the block size from the implicit (hidden) arguments, so
their declared kernarg size is larger than the explicit arguments. `hipModuleLaunchKernel`
in `std/hip_kfd.mlr` copies `kernarg_size / 8` slots from the HIP pointer table and stops at the
first null slot. Without a null after the last real argument it reads pointers past the end of
the caller's table (whatever follows in memory), dereferences them as argument values, and
writes the implicit block-size fields at the wrong offset. The result is either a host crash or a
kernel that runs with garbage geometry and returns wrong output. Real HIP needs no terminator,
because the argument count comes from the kernel's metadata.

The requirement is documented (`docs/AMDGPU_NATIVE.md`, "must therefore end with a null entry"),
but a HIP user will not expect it, and nothing reports the mistake.

Reproducer: any general-lowered kernel that uses `tid_x()`, launched with a table of exactly n
argument pointers (no trailing 0).

Possible fix: have the native emitter record the explicit argument count (or the byte offset where
the implicit arguments start) in the code object's metadata, and have the launcher use that count
instead of scanning for null. Keep the null scan only as a fallback for older code objects.

## N2. `x as T` as a value cast: misleading diagnostics (DUPLICATE of register #134, new detail)

`uint32 g = (a + 63) as uint32` (or `a as uint32`, or `f64 x = a as f64`) is rejected, both on main
and on this branch. `as` only works inside a dereference, `*(p as T)`. Narrowing is done by
assigning to a typed local: `uint32 g = 0; g = a64`. The lack of a general cast is already #134.
New detail: the diagnostics point the wrong way.

    cast.mlr:4: warning: unused variable (prefix with _ to suppress) 'println'
    0 error(s), 1 warning(s)
    error: use of undeclared identifier 'as'      <- no file or line number; rc=1, no output

- The first pass reports 0 errors.
- The real error has no location.
- A bogus "unused variable 'println'" warning appears: after the misparse, the following
  `println(g)` statement is taken as a declaration.

Inside a call argument it does fail cleanly: `println(a as uint32)` gives
`error at line 3: expected ')', got identifier 'as'`.

Reproducer:

    fn main() {
        uint64 a = 100
        uint32 g = (a + 63) as uint32
        println(g)
        exit(0)
    }

## N3. `tests/amdgpu_general/check.py`: some failures cannot be reproduced without editing it (OPEN, tooling)

- Failures raised while the machine code is being simulated ("access to X, which the reference never
  touched", "did not terminate") print no arguments, seed, grid or block. Only the write and value
  comparisons do. To find the trial I had to wrap the wave loop in a local copy and re-raise with the
  args. Fix: catch `Bad` around the wave loop in `check_kernel` and append the same
  `(args …, seed …, grid …, block …)` suffix the comparisons already print.
- Every integer parameter is drawn from up to 47 with no way to bound it. A kernel whose loops multiply
  (nd-nav's homing episode: T × win × nh², with nh = 46, win = 18, 42 steps) blows the 60M-step budget,
  so `--seed` 1 of 4 fails with "did not terminate" although nothing is wrong. Fix: an option to cap
  scalar values (`--max-int N`), or per-parameter ranges.

## N4. `volatile { *(p as uint64) -> x }` reads back as an f64 (DUPLICATE of register #55 / #107, new consequence for --target=nvptx)

Found while adding f64 support to the PTX emitter (slice 2). The parser marks a `volatile {}` block load
by setting the PtrLoad node's `data3` to 1, which is the same value an f64 load carries, so every
later stage, the IR and now the PTX emitter, sees an f64 load. On the default x86-64 backend:

    fn main() {
        uint64 s = alloc(8)
        uint64 w = 5
        unsafe { *(s as uint64) = w }
        uint64 x = 0
        volatile { *(s as uint64) -> x }
        uint64 y = x + 1
        println(y)          // prints 0.000000, expected 6
        exit(0)
    }

This is register #55 / #107, fixed on the unmerged `arm64-volatile-width` branch (which moves the
volatile mark to bit 4 of `data3`). Consequence for nvptx: the emitter cannot tell a `volatile` uint64
load from an f64 load today, so it lowers it as an f64 load, which matches what the host does (the same
wrong answer on both sides, not a divergence). `src/format_ptx.mlr` already refuses `data3` bit 4
(`ptx_refuse_if_volatile`), so once that branch merges, `volatile` in a kernel is refused by name instead
of being read as f64. No kernel in the tree puts `volatile` inside a `@kernel`.

## N5. Comparing a uint64 with a float compares the raw bits, silently (OPEN, sibling of FLOAT_TYPE_FLOW_DEFECTS "f64 l = 3")

`uint64 a = 1; if a < 0.5 { ... }` takes the branch on x86-64: the compare is done on the 64-bit
patterns (1 < 0x3FE0000000000000), not on the values. The same holds with an f64 local
(`f64 h = 0.5; if a < h`). There is no diagnostic. It is the compare half of the already-recorded
"runtime `f64 l = 3` stores the raw bits" behaviour (docs/FLOAT_TYPE_FLOW_DEFECTS.md, R6), and the
declaration half has an irregular exception: `f64 y = n` with `n` a bare uint64 name DOES convert
(ITOF), while `f64 y = n + 0` reinterprets the bits.

    fn main() {
        uint64 a = 1
        if a < 0.5 { exit(1) }     // exits 1
        exit(0)
    }

nd-nav's kernel never mixes the two, which is why it was not hit there. The PTX emitter refuses all of
these by name rather than reproduce them ("comparison between a uint64 and a float (the host compares the
raw bits; convert with int_to_f64() or f64_to_int())", "uint64 initialiser for an f64 local ..."). The fix
belongs in the checker: refuse a uint64/float mix in compares and arithmetic, or convert it, and do the same
for every declaration rather than only the bare-name form.

## N6. x86-64: `f64_to_int`'s NaN test reads the wrong register when its operand lives in xmm8-xmm15 (OPEN, host codegen)

Found by code review while checking the PTX emitter's `f64_to_int` against the host. The host lowering
(`src/ir.mlr`, the f64_to_int case near "Sentinel path: distinguish NaN from a genuine overflow") runs
`cvttsd2si`, and when the result is the 0x8000000000000000 sentinel it tells NaN (-> 0) from overflow
(-> INT64_MIN / INT64_MAX) with `ucomisd xa, xa`. For `xa >= 8` it emits the REX prefix `0x44`, which sets
only REX.R, so the ModRM byte `0xC0 | (xa&7)<<3 | (xa&7)` encodes `ucomisd xmm(xa), xmm(xa-8)`: the
operand is compared with an unrelated low register. If that register holds a NaN, an out-of-range input
(+-inf, |x| >= 2^63) takes the NaN path and returns 0 instead of saturating; if the operand is a NaN, the
answer is right by luck (unordered either way). The neighbouring `comisd xa, xmm1` is correctly
`0x44` (only the reg field is extended) and `cvttsd2si` builds its REX correctly.

Fix (one byte): `if xa >= 8 { uc_rex = 0x45 }` (REX.R | REX.B), since both ModRM fields name `xa`.

Reproducing it needs the converted value to be homed in xmm8+ by the xmm allocator while xmm(N-8) holds
a NaN. A plain `f64_to_int(-inf)` in `main` keeps the operand in a low register and prints
9223372036854775808 correctly, and the few register-pressure programs I tried also kept it below xmm8,
so this entry rests on the encoding, not on an observed wrong answer. Consequence: CPU references in the
nvptx launchers (which run kernels on the host) could disagree with a correct device result next to live
NaNs; no launcher in the tree has shown it.

## N7. `std/hip_kfd.mlr`: after a GPU wedge, `hipDeviceSynchronize()` and the copies return success (OPEN, runtime; found from Noesis)

Once `_kfd_wedge_mark` sets the wedge flag (MES not responding, `[KFD-WEDGE]` on stderr),
`hipDeviceSynchronize()` returns 0 at its `if kfd_wedge_seen() != 0 { return 0 }` check, and later
work short-circuits. A caller that checks only return codes cannot tell a wedged run from a good one.

Seen on 2026-12-25 in Noesis `n13_net` at 122,880 neurons. The GPU wedged while training one seed. The
program then "trained" four more seeds on the dead GPU, saved them as checkpoints, printed
zero-accuracy results, and exited 0. The job queue treats exit 0 as success, so it never stopped.

Workaround in Noesis (`dd256d8`): call `kfd_wedge_seen()` after every step sync, around checkpoint
saves, and before the normal exit, and abort with a nonzero code.

Suggested fix: return a nonzero error from `hipDeviceSynchronize()` (and the copy entry points) once a
wedge has been seen. Short-circuiting the GPU work can stay, so teardown still skips REMOVE_QUEUE.

## Not bugs (recorded so nobody re-investigates)

- check.py reporting "access to 0x1000000040, which the reference never touched" on nd-nav's kernel
  (n_in = 1) was MY kernel's bug, not the compiler's. The kernel always wrote 3 inputs, so with
  n_in < 3 it overran into the next thread's scratch. Lockstep lanes saw the corruption; the
  sequential reference did not. Fixed in nd-nav; the simulator was right.

- main's AMDGPU lowering refuses kernels with more than 5 parameters
  ("lowering supports 1-5 params, got 22"). That is a limitation; this branch lifts it to 38.
- Importing `std/time.mlr` next to `std/hip_kfd.mlr` (which already imports it) compiles and runs
  fine. My earlier note of a duplicate-import error did not reproduce.
- `int_to_f64(u)` is a SIGNED conversion (`cvtsi2sd`): a uint64 at or above 2^63 becomes a negative
  double, so `int_to_f64(0x8000000000000001)` is -2^63. `f64_to_int(x)` truncates and saturates (NaN -> 0,
  >= 2^63 -> 2^63-1, < -2^63 -> -2^63) and returns a signed value. Both are the host's documented
  behaviour, and the PTX emitter reproduces them exactly (`cvt.rn.f64.s64`, `cvt.rzi.s64.f64` plus
  explicit saturation); recorded because "uint64 in, double out" suggests an unsigned conversion.
- `u8`, `u16`, `u32`, `u64`, `f32`, `f64` are type keywords, so a parameter named `u8` is a parse error
  ("expected identifier, got '{'" several lines later). Expected, but the error lands far from the name.
