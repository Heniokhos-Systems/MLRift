#!/bin/bash
# rebuild_helper_cos.sh — rebuild the helper `.co` files the GPU runtime
# expects (it loads them from `/tmp/*.co`).
#
# PROJECT RULE: no ROCm / HIP / hipcc in our production .co builds. Every
# `.co` this script writes by default comes out of MLRift's own AST-walker
# emitters. The one exception is "path 4" at the bottom: the mks8 / mks16
# mega-kernels the runtime loads are still the hipcc builds of
# examples/llm/qwen3_layer_megakernel_speck8/16.hip.cpp. Path 4 used to run
# hipcc silently whenever hipcc was on PATH, straight into the production
# /tmp. It is now OFF by default: a default run builds neither kernel and says
# so loudly; only --hipcc-mks8-16 (or MLRIFT_HIPCC_MKS8_16=1) runs it, with a
# warning, and its failures fail the script.
#
# Emit paths in mlrc, with different invocation conventions:
#
#   1. Single-flag emit (`--emit-amdgpu-<kernel>=<path>`):
#        Produces a `.co` directly from the AST-walker emitters.
#        Used for the ~25 kernels with a dedicated flag in src/main.mlr.
#
#   2. Native source-compile (`--target=amdgpu-native src.mlr -o stub`):
#        Writes <stub>.co by name-routing the @kernel in the source file
#        through the AST-walker recognizers in src/format_amdgpu.mlr.
#        Used where no dedicated `--emit-amdgpu-*` flag exists — either
#        because it was deleted in favour of the AST path (gemv_f32,
#        gemm_f32) or because format_hip could never lower the body
#        (silu_mul_f32's `silu_f32(g)` call).
#
#   These four (bf16_to_f32, gemv_f32, gemm_f32, residual_add_f32) used to
#   go through `--arch=x86_64 --target=hip-amd`, which forks hipcc. They were
#   moved to path 2 on 2026-08-24; the AST-walker `.co` are bare gfx1100 ELFs
#   rather than clang offload bundles, with identical explicit kernarg layouts
#   (24 / 40 / 48 / 32 bytes) and identical exported symbol names.
#
#   All four exit rc=0 and emit a correct `.co`, but "cleanly" would overstate
#   it: gemv_f32 and gemm_f32 emit recognizer-probe noise on stderr first.
#   See the note above _emit_run.
#
#   HARDWARE COVERAGE of these four, as of 2026-08-24. Do NOT assume an LLM
#   token-md5 run exercises them — it does not. Negative controls (a
#   deliberately wrong .co, built via the hipcc path so the perturbed body
#   compiles) showed bf16_to_f32 and residual_add_f32 change NO tokens in
#   either the mega-kernel or the per-op config: they are load-bearing
#   (inference_gpu.mlr:360 refuses GPU init if bf16_to_f32.co is missing) but
#   not dispatched on the qwen3-0.6B path. qwen3.mlr:2512 routes hidden==1024
#   through the fused gpu_residual_rmsnorm_1024 instead of gpu_resid_add.
#
#   Each therefore has its OWN standalone gate, and these are the only
#   correctness coverage these four kernels have. All four are MANUAL — no
#   harness runs them (tests/run_tests.sh is CPU-only). Run them by hand
#   after touching the emitters:
#     examples/llm/bf16_to_f32_launch.mlr       exhaustive: all 65536 bf16
#         patterns (2 zeros / 254 denormals / 2 infs / 254 NaNs / 32768
#         negatives), bitwise-exact, exits 1 on any mismatch.
#     examples/llm/residual_add_f32_launch.mlr  65536 elems, bitwise-exact,
#         12 hand-picked IEEE edge pairs (signed zeros, cancellation,
#         absorption, the 2^24 ties-to-even boundary) + LCG normals.
#     examples/llm/gemv_f32_launch.mlr          M=K=1024 vs CPU ref:
#         max_abs 7.6e-5, max_rel 3.1e-7.
#     examples/llm/gemm_f32_launch.mlr          M=N=K=512 vs CPU ref:
#         max_abs 4.6e-5, max_rel 3.7e-7.
#   The first two use a BITWISE compare on purpose: both ops are exact in
#   IEEE-754, and a tolerance compare would pass a -0/+0 sign error and would
#   be vacuous over the 254 NaN inputs (NaN != NaN).
#
# Usage:
#   scripts/rebuild_helper_cos.sh [--out DIR | --production] [--hipcc-mks8-16] [path/to/mlrc]
#
#   --out DIR      write every .co into DIR (created if missing). A relative
#                  DIR is relative to the directory you run the script from,
#                  not to the repository.
#   --production   write the production /tmp/*.co the GPU runtime loads.
#                  Only with this flag does the script touch /tmp/*.co.
#   (neither)      write into a fresh private directory (mktemp -d), printed
#                  at the end.
#   --hipcc-mks8-16
#                  opt in to path 4: build qwen3_layer_megakernel_speck8.co
#                  and _speck16.co with hipcc (the PATH's hipcc). Off by
#                  default -- the project rule is no hipcc in our builds --
#                  and also enabled by MLRIFT_HIPCC_MKS8_16=1. Prints a
#                  warning; a missing hipcc or a failed compile fails the run.
#   path/to/mlrc   defaults to $MLRC, else the repository's ./build/mlrc. A
#                  relative path given here or in $MLRC is relative to the
#                  directory you run the script from.
#
# Every emit writes into a private work directory first, and only a
# successful one (rc 0 and a non-empty .co) is moved over the target. A
# failed emit therefore never deletes or truncates the .co already in DIR or
# /tmp: under --production the runtime keeps loading the previous build of
# that kernel, and the run says which one failed.
#
# Exit status: 0 only if every emit succeeded AND wrote a fresh .co (the
# staged file is deleted before its emit, so a stale file from an earlier run
# is never counted); 1 if any emit failed; 2 on a usage error or a refusal.
# Every emit runs even after a failure, so one run reports all of them.

CALLER_PWD="$PWD"
OUT=""
PRODUCTION=0
HIPCC_MKS=0
[ "${MLRIFT_HIPCC_MKS8_16:-0}" = 1 ] && HIPCC_MKS=1
MLRC_ARG=""
while [ $# -gt 0 ]; do
    case "$1" in
        --out)        [ $# -ge 2 ] || { echo "rebuild_helper_cos: --out needs a directory" >&2; exit 2; }
                      OUT="$2"; shift 2 ;;
        --out=*)      OUT="${1#--out=}"; shift ;;
        --production) PRODUCTION=1; shift ;;
        --hipcc-mks8-16) HIPCC_MKS=1; shift ;;
        -h|--help)    sed -n '2,/^OUT=""/p' "$0" | sed '$d'; exit 0 ;;
        -*)           echo "rebuild_helper_cos: unknown option $1" >&2; exit 2 ;;
        *)            [ -z "$MLRC_ARG" ] || { echo "rebuild_helper_cos: more than one compiler path given" >&2; exit 2; }
                      MLRC_ARG="$1"; shift ;;
    esac
done
if [ "$PRODUCTION" = 1 ] && [ -n "$OUT" ]; then
    echo "rebuild_helper_cos: --out and --production are exclusive" >&2; exit 2
fi
# A relative --out, compiler argument or $MLRC names a path from where the
# caller stands; resolve it BEFORE the cd into the repository below. Only the
# default compiler is the repository's own ./build/mlrc.
case "$OUT" in ""|/*) ;; *) OUT="$CALLER_PWD/$OUT" ;; esac
MLRC="${MLRC_ARG:-$MLRC}"
case "$MLRC" in "") MLRC=./build/mlrc; MLRC_REPO=1 ;; /*) ;; *) MLRC="$CALLER_PWD/$MLRC" ;; esac

REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO" || exit 2
[ "${MLRC_REPO:-0}" = 1 ] && MLRC="$REPO/build/mlrc"
[ -x "$MLRC" ] || { echo "rebuild_helper_cos: mlrc not executable: $MLRC" >&2; exit 2; }

if [ "$PRODUCTION" = 1 ]; then
    OUT=/tmp
elif [ -z "$OUT" ]; then
    OUT="$(mktemp -d "${TMPDIR:-/tmp}/rebuild_helper_cos.XXXXXX")" || exit 2
fi
mkdir -p "$OUT" || { echo "rebuild_helper_cos: cannot create $OUT" >&2; exit 2; }
OUT="$(cd "$OUT" && pwd)"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/rebuild_helper_cos_work.XXXXXX")" || exit 2
trap 'rm -rf "$WORK"' EXIT
echo 'fn main() {}' > "$WORK/empty.mlr"
# Every emit writes here first; _emit_run moves a good .co over the target.
STAGE="$WORK/stage"
mkdir -p "$STAGE" || exit 2

NFAIL=0
NFRESH=0
NWANT=0

# stderr is captured, not discarded. A FAILING emit dumps it — previously
# `2>&1` swallowed the compiler's diagnostic along with the noise, so a real
# failure printed only "FAIL <src>" with no reason.
#
# On SUCCESS stderr is suppressed but is NOT empty for every kernel: the
# amdgpu-native recognizers are tried in sequence and each one that declines
# writes a line before the right one matches. Today `gemv_f32` prints 16 ×
# "kernel index prologue must be exactly `block_idx_x()`" and `gemm_f32` 2 ×,
# because those lowerers expect a `block_idx_x()` prologue while gemv/gemm use
# `tid_x()`. rc is 0 and the emitted `.co` is correct — this is probe noise
# from a first-match-wins design, not a diagnosis of the source. It is worth
# fixing in src/format_amdgpu.mlr (a rejection should be silent and only the
# final no-match should speak, so a genuine error is not lost in the noise),
# but that is a compiler change, not a script change.
#
# A success needs rc 0 AND a non-empty .co at the staged path; the staged
# path is deleted first, so a .co left by an earlier run cannot pass for this
# one. Only then is it moved over the target, so a failed emit leaves the
# target as it was (it never deletes a production /tmp/*.co).
_emit_run() {
    # $1 = human label, $2 = the staged .co this emit must write, $3 = the
    # target it is moved to, rest = argv for $MLRC
    local label="$1" staged="$2" target="$3"; shift 3
    local errf="$WORK/err"
    NWANT=$((NWANT + 1))
    rm -f "$staged"
    if "$MLRC" "$@" > /dev/null 2>"$errf"; then
        if [ -s "$staged" ]; then
            if mv -f "$staged" "$target"; then
                echo "  ok  $label"
                NFRESH=$((NFRESH + 1))
                return 0
            fi
            echo "  FAIL $label (cannot move the new .co to $target)" >&2
        else
            echo "  FAIL $label (rc 0 but no fresh .co)" >&2
        fi
    else
        echo "  FAIL $label (rc $?)" >&2
    fi
    sed 's/^/      /' "$errf" >&2
    NFAIL=$((NFAIL + 1))
    return 1
}

emit_flag() {
    # $1 = --emit-amdgpu-<k>  $2 = .co file name in $OUT  (single-flag emit)
    _emit_run "$2" "$STAGE/$2" "$OUT/$2" --arch=x86_64 "$1=$STAGE/$2" "$WORK/empty.mlr"
}

emit_rmsnorm() {
    # $1 = N  $2 = .co file name in $OUT  (the N:path form of the flag)
    _emit_run "$2" "$STAGE/$2" "$OUT/$2" --arch=x86_64 "--emit-amdgpu-rmsnorm-f32-N=$1:$STAGE/$2" "$WORK/empty.mlr"
}

emit_amdgpu_native() {
    # $1 = examples/llm/X.mlr  $2 = stub name → $OUT/<stub>.co (via AST-walker);
    # the host stub binary goes to the work dir and is never run.
    _emit_run "$1 → $2.co" "$STAGE/$2.co" "$OUT/$2.co" --target=amdgpu-native "$1" -o "$STAGE/$2"
    rm -f "$STAGE/$2"
}

emit_mega() {
    # $1 = --emit-amdgpu-<k>-v2  $2 = .co file name in $OUT  $3 = source
    _emit_run "$2" "$STAGE/$2" "$OUT/$2" "$1=$STAGE/$2" "$3"
}

echo "=== output directory: $OUT ==="
echo "=== path 1: single-flag AST-walker emits ==="
emit_flag --emit-amdgpu-gemv-coop-f32                gemv_coop_f32.co
emit_flag --emit-amdgpu-gemv-coop-bf16-f32           gemv_coop_bf16_f32.co
emit_flag --emit-amdgpu-gemv-coop-f32-batched        gemv_coop_f32_batched.co
emit_flag --emit-amdgpu-gemv-coop-bf16-f32-batched   gemv_coop_bf16_f32_batched.co
emit_flag --emit-amdgpu-gemv-coop-q4-0-f32-batched   gemv_coop_q4_0_f32_batched.co
emit_flag --emit-amdgpu-rope-qwen3                   rope_qwen3_f32.co
emit_flag --emit-amdgpu-qkv-split-f32                qkv_split_f32.co
emit_flag --emit-amdgpu-qkv-split-f32-batched        qkv_split_f32_batched.co
emit_flag --emit-amdgpu-qkv-split-f32-14b            qkv_split_f32_14b.co
emit_flag --emit-amdgpu-qkv-split-f32-batched-14b    qkv_split_f32_batched_14b.co
emit_flag --emit-amdgpu-qkv-split-f32-speck4         qkv_split_f32_speck4.co
emit_flag --emit-amdgpu-attn-decode-f32              attn_decode_f32.co
emit_flag --emit-amdgpu-attn-decode-f32-14b          attn_decode_f32_14b.co
emit_flag --emit-amdgpu-attn-decode-f32-speck4       attn_decode_f32_speck4.co
emit_flag --emit-amdgpu-extract-q-qwen3-f32          extract_q_qwen3_f32.co
emit_flag --emit-amdgpu-extract-k-qwen3-f32          extract_k_qwen3_f32.co
emit_flag --emit-amdgpu-extract-k-qwen3-f32-speck4   extract_k_qwen3_f32_speck4.co
emit_flag --emit-amdgpu-insert-k-qwen3-f32           insert_k_qwen3_f32.co
emit_flag --emit-amdgpu-insert-k-qwen3-f32-speck4    insert_k_qwen3_f32_speck4.co
emit_flag --emit-amdgpu-head-extract-f32             head_extract_f32.co
emit_flag --emit-amdgpu-head-insert-f32              head_insert_f32.co
emit_flag --emit-amdgpu-transpose-f32                transpose_f32.co
emit_flag --emit-amdgpu-kv-broadcast-f32             kv_broadcast.co
emit_flag --emit-amdgpu-embedding-lookup-f32         embedding_lookup_f32.co
emit_flag --emit-amdgpu-argmax-logits-f32            argmax_logits_f32.co
emit_flag --emit-amdgpu-qknorm-f32                   qknorm_f32.co
emit_flag --emit-amdgpu-silu-mul-f32-batched         silu_mul_f32_batched.co
emit_rmsnorm 1024 rmsnorm_f32_1024.co
emit_rmsnorm 5120 rmsnorm_f32_5120.co

echo "=== path 2: AST-walker native source-compiles ==="
emit_amdgpu_native examples/llm/bf16_to_f32.mlr      bf16_to_f32
emit_amdgpu_native examples/llm/gemv_f32.mlr         gemv_f32
emit_amdgpu_native examples/llm/gemm_f32.mlr         gemm_f32
emit_amdgpu_native examples/llm/residual_add_f32.mlr residual_add_f32
emit_amdgpu_native examples/llm/silu_mul_f32.mlr     silu_mul_f32

echo "=== mega-kernel .cos ==="
emit_mega --emit-amdgpu-qwen3-megakernel-v2          qwen3_layer_megakernel_v2.co          examples/llm/qwen3_layer_megakernel.mlr
emit_mega --emit-amdgpu-qwen3-megakernel-speck4-v2   qwen3_layer_megakernel_speck4_v2.co   examples/llm/qwen3_layer_megakernel_speck4.mlr
emit_mega --emit-amdgpu-llama-megakernel-v2          llama_layer_megakernel_v2.co          examples/llm/llama_layer_megakernel.mlr
emit_mega --emit-amdgpu-llama-3b-megakernel-v2       llama_3b_layer_megakernel_v2.co       examples/llm/llama_3b_layer_megakernel.mlr
emit_mega --emit-amdgpu-llama-megakernel-speck4-v2   llama_layer_megakernel_speck4_v2.co   examples/llm/llama_layer_megakernel_speck4.mlr
emit_mega --emit-amdgpu-mistral-megakernel-v2        mistral_layer_megakernel_v2.co        examples/llm/mistral_layer_megakernel.mlr

# ── path 4: hipcc compile of the mks8 / mks16 mega-kernels (OPT-IN) ──────
# This VIOLATES the project's "no ROCm / HIP / hipcc in our builds" rule and
# is kept, off by default, only because the runtime still loads the hipcc
# builds: std/inference_gpu.mlr loads /tmp/qwen3_layer_megakernel_speck8.co
# and _speck16.co (symbols qwen3_layer_megakernel_speck8/16). The AST-walker
# emitters --emit-amdgpu-qwen3-megakernel-speck8-v2 / -speck16-v2 exist
# (slices 4.21/4.22, landed as a "scaffold") and emit a .co compile-only, but
# have never been validated on hardware and nothing loads their output, so
# they cannot replace these two yet.
#
#   Consumer: the qwen3-0.6B PLD speculative-decode path, opted into with
#             MLRIFT_NATIVE_MEGAKERNEL=2 + MLRIFT_QWEN3_MEGAKERNEL_SPECK8/16=1
#             + MLRIFT_SPEC_K=8/16 (the 200+ tok/s headline rows).
#   Without them: the driver degrades to the per-op M_eff chain.
#
# The hipcc lines must stay inside the BEGIN/END markers below, behind the
# HIPCC_MKS test: tests/run_tests.sh (no_hipcc_in_production_builds) refuses
# any hipcc invocation in scripts/ outside them. Delete this block once the
# v2 ports are validated and loaded.
# BEGIN hipcc opt-in (path 4)
if [ "$HIPCC_MKS" = 1 ]; then
    echo "=== path 4: hipcc compile of mks8 / mks16 (OPT-IN; violates the no-hipcc rule) ==="
    echo "  WARNING: --hipcc-mks8-16 / MLRIFT_HIPCC_MKS8_16=1 given: running hipcc for" >&2
    echo "           qwen3_layer_megakernel_speck8.co and qwen3_layer_megakernel_speck16.co." >&2
    HIPCC_BIN="$(command -v hipcc || true)"
    for MKS in speck8 speck16; do
        NWANT=$((NWANT + 1))
        CO="$STAGE/qwen3_layer_megakernel_$MKS.co"
        rm -f "$CO"
        if [ -z "$HIPCC_BIN" ]; then
            echo "  FAIL qwen3_layer_megakernel_$MKS.co (hipcc not on PATH)" >&2
            NFAIL=$((NFAIL + 1))
        elif "$HIPCC_BIN" --offload-arch=gfx1100 --genco -O3 "examples/llm/qwen3_layer_megakernel_$MKS.hip.cpp" -o "$CO" > "$WORK/err" 2>&1 && [ -s "$CO" ] \
                && mv -f "$CO" "$OUT/qwen3_layer_megakernel_$MKS.co"; then
            echo "  ok  qwen3_layer_megakernel_$MKS.co  (hipcc)"
            NFRESH=$((NFRESH + 1))
        else
            echo "  FAIL qwen3_layer_megakernel_$MKS.co (hipcc)" >&2
            sed 's/^/      /' "$WORK/err" >&2
            NFAIL=$((NFAIL + 1))
        fi
    done
else
    echo "=== path 4: NOT BUILT: qwen3_layer_megakernel_speck8.co, qwen3_layer_megakernel_speck16.co ==="
    echo "  These two still need the opt-in ROCm compile (no validated AST-walker port),"
    echo "  which is off by default. Without them spec_K=8/16 falls back to the per-op"
    echo "  chain. To build them anyway: --hipcc-mks8-16 or MLRIFT_HIPCC_MKS8_16=1."
fi
# END hipcc opt-in (path 4)

echo
echo "Done. $NFRESH/$NWANT fresh .co written to $OUT, $NFAIL failed."
if [ "$NFAIL" -ne 0 ] || [ "$NFRESH" -ne "$NWANT" ]; then
    exit 1
fi
exit 0
