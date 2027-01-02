#!/usr/bin/env bash
set -u
export PATH="$HOME/.cargo/bin:$PATH"
cd "$(dirname "$0")/../.."
chmod +x build/mlrc_linux build/cpu_selfhost_mt build/gpu_selfhost_parallel_linux build/gpu_selfhost_hybrid_linux

time_ms() {
  local label="$1"; shift
  local t0 t1 rc ms
  t0=$(date +%s%N)
  "$@" >/dev/null 2>&1
  rc=$?
  t1=$(date +%s%N)
  ms=$(( (t1 - t0) / 1000000 ))
  echo "COMPILE [$label]: ${ms} ms (rc=$rc)"
  return $rc
}

echo "=== COMPILE TIMES (bench_algos: 7 algorithms) ==="
time_ms "mlrc-cpu-st"   ./build/mlrc_linux --arch=x86_64 --emit=elf benchmarks/algos/bench_algos.mlr -o build/bench_mlr_st
time_ms "mlrc-cpu-mt"   ./build/cpu_selfhost_mt -j8 benchmarks/algos/bench_algos.mlr -o build/bench_mlr_mt
time_ms "mlrc-gpu"      ./build/mlrc_linux --gpu benchmarks/algos/bench_algos.mlr -o build/bench_mlr_gpu --no-prof
time_ms "mlrc-hybrid"   ./build/mlrc_linux --hybrid benchmarks/algos/bench_algos.mlr -o build/bench_mlr_hyb
time_ms "gcc-O0"        gcc -O0 benchmarks/algos/bench_algos.c -o build/bench_gcc_o0
time_ms "gcc-O2"        gcc -O2 benchmarks/algos/bench_algos.c -o build/bench_gcc_o2
time_ms "rustc-O0"      rustc -C opt-level=0 benchmarks/algos/bench_algos.rs -o build/bench_rust_o0
time_ms "rustc-O2"      rustc -C opt-level=2 benchmarks/algos/bench_algos.rs -o build/bench_rust_o2

chmod +x build/bench_mlr_st build/bench_mlr_mt build/bench_mlr_gpu build/bench_mlr_hyb
echo ""
echo "=== 4-WAY MLRift SHA256 (CPU-ST == CPU-MT == GPU == Hybrid) ==="
sha256sum build/bench_mlr_st build/bench_mlr_mt build/bench_mlr_gpu build/bench_mlr_hyb
echo ""
echo "=== BINARY SIZES ==="
ls -lh build/bench_mlr_gpu build/bench_gcc_o0 build/bench_gcc_o2 build/bench_rust_o0 build/bench_rust_o2

echo ""
echo "=== RUNTIME BENCHMARKS (exact same algorithms & checksums) ==="
for pair in "MLRift (ST=MT=GPU=Hybrid):build/bench_mlr_gpu" "GCC-O0:build/bench_gcc_o0" "GCC-O2:build/bench_gcc_o2" "Rustc-O0:build/bench_rust_o0" "Rustc-O2:build/bench_rust_o2"; do
  name="${pair%%:*}"
  bin="${pair#*:}"
  echo "--- $name ---"
  "./$bin"
done
