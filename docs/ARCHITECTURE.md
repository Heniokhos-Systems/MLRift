# Architecture

The MLRift compiler (`mlrc`) is a self-hosting compiler written entirely in MLRift. It compiles itself to a bit-identical fixed point. No external assembler, linker, or C toolchain is involved — `mlrc` writes ELF, Mach-O, and PE headers plus native machine code directly to disk.

## Source Structure

```
src/
├── lexer.mlr           Tokenizer (90+ token kinds)
├── ast.mlr             Arena-based flat AST (32-byte nodes, 1-indexed)
├── parser.mlr          Recursive descent + Pratt precedence climbing
├── analysis.mlr        Safety passes (ctx, eff, lock, caps, critical)
├── ir.mlr              SSA IR + x86_64 emitter (Linux/macOS/Windows/Android)
├── ir_aarch64.mlr      AArch64 emitter from the same IR
├── codegen.mlr         Legacy direct x86_64 codegen (SysV ABI)
├── codegen_aarch64.mlr Legacy direct AArch64 codegen (AAPCS64)
├── format_macho.mlr    macOS Mach-O header emission
├── format_pe.mlr       Windows PE/COFF headers + import table
├── format_android.mlr  Android ELF quirks (DT_FLAGS_1, soname)
├── format_archive.mlr  AR archives, MLRBO objects, MlrboFat v2 (BCJ + LZ-Rift)
├── bcj.mlr             Branch/call/jump filter for better compression
├── living.mlr          Pattern detection + fitness scoring
├── formatter.mlr       Source-level auto-formatter
├── runner.mlr          `mlr` — fat-binary slice extractor / launcher
├── runtime.mlr         fmt_uint helper
└── main.mlr            CLI, compile(), compile_fat()
```

## Compilation Pipeline

1. **Lex** — source text → flat token array (16 bytes per token)
2. **Parse** — tokens → arena AST (32 bytes per node, child/sibling links)
3. **Analyze** — effect/capability/locking passes over the AST
4. **Lower to IR** — AST → SSA IR instructions with virtual registers
5. **Liveness** — per-opcode live-in/live-out sets for all virtual registers
6. **Register allocation** — Chaitin-style graph coloring onto physical registers
7. **Emit** — per-target emitter (`ir.mlr` for x86_64, `ir_aarch64.mlr` for ARM64) writes raw machine bytes
8. **Fixup** — patch call displacements, RIP-relative / ADRP offsets, string addresses
9. **Write** — ELF / Mach-O / PE headers + code + data + strings straight to the output file

The `--legacy` flag bypasses steps 4–6 and uses the direct AST-walking codegen path instead. Legacy codegen remains available as a correctness oracle; IR is the default and the supported path forward.

## IR vs legacy in the shipped binaries

Not every target defaults to IR. The release recipe is:

| Binary | Flags | Why |
|--------|-------|-----|
| `mlrc-linux-x86_64`        | default (IR)     | IR + optimizer handles real-world code well |
| `mlrc-windows-x86_64.exe`  | default (IR)     | same |
| `mlrc-macos-x86_64`        | default (IR)     | same |
| `mlrc-android-x86_64`      | default (IR)     | same |
| `mlrc-linux-arm64`         | default (IR)     | the IR ARM64 backend handles `compile_fat` correctly (see note) |
| `mlrc-windows-arm64.exe`   | default (IR)     | same |
| `mlrc-macos-arm64`         | default (IR)     | same |
| `mlrc-android-arm64`       | default (IR)     | same |
| `mlr-*` (runner, all 8)   | default (IR)     | simple program, no compile_fat — IR is fine |

Inside `compile_fat` itself (building the 8-slice `.mlrbo`), each ARM64 slice
dispatches on `emit_ir_mode`: IR by default, `gen_function_a64` only under
`--legacy` (`src/main.mlr`, the `if emit_ir_mode != 0 { ir_emit_arm64_function }
else { gen_function_a64 }` blocks). So the arm64 slice a user pulls out of
`mlrc.mlrbo` is IR-built, like every other slice.

> **This table and the note above used to say the opposite** — that the four
> ARM64 binaries were built with `--legacy` because "IR ARM64 miscompiles
> `compile_fat`". That was true once and is not true now: the defect was fixed,
> `make dist` passes no `--legacy` for any target, and the claim simply outlived
> the fix. Verified 2026-09-08 by building `mlrc-linux-arm64` exactly as `dist`
> does (`--arch=arm64`, no flag) and running it under `qemu-aarch64-static`: it
> compiles a program correctly and its own `compile_fat` emits a valid 8-slice
> `MLRB`. If you are reading this because something ARM64 broke, re-verify
> rather than assuming either version.

User-invoked `mlrc --arch=arm64 myprog.mlr -o myprog` still defaults to IR — the miscompile is specific to the `compile_fat` function's shape.

## Android fat-binary runner

`src/runner.mlr` (the `mlr` tool) on Android prefers a filesystem-free exec path:

1. `memfd_create("mlr", MFD_CLOEXEC)` — anonymous in-kernel fd
2. `write(fd, slice, slice_size)` — copy the BCJ-decoded slice into it
3. `execveat(fd, "", argv, envp, AT_EMPTY_PATH)` — kernel ignores the pathname and execs the fd directly

This bypasses the SELinux file-label transition Termux uses to block execve of user-owned binaries, avoids touching any noexec mount, and leaves nothing behind in the user's cwd. On kernels older than Linux 3.17 (no `memfd_create`) it falls back to the file-based path (chmod + execve + exit-120 shell-wrapper trampoline) that earlier releases used.

## Key Design Decisions

- **Flat AST**: 32-byte nodes in a contiguous arena. No pointers, just indices.
- **SSA IR**: target-independent opcodes (90+), virtual registers, liveness, graph-coloring register allocator. Added in v2.8.2, replacing the "no IR" stance of earlier versions.
- **Per-target emitters, shared IR**: Linux/macOS/Windows/Android syscall conventions, Mach-O argc/argv in x0/x1, Windows IAT calls — all handled at emission time from the same abstract opcodes.
- **No external tools**: the compiler writes binaries directly; there is no assembler, linker, or libc in the build graph.
- **Variable dedup**: same-named variables in different if-branches share a slot.
- **Static access**: RIP-relative on x86_64, ADRP+ADD / LDR on AArch64.
- **Fat binary default**: `compile_fat()` runs the IR backend once per target, BCJ-filters the code, LZ-Rift-compresses each slice, and packs all eight into a MlrboFat v2 `.mlrbo`.

## Bootstrap

```
released mlrc binary → mlrc (stage 1, from source)
mlrc → krc2 (stage 2, self-compiled)
krc2 → krc3 (stage 3)
krc3 → krc4 (stage 4)
krc3 == krc4 (bit-identical fixed point)
```

There is no Rust, no C, and no LLVM in the build. A released `mlrc` binary compiles the current source tree into the next `mlrc`. CI verifies the fixed point on every push across all eight platform targets.
