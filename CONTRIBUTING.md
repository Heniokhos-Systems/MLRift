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

The suite's row count is pinned: README.md's `make test     # P/T` line must
have T equal to the run's row total (row `readme_test_count_matches_suite`).
Every other current claim must say the same P/T: each `make test  # P/T` line
in a tracked docs/*.md or here, and each "P/T tests pass" in README.md. A README
line that records what an old release shipped with is marked as history, either
inside a `<!-- history -->` ... `<!-- /history -->` pair (each on a line of its
own, as around the v1.1.0 highlights) or with a trailing `<!-- historical -->`;
both are invisible when rendered. A marker line may be indented by at most 3
spaces (one indented further is code, not a marker). Code fences are not
parsed: a claim or a marker inside one counts like any other line, so an old
count in a fenced example needs a marker too. A marker pair hides only what
lies between its lines, and a history block may not span a code fence line
(that is a FAIL, as is an unclosed, nested or unmatched marker). Commas,
blanks around the slash, bold/code/HTML marks after the numbers
(`**832/832**`, `<b>832/832</b>`) and a no-break space (raw, `&nbsp;`,
`&#160;` or `&#xA0;`) are all read. A claim wrapped across two lines is not
seen, so keep "P/T tests pass" on one line.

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
