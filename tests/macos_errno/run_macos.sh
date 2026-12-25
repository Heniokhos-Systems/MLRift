#!/bin/bash
# run_macos.sh BINS ARCH [darwin_nums] -- MLRift's rows on real macOS (#651), modelled on
# KernRift's tests/macos_errno/run_macos.sh. BINS holds macos-errno/ (build.sh's output); ARCH is
# x86_64, arm64, or x86_64-rosetta: the x86_64 binaries run under `arch -x86_64` on an arm64 Mac.
# With a third argument only that section runs (the suite runs `darwin_nums` on Linux against
# stub binaries to check this script's judge).
#
# UNWITNESSED on real macOS: ci.yml's test-macos job runs this, but no MLRift CI run has happened
# since it was added (no MLRift ci/* push is allowed; awaiting the user).
#
# Each row prints PASS or FAIL with what it saw: exit status, bytes on stdout, bytes on stderr.
# Exit 1 on any FAIL, or if a row did not run.
set -u
BINS=$(cd "$1" && pwd); ARCH=$2; ONLY=${3:-}
P=$BINS/macos-errno
RUNP=; A=$ARCH; WANT=14
case $ARCH in
    x86_64|arm64) ;;
    x86_64-rosetta) RUNP="arch -x86_64"; A=x86_64 ;;
    *) echo "run_macos.sh: unknown arch '$ARCH'" >&2; exit 2 ;;
esac
case $ONLY in
    '') chmod +x "$P"/*-"$A"-* || exit 2 ;;
    darwin_nums) WANT=2; chmod +x "$P"/darwin_nums-"$A"-* || exit 2 ;;
    *) echo "run_macos.sh: unknown section '$ONLY'" >&2; exit 2 ;;
esac
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
N=0; BAD=0

# go [-i FILE] CMD...: run it with a 60 s limit (macOS has no timeout(1)), stdin from FILE or
# /dev/null; sets RC, and $D/out, $D/err. Under Rosetta the command runs as `arch -x86_64 CMD...`.
go() {
    local in=/dev/null
    if [ "$1" = -i ]; then in=$2; shift 2; fi
    perl -e 'alarm 60; exec @ARGV or exit 127' $RUNP "$@" < "$in" > "$D/out" 2> "$D/err"; RC=$?
    SAW="rc=$RC stdout=$(wc -c < "$D/out" | tr -d ' ') stderr=$(wc -c < "$D/err" | tr -d ' ')"
}
row() { # row NAME OK(0 = pass)
    N=$((N + 1))
    if [ "$2" = 0 ]; then echo "PASS: $1 ($SAW)"; else
        BAD=$((BAD + 1)); echo "FAIL: $1 ($SAW)"; head -c 400 "$D/err" | sed 's/^/    stderr: /'; fi
}
is() { [ "$RC" = "$1" ]; echo $?; }

# --- 0. KernRift #620 L3: the Darwin numbers (darwin_nums.mlr: 42 = every line ok, 1 = a line
# FAIL). The probe's lines are printed in full: a passing run's output is the transcript.
cd "$D" || exit 2
for be in ir legacy; do
    go "$P/darwin_nums-$A-$be"
    echo "--- darwin_nums $ARCH $be (rc=$RC):"; sed 's/^/    /' "$D/out"
    row "mac_darwin_nums_$be" "$(is 42)"
done
if [ "$ONLY" = darwin_nums ]; then
    echo "=== darwin_nums on macOS $ARCH: $N rows (want $WANT), $BAD failed ==="
    [ $BAD = 0 ] && [ $N = $WANT ]; exit
fi

# --- 0b. #619 (mirror): std/time.mlr on macOS. Before the fix time_now() passed Linux's
# clock_gettime, 228 (arm64: fgetattrlist, which fails, so time_now() was 0 and time_basic.mlr
# exited 2; x86_64: no class bit, SIGSYS, rc 140 -- KernRift's CI run 51700717778 saw it for the
# same code), and the sleeps passed Linux's nanosleep, 35 (fchflags: the sleep returned at once).
# time_basic.mlr: OK and exit 0 (time_now is time_ns, the sleeps last at least what was asked).
# w_sleep.mlr: a 200 ms sleep, timed by the wall clock and by time_ns (42 correct, 21 / 22 short by
# the wall clock / time_ns, 23 2 s or more, 13 a raw gettimeofday failed).
for be in ir legacy; do
    go "$P/time_basic-$A-$be"; row "mac_time_basic_$be" "$(is 0)"
    go "$P/w_sleep-$A-$be"; SAW="$SAW $(tr '\n' ' ' < "$D/out" | cut -c1-120)"
    row "mac_w_sleep_$be" "$(is 42)"
done

# --- 1. #618 / #621: time_ns (gtod.mlr: 42 correct, 11 implausible time -- 0 or going backwards,
# 12 the sentinel that arg 3 pointed at was overwritten, 13 a raw gettimeofday failed, 14 the 200 ms
# select() slept under 150 ms of wall time, 15 the monotonic delta is 10% or more off the wall delta).
for be in ir legacy; do
    for c in s:sentinel z:small_arg3 r:raw; do
        go "$P/gtod-$A-$be" "${c%%:*}"; SAW="$SAW $(tr '\n' ' ' < "$D/out" | cut -c1-200)"
        row "mac_time_ns_${c#*:}_$be" "$(is 42)"
    done
done

# --- 2. read_line / scan_int on CR / LF and at end of input (io_read_line_eof.mlr; the cases
# and answers are the suite's io_read_line_eof_cr_* rows'). One row per backend.
IO_CASES=(
    'Aab|len=2 hex=6162;'
    'A|len=0 hex=;'
    'Bx\n7|len=1 hex=78;int=7;'
    'C12\r\nab\r\n|int=12;len=2 hex=6162;'
    'Aa\rb\n|len=3 hex=610d62;'
    'Aab\r|len=2 hex=6162;'
    'D7\r\n8\n|int=7;int=8;'
    'Eabcd\r\n|len=2 hex=6162;len=2 hex=6364;'
    'Fab\r\n|len=3 hex=61620d;len=0 hex=;'
    'G|null;'
)
for be in ir legacy; do
    bad=""
    for c in "${IO_CASES[@]}"; do
        printf "${c%%|*}" > "$D/in"
        go -i "$D/in" "$P/io_read_line_eof-$A-$be"
        got=$(tr -d '\r' < "$D/out" | tr '\n' ';')
        [ "$RC" = 0 ] && [ "$got" = "${c#*|}" ] || bad="$bad [${c%%|*}: rc=$RC got '$got']"
    done
    SAW="10 cases$bad"; [ -z "$bad" ]; row "mac_io_read_line_eof_cr_$be" $?
done

echo "=== MLRift on macOS $ARCH: $N rows (want $WANT), $BAD failed ==="
[ $BAD = 0 ] && [ $N = $WANT ]
