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
#   examples/silu_avx2_test.mlr  -- f32/f64 math incl. exp/silu; by far the
#                                    most sensitive member (103-181 KiB)
#   examples/fcmp_nan_smoke.mlr  -- float compares and NaN paths
#   examples/struct_arrays.mlr   -- structs and struct arrays
#   examples/slices.mlr          -- slice parameters, load*/store*
# No float-printing program belongs in this corpus: --legacy refuses
# println of a float outright, so such a program would fail two of the four
# configs by design, not by a real regression.
#
# Usage: scripts/byte_identity_x4.sh [--mlrc PATH] [-o OUTFILE]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MLRC="$REPO_ROOT/build/mlrc"
OUTFILE=""

while [ $# -gt 0 ]; do
    case "$1" in
        --mlrc) MLRC="$2"; shift 2 ;;
        -o) OUTFILE="$2"; shift 2 ;;
        *) echo "usage: $0 [--mlrc PATH] [-o OUTFILE]" >&2; exit 2 ;;
    esac
done

CORPUS=(
    "examples/silu_avx2_test.mlr"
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
        emit "$(printf '%-32s %-14s size=%-8s md5=%s' "$src" "$cfgname" "$sz" "$md5")"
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
emit "byte_identity_x4: PASS ($(( ${#CORPUS[@]} * ${#CONFIGS[@]} )) (source, config) pairs)"
