#!/bin/sh
# scripts/cuda_linux_gate.sh — the NVIDIA Tier-3 gate (the two slice-0
# launchers, the two stage-1 launchers and the three stage-2 launchers), on
# native Linux.
#
# Builds the compiler and all SEVEN Tier-3 launchers, checks the smoke
# launcher's emitted PTX against the checked-in golden, and runs all seven on
# the GPU. Exits 0 only if everything passed. The full write-up, including
# what each failure message means and what to update after a green run, is
# docs/CUDA_LINUX_PROCEDURE.md.
#
# Run from anywhere; it locates the repo itself.
#
# NO CUDA TOOLKIT IS NEEDED -- no nvcc, no ptxas, no headers, no libcudart. The
# display driver's own JIT compiles the PTX. What IS needed is libcuda.so.1,
# which comes from the kernel-mode driver package.
#
# `set -e` is what makes this a gate rather than a transcript: every command
# below exits non-zero on failure, so the final line is only ever reached after
# all of them succeeded.
set -e

REPO=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$REPO"

# THE CHECKOUT MUST BE THE CHECKOUT THE MANIFEST PINS, AND THIS IS CHECKED
# BEFORE ANYTHING RUNS.
#
# WHY IT IS HERE RATHER THAN LEFT TO THE SUITE. docs/CUDA_LINUX_PROCEDURE.md
# tells you to fill in the manifest's native-Linux block after a green run and
# explicitly NOT to re-seed the hashes -- which is only sound if the sources
# that ran are the sources those hashes describe. Without this check, a native
# run on a locally modified std/cuda.mlr or std/exe_path.mlr would be recorded
# as validating pinned bytes that never executed. That is the same class of
# defect the suite closes with cuda_support_sources_drift, and leaving it open
# in the script that PRODUCES the next manifest entry is worse, because the
# next entry is the one nobody else can reproduce.
#
# The suite's own rows check the same files; this is not redundant with
# them, because the person running this script on a USB-booted box is not
# running `make test` first, and the failure it prevents is silent.
echo "=== checkout vs the hardware manifest ==="
MAN=tests/golden/nvptx_hw_validated.md5
MAN_BAD=0
for PAIR in \
    "source_nvptx_add_smoke:examples/nvptx_add_smoke.mlr" \
    "source_nvptx_golden_exec:examples/nvptx_golden_exec.mlr" \
    "source_nvptx_golden_ref:examples/nvptx_golden_ref.mlr" \
    "source_nvptx_stage1_exec:examples/nvptx_stage1_exec.mlr" \
    "source_nvptx_stage1_silu_mul_exec:examples/nvptx_stage1_silu_mul_exec.mlr" \
    "source_nvptx_stage1_ref:examples/nvptx_stage1_ref.mlr" \
    "source_nvptx_stage2_norm_exec:examples/nvptx_stage2_norm_exec.mlr" \
    "source_nvptx_stage2_n128_exec:examples/nvptx_stage2_n128_exec.mlr" \
    "source_nvptx_stage2_qknorm_exec:examples/nvptx_stage2_qknorm_exec.mlr" \
    "source_nvptx_stage2_ref:examples/nvptx_stage2_ref.mlr" \
    "source_std_cuda:std/cuda.mlr" \
    "source_std_exe_path:std/exe_path.mlr" \
    "source_std_io:std/io.mlr"; do
    KEY=${PAIR%%:*}
    REL=${PAIR#*:}
    WANT=$(LC_ALL=C awk -v k="$KEY" '$1==k{print $2}' "$MAN")
    GOT=$(LC_ALL=C md5sum < "$REL" | cut -d' ' -f1)
    if [ -z "$WANT" ]; then
        echo "  $REL  $GOT  -- NO ENTRY '$KEY' IN $MAN"
        MAN_BAD=1
    elif [ "$WANT" = "$GOT" ]; then
        echo "  $REL  $GOT  ok"
    else
        echo "  $REL  $GOT  != pinned $WANT"
        MAN_BAD=1
    fi
done
if [ "$MAN_BAD" = "1" ]; then
    echo
    echo "This checkout is NOT the one $MAN describes."
    echo "A green run from here would certify bytes that never executed, so it stops now."
    echo "Either check out the pinned sources, or -- if the edits are deliberate -- run the"
    echo "full procedure and RE-SEED the manifest from what you actually ran, per its own"
    echo "header. Do not fill in the native-Linux block from a modified tree."
    exit 1
fi

# WSL2 IS DETECTED AND SAID OUT LOUD, and this is not decoration. This script
# was first run under WSL2 and cheerfully printed "NATIVE LINUX: both launchers
# GREEN" (there were two launchers then) -- a claim it had no way to support.
# WSL2's libcuda.so.1 is a passthrough shim over the WINDOWS kernel-mode driver:
# a real Driver API on a
# real GPU, exercising every line of the Linux path this project owns, and no
# evidence at all about a native Linux driver. The script must not be able to
# generate that sentence on the wrong machine.
# THREE INDEPENDENT SIGNALS, and the script says which ones fired, because a
# single one can be defeated: /proc/version is a string a custom kernel build
# controls, binfmt_misc can be unmounted, and /usr/lib/wsl/lib is just a
# directory. Any one of them is enough to refuse the native-Linux claim -- the
# failure mode that matters is calling WSL2 "native", never the reverse.
WSL_SIGNALS=""
IS_WSL=0
if [ -e /proc/sys/fs/binfmt_misc/WSLInterop ]; then
    WSL_SIGNALS="$WSL_SIGNALS binfmt_misc/WSLInterop"; IS_WSL=1
fi
if grep -qi 'microsoft' /proc/version 2>/dev/null; then
    WSL_SIGNALS="$WSL_SIGNALS /proc/version"; IS_WSL=1
fi
if [ -d /usr/lib/wsl/lib ]; then
    WSL_SIGNALS="$WSL_SIGNALS /usr/lib/wsl/lib"; IS_WSL=1
fi

echo "=== host ==="
uname -m
uname -r
if [ "$IS_WSL" = "1" ]; then
    echo "*** WSL2 DETECTED (signals:$WSL_SIGNALS) ***"
    echo "*** This run CANNOT certify native Linux. See the note at the end.  ***"
    PLATFORM_LABEL="WSL2"
else
    echo "no WSL signal (checked /proc/sys/fs/binfmt_misc/WSLInterop, /proc/version, /usr/lib/wsl/lib)"
    PLATFORM_LABEL="native Linux"
fi
if ! ldconfig -p 2>/dev/null | grep -q 'libcuda\.so\.1'; then
    echo "libcuda.so.1 is not on the loader path."
    echo "It ships with the NVIDIA KERNEL-MODE DRIVER package (nvidia-driver-<ver> on"
    echo "Debian/Ubuntu, nvidia-utils on Arch), NOT with the CUDA toolkit."
    exit 1
fi
ldconfig -p | grep 'libcuda\.so\.1'
nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>/dev/null \
    || echo "(nvidia-smi absent; not required)"

echo "=== build ==="
make build

for f in nvptx_add_smoke nvptx_golden_exec nvptx_stage1_exec nvptx_stage1_silu_mul_exec \
         nvptx_stage2_norm_exec nvptx_stage2_n128_exec nvptx_stage2_qknorm_exec; do
    ./build/mlrc --arch=x86_64 --target=nvptx "examples/$f.mlr" -o "/tmp/$f"
done

# The sidecar has to be the SAME BYTES as the checked-in golden, or a green run
# below says something about this build only and nothing about the fixture.
echo "=== sidecar vs golden ==="
LC_ALL=C cmp /tmp/nvptx_add_smoke.ptx tests/golden/nvptx_add_f32.ptx
echo "sidecar == golden"

echo "=== run ==="
/tmp/nvptx_add_smoke
/tmp/nvptx_golden_exec
/tmp/nvptx_stage1_exec
/tmp/nvptx_stage1_silu_mul_exec
/tmp/nvptx_stage2_norm_exec
/tmp/nvptx_stage2_n128_exec
/tmp/nvptx_stage2_qknorm_exec

echo
if [ "$IS_WSL" = "1" ]; then
    echo "WSL2: all seven launchers GREEN."
    echo "  signals:$WSL_SIGNALS"
    echo "This is NOT native-Linux evidence. WSL2's libcuda.so.1 is a passthrough shim"
    echo "over the Windows kernel-mode driver. Run this on a booted Linux kernel with"
    echo "the NVIDIA module loaded to close that gap. If you record this run anywhere,"
    echo "record it as WSL2 -- tests/golden/nvptx_hw_validated.md5 already has a WSL2"
    echo "block and a separate, still-empty native-Linux one."
    exit 0
fi
echo "NATIVE LINUX: all seven launchers GREEN"
echo "  platform label for the record: $PLATFORM_LABEL"
echo "Record it: tests/golden/nvptx_hw_validated.md5, docs/CUDA_API.md, README.md."
echo "Do NOT re-seed the hashes -- an unmodified checkout reproduces the pinned bytes."
