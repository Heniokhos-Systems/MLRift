#!/usr/bin/env bash
# Byte-identity gate: proves a change to the compiler produced no change to
# codegen or emitted output, by a named, re-runnable command instead of a
# manual per-branch md5 ritual (which is what this replaces -- neither
# Makefile nor tests/run_tests.sh had anything that did this before).
#
# Emits a pinned corpus under four codegen configurations and prints one
# md5 per (source, config) in a fixed, deterministic order. Diff a later
# run's output against a saved baseline; any difference is either an
# intended codegen change (expected, and the baseline should be
# regenerated) or a regression (investigate before regenerating).
#
# Corpus (measured; deliberately NOT tests/golden/*.mlr -- all 13 of those
# are `@kernel` goldens that compile to a ~180-byte host stub under all four
# configs, since a @kernel body is never lowered on the host path, so they
# have zero discriminating power for this purpose):
#   examples/qwen3_generate_cpu.mlr -- the Qwen3 CPU forward pass (f32
#                                    matmul, rmsnorm, rope, softmax) plus
#                                    the BPE tokenizer; by far the largest
#                                    member (143-220 KiB)
#   examples/fcmp_nan_smoke.mlr  -- float compares and NaN paths
#   examples/struct_arrays.mlr   -- structs and struct arrays
#   examples/slices.mlr          -- slice parameters, load*/store*
# examples/silu_avx2_test.mlr was the large member until the compiler
# began refusing @dynamic extern on arm64 (#770): it imports 17 @dynamic
# symbols, so it no longer builds for the two arm64 configs.
# No float-printing program belongs in this corpus: --legacy refuses
# println of a float outright, so such a program would fail two of the four
# configs by design, not by a real regression.
#
# Usage:
#   scripts/byte_identity_x4.sh [--mlrc PATH] [-o OUTFILE]
#   scripts/byte_identity_x4.sh --check [BASELINE]   # diff against a saved baseline
#   scripts/byte_identity_x4.sh --update-baseline [BASELINE]   # (re)write it
#
# The tracked baseline lives at tests/golden/byte_identity_x4_baseline.txt.
# `--check` (no BASELINE arg) reads that file, runs the corpus fresh, and
# fails with a line-by-line diff if any (source, config) md5 changed or if
# a pair present in one side is missing from the other -- this is the "diff
# a later run's output against a saved baseline" step the paragraph above
# promises, made a real, re-runnable command instead of a step a person
# has to remember and do by hand.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MLRC="$REPO_ROOT/build/mlrc"
OUTFILE=""
DEFAULT_BASELINE="$REPO_ROOT/tests/golden/byte_identity_x4_baseline.txt"
MODE="run"
BASELINE="$DEFAULT_BASELINE"

while [ $# -gt 0 ]; do
    case "$1" in
        --mlrc) MLRC="$2"; shift 2 ;;
        -o) OUTFILE="$2"; shift 2 ;;
        --check)
            MODE="check"
            shift
            if [ $# -gt 0 ] && [[ "$1" != -* ]]; then BASELINE="$1"; shift; fi
            ;;
        --update-baseline)
            MODE="update-baseline"
            shift
            if [ $# -gt 0 ] && [[ "$1" != -* ]]; then BASELINE="$1"; shift; fi
            ;;
        *) echo "usage: $0 [--mlrc PATH] [-o OUTFILE] | --check [BASELINE] | --update-baseline [BASELINE]" >&2; exit 2 ;;
    esac
done

CORPUS=(
    "examples/qwen3_generate_cpu.mlr"
    "examples/fcmp_nan_smoke.mlr"
    "examples/struct_arrays.mlr"
    "examples/slices.mlr"
)

# name, arch, extra-flag(s)
CONFIGS=(
    "x86_64|x86_64|"
    "x86_64-legacy|x86_64|--legacy"
    "arm64|arm64|"
    "arm64-legacy|arm64|--legacy"
)

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

emit() { if [ -n "$OUTFILE" ]; then echo "$1" >> "$OUTFILE"; else echo "$1"; fi }

if [ -n "$OUTFILE" ]; then : > "$OUTFILE"; fi

emit "# byte_identity_x4 -- one md5 per (source, config), deterministic order"
emit "# mlrc: $MLRC"

declare -A SIZE
declare -A MD5
FAIL=0
RECORD_LINES=()

for src in "${CORPUS[@]}"; do
    src_path="$REPO_ROOT/$src"
    if [ ! -f "$src_path" ]; then
        echo "FAIL: corpus member missing: $src" >&2
        FAIL=1
        continue
    fi
    for cfgspec in "${CONFIGS[@]}"; do
        IFS='|' read -r cfgname arch flag <<<"$cfgspec"
        out="$WORKDIR/$(basename "$src" .mlr)__$cfgname"
        # shellcheck disable=SC2086
        if ! "$MLRC" "$src_path" --arch="$arch" $flag -o "$out" >"$WORKDIR/build.log" 2>&1; then
            echo "FAIL: compile failed for $src config=$cfgname" >&2
            cat "$WORKDIR/build.log" >&2
            FAIL=1
            continue
        fi
        sz=$(stat -c%s "$out")
        md5=$(md5sum "$out" | cut -d' ' -f1)
        SIZE["$src|$cfgname"]=$sz
        MD5["$src|$cfgname"]=$md5
        record="$(printf '%-32s %-14s size=%-8s md5=%s' "$src" "$cfgname" "$sz" "$md5")"
        RECORD_LINES+=("$record")
        emit "$record"
    done
done

emit ""
emit "# self-check: every artifact > 1 KiB, >=1 member > 50 KiB, 4 md5s per source distinct"

any_over_50k=0
for src in "${CORPUS[@]}"; do
    md5s=()
    for cfgspec in "${CONFIGS[@]}"; do
        IFS='|' read -r cfgname _ _ <<<"$cfgspec"
        key="$src|$cfgname"
        sz="${SIZE[$key]:-0}"
        if [ "$sz" -le 1024 ]; then
            echo "FAIL: $src config=$cfgname size=$sz bytes, not > 1 KiB" >&2
            FAIL=1
        fi
        if [ "$sz" -gt 51200 ]; then
            any_over_50k=1
        fi
        md5s+=("${MD5[$key]:-MISSING}")
    done
    uniq_count=$(printf '%s\n' "${md5s[@]}" | sort -u | wc -l)
    if [ "$uniq_count" -ne 4 ]; then
        echo "FAIL: $src has only $uniq_count distinct md5(s) across the 4 configs (want 4): ${md5s[*]}" >&2
        FAIL=1
    fi
done

if [ "$any_over_50k" -ne 1 ]; then
    echo "FAIL: no corpus member exceeds 50 KiB in any config -- corpus has degenerated" >&2
    FAIL=1
fi

if [ "$FAIL" -ne 0 ]; then
    emit "byte_identity_x4: FAIL"
    exit 1
fi

if [ "$MODE" = "update-baseline" ]; then
    mkdir -p "$(dirname "$BASELINE")"
    printf '%s\n' "${RECORD_LINES[@]}" > "$BASELINE"
    echo "byte_identity_x4: wrote $(( ${#CORPUS[@]} * ${#CONFIGS[@]} )) record(s) to $BASELINE"
    exit 0
fi

if [ "$MODE" = "check" ]; then
    if [ ! -f "$BASELINE" ]; then
        echo "FAIL: baseline file not found: $BASELINE" >&2
        exit 1
    fi
    # Compare per (source, config) md5, not raw text: robust to whitespace/
    # column-width differences, and pinpoints exactly which pair moved.
    CHECK_FAIL=0
    declare -A BASE_MD5
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        bsrc=$(awk '{print $1}' <<<"$line")
        bcfg=$(awk '{print $2}' <<<"$line")
        bmd5=$(awk '{print $4}' <<<"$line" | sed 's/^md5=//')
        BASE_MD5["$bsrc|$bcfg"]="$bmd5"
    done < "$BASELINE"
    for src in "${CORPUS[@]}"; do
        for cfgspec in "${CONFIGS[@]}"; do
            IFS='|' read -r cfgname _ _ <<<"$cfgspec"
            key="$src|$cfgname"
            cur="${MD5[$key]:-MISSING}"
            base="${BASE_MD5[$key]:-MISSING}"
            if [ "$base" = "MISSING" ]; then
                echo "FAIL: $src config=$cfgname has no baseline entry in $BASELINE" >&2
                CHECK_FAIL=1
            elif [ "$cur" != "$base" ]; then
                echo "FAIL: $src config=$cfgname md5 changed: baseline=$base current=$cur" >&2
                CHECK_FAIL=1
            fi
            unset 'BASE_MD5[$key]'
        done
    done
    for leftover in "${!BASE_MD5[@]}"; do
        echo "FAIL: baseline has $leftover but the current corpus/config set does not" >&2
        CHECK_FAIL=1
    done
    if [ "$CHECK_FAIL" -ne 0 ]; then
        echo "byte_identity_x4 --check: FAIL (diff against $BASELINE)" >&2
        exit 1
    fi
    echo "byte_identity_x4 --check: PASS (matches $BASELINE, $(( ${#CORPUS[@]} * ${#CONFIGS[@]} )) pairs)"
    exit 0
fi

emit "byte_identity_x4: PASS ($(( ${#CORPUS[@]} * ${#CONFIGS[@]} )) (source, config) pairs)"
