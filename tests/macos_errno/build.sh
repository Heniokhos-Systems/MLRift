#!/bin/bash
# build.sh MLRC OUT -- cross-build MLRift's real-macOS probes (#651) into OUT for run_macos.sh:
# darwin_nums.mlr (KernRift #620 L3), gtod.mlr (#618), time_basic.mlr and w_sleep.mlr (#619) and
# tests/fixtures/io_read_line_eof.mlr (KernRift #637 #644 #645 #655), for both macOS arches, IR
# and --legacy. MLRC is a Linux mlrc. Names: OUT/<program>-<arch>-<ir|legacy>; OUT/run_macos.sh
# is copied beside them.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
MLRC=$(realpath "$1"); mkdir -p "$2"; OUT=$(cd "$2" && pwd)
cd "$HERE"                       # time_basic.mlr and w_sleep.mlr import ../../std/time.mlr
for arch in x86_64 arm64; do
    for be in ir legacy; do
        f=; [ $be = legacy ] && f=--legacy
        "$MLRC" $f --arch=$arch --emit=macho darwin_nums.mlr -o "$OUT/darwin_nums-$arch-$be"
        "$MLRC" $f --arch=$arch --emit=macho gtod.mlr -o "$OUT/gtod-$arch-$be"
        "$MLRC" $f --arch=$arch --emit=macho time_basic.mlr -o "$OUT/time_basic-$arch-$be"
        "$MLRC" $f --arch=$arch --emit=macho w_sleep.mlr -o "$OUT/w_sleep-$arch-$be"
        ( cd ../fixtures && "$MLRC" $f --arch=$arch --emit=macho io_read_line_eof.mlr -o "$OUT/io_read_line_eof-$arch-$be" )
    done
done
cp "$HERE/run_macos.sh" "$OUT/"
