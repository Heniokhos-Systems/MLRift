# Contributing to MLRift

MLRift is a systems language for machine learning and artificial biology, built
on top of MLRift. The compiler's own source is written in MLRift (`.mlr`
files in `src/`), reuses MLRift's backend, and extends its IR with
ML-specific primitives. MLRift user programs (when the frontend lands) will
use the `.mlr` extension.

## Prerequisites

The repo ships a committed `build/mlrc` as the bootstrap binary, so there is
no external toolchain required — a clean clone self-hosts on Linux x86_64.

## Build

```sh
make build       # build/mlrc compiles build/mlrc.mlr → build/mlrc (in place)
```

## Test

```sh
make test        # full suite
make bootstrap   # verify stage3 == stage4 (fixed point)
```

The suite's scratch files live in one private directory (`mlrc_suite.XXXXXX`,
removed when the run ends, also on INT/TERM/HUP) under `MLR_TEST_TMP` (else
`TMPDIR`, else `/tmp`), which must be absolute, outside the checkout and
exec-capable; the run prints it on its `scratch root:` line. The suite first
checks the free space there against `tests/helpers/tmp_headroom_floor.txt` --
a user or group quota included where the kernel lets it be read (Linux 5.14+;
older kernels and hosts without python3 get a warning that the headroom may be
overstated) -- and stops if it is short (`MLR_TEST_MIN_FREE_GIB` /
`MLR_TEST_MIN_FREE_INODES` lower the floor on a small host; 0 disables a
check). The standalone harnesses (`tests/smoke`, `tests/diff`, `tests/fuzz`,
`tests/nn`) and `make bootstrap` use the same root. One full suite never runs
inside another (`MLR_SUITE_ACTIVE`).

For a compiler change, `scripts/compiler-identity.sh ml CHECKOUT BASE_COMPILER NEW_COMPILER OUTDIR` builds
the corpus with both compilers and runs, in a sandbox, every program whose bytes differ (`OUTDIR` outside the
checkout; the header lists the outcomes). It is a review aid, not part of the suite.

## Install

```sh
make install     # installs to ~/.local/bin/mlrc
```

## Source Structure

All compiler source is in `src/` (written in MLRift):

| File | Purpose |
|------|---------|
| `lexer.mlr` | Tokenizer |
| `parser.mlr` | Parser (recursive descent + Pratt) |
| `ast.mlr` | AST node definitions |
| `analysis.mlr` | Safety passes |
| `ir.mlr` | SSA IR + x86_64 codegen |
| `ir_aarch64.mlr` | AArch64 IR codegen |
| `codegen.mlr` | x86_64 legacy code generation |
| `codegen_aarch64.mlr` | AArch64 legacy code generation |
| `format_*.mlr` | Output formats (ELF, Mach-O, PE, AR, MLRBO) |
| `runtime.mlr`, `living.mlr`, `formatter.mlr` | Supporting infrastructure |
| `main.mlr` | CLI and compilation driver |

Standard library modules in `std/` are inherited from MLRift.

## Guidelines

- The compiler must always self-compile to a fixed point (`make bootstrap`)
- Run `make test` before submitting changes
- No external dependencies — the compiler is fully self-contained
- When porting bug fixes from upstream MLRift, reference the MLRift
  commit hash in the commit message so the lineage stays traceable
