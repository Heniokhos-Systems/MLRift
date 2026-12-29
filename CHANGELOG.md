# Changelog

All notable changes to `mlrc` are documented in this file.

## Unreleased

### Added

- **`--hip-source-only`** (with `--target=hip-amd`) writes `<output>.hip`
  and does not run hipcc. It is refused without `--target=hip-amd`.
- **`--target=hip-amd` emits a kernel's local arrays.** Each used to come out
  as a scalar; it is now real storage (`mlr_arr_<name>`) with element reads,
  stores and compound `OP=` lowered, and a zero size is refused before the
  `.hip` is written. The text is checked with `g++ -fsyntax-only`.
- **IR_REFERENCE and source citations are checked.** KernRift's checker is
  ported (`scripts/gen-ir-reference-citations.py`): `tests/ir_reference_citations.txt`
  fingerprints every `src/*.mlr` line cited by `docs/IR_REFERENCE.md`, by a
  `<NAME>.md:<line>` in the prose and by a `<file>.mlr:<line>` comment under
  `src/`; `--check` also refuses a backwards range, a line past the end of
  its file, "the comment at" a line of code, and a citation outside the
  function named just before it. About a dozen source comments that named
  the wrong line are corrected. Rows `ir_reference_citations` and
  `ir_reference_citations_refuses_bad_shapes`.
- **`compiler_builds_itself_every_target_and_mode`**: the compiler's own
  sources build for all 32 target × mode combinations, `--legacy` and
  `--emit=obj` included (its Windows file operations need the #675
  builtins).
- **Docs: `@builtin_fallback` is documented** in LANGUAGE.md §19.
- **`scripts/compiler-identity.sh`: does a compiler change move any program?** It builds every `.mlr` under
  `tests/`, `std/` and `examples/` with two compilers on x86_64, arm64 and riscv32. Each pair whose bytes differ
  is reported with its rotate-instruction count, and both binaries are run in a bwrap sandbox: no network, no
  `/sys`, no GPU device nodes, and a self-test that must pass before anything runs;
  `--check-sandbox` shows the self-test refusing simulated leaks (ordinary files bound at the device paths),
  and a corpus run does that first. Each target's runner must run a one-line program
  BASE builds, inside the sandbox, or its target's pairs are
  reported unverified; OUTDIR must be new or empty and may not hold the checkout or `$HOME`. Sources that touch KFD,
  amdgpu, MMIO or PCI are compared but never run. Sources neither compiler builds are retried with
  `--freestanding`, `--target=amdgpu-native` (compile only) and `--target=esp32`; the summary says how many
  were rescued and how many are not covered. It exits non-zero when a run differs or only one compiler builds a
  source. Used for the KernRift #711 mirror; the suite does not run it.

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

- **`--legacy` converts a float stored through a float cast (#809).**
  `unsafe { *(p as f32) = 2.5 }` stored the low half of 2.5's f64 bits
  (0) on x86_64 and arm64 `--legacy`; the value is now converted to the
  cast's float kind (narrowed to f32, or widened to f64) as the default
  backend does, in the plain, compound and `volatile` forms.
  `ptr_store_float_dest_converts` covers both arches and both backends.
- **A float stored through `as f16` is its f16 bits (#810).**
  `unsafe { *(p as f16) = 1.5 }` wrote 0 on all four backends; it now
  writes `0x3E00`, the bits `f32_to_f16` gives (an f64 is narrowed to
  f32 first). An integer value is still stored raw.
  `ptr_store_f16_dest_converts` covers both arches and both backends.
- **A compound store through `as f16` works on the value (#105, #106).**
  `*(p as f16) += 1.0` added 1.0 to the bit pattern: 1.5 became 15872
  (IR) or 15360 (`--legacy`), and `*= 2.0` gave 0 or 16384. The read half
  is now the f16's f32 value (as `f16_to_f32` gives it) and the store
  converts back (#810), so 1.5 += 1.0 is 2.5 on all four backends, in
  the `volatile` form too. `ptr_compound_f16_is_value_arith` covers them.
- **`f32_to_f16` / `f16_to_f32` are IEEE conversions (#813).** On x86_64
  (both backends) and the arm64 default backend they only rebiased the
  exponent: `f32_to_f16(0.0f)` was `0x4000` (2.0), 100000.0 became a NaN,
  subnormals were garbage and `f16_to_f32(0)` was 2^-15. x86_64 now runs
  a round-to-nearest-even sequence (±0, subnormals, overflow to inf, NaN
  quietened) that matches gcc's `_Float16` on every one of the 2^32 f32
  inputs and the 65536 f16 ones; the arm64 default backend uses `fcvt`,
  as `--legacy` already did. Stores and compound stores through
  `as f16` use the same conversions. `f16_conversions_are_ieee` covers
  0.0, -0.0, a subnormal, overflow, NaN and the builtins on all four.
- **Every `f16` destination stores f16 bits, and f16 arithmetic works
  on the value (#814).** Only a pointer store through `as f16`
  converted; an `f16` local's initialiser or assignment, a struct
  field, a static (initialiser and assignment), a static or local array
  element, a struct literal, an `f16` parameter and an undeclared `->`
  destination kept the f64/f32 bits or the integer value, so
  `f16 h = 1.5` was not `0x3E00`. All of them now go through the
  `f32_to_f16` conversion on all four backends. In `+ - * /` and their
  `OP=` forms an f16 local, parameter, field, static or array element
  is now read as its value (as `*(p as f16) += v` already was), so
  `h += 1.0` on 1.5 is 2.5 instead of the default backend storing f64
  bits into the f16. Comparisons with an f16 operand compare the values
  with IEEE rules (negatives, -0 == +0, NaN unordered); bitwise
  operators, shifts and `%` keep the bits. `f16_destinations_convert`
  (13 positions at 1.5, 0.0, a subnormal and overflow, plus local
  arrays), `f16_arith_is_value` (43 checks) and `f16_compare_is_value`
  (21 checks) cover them. With #809 and the f16 pointer compound fix
  this closes #106.
- **arm64 `--legacy`: an unscalable load/store offset is no longer
  truncated (#820).** The scaled-immediate helpers dropped the low bits
  of an offset that was not a multiple of the access size, so a struct
  literal's float field after a narrower one (`{uint32, f16, uint16}`,
  `{uint32, f32, uint32}`) was written at offset 0 over the first field.
  They now use the register-offset form. `struct_literal_float_offset`
  covers it.

- **A volatile access on arm64's default backend has its own width.**
  `vload8/16/32`, `vstore8/16/32`, a narrow `device` field and the read half
  of `volatile { *(a as T) OP= v }` were a 64-bit `LDAR`/`STLR` whatever the
  width, so a narrow volatile store wrote up to seven neighbouring bytes
  (on MMIO, the neighbouring registers). They are now `LDARB`/`LDARH`/`LDAR w`
  and the `STLR` counterparts (port of KernRift 4790c23). The arm64 `--emit=asm`
  listing decodes LDAR/STLR/LDAXR/STLXR at every size.
- **`volatile { *(p as T) -> v }` is a volatile load of type `T`.** The
  parser marked the node with `data3 = 1`, which every backend reads as the
  f64 float kind: `v` came out an `f64`, the default backend lowered the read
  as a plain load that DCE deleted when `v` was unused, and the legacy
  backends put a volatile barrier on every `unsafe` f64 access. The mark is
  now bit 4 of `data3` beside the float kind (port of KernRift
  354ee5f/f6d9b30).
- **The `as TYPE` clause types every `->` destination.** A float cast
  declares or retypes the destination as that float, and a signed `as iN`
  load sign-extends from N bits and types the destination signed, declared or
  not, on all four backends (an `i8` load of `0xFF` is `-1`, not `255`). An
  undeclared destination is declared by the load, on `--legacy` too.
- **A volatile store is fenced after as well as before.** LANGUAGE.md §12
  says a volatile store completes before anything after it; x86_64 put its
  `mfence` before the store only, so a later load could pass it in the store
  buffer. x86_64 (both backends) is now `mfence; store; mfence`, arm64 IR
  `STLR` then `DSB SY`, arm64 `--legacy` `DSB SY` on each side; the arm64
  `--legacy` block store, which had `DMB ISH` before it, gets exactly the
  `vstore*` barriers. Store-buffering litmus rows show the order on x86_64
  hardware.
- **`--target=nvptx` lowers `volatile { }` in a `@kernel` to `ld.volatile` /
  `st.volatile`** of the access's type (f32, f64, uint64), instead of a
  plain `ld.global` / `st.global` with the volatility dropped.
- **IR: a barrier stops CSE of a static load, and the CSE-invalidating set
  is derived from the side-effect set** (every side effect invalidates but a
  named exemption list), so it cannot drift from it again; the GPU host ops
  140-147 are side effects. Run rows in three program shapes on three arches
  guard every reachable side-effecting op, and `cse_invalidate_set_pinned`
  is a tripwire on the code they guard.
- **The x86_64 `--emit=asm` listing keeps instruction boundaries.** Every
  line is sized the way GNU objdump 2.42 (`-mi386:x86-64`, Ubuntu 24.04)
  sizes it (prefixes, REX, SIB, displacements, immediates, VEX/EVEX dumped
  whole), so an instruction the listing does not decode no longer swallows
  the next one; `imul r64, r/m64, imm`, `cdqe`/`cqo` and the SIB index are
  decoded. objdump 2.46 differs on APX map-4 EVEX headers it rejects (one
  5-byte (bad) where 2.42 gives 3 or 1 bytes);
  `tools/gen_x86_len_tables.py --check` compares the header rules with the
  objdump on PATH.
  The listing's header line reads `; MLRift assembly listing` (it said
  KernRift).
- **The suite bounds every program it runs** (`RUN_TEST_TIMEOUT`, default
  120 s): a miscompile that loops fails as TIMEOUT instead of hanging
  `make test`.
- `src/main.mlr` imports `x86_len_tables.mlr`, as KernRift's `main.kr`
  does.

- **`--legacy` calls `LoadLibraryA` / `GetProcAddress` on Windows arm64
  too.** The default backend lowers `win_load_library` /
  `win_get_proc_address` through the IAT (slots 16 and 17) on every Windows
  PE slice, arm64 included, so the compiler's own Windows arm64 build reaches
  kernel32; `--legacy` gave 0 on arm64 Windows, so the two backends built
  different programs. It now writes the same calls, keeping the module
  handle in a private slot while the name is evaluated. Checked by
  disassembly only (`legacy_win_builtins_arm64_lowering`); there is no arm64
  Windows host. An arm64 Windows COFF object (`--emit=obj --target=windows
  --arch=arm64`) now holds these ADRP/LDR/BLR IAT calls unrelocated, as the
  x86-64 one does, so it does not run either (#678; before, it returned 0).
- **A failed compile leaves `-o` untouched, and a finished one replaces it
  atomically.** Output is written to an exclusively created temp file
  (`.mlrc-<pid>-<n>` in `-o`'s directory) and renamed over `-o` only when
  complete (POSIX `rename`, Windows `MoveFileExA`); pipes, terminals and
  devices (`/dev/stdout`, `NUL`) are written directly. A failed compile
  removes only its own temp file, so a stale binary is never replaced by a
  truncated one. Every output write must complete: a short write (for
  example `ulimit -f`) exits 1 and leaves `-o` intact. The `.ptx`/`.hip`
  sidecars, every `--emit-amdgpu-*` writer and `lc`'s proposals use the same
  path. A crash can leave a stray temp file.
- **`alloc()` returns 0 when the memory is not there**, on every backend
  (x86_64 and arm64, IR and `--legacy`, Linux, macOS, Windows; riscv32): it
  used to write its size header through the failed `mmap`/`VirtualAlloc`
  result and crash. `dealloc(0)` is a no-op on arm64 IR and riscv32 as
  elsewhere. Windows arm64 IR keeps the size register across `VirtualAlloc`.
- **The compiler runs out of memory or stack with a message, not
  SIGSEGV.** Every allocation in the compiler is checked ("out of memory
  (allocating N bytes)", exit 1), and on Linux and Android a SIGSEGV handler
  on its own stack reports `mlrc: out of stack: ...` (exit 1) for a source
  nested too deep or a small `ulimit -s`/`-v`; any other fault still ends in
  SIGSEGV. An uninitialised static array's zero fill is no longer built in
  memory on a plain ELF, so `static uint64[100000000] a` compiles under a
  2 GB cap to the same file.
- **`0b`/`0B` binary literals work everywhere.** `0b1010` lexed as 0 plus a
  stray identifier; it is now 10 in expressions, array sizes, enum values,
  device base addresses and field offsets (`device D at 0b1000000000000` is
  `device D at 4096`). A `0b` with no digits or more than 64 is an error.
- **An integer literal that does not fit 64 bits is an error** in every
  base ("integer literal does not fit in 64 bits"); `18446744073709551616`
  used to compile to a wrapped value.
- **The lexer and import scanner match KernRift's.** Number literals take
  `0X` as well as `0x`, and `_` as a digit separator in every base and in
  floats (`1_000_000`, `0xFF_FF`, `1_0.5`) but not in a float's exponent
  (#785); a prefix with no digits (`0x`, `0x_`) is malformed. A number glued
  to a letter, a stray digit or a quote (`5x`, `0b1012`, `10.5fx`) is one
  malformed literal instead of a number plus an identifier. f-string
  segments take the escapes a plain string takes on every backend (`\n`
  printed as backslash-n, `{{` as two braces). Each imported file is lexed
  on its own, so an unterminated literal is reported in its own file instead
  of swallowing the importer. `#lang` is accepted on the first line of every
  file. An import path is read the way the lexer reads a string; a
  backslash, a line end, a NUL or an empty path in it is an error (`import
  ""` crashed the compiler), and importing a directory is an error instead
  of a crash.
- **Enum values, static array sizes and device addresses read every
  literal form.** Each had its own digit loop: an enum value took `_` for a
  digit (`A = 1_000` was 50000), and an array size, a device base address
  or a register offset also misread `0X` (`static uint64[0X4] a` reserved
  404 elements). All four use the one integer-literal reader now, which
  also refuses a value over 64 bits there.
- **`--target=hip-amd` writes literals C++ accepts**: an integer literal's
  value instead of its text (`1_000`, `0b1_1`), and a float without its
  separators.
- **Diagnostics name the right place.** Parse errors, semantic warnings
  and errors, "undefined function" and "use of undeclared identifier"
  print `file:line:col`, the source line and a caret; after an import the
  line used to count from the start of the joined sources.
- **A character literal holds exactly one character or one escape.**
  `'AB'` compiled to 65, `''` to 39 and a multi-byte UTF-8 character to its
  first byte, silently; each is now a located error.
- **Diagnostics give a column and the source line with a caret** (`file:line:col:
  error: ...`), tab-aware, including the undeclared-identifier errors.
- **The `--legacy` Windows `file_open` opens for writing with
  `FILE_SHARE_READ`**, as the IR backend does; `FILE_SHARE_WRITE` let a second
  writer open the file, so the Windows runner's slot lock was no lock in a
  `--legacy` build.
- **Every hand-counted `write()` length in `src/` is right.** About 80 were
  off by one: one too long (a NUL after `--help` and refusal messages, an asm
  listing header run into the next line) or one too short (a lost newline or
  quote); the
  `write_literal_lengths` row keeps them so. Eleven held sites in
  `std/kfd.mlr` and `std/tokenizer.mlr` are listed by the row.
- **`lc --promote`/`--deprecate`/`--reject` fail loudly when the proposal
  cannot be saved** (exit 1, "NOT saved"; it used to print "promoted" and
  exit 0), and create `.kernrift` on every host (macOS used the wrong
  syscall). `lc --fix` edits the source in place (symlinks and hardlinks
  kept), after saving `<file>.lc-backup-<pid>`; a failed rewrite restores
  the original, and the backup is kept and named if that also fails.
- **`scripts/rebuild_helper_cos.sh` runs hipcc only on request**
  (`--hipcc-mks8-16`), writes to a private directory unless `--production`,
  and fails when any emit fails.
- **Tests: `esp32_krc_identity` compares against a pinned KernRift only
  (#786).** It used to find a `../KernRift` beside the checkout, so its
  answer depended on whatever revision was checked out there. It now runs
  only when `KERNRIFT_DIR` names a checkout with a built `build/krc2` (a
  broken one is a FAIL) and is otherwise a counted SKIP citing #786.
- **`--emit=asm` decodes `cmp rax, imm32`** instead of printing a bogus
  `lock` line; `--help` lines fit 80 columns.

- **The inliner dropped or reordered an argument's side effects (silent miscompile).** A call of a one-expression
  function was replaced by its body with each argument substituted where its parameter appears. An argument whose
  parameter the body never used was deleted with its effects (`f(p(), q(), r())` with body `return x` never ran
  `q()` or `r()`), parameters read out of order swapped their arguments' evaluation, and a parameter on the right
  of `&&`/`||` made its argument conditional. A call site is now inlined only when every argument is effect-free;
  otherwise the real call is emitted and evaluates each argument once, in source order. Calls are tried after
  their arguments, so `f(g(3), 5)` with both inlinable still inlines both. The trade: a field, element, call or
  struct-literal argument now keeps the real call (an element or field read can fault, so it is not treated as
  effect-free). One consequence on `--legacy`: a real call that returns a struct through an integer or
  type-parameter result loses it (0 or a segfault, #696), and some programs that used to be inlined past that
  now reach it, e.g. `takes(fst(o.inner))`; the IR back ends are unaffected.
- **`--arch=arm64` with `@dynamic extern` silently wrote an x86-64 executable (#770).** An arm64 Linux build of
  any program that declared a `@dynamic extern` (directly or through an import such as `std/cuda.mlr`) went
  through the x86-64-only dynamic-ELF writer: exit 0, no diagnostic, an image arm64 cannot run. It is now refused
  with `error: @dynamic extern is not supported for arm64 yet (known defect #770; the arm64 PLT/GOT emitter is
  #772)`, after codegen and call-fixup resolution, so their errors still come first. Other formats and fat builds
  are unchanged; their unresolved `@dynamic` calls are #774 (docs/LANGUAGE.md section 24).
- **CI: the macOS jobs never ran (#778).** They asked for the retired `macos-14` image and were cancelled with no
  steps. `ci.yml`'s Test (macOS) and `cross-platform.yml`'s macOS ARM64 now run on `macos-26`, and macOS x86_64
  on the native Intel `macos-26-intel` (it used to run its x86_64 binaries under Rosetta).
- **Tests: one qemu-user resolver (#769).** `tests/helpers/qemu_bin.sh` (KernRift #227) picks
  `qemu-NAME-static` or plain `qemu-NAME`; every test script and the CI qemu steps use it, and the row
  `qemu_resolver_single_site` keeps it that way.
- **The 32-bit rotate rewrite: wrong results on x86_64 and arm64, an optimizer-dependent answer, and an
  xtensa build failure (KernRift #711, #714, #715 mirror).** The IR optimizer turns `((x >> n) & 0xFFFFFFFF) |
  ((x << (32 - n)) & 0xFFFFFFFF)` into one 32-bit rotate without checking that x fits in 32 bits: x86_64 and
  arm64 rotate x's low half, so `x = 0x1E1E1E1EE, n = 4` printed 3994951198 instead of 4263386654 (`--legacy` and
  `--O0` were right). For n > 32 (`32 - n` negative, undefined) the rewrite made the result depend on the
  optimizer on x86_64 and arm64, and on xtensa any program with the idiom failed to build ("IR op 137 not yet
  implemented"). The rewrite now needs x proven 32-bit (the optimizer's 32-bit-clean flag; riscv32 values are
  always 32-bit) and, on x86_64 and arm64, n proven <= 32 (a constant, or `n & c` with c <= 32); riscv32 shifts
  take the count mod 32 exactly as its rotate sequence does. It also accepts the exact bare-SHR form when x is
  proven 32-bit, and no longer runs on xtensa. A rotate over a value not provably 32-bit, or by an unbounded
  count, is no longer one instruction on x86_64/arm64. 36 new suite rows: fixtures in `tests/rot711/`, built
  with and without `--O0` (x86_64, arm64, riscv32) and required to print the same, plus the correct value where
  the input is defined; `tests/helpers/ror_sites.py` checks the rewrite still fires where it is sound and not
  where it is not; xtensa builds the idiom with and without `--O0`.
- **`-g` no longer overflows its debug `.symtab`/`.strtab` footer (KernRift
  #709 mirror).** The footer kept the name offsets in a 512-entry stack
  array (a unit with more than 512 functions crashed the compiler) and the
  names in `fn_count * 64 + 64` bytes (longer names ran past them). Both are
  sized from the functions now, and the writer stops with an internal error
  if the names ever outgrow their buffer; the ELF64, Mach-O and COFF object
  writers get the same bound on `.strtab`. The riscv32 object writer's fixed
  8 KB `.strtab` is sized from the names too (KernRift #697), though
  `--arch=riscv32 -c` is still refused before it runs.
- **`@section` names are decoded like string literals (KernRift #701
  mirror).** `@section(".text.a\x62c")` was listed as `.section
  .text.a\x62c`; it is `.text.abc` now. A NUL, line feed or carriage return
  in the name is refused (it is written on one line of the listing).
- **`@section` past the 1024th is kept (KernRift #710 mirror).** The table
  of function sections held 1024 entries and dropped every later
  `@section` without a word; it grows now. The default fat build parses the
  source once per slice and never reset the table, so each parse added
  every `@section` again (harmless while capped at 1024; unbounded once it
  grew); `mlrc lc` also parses twice in one process. `parser_init` resets
  the table for every parse, `fn_section_set` stops with an internal error
  if an entry arrives out of source order, and `--debug` on a fat build
  prints the table's size after the last parse.
- Rows `debug_footer_many_and_long_names` (3000 functions; 40 x 200- and
  1500 x 60-character names), `asm_listing_section_escapes` and
  `asm_listing_section_past_1024` (red before), and
  `fat_build_section_table_reset` (the table holds one entry per @section
  function after a fat build) and `lc_fix_migrates_with_section`, with
  `tests/helpers/obj_gen.py` and `obj_check.py` (the same files as
  KernRift's).
- **An inlined call computes with the parameter's and the result's declared
  types, as the call does (#670, #683; KernRift fix-670 mirror).** The AST
  inliner substituted the argument with its own type: an int32 -1 passed to
  `fn hi(uint64 x) -> uint64 { return x >> 32 }` shifted arithmetically
  (18446744073709551615 where the call gives 4294967295), and the same went for
  `<`, `/`, `%`, a declared result, an integer alias or a type parameter
  (including a struct field, an array element or a builtin's result passed
  there); a float argument stayed a float, and a bool or char printed `true` /
  `A` where the call prints 1 / 65. x86_64 and arm64 (IR and `--legacy`, ELF and
  Windows PE), riscv32, and xtensa (checked on its IR). Each substituted
  argument, body local and result now gets an `IntCoerce` wrapper (AST kind 58)
  that carries the declared signedness; nothing narrows, since a call does not
  either. A float alias (`type Real = f64`) passes the value through like the
  float type; the alias table now records each alias's target, followed when the
  alias is looked up, so an alias may name one declared after it; a cycle of
  aliases (`type A = B` / `type B = A`), which names no type, is now a compile
  error (a struct's name ends a chain, so `struct P` with `type P = P` still
  names the struct). Also deliberately tighter: a redeclared alias name
  (`type A = uint64` then `type A = uint32`), which was accepted and silently
  ignored, is now a compile error naming the first declaration's file and line,
  also across imported modules. Both new errors give the declaration's own file
  and line. A struct value (a variable, a nested-struct field or a struct array
  element) given to an integer parameter or returned through an integer result
  is left as before (#690, #696). Where a wrapper provably changes nothing (a
  literal or a variable already of the target's signedness) it is left out, so
  those sites keep their bytes. The mega-kernel and helper code objects are
  unchanged. Rows `inliner_param_signedness`, `inliner_struct_unchanged`,
  `inliner_skip_bytes`, `inliner_xtensa_shape`, `inliner_param_signedness_obj`,
  `inliner_param_signedness_windows_wine`, `type_alias_cycle_refused`,
  `type_alias_redeclared_refused`; docs/LANGUAGE.md gains a type-alias section.
  Not changed here: destructure targets ignore their signed type (#706),
  `--legacy` refuses an undeclared `-> v` that the IR back ends accept (#708),
  and a plain function's float-alias parameter still receives the float's bits
  through a call (#727).

- **`--legacy` and `--emit=obj` build programs that use `win_load_library` /
  `win_get_proc_address` (#675).** Both legacy backends refused the two
  builtins anywhere in a program, even in an arm a constant OS test never
  takes. `--emit=obj` always goes through the legacy backends, so after the
  Windows sleep below every `--legacy` or `-c` build of a `std/time.mlr`
  importer failed. The legacy backends now do what the default backend does:
  the arguments are evaluated, in order; x86-64 Windows calls `LoadLibraryA` /
  `GetProcAddress` (the handle waits in a frame slot of its own while the
  name is evaluated, so names held in locals and nested calls work), and so
  does Windows arm64 (see the arm64 entry above); every other target gets
  0. A Windows COFF object (`--emit=obj --target=windows`) is accepted, but
  its import calls carry no relocation yet (#678), so such an object does
  not run. A `-c` build of a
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
  overwrite. The mac-x64 smoke runs on x86 XNU in cross-platform.yml's
  macOS x86_64 job (`macos-26-intel`, #778) and under Rosetta in ci.yml's
  Test (macOS) job.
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
  run_macos.sh (12 rows per arch, also x86_64 under Rosetta). ci.yml's
  Linux job builds them and the macOS job runs them last. UNWITNESSED on
  real macOS: no MLRift CI run since. Host rows
  `macos_probes_build_and_runner_parses`,
  `run_macos_judge_reports_probe_fail`,
  `macos_time_basic_probe_passes_on_linux`; the probes join the
  syscall-number rows' build set.
  The Darwin table's entries the probe uses are pinned to KernRift's
  real-macOS transcripts (tests/data/darwin_probe/via-kr/, KernRift CI run
  51704561526; KR binaries, not ML), checked by the shared
  tests/helpers/darwin_probe_check.py (rows `darwin_probe_*`).

### Breaking

- **Assigning to an undeclared name is an error** ("assignment to
  undeclared variable 'x' (declare it with a type first)") on every backend.
  The default backend used to create a variable silently and `--legacy`
  dropped the store.
- **Float/integer initializer mismatches are refused**: `f64 y = 5` (the
  integer's bits were read as a float, about 0.0) and `f64 x = 3.9; u64 n
  = x` (the declared type was dropped). Write `5.0`, or convert with
  `int_to_f64()` / `f64_to_int()`. A `type` alias of `f64`, `u64` and so on
  is checked like the type it names.
- **A function named like a builtin is an error** unless annotated
  `@builtin_fallback`: the builtin wins at every call site whatever the
  body, so such a definition never ran.
- **Array sizes, enum values and device addresses must be integer
  literals.** A named constant, `const` included, is refused in a static or
  local array size, an explicit enum value, a device base address and a
  field offset (`static uint64[N] a` built a garbage-sized array, `device D
  at BASE` used a wrong base). An array size of 0 is refused (it decayed to
  a scalar), and a size whose bytes exceed the ceiling is refused before
  anything is allocated.
- **`-o` may not name a source file.** Naming the input or any import, by
  any path, symlink or hardlink, exits 2 ("refusing to overwrite input file
  with output"); `mlrc x.mlr -o ./x.mlr` used to overwrite the source.
- **An executable output is always mode 0755**, new or existing (an
  existing `-o` loses setuid/setgid/sticky and world-write). Other outputs
  are `0644 & ~umask` when new and keep their bits `& 0777` when they exist.
- **A character literal of more than one character and an integer literal
  over 64 bits are errors** (see Fixed).
- **Text at top level that cannot start a declaration is an error**
  ("expected a declaration at top level (...), got <token>"). It was
  skipped one token at a time, which compiled a `fn` written inside a
  top-level `/* ... */` (there are no block comments), dropped an
  annotation cut off from its `fn`, turned `static uint32 table[8]` into one
  scalar, and dropped everything after the first token of a `static` or
  `const` initializer (`static u64 x = 1 + 1` was 1, `const u64 X = 5 * 2`
  was 5). A `;` between declarations is still a separator.
- **An annotation that applies to nothing is an error**: one before a
  declaration it does not apply to, an unknown name (`@nakdd` used to read
  as `@naked`), `@` with no name, one at the end of a file, and unclosed
  arguments.
- **An `import` after a declaration is an error** ("`import` must precede
  every declaration in its file"); it was dropped silently, even for a file
  that does not exist.
- **An escape outside the grammar's set is an error** (`invalid escape`),
  and `\x` needs exactly two hex digits, in strings, characters and
  f-strings.
- **`make test` refuses a checkout path with whitespace in it** (exit 2,
  naming the path): the suite splices paths unquoted, so such a run failed
  rows at random. The scratch root was already restricted.
- **Glued and malformed number literals are errors** (see Fixed), and so
  is a `_` in a float's exponent (`1e1_0` was 1e10 on the default backend
  and 110 under `--legacy`).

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
