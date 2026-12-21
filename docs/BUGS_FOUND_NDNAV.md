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

## Not bugs (recorded so nobody re-investigates)

- main's AMDGPU lowering refuses kernels with more than 5 parameters
  ("lowering supports 1-5 params, got 22"). That is a limitation; this branch lifts it to 38.
- Importing `std/time.mlr` next to `std/hip_kfd.mlr` (which already imports it) compiles and runs
  fine. My earlier note of a duplicate-import error did not reproduce.
