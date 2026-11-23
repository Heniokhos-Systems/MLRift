# Changelog

All notable changes to `mlrc` are documented in this file.

## Unreleased

### Fixed

- **`atomic_store` changed the variable it stored (#102, x86_64).** The IR
  backend lowered it to `lock xchg [ptr], val`, and `xchg` swaps: the old memory
  word landed in the value's own register, so code that used the value after the
  call read what had been in memory before. It is now `xchg` through a scratch
  register -- still sequentially consistent, value untouched.
- **`atomic_add` changed its delta operand (#101, x86_64).** `lock xadd` returned
  the old value in the delta's own register (`v = 6; old = atomic_add(p, v);
  v * 100 + old` was 4040, not 640). `atomic_sub` was safe; both now share one
  lowering through a scratch register.
- **`atomic_cas` through a spilled pointer swapped at a wild address (#351,
  x86_64).** A pointer not held in a register was reloaded into rax and then
  overwritten by the expected value (register pressure, or a static's address
  hoisted out of a CAS loop) -- a crash. arm64 and `--legacy` were correct.
- **arm64 `atomic_cas` with operands in far stack slots reported failure.** A
  desired value in a spill slot more than 32 KiB up was reloaded through x11,
  which already held the expected value, so the compare ran against an address.
  Mirror of KernRift F1, as is the x86_64 and arm64 scratch-register cleanup in
  the same change.
- **`fn f() -> f32 { return 1.5f }` no longer fails type checking.** Sema
  reported every float literal as `f64` regardless of the `f` suffix, so the
  return-kind check saw f32-declared against f64-actual and rejected it —
  while the identical literal bound to an `f32` local first passed, because
  there the local's declared kind was consulted. The `f` suffix now types the
  literal as `f32`, matching what the IR already does (it lowers a suffixed
  literal with an explicit `IR_F64TOF32`).
  - Because sema checks every function in an imported file whether or not it
    is called, the four bare `return 0.0f` statements in
    `gguf_meta_array_f32_get` made **all 26 examples that import
    `std/gguf.mlr` fail to build** — including `qwen36_4b_generate`,
    `llama3_3b_generate` and `tokenizer_gguf_smoke`. Those now compile, as do
    16 further examples (the `bp_wzma_*` family) that returned f32 literals
    directly.
  - `gguf_meta_array_f32_get` also now routes its miss value through an `f32`
    local, matching the rest of that file, so it still builds on older
    compilers.
  - As a consequence the check now also fires on the reverse mismatch,
    `fn f() -> f64 { return 1.5f }`, which previously compiled and was a
    silent miscompile: the callee left f32 bits in `xmm0` and a non-inlined
    caller read them as `f64` (returned `0.0` for `1.5f`).

### Breaking

- **CLI flag values (`--arch=`, `--emit=`, `--target=`, `--target-arch=`) now
  match exactly instead of by prefix.** Previously `str_starts_with` accepted
  any value beginning with a known spelling, so e.g. `--arch=arm64BANANA` or
  `--target-arch=gfx1100BANANA` silently built for the intended target instead
  of erroring. Every accepted value is now checked with `str_eq_full` against
  an explicit list of arms, with a hard error for anything else.
  - **`--arch=riscv64` is now a hard error**, with a message pointing at
    `--arch=riscv32`: this compiler targets RV32, and previously the prefix
    match let `riscv64` silently compile as RV32 with no indication that
    64-bit support wasn't actually being used.
  - **Bare `--arch=riscv` is gone.** It happened to work before only because
    it is a prefix of `riscv32`; there is no longer a partial-name arm to
    catch it.
  - **`--target=` no longer accepts the emit-style suffixed aliases**, e.g.
    `--target=linux-x86_64`. Those spellings previously worked by accident
    because `--target=linux` was prefix-matched; `--target=` now has its own
    exact arm list, disjoint from `--emit=`'s.
  - **All 24 `--emit=` aliases are preserved exactly as before**
    (`elf`, `elf-arm64`, `elf-x86_64`, `elfexe`, `linux`, `linux-x86_64`,
    `linux-arm64`, `linux-x86-64`, `macho`, `mac`, `macos`, `mac-x64`,
    `mac-arm64`, `darwin`, `windows`, `windows-x64`, `windows-arm64`, `win`,
    `win-x64`, `win-arm64`, `pe`, `obj`, `android`, `asm`) — this change is
    about rejecting garbage suffixes, not about narrowing the alias surface.

## v1.1.0 — 2026-07-30

The first release since v1.0.1 (May 2026), covering 342 commits. It brings MCU
targets, an int8 neural-network layer, a large codegen and register-allocation
overhaul, and several correctness fixes — two of which produce wrong results
rather than crashes.

> **Anyone who compiled for ARM64 with v1.0.x should upgrade and recompile.**
> Those releases silently miscompile 32-bit rotations on ARM64. Rotations are the
> core primitive of SHA-2, MD5, ChaCha, most PRNGs and many checksums, so the
> visible symptom is *wrong output*, not a crash. x86_64 was unaffected.

### Correctness

- **ARM64 `IR_ROR` miscompile fixed.** Unhandled opcodes now loud-fail instead of
  emitting nothing, which is how this shipped broken in the first place.
- **Saturating `f64` → integer conversion on x86_64**, matching ARM64 and
  WebAssembly. Out-of-range and NaN conversions previously diverged between
  architectures: x86 returned the `INT64_MIN` sentinel where ARM64 saturated, and
  NaN became `INT64_MIN` on x86 but `0` on ARM64. Both now saturate, NaN → 0.
- **A variable's signedness comes from its declaration, not its inferred value**,
  and signed return types are no longer lost at call sites (which selected
  `SHR`/`DIV`/`MOD` where `SAR`/`SDIV`/`SMOD` were required).
- **Method `self` is by-reference** — writes through `self` now persist. Struct
  arguments are passed by value for all lvalue forms, not only plain identifiers.
- **All 26 remaining raw ARM64 branch-displacement sites are range-checked.** An
  out-of-range branch now fails loudly instead of silently truncating into a
  wrong target.
- Register allocation: one spill slot per vreg (the previous mapping could
  underflow), and a coalesce is judged against the merged node's colour ceiling
  rather than the whole register file.
- Growable DCE, function, import, srcmap and fixup tables — several fixed-size
  caps could be overrun by large inputs. ELF image buffers are now sized from the
  computed layout instead of a fixed cap.
- Loud failure on struct field/size overflow and on unhandled x86_64 opcodes.
- **The standard library now resolves for installed users.** `mlrc` searched
  `/usr/local/share/kernrift/`, `/usr/share/kernrift/` and
  `$HOME/.local/share/kernrift/` — never renamed after the fork — while
  `install.sh` writes the stdlib to `$HOME/.local/share/mlrift/std`. No
  `import "std/..."` could resolve from an OS-level install on Linux or macOS.
- **An import that cannot be opened now aborts the build.** It previously
  printed an error but continued, so a file whose missing module happened not
  to break the parse produced a binary and exit 0 — a green build and a
  silently wrong artifact. This is what kept the stdlib path bug hidden.
- **Windows stdlib imports never resolved.** A search path must be the parent
  of `std\`, since imports are written `import "std/io.mlr"` and the path is
  concatenated verbatim; registering `<exe_dir>..\std\` produced
  `...\std\std/io.mlr`, which never opens.
- **Homebrew prefixes are now searched** — `/opt/homebrew` (Apple Silicon) and
  `/home/linuxbrew/.linuxbrew`. Neither is an FHS path, so `brew install` put
  the stdlib where `mlrc` never looked.
- **The 255-character path cliff is gone.** The seen-set and search-path tables
  used fixed 256-byte slots: longer paths were truncated, so a module imported
  from two files was appended twice (`redefinition of function`), and the
  search-path table had no length guard on its copy and no count guard at all.
  Both now store pointers to exact-size copies.

### Performance

Register allocation and codegen were overhauled across every backend:

- **x86_64**: XMM register class (f64 values live in `xmm2`–`xmm15`) and a wide
  12-colour integer file (`rsi`/`rdi`/`r8`–`r11` join as colours 6–11).
- **ARM64**: f64 register class (`d8`–`d15`), a wide 23-colour integer file,
  a partial callee-save frame that saves only the colours actually used, CMP+B.cond
  fusion, and shifted-index addressing on loads and stores
  (`ldr Xd, [Xbase, Xidx, LSL #3]`).
- **Shared IR**: pow2 multiply strength reduction (`IR_SHL_IMM`), and loop
  back-edge copies are staged through temporaries only when they actually conflict.
- **Xtensa/RISC-V**: 9 register colours instead of 4 (leaf functions first, then
  functions that make calls), and ADD/SUB immediate fusion extended to both
  32-bit backends.

Measured on a Cortex-A72 (Raspberry Pi 400), best-of-9: `matmul` 83 → 56 ms,
`sha256` 959 → 947 ms.

Compiler throughput also improved substantially: **self-compile 2131 → 385 ms**
(5.5x), and fat-binary self-compile peak memory **1.16 GB → 86 MB** after fixing
leaked per-call and per-slice arenas.

### New targets

- **ESP32 / Xtensa LX6** via `--target=esp32`, emitting a bootable esp-image.
  `--model <file>` appends a blob as a DRAM segment at `0x3FFB0000`.
- **RISC-V 32** freestanding images.
- Taking the ESP32 off its 40 MHz crystal onto the PLL is worth **6.0x** on its own.

### Neural networks

- `std/nn_int8.mlr` — an int8 quantized kernel library.
- `std/nn_model.mlr` — a flat KRNN model container and layer walker.
- On real silicon (YuNet 96px, ESP32 @240 MHz), the accumulated register
  allocation, accessor and immediate-fusion work is **1.898x** end to end
  (4.583 s → 2.472 s), with all 3025 output values byte-identical to the
  original baseline at every stage.
- Host, Xtensa and RISC-V32 outputs are byte-identical to the Python reference.

### GPU

- AMDGPU/HIP host-side ops, kernel launch, and a range-checked SOPP branch encoder.
- Grouped-GEMM register-blocked (2x2) variant.

### Tooling and packaging

- A **VS Code extension** (`editors/vscode`): syntax highlighting, live
  diagnostics, and IntelliSense for `.mlr`.
- Packaging manifests and a release workflow — v1.0.1 shipped with no binary
  assets attached, so the documented `install.sh` one-liner could not work.
- Repository references corrected to `Heniokhos-Systems/MLRift`.
- `mlr --help` no longer claims "BCJ+LZ4-compressed, 7 platform slices"; the fat
  binary is BCJ+LZ-Rift-compressed with 8 slices.

---

## v1.0.1 — 2026-05-17

## v1.0.0 — 2026-05-11

Initial public releases. See the git history for details.
