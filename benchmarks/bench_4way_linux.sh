#!/usr/bin/env bash
set -u
cd "$(dirname "$0")/.."
chmod +x build/cpu_selfhost_mt build/mlrc_linux build/gpu_selfhost_parallel_linux build/gpu_selfhost_hybrid_linux
file build/cpu_selfhost_mt

echo "--- 1. CPU Single-Threaded (mlrc_linux, 3x) ---"
for r in 1 2 3; do
  ./build/mlrc_linux --arch=x86_64 --emit=elf build/mlrc.mlr -o build/tmp_b_st 2>&1 | tail -n 1
done

echo "--- 2. CPU Multi-Core (cpu_selfhost_mt -j8 / -j16 / -j24, 3x each) ---"
for j in 8 16 24; do
  for r in 1 2 3; do
    ./build/cpu_selfhost_mt -j$j build/mlrc.mlr -o build/tmp_b_mt
  done
done

echo "--- 3. Pure-GPU (mlrc_linux --gpu, 3x) ---"
for r in 1 2 3; do
  ./build/mlrc_linux --gpu build/mlrc.mlr -o build/tmp_b_gpu --no-prof | grep -E "TOTAL GPU|TOTAL END|vram" | tr "\n" " "; echo ""
done

echo "--- 4. Hybrid CPU+GPU (mlrc_linux --hybrid, 3x) ---"
for r in 1 2 3; do
  ./build/mlrc_linux --hybrid build/mlrc.mlr -o build/tmp_b_hyb 2>&1 | grep -E "TOTAL END|vram" | tr "\n" " "; echo ""
done

echo "--- 5-WAY SHA256 VERIFICATION (Linux ELF64) ---"
sha256sum build/mlrc_linux build/tmp_b_st build/tmp_b_mt build/tmp_b_gpu build/tmp_b_hyb
rm -f build/tmp_b_st build/tmp_b_mt build/tmp_b_gpu build/tmp_b_hyb
