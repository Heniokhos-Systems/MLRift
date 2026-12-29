# `std/cuda.mlr` — CUDA Driver API shim

MLRift's NVIDIA GPU runtime. It loads the display driver's own shared library,
resolves the Driver API by name, and calls it through MLRift's foreign
indirect-call support.

**There is no CUDA toolkit dependency.** No `nvcc`, no `ptxas`, no headers, no
`libcudart` — the driver's own JIT turns PTX into SASS at run time. The only
requirement on the machine is an installed NVIDIA driver.

Pair it with `--target=nvptx`, which writes a `.ptx` sidecar next to the host
binary (see the NVIDIA section of the README).

---

## Platform

**x86-64 Windows and x86-64 Linux.** Everything else is refused by name at
`cuda_init()` rather than allowed to fall into a pile of null calls.

| `get_arch_id()` | target | driver library | resolver |
|---|---|---|---|
| 3 | x86-64 Windows | `nvcuda.dll` | `LoadLibraryA` / `GetProcAddress` |
| 1 | x86-64 Linux | `libcuda.so.1` | `dlopen(RTLD_NOW)` / `dlsym` |

```
mlrc --arch=x86_64 --emit=pe prog.mlr -o prog.exe   # Windows
mlrc --arch=x86_64           prog.mlr -o prog       # Linux
```

`dlopen`, `dlsym` and `dlerror` are `@dynamic extern` declarations resolved out
of **`libc.so.6`** — glibc 2.34 and later fold `libdl` into `libc`, so there is
no separate library to name and the emitted ELF's only `DT_NEEDED` is libc.
Those declarations cost a PE build nothing: its import table carries kernel32
only.

The module builds on both backends: `--legacy` lowers `win_load_library` /
`win_get_proc_address` the same way as the default backend (it refused them
before #675), and takes `call_ptr_win64` as an alias of its `call_ptr`.

### The platform seam is three functions

`_cu_lib_name()`, `_cu_lib_open()` and `_cu_lib_sym()`, all of them one
`get_arch_id()` branch long. Nothing else in the module is platform-specific —
the out-parameter slot idiom, the parameter registry, `cu_check`, the JIT log
options, the NUL-terminated image copy and all fifteen entry points are shared.

**The call is not part of the seam, and that is deliberate.** Every entry point
is invoked with `call_ptr_win64` on *both* platforms. That builtin's name is
narrower than what it does: it means "call foreign code with the platform's
native C ABI". On x86-64/PE that is Microsoft x64 — arguments in
`rcx/rdx/r8/r9` above 32 bytes of shadow space. Everywhere else `src/ir.mlr`
gates the Win64 argument marker on `ir_win64_abi_active()`
(`target_arch == 0 && target_os == 2`), so the lowering is **identical** to
plain `call_ptr` — which is exactly right, because MLRift's internal
convention on ELF *is* SysV, and SysV is also the C ABI `libcuda` exports.

The alternative was a family of arity-dispatched wrappers, and hand-forwarding
eleven arguments for `cuLaunchKernel` is precisely where a dropped argument is
silent. The equivalence is pinned rather than assumed: the suite row
`cuda_call_ptr_win64_is_call_ptr_off_pe` compiles one 11-argument indirect call
twice, once with each builtin, and requires byte-identical x86-64 ELF *and* the
right answer from running it.

> ⚠️ Never weaken a call site in `std/cuda.mlr` to plain `call_ptr`. On
> `--emit=pe` that places the arguments in the SysV registers and reserves no
> shadow space, and both directions of getting this wrong are silent.

### Refused targets

`cuda_init()` names the reason for each:

```
[cuda] std/cuda.mlr supports x86-64 Windows and x86-64 Linux only; this build's get_arch_id() is 2
```

- **2, arm64 Linux** — refused, and **arm64 builds of it are refused by the
  compiler** (#770). `dlopen`, `dlsym` and the indirect call are all live on
  that slice, so on the merits this may need nothing but deleting the refusal —
  but no arm64 host with an NVIDIA driver has ever run it, and today it cannot
  even be built.

  `std/cuda.mlr` uses `@dynamic extern`, and the only writer that links
  `@dynamic` calls is the x86-64-only `src/format_elf_dyn.mlr`. Until #770,
  `--arch=arm64` went through it anyway and produced an ELF whose `e_machine`
  is x86-64 (62): `src/main.mlr`'s dynamic-ELF gate was
  `dyn_sym_count_get() > 0 && emit_mode == 0 && arch != 2`, and **that `arch`
  is `main.mlr`'s own `--arch=` enum** (`x86_64 = 0, arm64 = 1, riscv32 = 2,
  xtensa = 3`), not `get_arch_id()`'s, so `!= 2` excluded *riscv32* and let
  arm64 through. Now the build stops with `error: @dynamic extern is not
  supported for arm64 yet (known defect #770; the arm64 PLT/GOT emitter is
  #772)`. The mechanism is in `REPORT.md` section 10 (F1). The suite row
  `cuda_shim_arch_guard_text_and_known_arm64_defect` pins the refusal and goes
  **red when an arm64 image is produced again**: e_machine 62 means the silent
  mis-emit is back, 183 means #772 landed and the guard should be executed
  under QEMU instead of grepped for. (The comments in `std/cuda.mlr` and
  `std/exe_path.mlr` still say "mis-emit": both files are pinned by the
  hardware-run manifest, so their text changes with the next GPU re-seed.)
- **4, arm64 Windows** — not supported by this module (the refusal's text
  still gives the old reason, that `win_load_library` lowers to constant 0
  there; it now calls `LoadLibraryA` on every Windows PE slice, but
  `std/cuda.mlr` is pinned by the hardware-run manifest, so its text changes
  with the next GPU re-seed).
- **5, 6, macOS** — NVIDIA ships no CUDA driver for it.
- **7, 8, Android** — no `libcuda.so.1` on the platform.

The emitter is host-agnostic and emits the same PTX everywhere; only this
runtime knows which OS it is on.

---

## Lifecycle

```mlr
cuda_init()                       // load, resolve, cuInit(0), retain ctx on device 0
u64 mod = cuda_module_load_ptx(buf, len)
u64 fn  = cuda_get_function(mod, "kernel_name")
// ... allocate, copy, launch, sync ...
cuda_shutdown()                   // cuDevicePrimaryCtxRelease
```

### `fn cuda_init() -> u64`

Loads the driver library, resolves all 15 entry points, calls `cuInit(0)`,
retains the primary context on device 0 and makes it current.

Returns 0. **Every failure exits non-zero rather than returning one**, so there
is no error path for a caller to forget. **Idempotent** — a second call is a
no-op, so a library can call it defensively.

Every resolve result is checked against 0, because a mistyped export name
otherwise becomes a null call far from its cause. On Linux a failed
`dlopen` also prints **`dlerror`'s own text**, which is the difference between
"no NVIDIA driver installed" and "the library is there but one of its
dependencies is not".

### `fn cuda_shutdown()`

`cuDevicePrimaryCtxRelease`, for symmetry with `cuda_init`.

After it, calls that need a context fail with a diagnostic naming **both**
possible causes ("before `cuda_init()` or after `cuda_shutdown()`") — the state
does not distinguish them.

---

## Modules

### `fn cuda_module_load_ptx(u64 ptx_buf, u64 ptx_len) -> u64`

JIT-compiles a PTX image, returns a `CUmodule`.

- `ptx_buf` **need not be NUL-terminated** — the shim copies into a
  `ptx_len + 1` buffer and terminates it, which `cuModuleLoadDataEx` requires.
- On rejection **the driver's own compile log is printed before exiting**. This
  is the difference between a diagnosable PTX bug and an opaque `CUresult`; a
  bad instruction is reported with its line number.

Read the image with `mlr_map_file` (`std/io.mlr`). Do not hand-roll a reader —
that path was broken on PE builds and is now fixed and gated.

If you are loading a sidecar written by `--target=nvptx`, check its provenance
marker first: every emitted `.ptx` begins with `// mlrc-nvptx-sidecar v1`. A
file without it is not ours, and a launcher should refuse it rather than hand
arbitrary bytes to the JIT.

### `fn cuda_get_function(u64 module, u64 name) -> u64`

`CUfunction` for an entry point by name. `name` is a NUL-terminated string.

---

## Memory

| Function | Meaning |
|---|---|
| `fn cuda_malloc(u64 nbytes) -> u64` | device pointer |
| `fn cuda_free(u64 dptr)` | `cuMemFree_v2`; `cuda_free(0)` is a no-op, mirroring `free(NULL)` |
| `fn cuda_memcpy_h2d(u64 dst_dev, u64 src_host, u64 nbytes)` | host → device |
| `fn cuda_memcpy_d2h(u64 dst_host, u64 src_dev, u64 nbytes)` | device → host |

The real Driver API writes results through pointers (`cuMemAlloc_v2` takes a
`CUdeviceptr*`). MLRift has no scalar address-of, so the shim allocates an
8-byte slot, passes its address, reads it back and frees it. Callers see a
plain return value.

⚠️ **A device allocation is not zeroed.** If you are checking that a kernel
wrote what you expect, fill the buffer with a sentinel first — otherwise a
kernel that never ran can leave stale, correct-looking data behind and your
comparison passes.

---

## Kernel parameters

`cuLaunchKernel` takes an array of **pointers to** argument values. Since
MLRift has no scalar address-of, each argument needs a slot that holds its
value, and the array holds the slots' addresses:

```mlr
u64 s0 = alloc(8)
u64 s1 = alloc(8)
if s0 == 0 || s1 == 0 { die("out of memory allocating parameter slots") }
store64(s0, dev_ptr)          // the VALUE of argument 0
store64(s1, n)                // the VALUE of argument 1

u64 pp = cuda_params_new(2)
cuda_params_set(pp, 0, s0)    // the ADDRESS of the slot
cuda_params_set(pp, 1, s1)
```

**An f64 parameter** (slice 2 emits `.param .f64` for an `f64` kernel
parameter) goes in its slot the same way, as the double's 64 bits — every slot
is 8 bytes and the driver copies the declared width:

```mlr
unsafe { *(s2 as f64) = dt }  // the VALUE of an f64 argument: its bits
```

There is no count limit of the shim's own; slice 2's launchers pass 30
and 31 parameters (`examples/nvptx_slice2_exec.mlr`,
`examples/nvptx_slice2_csr_lif_exec.mlr`) from one buffer of that many slots,
pointing `kernelParams[i]` at `buf + i*8`.

### `fn cuda_params_new(u64 n) -> u64`

An array of `n` kernel-parameter pointers, **zeroed**. A slot the caller forgot
to set is therefore a null pointer the driver rejects, not a stale address it
dereferences happily.

`n == 0` is refused: a kernel with no parameters takes a null `kernelParams`.

### `fn cuda_params_set(u64 params, u64 i, u64 slot_addr)`

Stores `slot_addr` at index `i`. **Bounds-checked** — the array's capacity is
tracked in a 32-entry registry keyed by its address, because the raw API
carries no length and an out-of-range index would otherwise be a silent heap
write. A null `params` is rejected by name rather than blamed on the index.

At most **32** parameter arrays may be live at once (`CU_PARAMS_MAX`); the 33rd
exits with a diagnostic.

### `fn cuda_params_free(u64 params)`

> ⚠️ **Release with `cuda_params_free`, never with `dealloc`.**
>
> The registry is keyed by the array's **address**. A bare `dealloc` frees the
> memory and leaves the entry behind — and the moment `alloc()` hands that same
> address back for something unrelated, `cuda_params_set` will "find" it,
> believe the old capacity, and write kernel-parameter pointers into the middle
> of whatever now lives there. That is a silent heap corruption whose cause is
> arbitrarily far from its effect.
>
> `cuda_params_free` clears the entry and the memory together.

Double-free and freeing an unregistered pointer both exit with a diagnostic.

---

## Launch and synchronise

### `fn cuda_launch(f, gx, gy, gz, bx, by, bz, shmem, params) -> u64`

`cuLaunchKernel(f, gx,gy,gz, bx,by,bz, shmem, hStream=0, kernelParams=params,
extra=0)` — the legacy default stream, arguments taken from `params`.

Grid and block dimensions and `shmem` are **32-bit fields in the real API**;
each is range-checked and a value that does not fit exits with a message naming
which one. Returns 0 — `cu_check` exits on anything else, so there is no other
value to return.

This is an 11-argument foreign call — four in registers and seven on the stack
under Microsoft x64, six and five under SysV. On PE it is the only site in the
project exercising the Win64 stack-overflow argument path.

**The fused index form carries no constraint on block size.** The PTX emitter
writes that multiplier as a literal — `mov.u32 %r, 256` — rather than reading
`%ntid.x`, so a kernel built only from it puts no requirement on your launch
geometry. (A kernel that genuinely wants the runtime block dimension asks for it
by name with `block_dim_x()`.) **That is a statement about the fused index and
nothing else.** Before stage 2 it was also true of the emitter as a whole, and
this sentence used to say "never `%ntid.x`"; since stage 2 the reduce composer
reads `%ntid.x` itself (next paragraph), so a module containing a reduce does
contain `%ntid.x` and the width really is a runtime value.

**A kernel containing a block reduction does constrain the launch.**
`lds_reduce_sum_f32` / `lds_reduce_max_f32` read `%ntid.x` and `%tid.x`
themselves — the width is whatever you launch, rounded up to a power of two, and
the padding makes a non-power-of-two width correct — so those two names bring a
1-D block contract with them: launch with `by = bz = 1`, and at most the
driver's 1024 threads per block. Nothing in the module enforces the cap; the
driver rejects the launch.

**A shared-memory staging access is bounds-checked, and a failing one is
silent.** `lds_store_f32(idx, v)` and `lds_load_f32(idx)` address a 1024-slot f32
region, so `idx` must be below 1024. The emitter puts a predicate on every one of
them rather than trusting the caller: at `idx >= 1024` the store is **suppressed**
— it writes nothing, and is not redirected to some other slot — and the load
yields a quiet NaN. Neither is a diagnostic; the kernel keeps running. An index
derived from `tid_local_x()` is inside the region for any launch the driver will
accept, so the check only ever fires on arithmetic that computed something the
region does not hold.

### `fn cuda_sync()`

`cuCtxSynchronize`. A launch is asynchronous — **synchronise before reading
results back**, or you may copy a buffer the kernel has not finished writing.

---

## Errors

### `fn cu_check(u64 rc, u64 fname)`

Every wrapper routes non-zero `CUresult`s through this. It decodes via
`cuGetErrorName`, prints the calling function and the decoded name, and exits
non-zero. It cannot loop: the decode results are used only when the decode call
itself succeeded and returned a non-null pointer.

The convention throughout is **exit loudly, never return an error code**. There
is no partial-failure state for a caller to mishandle.

---

## Resolved entry points

`cuInit`, `cuDeviceGet`, `cuDevicePrimaryCtxRetain`, `cuDevicePrimaryCtxRelease`,
`cuCtxSetCurrent`, `cuModuleLoadDataEx`, `cuModuleGetFunction`, `cuMemAlloc_v2`,
`cuMemFree_v2`, `cuMemcpyHtoD_v2`, `cuMemcpyDtoH_v2`, `cuLaunchKernel`,
`cuCtxSynchronize`, `cuGetErrorName`, `cuGetErrorString`.

`cuDevicePrimaryCtxRelease` is the pre-CUDA-11 unversioned export, chosen
deliberately; `_v2` has the same argument ABI and differs only in error
reporting.

The suite pins all 15 names in **both** built images —
`cuda_shim_pe_exports_resolved` and `cuda_shim_elf_exports_resolved` — so a
mistyped literal fails at build time rather than on the GPU. The two are not
redundant: on PE the names reach the image as `win_get_proc_address` arguments
and on ELF as `dlsym` arguments, and a DCE pass that drops one on one slice and
keeps it on the other is exactly the failure a dual-platform module invites.
`cuda_shim_elf_links_libc_dl` additionally requires `DT_NEEDED libc.so.6` and
the three `dl*` names in the ELF.

The arch guard's **accept** decision is executed (`cuda_elf_row`, which runs
each ELF and requires it to get past the guard and fail in the *loader*). Its
**refuse** decision is executed nowhere, for the reason in the arm64 bullet
above, and no row name claims otherwise.

---

## Worked example

`examples/nvptx_add_smoke.mlr` is the smallest complete use: it finds its own
`.ptx` sidecar with `exe_sidecar_path(".ptx")`, checks the provenance marker,
uploads two f32 arrays, launches 256×256 threads over 65 535 elements, and
compares the result **bit-identically** against a CPU reference — with a
sentinel canary in element `n` proving the kernel's `gid < n` guard is present.

`examples/nvptx_golden_exec.mlr` executes seven kernels covering uint64
arithmetic, f32 arithmetic, multi-entry modules, nested control flow and the
host's float semantics.

`examples/nvptx_stage1_exec.mlr` executes ten LLM kernels copied verbatim
from `examples/llm` (the K/Q extract and insert copies, `qkv_split_f32_14b`,
`rope_qwen3_f32`, `relu`, `silu_f32` and `silu_mul_f32_batched`) with 2D
launches, whole-buffer comparison against references in
`examples/nvptx_stage1_ref.mlr`, and a sign flip per input buffer that must move
the output, plus a launcher-local `exp_f32_fixture` kernel that compares
`exp_f32` directly. `examples/nvptx_stage1_silu_mul_exec.mlr` runs the eleventh,
`silu_mul_f32`, the same way against the same reference module; it needs its
own launcher because its body calls the intrinsic `silu_f32(g)`, and the kernel
in `examples/llm/silu_f32.mlr` is also named `silu_f32`, which the host compiler
cannot hold in one file. Together the two run all eleven faithful stage-1
kernels.

Stage 2 adds three more, for the eleven faithful stage-2 kernels — the shared
memory, reduction and barrier set. `examples/nvptx_stage2_norm_exec.mlr` runs
`layernorm_f32` (at N=256 and, against the same reference and the same 1/256
literal, at bx=1024), `rmsnorm_f32`, `residual_rmsnorm_f32`, `softmax_f32` at
bx=96 and bx=1024, and `softmax_causal_f32` over all 256 mask widths, plus three
launcher-local fixtures that exercise the sum composer, the max composer and
`red.global.add.u64` directly. `examples/nvptx_stage2_n128_exec.mlr` runs the
N=128 and N=1024 variants and `qknorm_rope_qk_fused_f32`, plus a fixture that is
the only thing in the tree to EXECUTE an out-of-range shared-memory staging
access. `examples/nvptx_stage2_qknorm_exec.mlr` runs `qknorm_f32.mlr`'s
`rmsnorm_f32` alone. Three launchers is the floor, not a choice: the eleven files
carry only six distinct kernel names, `rmsnorm_f32` appears three times, and every
kernel is also a host function.

All seven are dual-platform, and the sidecar discovery is the only part of them that
had to learn a second OS — `std/exe_path.mlr` owns it.

### Slice 2: f64, control flow and `tid_x()`

Slice 2 of the emitter (`src/format_ptx.mlr`, header section WHAT SLICE 2 ADDS)
lowers what a scientific kernel written for the CPU and AMD paths typically
uses, with the host's semantics reproduced operation by operation:

| construct | PTX | host semantics it matches |
|---|---|---|
| `f64` locals, parameters, `+ - * /` | `%fd` registers, `.param .f64`, `add/sub/mul/div.rn.f64` | one SSE op each, rounded to nearest; `a*b + c` is never fused |
| `unsafe { *(p as f64) }`, `*(p as uint64)` | `ld/st.global.f64`, `.u64` | a load rebinds to the pointer's class, so a load into a local of another class is refused |
| `int_to_f64(u)` | `cvt.rn.f64.s64` | `cvtsi2sd` is SIGNED: `0x8000000000000001` -> -2^63 |
| `f64_to_int(x)` | `cvt.rzi.s64.f64` + `setp`/`selp` | truncation; NaN -> 0, >= 2^63 -> 2^63-1, < -2^63 -> -2^63; admitted only as the whole value of a uint64 local (its host result is signed) |
| `if`/`else`, `else if` | branch-if-false + join label | — |
| `while`, `break`, `continue`, `return` | loop head/exit labels, `ret;` | — |
| f64/f32 compares, `&&`, `\|\|` | `setp.<op>.f64`, `and.pred`/`or.pred` | ordered compares; `!=` is `setp.neu` (true on NaN, as `ucomisd` + `setne`) |
| `tid_x()` | `mad.lo.u32 ctaid.x, ntid.x, tid.x` + `cvt.u64.u32` | the global index, as the AMD and HIP backends compute it |

Refused by name: a compare or arithmetic mix of a uint64 with a float (the host
compares or reinterprets raw bits there), `f64 x = <uint64 expr>`, a typed
store of the other class, `for` ranges, f32 and narrow-integer parameters, a
declaration that reuses the name of a local or parameter still in scope (the
host gives locals function scope, so it rebinds the outer variable where PTX
would shadow it), a constant shift amount above 63 (x86 masks the count to 6
bits, PTX clamps it), and a barrier-bearing intrinsic in a kernel that also
uses `while`, `break`, `continue` or `return`. Not refused, and different:
an integer `/` or `%` by zero traps on the host (`#DE`) but yields a value on
the device, so a kernel that can divide by zero has no CPU result to agree
with. Both slice-2 launchers check every output against the
CPU: NaN results compare by NaN-ness (the device returns the canonical NaN
where x86 keeps a payload) and everything else bitwise.

Build either launcher exactly like the others:

```
./build/mlrc --arch=x86_64 --emit=pe --target=nvptx examples/nvptx_slice2_exec.mlr -o nvptx_slice2_exec.exe   # Windows
./build/mlrc --arch=x86_64           --target=nvptx examples/nvptx_slice2_exec.mlr -o nvptx_slice2_exec       # Linux / WSL2
./build/mlrc --arch=x86_64 --emit=pe --target=nvptx examples/nvptx_slice2_csr_lif_exec.mlr -o nvptx_slice2_csr_lif_exec.exe   # Windows
./build/mlrc --arch=x86_64           --target=nvptx examples/nvptx_slice2_csr_lif_exec.mlr -o nvptx_slice2_csr_lif_exec       # Linux / WSL2
```

They print `NVPTX SLICE2 EXEC: GREEN` / `NVPTX CSR LIF EXEC: GREEN` and exit 0,
or `... RED` and exit 1. Both have run GREEN on the RTX 5080 Laptop GPU
(sm_120), Windows native and WSL2: `NVPTX SLICE2 EXEC: GREEN` (91520 words
compared) and `NVPTX CSR LIF EXEC: GREEN` (108378 words compared, driver
621.47). Their sidecars, kernel blocks and sources are pinned in
`tests/golden/nvptx_hw_validated.md5` like the launchers in the table below.

### What has actually been run

| | GPU / driver | library | status |
|---|---|---|---|
| **Windows 11**, native | RTX 5080 Laptop (sm_120), 610.62, no toolkit | `nvcuda.dll` | ✅ `NVPTX ADD: GREEN (65535/65535)`, `NVPTX GOLDEN EXEC: GREEN (9/9)`, `NVPTX STAGE1 EXEC: GREEN (10/10 kernels + exp fixture)`, `NVPTX STAGE1 SILU_MUL EXEC: GREEN (1/1 kernels)`, `NVPTX STAGE2 NORM EXEC: GREEN (5/5 kernels at 7 width runs + 3 fixtures)`, `NVPTX STAGE2 N128 EXEC: GREEN (5/5 kernels + the out-of-range staging fixture)`, `NVPTX STAGE2 QKNORM EXEC: GREEN (1/1 kernel)` |
| **Ubuntu 24.04 under WSL2**, same machine | same GPU, same driver | `libcuda.so.1` | ✅ same seven lines, same exit 0 |
| both of the above, slice 2 | same GPU; 621.47 for the CSR LIF run | as above | ✅ `NVPTX SLICE2 EXEC: GREEN`, `NVPTX CSR LIF EXEC: GREEN` |
| **Native Linux** | — | — | ❌ **not run** |

> ⚠️ **WSL2 is not native Linux.** Its `libcuda.so.1` is a passthrough shim
> over the *Windows* kernel-mode driver. It is a real Driver API on a real GPU
> and it exercises every line of the Linux path this project owns — `dlopen`,
> `dlsym`, the SysV indirect call, `/proc/self/exe` sidecar discovery, the JIT,
> the launch — but it says nothing about a native Linux kernel-mode driver.
> **[`CUDA_LINUX_PROCEDURE.md`](CUDA_LINUX_PROCEDURE.md)** is the procedure for
> closing that; it is about five minutes on a booted Linux box.

The bytes that ran are pinned in `tests/golden/nvptx_hw_validated.md5` — the
launcher sources, the reference modules, the three `std` modules they import
(`cuda.mlr`, `exe_path.mlr`, `io.mlr`), the emitted sidecar and each golden's or
each launcher kernel's `.visible .entry` block — so editing any of them turns the suite
red asking for a fresh hardware run rather than silently re-certifying itself.
