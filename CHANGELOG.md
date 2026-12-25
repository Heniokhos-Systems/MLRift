# Changelog

All notable changes to `mlrc` are documented in this file.

## Unreleased

### Added

- **`--target=amdgpu-native` compiles ordinary kernels, not only recognised
  ones.** The native AMD backend matched a kernel against a fixed set of
  shapes and refused everything else. `src/format_amdgpu_general.mlr` lowers
  the body as written for integer and `f64` kernels: up to 38 parameters,
  loads and stores, 64-bit integer arithmetic including `/` and `%`,
  correctly rounded `f64` division, `if`/`else`, `while`, `for a..b`,
  `break`, `continue`, `return`. Other kernels reach the recognisers as
  before. `tests/amdgpu_general/check.py` simulates the generated code and
  compares it with the CPU, without a GPU. A code object now holds up to 256
  kernels (was 32).
- **`--target=hip-amd` prints `&&`, `||`, unary `-` `!` `~` and `for a..b`**
  inside kernels; they used to come out as a C++ syntax error.

### Fixed

- **`--legacy` and `--emit=obj` build programs that use `win_load_library` /
  `win_get_proc_address` (#675).** Both legacy backends refused the two
  builtins anywhere in a program, even in an arm a constant OS test never
  takes. `--emit=obj` always goes through the legacy backends, so after the
  Windows sleep below every `--legacy` or `-c` build of a `std/time.mlr`
  importer failed. The legacy backends now do what the default backend does:
  the arguments are evaluated, in order; x86-64 Windows calls `LoadLibraryA` /
  `GetProcAddress` (the handle waits in a frame slot of its own while the
  name is evaluated, so names held in locals and nested calls work); every
  other target, Windows arm64 included, gets 0. A Windows COFF object
  (`--emit=obj --target=windows`) is accepted, but its import calls carry no
  relocation yet (#678), so such an object does not run. A `-c` build of a
  `std/io.mlr` importer (for example `examples/nvptx_add_smoke.mlr`) still
  fails, now with "undefined function 'str_cat'": `std/io.mlr` calls
  `str_cat` without importing `std/string.mlr`, and an object keeps every
  function (#680). Rows:
  `legacy_win_builtins_off_windows_{x86_64,arm64}`,
  `legacy_win_builtins_evaluate_args_{x86_64,arm64}`,
  `win_builtins_obj_off_windows_{x86_64,arm64}`,
  `win_builtins_coff_obj_windows_{x86_64,arm64}`,
  `legacy_win_builtins_pe_wine` (eight checks under Wine: literals, locals,
  nested calls), `legacy_win_builtins_arm64_pe_and_macho_build`,
  `legacy_win_builtins_arm64_lower_to_zero`, `legacy_win_builtins_fat_windows`,
  `legacy_win_builtins_user_extern_wins` and
  `time_monotonic_and_sleep_windows_wine_legacy`
  (`tests/fixtures/win_builtins_*.mlr`). The two rows that pinned the
  refusal, `win_load_library_legacy_refused_{x86_64,arm64}`, now build and run
  the same program as `win_load_library_legacy_builds_{x86_64,arm64}`.
  Counts 1010 -> 1024.
- **`std/time.mlr` sleeps on Windows (KernRift #643a).** On Windows the
  sleep made no call at all and returned at once (and before the #619
  mirror below, `time_now()` read a zeroed buffer). Windows x86_64 now calls
  kernel32's `Sleep(ms)`, looked up once through `win_load_library` /
  `win_get_proc_address` and called with `call_ptr_win64`; the request is
  rounded up to milliseconds and clamped to `0xFFFFFFFE` (`0xFFFFFFFF` is
  INFINITE), and the loop sleeps whatever an early wake-up left. Windows
  arm64, where `win_load_library` is a constant 0, busy-waits on
  `time_ns()`: the sleep lasts as long as asked but keeps a CPU core busy,
  and returns at once if the clock reads 0 (unwitnessed: no Windows arm64
  run). docs/getting-started.md says so. Rows: `time_ms_of_ns_{x86_64,arm64}`
  and `_windows_wine` (`tests/fixtures/time_ms_of_ns.mlr`, KernRift's
  cases), `time_monotonic_and_sleep_windows_wine`,
  `time_sleep_next_windows_wine` and `time_sleep_windows_arm64_spins` (the
  arm64 PE builds; the IR shows which slice looks `Sleep` up). Counts
  1003 -> 1009 (1010 with `wine_prefixes_stopped_before_removal`).

- **`std/time.mlr` sleeps on macOS and resumes after a signal (KernRift
  #619, #642).** `time_now()` passed Linux's `clock_gettime` number and the
  sleeps Linux's `nanosleep` on every target; on macOS 228 is another call
  (arm64: `time_now()` was always 0; x86_64: SIGSYS) and 35 is not a sleep,
  so sleeps returned at once. `time_now()` is now the `time_ns()` builtin
  on every target (no allocation; on Linux the same CLOCK_MONOTONIC the GPU
  watchdogs in `std/hip_kfd.mlr`, `kfd_phase1.mlr` and `kfd_pm4.mlr` had).
  A sleep makes one OS call per pass and asks the clock what is left, so a
  sleep cut short by a signal sleeps the rest (it used to return early):
  `nanosleep` on Linux and Android, `select` with a timeout in
  microseconds, rounded up, on macOS. A sleep that can't sleep returns
  early: when the call fails with anything but `EINTR` the sleep returns at
  once instead of spinning (Windows: the entry above). If the clock reads 0
  or goes backwards, the sleep
  makes one full-length call and stops. `time_sleep_ms` of a count whose
  nanoseconds do not fit in 64 bits sleeps 2^64-1 ns instead of a wrapped
  count. Rows: `time_monotonic_and_sleep_*` and `time_sleep_next_*`
  (`tests/fixtures/time_sleep_next.mlr`: the loop's two decisions) on
  x86_64 and arm64, IR and `--legacy`; `time_now_is_time_ns_in_hip_kfd_build`
  (IR and listing, no GPU run); `time_sleep_eintr_resumes_x86_64` and
  `time_sleep_einval_stops_x86_64` (strace injects the error; CI installs
  strace); `syscall_nums_time_mlr_per_target`; the allow-list entries for
  the old numbers are gone. `tests/macos_errno/run_macos.sh` runs
  `mac_time_basic_*` and `mac_w_sleep_*` (unwitnessed on real macOS).
  Counts 991 -> 1003.

- **`time_ns()` on macOS is monotonic (KernRift #621).** It was
  `gettimeofday`, a wall clock that jumps when the clock is set. It is now
  `mach_absolute_time` scaled by the timebase, on all four backends (IR and
  `--legacy`, x86_64 and arm64), with two raw traps:
  `gettimeofday(NULL, NULL, &mabs)`, which writes `mach_absolute_time`
  through its third argument, and Mach trap 89 `mach_timebase_info_trap`.
  The result is `(mabs / denom) * numer + ((mabs % denom) * numer) / denom`,
  unsigned, so it cannot overflow before the true value does. It returns 0
  when either trap fails or the denominator is 0, and on kernels before
  macOS 10.12, which do not report `mach_absolute_time`. One helper per arch
  emits the arithmetic (`emit_x86_darwin_ticks_to_ns`,
  `emit_a64_darwin_ticks_to_ns`); the sequence is KernRift's, minus its
  errno fix-up after gettimeofday (MLRift has none yet, KernRift #622).
  Hidden test switch, not in `--help`: `--test-darwin-ticks-to-ns` (refused
  without `MLRC_TEST__DARWIN_TICKS=1`) makes
  `__mlr_darwin_ticks_to_ns(ticks, numer, denom)` a builtin (IR op 153;
  KernRift's 155) that runs exactly that helper, on x86_64 and arm64 only
  (riscv32 and xtensa: a located error). Rows: `macos_time_ns_*`
  (`tests/helpers/macho_time_ns.py`, KernRift's file, decodes every field of
  the sequence; 12 mutants, each red in its own field; selftest 105),
  `macos_ticks_to_ns_*` (`tests/fixtures/darwin_ticks_to_ns.mlr` on Linux,
  natively and under qemu, against Python's exact integers, with a
  spilled-operand case; refusals; the env gate) and
  `macos_time_ns_helper_link_*` (the fixture's helper bytes are the bytes at
  every macOS site). `tests/macos_errno/gtod.mlr` checks on a real Mac that
  time_ns is non-zero, does not go back, and moves within 10% of the wall
  clock over a 200 ms `select()` sleep; `tests/smoke/gtod_sentinel.mlr` no
  longer expects a wall-clock value on macOS. MLRift's macOS binaries are
  unwitnessed on real macOS. Counts 981 -> 991.

- **macOS `time_ns()` passes gettimeofday's third argument (KernRift
  #618).** Darwin's gettimeofday is `(tp, tzp, uint64_t
  *mach_absolute_time)` and XNU writes the third pointer when it is
  non-NULL. Every macOS `time_ns()` -- IR and `--legacy`, x86_64 and arm64,
  so `-c` objects too -- zeroed only the first two, leaving rdx / x2 holding
  whatever the previous call put there: real XNU then wrote 8 bytes of
  mach_absolute_time through it (or failed with EFAULT, ignored), and
  iDroid's ikernel faulted on it. The third argument is now 0, the timeval
  is zeroed before the call, a failed call returns 0 instead of whatever the
  timeval holds, and on arm64 tv_usec (an int32 followed by 4 padding bytes)
  is read with a 32-bit load. Witnesses: the `macos_time_ns_*` rows
  (`tests/helpers/macho_time_ns.py` decodes the sequence, with in-place
  mutants; `tests/helpers/mlrbo_slices.py` extracts the fat binary's
  slices) and `tests/smoke/gtod_sentinel.mlr`, which the smoke loops run on
  macOS: arg 3 points at a sentinel that the old code let the kernel
  overwrite. The mac-x64 smoke runs on macos-14 (Apple silicon) under
  Rosetta, not on x86 XNU: the x86_64 evidence is the static rows.
- **`--target=amdgpu-native` no longer compiles a kernel into a different
  one.** Several shape recognisers accepted a kernel on its outline and
  ignored its body: any kernel with six parameters and a `while` became
  `gemm_f32`, and a guarded five-parameter kernel became `relax_step`, with
  exit status 0. `csr_e_deliver` in `examples/gpu_stage13.mlr` was one such
  kernel. The recognisers now see only kernels with an `f32`/`f16` value or a
  marker call, and the fallback shapes only kernels that call nothing it would
  not emit. Row `amdgpu_native_no_outline_match`.
- **The test suite keeps every scratch file in one private directory (T0-ML,
  KernRift #250 mirror).** `tests/run_tests.sh` wrote some 600 literal `/tmp`
  paths and left files behind on an interrupted run. It now resolves one root
  (`MLR_TEST_TMP` > `TMPDIR` > `/tmp`, refused with exit 2 when relative,
  inside the checkout, not exec-capable or oddly named), checks its free space
  -- quota included -- against `tests/helpers/tmp_headroom_floor.txt`
  (`MLR_TEST_MIN_FREE_GIB` / `_INODES` override), creates `mlrc_suite.XXXXXX`
  there, exports it as `TMPDIR`, and removes it at exit and on INT/TERM/HUP.
  The standalone harnesses, `make test`'s compiler wrapper (now
  `build/mlrc-test`), `make bootstrap` and the bpe smoke programs follow the
  same root. The suite refuses to start inside another run of itself
  (`MLR_SUITE_ACTIVE`). Rows `suite_tmp_*`, `suite_exit_trap_chain`,
  `suite_abort_removes_scratch`, `suite_no_nested_suite`,
  `suite_refuses_inner_suite` and `bpe_smoke_writes_under_tmpdir` hold it.
- **Two `mlr` runs at once no longer share one staging file (#377).** The
  runner wrote every extracted program to one fixed path, ignoring `TMPDIR` --
  `/tmp/.mlr-exec` on Linux and macOS, `.\mlr-run.exe` on Windows,
  `/data/local/tmp/mlr-exec` or `./mlr-exec` on Android -- so a second run
  started while the first one's program ran failed ("mlr: failed to create
  temp file") or replaced the bytes the first was about to exec. KernRift's
  fix is ported: Linux and Android exec from a memfd (no file), else from an
  exclusive `$TMPDIR/.mlr-exec.<pid>.<n>` unlinked before the exec; macOS
  runs that file as a child and removes it (SIGCHLD reset so an ignored one
  cannot turn the status into 0); Windows claims slot `.\mlr-run-<n>.exe` by
  holding `.\mlr-run-<n>.lock`; Termux writes to the wrapper's per-run
  `$MLR_EXEC_FALLBACK` file (`packaging/mlr.sh`, which must be installed with
  `mlr-bin`). `MLR_RUNNER_EXEC=file|fork` and `MLR_RUNNER_TRACE=1` let the
  suite drive and see each route (rows `runner_exec_paths_are_per_run`,
  `runner_windows_slots_are_claimed`).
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

- **`read_line` and `scan_int` follow one CRLF rule; `read_line` returns 0
  on a failed allocation (KernRift #637, #644, #645, #655).** `read_line`
  drops one CR when it is the last byte before LF or end of input (other
  CRs are kept, a line cut at `max_len` keeps its CR), and returns 0 when
  `max_len + 1` wraps or `alloc` returns 0 instead of storing through
  address 0. `scan_int` reads through LF, so a CRLF line leaves nothing for
  the next read, into a stack `u8[65]` (no allocation to fail or leak).
  docs/getting-started.md states the rules and the 64-byte `scan_int`
  limit (#660). Rows `io_read_line_eof_cr_*`, Windows under Wine included.

- **Syscall-number tables stop on a number they have no entry for
  (KernRift #620, #646).** The macOS arms mapped 228 to Darwin 228
  (fgetattrlist) and 257 (openat) to open with the arguments shifted, and
  every table passed an unknown number through. Those entries, abstract 15
  and the riscv32 entries no caller passes are gone; a missing number is
  "internal error: <table> has no <OS> number for Linux syscall <n>".
  Output is byte-identical for every program tried. Hidden test switch,
  not in `--help`: `--selftest-syscall-nr[=<table>:<os>:<nr>]`.

- **The Windows runner row uses a private Wine prefix (#659).**
  `runner_windows_slots_are_claimed` ran plain `wine` in the user's
  `~/.wine`; it now runs in its own prefix under the suite's scratch
  directory. Row `wine_launches_use_a_private_prefix`. Each row that has a
  private prefix now stops its wineserver (`-k`, then `-w`) before it removes
  the prefix: removed under a live server, a prefix whose wineboot hung kept
  its wineserver, wineboot and services running after the suite ended,
  holding the suite's inherited fds, so a `run_in_slot` slot stayed taken.
  Row `wine_prefixes_stopped_before_removal`.

- **`--emit=ir` names both targets of a `br_cond` and the callee of a
  `call` (KernRift C5).** A `br_cond` line showed only the block taken when
  the condition is non-zero; the other one (the block's `succ0`) was not
  printed. It is now `br_cond vC, bbT, bbE`, and a call is `call @62 nr_x`
  instead of `call @62`. Row `ir_dump_names_both_targets_and_callee`
  (`tests/fixtures/ir_dump_cfg.mlr`).

- **The syscall numbers are checked against tables (KernRift #620 L1/L2
  mirror).** tests/data/darwin_sysnums.txt and linux_sysnums.txt list every
  number the compiler, std, the runner and mlrc use, with who uses each;
  tests/helpers/macho_trap_numbers.py checks the trap immediates of macOS
  images, tests/helpers/ir_syscall_raw_nums.py the numbers that reach
  `syscall_raw` (a constant pass over `--emit=ir`), for macOS and Linux /
  Android x86_64 and arm64. Both helpers are KernRift's files. Known wrong
  numbers are on `allow` / `trap` lines naming their bug: #619 (std/time.mlr
  on macOS), #662 (`save_proposal_override`), #663 (std/thread.mlr) and
  #664 (src/format_hip.mlr): Linux x86_64 numbers off that target; std/sys.mlr's
  device API (register #5). New fixture tests/fixtures/std_together.mlr.
  12 rows, `syscall_nums_*` and `linux_sysnums_agree_with_compiler`.

- **Real-macOS probes and their runner (#651).** tests/macos_errno/ gains
  darwin_nums.mlr (the Darwin numbers, by `syscall_raw`; MLRift's copy of
  KernRift's, judging the positive errno MLRift returns until #622),
  gtod.mlr (#618), time_basic.mlr (the #619 row), build.sh and
  run_macos.sh (12 rows per arch, also x86_64 under Rosetta; the
  io_read_line_eof cases too). ci.yml's Linux job builds them and the
  macOS job runs them last. UNWITNESSED on real macOS: no MLRift CI run
  since. Host rows `macos_probes_build_and_runner_parses`,
  `run_macos_judge_reports_probe_fail`,
  `macos_time_basic_probe_passes_on_linux`; the probes join the
  syscall-number rows' build set.
  The Darwin table's entries the probe uses are pinned to KernRift's
  real-macOS transcripts (tests/data/darwin_probe/via-kr/, KernRift CI run
  51704561526; KR binaries, not ML), checked by the shared
  tests/helpers/darwin_probe_check.py (rows `darwin_probe_*`).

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
