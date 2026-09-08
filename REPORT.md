# `cuda-linux` — a Linux path for MLRift's CUDA Driver API runtime

Branch `cuda-linux`, based on `nvptx-docs` @ `fc6b23b`.

**Status: complete and green.** Four commits, `src/` untouched, all four
byte-identity hashes unmoved, `make test` 769 -> 774 with zero failures,
`make bootstrap` at a fixed point, and both Tier-3 launchers GREEN on native
Windows and on WSL2 from the exact bytes now pinned in the manifest.

| commit | |
|---|---|
| `48e34bd` | `feat(cuda): reach the Driver API on Linux, not only Windows` |
| `04ab1cc` | `refactor(nvptx): one sidecar finder for both launchers, and it knows Linux` |
| `a5fbf7d` | `test(cuda): gate the Linux path, and close the hole the refactor opened` |
| `3d1a174` | `docs(cuda): say Windows AND Linux, and say which Linux` |

---

## 1. The shape of the platform seam, and why

### 1.1 Resolve — three functions, one `get_arch_id()` branch each

```mlr
fn cuda_supported() -> u64          // 1 (x86-64 Linux) or 3 (x86-64 Windows)
fn _cu_lib_name()   -> u64          // "nvcuda.dll" / "libcuda.so.1"
fn _cu_lib_open(name)        -> u64 // win_load_library / dlopen(RTLD_NOW)
fn _cu_lib_sym(handle, name) -> u64 // win_get_proc_address / dlsym
```

`get_arch_id()` is a compile-time constant (`src/ir.mlr`), so on any one slice
the branch not taken is dead code. `_cu_lib_name()` is a function rather than a
`static` initialised with a string literal — that spelling compiles clean and
segfaults at runtime on this compiler, already recorded above `_cu_name()`.

`dlopen` / `dlsym` / `dlerror` are `@dynamic extern`, resolved out of
`libc.so.6`. `dlerror` earns its place: it is the only thing that separates "no
NVIDIA driver installed" from "the library is there but a dependency is not",
and the failure path prints it.

Nothing else in `std/cuda.mlr` is platform-specific. The out-parameter slot
idiom, the 32-entry parameter registry, `cu_check`, the JIT log options, the
NUL-terminated image copy and all fifteen entry points are one implementation.
No function was copied.

### 1.2 Call — the seam is EMPTY, and this is the one place I deviated from the brief

The brief said the call seam was `call_ptr_win64 -> call_ptr`. I did not write
one, and the reasoning is worth the space because it is the load-bearing
decision on this branch.

`src/ir.mlr` computes `cp_win64 = cp_is_win64 && ir_win64_abi_active()`, and
`ir_win64_abi_active()` is `target_arch == 0 && target_os == 2`. **Off the
x86-64/PE slice, `call_ptr_win64` emits the same `IR_ARG` imms and the same
`IR_CALL_IND` as plain `call_ptr` — it is not "similar", it is the same
lowering.** The builtin's name is narrower than what it does: it means "call
foreign code with the platform's native C ABI", and on ELF that C ABI *is*
SysV, which is also MLRift's own internal convention. `src/ir.mlr` already says
so in a comment; I verified it rather than trusting it (section 4.1).

The alternative was six arity-dispatched forwarders — `_cu_call0/1/2/3/5/11`,
those being the arities actually used — each branching on `get_arch_id()` and
re-listing its arguments. Hand-forwarding **eleven** arguments for
`cuLaunchKernel` is precisely where a dropped or transposed argument is silent:
the launch still returns `CUDA_SUCCESS` and computes the wrong thing. Six
hand-written forwarders is strictly more code and strictly more risk than zero.

So the seam is smaller than the brief anticipated, not larger, and the
invariant it rests on is pinned by a suite row rather than assumed
(`cuda_call_ptr_win64_is_call_ptr_off_pe`, section 4.1). If a reviewer prefers
the forwarders anyway, the change is mechanical and the row stays useful either
way.

The file carries a prominent counter-warning: **never** weaken a call site to
plain `call_ptr`, because on `--emit=pe` that places arguments in the SysV
registers and reserves no shadow space, silently.

### 1.3 Sidecar discovery — `std/exe_path.mlr`, new

Both launchers carried their own copy of the Windows-only `GetModuleFileNameA`
dance, and **the copies had already drifted**: `nvptx_add_smoke` masked the
DWORD return to 32 bits and `nvptx_golden_exec` did not. That is the argument
for extracting rather than duplicating a second time.

One platform-specific function, `_exe_fill_own_path`. The shared half is the
part that matters: **both APIs hide truncation identically** —
`GetModuleFileNameA` returns `nSize` and `readlink` returns `bufsiz` when the
path does not fit, neither reports an error the caller is obliged to read, and
appending `.ptx` to a truncated path opens some other file or none. A return
*equal to* the capacity is failure on both. `readlink` is declared `-> uint64`
deliberately: its `-1` error return widens to `0xFFFFFFFFFFFFFFFF`, which the
same `n >= cap` check rejects, so the error path does not depend on how the
front end decides to compare a signed 64-bit value — a thing this compiler has
had bugs in.

`sidecar_has_marker` moved here too. It was the third duplicated function, and
it is the other half of one job: a file found by *name* has no provenance, and
handing a stale or foreign `.ptx` to the JIT gives either a confusing
`CUresult` or a module that loads and computes something unrelated.

`exe_path` accepts arm64 Linux (arch 2) where `std/cuda.mlr` refuses it. The
difference is deliberate and written down in both files: what is uncertain
there is a *vendor kernel driver*; what is uncertain here is nothing —
`readlink` and `/proc/self/exe` have no architecture-specific behaviour. Not
executed on arm64 either way, and both files say so.

### 1.4 Refused targets

`cuda_init()` accepts 1 and 3 and names the reason for everything else:

```
[cuda] std/cuda.mlr supports x86-64 Windows and x86-64 Linux only; this build's get_arch_id() is 2
[cuda]   1 = x86-64 Linux    (libcuda.so.1 via dlopen)   SUPPORTED
[cuda]   3 = x86-64 Windows  (nvcuda.dll via LoadLibraryA) SUPPORTED
[cuda]   2 = arm64 Linux: dlopen, dlsym and the indirect call all work on that slice, so this
[cuda]     would very likely need nothing but deleting the refusal -- but no arm64 host with an
[cuda]     NVIDIA driver has ever run this code, so it is refused rather than claimed.
[cuda]   4 = arm64 Windows: win_load_library lowers to constant 0 on that slice (src/ir.mlr).
[cuda]   5, 6 = macOS: NVIDIA ships no CUDA driver for it at all.
[cuda]   7, 8 = Android: no libcuda.so.1 on the platform.
```

---

## 2. Spikes that de-risked the design before any of it was written

Two questions could have invalidated the whole approach; both were answered
first.

**Does `@dynamic extern dlopen` break a PE build?** No. The PE build succeeds
and `objdump -x` shows the import table carrying `kernel32.dll` only —
`ExitProcess`, `GetStdHandle`, ... `LoadLibraryA`, `GetProcAddress` — with no
`dlopen`/`dlsym` entry anywhere. Confirmed by running it:

```
$ sshpass -e ssh pante@10.55.0.2 'powershell -NoProfile -Command "& C:\Users\pante\dl_pe.exe; Write-Output \"EXITCODE=$LASTEXITCODE\""'
windows path
EXITCODE=0
```

**Does `call_ptr_win64` actually work on Linux ELF, including the stack-spill
path?** Yes, and identically to `call_ptr`:

```
$ ./cpw
strlen call_ptr=11 call_ptr_win64=11
fsum11 call_ptr=66 call_ptr_win64=66 want=66
rc=0
```

(`fsum11` is an 11-argument callee reached through `fn_addr`, so six register
arguments and five spilled.)

---

## 3. Hardware validation

Both launchers were built from the sources whose md5s are now in
`tests/golden/nvptx_hw_validated.md5`, then copied and run. **The runs came
first; the manifest was seeded from them afterwards.** Every `.mlr` edit on
this branch predates these runs, and no `.mlr` file has been touched since.

### 3.1 Windows 11, native — RTX 5080 Laptop (sm_120), driver 610.62, no toolkit

Transport: `sshpass -e scp ... pante@10.55.0.2:C:/Users/pante/` for the four
files (each `.exe` with its `.exe.ptx`), then PowerShell — never `cmd`, which
reports exit 0 unconditionally.

```
$ sshpass -e ssh -o StrictHostKeyChecking=no pante@10.55.0.2 \
    'powershell -NoProfile -Command "& C:\Users\pante\nvptx_add_smoke.exe; Write-Output \"EXITCODE=$LASTEXITCODE\"; & C:\Users\pante\nvptx_golden_exec.exe; Write-Output \"EXITCODE=$LASTEXITCODE\""'
[smoke] sidecar: C:\Users\pante\nvptx_add_smoke.exe.ptx
NVPTX ADD: GREEN (65535/65535 bit-identical)
EXITCODE=0
[gexec] sidecar: C:\Users\pante\nvptx_golden_exec.exe.ptx
  int_ops_u64   : PASS (1000/1000 bit-identical, 24 canary lanes intact)
  int_ops_probe : PASS (1000/1000 bit-identical, 24 canary lanes intact)
    (probe doubled 334 of 1000 lanes - a constant partition here would mean the chain is unobserved)
  f32_ops       : PASS (1000/1000 bit-identical, 24 canary lanes intact)
  fill_a        : PASS (1000/1000 bit-identical, 24 canary lanes intact)
  fill_b@128    : PASS (1000/1000 bit-identical, 24 canary lanes intact)
  nested_nontail: PASS (1000/1000 bit-identical, 24 canary lanes intact)
  nested@n=4    : PASS (1000/1000 bit-identical, 24 canary lanes intact)
NVPTX GOLDEN EXEC: GREEN (7/7 checks bit-identical)
EXITCODE=0
```

**No regression.** Byte-for-byte the output the branch point produced.

### 3.2 WARNING — WSL2, Ubuntu 24.04. NOT native Linux

Environment, captured on the box:

```
Linux Laptop-G65 6.6.87.2-microsoft-standard-WSL2 #1 SMP PREEMPT_DYNAMIC Thu Jun  5 18:30:46 UTC 2025 x86_64
ldd (Ubuntu GLIBC 2.39-0ubuntu8.7) 2.39
PRETTY_NAME="Ubuntu 24.04.3 LTS"
NVIDIA GeForce RTX 5080 Laptop GPU, 610.62
/usr/lib/wsl/lib/libcuda.so.1
```

```
$ sshpass -e ssh -o StrictHostKeyChecking=no pante@10.55.0.2 \
    'wsl -d Ubuntu-24.04 bash -c "rm -rf ~/mlrift_cuda && mkdir -p ~/mlrift_cuda && cp /mnt/c/Users/pante/nvptx_add_smoke /mnt/c/Users/pante/nvptx_add_smoke.ptx /mnt/c/Users/pante/nvptx_golden_exec /mnt/c/Users/pante/nvptx_golden_exec.ptx ~/mlrift_cuda/ && chmod +x ~/mlrift_cuda/nvptx_add_smoke ~/mlrift_cuda/nvptx_golden_exec && ~/mlrift_cuda/nvptx_add_smoke; echo EXITCODE=\$?; ~/mlrift_cuda/nvptx_golden_exec; echo EXITCODE=\$?"'
[smoke] sidecar: /home/pantelis/mlrift_cuda/nvptx_add_smoke.ptx
NVPTX ADD: GREEN (65535/65535 bit-identical)
EXITCODE=0
[gexec] sidecar: /home/pantelis/mlrift_cuda/nvptx_golden_exec.ptx
  int_ops_u64   : PASS (1000/1000 bit-identical, 24 canary lanes intact)
  int_ops_probe : PASS (1000/1000 bit-identical, 24 canary lanes intact)
    (probe doubled 334 of 1000 lanes - a constant partition here would mean the chain is unobserved)
  f32_ops       : PASS (1000/1000 bit-identical, 24 canary lanes intact)
  fill_a        : PASS (1000/1000 bit-identical, 24 canary lanes intact)
  fill_b@128    : PASS (1000/1000 bit-identical, 24 canary lanes intact)
  nested_nontail: PASS (1000/1000 bit-identical, 24 canary lanes intact)
  nested@n=4    : PASS (1000/1000 bit-identical, 24 canary lanes intact)
NVPTX GOLDEN EXEC: GREEN (7/7 checks bit-identical)
EXITCODE=0
```

**WSL2's `libcuda.so.1` is a passthrough shim over the Windows kernel-mode
driver.** It is a real Driver API on a real GPU, and it exercises every line of
the Linux path this branch added — `dlopen(RTLD_NOW)`, `dlsym`, the SysV
indirect call including the 11-argument spill, `readlink("/proc/self/exe")`
sidecar discovery, the provenance marker, the JIT, the launch, the D2H — but it
says nothing about a native Linux kernel-mode driver. **Native Linux is
UNRUN**, and every artifact on this branch says so.

The plain soname resolved with no special case: `ldconfig -p` lists
`/usr/lib/wsl/lib/libcuda.so.1`, put on the loader path by the distro's own
`ld.so.conf.d` drop-in.

### 3.3 The gate script itself, run under WSL2

`scripts/cuda_linux_gate.sh` was run end to end on WSL2 from a tarball of
`git ls-files` (4.9 MB) — which also **self-hosted the compiler on a second
Linux box** and reproduced the pinned PTX bytes there:

```
=== host === ... NVIDIA GeForce RTX 5080 Laptop GPU, 610.62
=== build === ... 484355 tokens, 299955 nodes, 1866052 bytes -> build/mlrc.new
=== sidecar vs golden ===
sidecar == golden
=== run ===
NVPTX ADD: GREEN (65535/65535 bit-identical)
NVPTX GOLDEN EXEC: GREEN (7/7 checks bit-identical)
NATIVE LINUX: both launchers GREEN          <-- THE BUG THIS RUN FOUND
EXITCODE=0
```

**That last line is exactly the claim I was told never to make, generated
automatically.** The script had no way to know it was on WSL2. Fixed: three
independent signals (`/proc/sys/fs/binfmt_misc/WSLInterop`, `microsoft` in
`/proc/version`, `/usr/lib/wsl/lib`), any one of which is enough to refuse the
native claim, with the script naming which fired at the top and again at the
bottom, and pointing at the manifest's separate WSL2 and native blocks. It is
one-way on purpose: the failure mode that matters is calling WSL2 "native",
never the reverse. On this AMD dev box it now prints
`no WSL signal (checked /proc/sys/fs/binfmt_misc/WSLInterop, /proc/version, /usr/lib/wsl/lib)`.

### 3.4 Cleanup

`C:\Users\pante\`: `nvptx_add_smoke*`, `nvptx_golden_exec*`, `dl_pe.exe`,
`repo.tgz` removed. WSL home: `~/mlrift_cuda` and `~/mlrift_gate` removed.
Files predating this session (`probe.exe`, `nvptx_probe.ptx`, `v1..v4.exe`, ...)
were left alone — the two Tier-2 examples still resolve
`C:\Users\pante\nvptx_probe.ptx` by hardcoded path.

---

## 4. Gates

| gate | result |
|---|---|
| `make test` (never bare `bash tests/run_tests.sh`) | baseline **769/769** -> **774/774**, 0 failed |
| `make bootstrap` | `PASS: fixed point at 1866172 bytes` |
| byte-identity, x86_64 ir | `13c70804a997f908ca4016a7db327c6f` unchanged |
| byte-identity, x86_64 `--legacy` | `bd3d15f665a13f8a3b28de1c96ded224` unchanged |
| byte-identity, arm64 ir | `7507b0321fec3b5540641f64ccd3e30c` unchanged |
| byte-identity, arm64 `--legacy` | `15aa10aefa681b5eeb3cd062f38e9fbf` unchanged |
| `git status --short src/` | empty — **`src/` was never touched** |

Byte-identity was run against a copy of
`.worktrees/nvptx-slice0/.superpowers/sdd/2026-09-07-nvptx-slice0/frozen/`
taken into scratch (`nvptx_mlrc_base.mlr` md5
`0faf507ee51b998c92ed039315a71c72`); the frozen directory itself was not
written to.

### The suite rows

Four rows changed meaning, five are new, none were deleted.

```
  cuda_shim_pe_exports_resolved: PASS (15/15 entry points in the image)
  cuda_shim_elf_exports_resolved: PASS (15/15 entry points in the image)              NEW
  cuda_shim_elf_links_libc_dl: PASS (DT_NEEDED libc.so.6; dlopen/dlsym/dlerror in the image)  NEW
  cuda_shim_arch_guard_names_its_reason: PASS (4/4 refusal strings in the arm64 image) NEW
  cuda_shim_elf_reaches_libcuda: PASS (x86-64, no driver: arch guard passed, dlopen named libcuda.so.1)
  cuda_call_ptr_win64_is_call_ptr_off_pe: PASS (11-arg indirect call, byte-identical ELF, value 506)  NEW
  exe_path_finds_own_binary: PASS (own path, appended sidecar, 4/4 marker cases)      NEW
  cuda_launch_exercise_elf_reaches_libcuda: PASS (...)
  nvptx_add_smoke_elf_reaches_libcuda: PASS (...)
  nvptx_add_smoke_sidecar_is_golden: PASS (...; sidecar, launcher source and imported std modules all match the hardware pin)
  nvptx_golden_exec_elf_reaches_libcuda: PASS (...)
  nvptx_golden_exec_runs_the_goldens: PASS (...; blocks, launcher source and imported std modules match the hardware pin)
```

**`cuda_shim_refuses_non_windows` and its three siblings became false, and were
rethought rather than deleted.** They built each nvptx example as an ELF, ran
it, and required `"Windows / x86-64 only"`. Deleting them would have left the
Linux path with no *executed* gate. They are replaced one for one by
`cuda_elf_row`, which runs the same binary and asserts what is now true, with
three host-dependent branches — all real checks, and the PASS line says which
one ran:

- **arm64 runner** — the arch guard's *refuse* decision, **executed**. The only
  place in the suite that can run it.
- **x86-64, no driver** (this dev box) — the arch guard must *pass* (a refusal
  here means the accept-set is wrong) and the failure must come from the
  loader, naming `libcuda.so.1` and carrying `dlerror`'s own text.
- **x86-64 with a driver** — `dlopen` must succeed; neither the arch refusal
  nor the load diagnostic may appear.

### 4.1 `cuda_call_ptr_win64_is_call_ptr_off_pe`

The row the empty call seam rests on. One source compiled twice for x86-64 ELF
with nothing different but the builtin name, requiring **byte-identical
binaries** *and* the right answer from running one. Eleven arguments on
purpose: six in registers and five spilled is the half of the lowering the two
ABIs disagree about most.

---

## 5. How every new gate was proven able to fail

All perturbations were applied in a **git-free scratch copy** — `cp -a`, then
`rm -rf .git` inside it, then `git status` confirmed
`fatal: not a git repository` (in a worktree `.git` is a pointer file, so a
naive copy would have hit the real worktree). Each perturbation changed an
**input**, never gate logic. Full `make test` per run, 13 s each.

| # | perturbation (input) | result |
|---|---|---|
| P1 | `_cu_name()` returns `"cuMemFreeZ_v2"` | `cuda_shim_pe_exports_resolved` **and** `cuda_shim_elf_exports_resolved` -> `found=14/15 missing: cuMemFree_v2` |
| P2 | `@dynamic extern fn dlerror` renamed to `dlerrorZ` | `cuda_shim_elf_links_libc_dl` -> `names=2/3 missing: dlerror`; all four `*_elf_reaches_libcuda` rows red too (`run rc=127`) |
| P3 | refusal line reworded `2 = arm64 Linux` -> `2 = aarch64 Linux` | `cuda_shim_arch_guard_names_its_reason` -> `found=3/4 missing: [2 = arm64 Linux]` |
| P4 | `cuda_supported()` accept-set shrunk to `{3}` | all four `*_elf_reaches_libcuda` rows red: `out='[cuda] std/cuda.mlr supports x86-64 Windows and x86-64 Linux only; this build's get_arch_id() is 1'` |
| P5 | `src/ir.mlr`: `ir_win64_abi_active()` -> `return 1` | `cuda_call_ptr_win64_is_call_ptr_off_pe` -> `identical=0 value='104' want 506` — **the silent wrong answer the row exists to catch** (and three pre-existing ABI rows went red alongside it) |
| P6a | `readlink("/proc/self/cwd")` instead of `/proc/self/exe` | `exe_path_finds_own_binary` -> `path='.../perturb' want='/tmp/exe_path_probe_...'` |
| P6b | `sidecar_has_marker` never rejects on mismatch | -> `markers='MARKER-FALSE-POSITIVE'` |
| P6c | `sidecar_has_marker` length guard removed | -> `markers='MARKER-IGNORED-THE-LENGTH'` |
| P6d | `exe_sidecar_path` writes `'A'` instead of the suffix byte | -> `sidecar='...probe_3392863AAAA'` |
| P8 | marker compare stops one byte early | -> `markers='MARKER-NEAR-MISS-ACCEPTED'` |
| P7 | one comment line appended to `std/exe_path.mlr` | both manifest rows red: `imports: std/exe_path.mlr(md5 b2318c... != pinned 80a453...)` |

### Two of my own gates were vacuous, and the perturbations found them

Worth recording, because both would have shipped looking green:

1. **The marker false-positive case could not fail.** It passed a 24-byte
   buffer against a 25-byte marker, so the *length* guard rejected it before a
   single byte was compared — it stayed green with `sidecar_has_marker`
   perturbed to never reject on mismatch (P6b, first attempt). Reshaped to a
   35-byte buffer; now red.
2. **The short-buffer case could not fail either.** With the length guard
   removed it read off the end of a 6-byte literal, that mismatched by luck,
   and the case stayed green (P6c, first attempt). Reshaped so the buffer *is*
   the full marker and only the declared **length** is short: the guard becomes
   the only thing that can reject, and P6c is now deterministic.

I also sharpened the near-miss case to differ only in the marker's **last**
byte, so an off-by-one in the compare is caught (P8); differing earlier
survived it.

---

## 6. What was re-seeded in the manifest, and from which run

`tests/golden/nvptx_hw_validated.md5`. **Only the four `source_*` lines moved.**
The device-side hashes did not: the PTX is byte-identical to before this branch
(`sidecar_nvptx_add_f32 = ebdf38e25e390ce3da9034787e20835e`, still `cmp`-equal
to `tests/golden/nvptx_add_f32.ptx`), and all five `block_*` hashes still match
— neither new `std` module contains a `@kernel`, so the emitter's output is
untouched.

```
source_nvptx_add_smoke   84a7d7c898b1914bd7598c6d8fc0e8b7   (was d265dc3c...)
source_nvptx_golden_exec 70805d9eecc6025d5f13db23926b2724   (was 66d14b73...)
source_std_cuda          1f809b0ce3c9a01dd19aa1bc05abf857   NEW
source_std_exe_path      d30c188de57e97d8c44bc3675a286cbb   NEW
```

**Seeded from the runs in 3.1 and 3.2, both of which were performed after the
last `.mlr` edit on this branch and before this file was written.** Each hash
is recorded against both platforms, in per-platform blocks inside the manifest.

### The hole the refactor opened, and closing it

The manifest hashes the launcher **sources** because their host half decides
what is actually observed. My refactor moved part of that host half out of
`examples/` and into `std/` — `std/exe_path.mlr` now finds the sidecar and
validates its marker; `std/cuda.mlr` picks the library and the resolver. **An
edit to either would have changed what runs on the GPU while every pinned byte
stayed put.** Both are hashed now (`cuda_support_sources_drift`), checked by
both manifest rows, and P7 demonstrates it.

The manifest also gained a deliberately **empty native-Linux block**, so a
future run is four lines to fill in rather than a re-seed — an unmodified
checkout must reproduce exactly these hashes.

---

## 7. The native-Linux procedure

Two artifacts, cross-linked from `README.md` and `docs/CUDA_API.md`:

- **`scripts/cuda_linux_gate.sh`** — one command. Host checks (`uname -m`,
  `ldconfig -p | grep libcuda.so.1`, `nvidia-smi`), `make build`, both
  launchers, `cmp` of the sidecar against the golden, then both runs. `set -e`
  is what makes it a gate rather than a transcript. Detects WSL2 on three
  signals and prints a different closing paragraph there (3.3). Verified end
  to end on WSL2 and verified to fail correctly on this driverless AMD box.
- **`docs/CUDA_LINUX_PROCEDURE.md`** — the write-up: prerequisites (and *why*
  `libcuda.so.1` comes from the kernel-mode driver package, not the toolkit),
  the exact expected output of both launchers, what to update after a green run
  (**and that the hashes must not be re-seeded**), and a troubleshooting table
  keyed on the actual diagnostic strings.

Two facts a native run will want, both verified here: the emitted PTX declares
`.target sm_120`, and the sidecar is found by **appending** `.ptx` to the
running image's own path — so the two files must travel together.

---

## 8. Documentation

- **`README.md`** — the OS-portability table row now reads
  `shipped; validated under WSL2, native Linux unrun`, with a paragraph
  saying the caveat is about *evidence, not code*. The NVIDIA section gained a
  three-row validated-where table (Windows native OK / WSL2 OK / native Linux
  **not run**), the dual-platform description, and both build command forms.
- **`docs/CUDA_API.md`** — the Platform section is rewritten: the arch table,
  the three-function resolve split, the refused-target list with reasons, and a
  full explanation of why the **call** needs no seam plus the warning never to
  weaken a call site to `call_ptr` on PE. The worked-example section carries
  the same three-row table and the WSL2 caveat as a blockquote.
- The four `.mlr` file headers that claimed Windows-only were corrected. The
  two Tier-2 examples are still Windows-only **because of their hardcoded PTX
  path**, not because of `std/cuda.mlr`, and now say so.

---

## 9. Still unproven, and other honesty

1. **Native Linux.** The whole point of section 7. WSL2 is a passthrough shim;
   nothing here is evidence about a native kernel-mode driver.
2. **arm64 Linux is refused, not broken.** `dlopen`, `dlsym` and the indirect
   call are all live on that slice; the refusal is a policy about untested
   ground. Removing it is likely a one-line change and must not be made without
   a run.
3. **`cuda_shim_arch_guard_names_its_reason` inspects, it does not execute.** It
   greps an arm64 image for the refusal text. It proves the message survives;
   it does **not** prove the guard fires on that slice. That is covered on an
   arm64 runner (via `cuda_elf_row`) and by P4, and the row's comment says so.
4. **`cuda_elf_row` is host-dependent by construction.** Only the
   "x86-64, no driver" branch has ever executed here. The other two are written
   and unexercised.
5. **The GPU-side coverage is unchanged** — same PTX, same goldens, same
   `.target sm_120`. This branch widened *where* the launchers run, not *what*
   they observe.
6. **`make test` emits `mlrc: registered N @dynamic symbol(s)` on stdout** for
   any build importing these modules. Pre-existing behaviour (`std/hip.mlr`
   does the same) and harmless — every suite row redirects — but it is new
   noise on the two nvptx launchers' builds.
7. **The build is clean of new warnings.** My first `std/exe_path.mlr` had a
   `return 0` after `exit(1)`, which earned an
   `unreachable code after return/break/exit` warning on *every* build of every
   program importing it. Removed; falling off the end of that `u64` function is
   accepted by the front end and unreachable in fact.
8. **Forbidden toolchain: none used.** No hipcc, ROCm, HIP, clang, C or Rust.
   MLRift compiled MLRift throughout, including the self-host on WSL2 in 3.3.
