#!/bin/sh
# scripts/cuda_linux_gate.sh — the NVIDIA slice-0 gate, on native Linux.
#
# Builds the compiler and both Tier-3 launchers, checks the emitted PTX against
# the checked-in golden, and runs both on the GPU. Exits 0 only if everything
# passed. The full write-up, including what each failure message means and what
# to update after a green run, is docs/CUDA_LINUX_PROCEDURE.md.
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

# WSL2 IS DETECTED AND SAID OUT LOUD, and this is not decoration. This script
# was first run under WSL2 and cheerfully printed "NATIVE LINUX: both launchers
# GREEN" -- a claim it had no way to support. WSL2's libcuda.so.1 is a
# passthrough shim over the WINDOWS kernel-mode driver: a real Driver API on a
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

for f in nvptx_add_smoke nvptx_golden_exec; do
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

echo
if [ "$IS_WSL" = "1" ]; then
    echo "WSL2: both launchers GREEN."
    echo "  signals:$WSL_SIGNALS"
    echo "This is NOT native-Linux evidence. WSL2's libcuda.so.1 is a passthrough shim"
    echo "over the Windows kernel-mode driver. Run this on a booted Linux kernel with"
    echo "the NVIDIA module loaded to close that gap. If you record this run anywhere,"
    echo "record it as WSL2 -- tests/golden/nvptx_hw_validated.md5 already has a WSL2"
    echo "block and a separate, still-empty native-Linux one."
    exit 0
fi
echo "NATIVE LINUX: both launchers GREEN"
echo "  platform label for the record: $PLATFORM_LABEL"
echo "Record it: tests/golden/nvptx_hw_validated.md5, docs/CUDA_API.md, README.md."
echo "Do NOT re-seed the hashes -- an unmodified checkout reproduces the pinned bytes."
