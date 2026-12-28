# Confirming the CUDA path on native Linux

MLRift's NVIDIA runtime (`std/cuda.mlr`) has been validated on **native
Windows** and on **Ubuntu 24.04 under WSL2**. WSL2 is a real Driver API on a
real GPU, and it exercises the whole Linux code path — `dlopen`, `dlsym`, the
SysV indirect call, `/proc/self/exe` sidecar discovery, the JIT, the launch —
but its `libcuda.so.1` is a **passthrough shim over the Windows kernel-mode
driver**. It is not evidence about a native Linux driver.

This page closes that gap. It is a confirmation, not a re-derivation: on a
booted Linux box with an NVIDIA driver it should take about five minutes, and
every expected output is stated so a deviation is obvious.

Everything here runs from a plain checkout. **No CUDA toolkit is needed** — no
`nvcc`, no `ptxas`, no headers, no `libcudart`. No ROCm, no clang, no C
compiler either: MLRift compiles MLRift.

---

## 0. What the machine has to have

```sh
uname -m                              # expect: x86_64
ldconfig -p | grep libcuda.so.1       # expect: at least one line
nvidia-smi --query-gpu=name,driver_version --format=csv,noheader
```

`libcuda.so.1` comes from the **kernel-mode driver package**
(`nvidia-driver-<ver>` on Debian/Ubuntu, `nvidia-utils` on Arch), not from the
CUDA toolkit. If `ldconfig` does not list it, nothing below will work and the
launcher will say so by name.

The GPU must be at least **sm_120-capable, or the PTX must be retargeted** —
the emitted sidecar declares `.target sm_120`. On an older card the driver's
JIT rejects the image and prints its own compile log, which is a clear failure,
not a silent one.

`x86_64` is required: `std/cuda.mlr` refuses arm64 Linux by name. That refusal
is partly policy about untested ground and partly a hard blocker today — the
compiler refuses arm64 builds of any program that uses `@dynamic extern`
(#770; before that it silently wrote an x86-64 ELF), so the binary could not be
produced even if the refusal were deleted. See the "Refused targets" section of
[`CUDA_API.md`](CUDA_API.md); the suite row
`cuda_shim_arch_guard_text_and_known_arm64_defect` lists every place this claim
is written down in its failure text and goes red the day an arm64 image is
produced again.

**A live X/Wayland session is not needed.** Nothing here opens a display; the
Driver API talks to the driver directly. A headless box or a USB-boot console
is fine.

---

## 1. Build the compiler, then the seven launchers

```sh
cd /path/to/MLRift
make build                                     # self-hosts build/mlrc

./build/mlrc --arch=x86_64 --target=nvptx \
    examples/nvptx_add_smoke.mlr    -o /tmp/nvptx_add_smoke
./build/mlrc --arch=x86_64 --target=nvptx \
    examples/nvptx_golden_exec.mlr  -o /tmp/nvptx_golden_exec
./build/mlrc --arch=x86_64 --target=nvptx \
    examples/nvptx_stage1_exec.mlr  -o /tmp/nvptx_stage1_exec
./build/mlrc --arch=x86_64 --target=nvptx \
    examples/nvptx_stage1_silu_mul_exec.mlr -o /tmp/nvptx_stage1_silu_mul_exec
./build/mlrc --arch=x86_64 --target=nvptx \
    examples/nvptx_stage2_norm_exec.mlr   -o /tmp/nvptx_stage2_norm_exec
./build/mlrc --arch=x86_64 --target=nvptx \
    examples/nvptx_stage2_n128_exec.mlr   -o /tmp/nvptx_stage2_n128_exec
./build/mlrc --arch=x86_64 --target=nvptx \
    examples/nvptx_stage2_qknorm_exec.mlr -o /tmp/nvptx_stage2_qknorm_exec
```

Each build prints a line like

```
wrote /tmp/nvptx_add_smoke.ptx (nvptx module)
```

Note the **`.ptx` is appended to `-o`**, not substituted for an extension, and
the launcher finds it by appending `.ptx` to its own `/proc/self/exe`. Each
binary and its sidecar must stay side by side. If you copy a binary somewhere,
copy its sidecar too.

Confirm the emitted PTX is the same bytes the goldens pin — this is what makes
a green run below say something about the checked-in fixtures rather than only
about this build:

```sh
LC_ALL=C cmp /tmp/nvptx_add_smoke.ptx tests/golden/nvptx_add_f32.ptx \
    && echo "sidecar == golden"
```

Expected: `sidecar == golden`, and nothing else.

---

## 2. Run the gate

```sh
/tmp/nvptx_add_smoke;   echo "EXITCODE=$?"
/tmp/nvptx_golden_exec; echo "EXITCODE=$?"
/tmp/nvptx_stage1_exec; echo "EXITCODE=$?"
/tmp/nvptx_stage1_silu_mul_exec; echo "EXITCODE=$?"
/tmp/nvptx_stage2_norm_exec;   echo "EXITCODE=$?"
/tmp/nvptx_stage2_n128_exec;   echo "EXITCODE=$?"
/tmp/nvptx_stage2_qknorm_exec; echo "EXITCODE=$?"
```

Expected output, exactly:

```
[smoke] sidecar: /tmp/nvptx_add_smoke.ptx
NVPTX ADD: GREEN (65535/65535 bit-identical)
EXITCODE=0
```

```
[gexec] sidecar: /tmp/nvptx_golden_exec.ptx
  int_ops_u64   : PASS (1000/1000 bit-identical, 24 canary lanes intact)
  int_ops_probe : PASS (1000/1000 bit-identical, 24 canary lanes intact)
    (probe doubled 334 of 1000 lanes — a constant partition here would mean the chain is unobserved)
  f32_ops       : PASS (1000/1000 bit-identical, 24 canary lanes intact)
  fill_a        : PASS (1000/1000 bit-identical, 24 canary lanes intact)
  fill_b@128    : PASS (1000/1000 bit-identical, 24 canary lanes intact)
  nested_nontail: PASS (1000/1000 bit-identical, 24 canary lanes intact)
  nested@n=4    : PASS (1000/1000 bit-identical, 24 canary lanes intact)
  float_semantics: PASS (1016 lanes x 4 outputs: 4056 bitwise, 8 NaN by NaN-ness; 8 canary lanes intact)
    (FMA discriminator: 8 of 8 lanes o0 = 0x00000000, i.e. not contracted on this driver)
  fs_lane2_flip : PASS (1016 lanes x 4 outputs: 4056 bitwise, 8 NaN by NaN-ness; 8 canary lanes intact)
    (lane 2, a = 1.5 -> -1.5: all 4 outputs and all 4 references changed)
NVPTX GOLDEN EXEC: GREEN (9/9 checks; 15112 lanes bitwise, 16 NaN lanes by NaN-ness)
EXITCODE=0
```

```
[s1exec] sidecar: /tmp/nvptx_stage1_exec.ptx
  extract_k_qwen3_f32 base: PASS (4096 elements: 4096 bitwise, 0 NaN by NaN-ness; 1024 unwritten elements intact)
  extract_k_qwen3_f32 flip: PASS (4096 elements: 4096 bitwise, 0 NaN by NaN-ness; 1024 unwritten elements intact)
  unlock-proof extract_k_qwen3_f32: 1/1 input buffers change the output
  extract_k_qwen3_f32_speck4 base: PASS (4096 elements: 4096 bitwise, 0 NaN by NaN-ness; 1024 unwritten elements intact)
  extract_k_qwen3_f32_speck4 flip: PASS (4096 elements: 4096 bitwise, 0 NaN by NaN-ness; 1024 unwritten elements intact)
  unlock-proof extract_k_qwen3_f32_speck4: 1/1 input buffers change the output
  extract_q_qwen3_f32 base: PASS (7168 elements: 7168 bitwise, 0 NaN by NaN-ness; 1024 unwritten elements intact)
  extract_q_qwen3_f32 flip: PASS (7168 elements: 7168 bitwise, 0 NaN by NaN-ness; 1024 unwritten elements intact)
  unlock-proof extract_q_qwen3_f32: 1/1 input buffers change the output
  insert_k_qwen3_f32 base: PASS (197632 elements: 197632 bitwise, 0 NaN by NaN-ness; 194560 unwritten elements intact)
  insert_k_qwen3_f32 flip: PASS (197632 elements: 197632 bitwise, 0 NaN by NaN-ness; 194560 unwritten elements intact)
  unlock-proof insert_k_qwen3_f32: 1/1 input buffers change the output
  insert_k_qwen3_f32_speck4 base: PASS (4096 elements: 4096 bitwise, 0 NaN by NaN-ness; 1024 unwritten elements intact)
  insert_k_qwen3_f32_speck4 flip: PASS (4096 elements: 4096 bitwise, 0 NaN by NaN-ness; 1024 unwritten elements intact)
  unlock-proof insert_k_qwen3_f32_speck4: 1/1 input buffers change the output
  qkv_split_f32_14b K base: PASS (2048 elements: 2048 bitwise, 0 NaN by NaN-ness; 1024 unwritten elements intact)
  qkv_split_f32_14b V base: PASS (2048 elements: 2048 bitwise, 0 NaN by NaN-ness; 1024 unwritten elements intact)
  qkv_split_f32_14b K flip: PASS (2048 elements: 2048 bitwise, 0 NaN by NaN-ness; 1024 unwritten elements intact)
  qkv_split_f32_14b V flip: PASS (2048 elements: 2048 bitwise, 0 NaN by NaN-ness; 1024 unwritten elements intact)
  unlock-proof qkv_split_f32_14b: 1/1 input buffers change the output
  rope_qwen3_f32 base: PASS (2048 elements: 1974 bitwise, 74 NaN by NaN-ness; 1024 unwritten elements intact)
  rope_qwen3_f32 m=7: PASS (2048 elements: 1983 bitwise, 65 NaN by NaN-ness; 1152 unwritten elements intact)
  rope_qwen3_f32 flip in: PASS (2048 elements: 1974 bitwise, 74 NaN by NaN-ness; 1024 unwritten elements intact)
  rope_qwen3_f32 flip cos: PASS (2048 elements: 1974 bitwise, 74 NaN by NaN-ness; 1024 unwritten elements intact)
  rope_qwen3_f32 flip sin: PASS (2048 elements: 1974 bitwise, 74 NaN by NaN-ness; 1024 unwritten elements intact)
  unlock-proof rope_qwen3_f32: 3/3 input buffers change the output
  relu base: PASS (2024 elements: 2024 bitwise, 0 NaN by NaN-ness; 1024 unwritten elements intact)
  relu flip: PASS (2024 elements: 2024 bitwise, 0 NaN by NaN-ness; 1024 unwritten elements intact)
  unlock-proof relu: 1/1 input buffers change the output
  silu_f32 base: PASS (101590 elements: 101588 bitwise, 2 NaN by NaN-ness; 1024 unwritten elements intact)
  silu_f32 flip: PASS (101590 elements: 101588 bitwise, 2 NaN by NaN-ness; 1024 unwritten elements intact)
  unlock-proof silu_f32: 1/1 input buffers change the output
  silu_mul_f32_batched base: PASS (37888 elements: 37886 bitwise, 2 NaN by NaN-ness; 1888 unwritten elements intact)
  silu_mul_f32_batched flip gate: PASS (37888 elements: 37886 bitwise, 2 NaN by NaN-ness; 1888 unwritten elements intact)
  silu_mul_f32_batched flip up: PASS (37888 elements: 37886 bitwise, 2 NaN by NaN-ness; 1888 unwritten elements intact)
  unlock-proof silu_mul_f32_batched: 2/2 input buffers change the output
  exp_f32_fixture base: PASS (109782 elements: 109780 bitwise, 2 NaN by NaN-ness; 1024 unwritten elements intact)
  exp_f32_fixture flip: PASS (109782 elements: 109780 bitwise, 2 NaN by NaN-ness; 1024 unwritten elements intact)
  unlock-proof exp_f32_fixture: 1/1 input buffers change the output
  (device memory: 3550464 bytes allocated in total, freed after each kernel)
NVPTX STAGE1 EXEC: GREEN (10/10 kernels + exp fixture; 992689 lanes bitwise, 375 NaN lanes by NaN-ness; all canaries intact; all input buffers load-bearing)
EXITCODE=0
```

```
[s1smexec] sidecar: /tmp/nvptx_stage1_silu_mul_exec.ptx
  silu_mul_f32 base: PASS (101590 elements: 101588 bitwise, 2 NaN by NaN-ness; 1024 unwritten elements intact)
  silu_mul_f32 flip gate: PASS (101590 elements: 101588 bitwise, 2 NaN by NaN-ness; 1024 unwritten elements intact)
  silu_mul_f32 flip up: PASS (101590 elements: 101588 bitwise, 2 NaN by NaN-ness; 1024 unwritten elements intact)
  unlock-proof silu_mul_f32: 2/2 input buffers change the output
  (device memory: 1219080 bytes allocated in total, freed after the kernel)
NVPTX STAGE1 SILU_MUL EXEC: GREEN (1/1 kernels; 304764 lanes bitwise, 6 NaN lanes by NaN-ness; all canaries intact; all input buffers load-bearing)
EXITCODE=0
```

The sidecar line will name wherever you put the binaries. Everything else is
byte-for-byte what Windows and WSL2 printed.

The three stage-2 launchers print one `PASS` line per whole-buffer comparison
(41, 37 and 4 of them), one `unlock-proof` line per unit and one
`N comparisons (declared N)` line per unit, which is a hundred lines of detail
rather than a transcript worth reproducing here. Those per-unit lines come out of
the launchers themselves and nothing pins them -- they are not in this document,
no test row matches them and `tests/golden/nvptx_hw_validated.md5` holds hashes of
the launcher sources and their PTX, not of their output. The only output this
procedure pins is the totals lines named next and the three verdict lines below.
Each launcher prints its own totals, which must read: `41 run, 41 declared by the
11 units` and `1363208 bytes` of device memory for the norm launcher, `37 run, 37
declared by the 6 units` and `253952 bytes` for n128, `4 run, 4 declared by the 1
unit` and `15872 bytes` for qknorm. What matters is the last three lines, which
must appear exactly:

```
NVPTX STAGE2 NORM EXEC: GREEN (5/5 kernels at 7 width runs + 3 fixtures; 452995 lanes bitwise, 0 NaN lanes; all canaries intact; all inputs load-bearing)
EXITCODE=0
```

```
NVPTX STAGE2 N128 EXEC: GREEN (5/5 kernels + the out-of-range staging fixture; 109696 lanes bitwise, 0 NaN lanes; all canaries intact; all inputs load-bearing)
EXITCODE=0
```

```
NVPTX STAGE2 QKNORM EXEC: GREEN (1/1 kernel; 5632 lanes bitwise, 0 NaN lanes; all canaries intact; all inputs load-bearing)
EXITCODE=0
```

**`0 NaN lanes` is part of the claim, not a footnote.** Almost every stage-2
reduce input comes from a generator whose values are finite, non-zero, non-NaN and
small enough that no partial sum of 1024 of them overflows; the two that come from
elsewhere are `-inf` (the max composer's identity, and every lane the causal mask
masks) and `+0.0` (one planted lane, and the dropped-lane perturbations). No
`-0.0` and no NaN ever reaches a max, and no two zeros are ever compared: that
keeps `max.f32`'s two unmeasured arms out of reach, and it says nothing about
whether a result is a NaN. What makes no f32 result a NaN is a separate chain — no
NaN operand enters any kernel, no partial sum overflows to an infinity, and every
causal row keeps at least one unmasked lane, so `max_x` is finite and a masked
lane's `xm = -inf - max_x` is never `-inf - (-inf)`. Every one of the 568323
compared lanes — 452995 + 109696 + 5632 — is therefore compared STRICTLY BITWISE,
and the `0 NaN lanes` in each verdict line above verifies that conclusion. The
launchers fail if the NaN-by-NaN-ness count is anything but 0 — the inherited NaN
rule is available and deliberately never used here.

The eleven faithful stage-2 kernels need three launchers because the eleven files
carry only six distinct kernel names (`rmsnorm_f32` appears three times) and
every kernel is also a host function, so no one file can hold two of a name.


`nvptx_stage1_exec` also runs `exp_f32_fixture`, a launcher-local kernel (not
from `examples/llm`) that compares `exp_f32` directly, because through `silu`
alone the lower clamp, small `exp` results and the NaN handling of the clamps
are invisible; its verdict says `10/10 kernels + exp fixture`.

The two stage-1 launchers together run all eleven faithful stage-1 kernels:
`silu_mul_f32` has its own launcher because its body calls the intrinsic
`silu_f32(g)`, and `examples/llm/silu_f32.mlr` names its kernel `silu_f32`, so
the host compiler cannot hold both in one file.

**There is no partial pass.** All seven programs exit non-zero and say why on
any mismatch: a wrong lane prints the index and the two f32 bit patterns, a
clobbered canary says the `gid < n` guard is missing, and a rejected PTX image
is printed together with the driver's own JIT compile log.

---

## 3. One command, if you would rather not read

Steps 0 through 2 are already a script:

```sh
./scripts/cuda_linux_gate.sh
```

It checks the host, self-hosts the compiler, builds the seven launchers,
compares the smoke launcher's sidecar against the golden, runs all seven, and
exits 0 only if all of that passed. `set -e` is what makes it a gate rather than a transcript: every
command in it exits non-zero on failure, so the closing line is only ever
reached after all of them succeeded.

**It checks the checkout against the manifest before anything else.** The
thirteen `source_*` hashes in `tests/golden/nvptx_hw_validated.md5` must match
`examples/nvptx_add_smoke.mlr`, `examples/nvptx_golden_exec.mlr`,
`examples/nvptx_golden_ref.mlr`, `examples/nvptx_stage1_exec.mlr`,
`examples/nvptx_stage1_silu_mul_exec.mlr`, `examples/nvptx_stage1_ref.mlr`,
`examples/nvptx_stage2_norm_exec.mlr`, `examples/nvptx_stage2_n128_exec.mlr`,
`examples/nvptx_stage2_qknorm_exec.mlr`, `examples/nvptx_stage2_ref.mlr`,
`std/cuda.mlr`, `std/exe_path.mlr` and `std/io.mlr`, or it stops with exit 1. Step 4 below
tells you to fill in the native block *without* re-seeding, and that is only
sound if the sources that ran are the sources those hashes describe — otherwise
a run on a locally modified tree gets recorded as validating bytes that never
executed.

**It detects WSL2 and refuses to claim native Linux there.** That is not
decoration: the first run of this script was under WSL2 and it printed
"NATIVE LINUX: both launchers GREEN" (there were two launchers then), a claim
it had no way to support. It now says WSL2 out loud at the top and at the
bottom, and prints the native line only when **none** of three independent
signals fires —
`/proc/sys/fs/binfmt_misc/WSLInterop`, `microsoft` in `/proc/version`, and
`/usr/lib/wsl/lib` — naming the ones that did. Any single signal is enough to
refuse; that asymmetry is deliberate, because the failure that matters is
calling WSL2 native, never the reverse.

---

## 4. What to do with a green run

A native-Linux green run is **new evidence**, so record it where the claims
live. Three files say "WSL2, native Linux unrun" today and all three should
change together:

1. `tests/golden/nvptx_hw_validated.md5` — add a native-Linux block beside the
   Windows and WSL2 ones, with the kernel version, the distro, the driver
   version and the seven GREEN lines. **Do not touch the hashes**: a native run
   from an unmodified checkout reproduces exactly the pinned bytes, and if it
   does not, the right response is to find out why, not to re-seed.
2. `docs/CUDA_API.md` — the "What has actually been run" table.
3. `README.md` — the runtime table row and the NVIDIA section's table.

If any hash *did* move, something in `examples/`, `std/cuda.mlr`,
`std/exe_path.mlr` or the emitter changed since the pin was written; the suite
rows `nvptx_add_smoke_sidecar_is_golden`, `nvptx_golden_exec_runs_the_goldens`,
`nvptx_stage1_exec_runs_the_goldens`,
`nvptx_stage1_silu_mul_exec_runs_the_goldens`,
`nvptx_stage2_norm_exec_runs_the_goldens`,
`nvptx_stage2_n128_exec_runs_the_goldens` and
`nvptx_stage2_qknorm_exec_runs_the_goldens` print both the value they computed
and the value they wanted.

---

## Troubleshooting

| Symptom | Meaning |
|---|---|
| `[cuda] could not load libcuda.so.1` + a `dlerror:` line | The kernel-mode driver is missing, or one of the library's own dependencies is. The `dlerror` text distinguishes the two. |
| `[cuda] std/cuda.mlr supports x86-64 Windows and x86-64 Linux only` | Not an x86-64 Linux build. The message prints `get_arch_id()` and what each value means. |
| `[exe_path] readlink("/proc/self/exe") failed or truncated the path` | Usually `/proc` is not mounted — a container or chroot built without it. `readlink` reports that as `-1`, which this message covers along with a path over 1024 bytes. |
| `[exe_path] readlink("/proc/self/exe") returned a zero-length path` | Should be unreachable. A missing `/proc` is `-1`, not 0, and lands in the row above. |
| `[smoke] no usable PTX beside this binary` | The `.ptx` sidecar is not next to the binary. It is found by appending `.ptx` to the image's own path. |
| `[smoke] the file beside this binary does not begin with // mlrc-nvptx-sidecar v1` | The sidecar is stale, hand-edited, or from another toolchain. Rebuild with `--target=nvptx`. |
| `[cuda] the driver's JIT REJECTED this PTX image` | The driver's own compile log is printed underneath. On a pre-Blackwell card the usual cause is `.target sm_120`. |
| `[cuda] cuInit failed: CUresult 100 (CUDA_ERROR_NO_DEVICE)` | The library loaded but the driver sees no GPU — a common shape when the module is not loaded (`lsmod \| grep nvidia`) or the card is bound to `vfio-pci`. |
