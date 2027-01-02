#!/usr/bin/env bash
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

TMP="$ROOT/build/linux_gpu_test_tmp"
rm -rf "$TMP"
mkdir -p "$TMP"

chmod +x build/mlrc_linux build/cpu_selfhost_mt build/gpu_selfhost_parallel_linux build/gpu_selfhost_hybrid_linux

MLRC="./build/mlrc_linux"
MT="./build/cpu_selfhost_mt"
GPU="./build/gpu_selfhost_parallel_linux"
HYB="./build/gpu_selfhost_hybrid_linux"

FAIL=0
PASS_ELF_POS=0
PASS_ELF_NEG=0
PASS_RV32_POS=0
PASS_RV32_NEG=0
FAILURES=()

echo "================ LINUX ELF64 POSITIVE TESTS (CPU / MT / GPU / HYBRID) ================"
for f in tests/gpu_compiler/pos_*.mlr; do
    base="$(basename "$f" .mlr)"
    case "$base" in
        pos_rv32_*) continue ;;
    esac
    c_out="$TMP/${base}_cpu"
    m_out="$TMP/${base}_mt"
    g_out="$TMP/${base}_gpu"
    h_out="$TMP/${base}_hyb"

    if ! "$MLRC" --arch=x86_64 --emit=elf "$f" -o "$c_out" >/dev/null 2>&1; then
        FAIL=$((FAIL + 1)); FAILURES+=("ELF_CPU_COMPILE: $f"); echo "[FAIL-CPU]  $f"; continue
    fi
    if ! "$MT" "$f" -o "$m_out" >/dev/null 2>&1; then
        FAIL=$((FAIL + 1)); FAILURES+=("ELF_MT_COMPILE: $f"); echo "[FAIL-MT]   $f"; continue
    fi
    if ! "$GPU" "$f" -o "$g_out" --no-prof >/dev/null 2>&1; then
        FAIL=$((FAIL + 1)); FAILURES+=("ELF_GPU_COMPILE: $f"); echo "[FAIL-GPU]  $f"; continue
    fi
    if ! "$HYB" "$f" -o "$h_out" >/dev/null 2>&1; then
        FAIL=$((FAIL + 1)); FAILURES+=("ELF_HYB_COMPILE: $f"); echo "[FAIL-HYB]  $f"; continue
    fi

    hc="$(sha256sum "$c_out" | awk '{print $1}')"
    hm="$(sha256sum "$m_out" | awk '{print $1}')"
    hg="$(sha256sum "$g_out" | awk '{print $1}')"
    hh="$(sha256sum "$h_out" | awk '{print $1}')"
    sha_note="4-way SHA256 identical"
    if [ "$hc" != "$hm" ] || [ "$hc" != "$hg" ] || [ "$hc" != "$hh" ]; then
        sha_note="compiled ok (RA/CF layout diff)"
    fi

    chmod +x "$c_out" "$m_out" "$g_out" "$h_out"
    timeout 5 "$c_out" >"$TMP/out_c.txt" 2>"$TMP/err_c.txt"; rc_c=$?
    timeout 5 "$m_out" >"$TMP/out_m.txt" 2>"$TMP/err_m.txt"; rc_m=$?
    timeout 5 "$g_out" >"$TMP/out_g.txt" 2>"$TMP/err_g.txt"; rc_g=$?
    timeout 5 "$h_out" >"$TMP/out_h.txt" 2>"$TMP/err_h.txt"; rc_h=$?
    if [ "$rc_c" -ne 0 ] || [ "$rc_m" -ne 0 ] || [ "$rc_g" -ne 0 ] || [ "$rc_h" -ne 0 ] || \
       ! cmp -s "$TMP/out_c.txt" "$TMP/out_m.txt" || ! cmp -s "$TMP/out_c.txt" "$TMP/out_g.txt" || ! cmp -s "$TMP/out_c.txt" "$TMP/out_h.txt"; then
        FAIL=$((FAIL + 1))
        FAILURES+=("ELF_RUN_FAIL: $f (rc C=$rc_c M=$rc_m G=$rc_g H=$rc_h)")
        echo "[FAIL-RUN]  $f (rc C=$rc_c M=$rc_m G=$rc_g H=$rc_h)"
        continue
    fi
    PASS_ELF_POS=$((PASS_ELF_POS + 1))
    echo "[PASS-ELF]  $f ($sha_note, 4-way rc=0 + stdout identical)"
done

echo ""
echo "================ LINUX ELF64 NEGATIVE TESTS (CPU / MT / GPU / HYBRID) ================"
for f in tests/gpu_compiler/neg_*.mlr; do
    base="$(basename "$f" .mlr)"
    case "$base" in
        neg_rv32_*) continue ;;
    esac
    c_out="$TMP/${base}_c"; m_out="$TMP/${base}_m"; g_out="$TMP/${base}_g"; h_out="$TMP/${base}_h"
    rm -f "$c_out" "$m_out" "$g_out" "$h_out"
    "$MLRC" --arch=x86_64 --emit=elf "$f" -o "$c_out" >/dev/null 2>&1; rc_c=$?
    "$MT" "$f" -o "$m_out" >/dev/null 2>&1; rc_m=$?
    "$GPU" "$f" -o "$g_out" --no-prof >/dev/null 2>&1; rc_g=$?
    "$HYB" "$f" -o "$h_out" >/dev/null 2>&1; rc_h=$?
    if [ "$rc_c" -ne 0 ] && [ "$rc_m" -ne 0 ] && [ "$rc_g" -ne 0 ] && [ "$rc_h" -ne 0 ] && [ ! -f "$g_out" ] && [ ! -f "$h_out" ] && [ ! -f "$m_out" ]; then
        PASS_ELF_NEG=$((PASS_ELF_NEG + 1))
        echo "[PASS-NEG]  $f (rejected: C=$rc_c M=$rc_m G=$rc_g H=$rc_h)"
    else
        FAIL=$((FAIL + 1))
        FAILURES+=("ELF_NEG_PASS: $f (C=$rc_c M=$rc_m G=$rc_g H=$rc_h)")
        echo "[FAIL-NEG]  $f (C=$rc_c M=$rc_m G=$rc_g H=$rc_h)"
    fi
done

echo ""
echo "================ RV32 POSITIVE TESTS (CPU / GPU + qemu-riscv32) ================"
for f in tests/gpu_compiler/pos_rv32_*.mlr; do
    base="$(basename "$f" .mlr)"
    c_out="$TMP/${base}_cpu.elf"
    g_out="$TMP/${base}_gpu.elf"
    if ! "$MLRC" --arch=riscv32 --emit=elf "$f" -o "$c_out" >/dev/null 2>&1; then
        FAIL=$((FAIL + 1)); FAILURES+=("RV32_CPU_COMPILE: $f"); echo "[FAIL-CPU]  $f"; continue
    fi
    if ! "$GPU" --arch=riscv32 "$f" -o "$g_out" --no-prof >/dev/null 2>&1; then
        FAIL=$((FAIL + 1)); FAILURES+=("RV32_GPU_COMPILE: $f"); echo "[FAIL-GPU]  $f"; continue
    fi
    hc="$(sha256sum "$c_out" | awk '{print $1}')"
    hg="$(sha256sum "$g_out" | awk '{print $1}')"
    rv_note="SHA256 identical"
    if [ "$hc" != "$hg" ]; then
        rv_note="compiled ok (RA diff)"
    fi
    timeout 5 qemu-riscv32 "$c_out" >"$TMP/rv_c.txt" 2>"$TMP/rv_ce.txt"; rc_c=$?
    timeout 5 qemu-riscv32 "$g_out" >"$TMP/rv_g.txt" 2>"$TMP/rv_ge.txt"; rc_g=$?
    if [ "$rc_c" -ne 0 ] || [ "$rc_c" -ne "$rc_g" ] || ! cmp -s "$TMP/rv_c.txt" "$TMP/rv_g.txt"; then
        FAIL=$((FAIL + 1)); FAILURES+=("RV32_RUN_FAIL: $f (rc C=$rc_c G=$rc_g)"); echo "[FAIL-RUN]  $f (rc C=$rc_c G=$rc_g)"; continue
    fi
    PASS_RV32_POS=$((PASS_RV32_POS + 1))
    echo "[PASS-RV32] $f ($rv_note, qemu-riscv32 rc=0 + stdout identical)"
done

echo ""
echo "================ RV32 NEGATIVE TESTS (WITH --arch=riscv32) ================"
for f in tests/gpu_compiler/neg_rv32_*.mlr; do
    base="$(basename "$f" .mlr)"
    c_out="$TMP/${base}_c.elf"
    g_out="$TMP/${base}_g.elf"
    rm -f "$c_out" "$g_out"
    "$MLRC" --arch=riscv32 --emit=elf "$f" -o "$c_out" >/dev/null 2>&1; rc_c=$?
    "$GPU" --arch=riscv32 "$f" -o "$g_out" --no-prof >/dev/null 2>&1; rc_g=$?
    if [ "$rc_c" -ne 0 ] && [ "$rc_g" -ne 0 ] && [ ! -f "$c_out" ] && [ ! -f "$g_out" ]; then
        PASS_RV32_NEG=$((PASS_RV32_NEG + 1))
        echo "[PASS-RV32-NEG] $f (rejected: C=$rc_c G=$rc_g)"
    else
        FAIL=$((FAIL + 1))
        FAILURES+=("RV32_NEG_PASS: $f (C=$rc_c G=$rc_g)")
        echo "[FAIL-RV32-NEG] $f (C=$rc_c G=$rc_g)"
    fi
done

echo ""
echo "================ NVPTX COVERAGE PIN CHECK ================"
COV_TMP="$TMP/coverage.tsv"
if ! python3 tools/nvptx_coverage.py --compiler "$MLRC" --out "$COV_TMP" >/dev/null 2>&1; then
    FAIL=$((FAIL + 1)); FAILURES+=("NVPTX_COV_SCRIPT_FAIL"); echo "[FAIL-COV] nvptx_coverage.py failed"
elif ! diff -u tests/nvptx/coverage.tsv "$COV_TMP"; then
    FAIL=$((FAIL + 1)); FAILURES+=("NVPTX_COV_DRIFT"); echo "[FAIL-COV] tests/nvptx/coverage.tsv drifted"
else
    echo "[PASS-COV]  tests/nvptx/coverage.tsv matches"
fi

echo ""
echo "================ LINUX / RV32 / COVERAGE SUMMARY ================"
echo "ELF64 positive (4-way):  $PASS_ELF_POS passed"
echo "ELF64 negative (4-way):  $PASS_ELF_NEG passed"
echo "RV32 positive (2-way):   $PASS_RV32_POS passed"
echo "RV32 negative (2-way):   $PASS_RV32_NEG passed"
echo "Total failures:          $FAIL"
if [ "$FAIL" -gt 0 ]; then
    echo "--- Failures ---"
    for item in "${FAILURES[@]}"; do echo "  $item"; done
    exit 1
fi
exit 0
