# `std/cuda.mlr` — CUDA Driver API shim

MLRift's NVIDIA GPU runtime. It loads `nvcuda.dll`, resolves the Driver API by
name, and calls it through MLRift's Microsoft-x64 indirect-call support.

**There is no CUDA toolkit dependency.** No `nvcc`, no `ptxas`, no headers, no
`libcudart` — the driver's own JIT turns PTX into SASS at run time. The only
requirement on the machine is an installed NVIDIA driver.

Pair it with `--target=nvptx`, which writes a `.ptx` sidecar next to the host
binary (see the NVIDIA section of the README).

---

## Platform

**Windows on x86-64 only, and it says so rather than crashing.** The shim is
built on `win_load_library`, `win_get_proc_address` and `call_ptr_win64`. On
every other target those lower to constant 0 or are refused outright, so
`cuda_init()` checks `get_arch_id()` — a compile-time constant — and exits with
a named reason instead of making a null call:

```
[cuda] std/cuda.mlr is Windows / x86-64 only.
```

`call_ptr_win64` is also **default-backend only**; `--legacy` refuses
`win_get_proc_address`. Build with `--arch=x86_64 --emit=pe`.

The emitter is host-agnostic — only this runtime is Windows-bound.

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

Loads `nvcuda.dll`, resolves all 15 entry points, calls `cuInit(0)`, retains
the primary context on device 0 and makes it current.

Returns 0. **Every failure exits non-zero rather than returning one**, so there
is no error path for a caller to forget. **Idempotent** — a second call is a
no-op, so a library can call it defensively.

Every `win_get_proc_address` result is checked against 0, because a mistyped
export name otherwise becomes a null call far from its cause.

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

This is an 11-argument Microsoft-x64 call: four in registers, seven on the
stack. It is the only site in the project exercising the Win64 stack-overflow
argument path.

**There is no constraint on block size.** The PTX emitter writes the index
multiplier as a literal, never `%ntid.x`, so the emitted module carries no
requirement on your launch geometry. (A kernel that genuinely wants the runtime
block dimension asks for it by name with `block_dim_x()`.)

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

The suite pins all 15 names in the built PE
(`cuda_shim_pe_exports_resolved`), so a mistyped literal fails at build time
rather than on the GPU.

---

## Worked example

`examples/nvptx_add_smoke.mlr` is the smallest complete use: it finds its own
`.ptx` sidecar via `GetModuleFileNameA`, checks the provenance marker, uploads
two f32 arrays, launches 256×256 threads over 65 535 elements, and compares the
result **bit-identically** against a CPU reference — with a sentinel canary in
element `n` proving the kernel's `gid < n` guard is present.

`examples/nvptx_golden_exec.mlr` executes six kernels covering uint64
arithmetic, f32 arithmetic, multi-entry modules and nested control flow.

Both were validated on an **RTX 5080 (sm_120, driver 610.62, no CUDA toolkit)**.
The bytes that ran are pinned in `tests/golden/nvptx_hw_validated.md5`, so
editing either launcher or the emitter turns the suite red asking for a fresh
hardware run rather than silently re-certifying itself.
