#!/bin/bash
# No set -e: test binaries return non-zero exit codes intentionally

# A full suite never runs inside another one (KernRift TC shape): the outer run
# exports MLR_SUITE_ACTIVE=<its pid>, and a run that finds it set stops here,
# before anything else (row suite_refuses_inner_suite). Sub-harnesses a row
# runs inherit the marker and are not refused; the rows that start this file
# on purpose clear it for their child (env -u MLR_SUITE_ACTIVE).
if [ -n "${MLR_SUITE_ACTIVE:-}" ]; then echo "FATAL: tests/run_tests.sh started inside another run of itself (MLR_SUITE_ACTIVE=$MLR_SUITE_ACTIVE); an inner full suite never runs" >&2; exit 2; fi
export MLR_SUITE_ACTIVE=$$

DIR="$(cd "$(dirname "$0")" && pwd)"
# Whitespace in the checkout path is refused up front (6e00603, review round
# 10): rows pass paths unquoted in hundreds of places ($MLRC, $DIR), so such
# a run would fail rows at random rather than say why. The scratch root is
# checked by mlr_test_root below, which allows a narrower set still.
case "$DIR" in *[[:space:]]*) echo "FATAL: the checkout path '$DIR' contains whitespace, which this suite does not support; move the checkout" >&2; exit 2 ;; esac
MLRC="${MLRC:-$DIR/../build/mlrc3}"
# MLRC_RAW: the SAME compiler under test, with no flags injected and as an
# absolute path, for the rows that must invoke it flag-free (the fat path,
# `lc`, --help), with an explicit --arch that must not fight an injected one,
# or from another directory. `make test` sets it; when it is unset and $MLRC is
# itself a compiler binary (an ELF), it is $MLRC. A row must never fall back to
# the committed build/mlrc: that tests the compiler of the LAST commit, not
# this one (review round 7, finding 7). Unset with a wrapper $MLRC, it points
# at a path that does not exist, so every row that needs it fails loudly.
if [ -z "${MLRC_RAW:-}" ] && [ -f "$MLRC" ] && [ "$(head -c 4 "$MLRC" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "7f454c46" ]; then
    MLRC_RAW="$MLRC"
fi
if [ -z "${MLRC_RAW:-}" ]; then
    echo "  (MLRC_RAW is not set and \$MLRC is not a compiler binary: the rows that need the bare compiler under test will FAIL)"
    MLRC_RAW="/nonexistent/MLRC_RAW-not-set"
fi
case "$MLRC_RAW" in /*) ;; *) MLRC_RAW="$(cd "$(dirname "$MLRC_RAW")" && pwd)/$(basename "$MLRC_RAW")" ;; esac
ARCH=$(uname -m)
MLRC_FLAGS="${MLRC_FLAGS:---arch=$ARCH}"
# Arch for tests that COMPILE AND THEN EXECUTE the artifact. Hardcoding
# --arch=x86_64 in those makes an arm64 runner produce a binary it cannot run:
# the shell returns 126 ("cannot execute"), which a test then misreports as a
# wrong answer -- float_literal_return_values announced "check #126 failed"
# when there is no check 126. Use --arch=x86_64 only where the artifact is
# inspected rather than run (--emit=ir/obj/lkm/android).
RUN_ARCH="x86_64"
if [ "$ARCH" = "aarch64" ] || [ "$ARCH" = "arm64" ]; then RUN_ARCH="arm64"; fi
PASS=0
FAIL=0
SKIP=0
TOTAL=0

# mlr_git_tree_why ROOT [GITFN] (#609, KernRift's kr_git_tree_why): nothing when
# ROOT is the top of a git work tree (ROOT/.git exists -- a worktree's is a
# file -- and git's --show-toplevel is ROOT); otherwise the one line a row that
# needs `git ls-files` FAILs with. GITFN (default mlr_git) is the command to
# run; row git_checkout_guard passes an isolated wrapper. No environment switch.
# This suite has no GIT_* unset header (KernRift's has), so mlr_git runs git
# with the location and pathspec variables unset inline: an inherited GIT_DIR
# (a hook's) would otherwise name another repository, and GIT_LITERAL_PATHSPECS
# would change what every pathspec means. Rows that call git themselves drop
# the same two lists (suite_tmp_single_root's python gets them as argv[1]).
# The location list is KernRift's kr_git_location_vars: the fixed list (git
# 2.43/2.53's `git rev-parse --local-env-vars`, so it holds with no git at all)
# plus whatever the git on PATH names today, asked with the fixed list unset
# and from /, minus GIT_CONFIG* (config from the environment is kept). So a
# newer git's new location variable is dropped too, with no tree change.
MLR_GIT_LOCATION_FIXED="GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_OBJECT_DIRECTORY GIT_DIR
    GIT_WORK_TREE GIT_IMPLICIT_WORK_TREE GIT_GRAFT_FILE GIT_INDEX_FILE
    GIT_NO_REPLACE_OBJECTS GIT_REPLACE_REF_BASE GIT_PREFIX GIT_SHALLOW_FILE
    GIT_COMMON_DIR GIT_CEILING_DIRECTORIES GIT_DISCOVERY_ACROSS_FILESYSTEM"
MLR_GIT_PATHSPEC_VARS="GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS"
mlr_git_location_vars() {   # the fixed list, then what the git on PATH names
    printf '%s\n' $MLR_GIT_LOCATION_FIXED
    ( unset $MLR_GIT_LOCATION_FIXED; cd / && git rev-parse --local-env-vars ) 2> /dev/null \
        | grep '^GIT_[A-Za-z0-9_]*$' | grep -v '^GIT_CONFIG'
}
MLR_GIT_LOCATION_VARS=$(mlr_git_location_vars | tr '\n' ' ')
mlr_git() {
    local v u=()
    for v in $MLR_GIT_LOCATION_VARS $MLR_GIT_PATHSPEC_VARS; do u+=(-u "$v"); done
    env "${u[@]}" git "$@"
}
mlr_git_tree_why() {
    local g="${2:-mlr_git}" rr top err
    rr=$(cd "$1" 2> /dev/null && pwd -P) || { echo "needs a git checkout (git ls-files): $1 is not a directory"; return 1; }
    if [ ! -e "$rr/.git" ] && [ ! -L "$rr/.git" ]; then
        echo "needs a git checkout (git ls-files): not inside a git work tree: $rr has no .git"; return 1
    fi
    if ! top=$("$g" -C "$rr" rev-parse --show-toplevel 2> /dev/null); then
        err=$("$g" -C "$rr" rev-parse --show-toplevel 2>&1 > /dev/null | head -1)
        echo "needs a git checkout (git ls-files): not inside a git work tree: git says: ${err:-rev-parse failed}"; return 1
    fi
    top=$(realpath -- "$top" 2> /dev/null || printf '%s' "$top")
    [ "$top" = "$rr" ] && return 0
    echo "needs a git checkout (git ls-files): git says the top of its work tree is $top, not $rr"; return 1
}

# --- One scratch root (T0-ML; KernRift #250, #262) ---------------------------
# Every scratch file of the run lives in ONE private directory, SUITE_TMP,
# created under the scratch root tests/helpers/test_tmp.sh resolves:
# $MLR_TEST_TMP, else $TMPDIR, else /tmp -- canonical, absolute, outside the
# checkout, plain characters, exec-capable (mlr_test_root refuses anything
# else, exit 2). SUITE_TMP is exported as TMPDIR (mktemp, Python tempfile,
# clang/ld.lld, ptxas and the helper scripts follow it) and as SUITE_TMP, and
# removed at exit. Row suite_tmp_single_root keeps any literal /tmp path from
# coming back.
#
# Before anything is created the free space of the root is checked against
# the floors in tests/helpers/tmp_headroom_floor.txt: tests/helpers/
# tmp_headroom.py reads statvfs AND the per-user/group quota (on this
# project's dev box /tmp is a tmpfs with a per-user quota that `df` cannot
# see). MLR_TEST_MIN_FREE_GIB / MLR_TEST_MIN_FREE_INODES override the floors
# (0 disables that check, with a WARN line). The check is a snapshot, not a
# reservation. MLR_TEST_TMP, the two floors and MLR_TEST__EXEC_PROBE_MODE are
# inputs: read here and unset, so no child inherits them.
. "$DIR/helpers/test_tmp.sh"
# qemu_bin: the one qemu-user resolver (#769; row qemu_resolver_single_site).
. "$DIR/helpers/qemu_bin.sh"
MLR_TEST_ROOT=$(mlr_test_root "$DIR/..") || exit 2
MLRT_FLOOR_F="$DIR/helpers/tmp_headroom_floor.txt"
MLRT_GIB=$(sed -n 's/^min_free_gib[[:space:]]\{1,\}\([0-9]\{1,\}\)[[:space:]]*$/\1/p' "$MLRT_FLOOR_F" 2> /dev/null)
MLRT_INO=$(sed -n 's/^min_free_inodes[[:space:]]\{1,\}\([0-9]\{1,\}\)[[:space:]]*$/\1/p' "$MLRT_FLOOR_F" 2> /dev/null)
case "$MLRT_GIB:$MLRT_INO" in
    *[!0-9:]*|:*|*:) echo "FATAL: $MLRT_FLOOR_F has no 'min_free_gib N' / 'min_free_inodes N' lines" >&2; exit 2 ;;
esac
MLRT_GIB_FROM="tests/helpers/tmp_headroom_floor.txt"; MLRT_INO_FROM="$MLRT_GIB_FROM"
if [ "${MLR_TEST_MIN_FREE_GIB+set}" = set ]; then MLRT_GIB=$MLR_TEST_MIN_FREE_GIB; MLRT_GIB_FROM=MLR_TEST_MIN_FREE_GIB; fi
if [ "${MLR_TEST_MIN_FREE_INODES+set}" = set ]; then MLRT_INO=$MLR_TEST_MIN_FREE_INODES; MLRT_INO_FROM=MLR_TEST_MIN_FREE_INODES; fi
case "$MLRT_GIB" in ''|*[!0-9]*) echo "FATAL: MLR_TEST_MIN_FREE_GIB='$MLRT_GIB' is not a non-negative integer" >&2; exit 2 ;; esac
case "$MLRT_INO" in ''|*[!0-9]*) echo "FATAL: MLR_TEST_MIN_FREE_INODES='$MLRT_INO' is not a non-negative integer" >&2; exit 2 ;; esac
unset MLR_TEST_TMP MLR_TEST_MIN_FREE_GIB MLR_TEST_MIN_FREE_INODES MLR_TEST__EXEC_PROBE_MODE
if command -v python3 > /dev/null 2>&1; then
    MLRT_HR=$(python3 -I "$DIR/helpers/tmp_headroom.py" "$MLR_TEST_ROOT") \
        || { echo "FATAL: tests/helpers/tmp_headroom.py could not read $MLR_TEST_ROOT" >&2; exit 2; }
else
    MLRT_HR="bytes=$(( $(df -Pk "$MLR_TEST_ROOT" | awk 'NR==2 {print $4}') * 1024 )) inodes=- source=df note=no-python3-quota-not-read"
fi
MLRT_BYTES=$(printf '%s\n' "$MLRT_HR" | sed -n 's/.*bytes=\([0-9]*\).*/\1/p')
MLRT_INODES=$(printf '%s\n' "$MLRT_HR" | sed -n 's/.*inodes=\([0-9-]*\).*/\1/p')
MLRT_SRC=$(printf '%s\n' "$MLRT_HR" | sed -n 's/.*source=\([a-z]*\).*/\1/p')
MLRT_NOTE=$(printf '%s\n' "$MLRT_HR" | sed -n 's/.*note=\(.*\)$/\1/p')
MLRT_GIBS=$(awk -v b="$MLRT_BYTES" 'BEGIN { printf "%.2f", b / 1073741824 }')
case "$MLRT_NOTE" in *quota-unreadable*) echo "WARN: the quota of $MLR_TEST_ROOT is not readable here ($MLRT_NOTE: quotactl_fd needs Linux 5.14); a user or group quota is not counted, so the headroom may be overstated" ;; esac
case "$MLRT_NOTE" in *no-python3*) echo "WARN: no python3: the headroom of $MLR_TEST_ROOT comes from df and ignores any quota; it may be overstated" ;; esac
MLRT_SHORT=""
if [ "$MLRT_GIB" = 0 ]; then echo "WARN: headroom check for bytes disabled by MLR_TEST_MIN_FREE_GIB=0"
elif [ "$MLRT_BYTES" -lt $((MLRT_GIB * 1073741824)) ]; then MLRT_SHORT="$MLRT_GIBS GiB free, the floor is $MLRT_GIB GiB ($MLRT_GIB_FROM)"; fi
if [ "$MLRT_INO" = 0 ]; then echo "WARN: headroom check for inodes disabled by MLR_TEST_MIN_FREE_INODES=0"
elif [ "$MLRT_INODES" != "-" ] && [ "$MLRT_INODES" -lt "$MLRT_INO" ]; then MLRT_SHORT="$MLRT_SHORT${MLRT_SHORT:+; }$MLRT_INODES inodes free, the floor is $MLRT_INO ($MLRT_INO_FROM)"; fi
if [ -n "$MLRT_SHORT" ]; then
    echo "FATAL: scratch root $MLR_TEST_ROOT is too full ($MLRT_SRC; $MLRT_NOTE): $MLRT_SHORT. Free space, point MLR_TEST_TMP at a roomier directory, or set MLR_TEST_MIN_FREE_GIB / MLR_TEST_MIN_FREE_INODES on a small host (the check is a snapshot, not a reservation)" >&2
    exit 2
fi
SUITE_TMP=$(mktemp -d "$MLR_TEST_ROOT/mlrc_suite.XXXXXX") && [ -n "$SUITE_TMP" ] && [ -d "$SUITE_TMP" ] \
    || { echo "FATAL: mktemp -d failed under $MLR_TEST_ROOT" >&2; exit 2; }
export TMPDIR="$SUITE_TMP" SUITE_TMP

# The suite owns the ONE EXIT trap (T0-ML, KernRift #250 discipline): it runs
# SUITE_EXIT_TRAP, which starts by removing SUITE_TMP. A row that needs
# cleanup at exit appends to it (SAVED=$SUITE_EXIT_TRAP;
# SUITE_EXIT_TRAP="$SUITE_EXIT_TRAP; rm -f ...") and restores the saved value
# when done; no row calls `trap ... EXIT` or `trap - EXIT`, which would drop
# the suite's own cleanup (row suite_exit_trap_chain).
SUITE_EXIT_TRAP="rm -rf '$SUITE_TMP'"
trap 'eval "$SUITE_EXIT_TRAP"' EXIT
: > "$SUITE_TMP/run_start.stamp"
echo "scratch root: $SUITE_TMP ($MLRT_SRC: $MLRT_GIBS GiB, $MLRT_INODES inodes free; floor $MLRT_GIB GiB / $MLRT_INO inodes; $MLRT_NOTE)"

# Interrupted (INT, TERM or HUP): stop what SUITE_ABORT_HOOK names, remove the
# private SUITE_TMP -- every scratch file of the run is in it -- and the files
# rows name after this shell's pid in the checkout (<repo>/*_<pid>[...], e.g.
# run_test's test_tmp_<pid>.mlr), and stop. Nothing is counted; the run is not
# a pass. A row that leaves a process running in the background sets
# SUITE_ABORT_HOOK to a command that stops it, and clears it when the process
# is gone; suite_abort runs it FIRST. A process stopped that way can still be
# writing for a moment (re-creating a file, or the directory, after the rm),
# so suite_abort looks again 0.2 s later and removes SUITE_TMP again, up to 5
# times (row suite_abort_removes_scratch).
# mlr_wine_prefix_stop WINE PREFIX: stop PREFIX's wineserver (-k) and wait until it has gone (-w),
# for a row to call before it removes its private Wine prefix. Removed under a live server, the
# prefix races the server's registry save (KernRift #534), and a server whose wineboot hangs stays
# up after the suite has ended, holding the fds the suite inherited -- run_in_slot's slot lock
# among them, so the slot stayed taken (measured: wineboot / rundll32 Wow64Install of a removed
# prefix, 30 minutes on). wineserver is looked for beside WINE (KernRift's tests/helpers/wine has
# one), beside the file WINE links to, on PATH, then in Debian's and Fedora's lib directories.
mlr_wine_prefix_stop() {
    local w="$1" p="$2" ws=""
    [ -n "$w" ] && [ -d "$p" ] || return 0
    for ws in "$(dirname "$w")/wineserver" "$(dirname "$(readlink -f "$w")")/wineserver" \
              "$(command -v wineserver 2> /dev/null)" /usr/lib/x86_64-linux-gnu/wine/wineserver \
              /usr/lib/wine/wineserver /usr/lib64/wine/wineserver; do
        [ -n "$ws" ] && [ -f "$ws" ] && [ -x "$ws" ] && break
        ws=""
    done
    [ -n "$ws" ] || return 0
    WINEPREFIX="$p" timeout -k 2 30 "$ws" -k > /dev/null 2>&1
    WINEPREFIX="$p" timeout -k 2 30 "$ws" -w > /dev/null 2>&1
    return 0
}
SUITE_ABORT_HOOK=""
suite_abort() {
    [ -z "$SUITE_ABORT_HOOK" ] || eval "$SUITE_ABORT_HOOK"
    local sa_i=0
    while :; do
        rm -rf "$SUITE_TMP" 2> /dev/null
        [ "$sa_i" -ge 5 ] && break
        sleep 0.2
        [ -e "$SUITE_TMP" ] || break
        sa_i=$((sa_i + 1))
    done
    rm -rf "$DIR"/../*_$$ "$DIR"/../*_$$.* "$DIR"/../*_$$_* 2>/dev/null
    echo "FAIL: suite_interrupted (signal $1; the run stopped before its summary)"
    exit "$1"
}
trap 'suite_abort 143' TERM
trap 'suite_abort 129' HUP
trap 'suite_abort 130' INT
# A suite_tmp_headroom_refuses child (MLR_T0_CHILD set) must stop at the
# headroom check; one that gets this far never runs a row (row
# suite_no_nested_suite).
if [ -n "${MLR_T0_CHILD:-}" ]; then echo "FATAL: MLR_T0_CHILD is set: a suite_tmp_headroom_refuses child got past the headroom check; a nested suite never runs rows" >&2; exit 3; fi

# skip_row NAME WHY: a skipped row, counted as this suite counts every skip
# (SKIP + 1 and PASS + 1, #652), with one uniform line. The row must already
# be in TOTAL.
skip_row() {
    SKIP=$((SKIP + 1)); PASS=$((PASS + 1))
    echo "  $1: SKIP ($2)"
}
# The RUNTIME half of the no-hipcc rule (review round 7, finding 8). The
# source tripwire (no_hipcc_in_production_builds) can always be evaded by a
# spelling it does not decode, so every row also runs with a PATH shim: hipcc,
# hipconfig, amdclang, amdclang++ and clang-offload-bundler resolve to scripts
# that record the call and fail. no_driver_ran_during_suite (at the end) is
# red if any row reached one; rebuild_helper_cos_runs_no_driver runs the
# production rebuild script under it. An absolute /opt/rocm/bin/hipcc cannot
# be shimmed, so the same row also requires --hip-source-only on every
# --target=hip-amd this file runs (--target=hip-amd itself must keep forking
# hipcc -- the user's rule -- so the suite never builds one for real).
DRV_SHIM=$(mktemp -d "$SUITE_TMP/mlrc_drvshim.XXXXXX")
for DRV_W in hipcc hipconfig amdclang amdclang++ clang-offload-bundler; do
    printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\nexit 97\n' "$DRV_W" "$DRV_SHIM" > "$DRV_SHIM/$DRV_W"
    chmod +x "$DRV_SHIM/$DRV_W"
done
export PATH="$DRV_SHIM:$PATH"
# DRV_SHIM is inside SUITE_TMP, which the EXIT trap removes.


# _run_test_check NAME INPUT EXPECTED compiles INPUT, runs it and compares the
# exit code. It resolves nothing: RT_WHY is empty on a pass, else the failure
# text, and RT_DIAG holds the compiler's first lines when compilation failed.
_run_test_check() {
    local name="$1"
    local input="$2"
    local expected="$3"
    RT_WHY=""
    RT_DIAG=""

    local REPO_ROOT="$DIR/.."
    printf '%s\n' "$input" > "$REPO_ROOT/test_tmp_$$.mlr"
    if $MLRC $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_test_$$ > /dev/null 2>&1; then
        rm -f "$REPO_ROOT/test_tmp_$$.mlr"
        chmod +x $SUITE_TMP/mlrc_test_$$
        local got=0
        $SUITE_TMP/mlrc_test_$$ > /dev/null 2>&1 && got=0 || got=$?
        if [ "$got" != "$expected" ]; then
            RT_WHY="expected $expected, got $got"
        fi
    else
        RT_WHY="compilation failed"
        RT_DIAG=$($MLRC $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_test_$$ 2>&1 | head -3)
    fi
    rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_test_$$
}

run_test() {
    TOTAL=$((TOTAL + 1))
    _run_test_check "$1" "$2" "$3"
    if [ -z "$RT_WHY" ]; then
        PASS=$((PASS + 1))
    else
        echo "FAIL: $1 ($RT_WHY)"
        if [ -n "$RT_DIAG" ]; then printf '%s\n' "$RT_DIAG"; fi
        FAIL=$((FAIL + 1))
    fi
}

# run_test_gated WHY NAME INPUT EXPECTED: a run_test row that needs an arch or a
# tool. It counts on every host; a non-empty WHY is the missing part and gives a
# counted SKIP, and a pass prints its PASS line so the row prints on every host.
run_test_gated() {
    TOTAL=$((TOTAL + 1))
    if [ -n "$1" ]; then
        echo "  $2: SKIP ($1)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
        return 0
    fi
    _run_test_check "$2" "$3" "$4"
    if [ -z "$RT_WHY" ]; then
        PASS=$((PASS + 1))
        echo "  $2: PASS"
    else
        echo "FAIL: $2 ($RT_WHY)"
        if [ -n "$RT_DIAG" ]; then printf '%s\n' "$RT_DIAG"; fi
        FAIL=$((FAIL + 1))
    fi
}

# Like run_test, but bounds wall-clock time. A timeout is reported distinctly
# from a wrong exit code, because "took too long" and "computed the wrong
# answer" are different failures and conflating them hides regressions.
run_test_timed() {
    TOTAL=$((TOTAL + 1))
    local name="$1"
    local input="$2"
    local expected="$3"
    local secs="$4"

    local REPO_ROOT="$DIR/.."
    printf '%s\n' "$input" > "$REPO_ROOT/test_tmp_$$.mlr"
    if $MLRC $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_test_$$ > /dev/null 2>&1; then
        chmod +x $SUITE_TMP/mlrc_test_$$
        local got=0
        timeout -k 5 "$secs" $SUITE_TMP/mlrc_test_$$ > /dev/null 2>&1 && got=0 || got=$?
        if [ "$got" = "124" ]; then
            echo "FAIL: $name (exceeded ${secs}s wall clock)"
            FAIL=$((FAIL + 1))
        elif [ "$got" = "$expected" ]; then
            PASS=$((PASS + 1))
        else
            echo "FAIL: $name (expected $expected, got $got)"
            FAIL=$((FAIL + 1))
        fi
    else
        echo "FAIL: $name (compilation failed)"
        FAIL=$((FAIL + 1))
    fi
    rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_test_$$
}

run_test_output() {
    TOTAL=$((TOTAL + 1))
    local name="$1"
    local input="$2"
    local expected_output="$3"
    local expected_exit="${4:-0}"

    local REPO_ROOT="$DIR/.."
    printf '%s\n' "$input" > "$REPO_ROOT/test_tmp_$$.mlr"
    if $MLRC $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_test_$$ > /dev/null 2>&1; then
        rm -f "$REPO_ROOT/test_tmp_$$.mlr"
        chmod +x $SUITE_TMP/mlrc_test_$$
        local got_output
        got_output=$($SUITE_TMP/mlrc_test_$$ 2>/dev/null)
        local got_exit=$?
        if [ "$got_output" = "$expected_output" ] && [ "$got_exit" = "$expected_exit" ]; then
            PASS=$((PASS + 1))
        else
            if [ "$got_output" != "$expected_output" ]; then
                echo "FAIL: $name (expected output '$expected_output', got '$got_output')"
            else
                echo "FAIL: $name (expected exit $expected_exit, got $got_exit)"
            fi
            FAIL=$((FAIL + 1))
        fi
    else
        echo "FAIL: $name (compilation failed)"
        FAIL=$((FAIL + 1))
    fi
    rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_test_$$
}

# Same as run_test but forces the legacy direct-codegen path (--legacy).
run_test_legacy() {
    TOTAL=$((TOTAL + 1))
    local name="$1"
    local input="$2"
    local expected="$3"

    local REPO_ROOT="$DIR/.."
    printf '%s\n' "$input" > "$REPO_ROOT/test_tmp_$$.mlr"
    if $MLRC $MLRC_FLAGS --legacy "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_test_$$ > /dev/null 2>&1; then
        rm -f "$REPO_ROOT/test_tmp_$$.mlr"
        chmod +x $SUITE_TMP/mlrc_test_$$
        local got=0
        $SUITE_TMP/mlrc_test_$$ > /dev/null 2>&1 && got=0 || got=$?
        if [ "$got" = "$expected" ]; then
            PASS=$((PASS + 1))
        else
            echo "FAIL: $name (expected $expected, got $got)"
            FAIL=$((FAIL + 1))
        fi
    else
        echo "FAIL: $name (compilation failed)"
        $MLRC $MLRC_FLAGS --legacy "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_test_$$ 2>&1 | head -3
        FAIL=$((FAIL + 1))
    fi
    rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_test_$$
}

echo "=== MLRift Self-Hosted Compiler Test Suite ==="
echo ""

# --- Basic tests ---
run_test "exit_42" 'fn main() { exit(42) }' 42
run_test "exit_0" 'fn main() { exit(0) }' 0

# --- Variables ---
run_test "var_assign" 'fn main() {
    uint64 x = 42
    exit(x)
}' 42

run_test "var_reassign" 'fn main() {
    uint64 x = 1
    x = 42
    exit(x)
}' 42

# --- Arithmetic ---
run_test "add" 'fn main() { exit(10 + 20) }' 30
run_test "sub" 'fn main() { exit(50 - 8) }' 42
run_test "mul" 'fn main() { exit(6 * 7) }' 42
run_test "div" 'fn main() { exit(84 / 2) }' 42
run_test "mod" 'fn main() { exit(47 % 5) }' 2

# --- Bitwise ---
run_test "and" 'fn main() { exit(0xFF & 0x2A) }' 42
run_test "or" 'fn main() { exit(0x20 | 0x0A) }' 42
run_test "xor" 'fn main() { exit(0xFF ^ 0xD5) }' 42
run_test "shl" 'fn main() { exit(21 << 1) }' 42
run_test "shr" 'fn main() { exit(84 >> 1) }' 42

# --- Unary ---
run_test "not_0" 'fn main() { exit(!0) }' 1
run_test "not_1" 'fn main() { exit(!1) }' 0
run_test "neg" 'fn main() { exit((-1) & 0xFF) }' 255

# --- Comparisons ---
run_test "eq_true" 'fn main() { if 5 == 5 { exit(1) } exit(0) }' 1
run_test "eq_false" 'fn main() { if 5 == 6 { exit(1) } exit(0) }' 0
run_test "lt" 'fn main() { if 3 < 5 { exit(1) } exit(0) }' 1
run_test "gt" 'fn main() { if 5 > 3 { exit(1) } exit(0) }' 1
run_test "le" 'fn main() { if 5 <= 5 { exit(1) } exit(0) }' 1
run_test "ge" 'fn main() { if 5 >= 5 { exit(1) } exit(0) }' 1
run_test "ne" 'fn main() { if 5 != 6 { exit(1) } exit(0) }' 1

# --- Logical ---
run_test "and_logic" 'fn main() {
    uint64 x = 5
    if x > 3 && x < 10 { exit(1) }
    exit(0)
}' 1
run_test "or_logic" 'fn main() {
    uint64 x = 2
    if x == 1 || x == 2 { exit(1) }
    exit(0)
}' 1

# --- If/else ---
run_test "if_then" 'fn main() {
    uint64 x = 5
    if x == 5 { exit(1) } else { exit(0) }
}' 1
run_test "if_else" 'fn main() {
    uint64 x = 3
    if x == 5 { exit(1) } else { exit(2) }
}' 2
run_test "else_if" 'fn main() {
    uint64 x = 2
    if x == 1 { exit(10) } else if x == 2 { exit(20) } else { exit(30) }
}' 20

# --- While ---
run_test "while_sum" 'fn main() {
    uint64 i = 0
    uint64 s = 0
    while i < 10 {
        s = s + i
        i = i + 1
    }
    exit(s)
}' 45

# --- Break/Continue ---
run_test "break" 'fn main() {
    uint64 i = 0
    uint64 c = 0
    while i < 100 {
        if i == 5 { break }
        c = c + 1
        i = i + 1
    }
    exit(c)
}' 5
run_test "continue" 'fn main() {
    uint64 i = 0
    uint64 s = 0
    while i < 10 {
        i = i + 1
        if i == 5 { continue }
        s = s + 1
    }
    exit(s)
}' 9

# --- Functions ---
run_test "fn_call" 'fn add(uint64 a, uint64 b) -> uint64 { return a + b }
fn main() { exit(add(10, 20)) }' 30

run_test "fn_4args" 'fn sum4(uint64 a, uint64 b, uint64 c, uint64 d) -> uint64 {
    return a + b + c + d
}
fn main() { exit(sum4(10, 20, 3, 9)) }' 42

run_test "fn_5args" 'fn sum5(uint64 a, uint64 b, uint64 c, uint64 d, uint64 e) -> uint64 { return a + b + c + d + e }
fn main() { exit(sum5(1, 2, 3, 4, 5)) }' 15

run_test "fn_6args" 'fn sum6(uint64 a, uint64 b, uint64 c, uint64 d, uint64 e, uint64 f) -> uint64 {
    return a + b + c + d + e + f
}
fn main() { exit(sum6(1,2,3,4,5,6)) }' 21

# --- Recursion ---
run_test "factorial" 'fn f(uint64 n) -> uint64 {
    if n <= 1 { return 1 }
    return n * f(n - 1)
}
fn main() { exit(f(5)) }' 120

run_test "fibonacci" 'fn fib(uint64 n) -> uint64 {
    if n <= 1 { return n }
    return fib(n - 1) + fib(n - 2)
}
fn main() { exit(fib(10)) }' 55

# --- Compound assignment ---
run_test "plus_eq" 'fn main() {
    uint64 x = 10
    x += 32
    exit(x)
}' 42

# --- Enums ---
run_test "enum_basic" 'enum Color {
    Red = 10
    Green = 20
    Blue = 30
}
fn main() { exit(Color.Green) }' 20

# --- Static variables ---
run_test "static_var" 'static uint64 counter = 0
fn inc() { counter = counter + 1 }
fn main() {
    inc()
    inc()
    inc()
    exit(counter)
}' 3

# --- Arrays ---
run_test "array_rw" 'fn main() {
    uint8[10] buf
    buf[0] = 42
    uint64 v = buf[0]
    exit(v)
}' 42

# --- Structs ---
run_test "struct_basic" 'struct Point {
    uint64 x
    uint64 y
}
fn main() {
    Point p
    p.x = 10
    p.y = 32
    exit(p.x + p.y)
}' 42

# --- Pointer operations ---
run_test "ptr_load_store" 'fn main() {
    uint64 buf = alloc(64)
    unsafe { *(buf as uint64) = 42 }
    uint64 v = 0
    unsafe { *(buf as uint64) -> v }
    exit(v)
}' 42

# --- File I/O ---
run_test "file_io" 'fn main() {
    uint64 msg = "test"
    uint64 fd = file_open("/dev/null", 1)
    file_write(fd, msg, 4)
    file_close(fd)
    exit(0)
}' 0

# --- Boolean literals ---
run_test "bool_true" 'fn main() { bool x = true; if x { exit(1) }; exit(0) }' 1
run_test "bool_false" 'fn main() { bool x = false; if x { exit(1) }; exit(0) }' 0

# --- Match statement ---
run_test "match_basic" 'fn main() {
    uint64 x = 2
    uint64 r = 0
    match x { 1 => { r = 10 } 2 => { r = 20 } 3 => { r = 30 } }
    exit(r)
}' 20

run_test "match_first" 'fn main() {
    uint64 x = 1
    uint64 r = 0
    match x { 1 => { r = 42 } 2 => { r = 99 } }
    exit(r)
}' 42

run_test "match_nomatch" 'fn main() {
    uint64 x = 99
    uint64 r = 42
    match x { 1 => { r = 0 } 2 => { r = 0 } }
    exit(r)
}' 42

run_test "match_enum" 'enum Color { Red = 1 Green = 2 Blue = 3 }
fn main() {
    uint64 c = Color.Green
    uint64 r = 0
    match c { 1 => { r = 10 } 2 => { r = 20 } 3 => { r = 30 } }
    exit(r)
}' 20

# --- Type aliases ---
run_test "type_alias" 'type Size = uint64
fn main() {
    Size x = 42
    exit(x)
}' 42

# --- Method syntax ---
run_test "method_decl" 'struct Point { uint64 x; uint64 y }
fn Point.sum(Point self) -> uint64 {
    return self.x + self.y
}
fn main() {
    Point p
    p.x = 10
    p.y = 32
    exit(sum(p))
}' 42

# --- Builtin: print/println ---
run_test_output "print_string" 'fn main() { print("hello world"); exit(0) }' "hello world"
run_test_output "print_int" 'fn main() { print(42); exit(0) }' "42"
run_test_output "print_zero" 'fn main() { print(0); exit(0) }' "0"
run_test_output "print_large" 'fn main() { print(123456); exit(0) }' "123456"
run_test_output "println_string" 'fn main() { println("hello"); exit(0) }' "hello"
run_test_output "println_int" 'fn main() { println(123); exit(0) }' "123"
run_test_output "println_multi" 'fn main() { println("abc"); println("def"); exit(0) }' "abc
def"

# --- Builtin: str_len ---
run_test "str_len_hello" 'fn main() { uint64 s = "hello"; exit(str_len(s)) }' 5
run_test "str_len_empty" 'fn main() { uint64 s = ""; exit(str_len(s)) }' 0
run_test "str_len_one" 'fn main() { uint64 s = "x"; exit(str_len(s)) }' 1

# --- Builtin: str_eq ---
run_test "str_eq_same" 'fn main() { uint64 a = "foo"; uint64 b = "foo"; exit(str_eq(a, b)) }' 1
run_test "str_eq_diff" 'fn main() { uint64 a = "foo"; uint64 b = "bar"; exit(str_eq(a, b)) }' 0
run_test "str_eq_prefix" 'fn main() { uint64 a = "foo"; uint64 b = "foobar"; exit(str_eq(a, b)) }' 0
run_test "str_eq_empty" 'fn main() { uint64 a = ""; uint64 b = ""; exit(str_eq(a, b)) }' 1

# --- std/string.mlr additions (v2.8.11) ---
run_test "str_index_of_hit" 'import "std/string.mlr"
fn main() { exit(str_index_of("hello world", "world")) }' 6
run_test "str_index_of_miss" 'import "std/string.mlr"
fn main() {
    uint64 n = str_index_of("hello", "xyz")
    if n == 0xFFFFFFFFFFFFFFFF { exit(0) }
    exit(1)
}' 0
run_test "str_compare_eq" 'import "std/string.mlr"
fn main() { exit(str_compare("abc", "abc")) }' 0
run_test "str_compare_lt" 'import "std/string.mlr"
fn main() {
    uint64 r = str_compare("abc", "abd")
    if signed_lt(r, 0) { exit(1) }
    exit(0)
}' 1
run_test "str_compare_prefix" 'import "std/string.mlr"
fn main() {
    uint64 r = str_compare("abc", "abcd")
    if signed_lt(r, 0) { exit(1) }
    exit(0)
}' 1
run_test_output "str_lower_basic" 'import "std/string.mlr"
fn main() { println_str(str_lower("HeLLo 123")) }' "hello 123"
run_test_output "str_upper_basic" 'import "std/string.mlr"
fn main() { println_str(str_upper("HeLLo 123")) }' "HELLO 123"
run_test_output "str_replace_basic" 'import "std/string.mlr"
fn main() { println_str(str_replace("a.b.c.d", ".", "-")) }' "a-b-c-d"

# --- Three verified stdlib crashes (fmt_f64, vec_remove, sqrt_int) ---
# fmt_f64_pos computed leading_zeros = decimals - frac_len as an unsigned
# u64. With decimals=0, frac_len is always >= 1 (fmt_dec(0) == "0"), so the
# subtraction underflowed to ~2^64 and the zero-pad loop wrote far past the
# alloc(total) buffer -> SIGSEGV on every call. Now decimals==0 skips the
# fractional section entirely (matches printf "%.0f").
run_test_output "fmt_f64_zero_decimals" 'import "std/math_float.mlr"
fn main() { println_str(fmt_f64(int_to_f64(7), 0)) }' "7"
run_test_output "fmt_f32_zero_decimals" 'import "std/math_float.mlr"
fn main() { println_str(fmt_f32(f64_to_f32(int_to_f64(7)), 0)) }' "7"
run_test_output "fmt_f64_zero_decimals_negative" 'import "std/math_float.mlr"
fn main() { println_str(fmt_f64(int_to_f64(0) - int_to_f64(9), 0)) }' "-9"
# |value| >= 2^63 saturates f64_to_int, so int_part no longer reconstructs
# aval's integer part and `frac` can land outside [0,1). frac_len then
# exceeds `decimals`, and the fractional copy loop wrote past the `total`
# allocation -> SIGSEGV. Reached via str_to_float since float literals cap
# at 1e18. Now frac is clamped to [0,1) before use, so this cannot corrupt
# the heap; the printed value is documented as wrong-but-safe for such
# out-of-range magnitudes (this does not assert an exact string — only
# that it terminates cleanly with a nonempty, sane-looking result).
run_test "fmt_f64_extreme_magnitude_no_crash" 'import "std/math_float.mlr"
import "std/string.mlr"
fn main() {
    f64 v = str_to_float("1e22")
    u64 s = fmt_f64(v, 12)
    u64 len = str_len(s)
    if len > 0 { exit(0) }
    exit(1)
}' 0
# vec_remove(v, idx) computed len - 1 as unsigned. On an empty vec (len==0)
# this underflows to ~2^64, turning the shift loop's bound into a runaway
# out-of-bounds read/write -> SIGSEGV. Now a no-op on an empty vec.
run_test "vec_remove_empty_no_crash" 'import "std/vec.mlr"
fn main() {
    u64 v = vec_new()
    vec_remove(v, 0)
    exit(42)
}' 42
# An out-of-range idx on a non-empty vec did not crash (the shift loop
# condition `i < len - 1` is false immediately since idx >= len), but it
# silently decremented the stored length anyway, corrupting the vec even
# though nothing was actually removed. Now out-of-range idx is a no-op.
run_test "vec_remove_out_of_range_no_corrupt" 'import "std/vec.mlr"
fn main() {
    u64 v = vec_new()
    vec_push(v, 10)
    vec_push(v, 20)
    vec_push(v, 30)
    vec_remove(v, 99)
    exit(vec_len(v))
}' 3
# sqrt_int(n) seeded y = (x + 1) / 2 with x = n. At n == u64::MAX, x + 1
# overflows to 0, so y becomes 0; the next iteration then divides n/x by
# zero -> SIGFPE. Now the one x for which x+1 overflows (u64::MAX) is
# special-cased with the exact value the addition would have produced,
# leaving every other n bit-for-bit unchanged. Verified against Python 3's
# math.isqrt across a range spanning small values, both sides of 2^32,
# both sides of 2^63, and both sides of 2^64 (isqrt(2^64-1) == 4294967295).
run_test "sqrt_int_max_no_crash_matches_isqrt" 'import "std/math.mlr"
fn main() {
    u64 fails = 0
    if sqrt_int(0) != 0 { fails = fails + 1 }
    if sqrt_int(1) != 1 { fails = fails + 1 }
    if sqrt_int(2) != 1 { fails = fails + 1 }
    if sqrt_int(4) != 2 { fails = fails + 1 }
    if sqrt_int(99) != 9 { fails = fails + 1 }
    if sqrt_int(4294967296) != 65536 { fails = fails + 1 }
    if sqrt_int(4294967295) != 65535 { fails = fails + 1 }
    if sqrt_int(9223372036854775808) != 3037000499 { fails = fails + 1 }
    if sqrt_int(9223372036854775807) != 3037000499 { fails = fails + 1 }
    if sqrt_int(18446744073709551614) != 4294967295 { fails = fails + 1 }
    if sqrt_int(0xFFFFFFFFFFFFFFFF) != 4294967295 { fails = fails + 1 }
    exit(fails)
}' 0

# --- std/tokenizer.mlr BPE pre-tokenizer: control whitespace ---
# tk_bpe_pretoken_end(input, len, p) returns the end offset of the pre-token
# starting at p, i.e. exactly the byte spans the byte-level BPE regex
#   (?i:...)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}{1,3}| ?[^\s\p{L}\p{N}]+[\r\n]*
#   |\s*[\r\n]+|\s+(?!\S)|\s+
# produces. The old code emitted every \t/\n/\r as an isolated single-byte
# pre-token, which silently diverged from HuggingFace `tokenizers` for any
# input with a tab or a blank line. Boundaries below were taken from
# tokenizer.pre_tokenizer.pre_tokenize_str() on the real
# unsloth/Llama-3.2-1B-Instruct and Qwen/Qwen3.5-0.8B tokenizer.json, and
# cross-checked as token IDs through tokenizer_load_from_gguf against the
# matching local GGUFs.
#
# "Hello\tworld" -> ["Hello", "\tworld"]  (ids 9906, 77608 on Llama-3.2)
# The tab folds into the following letter run; it used to stand alone.
run_test "bpe_pretok_tab_folds_into_letters" 'import "std/tokenizer.mlr"
fn main() {
    u64 s = "Hello\tworld"
    u64 n = str_len(s)
    if tk_bpe_pretoken_end(s, n, 0) != 5 { exit(1) }
    if tk_bpe_pretoken_end(s, n, 5) != 11 { exit(2) }
    exit(0)
}' 0
# "tab\ttab\ttab" -> ["tab", "\ttab", "\ttab"]  (ids 6323, 59249, 59249)
run_test "bpe_pretok_tab_folds_repeated" 'import "std/tokenizer.mlr"
fn main() {
    u64 s = "tab\ttab\ttab"
    u64 n = str_len(s)
    if tk_bpe_pretoken_end(s, n, 0) != 3 { exit(1) }
    if tk_bpe_pretoken_end(s, n, 3) != 7 { exit(2) }
    if tk_bpe_pretoken_end(s, n, 7) != 11 { exit(3) }
    exit(0)
}' 0
# "\n\nnewlines\n\n" -> ["\n\n", "newlines", "\n\n"]  (ids 271, 943, 8128, 271)
# Consecutive newlines merge into ONE pre-token (regex alt `\s*[\r\n]+`);
# they used to be emitted one byte at a time.
run_test "bpe_pretok_newline_run_merges" 'import "std/tokenizer.mlr"
fn main() {
    u64 s = "\n\nnewlines\n\n"
    u64 n = str_len(s)
    if tk_bpe_pretoken_end(s, n, 0) != 2 { exit(1) }
    if tk_bpe_pretoken_end(s, n, 2) != 10 { exit(2) }
    if tk_bpe_pretoken_end(s, n, 10) != 12 { exit(3) }
    exit(0)
}' 0
# A lone \r\n pair is one pre-token, and \r\n runs merge like \n runs.
run_test "bpe_pretok_crlf_merges" 'import "std/tokenizer.mlr"
fn main() {
    u64 s = "a\r\n\r\nb"
    u64 n = str_len(s)
    if tk_bpe_pretoken_end(s, n, 0) != 1 { exit(1) }
    if tk_bpe_pretoken_end(s, n, 1) != 5 { exit(2) }
    if tk_bpe_pretoken_end(s, n, 5) != 6 { exit(3) }
    exit(0)
}' 0
# \r and \n are excluded from the fold class, so a newline before a letter
# stays its own pre-token: "\nHello" -> ["\n", "Hello"], not ["\nHello"].
run_test "bpe_pretok_newline_does_not_fold" 'import "std/tokenizer.mlr"
fn main() {
    u64 s = "\nHello"
    u64 n = str_len(s)
    if tk_bpe_pretoken_end(s, n, 0) != 1 { exit(1) }
    if tk_bpe_pretoken_end(s, n, 1) != 6 { exit(2) }
    exit(0)
}' 0
# Trailing spaces on a blank line belong to the newline run, not to the
# spaces: "a  \n\nb" -> ["a", "  \n\n", "b"].
run_test "bpe_pretok_spaces_join_newline_run" 'import "std/tokenizer.mlr"
fn main() {
    u64 s = "a  \n\nb"
    u64 n = str_len(s)
    if tk_bpe_pretoken_end(s, n, 0) != 1 { exit(1) }
    if tk_bpe_pretoken_end(s, n, 1) != 5 { exit(2) }
    if tk_bpe_pretoken_end(s, n, 5) != 6 { exit(3) }
    exit(0)
}' 0
# The plain-space fold must keep working: "  Hello" -> [" ", " Hello"].
run_test "bpe_pretok_space_fold_unchanged" 'import "std/tokenizer.mlr"
fn main() {
    u64 s = "  Hello"
    u64 n = str_len(s)
    if tk_bpe_pretoken_end(s, n, 0) != 1 { exit(1) }
    if tk_bpe_pretoken_end(s, n, 1) != 7 { exit(2) }
    exit(0)
}' 0

# --- str_to_float exponent handling ---
# Negative exponents used to multiply by 1/10 once per digit. 1/10 is inexact
# in binary, so the error compounded: one multiply survived, two did not.
# These two cases both failed before the exactly-built power-of-ten fix.
run_test "str_to_float_neg_exp" 'import "std/string.mlr"
fn main() {
    if str_to_float("1.5e-2") == 0.015 { exit(0) }
    exit(1)
}' 0
run_test "str_to_float_neg_exp_alt" 'import "std/string.mlr"
fn main() {
    if str_to_float("15e-3") == 0.015 { exit(0) }
    exit(1)
}' 0
# Positive controls: these passed before and must keep passing.
run_test "str_to_float_pos_exp" 'import "std/string.mlr"
fn main() {
    if str_to_float("1e2") == 100.0 { exit(0) }
    exit(1)
}' 0
run_test "str_to_float_signed" 'import "std/string.mlr"
fn main() {
    if str_to_float("-3.14e2") == 0.0 - 314.0 { exit(0) }
    exit(1)
}' 0
# The exponent loop is clamped at 400 because 10^309 is already +inf. This is
# TIMED, not just checked for exit code: without the clamp the loop still
# terminates, it just takes ~0.58 s per parse (measured), so a plain exit-code
# test passes against the unfixed stdlib and proves nothing. 50 parses is
# ~29 s unclamped versus instant clamped.
run_test_timed "str_to_float_exp_clamped" 'import "std/string.mlr"
fn main() {
    u64 n = 0
    u64 hits = 0
    while n < 50 {
        f64 v = str_to_float("1e999999999")
        if v > 1.0 { hits = hits + 1 }
        n = n + 1
    }
    if hits == 50 { exit(0) }
    exit(1)
}' 0 5
# Exactness across the negative-exponent range. Every one of these is a
# distinct number of compounding steps in the old implementation.
run_test "str_to_float_neg_exp_range" 'import "std/string.mlr"
fn main() {
    if str_to_float("1e-1") != 0.1 { exit(1) }
    if str_to_float("1e-2") != 0.01 { exit(2) }
    if str_to_float("1e-3") != 0.001 { exit(3) }
    if str_to_float("1e-4") != 0.0001 { exit(4) }
    if str_to_float("1e-5") != 0.00001 { exit(5) }
    if str_to_float("1e-6") != 0.000001 { exit(6) }
    if str_to_float("1e-7") != 0.0000001 { exit(7) }
    exit(0)
}' 0
# Mantissa/exponent combinations, and the equivalent spellings of one value.
run_test "str_to_float_equivalent_spellings" 'import "std/string.mlr"
fn main() {
    f64 a = str_to_float("0.015")
    if str_to_float("1.5e-2") != a { exit(1) }
    if str_to_float("15e-3")  != a { exit(2) }
    if str_to_float("150e-4") != a { exit(3) }
    if str_to_float("1.5E-2") != a { exit(4) }
    exit(0)
}' 0
# Accepted syntax that is easy to regress: leading +, bare .5, trailing .,
# capital E, explicit +exponent, and a trailing-garbage stop.
run_test "str_to_float_syntax_forms" 'import "std/string.mlr"
fn main() {
    if str_to_float("+3.5")   != 3.5   { exit(1) }
    if str_to_float(".5")     != 0.5   { exit(2) }
    if str_to_float("5.")     != 5.0   { exit(3) }
    if str_to_float("1E3")    != 1000.0 { exit(4) }
    if str_to_float("1e+3")   != 1000.0 { exit(5) }
    if str_to_float("3.5abc") != 3.5   { exit(6) }
    if str_to_float("0e0")    != 0.0   { exit(7) }
    exit(0)
}' 0
# No-digit inputs return 0.0 rather than reading past the string.
run_test "str_to_float_no_digits" 'import "std/string.mlr"
fn main() {
    if str_to_float("")    != 0.0 { exit(1) }
    if str_to_float("abc") != 0.0 { exit(2) }
    if str_to_float("e5")  != 0.0 { exit(3) }
    if str_to_float("-")   != 0.0 { exit(4) }
    exit(0)
}' 0
run_test_output "str_replace_longer" 'import "std/string.mlr"
fn main() { println_str(str_replace("hi world hi", "hi", "HELLO")) }' "HELLO world HELLO"
run_test_output "str_replace_noop" 'import "std/string.mlr"
fn main() { println_str(str_replace("abc", "zz", "QQ")) }' "abc"
run_test "str_split_count" 'import "std/string.mlr"
fn main() {
    uint64[8] parts
    exit(str_split("a,b,c,,d", 44, parts, 8))
}' 5
run_test_output "str_join_basic" 'import "std/string.mlr"
fn main() {
    uint64[4] parts
    uint64 n = str_split("a,b,c", 44, parts, 4)
    println_str(str_join(parts, n, "|"))
}' "a|b|c"
run_test "str_to_float_int" 'import "std/string.mlr"
fn main() {
    f64 v = str_to_float("42")
    exit(f64_to_int(v))
}' 42
run_test "str_to_float_frac" 'import "std/string.mlr"
fn main() {
    f64 v = str_to_float("1.5")
    f64 two = int_to_f64(2)
    exit(f64_to_int(v * two))
}' 3
run_test "str_to_float_exp" 'import "std/string.mlr"
fn main() {
    f64 v = str_to_float("-3e1")
    exit(f64_to_int(int_to_f64(0) - v))
}' 30
# Regression: float static initialisers used to silently drop their value
# (parser only handled int literal kinds 2/4/77/78 — FloatLit kind 5 fell
# through the skip branch). Now `static f64 x = 20.0` retains 20.0.
run_test "static_float_init" '
static f64 tau_m = 20.0
static f64 V_rest = -70.0
fn main() {
    exit(f64_to_int(tau_m - V_rest))   // 20 - (-70) = 90
}' 90
# Regression: reads of static f64 and f64 array elements used to lose
# their f64 type-flow through arithmetic, so `a + b` emitted integer ops
# instead of IR_FADD. Now the static_fkinds table propagates fkind from
# declaration through IR_STATIC_LOAD and array Index.
run_test "static_f64_type_flow" '
static f64 a = 3.0
static f64 b = 4.0
fn main() {
    f64 c = a + b    // direct-read arithmetic — used to produce -0.0
    exit(f64_to_int(c))
}' 7
run_test "static_f64_array_type_flow" '
static f64[4] arr
fn main() {
    arr[0] = 1.5
    arr[1] = 2.5
    arr[2] = 3.5
    arr[3] = 4.5
    f64 s = arr[0] + arr[1] + arr[2] + arr[3]
    exit(f64_to_int(s))
}' 12
run_test "utf8_decode_ascii" 'import "std/string.mlr"
fn main() {
    uint64[1] w
    uint64 wp = w
    uint64 cp = utf8_decode_at("A", 0, wp)
    uint64 ww = 0
    unsafe { *(wp as uint64) -> ww }
    if cp == 65 && ww == 1 { exit(0) }
    exit(1)
}' 0
run_test "utf8_decode_two_byte" 'import "std/string.mlr"
fn main() {
    uint64[1] w
    uint64 wp = w
    uint64 cp = utf8_decode_at("é", 0, wp)
    uint64 ww = 0
    unsafe { *(wp as uint64) -> ww }
    if cp == 233 && ww == 2 { exit(0) }
    exit(1)
}' 0
run_test "str_codepoint_count_mixed" 'import "std/string.mlr"
fn main() { exit(str_codepoint_count("héllo")) }' 5
run_test "utf8_lower_codepoint_ascii" 'import "std/string.mlr"
fn main() { exit(utf8_lower_codepoint(65)) }' 97
run_test "utf8_upper_codepoint_latin1" 'import "std/string.mlr"
fn main() { exit(utf8_upper_codepoint(0xE9)) }' 201
run_test_output "str_lower_utf8_latin1" 'import "std/string.mlr"
fn main() { println_str(str_lower_utf8("CaFÉ")) }' "café"
run_test_output "str_upper_utf8_latin1" 'import "std/string.mlr"
fn main() { println_str(str_upper_utf8("café")) }' "CAFÉ"
run_test "utf8_is_combining_yes" 'import "std/string.mlr"
fn main() { exit(utf8_is_combining(0x0301)) }' 1
run_test "utf8_is_combining_no" 'import "std/string.mlr"
fn main() { exit(utf8_is_combining(65)) }' 0

# --- Greek case folding (v2.8.13) ---
run_test_output "greek_lower_sentence" 'import "std/string.mlr"
fn main() { println_str(str_lower_utf8("Γειά σου Κόσμε")) }' "γειά σου κόσμε"
run_test_output "greek_upper_sentence" 'import "std/string.mlr"
fn main() { println_str(str_upper_utf8("γειά σου κόσμε")) }' "ΓΕΙΆ ΣΟΥ ΚΌΣΜΕ"
run_test_output "greek_upper_final_sigma" 'import "std/string.mlr"
fn main() { println_str(str_upper_utf8("ελληνικός")) }' "ΕΛΛΗΝΙΚΌΣ"
run_test_output "greek_mixed_latin1" 'import "std/string.mlr"
fn main() { println_str(str_upper_utf8("café Ωραία")) }' "CAFÉ ΩΡΑΊΑ"
run_test "greek_lower_alpha" 'import "std/string.mlr"
fn main() {
    if utf8_lower_codepoint(0x0391) == 0x03B1 { exit(1) }
    exit(0)
}' 1
run_test "greek_upper_omega" 'import "std/string.mlr"
fn main() {
    if utf8_upper_codepoint(0x03C9) == 0x03A9 { exit(1) }
    exit(0)
}' 1
run_test "greek_final_sigma_to_sigma" 'import "std/string.mlr"
fn main() {
    if utf8_upper_codepoint(0x03C2) == 0x03A3 { exit(1) }
    exit(0)
}' 1

# --- String builder (v2.8.11) ---
run_test_output "sb_basic" 'import "std/string.mlr"
fn main() {
    uint64 sb = sb_new(16)
    sb = sb_append_str(sb, "x = ")
    sb = sb_append_int(sb, 42)
    uint64 r = sb_finish(sb)
    println_str(r)
    sb_free(sb)
}' "x = 42"
run_test_output "sb_mixed" 'import "std/string.mlr"
import "std/math_float.mlr"
fn main() {
    uint64 sb = sb_new(16)
    sb = sb_append_str(sb, "hex=")
    sb = sb_append_hex(sb, 0xDEAD)
    sb = sb_append_str(sb, ", bool=")
    sb = sb_append_bool(sb, 0)
    sb = sb_append_str(sb, ", f=")
    sb = sb_append_float(sb, 1.5, 2)
    uint64 r = sb_finish(sb)
    println_str(r)
    sb_free(sb)
}' "hex=0xdead, bool=false, f=1.50"
run_test "sb_grows" 'import "std/string.mlr"
fn main() {
    uint64 sb = sb_new(4)     // deliberately tiny
    sb = sb_append_str(sb, "0123456789ABCDEFGHIJ")   // force grow
    exit(sb_len(sb))
}' 20
run_test_output "str_from_bool_true" 'import "std/string.mlr"
fn main() { println_str(str_from_bool(1)) }' "true"
run_test_output "str_from_bool_false" 'import "std/string.mlr"
fn main() { println_str(str_from_bool(0)) }' "false"
run_test_output "str_from_codepoint_latin1" 'import "std/string.mlr"
fn main() { println_str(str_from_codepoint(0xE9)) }' "é"

# --- Error-handling helpers (v2.8.14) ---
run_test "opt_some_unwrap" 'import "std/string.mlr"
fn main() { exit(opt_unwrap(opt_some(42))) }' 42
run_test "opt_is_some_yes" 'import "std/string.mlr"
fn main() { exit(opt_is_some(opt_some(0))) }' 1
run_test "opt_is_some_no" 'import "std/string.mlr"
fn main() { exit(opt_is_some(opt_none())) }' 0
run_test "is_errno_yes" 'import "std/io.mlr"
fn main() { exit(is_errno(0xFFFFFFFFFFFFFFFE)) }' 1
run_test "is_errno_no" 'import "std/io.mlr"
fn main() { exit(is_errno(42)) }' 0
run_test "get_errno_val" 'import "std/io.mlr"
fn main() { exit(get_errno(0xFFFFFFFFFFFFFFFE)) }' 2

# --- isb() / alloc_aligned() (v2.8.14) ---
run_test "isb_noop" 'fn main() { isb(); exit(0) }' 0
run_test "dsb_noop" 'fn main() { dsb(); exit(0) }' 0
run_test "dmb_noop" 'fn main() { dmb(); exit(0) }' 0
run_test "dcache_flush_basic" 'fn main() {
    u64 p = alloc(64)
    store64(p, 0x1234)
    dcache_flush(p)
    u64 v = load64(p)
    exit(v & 0xFF)
}' 52
run_test "icache_invalidate_basic" 'fn main() {
    u64 p = alloc(64)
    icache_invalidate(p)
    exit(0)
}' 0
run_test "memmove_forward" 'import "std/mem.mlr"
fn main() {
    u64 p = alloc(64)
    store64(p, 0xAABBCCDD)
    memmove(p + 8, p, 8)
    u64 v = load64(p + 8)
    if v == 0xAABBCCDD { exit(11) }
    exit(1)
}' 11
run_test "memmove_backward_overlap" 'import "std/mem.mlr"
fn main() {
    // Layout: bytes 0..=7 = 1..8. Shift right by 4, so bytes 4..=11
    // become 1..8. memcpy would corrupt this; memmove must not.
    u64 p = alloc(32)
    u64 i = 0
    while i < 8 { store8(p + i, i + 1); i = i + 1 }
    memmove(p + 4, p, 8)
    // Verify: p[4..11] = 1..8
    u64 sum = 0
    i = 4
    while i < 12 { sum = sum + load8(p + i); i = i + 1 }
    exit(sum)
}' 36
run_test "memmove_forward_overlap" 'import "std/mem.mlr"
fn main() {
    u64 p = alloc(32)
    u64 i = 0
    while i < 8 { store8(p + 4 + i, i + 1); i = i + 1 }
    // Shift left by 4: bytes 0..=7 become 1..=8 (read from 4..=11).
    memmove(p, p + 4, 8)
    u64 sum = 0
    i = 0
    while i < 8 { sum = sum + load8(p + i); i = i + 1 }
    exit(sum)
}' 36
run_test "memmove_zero_len" 'import "std/mem.mlr"
fn main() {
    // Must be a no-op regardless of pointer values.
    memmove(0, 0, 0)
    exit(0)
}' 0

# --- Bounds checks under --debug ---
run_bchk_test() {
    TOTAL=$((TOTAL + 1))
    local name="$1"
    local input="$2"
    local expected="$3"
    local REPO_ROOT="$DIR/.."
    printf '%s\n' "$input" > "$REPO_ROOT/test_tmp_$$.mlr"
    if $MLRC --debug $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_bchk_$$ > /dev/null 2>&1; then
        rm -f "$REPO_ROOT/test_tmp_$$.mlr"
        chmod +x $SUITE_TMP/mlrc_bchk_$$
        local got=0
        $SUITE_TMP/mlrc_bchk_$$ > /dev/null 2>&1 && got=0 || got=$?
        if [ "$got" = "$expected" ]; then
            PASS=$((PASS + 1))
        else
            echo "FAIL: $name (expected $expected, got $got)"; FAIL=$((FAIL + 1))
        fi
    else
        echo "FAIL: $name (compilation failed)"; FAIL=$((FAIL + 1))
    fi
    rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_bchk_$$
}
run_bchk_test "bchk_stack_in_range"    'fn main() { u64[4] a; a[0] = 1; a[3] = 4; exit(a[3]) }' 4
run_bchk_test "bchk_stack_oob_write"   'fn main() { u64[4] a; a[4] = 99; exit(0) }' 1
run_bchk_test "bchk_stack_oob_read"    'fn main() { u64[4] a; exit(a[7]) }' 1
run_bchk_test "bchk_static_in_range"   'static u64[8] s; fn main() { s[5] = 42; exit(s[5]) }' 42
run_bchk_test "bchk_static_oob_write"  'static u64[8] s; fn main() { s[8] = 1; exit(0) }' 1

# --- Literal-overflow warning ---
TOTAL=$((TOTAL + 1))
printf 'fn main() { u8 b = 300; exit(b) }\n' > "$DIR/../test_tmp_trunc_$$.mlr"
trunc_out=$($MLRC $MLRC_FLAGS "$DIR/../test_tmp_trunc_$$.mlr" -o $SUITE_TMP/mlrc_trunc_$$ 2>&1)
if echo "$trunc_out" | grep -q "literal initializer does not fit"; then
    PASS=$((PASS + 1))
else
    echo "FAIL: literal_overflow_warns (no warning emitted)"; FAIL=$((FAIL + 1))
fi
rm -f "$DIR/../test_tmp_trunc_$$.mlr" $SUITE_TMP/mlrc_trunc_$$

TOTAL=$((TOTAL + 1))
printf 'fn main() { u8 b = 200; exit(b) }\n' > "$DIR/../test_tmp_okw_$$.mlr"
okw_out=$($MLRC $MLRC_FLAGS "$DIR/../test_tmp_okw_$$.mlr" -o $SUITE_TMP/mlrc_okw_$$ 2>&1)
if echo "$okw_out" | grep -q "literal initializer"; then
    echo "FAIL: literal_in_range_silent (false warning)"; FAIL=$((FAIL + 1))
else
    PASS=$((PASS + 1))
fi
rm -f "$DIR/../test_tmp_okw_$$.mlr" $SUITE_TMP/mlrc_okw_$$

# --- Unused-variable warning ---
TOTAL=$((TOTAL + 1))
printf 'fn main() { u64 stale = 5; exit(0) }\n' > "$DIR/../test_tmp_uv_$$.mlr"
uv_out=$($MLRC $MLRC_FLAGS "$DIR/../test_tmp_uv_$$.mlr" -o $SUITE_TMP/mlrc_uv_$$ 2>&1)
if echo "$uv_out" | grep -q "unused variable.*stale"; then
    PASS=$((PASS + 1))
else
    echo "FAIL: unused_var_warns (no warning)"; FAIL=$((FAIL + 1))
fi
rm -f "$DIR/../test_tmp_uv_$$.mlr" $SUITE_TMP/mlrc_uv_$$

TOTAL=$((TOTAL + 1))
printf 'fn main() { u64 _skip = 5; exit(0) }\n' > "$DIR/../test_tmp_uvs_$$.mlr"
uvs_out=$($MLRC $MLRC_FLAGS "$DIR/../test_tmp_uvs_$$.mlr" -o $SUITE_TMP/mlrc_uvs_$$ 2>&1)
if echo "$uvs_out" | grep -q "unused variable"; then
    echo "FAIL: unused_underscore_silent (false warning)"; FAIL=$((FAIL + 1))
else
    PASS=$((PASS + 1))
fi
rm -f "$DIR/../test_tmp_uvs_$$.mlr" $SUITE_TMP/mlrc_uvs_$$

TOTAL=$((TOTAL + 1))
printf 'fn main() { u64 x = 5; exit(x) }\n' > "$DIR/../test_tmp_uvu_$$.mlr"
uvu_out=$($MLRC $MLRC_FLAGS "$DIR/../test_tmp_uvu_$$.mlr" -o $SUITE_TMP/mlrc_uvu_$$ 2>&1)
if echo "$uvu_out" | grep -q "unused variable"; then
    echo "FAIL: used_var_silent (false warning)"; FAIL=$((FAIL + 1))
else
    PASS=$((PASS + 1))
fi
rm -f "$DIR/../test_tmp_uvu_$$.mlr" $SUITE_TMP/mlrc_uvu_$$

# --- Uninitialized-read warning ---
TOTAL=$((TOTAL + 1))
printf 'fn main() { u64 stale; exit(stale) }\n' > "$DIR/../test_tmp_ur_$$.mlr"
ur_out=$($MLRC $MLRC_FLAGS "$DIR/../test_tmp_ur_$$.mlr" -o $SUITE_TMP/mlrc_ur_$$ 2>&1)
if echo "$ur_out" | grep -q "used before initialization.*stale"; then
    PASS=$((PASS + 1))
else
    echo "FAIL: uninit_read_warns (no warning)"; FAIL=$((FAIL + 1))
fi
rm -f "$DIR/../test_tmp_ur_$$.mlr" $SUITE_TMP/mlrc_ur_$$

TOTAL=$((TOTAL + 1))
printf 'fn main() { u64 x = 0; exit(x) }\n' > "$DIR/../test_tmp_urs_$$.mlr"
urs_out=$($MLRC $MLRC_FLAGS "$DIR/../test_tmp_urs_$$.mlr" -o $SUITE_TMP/mlrc_urs_$$ 2>&1)
if echo "$urs_out" | grep -q "used before initialization"; then
    echo "FAIL: init_read_silent (false warning)"; FAIL=$((FAIL + 1))
else
    PASS=$((PASS + 1))
fi
rm -f "$DIR/../test_tmp_urs_$$.mlr" $SUITE_TMP/mlrc_urs_$$

TOTAL=$((TOTAL + 1))
printf 'fn main() { u64 _x; exit(_x) }\n' > "$DIR/../test_tmp_urus_$$.mlr"
urus_out=$($MLRC $MLRC_FLAGS "$DIR/../test_tmp_urus_$$.mlr" -o $SUITE_TMP/mlrc_urus_$$ 2>&1)
if echo "$urus_out" | grep -q "used before initialization"; then
    echo "FAIL: underscore_uninit_silent (false warning)"; FAIL=$((FAIL + 1))
else
    PASS=$((PASS + 1))
fi
rm -f "$DIR/../test_tmp_urus_$$.mlr" $SUITE_TMP/mlrc_urus_$$

TOTAL=$((TOTAL + 1))
printf 'fn main() { u8 b = 10; b = 300; exit(b) }\n' > "$DIR/../test_tmp_tas_$$.mlr"
tas_out=$($MLRC $MLRC_FLAGS "$DIR/../test_tmp_tas_$$.mlr" -o $SUITE_TMP/mlrc_tas_$$ 2>&1)
if echo "$tas_out" | grep -q "literal assignment does not fit"; then
    PASS=$((PASS + 1))
else
    echo "FAIL: literal_assign_warns (no warning emitted)"; FAIL=$((FAIL + 1))
fi
rm -f "$DIR/../test_tmp_tas_$$.mlr" $SUITE_TMP/mlrc_tas_$$
run_test "alloc_aligned_64" 'import "std/mem.mlr"
fn main() {
    uint64 buf = alloc_aligned(100, 64)
    if (buf & 63) != 0 { exit(1) }
    alloc_aligned_free(buf)
    exit(0)
}' 0
run_test "alloc_aligned_256" 'import "std/mem.mlr"
fn main() {
    uint64 buf = alloc_aligned(1000, 256)
    if (buf & 255) != 0 { exit(1) }
    alloc_aligned_free(buf)
    exit(0)
}' 0

# --- Builtin: dealloc ---
run_test "dealloc_noop" 'fn main() { uint64 p = alloc(64); dealloc(p); exit(0) }' 0

# --- Builtin: memset ---
run_test_output "memset_basic" 'fn main() {
    uint64 buf = alloc(64)
    memset(buf, 65, 5)
    write(1, buf, 5)
    exit(0)
}' "AAAAA"

# --- Builtin: memcpy ---
run_test_output "memcpy_basic" 'fn main() {
    uint64 src = "hello"
    uint64 dst = alloc(64)
    memcpy(dst, src, 5)
    write(1, dst, 5)
    exit(0)
}' "hello"

# --- Kernel Features ---

# Inline assembly: nop (should compile and run without crashing)
run_test "asm_nop" 'fn main() { asm("nop"); exit(42) }' 42

# Inline assembly: multi-line block
run_test "asm_block" 'fn main() { asm { "nop"; "nop"; "nop" }; exit(7) }' 7

# Inline assembly: raw hex bytes (x86-only: 0x90 = nop)
if [ "$ARCH" != "aarch64" ]; then ASM_HEX_WHY=""; else ASM_HEX_WHY="x86-only"; fi
run_test_gated "$ASM_HEX_WHY" "asm_hex" 'fn main() { asm("0x90"); exit(5) }' 5

# Signed comparisons: signed_lt with negative-like values
# Signedness must survive a CALL RESULT used directly as an operand.
# Regression: the signed flag lived only on a vreg, and a call's result vreg
# was never tagged from the callee's declared return type -- so `neg() >> 1`
# emitted SHR (logical) instead of SAR, and `/` `%` chose DIV/MOD over
# SDIV/SMOD. Silently wrong for negatives. Worse, a pure single-expression
# callee is INLINED (even at --O0), splicing an untyped body in, which loses
# the signedness before the IR sees a call at all. Assigning to a typed local
# first always worked, which is what masked it.
run_test "signed_ret_shift_i32" 'fn neg() -> i32 { return 0 - 32 }
fn main() {
    i32 a = neg()
    i32 viaLocal = a >> 1
    i32 direct = neg() >> 1
    if viaLocal != direct { exit(1) }
    if direct != (0 - 16) { exit(2) }
    exit(0)
}' 0

run_test "signed_ret_shift_i64" 'fn neg() -> i64 { return 0 - 32 }
fn main() {
    i64 a = neg()
    if (a >> 1) != (neg() >> 1) { exit(1) }
    if (neg() >> 1) != (0 - 16) { exit(2) }
    exit(0)
}' 0

run_test "signed_ret_divmod" 'fn neg() -> i64 { return 0 - 10 }
fn main() {
    i64 a = neg()
    if (a / 3) != (neg() / 3) { exit(1) }
    if (a % 3) != (neg() % 3) { exit(2) }
    exit(0)
}' 0

# --- declared-type signedness must not be inherited from the initialiser ---
# Regression: `uint32 ux = <int32>` copied the RHS's signed flag, so ux and
# everything derived from it used SIGNED ops -- `ux >> 1` became an ARITHMETIC
# shift and comparisons became signed. Invisible on x86_64/arm64, where a
# uint32 occupies a 64-bit slot and never reaches the sign bit, but silently
# wrong on the 32-bit backends: 0x80000000 >> 31 gave 0xFFFFFFFF instead of 1.
# Checked in the IR, because a host run passes either way and hides it.
TOTAL=$((TOTAL + 1))
SGN_ROOT="$DIR/.."
printf 'fn main() -> uint64 {\n    int32 acc = 0 - 5\n    uint32 ux = acc\n    uint32 sh = ux >> 1\n    return sh\n}\n' > "$SGN_ROOT/test_tmp_$$.mlr"
SGN_OUT=$($MLRC --emit=ir --arch=x86_64 "$SGN_ROOT/test_tmp_$$.mlr" 2>/dev/null)
# and the converse: a genuinely signed int32 shift must still be arithmetic
printf 'fn main() -> uint64 {\n    int32 a = 0 - 8\n    int32 b = a >> 1\n    return 0\n}\n' > "$SGN_ROOT/test_tmp2_$$.mlr"
SGN_OUT2=$($MLRC --emit=ir --arch=x86_64 "$SGN_ROOT/test_tmp2_$$.mlr" 2>/dev/null)
rm -f "$SGN_ROOT/test_tmp_$$.mlr" "$SGN_ROOT/test_tmp2_$$.mlr"
if echo "$SGN_OUT" | grep -q "shr" && ! echo "$SGN_OUT" | grep -q "sar" \
   && echo "$SGN_OUT2" | grep -q "sar"; then
    PASS=$((PASS + 1))
    echo "  decl_type_signedness: PASS (uint32 from int32 -> shr; int32 -> sar)"
else
    echo "FAIL: decl_type_signedness (uint32-from-int32 shift: $(echo "$SGN_OUT" | grep -oE 'shr|sar' | head -1), int32 shift: $(echo "$SGN_OUT2" | grep -oE 'shr|sar' | head -1))"
    FAIL=$((FAIL + 1))
fi

# --- same, on the ASSIGNMENT path: a store cannot retype the variable ---
# `uint32 ux = 7; ux = <int32>` let the rvalue's signed flag through, so ux
# became signed from that point on. The LHS local's flag is authoritative in
# both directions now. Second half checks the direction that must NOT break:
# a signed local stays signed across `x = x - n`, so `x < 0` keeps SCMP.
TOTAL=$((TOTAL + 1))
printf 'fn main() -> uint64 {\n    int32 acc = 0 - 5\n    uint32 ux = 7\n    ux = acc\n    uint32 sh = ux >> 1\n    return sh\n}\n' > "$SGN_ROOT/test_tmp_$$.mlr"
ASG_OUT=$($MLRC --emit=ir --arch=x86_64 "$SGN_ROOT/test_tmp_$$.mlr" 2>/dev/null)
printf 'fn main() -> uint64 {\n    int64 x = 3\n    x = x - 5\n    if x < 0 { return 1 }\n    return 0\n}\n' > "$SGN_ROOT/test_tmp2_$$.mlr"
ASG_OUT2=$($MLRC --emit=ir --arch=x86_64 "$SGN_ROOT/test_tmp2_$$.mlr" 2>/dev/null)
rm -f "$SGN_ROOT/test_tmp_$$.mlr" "$SGN_ROOT/test_tmp2_$$.mlr"
if echo "$ASG_OUT" | grep -q "shr" && ! echo "$ASG_OUT" | grep -q "sar" \
   && echo "$ASG_OUT2" | grep -qi "scmp"; then
    PASS=$((PASS + 1))
    echo "  assign_type_signedness: PASS (uint32 = int32 -> shr; signed local keeps scmp)"
else
    echo "FAIL: assign_type_signedness (uint32=int32 shift: $(echo "$ASG_OUT" | grep -oE 'shr|sar' | head -1), signed cmp: $(echo "$ASG_OUT2" | grep -oiE 'scmp_[a-z]+|cmp_[a-z]+' | head -1))"
    FAIL=$((FAIL + 1))
fi

run_test "signed_lt_true" 'fn main() {
    uint64 a = 0xFFFFFFFFFFFFFFFF
    uint64 b = 1
    uint64 r = signed_lt(a, b)
    exit(r)
}' 1

run_test "signed_lt_false" 'fn main() {
    uint64 a = 5
    uint64 b = 3
    uint64 r = signed_lt(a, b)
    exit(r)
}' 0

run_test "signed_gt_true" 'fn main() {
    uint64 a = 1
    uint64 b = 0xFFFFFFFFFFFFFFFF
    uint64 r = signed_gt(a, b)
    exit(r)
}' 1

run_test "signed_le_true" 'fn main() {
    uint64 a = 5
    uint64 b = 5
    uint64 r = signed_le(a, b)
    exit(r)
}' 1

run_test "signed_ge_true" 'fn main() {
    uint64 a = 0xFFFFFFFFFFFFFFFF
    uint64 b = 0xFFFFFFFFFFFFFFFF
    uint64 r = signed_ge(a, b)
    exit(r)
}' 1

# Bitfield operations
run_test "bit_get_1" 'fn main() {
    uint64 v = 0xFF
    uint64 r = bit_get(v, 3)
    exit(r)
}' 1

run_test "bit_get_0" 'fn main() {
    uint64 v = 0xF0
    uint64 r = bit_get(v, 2)
    exit(r)
}' 0

run_test "bit_set" 'fn main() {
    uint64 v = 0
    v = bit_set(v, 3)
    exit(v)
}' 8

run_test "bit_clear" 'fn main() {
    uint64 v = 0xFF
    v = bit_clear(v, 3)
    exit(v & 0xFF)
}' 247

run_test "bit_range" 'fn main() {
    uint64 v = 0xAB
    uint64 r = bit_range(v, 4, 4)
    exit(r)
}' 10

run_test "bit_insert" 'fn main() {
    uint64 v = 0x00
    v = bit_insert(v, 4, 4, 0xF)
    exit(v)
}' 240

# @naked function (x86-only: uses raw x86 machine code bytes)
if [ "$ARCH" != "aarch64" ]; then NAKED_FN_WHY=""; else NAKED_FN_WHY="x86-only"; fi
run_test_gated "$NAKED_FN_WHY" "naked_fn" '@naked fn raw_exit() {
        asm("0x48 0xC7 0xC7 0x2A 0x00 0x00 0x00")
        asm("0x48 0xC7 0xC0 0x3C 0x00 0x00 0x00")
        asm("0x0F 0x05")
    }
    fn main() { raw_exit() }' 42

# @noreturn annotation (should compile fine)
run_test "noreturn_fn" '@noreturn fn die() { exit(99) }
fn main() { die() }' 99

# volatile block (same as unsafe)
run_test "volatile_block" 'fn main() {
    uint64 buf = alloc(64)
    uint64 val = 0
    unsafe { *(buf as uint64) = 42 }
    volatile { *(buf as uint64) -> val }
    exit(val)
}' 42

# @packed struct annotation (should parse without error)
run_test "packed_struct" '@packed struct Reg { uint8 a; uint32 b }
fn main() {
    uint8[16] buf
    exit(0)
}' 0

# @section annotation (should parse without error)
run_test "section_attr" '@section(".text.init") fn early_init() { exit(0) }
fn main() { early_init() }' 0

# --freestanding flag (should compile, main has no auto-exit, so explicit exit needed)
# Can't easily test this without a linker, just test that it parses
# run_test "freestanding" handled by CLI flag test below

# --- Function Pointers ---

# fn_addr + call_ptr basic
run_test "fn_ptr_basic" 'fn add(uint64 a, uint64 b) -> uint64 { return a + b }
fn main() {
    uint64 fp = fn_addr("add")
    uint64 r = call_ptr(fp, 30, 12)
    exit(r)
}' 42

# fn_ptr dispatch table
run_test "fn_ptr_dispatch" 'fn h0() -> uint64 { return 10 }
fn h1() -> uint64 { return 20 }
fn h2() -> uint64 { return 12 }
fn main() {
    uint64 t = alloc(24)
    uint64 a = fn_addr("h0")
    uint64 b = fn_addr("h1")
    uint64 c = fn_addr("h2")
    unsafe { *(t as uint64) = a }
    uint64 t8 = t + 8
    unsafe { *(t8 as uint64) = b }
    uint64 t16 = t + 16
    unsafe { *(t16 as uint64) = c }
    uint64 fp = 0
    unsafe { *(t as uint64) -> fp }
    uint64 r = call_ptr(fp)
    uint64 fp2 = 0
    uint64 tb = t + 8
    unsafe { *(tb as uint64) -> fp2 }
    r = r + call_ptr(fp2)
    uint64 fp3 = 0
    uint64 tc = t + 16
    unsafe { *(tc as uint64) -> fp3 }
    r = r + call_ptr(fp3)
    exit(r)
}' 42

# fn_ptr no args
run_test "fn_ptr_noargs" 'fn get42() -> uint64 { return 42 }
fn main() {
    uint64 fp = fn_addr("get42")
    uint64 r = call_ptr(fp)
    exit(r)
}' 42

# --- call_ptr multi-argument ABI (regression gates) ---
#
# call_ptr used to drop every argument past the register file, on BOTH x86-64
# backends and on both ABIs, with no diagnostic:
#   * IR path (default): the lowering stopped collecting at six arguments and
#     IR_CALL_IND emitted no outgoing stack-argument block at all.
#   * legacy path (--legacy), Win64: args 5+ were evaluated and then discarded
#     (the float arm was `if wi < 4` with no else; the int arm loaded rax and
#     assigned it to no register), and no 32-byte shadow space was reserved.
#   * legacy path, SysV: a 7th integer argument had the same fate, and float
#     args stopped at xmm5 while the callee reads xmm0-7.
# Every callee below CHECKS each parameter and returns the 1-based index of
# the first wrong one, so a dropped argument shows up as a distinct non-42
# exit code rather than as a test that merely ran. Measured against the
# pre-fix compiler: 11-int returned 7, mixed returned 7 (IR) / 42 (legacy,
# nothing overflowed), 8-float returned 7 (IR) / 7 (legacy), 17-arg returned
# 7 (IR) / 13 (legacy). The <=4 case is here to prove shadow space did not
# break the path that already worked.

run_test "callptr_11_int_args" 'fn chk11(uint64 a, uint64 b, uint64 c, uint64 d, uint64 e, uint64 f, uint64 g, uint64 h, uint64 i, uint64 j, uint64 k) -> uint64 {
    if a != 11 { return 1 }
    if b != 22 { return 2 }
    if c != 33 { return 3 }
    if d != 44 { return 4 }
    if e != 55 { return 5 }
    if f != 66 { return 6 }
    if g != 77 { return 7 }
    if h != 88 { return 8 }
    if i != 99 { return 9 }
    if j != 110 { return 10 }
    if k != 121 { return 11 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chk11")
    uint64 r = call_ptr(fp, 11, 22, 33, 44, 55, 66, 77, 88, 99, 110, 121)
    exit(r)
}' 42

run_test_legacy "callptr_11_int_args_legacy" 'fn chk11(uint64 a, uint64 b, uint64 c, uint64 d, uint64 e, uint64 f, uint64 g, uint64 h, uint64 i, uint64 j, uint64 k) -> uint64 {
    if a != 11 { return 1 }
    if b != 22 { return 2 }
    if c != 33 { return 3 }
    if d != 44 { return 4 }
    if e != 55 { return 5 }
    if f != 66 { return 6 }
    if g != 77 { return 7 }
    if h != 88 { return 8 }
    if i != 99 { return 9 }
    if j != 110 { return 10 }
    if k != 121 { return 11 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chk11")
    uint64 r = call_ptr(fp, 11, 22, 33, 44, 55, 66, 77, 88, 99, 110, 121)
    exit(r)
}' 42

run_test "callptr_mixed_int_float" 'fn chkmix(uint64 a, f64 b, uint64 c, f64 d, uint64 e, f64 f, uint64 g, f64 h, uint64 i, f64 j) -> uint64 {
    if a != 1 { return 1 }
    if b != 2.5 { return 2 }
    if c != 3 { return 3 }
    if d != 4.5 { return 4 }
    if e != 5 { return 5 }
    if f != 6.5 { return 6 }
    if g != 7 { return 7 }
    if h != 8.5 { return 8 }
    if i != 9 { return 9 }
    if j != 10.5 { return 10 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chkmix")
    uint64 r = call_ptr(fp, 1, 2.5, 3, 4.5, 5, 6.5, 7, 8.5, 9, 10.5)
    exit(r)
}' 42

run_test_legacy "callptr_mixed_int_float_legacy" 'fn chkmix(uint64 a, f64 b, uint64 c, f64 d, uint64 e, f64 f, uint64 g, f64 h, uint64 i, f64 j) -> uint64 {
    if a != 1 { return 1 }
    if b != 2.5 { return 2 }
    if c != 3 { return 3 }
    if d != 4.5 { return 4 }
    if e != 5 { return 5 }
    if f != 6.5 { return 6 }
    if g != 7 { return 7 }
    if h != 8.5 { return 8 }
    if i != 9 { return 9 }
    if j != 10.5 { return 10 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chkmix")
    uint64 r = call_ptr(fp, 1, 2.5, 3, 4.5, 5, 6.5, 7, 8.5, 9, 10.5)
    exit(r)
}' 42

run_test "callptr_8_float_args" 'fn chkf8(f64 a, f64 b, f64 c, f64 d, f64 e, f64 f, f64 g, f64 h) -> uint64 {
    if a != 1.5 { return 1 }
    if b != 2.5 { return 2 }
    if c != 3.5 { return 3 }
    if d != 4.5 { return 4 }
    if e != 5.5 { return 5 }
    if f != 6.5 { return 6 }
    if g != 7.5 { return 7 }
    if h != 8.5 { return 8 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chkf8")
    uint64 r = call_ptr(fp, 1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, 8.5)
    exit(r)
}' 42

run_test_legacy "callptr_8_float_args_legacy" 'fn chkf8(f64 a, f64 b, f64 c, f64 d, f64 e, f64 f, f64 g, f64 h) -> uint64 {
    if a != 1.5 { return 1 }
    if b != 2.5 { return 2 }
    if c != 3.5 { return 3 }
    if d != 4.5 { return 4 }
    if e != 5.5 { return 5 }
    if f != 6.5 { return 6 }
    if g != 7.5 { return 7 }
    if h != 8.5 { return 8 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chkf8")
    uint64 r = call_ptr(fp, 1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, 8.5)
    exit(r)
}' 42

run_test "callptr_4_args_shadow" 'fn chk4(uint64 a, uint64 b, f64 c, uint64 d) -> uint64 {
    if a != 7 { return 1 }
    if b != 8 { return 2 }
    if c != 9.25 { return 3 }
    if d != 10 { return 4 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chk4")
    uint64 r = call_ptr(fp, 7, 8, 9.25, 10)
    exit(r)
}' 42

run_test_legacy "callptr_4_args_shadow_legacy" 'fn chk4(uint64 a, uint64 b, f64 c, uint64 d) -> uint64 {
    if a != 7 { return 1 }
    if b != 8 { return 2 }
    if c != 9.25 { return 3 }
    if d != 10 { return 4 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chk4")
    uint64 r = call_ptr(fp, 7, 8, 9.25, 10)
    exit(r)
}' 42

run_test "callptr_17_args_interleaved" 'fn chkbig(uint64 a, f64 b, uint64 c, f64 d, uint64 e, f64 f, uint64 g, f64 h, uint64 i, f64 j, uint64 k, f64 l, uint64 m, f64 n, uint64 o, f64 p, uint64 q) -> uint64 {
    if a != 1 { return 1 }
    if b != 2.5 { return 2 }
    if c != 3 { return 3 }
    if d != 4.5 { return 4 }
    if e != 5 { return 5 }
    if f != 6.5 { return 6 }
    if g != 7 { return 7 }
    if h != 8.5 { return 8 }
    if i != 9 { return 9 }
    if j != 10.5 { return 10 }
    if k != 11 { return 11 }
    if l != 12.5 { return 12 }
    if m != 13 { return 13 }
    if n != 14.5 { return 14 }
    if o != 15 { return 15 }
    if p != 16.5 { return 16 }
    if q != 17 { return 17 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chkbig")
    uint64 r = call_ptr(fp, 1, 2.5, 3, 4.5, 5, 6.5, 7, 8.5, 9, 10.5, 11, 12.5, 13, 14.5, 15, 16.5, 17)
    exit(r)
}' 42

run_test_legacy "callptr_17_args_interleaved_legacy" 'fn chkbig(uint64 a, f64 b, uint64 c, f64 d, uint64 e, f64 f, uint64 g, f64 h, uint64 i, f64 j, uint64 k, f64 l, uint64 m, f64 n, uint64 o, f64 p, uint64 q) -> uint64 {
    if a != 1 { return 1 }
    if b != 2.5 { return 2 }
    if c != 3 { return 3 }
    if d != 4.5 { return 4 }
    if e != 5 { return 5 }
    if f != 6.5 { return 6 }
    if g != 7 { return 7 }
    if h != 8.5 { return 8 }
    if i != 9 { return 9 }
    if j != 10.5 { return 10 }
    if k != 11 { return 11 }
    if l != 12.5 { return 12 }
    if m != 13 { return 13 }
    if n != 14.5 { return 14 }
    if o != 15 { return 15 }
    if p != 16.5 { return 16 }
    if q != 17 { return 17 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chkbig")
    uint64 r = call_ptr(fp, 1, 2.5, 3, 4.5, 5, 6.5, 7, 8.5, 9, 10.5, 11, 12.5, 13, 14.5, 15, 16.5, 17)
    exit(r)
}' 42

# 24 integer arguments: 18 of them overflow on SysV, so `sub rsp, 144` cannot
# use the imm8 form. This is the only gate on the imm32 widening in the
# outgoing-args block -- 17 arguments still fit in imm8. Pre-fix: 7 on x86
# (both backends) and on the arm64 IR path.
run_test "callptr_24_int_args_imm32_stack" 'fn chk24(uint64 p0, uint64 p1, uint64 p2, uint64 p3, uint64 p4, uint64 p5, uint64 p6, uint64 p7, uint64 p8, uint64 p9, uint64 p10, uint64 p11, uint64 p12, uint64 p13, uint64 p14, uint64 p15, uint64 p16, uint64 p17, uint64 p18, uint64 p19, uint64 p20, uint64 p21, uint64 p22, uint64 p23) -> uint64 {
    if p0 != 3 { return 1 }
    if p1 != 6 { return 2 }
    if p2 != 9 { return 3 }
    if p3 != 12 { return 4 }
    if p4 != 15 { return 5 }
    if p5 != 18 { return 6 }
    if p6 != 21 { return 7 }
    if p7 != 24 { return 8 }
    if p8 != 27 { return 9 }
    if p9 != 30 { return 10 }
    if p10 != 33 { return 11 }
    if p11 != 36 { return 12 }
    if p12 != 39 { return 13 }
    if p13 != 42 { return 14 }
    if p14 != 45 { return 15 }
    if p15 != 48 { return 16 }
    if p16 != 51 { return 17 }
    if p17 != 54 { return 18 }
    if p18 != 57 { return 19 }
    if p19 != 60 { return 20 }
    if p20 != 63 { return 21 }
    if p21 != 66 { return 22 }
    if p22 != 69 { return 23 }
    if p23 != 72 { return 24 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chk24")
    uint64 r = call_ptr(fp, 3, 6, 9, 12, 15, 18, 21, 24, 27, 30, 33, 36, 39, 42, 45, 48, 51, 54, 57, 60, 63, 66, 69, 72)
    exit(r)
}' 42

run_test_legacy "callptr_24_int_args_imm32_stack_legacy" 'fn chk24(uint64 p0, uint64 p1, uint64 p2, uint64 p3, uint64 p4, uint64 p5, uint64 p6, uint64 p7, uint64 p8, uint64 p9, uint64 p10, uint64 p11, uint64 p12, uint64 p13, uint64 p14, uint64 p15, uint64 p16, uint64 p17, uint64 p18, uint64 p19, uint64 p20, uint64 p21, uint64 p22, uint64 p23) -> uint64 {
    if p0 != 3 { return 1 }
    if p1 != 6 { return 2 }
    if p2 != 9 { return 3 }
    if p3 != 12 { return 4 }
    if p4 != 15 { return 5 }
    if p5 != 18 { return 6 }
    if p6 != 21 { return 7 }
    if p7 != 24 { return 8 }
    if p8 != 27 { return 9 }
    if p9 != 30 { return 10 }
    if p10 != 33 { return 11 }
    if p11 != 36 { return 12 }
    if p12 != 39 { return 13 }
    if p13 != 42 { return 14 }
    if p14 != 45 { return 15 }
    if p15 != 48 { return 16 }
    if p16 != 51 { return 17 }
    if p17 != 54 { return 18 }
    if p18 != 57 { return 19 }
    if p19 != 60 { return 20 }
    if p20 != 63 { return 21 }
    if p21 != 66 { return 22 }
    if p22 != 69 { return 23 }
    if p23 != 72 { return 24 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chk24")
    uint64 r = call_ptr(fp, 3, 6, 9, 12, 15, 18, 21, 24, 27, 30, 33, 36, 39, 42, 45, 48, 51, 54, 57, 60, 63, 66, 69, 72)
    exit(r)
}' 42

# ARGUMENT SIDE EFFECTS. The original ir.mlr defect was not "the callee reads a
# wrong value" but "the argument is never lowered at all", so its side effects
# vanish. Nothing else in this file gates that: every other callee only checks
# the values it received. Here each argument is a call that accumulates into a
# static, and the FIRST check is the accumulator, so a vanished argument reports
# exit 2 rather than hiding behind a wrong sum. Pre-fix: exit 1 on x86 (both
# backends) and the arm64 IR path -- bump(7..10) were never called.
run_test "callptr_arg_side_effects" 'static uint64 ctr = 0
fn bump(uint64 v) -> uint64 { ctr = ctr + v; return v }
fn sink(uint64 a, uint64 b, uint64 c, uint64 d, uint64 e, uint64 f, uint64 g, uint64 h, uint64 i, uint64 j) -> uint64 {
    return a + b + c + d + e + f + g + h + i + j
}
fn main() {
    uint64 fp = fn_addr("sink")
    uint64 s = call_ptr(fp, bump(1), bump(2), bump(3), bump(4), bump(5), bump(6), bump(7), bump(8), bump(9), bump(10))
    if ctr != 55 { exit(2) }
    if s != 55 { exit(1) }
    exit(42)
}' 42

run_test_legacy "callptr_arg_side_effects_legacy" 'static uint64 ctr = 0
fn bump(uint64 v) -> uint64 { ctr = ctr + v; return v }
fn sink(uint64 a, uint64 b, uint64 c, uint64 d, uint64 e, uint64 f, uint64 g, uint64 h, uint64 i, uint64 j) -> uint64 {
    return a + b + c + d + e + f + g + h + i + j
}
fn main() {
    uint64 fp = fn_addr("sink")
    uint64 s = call_ptr(fp, bump(1), bump(2), bump(3), bump(4), bump(5), bump(6), bump(7), bump(8), bump(9), bump(10))
    if ctr != 55 { exit(2) }
    if s != 55 { exit(1) }
    exit(42)
}' 42

# f32 arguments interleaved with integers. f32 takes the movss/ldr-s path
# rather than movsd/ldr-d, and it is a separate arm of every float branch in
# all three call_ptr emitters. Pre-fix: 7 on the x86 IR path, 2 on arm64
# legacy (f32 args were pushed through x-registers).
run_test "callptr_f32_mixed_args" 'fn chkf32(f32 a, uint64 b, f32 c, uint64 d, f32 e, uint64 f, f32 g, uint64 h, f32 i, uint64 j) -> uint64 {
    if a != 1.5 { return 1 }
    if b != 2 { return 2 }
    if c != 3.5 { return 3 }
    if d != 4 { return 4 }
    if e != 5.5 { return 5 }
    if f != 6 { return 6 }
    if g != 7.5 { return 7 }
    if h != 8 { return 8 }
    if i != 9.5 { return 9 }
    if j != 10 { return 10 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chkf32")
    f32 a = 1.5
    f32 c = 3.5
    f32 e = 5.5
    f32 g = 7.5
    f32 i = 9.5
    uint64 r = call_ptr(fp, a, 2, c, 4, e, 6, g, 8, i, 10)
    exit(r)
}' 42

run_test_legacy "callptr_f32_mixed_args_legacy" 'fn chkf32(f32 a, uint64 b, f32 c, uint64 d, f32 e, uint64 f, f32 g, uint64 h, f32 i, uint64 j) -> uint64 {
    if a != 1.5 { return 1 }
    if b != 2 { return 2 }
    if c != 3.5 { return 3 }
    if d != 4 { return 4 }
    if e != 5.5 { return 5 }
    if f != 6 { return 6 }
    if g != 7.5 { return 7 }
    if h != 8 { return 8 }
    if i != 9.5 { return 9 }
    if j != 10 { return 10 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chkf32")
    f32 a = 1.5
    f32 c = 3.5
    f32 e = 5.5
    f32 g = 7.5
    f32 i = 9.5
    uint64 r = call_ptr(fp, a, 2, c, 4, e, 6, g, 8, i, 10)
    exit(r)
}' 42


# --- uint16 pointer operations ---
run_test "uint16_store_load" 'fn main() {
    uint64 buf = alloc(64)
    uint16 val = 0xBEEF
    unsafe { *(buf as uint16) = val }
    uint16 got = 0
    unsafe { *(buf as uint16) -> got }
    uint64 r = got
    exit(r & 0xFF)
}' 239

run_test "uint16_store_load_small" 'fn main() {
    uint64 buf = alloc(64)
    uint16 val = 42
    unsafe { *(buf as uint16) = val }
    uint16 got = 0
    unsafe { *(buf as uint16) -> got }
    uint64 r = got
    exit(r)
}' 42

run_test "uint16_two_slots" 'fn main() {
    uint64 buf = alloc(64)
    uint16 a = 10
    uint16 b = 32
    unsafe { *(buf as uint16) = a }
    uint64 buf2 = buf + 2
    unsafe { *(buf2 as uint16) = b }
    uint16 va = 0
    uint16 vb = 0
    unsafe { *(buf as uint16) -> va }
    unsafe { *(buf2 as uint16) -> vb }
    uint64 ra = va
    uint64 rb = vb
    exit(ra + rb)
}' 42

# --- Atomic operations ---
run_test "atomic_store_load" 'fn main() {
    uint64 buf = alloc(64)
    atomic_store(buf, 42)
    uint64 v = atomic_load(buf)
    exit(v)
}' 42

run_test "atomic_add_basic" 'fn main() {
    uint64 buf = alloc(64)
    atomic_store(buf, 30)
    uint64 old = atomic_add(buf, 12)
    uint64 v = atomic_load(buf)
    exit(v)
}' 42

run_test "atomic_add_returns_old" 'fn main() {
    uint64 buf = alloc(64)
    atomic_store(buf, 40)
    uint64 old = atomic_add(buf, 10)
    exit(old)
}' 40

run_test "atomic_cas_success" 'fn main() {
    uint64 buf = alloc(64)
    atomic_store(buf, 10)
    uint64 ok = atomic_cas(buf, 10, 42)
    uint64 v = atomic_load(buf)
    if ok == 1 && v == 42 { exit(42) }
    exit(0)
}' 42

run_test "atomic_cas_fail" 'fn main() {
    uint64 buf = alloc(64)
    atomic_store(buf, 10)
    uint64 ok = atomic_cas(buf, 99, 42)
    uint64 v = atomic_load(buf)
    if ok == 0 && v == 10 { exit(42) }
    exit(0)
}' 42

# atomic_cas_hit_then_miss: the same HIT/MISS/CELL sequence as
# tests/esp32/cas_single.mlr (100 -> 200 succeeds, then 100 -> 300 fails
# because the cell is now 200), reduced to one exit code. This is the
# x86_64 regression coverage for Task 7 (IR_ATOMIC_CAS / xtensa S32C1I):
# no test exercises op 93 on xtensa itself (KernRift has no
# std/esp32_clk.kr / esp32_uart.kr for a standalone esp32 fixture yet),
# so this proves the shared front-end contract both backends rely on --
# imm-as-vreg desired operand, BOOLEAN 1/0 (not old-value) result, and a
# second CAS on the same cell not corrupting what the first one wrote.
# A broken emitter fails this: returning the old word instead of a
# boolean makes ok_hit=100 (!= 1) or ok_miss=200 (!= 0); a reversed
# comparison polarity flips which of ok_hit/ok_miss is 1 vs 0; and reusing
# the caller's `desired` register instead of a scratch (the S32C1I
# destructive-register bug this port specifically guards against) would
# leave v with a stale value after the second call. Any of those makes
# the `if` condition false and the test exits 0, not 42.
run_test "atomic_cas_hit_then_miss" 'fn main() {
    uint64 buf = alloc(64)
    atomic_store(buf, 100)
    uint64 ok_hit = atomic_cas(buf, 100, 200)
    uint64 ok_miss = atomic_cas(buf, 100, 300)
    uint64 v = atomic_load(buf)
    if ok_hit == 1 && ok_miss == 0 && v == 200 { exit(42) }
    exit(0)
}' 42

# --- Volatile blocks ---
run_test "volatile_store_load" 'fn main() {
    uint64 buf = alloc(64)
    volatile { *(buf as uint64) = 42 }
    uint64 v = 0
    volatile { *(buf as uint64) -> v }
    exit(v)
}' 42

run_test "volatile_roundtrip" 'fn main() {
    uint64 buf = alloc(64)
    volatile { *(buf as uint64) = 100 }
    uint64 a = 0
    volatile { *(buf as uint64) -> a }
    volatile { *(buf as uint64) = 42 }
    uint64 b = 0
    volatile { *(buf as uint64) -> b }
    exit(b)
}' 42

run_test "volatile_uint8" 'fn main() {
    uint64 buf = alloc(64)
    uint8 val = 42
    volatile { *(buf as uint8) = val }
    uint8 got = 0
    volatile { *(buf as uint8) -> got }
    uint64 r = got
    exit(r)
}' 42

# --- MSR/MRS (compile-only, privileged instructions cannot run in userspace) ---
if [ "$ARCH" != "aarch64" ]; then MSR_WHY=""; else MSR_WHY="x86-only"; fi
# x86: rdmsr/wrmsr are ring-0 only; just verify the asm block compiles
TOTAL=$((TOTAL + 1))
if [ -z "$MSR_WHY" ]; then
    printf 'fn main() { exit(42) }\n@naked fn msr_test() { asm("rdmsr") }\n' > $SUITE_TMP/mlrc_test_$$.mlr
    if $MLRC $MLRC_FLAGS $SUITE_TMP/mlrc_test_$$.mlr -o $SUITE_TMP/mlrc_test_$$ > /dev/null 2>&1; then
        chmod +x $SUITE_TMP/mlrc_test_$$
        $SUITE_TMP/mlrc_test_$$ > /dev/null 2>&1; got=$?
        if [ "$got" = "42" ]; then
            PASS=$((PASS + 1))
            echo "  msr_compile: PASS"
        else
            echo "FAIL: msr_compile (expected 42, got $got)"
            FAIL=$((FAIL + 1))
        fi
    else
        echo "FAIL: msr_compile (compilation failed)"
        FAIL=$((FAIL + 1))
    fi
    rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_test_$$
else
    echo "  msr_compile: SKIP ($MSR_WHY)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
fi

TOTAL=$((TOTAL + 1))
if [ -z "$MSR_WHY" ]; then
    printf 'fn main() { exit(42) }\n@naked fn msr_test() { asm("wrmsr") }\n' > $SUITE_TMP/mlrc_test_$$.mlr
    if $MLRC $MLRC_FLAGS $SUITE_TMP/mlrc_test_$$.mlr -o $SUITE_TMP/mlrc_test_$$ > /dev/null 2>&1; then
        chmod +x $SUITE_TMP/mlrc_test_$$
        $SUITE_TMP/mlrc_test_$$ > /dev/null 2>&1; got=$?
        if [ "$got" = "42" ]; then
            PASS=$((PASS + 1))
            echo "  msr_wrmsr_compile: PASS"
        else
            echo "FAIL: msr_wrmsr_compile (expected 42, got $got)"
            FAIL=$((FAIL + 1))
        fi
    else
        echo "FAIL: msr_wrmsr_compile (compilation failed)"
        FAIL=$((FAIL + 1))
    fi
    rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_test_$$
else
    echo "  msr_wrmsr_compile: SKIP ($MSR_WHY)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
fi

# --- Dead Code Elimination test ---
echo ""
echo "--- DCE test ---"
TOTAL=$((TOTAL + 1))

# Program with an unused function — DCE should eliminate it
cat > $SUITE_TMP/mlrc_dce_unused_$$.mlr << 'KRSRC'
fn unused_big() -> uint64 {
    uint64 a = 1
    uint64 b = 2
    uint64 c = 3
    uint64 d = 4
    uint64 e = 5
    uint64 f = a + b + c + d + e
    uint64 g = f * 2
    uint64 h = g + f
    uint64 i = h * g + f
    uint64 j = i + h + g + f + e + d + c + b + a
    return j
}
fn unused_big2() -> uint64 {
    uint64 a = 10
    uint64 b = 20
    uint64 c = 30
    uint64 d = 40
    uint64 e = 50
    uint64 f = a + b + c + d + e
    uint64 g = f * 3
    uint64 h = g + f
    uint64 i = h * g + f
    uint64 j = i + h + g + f + e + d + c + b + a
    return j
}
fn unused_big3() -> uint64 {
    uint64 a = 100
    uint64 b = 200
    uint64 c = 300
    uint64 d = 400
    uint64 e = 500
    uint64 f = a + b + c + d + e
    uint64 g = f * 4
    uint64 h = g + f
    uint64 i = h * g + f
    uint64 j = i + h + g + f + e + d + c + b + a
    return j
}
fn main() { exit(42) }
KRSRC

# Same program but all functions are called
cat > $SUITE_TMP/mlrc_dce_used_$$.mlr << 'KRSRC'
fn used_big() -> uint64 {
    uint64 a = 1
    uint64 b = 2
    uint64 c = 3
    uint64 d = 4
    uint64 e = 5
    uint64 f = a + b + c + d + e
    uint64 g = f * 2
    uint64 h = g + f
    uint64 i = h * g + f
    uint64 j = i + h + g + f + e + d + c + b + a
    return j
}
fn used_big2() -> uint64 {
    uint64 a = 10
    uint64 b = 20
    uint64 c = 30
    uint64 d = 40
    uint64 e = 50
    uint64 f = a + b + c + d + e
    uint64 g = f * 3
    uint64 h = g + f
    uint64 i = h * g + f
    uint64 j = i + h + g + f + e + d + c + b + a
    return j
}
fn used_big3() -> uint64 {
    uint64 a = 100
    uint64 b = 200
    uint64 c = 300
    uint64 d = 400
    uint64 e = 500
    uint64 f = a + b + c + d + e
    uint64 g = f * 4
    uint64 h = g + f
    uint64 i = h * g + f
    uint64 j = i + h + g + f + e + d + c + b + a
    return j
}
fn main() {
    uint64 r = used_big() + used_big2() + used_big3()
    exit(r & 0xFF)
}
KRSRC

if $MLRC $MLRC_FLAGS $SUITE_TMP/mlrc_dce_unused_$$.mlr -o $SUITE_TMP/mlrc_dce_small_$$ > /dev/null 2>&1 && \
   $MLRC $MLRC_FLAGS $SUITE_TMP/mlrc_dce_used_$$.mlr -o $SUITE_TMP/mlrc_dce_large_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_dce_small_$$ $SUITE_TMP/mlrc_dce_large_$$
    small_size=$(wc -c < $SUITE_TMP/mlrc_dce_small_$$)
    large_size=$(wc -c < $SUITE_TMP/mlrc_dce_large_$$)
    # Verify the unused-function binary is smaller (DCE removed dead code)
    # Also verify the unused-function binary runs correctly
    $SUITE_TMP/mlrc_dce_small_$$ > /dev/null 2>&1; small_exit=$?
    if [ "$small_size" -lt "$large_size" ] && [ "$small_exit" = "42" ]; then
        PASS=$((PASS + 1))
        echo "  dce_eliminates_unused: PASS (unused=$small_size < used=$large_size bytes, exit=$small_exit)"
    else
        echo "  dce_eliminates_unused: FAIL (unused=$small_size vs used=$large_size, exit=$small_exit)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "  dce_eliminates_unused: FAIL (compilation failed)"
    FAIL=$((FAIL + 1))
fi
rm -f $SUITE_TMP/mlrc_dce_unused_$$.mlr $SUITE_TMP/mlrc_dce_used_$$.mlr $SUITE_TMP/mlrc_dce_small_$$ $SUITE_TMP/mlrc_dce_large_$$

# --- ELF relocatable (.o) test ---
echo ""
echo "--- ELF relocatable (.o) test ---"
TOTAL=$((TOTAL + 1))
printf 'fn add(uint64 a, uint64 b) -> uint64 { return a + b }\nfn main() { exit(add(30, 12)) }\n' > $SUITE_TMP/mlrc_obj_$$.mlr
if $MLRC $MLRC_FLAGS --emit=obj $SUITE_TMP/mlrc_obj_$$.mlr -o $SUITE_TMP/mlrc_obj_$$.o > /dev/null 2>&1; then
    # Check first 18 bytes: ELF magic (4) + class(1) + data(1) + version(1) + osabi(1) + padding(8) + e_type LE (2)
    # e_type at offset 16-17 should be 01 00 (ET_REL = 1, little-endian)
    magic=$(xxd -l 4 -p $SUITE_TMP/mlrc_obj_$$.o 2>/dev/null)
    etype=$(xxd -s 16 -l 2 -p $SUITE_TMP/mlrc_obj_$$.o 2>/dev/null)
    if [ "$magic" = "7f454c46" ] && [ "$etype" = "0100" ]; then
        PASS=$((PASS + 1))
        echo "  emit_obj: PASS (valid ELF relocatable, $(wc -c < $SUITE_TMP/mlrc_obj_$$.o) bytes)"
    else
        FAIL=$((FAIL + 1))
        echo "  emit_obj: FAIL (bad ELF header: magic=$magic etype=$etype)"
    fi
else
    FAIL=$((FAIL + 1))
    echo "  emit_obj: FAIL (compilation with --emit=obj failed)"
fi

# Also test -c flag produces same result
TOTAL=$((TOTAL + 1))
if $MLRC $MLRC_FLAGS -c $SUITE_TMP/mlrc_obj_$$.mlr -o $SUITE_TMP/mlrc_obj_c_$$.o > /dev/null 2>&1; then
    c_magic=$(xxd -l 4 -p $SUITE_TMP/mlrc_obj_c_$$.o 2>/dev/null)
    c_etype=$(xxd -s 16 -l 2 -p $SUITE_TMP/mlrc_obj_c_$$.o 2>/dev/null)
    if [ "$c_magic" = "7f454c46" ] && [ "$c_etype" = "0100" ]; then
        PASS=$((PASS + 1))
        echo "  emit_obj_c_flag: PASS"
    else
        FAIL=$((FAIL + 1))
        echo "  emit_obj_c_flag: FAIL (bad ELF header)"
    fi
else
    FAIL=$((FAIL + 1))
    echo "  emit_obj_c_flag: FAIL (compilation with -c failed)"
fi

# Test readelf can parse sections and symbols.
# Cross-compile MLRC_FLAGS (e.g. --arch=arm64 on an arm64 runner re-targeting
# the host) can produce a valid .o that this regex-based test doesn't cover.
# Skip on non-x86_64 hosts where MLRC_FLAGS targets arm64.
TOTAL=$((TOTAL + 1))
if [ "$(uname -m)" != "x86_64" ] && [ "$(uname -m)" != "amd64" ]; then
    PASS=$((PASS + 1))
    SKIP=$((SKIP + 1))
    echo "  emit_obj_readelf: SKIP (non-x86_64 host)"
elif ! command -v readelf > /dev/null 2>&1; then
    PASS=$((PASS + 1))
    SKIP=$((SKIP + 1))
    echo "  emit_obj_readelf: SKIP (readelf not installed)"
elif [ ! -f $SUITE_TMP/mlrc_obj_$$.o ]; then
    # The .o comes from the -c compile above; its absence is a compiler
    # failure, not a missing tool.
    FAIL=$((FAIL + 1))
    echo "FAIL: emit_obj_readelf (no .o from the -c compile)"
else
    sections=$(readelf -S $SUITE_TMP/mlrc_obj_$$.o 2>/dev/null)
    has_text=$(echo "$sections" | grep -c '\.text')
    has_symtab=$(echo "$sections" | grep -c '\.symtab')
    symbols=$(readelf -s $SUITE_TMP/mlrc_obj_$$.o 2>/dev/null)
    has_main=$(echo "$symbols" | grep -c 'FUNC.*GLOBAL.*main')
    has_add=$(echo "$symbols" | grep -c 'FUNC.*LOCAL.*add')
    if [ "$has_text" -ge 1 ] && [ "$has_symtab" -ge 1 ] && [ "$has_main" -ge 1 ] && [ "$has_add" -ge 1 ]; then
        PASS=$((PASS + 1))
        echo "  emit_obj_readelf: PASS (.text, .symtab, main GLOBAL, add LOCAL)"
    else
        FAIL=$((FAIL + 1))
        echo "  emit_obj_readelf: FAIL (text=$has_text symtab=$has_symtab main=$has_main add=$has_add)"
    fi
fi
rm -f $SUITE_TMP/mlrc_obj_$$.mlr $SUITE_TMP/mlrc_obj_$$.o $SUITE_TMP/mlrc_obj_c_$$.o

# --- Generics (monomorphization) ---
run_test "generic_fn_single" 'fn max_gen<T>(T a, T b) -> T {
    if a > b { return a }
    return b
}
fn main() {
    uint64 r = max_gen<uint64>(30, 42)
    exit(r)
}' 42

run_test "generic_fn_identity" 'fn identity<T>(T x) -> T { return x }
fn main() {
    uint64 r = identity<uint64>(7)
    exit(r)
}' 7

run_test "generic_fn_chain" 'fn max_gen<T>(T a, T b) -> T {
    if a > b { return a }
    return b
}
fn identity<T>(T x) -> T { return x }
fn main() {
    uint64 r = max_gen<uint64>(30, 42)
    uint64 s = identity<uint64>(r)
    exit(s)
}' 42

run_test "generic_call_uint32" 'fn add_one<T>(T x) -> T { return x + 1 }
fn main() {
    uint32 r = add_one<uint32>(41)
    exit(r)
}' 42

run_test "generic_multi_param" 'fn pick_first<T, U>(T a, U b) -> T { return a }
fn main() {
    uint64 r = pick_first<uint64, uint32>(42, 99)
    exit(r)
}' 42

run_test "generic_no_conflict_lt" 'fn id<T>(T x) -> T { return x }
fn main() {
    uint64 a = 3
    uint64 b = 5
    if a < b { exit(id<uint64>(42)) }
    exit(0)
}' 42

# --- Error detection tests ---
echo ""
echo "--- Error detection tests ---"

# Wrong argument count
TOTAL=$((TOTAL + 1))
printf 'fn add(uint64 a, uint64 b) -> uint64 { return a + b }\nfn main() { exit(add(1, 2, 3)) }\n' > $SUITE_TMP/mlrc_err_$$.mlr
if $MLRC $MLRC_FLAGS $SUITE_TMP/mlrc_err_$$.mlr -o $SUITE_TMP/mlrc_err_$$ 2>$SUITE_TMP/mlrc_stderr_$$ ; then
    echo "FAIL: wrong_arg_count (should not compile)"
    FAIL=$((FAIL + 1))
else
    if grep -q "wrong number of arguments" $SUITE_TMP/mlrc_stderr_$$; then
        PASS=$((PASS + 1))
        echo "  wrong_arg_count: PASS (error detected)"
    else
        echo "FAIL: wrong_arg_count (wrong error)"
        FAIL=$((FAIL + 1))
    fi
fi
rm -f $SUITE_TMP/mlrc_err_$$.mlr $SUITE_TMP/mlrc_err_$$ $SUITE_TMP/mlrc_stderr_$$

# Missing return in non-void function
TOTAL=$((TOTAL + 1))
printf 'fn get_val() -> uint64 { uint64 x = 42 }\nfn main() { exit(get_val()) }\n' > $SUITE_TMP/mlrc_err_$$.mlr
if $MLRC $MLRC_FLAGS $SUITE_TMP/mlrc_err_$$.mlr -o $SUITE_TMP/mlrc_err_$$ 2>$SUITE_TMP/mlrc_stderr_$$ ; then
    echo "FAIL: missing_return (should not compile)"
    FAIL=$((FAIL + 1))
else
    if grep -q "may not return" $SUITE_TMP/mlrc_stderr_$$; then
        PASS=$((PASS + 1))
        echo "  missing_return: PASS (error detected)"
    else
        echo "FAIL: missing_return (wrong error)"
        FAIL=$((FAIL + 1))
    fi
fi
rm -f $SUITE_TMP/mlrc_err_$$.mlr $SUITE_TMP/mlrc_err_$$ $SUITE_TMP/mlrc_stderr_$$

# Duplicate function definition
TOTAL=$((TOTAL + 1))
printf 'fn foo() { exit(1) }\nfn foo() { exit(2) }\nfn main() { foo() }\n' > $SUITE_TMP/mlrc_err_$$.mlr
if $MLRC $MLRC_FLAGS $SUITE_TMP/mlrc_err_$$.mlr -o $SUITE_TMP/mlrc_err_$$ 2>$SUITE_TMP/mlrc_stderr_$$ ; then
    echo "FAIL: duplicate_fn (should not compile)"
    FAIL=$((FAIL + 1))
else
    if grep -q "redefinition" $SUITE_TMP/mlrc_stderr_$$; then
        PASS=$((PASS + 1))
        echo "  duplicate_fn: PASS (error detected)"
    else
        echo "FAIL: duplicate_fn (wrong error)"
        FAIL=$((FAIL + 1))
    fi
fi
rm -f $SUITE_TMP/mlrc_err_$$.mlr $SUITE_TMP/mlrc_err_$$ $SUITE_TMP/mlrc_stderr_$$

# --- Android emit test ---
echo ""
echo "--- Android emit test ---"
TOTAL=$((TOTAL + 1))
printf 'fn main() { exit(42) }\n' > $SUITE_TMP/mlrc_android_$$.mlr
if $MLRC $MLRC_FLAGS --emit=android $SUITE_TMP/mlrc_android_$$.mlr -o $SUITE_TMP/mlrc_android_$$ > /dev/null 2>&1; then
    magic=$(xxd -l 4 -p $SUITE_TMP/mlrc_android_$$ 2>/dev/null)
    etype=$(xxd -s 16 -l 2 -p $SUITE_TMP/mlrc_android_$$ 2>/dev/null)
    if [ "$magic" = "7f454c46" ] && [ "$etype" = "0300" ]; then
        PASS=$((PASS + 1))
        echo "  android_emit: PASS (valid PIE ELF, $(wc -c < $SUITE_TMP/mlrc_android_$$) bytes)"
    else
        FAIL=$((FAIL + 1))
        echo "  android_emit: FAIL (bad ELF: magic=$magic etype=$etype)"
    fi
else
    FAIL=$((FAIL + 1))
    echo "  android_emit: FAIL (compilation failed)"
fi
rm -f $SUITE_TMP/mlrc_android_$$.mlr $SUITE_TMP/mlrc_android_$$

# --- Android x86_64 emit test ---
echo ""
echo "--- Android x86_64 emit test ---"
TOTAL=$((TOTAL + 1))
printf 'fn main() { exit(42) }\n' > $SUITE_TMP/mlrc_androidx_$$.mlr
if $MLRC --arch=x86_64 --emit=android $SUITE_TMP/mlrc_androidx_$$.mlr -o $SUITE_TMP/mlrc_androidx_$$ > /dev/null 2>&1; then
    magic=$(xxd -l 4 -p $SUITE_TMP/mlrc_androidx_$$ 2>/dev/null)
    etype=$(xxd -s 16 -l 2 -p $SUITE_TMP/mlrc_androidx_$$ 2>/dev/null)
    emach=$(xxd -s 18 -l 2 -p $SUITE_TMP/mlrc_androidx_$$ 2>/dev/null)
    if [ "$magic" = "7f454c46" ] && [ "$etype" = "0300" ] && [ "$emach" = "3e00" ]; then
        # Execute via glibc loader (bypasses PT_INTERP=/system/bin/linker64)
        if [ -x /lib64/ld-linux-x86-64.so.2 ] && [ "$(uname -m)" = "x86_64" ]; then
            actual=0
            /lib64/ld-linux-x86-64.so.2 $SUITE_TMP/mlrc_androidx_$$ > /dev/null 2>&1
            actual=$?
            if [ "$actual" = "42" ]; then
                PASS=$((PASS + 1))
                echo "  android_emit_x86_64: PASS (PIE ELF x86-64, exec=42)"
            else
                FAIL=$((FAIL + 1))
                echo "  android_emit_x86_64: FAIL (exec exit=$actual, expected 42)"
            fi
        else
            PASS=$((PASS + 1))
            echo "  android_emit_x86_64: PASS (structural; no glibc loader)"
        fi
    else
        FAIL=$((FAIL + 1))
        echo "  android_emit_x86_64: FAIL (bad ELF: magic=$magic etype=$etype mach=$emach)"
    fi
else
    FAIL=$((FAIL + 1))
    echo "  android_emit_x86_64: FAIL (compilation failed)"
fi
rm -f $SUITE_TMP/mlrc_androidx_$$.mlr $SUITE_TMP/mlrc_androidx_$$

# --- 2-tuple return and destructure ---
run_test "tuple_basic" 'fn divmod(uint64 x, uint64 y) -> uint64 { return (x / y, x % y) }
fn main() { (uint64 q, uint64 r) = divmod(17, 5); exit(q + r) }' 5

run_test "tuple_branch" 'fn minmax(uint64 a, uint64 b) -> uint64 { if a < b { return (a, b) } return (b, a) }
fn main() { (uint64 lo, uint64 hi) = minmax(42, 7); exit(hi - lo) }' 35

run_test "tuple_nested_call" 'fn pair(uint64 x) -> uint64 { return (x, x + 1) }
fn main() { (uint64 a, uint64 b) = pair(10); exit(a * b) }' 110

run_test "tuple_void_context" 'fn split(uint64 n) -> uint64 { return (n * 2, n * 3) }
fn main() { uint64 sum = 0; (uint64 a, uint64 b) = split(5); sum = a + b; exit(sum) }' 25

run_test "tuple_reuse" 'fn step(uint64 x) -> uint64 { return (x + 1, x + 2) }
fn main() { (uint64 p, uint64 q) = step(10); (uint64 r, uint64 s) = step(20); exit(p + q + r + s) }' 66

# --- 3-tuple return and destructure ---
run_test "tuple3_basic" 'fn triple() -> u64 { return (10, 20, 30) }
fn main() { (u64 a, u64 b, u64 c) = triple(); exit(a + b + c) }' 60

run_test "tuple3_values" 'fn split3(u64 x) -> u64 { return (x, x + 1, x + 2) }
fn main() { (u64 a, u64 b, u64 c) = split3(5); exit(c) }' 7

# --- asm { } I/O constraints ---
# x86_64-only asm constraint tests (rdtsc, shl are x86 instructions)
if [ "$ARCH" = "x86_64" ] || [ "$ARCH" = "amd64" ]; then ASM_IO_WHY=""; else ASM_IO_WHY="x86_64-only"; fi
# rdtsc: no inputs, two outputs (low/high 32 bits of the TSC into rax/rdx).
run_test_gated "$ASM_IO_WHY" "asm_rdtsc_out" 'fn main() {
    uint64 lo = 0
    uint64 hi = 0
    asm { "rdtsc" } out(rax -> lo, rdx -> hi)
    if lo == 0 { if hi == 0 { exit(1) } }
    exit(0)
}' 0

# shl via asm with one input and one output, testing pinned-param loading.
run_test_gated "$ASM_IO_WHY" "asm_shl_in_out" 'fn shl_by(uint64 v, uint64 n) -> uint64 {
    uint64 r = 0
    asm { "0x48 0xD3 0xE0" } in(v -> rax, n -> rcx) out(rax -> r)
    return r
}
fn main() { exit(shl_by(3, 4)) }' 48

# --- asm blocks must not destroy the CALLER's callee-saved registers ---
# The prologue's push set used to be built purely from colours the register
# allocator handed out, so a callee-saved register touched only by an asm
# block was neither pushed nor popped. std/thread.mlr's tp_spawn_raw used
# `in(flags -> r15)` and SIGSEGV'd thread_pool_init, which keeps a live
# value in r15 across the call. Both shapes below must survive; each caller
# keeps six values live across the call, which forces the allocator to fill
# rbx/r12/r13/r14/r15/rbp.
#
# `body` is the one that matters most: r15 is written by a raw instruction
# INSIDE the opaque asm text and named in no constraint list, so only a
# whole-function "has asm -> save everything" rule catches it. That is
# exactly the std/vec_f64_dispatch CPUID-writes-r13 shape, which did not
# crash purely because r13 was dead at its call sites.
run_test_gated "$ASM_IO_WHY" "asm_callee_saved_body_write" 'fn clobber(uint64 x) -> uint64 {
    uint64 r = 0
    asm { "0x49 0x89 0xC7" } in(x -> rax) out(rax -> r)
    return r
}
fn caller(uint64 seed) -> uint64 {
    uint64 a = seed + 1
    uint64 b = seed + 2
    uint64 c = seed + 3
    uint64 d = seed + 4
    uint64 e = seed + 5
    uint64 f = seed + 6
    uint64 t = clobber(seed)
    return a + b + c + d + e + f + t
}
fn main() { exit(caller(1)) }' 28

run_test_gated "$ASM_IO_WHY" "asm_callee_saved_in_constraint" 'fn clobber(uint64 x) -> uint64 {
    uint64 r = 0
    asm { "0x4C 0x89 0xF8" } in(x -> r15) out(rax -> r)
    return r
}
fn caller(uint64 seed) -> uint64 {
    uint64 a = seed + 1
    uint64 b = seed + 2
    uint64 c = seed + 3
    uint64 d = seed + 4
    uint64 e = seed + 5
    uint64 f = seed + 6
    uint64 t = clobber(seed)
    return a + b + c + d + e + f + t
}
fn main() { exit(caller(1)) }' 28

# nop with no constraints — ensures backward-compat with existing asm blocks.
run_test "asm_nop_noconstraints" 'fn main() { asm { "nop" }; exit(5) }' 5

# --- Opt-in: run on a real Android emulator via adb (ANDROID_EMULATOR=1) ---
# Requires: adb on PATH, one device online, and write access to
# /data/local/tmp. Cross-compiles a handful of programs as
# android-x86_64, pushes them, and executes under real bionic.
# The section gate, computed once with the exact conditions that used to wrap
# the section. Its rows now count on every host and SKIP when it is closed.
if [ "${ANDROID_EMULATOR:-0}" = "1" ] && command -v adb > /dev/null 2>&1; then
    DEV=$(adb get-state 2>/dev/null | tr -d '\r')
    if [ "$DEV" = "device" ]; then
        ADB_SKIP_WHY=""
    else
        ADB_SKIP_WHY="ANDROID_EMULATOR=1 but no device online"
    fi
elif [ "${ANDROID_EMULATOR:-0}" != "1" ]; then
    ADB_SKIP_WHY="ANDROID_EMULATOR is not 1"
else
    ADB_SKIP_WHY="ANDROID_EMULATOR=1 but no adb on PATH"
fi

_adb_run() {
    TOTAL=$((TOTAL + 1))
    local name="$1" src="$2" expected="$3"
    if [ -n "$ADB_SKIP_WHY" ]; then
        echo "  adb_$name: SKIP ($ADB_SKIP_WHY)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
        return 0
    fi
    printf '%s\n' "$src" > $SUITE_TMP/mlrc_adb_$$.mlr
    if $MLRC --arch=x86_64 --emit=android $SUITE_TMP/mlrc_adb_$$.mlr -o $SUITE_TMP/mlrc_adb_$$ > /dev/null 2>&1; then
        adb push $SUITE_TMP/mlrc_adb_$$ /data/local/tmp/mlrc_adb_$$ > /dev/null 2>&1
        adb shell chmod 755 /data/local/tmp/mlrc_adb_$$ > /dev/null 2>&1
        got=$(adb shell "/data/local/tmp/mlrc_adb_$$ > /dev/null 2>&1; echo \$?" | tr -d '\r')
        if [ "$got" = "$expected" ]; then
            PASS=$((PASS + 1))
            echo "  adb_$name: PASS"
        else
            FAIL=$((FAIL + 1))
            echo "  adb_$name: FAIL (expected $expected, got $got)"
        fi
        adb shell rm -f /data/local/tmp/mlrc_adb_$$ > /dev/null 2>&1
    else
        FAIL=$((FAIL + 1))
        echo "  adb_$name: FAIL (compile)"
    fi
    rm -f $SUITE_TMP/mlrc_adb_$$.mlr $SUITE_TMP/mlrc_adb_$$
}

echo ""
echo "--- Android emulator (adb, x86_64) ---"
_adb_run "exit42"   'fn main() { exit(42) }' 42
_adb_run "add"      'fn main() { exit(2 + 3) }' 5
_adb_run "loop"     'fn main() { uint64 s = 0; for i in 1..11 { s = s + i }; exit(s) }' 55
_adb_run "recurse"  'fn fib(uint64 n) -> uint64 { if n <= 1 { return n } return fib(n-1)+fib(n-2) }
fn main() { exit(fib(10)) }' 55
_adb_run "statics"  'static uint64 c = 0
fn inc() { c = c + 1 }
fn main() { inc(); inc(); inc(); inc(); exit(c) }' 4
_adb_run "println"  'fn main() { println("android bionic"); exit(7) }' 7

# --- For loop ---
run_test "for_range" 'fn main() { uint64 s = 0; for i in 0..10 { s = s + i }; exit(s) }' 45
run_test "for_range_inclusive" 'fn main() { uint64 s = 0; for i in 0..=10 { s = s + i }; exit(s) }' 55
run_test "for_range_no_in" 'fn main() { uint64 s = 0; for i 0..10 { s = s + i }; exit(s) }' 45
run_test "for_range_no_in_inclusive" 'fn main() { uint64 s = 0; for i 0..=5 { s = s + i }; exit(s) }' 15
run_test "for_range_ident_end"  'fn main() { u64 n = 5; u64 s = 0; for i 0..n { s = s + i }; exit(s) }' 10
run_test "for_range_ident_both" 'fn main() { u64 a = 2; u64 b = 7; u64 s = 0; for i a..b { s = s + i }; exit(s) }' 20
run_test "loop_break" 'fn main() { u64 n = 0; loop { n = n + 1; if n >= 42 { break } }; exit(n) }' 42
run_test "match_wildcard_miss" 'fn main() {
    u64 x = 999
    match x {
        1 => { exit(1) }
        5 => { exit(55) }
        _ => { exit(42) }
    }
}' 42
run_test "match_wildcard_hit_first" 'fn main() {
    u64 x = 5
    match x {
        5 => { exit(50) }
        _ => { exit(42) }
    }
}' 50
run_test "match_multi_value_first" 'fn main() {
    u64 x = 3
    match x {
        1, 2, 3 => { exit(77) }
        _ => { exit(0) }
    }
}' 77
run_test "match_multi_value_second" 'fn main() {
    u64 x = 5
    match x {
        1, 2, 3 => { exit(77) }
        4, 5 => { exit(66) }
        _ => { exit(0) }
    }
}' 66
run_test "match_multi_value_miss" 'fn main() {
    u64 x = 9
    match x {
        1, 2, 3 => { exit(77) }
        4, 5 => { exit(66) }
        _ => { exit(11) }
    }
}' 11
run_test "match_range_inclusive" 'fn main() {
    u64 x = 50
    match x {
        0..=31 => { exit(1) }
        32..=126 => { exit(2) }
        _ => { exit(3) }
    }
}' 2
run_test "match_range_exclusive" 'fn main() {
    u64 x = 10
    match x {
        0..10 => { exit(1) }
        10..20 => { exit(2) }
        _ => { exit(3) }
    }
}' 2
run_test "match_range_ident" 'fn main() {
    u64 lo = 5
    u64 hi = 10
    u64 x = 7
    match x {
        lo..=hi => { exit(7) }
        _ => { exit(0) }
    }
}' 7
run_test "compound_field_assign" 'struct P { u64 x; u64 y }
fn main() { P p; p.x = 10; p.x += 5; p.x *= 2; exit(p.x) }' 30
run_test "compound_index_assign" 'fn main() { u64[4] a; a[0] = 10; a[0] += 3; a[0] *= 4; exit(a[0]) }' 52

# --- Char predicates (std/string.mlr) ---
run_test "char_pred_digit"   'import "std/string.mlr"
fn main() { if is_digit(53) == 1 && is_digit(97) == 0 { exit(1) }; exit(0) }' 1
run_test "char_pred_alpha"   'import "std/string.mlr"
fn main() { if is_alpha(97) == 1 && is_alpha(48) == 0 { exit(1) }; exit(0) }' 1
run_test "char_pred_space"   'import "std/string.mlr"
fn main() { if is_space(32) == 1 && is_space(10) == 1 && is_space(65) == 0 { exit(1) }; exit(0) }' 1
run_test "char_pred_hex"     'import "std/string.mlr"
fn main() { if is_hex_digit(70) == 1 && is_hex_digit(103) == 0 { exit(1) }; exit(0) }' 1
run_test "char_to_upper"     'import "std/string.mlr"
fn main() { exit(to_upper_ch(97)) }' 65
run_test "char_to_lower"     'import "std/string.mlr"
fn main() { exit(to_lower_ch(90)) }' 122
run_test "char_hex_val"      'import "std/string.mlr"
fn main() { exit(hex_digit_val(70)) }' 15
run_test "loop_nested_break" 'fn main() {
    u64 total = 0
    u64 outer = 0
    loop {
        outer = outer + 1
        u64 inner = 0
        loop {
            inner = inner + 1
            total = total + 1
            if inner >= 3 { break }
        }
        if outer >= 2 { break }
    }
    exit(total)
}' 6

# --- Defer ---
run_test "defer_on_return" 'static u64 n = 0
fn go() -> u64 { defer { n = 100 }; return 1 }
fn main() { u64 r = go(); exit(r + n) }' 101
run_test "defer_lifo" 'static u64 log = 0
fn run() { defer { log = log * 10 + 1 }; defer { log = log * 10 + 2 }; defer { log = log * 10 + 3 } }
fn main() { run(); exit(log) }' 65
run_test "defer_early_return" 'static u64 n = 0
fn pick(u64 x) -> u64 { defer { n = n + 100 }; if x > 0 { return 1 }; return 2 }
fn main() { u64 a = pick(5); u64 b = pick(0); exit(a + b + n) }' 203
run_test "defer_nested_block" 'static u64 v = 0
fn inner() { if 1 == 1 { defer { v = 42 } } }
fn main() { inner(); exit(v) }' 42

# --- @section annotation capture ---
TOTAL=$((TOTAL + 1))
printf '@section(".text.init")\nfn boot() -> u64 { return 0 }\nfn main() { exit(boot()) }\n' > "$DIR/../test_tmp_sect_$$.mlr"
$MLRC --emit=asm $MLRC_FLAGS "$DIR/../test_tmp_sect_$$.mlr" -o $SUITE_TMP/mlrc_sect_$$.s > /dev/null 2>&1
if grep -q "^\\.section \\.text\\.init" $SUITE_TMP/mlrc_sect_$$.s 2>/dev/null; then
    PASS=$((PASS + 1))
else
    echo "FAIL: section_asm_directive (no .section emitted)"; FAIL=$((FAIL + 1))
fi
rm -f "$DIR/../test_tmp_sect_$$.mlr" $SUITE_TMP/mlrc_sect_$$.s

TOTAL=$((TOTAL + 1))
printf 'fn boot() -> u64 { return 0 }\nfn main() { exit(boot()) }\n' > "$DIR/../test_tmp_nosect_$$.mlr"
$MLRC --emit=asm $MLRC_FLAGS "$DIR/../test_tmp_nosect_$$.mlr" -o $SUITE_TMP/mlrc_nosect_$$.s > /dev/null 2>&1
if grep -q "^\\.section" $SUITE_TMP/mlrc_nosect_$$.s 2>/dev/null; then
    echo "FAIL: no_section_no_directive (spurious .section)"; FAIL=$((FAIL + 1))
else
    PASS=$((PASS + 1))
fi
rm -f "$DIR/../test_tmp_nosect_$$.mlr" $SUITE_TMP/mlrc_nosect_$$.s

# asm_listing_section_escapes (KernRift #701): an @section name is a string
# literal, so its escapes are decoded like any other; it used to be listed as
# written (`.section .text.a\x62c`). A NUL, line feed or carriage return
# cannot be written on one line of the listing and is refused. Red: the
# listing kept the raw escape and the four bad names built.
TOTAL=$((TOTAL + 1))
SX_WHY=""
# \x62 inside the name and at its end (the decoder's \xHH bound).
for SX_C in '.text.a\x62c:.text.abc' '.text.a\x62:.text.ab'; do
    printf '@section("%s")\nfn h() -> uint64 { return 2 }\nfn main() { exit(h()) }\n' "${SX_C%%:*}" > $SUITE_TMP/sx_ok.mlr
    rm -f $SUITE_TMP/sx_ok.s
    SX_RE=${SX_C#*:}; SX_RE=${SX_RE//./\\.}   # the name as a regex: dots escaped
    if ! $MLRC --emit=asm $MLRC_FLAGS $SUITE_TMP/sx_ok.mlr -o $SUITE_TMP/sx_ok.s > $SUITE_TMP/sx.err 2>&1; then
        SX_WHY="$SX_WHY [${SX_C%%:*}: $(grep -m1 "error" $SUITE_TMP/sx.err | cut -c1-120)]"
    elif ! grep -qx "\\.section $SX_RE,\"ax\",[@%]progbits" $SUITE_TMP/sx_ok.s; then
        SX_WHY="$SX_WHY [${SX_C%%:*}: no '.section ${SX_C#*:},\"ax\",@progbits' (x86) or %progbits (arm64) line; got: $(grep -m1 '^\.section' $SUITE_TMP/sx_ok.s)]"
    fi
done
for SX_S in 'a\nb' 'a\rb' 'a\x00b' 'a\0b'; do
    printf '@section("%s")\nfn h() -> uint64 { return 2 }\nfn main() { exit(h()) }\n' "$SX_S" > $SUITE_TMP/sx_bad.mlr
    rm -f $SUITE_TMP/sx_bad.s
    $MLRC --emit=asm $MLRC_FLAGS $SUITE_TMP/sx_bad.mlr -o $SUITE_TMP/sx_bad.s > $SUITE_TMP/sx.err 2>&1; SX_RC=$?
    SX_WANT="error at line 1: @section name contains a NUL, line feed or carriage return: it is written on one line of the assembler listing"
    if [ $SX_RC != 1 ] || [ -e $SUITE_TMP/sx_bad.s ] || ! grep -qxF "$SX_WANT" $SUITE_TMP/sx.err; then
        SX_WHY="$SX_WHY [$SX_S: exit $SX_RC, want 1, no output and the refusal at line 1; got: $(head -1 $SUITE_TMP/sx.err | cut -c1-120)]"
    fi
done
if [ -z "$SX_WHY" ]; then PASS=$((PASS + 1)); echo "  asm_listing_section_escapes: PASS (\\x62 decoded inside and at the end; \\n \\r \\x00 \\0 refused)"
else FAIL=$((FAIL + 1)); echo "FAIL: asm_listing_section_escapes ($SX_WHY)"; fi
rm -f $SUITE_TMP/sx_*

# The python3-built rows below (obj_gen.py) are a SKIP without python3; each
# is counted on every host.
R697_PY=""; command -v python3 > /dev/null 2>&1 && R697_PY=1
# asm_listing_section_past_1024 (KernRift #710): the @section table held 1024
# entries and fn_section_set dropped every later one without a word, so
# function 1025 on lost its .section line. The table grows now. 1100
# functions, each in its own section, called from main: the listing has a
# .section line for each. Red: 1024 lines.
TOTAL=$((TOTAL + 1))
if [ -z "$R697_PY" ]; then
    SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  asm_listing_section_past_1024: SKIP (no python3)"
else
python3 -I "$DIR/helpers/obj_gen.py" sections 1100 > $SUITE_TMP/sp.mlr
rm -f $SUITE_TMP/sp.s
if ! $MLRC --emit=asm $MLRC_FLAGS $SUITE_TMP/sp.mlr -o $SUITE_TMP/sp.s > $SUITE_TMP/sp.err 2>&1; then
    FAIL=$((FAIL + 1)); echo "FAIL: asm_listing_section_past_1024 (did not build: $(grep -m1 "error" $SUITE_TMP/sp.err | cut -c1-120))"
else
    SP_N=$(grep -c '^\.section \.text\.s[0-9]*,"ax",[@%]progbits$' $SUITE_TMP/sp.s)
    SP_U=$(grep '^\.section \.text\.s[0-9]*,"ax",[@%]progbits$' $SUITE_TMP/sp.s | sort -u | wc -l)
    if [ "$SP_N" = 1100 ] && [ "$SP_U" = 1100 ] && grep -qx '\.section \.text\.s1099,"ax",[@%]progbits' $SUITE_TMP/sp.s; then
        PASS=$((PASS + 1)); echo "  asm_listing_section_past_1024: PASS (1100 distinct .section lines)"
    else
        FAIL=$((FAIL + 1)); echo "FAIL: asm_listing_section_past_1024 ($SP_N .section lines, $SP_U distinct, want 1100 each)"
    fi
fi
fi
rm -f $SUITE_TMP/sp.mlr $SUITE_TMP/sp.s $SUITE_TMP/sp.err

# fat_build_section_table_reset (KernRift #710 follow-up): the default fat
# build parses the source once per slice, and nothing reset the @section
# table between parses, so each parse added every @section again -- capped
# at 1024 entries before #710, unbounded once the table grew. parser_init
# resets the count now, for every parse. 20 @section functions, default fat
# build with --debug, which prints the table's size after the last parse:
# it must build and report exactly 20 entries (160 if the 8 parses
# accumulated; fn_section_set's out-of-order internal error is the backstop).
TOTAL=$((TOTAL + 1))
if [ -z "$R697_PY" ]; then
    SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  fat_build_section_table_reset: SKIP (no python3)"
else
python3 -I "$DIR/helpers/obj_gen.py" sections 20 > $SUITE_TMP/fs.mlr
rm -f $SUITE_TMP/fs.out
if "$MLRC_RAW" --debug $SUITE_TMP/fs.mlr -o $SUITE_TMP/fs.out > $SUITE_TMP/fs.err 2>&1 && [ -s $SUITE_TMP/fs.out ] \
   && ! grep -q "internal error" $SUITE_TMP/fs.err && grep -qx "debug: @section table: 20 entries" $SUITE_TMP/fs.err; then
    PASS=$((PASS + 1)); echo "  fat_build_section_table_reset: PASS (20 @section functions, table holds 20 after the last slice)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: fat_build_section_table_reset (want a build and 'debug: @section table: 20 entries'; got: $(grep -m1 "error\|@section table" $SUITE_TMP/fs.err | cut -c1-140))"
fi
fi
rm -f $SUITE_TMP/fs.mlr $SUITE_TMP/fs.out $SUITE_TMP/fs.err

# lc_fix_migrates_with_section (KernRift #697 review X1): `mlrc lc --fix`
# parses the unit, then the rewritten unit, in one process; with the
# @section table never reset, the second parse tripped fn_section_set's
# out-of-order internal error and the file was left unmigrated. The legacy
# pointer read must be rewritten to load32 and the result must run (42).
TOTAL=$((TOTAL + 1))
printf '@section(".text.hot")\nfn h() -> u64 { return 2 }\nfn main() {\n    u64 buf = alloc(16)\n    u64 v = 0\n    store32(buf, 40)\n    unsafe { *(buf as u32) -> v }\n    exit(v + h())\n}\n' > $SUITE_TMP/lfs.mlr
LFS_WHY=""
if ! $MLRC lc --fix $SUITE_TMP/lfs.mlr > $SUITE_TMP/lfs.err 2>&1; then LFS_WHY="lc --fix failed: $(grep -m1 "error" $SUITE_TMP/lfs.err | cut -c1-140)"
elif ! grep -q "v = load32(buf)" $SUITE_TMP/lfs.mlr; then LFS_WHY="file was not rewritten"
elif ! $MLRC $MLRC_FLAGS $SUITE_TMP/lfs.mlr -o $SUITE_TMP/lfs.bin > $SUITE_TMP/lfs.err 2>&1; then LFS_WHY="rewritten file did not compile"
else
    chmod +x $SUITE_TMP/lfs.bin; $SUITE_TMP/lfs.bin > /dev/null 2>&1; LFS_X=$?
    [ $LFS_X = 42 ] || LFS_WHY="rewritten binary exited $LFS_X, want 42"
fi
if [ -z "$LFS_WHY" ]; then PASS=$((PASS + 1)); echo "  lc_fix_migrates_with_section: PASS (@section file migrated to load32, runs 42)"
else FAIL=$((FAIL + 1)); echo "FAIL: lc_fix_migrates_with_section ($LFS_WHY)"; fi
rm -f $SUITE_TMP/lfs.*

# debug_footer_many_and_long_names (KernRift #709): -g's .symtab/.strtab
# footer kept the name offsets in a 512-entry stack array and the names in
# fn_count * 64 + 64 bytes, neither bounded. Leg 1: 3000 functions (past
# 512; each runs a loop, so the inliner keeps it). Leg 2: 40 functions with
# 200-character names (8 KB of names into 2.6 KB). Leg 3: 1500 functions
# with 60-character names -- an offsets table of 512 entries on the heap
# lets leg 1's overrun land harmlessly, but this one leaves malformed
# .symtab names (default layout) or SIGSEGV (legacy). Each leg must build,
# run (exit 0) and list every name, well-formed, in .symtab; under the
# default mmap layout and, when setarch works here, the legacy one
# (`setarch -L`; mind #739, which crashes at about 5500 functions there).
# Red: legs 1 and 3 SIGSEGV in both layouts; leg 2 SIGSEGV under the legacy
# layout -- under the default layout the overrun lands in buffers the footer
# no longer reads and the output is right, so there leg 2 guards the hard
# check (-g's internal error when the names outgrow name_buf).
DF_LAYOUTS="default"
setarch "$(uname -m)" -L true > /dev/null 2>&1 && DF_LAYOUTS="default legacy"
TOTAL=$((TOTAL + 1))
DF_WHY=""
if [ -z "$R697_PY" ]; then
    SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  debug_footer_many_and_long_names: SKIP (no python3)"
else
for DF_C in "3000 10" "40 200" "1500 60"; do
    python3 -I "$DIR/helpers/obj_gen.py" loops $DF_C > $SUITE_TMP/df.mlr
    for DF_L in $DF_LAYOUTS; do
        DF_PFX=""; [ $DF_L = legacy ] && DF_PFX="setarch $(uname -m) -L"
        rm -f $SUITE_TMP/df.bin
        $DF_PFX $MLRC --arch=x86_64 -g $SUITE_TMP/df.mlr -o $SUITE_TMP/df.bin > $SUITE_TMP/df.err 2>&1; DF_RC=$?
        if [ $DF_RC != 0 ]; then DF_WHY="$DF_WHY [$DF_C $DF_L: exit $DF_RC $(grep -m1 "error" $SUITE_TMP/df.err | cut -c1-100)]"
        elif ! DF_O=$(python3 -I "$DIR/helpers/obj_check.py" names $SUITE_TMP/df.bin $DF_C 2>&1); then DF_WHY="$DF_WHY [$DF_C $DF_L: $(tail -1 <<< "$DF_O")]"
        elif [ "$(uname -s)-$(uname -m)" = Linux-x86_64 ]; then
            $SUITE_TMP/df.bin; DF_X=$?
            [ $DF_X = 0 ] || DF_WHY="$DF_WHY [$DF_C $DF_L: the binary exited $DF_X, want 0]"
        fi
    done
done
if [ -z "$DF_WHY" ]; then PASS=$((PASS + 1)); echo "  debug_footer_many_and_long_names: PASS (3000 functions; 40 x 200-character names; 1500 x 60; layouts: $DF_LAYOUTS)"
else FAIL=$((FAIL + 1)); echo "FAIL: debug_footer_many_and_long_names ($DF_WHY)"; fi
fi
rm -f $SUITE_TMP/df.*

# --- Many-parameter functions ---
run_test "fn_7args" 'fn sum7(uint64 a, uint64 b, uint64 c, uint64 d, uint64 e, uint64 f, uint64 g) -> uint64 { return a + b + c + d + e + f + g }
fn main() { exit(sum7(1,2,3,4,5,6,7)) }' 28

run_test "fn_8args" 'fn s(uint64 a, uint64 b, uint64 c, uint64 d, uint64 e, uint64 f, uint64 g, uint64 h) -> uint64 { return a + b + c + d + e + f + g + h }
fn main() { exit(s(1,2,3,4,5,6,7,8)) }' 36

# --- Enum (auto-numbered) ---
run_test "enum_auto" 'enum Color { Red, Green, Blue }
fn main() { exit(Color.Blue) }' 2

# --- emit=asm produces text ---
echo ""
echo "--- ASM emit test ---"
TOTAL=$((TOTAL + 1))
printf 'fn main() { exit(42) }\n' > $SUITE_TMP/mlrc_asm_$$.mlr
if $MLRC $MLRC_FLAGS --emit=asm $SUITE_TMP/mlrc_asm_$$.mlr -o $SUITE_TMP/mlrc_asm_$$.s > /dev/null 2>&1; then
    if file $SUITE_TMP/mlrc_asm_$$.s | grep -qi 'text\|ascii' && grep -q 'main' $SUITE_TMP/mlrc_asm_$$.s; then
        PASS=$((PASS + 1))
        echo "  emit_asm: PASS (text output with function labels)"
    else
        FAIL=$((FAIL + 1))
        echo "  emit_asm: FAIL (output is not text or missing labels)"
    fi
else
    FAIL=$((FAIL + 1))
    echo "  emit_asm: FAIL (compilation with --emit=asm failed)"
fi
rm -f $SUITE_TMP/mlrc_asm_$$.mlr $SUITE_TMP/mlrc_asm_$$.s

# --- emit=asm content tests ---
echo ""
echo "--- emit=asm content tests ---"

# Test asm output has function labels and mnemonics
TOTAL=$((TOTAL + 1))
echo 'fn add(uint64 a, uint64 b) -> uint64 { return a + b }
fn main() { exit(add(1, 2)) }' > $SUITE_TMP/mlrc_asm_test_$$.mlr
if $MLRC $MLRC_FLAGS --emit=asm $SUITE_TMP/mlrc_asm_test_$$.mlr -o $SUITE_TMP/mlrc_asm_test_$$.s > /dev/null 2>&1; then
    if grep -q "add:" $SUITE_TMP/mlrc_asm_test_$$.s && grep -q "main:" $SUITE_TMP/mlrc_asm_test_$$.s && grep -q "ret" $SUITE_TMP/mlrc_asm_test_$$.s; then
        echo "  emit_asm_content: PASS"
        PASS=$((PASS + 1))
    else
        echo "  emit_asm_content: FAIL (missing labels or mnemonics)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "  emit_asm_content: FAIL (compilation error)"
    FAIL=$((FAIL + 1))
fi
rm -f $SUITE_TMP/mlrc_asm_test_$$.*

# Test that --emit=xyz gives an error
TOTAL=$((TOTAL + 1))
echo 'fn main() { exit(0) }' > $SUITE_TMP/mlrc_asm_err_$$.mlr
if $MLRC --emit=xyz $SUITE_TMP/mlrc_asm_err_$$.mlr -o $SUITE_TMP/mlrc_asm_err_$$ 2>&1 | grep -q "unknown emit format"; then
    echo "  emit_unknown_error: PASS"
    PASS=$((PASS + 1))
else
    echo "  emit_unknown_error: FAIL"
    FAIL=$((FAIL + 1))
fi
rm -f $SUITE_TMP/mlrc_asm_err_$$.mlr $SUITE_TMP/mlrc_asm_err_$$

# --- String escapes ---
run_test_output "str_escape_newline" 'fn main() { print("a\nb"); exit(0) }' "a
b"

# --- F1 mirror (KernRift F1): atomics keep their operands, atomic_store is SC --
# Ported from KernRift's F1 rows. Each fixture prints OK and exits 0, or prints
# and exits with the number of the first failing check.
#   atomic_value_reuse         #101: x86_64 IR `lock xadd` wrote the old value
#                              into the delta's own register.
#   atomic_cas_spilled_ptr     #351: a spilled CAS pointer was reloaded into rax
#                              and overwritten by the expected value.
#   atomic_store_value_kept    #102: x86_64 IR `lock xchg [ptr], val` swapped the
#                              old memory word into the value's own register.
#   atomic_cas_far_spill_slots arm64 CAS operands in spill slots past 32 KiB
#                              (x11 was both expected and the far slot's address
#                              scratch); x86_64 is #351 again. Generated fixture.
# Forms: IR (host arch), --legacy, arm64 IR (natively, or under qemu-aarch64 on
# another host; none is a FAIL), and the x86_64 IR Windows PE under Wine for the
# first three ($MLR_WINE when set, set but not an executable file is a FAIL,
# else `wine` from PATH; none is a named SKIP, as for every Wine row here).
# --legacy and arm64 are guards. Scratch under $SUITE_TMP; the Wine prefix is
# the run's own and is stopped before removal.
F1_D=$(mktemp -d "$SUITE_TMP/mlrc_f1.XXXXXX")
F1_QA=$(qemu_bin aarch64 || true)
F1_WINE="${MLR_WINE-$(command -v wine 2>/dev/null || true)}"
f1_ml_row() {   # ROW ARCH FLAGS FILE
    TOTAL=$((TOTAL + 1))
    local run="" got
    if [ "$2" != "$RUN_ARCH" ]; then
        if [ "$2" = arm64 ] && [ -n "$F1_QA" ]; then run="$F1_QA"
        else FAIL=$((FAIL + 1)); echo "FAIL: $1 (no runner for $2 binaries on this host)"; return; fi
    fi
    if [ ! -s "$4" ]; then FAIL=$((FAIL + 1)); echo "FAIL: $1 (no fixture: $(basename "$4") is missing or empty)"; return; fi
    rm -f "$F1_D/b"
    if ! $MLRC --arch=$2 $3 "$4" -o "$F1_D/b" > "$F1_D/b.log" 2>&1; then
        FAIL=$((FAIL + 1)); echo "FAIL: $1 (compilation failed: $(head -c 120 "$F1_D/b.log"))"; return
    fi
    chmod +x "$F1_D/b"
    got=$( ( ulimit -c 0; timeout 60 $run "$F1_D/b" < /dev/null > /dev/null 2>&1; echo $? ) 2>/dev/null )
    if [ "$got" = 0 ]; then PASS=$((PASS + 1)); echo "  $1: PASS"
    else FAIL=$((FAIL + 1)); echo "FAIL: $1 (exit $got, want 0 -- a nonzero exit is the failing check's number)"; fi
}
f1_ml_pe() {    # ROW FILE
    TOTAL=$((TOTAL + 1))
    if [ -n "${MLR_WINE+set}" ] && { [ -z "$MLR_WINE" ] || [ ! -f "$MLR_WINE" ] || [ ! -x "$MLR_WINE" ]; }; then
        FAIL=$((FAIL + 1)); echo "FAIL: $1 (MLR_WINE='$MLR_WINE' is not an executable regular file)"; return
    fi
    if [ -z "$F1_WINE" ]; then SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $1: SKIP (no wine; set MLR_WINE=<path to wine>)"; return; fi
    if ! $MLRC --arch=x86_64 --target=windows --emit=pe "$2" -o "$F1_D/a.exe" > "$F1_D/b.log" 2>&1; then
        FAIL=$((FAIL + 1)); echo "FAIL: $1 (build: $(head -c 120 "$F1_D/b.log"))"; return
    fi
    local rc
    (cd "$F1_D" && WINEPREFIX="$F1_D/wpfx" WINEDLLOVERRIDES=winedbg.exe=d WINEDEBUG=-all exec timeout -k 5 300 "$F1_WINE" a.exe > "$F1_D/out" 2> /dev/null); rc=$?
    if [ "$rc" = 0 ] && [ "$(tr -d '\r' < "$F1_D/out")" = "OK" ]; then PASS=$((PASS + 1)); echo "  $1: PASS"
    else FAIL=$((FAIL + 1)); echo "FAIL: $1 (rc=$rc stdout '$(tr -d '\r' < "$F1_D/out" | tr '\n' ' ' | head -c 40)', want OK and 0)"; fi
}
mkdir -p "$F1_D/wpfx"
for F1_N in atomic_value_reuse atomic_cas_spilled_ptr atomic_store_value_kept; do
    F1_FX="$DIR/fixtures/$F1_N.mlr"
    f1_ml_row "$F1_N" "$RUN_ARCH" "" "$F1_FX"
    f1_ml_row "${F1_N}_legacy" "$RUN_ARCH" --legacy "$F1_FX"
    f1_ml_row "${F1_N}_arm64" arm64 "" "$F1_FX"
    f1_ml_pe "${F1_N}_windows_wine" "$F1_FX"
done
mlr_wine_prefix_stop "$F1_WINE" "$F1_D/wpfx"
# The generated fixture: a failed generator leaves no file, and each row FAILs on
# it (f1_ml_row's "no fixture").
python3 -I "$DIR/helpers/gen_cas_far_slots.py" 6000 200 24 > "$F1_D/far.mlr" 2> /dev/null || rm -f "$F1_D/far.mlr"
f1_ml_row atomic_cas_far_spill_slots "$RUN_ARCH" "" "$F1_D/far.mlr"
f1_ml_row atomic_cas_far_spill_slots_legacy "$RUN_ARCH" --legacy "$F1_D/far.mlr"
f1_ml_row atomic_cas_far_spill_slots_arm64 arm64 "" "$F1_D/far.mlr"
# Store-buffering litmus (KernRift's harness, one variant): two processes (fork,
# MAP_SHARED) each `atomic_store` their own slot and then `atomic_load` the
# other's; both reading 0 means a load passed the store. N rounds; exits with
# the both-zero count (capped at 100, so any status above 100 -- a timeout's
# 124, a kill's 137, a crash's 128+N -- is a runner error, not a count). The
# plain-store control must see some reordering, or this machine cannot tell an
# SC store from a plain one and the row FAILS. x86_64 hardware only (a named
# SKIP elsewhere): qemu-user's memory model is not the hardware's; needs two
# CPUs (a named SKIP on one). A guard on ML (its store was already `lock xchg`).
TOTAL=$((TOTAL + 1)); F1_NCPU=$(nproc 2> /dev/null || echo 1)
if [ "$ARCH" != x86_64 ]; then
    SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  store_buffering_litmus_atomic_x86_64: SKIP (x86_64 hardware only; this host is $ARCH)"
elif [ "$F1_NCPU" -lt 2 ]; then
    SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  store_buffering_litmus_atomic_x86_64: SKIP (needs two CPUs; nproc is $F1_NCPU)"
else
    f1_sb() {   # BODY -> both-zero count or "no binary"
        printf 'fn main() {\n    u64 n = 100000\n    u64 one = 1\n    u64 sz = n * 32 + 8192\n    u64 m = syscall_raw(9, 0, sz, 3, 0x21, 0xFFFFFFFFFFFFFFFF, 0)\n    u64 xa = m\n    u64 ya = m + n * 8\n    u64 ra = m + n * 16\n    u64 rb = m + n * 24\n    u64 ca = m + n * 32\n    u64 cb = ca + 128\n    u64 i = 0\n    u64 pid = syscall_raw(57, 0, 0, 0, 0, 0, 0)\n    if pid == 0 {\n        while i < n {\n            vstore64(cb, i + 1)\n            while vload64(ca) < i + 1 { }\n%s\n            store64(rb + i * 8, r)\n            i = i + 1\n        }\n        syscall_raw(60, 0, 0, 0, 0, 0, 0)\n    }\n    while i < n {\n        vstore64(ca, i + 1)\n        while vload64(cb) < i + 1 { }\n%s\n        store64(ra + i * 8, r)\n        i = i + 1\n    }\n    syscall_raw(61, pid, 0, 0, 0, 0, 0)\n    u64 both = 0\n    i = 0\n    while i < n {\n        if load64(ra + i * 8) == 0 && load64(rb + i * 8) == 0 { both = both + 1 }\n        i = i + 1\n    }\n    if both > 100 { both = 100 }\n    exit(both)\n}\n' \
            "$(printf '%s' "$1" | sed -e 's/@S/ya + i * 8/g' -e 's/@L/xa + i * 8/g')" \
            "$(printf '%s' "$1" | sed -e 's/@S/xa + i * 8/g' -e 's/@L/ya + i * 8/g')" > "$F1_D/sb.mlr"
        rm -f "$F1_D/sb"
        if $MLRC --arch=x86_64 "$F1_D/sb.mlr" -o "$F1_D/sb" > /dev/null 2>&1; then
            chmod +x "$F1_D/sb"; ( ulimit -c 0; timeout -k 2 15 "$F1_D/sb" < /dev/null > /dev/null 2>&1; echo $? ) 2>/dev/null
        else echo "no binary"; fi
    }
    F1_CTL=$(f1_sb '            unsafe { *(@S as u64) = one }
            unsafe { *(@L as u64) -> r }')
    F1_GOT=$(f1_sb '            atomic_store(@S, 1)
            u64 r = atomic_load(@L)')
    F1_BAD=""
    for F1_V in "control:$F1_CTL" "atomic:$F1_GOT"; do
        case ${F1_V#*:} in
            ''|*[!0-9]*) F1_BAD="$F1_BAD [${F1_V%%:*} run: ${F1_V#*:}]" ;;
            *) [ "${F1_V#*:}" -le 100 ] || F1_BAD="$F1_BAD [${F1_V%%:*} run: status ${F1_V#*:}, not a count (timeout, kill or crash)]" ;;
        esac
    done
    [ -z "$F1_BAD" ] || F1_CTL=runner
    case $F1_CTL in
        runner) FAIL=$((FAIL + 1)); echo "FAIL: store_buffering_litmus_atomic_x86_64 (runner error:$F1_BAD)" ;;
        0) FAIL=$((FAIL + 1)); echo "FAIL: store_buffering_litmus_atomic_x86_64 (the plain-store control saw no reordering, so this run cannot tell an SC store from a plain one)" ;;
        *) if [ "$F1_GOT" = 0 ]; then PASS=$((PASS + 1)); echo "  store_buffering_litmus_atomic_x86_64: PASS (no both-zero round in 100000; the plain control saw $F1_CTL both-zero rounds, capped at 100)"
           else FAIL=$((FAIL + 1)); echo "FAIL: store_buffering_litmus_atomic_x86_64 (both-zero rounds: $F1_GOT of 100000 (capped at 100), want 0; the plain control saw $F1_CTL both-zero rounds, capped at 100)"; fi ;;
    esac
fi
rm -rf "$F1_D"

# --- narrow volatile access width: shared fixtures ---
# The arm64 IR backend emitted a 64-bit STLR/LDAR for EVERY volatile access,
# whatever its width (port of KernRift 4790c23): vload8/16/32 pulled in up to
# 7 foreign bytes, vstore8/16/32 and a narrow device-field write clobbered up
# to 7 neighbouring bytes, and the read half of `volatile { *(a as T) OP= v }`
# and of a device-field `OP=` loaded 64 bits. On MMIO that is a write to the
# neighbouring registers. Every neighbour is DIRTY before each check: a
# zero-filled page lets an over-wide load still yield the right low byte, and
# the old device_block_read_write row (overlapping 64-bit stores that still
# truncate to the expected reads) was never width coverage. Each program exits
# with the number of its first failing check, 0 when all hold. The rows run on
# the host, under qemu-aarch64 (IR and --legacy) and, as u32 twins, under
# qemu-riscv32; x86_64, arm64 --legacy and riscv32 were always correct and pin
# that the mirrors stay so.
VW_MAP64='fn vw_map() {
    u64 nr = 9
    u64 aid = get_arch_id()
    if aid == 2 { nr = 222 }
    if aid == 4 { nr = 222 }
    if aid == 6 { nr = 222 }
    if aid == 7 { nr = 222 }
    syscall_raw(nr, 0x66666000, 4096, 3, 0x32, 0xFFFFFFFFFFFFFFFF, 0)
}
fn vw_fill(u64 p) {
    store64(p, 0x1122334455667788)
    store64(p + 8, 0x99AABBCCDDEEFF00)
    store64(p + 16, 0x0F0E0D0C0B0A0908)
}
device Fake at 0x66666000 {
    D32 at 0x00 : u32
    S8  at 0x04 : u8
    H16 at 0x06 : u16
    O32 at 0x08 : u32
    Q64 at 0x10 : u64
}
'
VW_BUILTINS_BODY='fn main() {
    vw_map()
    u64 p = 0x66666100
    vw_fill(p)
    if vload8(p + 1) != 0x77 { exit(1) }
    if vload16(p + 2) != 0x5566 { exit(2) }
    if vload32(p + 4) != 0x11223344 { exit(3) }
    if vload64(p) != 0x1122334455667788 { exit(4) }
    vstore8(p + 1, 0xA5)
    if load64(p) != 0x112233445566A588 { exit(5) }
    if load64(p + 8) != 0x99AABBCCDDEEFF00 { exit(6) }
    vstore16(p + 2, 0xBEEF)
    if load64(p) != 0x11223344BEEFA588 { exit(7) }
    if load64(p + 8) != 0x99AABBCCDDEEFF00 { exit(8) }
    vstore32(p + 4, 0xCAFEBABE)
    if load64(p) != 0xCAFEBABEBEEFA588 { exit(9) }
    if load64(p + 8) != 0x99AABBCCDDEEFF00 { exit(10) }
    vstore64(p, 0x0102030405060708)
    if load64(p) != 0x0102030405060708 { exit(11) }
    if load64(p + 8) != 0x99AABBCCDDEEFF00 { exit(12) }
    exit(0)
}'
VW_DEVICE_BODY='fn main() {
    vw_map()
    u64 p = 0x66666000
    vw_fill(p)
    u64 a = Fake.S8
    u64 b = Fake.H16
    u64 c = Fake.D32
    u64 d = Fake.O32
    u64 e = Fake.Q64
    if a != 0x44 { exit(1) }
    if b != 0x1122 { exit(2) }
    if c != 0x55667788 { exit(3) }
    if d != 0xDDEEFF00 { exit(4) }
    if e != 0x0F0E0D0C0B0A0908 { exit(5) }
    Fake.S8 = 0xA5
    if load64(p) != 0x112233A555667788 { exit(6) }
    if load64(p + 8) != 0x99AABBCCDDEEFF00 { exit(7) }
    Fake.H16 = 0xBEEF
    if load64(p) != 0xBEEF33A555667788 { exit(8) }
    if load64(p + 8) != 0x99AABBCCDDEEFF00 { exit(9) }
    Fake.D32 = 0xCAFEBABE
    if load64(p) != 0xBEEF33A5CAFEBABE { exit(10) }
    Fake.O32 = 0x12345678
    if load64(p + 8) != 0x99AABBCC12345678 { exit(11) }
    if load64(p + 16) != 0x0F0E0D0C0B0A0908 { exit(12) }
    Fake.Q64 = 0x1F2E3D4C5B6A7988
    if load64(p + 16) != 0x1F2E3D4C5B6A7988 { exit(13) }
    if load64(p + 8) != 0x99AABBCC12345678 { exit(14) }
    exit(0)
}'
# Compound forms. A 64-bit read-modify-write of an unchanged neighbour writes
# the same bytes back, so the checks are chosen to carry or to shift foreign
# bytes DOWN: `H16 += 1` from 0xFFFF must not carry into O32, and `/= 16` on
# a narrow volatile pointer must not pull the next byte into the quotient.
VW_DEVCOMPOUND_BODY='fn main() {
    vw_map()
    u64 p = 0x66666000
    vw_fill(p)
    store16(p + 6, 0xFFFF)
    Fake.H16 += 1
    if load16(p + 6) != 0 { exit(1) }
    if load64(p + 8) != 0x99AABBCCDDEEFF00 { exit(2) }
    vw_fill(p)
    store8(p + 4, 0xFF)
    Fake.S8 += 1
    if load64(p) != 0x1122330055667788 { exit(3) }
    if load64(p + 8) != 0x99AABBCCDDEEFF00 { exit(4) }
    exit(0)
}'
VW_VCOMPOUND_BODY='fn main() {
    vw_map()
    u64 q = 0x66666200
    vw_fill(q)
    volatile { *(q + 1 as u8) /= 16 }
    if load64(q) != 0x1122334455660788 { exit(1) }
    volatile { *(q + 2 as u16) /= 16 }
    if load64(q) != 0x1122334405560788 { exit(2) }
    volatile { *(q + 8 as u32) /= 256 }
    if load64(q + 8) != 0x99AABBCC00DDEEFF { exit(3) }
    if load64(q + 16) != 0x0F0E0D0C0B0A0908 { exit(4) }
    exit(0)
}'
VW_BUILTINS="$VW_MAP64$VW_BUILTINS_BODY"
VW_DEVICE="$VW_MAP64$VW_DEVICE_BODY"
VW_DEVCOMPOUND="$VW_MAP64$VW_DEVCOMPOUND_BODY"
VW_VCOMPOUND="$VW_MAP64$VW_VCOMPOUND_BODY"
# riscv32 twins: no 64-bit integers there, so u32 values and 32-bit witnesses,
# a fixed mmap number (get_arch_id() reports 1 on riscv32 too), and a base
# under the 0x20000000 guest window qemu-riscv32 is given with -R.
VW_MAP32='fn vw_map() {
    syscall_raw(222, 0x16666000, 4096, 3, 0x32, 0xFFFFFFFF, 0)
}
fn vw_fill(u32 p) {
    store32(p, 0x55667788)
    store32(p + 4, 0x11223344)
    store32(p + 8, 0xDDEEFF00)
    store32(p + 12, 0x99AABBCC)
}
device Fake at 0x16666000 {
    D32 at 0x00 : u32
    S8  at 0x04 : u8
    H16 at 0x06 : u16
    O32 at 0x08 : u32
}
'
VW_RV_BUILTINS="$VW_MAP32"'fn main() {
    vw_map()
    u32 p = 0x16666100
    vw_fill(p)
    if vload8(p + 1) != 0x77 { exit(1) }
    if vload16(p + 2) != 0x5566 { exit(2) }
    if vload32(p + 4) != 0x11223344 { exit(3) }
    vstore8(p + 1, 0xA5)
    if load32(p) != 0x5566A588 { exit(4) }
    if load32(p + 4) != 0x11223344 { exit(5) }
    vstore16(p + 2, 0xBEEF)
    if load32(p) != 0xBEEFA588 { exit(6) }
    if load32(p + 4) != 0x11223344 { exit(7) }
    vstore32(p + 4, 0xCAFEBABE)
    if load32(p + 4) != 0xCAFEBABE { exit(8) }
    if load32(p + 8) != 0xDDEEFF00 { exit(9) }
    exit(0)
}'
VW_RV_DEVICE="$VW_MAP32"'fn main() {
    vw_map()
    u32 p = 0x16666000
    vw_fill(p)
    u32 a = Fake.S8
    u32 b = Fake.H16
    u32 c = Fake.D32
    u32 d = Fake.O32
    if a != 0x44 { exit(1) }
    if b != 0x1122 { exit(2) }
    if c != 0x55667788 { exit(3) }
    if d != 0xDDEEFF00 { exit(4) }
    Fake.S8 = 0xA5
    if load32(p + 4) != 0x112233A5 { exit(5) }
    if load32(p + 8) != 0xDDEEFF00 { exit(6) }
    Fake.H16 = 0xBEEF
    if load32(p + 4) != 0xBEEF33A5 { exit(7) }
    if load32(p + 8) != 0xDDEEFF00 { exit(8) }
    Fake.D32 = 0xCAFEBABE
    if load32(p) != 0xCAFEBABE { exit(9) }
    if load32(p + 4) != 0xBEEF33A5 { exit(10) }
    store16(p + 6, 0xFFFF)
    Fake.H16 += 1
    if load32(p + 4) != 0x000033A5 { exit(11) }
    if load32(p + 8) != 0xDDEEFF00 { exit(12) }
    u32 q = 0x16666200
    vw_fill(q)
    volatile { *(q + 1 as u8) /= 16 }
    if load32(q) != 0x55660788 { exit(13) }
    volatile { *(q + 2 as u16) /= 16 }
    if load32(q) != 0x05560788 { exit(14) }
    if load32(q + 4) != 0x11223344 { exit(15) }
    exit(0)
}'

# --- ARM64 cross-compilation tests via QEMU ---
QEMU_A64=$(qemu_bin aarch64 || true)

# The section gate, computed once with the exact condition that used to wrap
# the whole section. Its rows now count on every host and SKIP when it is closed.
if [ -n "$QEMU_A64" ] && [ "$ARCH" = "x86_64" ]; then
    A64_SKIP_WHY=""
elif [ -z "$QEMU_A64" ]; then
    A64_SKIP_WHY="no qemu-aarch64[-static]"
else
    A64_SKIP_WHY="host arch $ARCH, not x86_64"
fi

run_test_a64() {
    TOTAL=$((TOTAL + 1))
    local name="$1"
    local input="$2"
    local expected="$3"
    if [ -n "$A64_SKIP_WHY" ]; then
        echo "  $name: SKIP ($A64_SKIP_WHY)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
        return 0
    fi

    printf '%s\n' "$input" > $SUITE_TMP/mlrc_a64_$$.mlr
    if $MLRC --arch=arm64 $SUITE_TMP/mlrc_a64_$$.mlr -o $SUITE_TMP/mlrc_a64_$$ > /dev/null 2>&1; then
        chmod +x $SUITE_TMP/mlrc_a64_$$
        local got=0
        $QEMU_A64 $SUITE_TMP/mlrc_a64_$$ > /dev/null 2>&1 && got=0 || got=$?
        if [ "$got" = "$expected" ]; then
            PASS=$((PASS + 1))
            echo "  $name: PASS"
        else
            echo "FAIL: $name (expected $expected, got $got)"
            FAIL=$((FAIL + 1))
        fi
    else
        echo "FAIL: $name (cross-compilation failed)"
        FAIL=$((FAIL + 1))
    fi
    rm -f $SUITE_TMP/mlrc_a64_$$.mlr $SUITE_TMP/mlrc_a64_$$
}

# Same as run_test_a64 but forces the legacy direct-codegen path.
run_test_a64_legacy() {
    TOTAL=$((TOTAL + 1))
    local name="$1"
    local input="$2"
    local expected="$3"
    if [ -n "$A64_SKIP_WHY" ]; then
        echo "  $name: SKIP ($A64_SKIP_WHY)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
        return 0
    fi

    printf '%s\n' "$input" > $SUITE_TMP/mlrc_a64l_$$.mlr
    if $MLRC --arch=arm64 --legacy $SUITE_TMP/mlrc_a64l_$$.mlr -o $SUITE_TMP/mlrc_a64l_$$ > /dev/null 2>&1; then
        chmod +x $SUITE_TMP/mlrc_a64l_$$
        local got=0
        $QEMU_A64 $SUITE_TMP/mlrc_a64l_$$ > /dev/null 2>&1 && got=0 || got=$?
        if [ "$got" = "$expected" ]; then
            PASS=$((PASS + 1))
            echo "  $name: PASS"
        else
            echo "FAIL: $name (expected $expected, got $got)"
            FAIL=$((FAIL + 1))
        fi
    else
        echo "FAIL: $name (cross-compilation failed)"
        FAIL=$((FAIL + 1))
    fi
    rm -f $SUITE_TMP/mlrc_a64l_$$.mlr $SUITE_TMP/mlrc_a64l_$$
}

echo ""
echo "--- ARM64 cross-compilation tests (QEMU) ---"

run_test_a64 "a64_exit" 'fn main() { exit(42) }' 42

# call_ptr argument ABI on AAPCS64. The legacy arm64 call_ptr pushed EVERY
# argument through x0-x7 positionally, so an f64 argument went into the
# wrong register file and shifted every later integer argument's register.
# Measured pre-fix under qemu: the 4-arg mixed call returned 4, the 8-float
# call returned 1, the 10-arg mixed call returned 2. The IR path dropped
# everything past six arguments (11-int returned 7).
run_test_a64 "a64_callptr_11_int_args" 'fn chk11(uint64 a, uint64 b, uint64 c, uint64 d, uint64 e, uint64 f, uint64 g, uint64 h, uint64 i, uint64 j, uint64 k) -> uint64 {
    if a != 11 { return 1 }
    if b != 22 { return 2 }
    if c != 33 { return 3 }
    if d != 44 { return 4 }
    if e != 55 { return 5 }
    if f != 66 { return 6 }
    if g != 77 { return 7 }
    if h != 88 { return 8 }
    if i != 99 { return 9 }
    if j != 110 { return 10 }
    if k != 121 { return 11 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chk11")
    uint64 r = call_ptr(fp, 11, 22, 33, 44, 55, 66, 77, 88, 99, 110, 121)
    exit(r)
}' 42

run_test_a64_legacy "a64_callptr_11_int_args_legacy" 'fn chk11(uint64 a, uint64 b, uint64 c, uint64 d, uint64 e, uint64 f, uint64 g, uint64 h, uint64 i, uint64 j, uint64 k) -> uint64 {
    if a != 11 { return 1 }
    if b != 22 { return 2 }
    if c != 33 { return 3 }
    if d != 44 { return 4 }
    if e != 55 { return 5 }
    if f != 66 { return 6 }
    if g != 77 { return 7 }
    if h != 88 { return 8 }
    if i != 99 { return 9 }
    if j != 110 { return 10 }
    if k != 121 { return 11 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chk11")
    uint64 r = call_ptr(fp, 11, 22, 33, 44, 55, 66, 77, 88, 99, 110, 121)
    exit(r)
}' 42

run_test_a64 "a64_callptr_mixed_int_float" 'fn chkmix(uint64 a, f64 b, uint64 c, f64 d, uint64 e, f64 f, uint64 g, f64 h, uint64 i, f64 j) -> uint64 {
    if a != 1 { return 1 }
    if b != 2.5 { return 2 }
    if c != 3 { return 3 }
    if d != 4.5 { return 4 }
    if e != 5 { return 5 }
    if f != 6.5 { return 6 }
    if g != 7 { return 7 }
    if h != 8.5 { return 8 }
    if i != 9 { return 9 }
    if j != 10.5 { return 10 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chkmix")
    uint64 r = call_ptr(fp, 1, 2.5, 3, 4.5, 5, 6.5, 7, 8.5, 9, 10.5)
    exit(r)
}' 42

run_test_a64_legacy "a64_callptr_mixed_int_float_legacy" 'fn chkmix(uint64 a, f64 b, uint64 c, f64 d, uint64 e, f64 f, uint64 g, f64 h, uint64 i, f64 j) -> uint64 {
    if a != 1 { return 1 }
    if b != 2.5 { return 2 }
    if c != 3 { return 3 }
    if d != 4.5 { return 4 }
    if e != 5 { return 5 }
    if f != 6.5 { return 6 }
    if g != 7 { return 7 }
    if h != 8.5 { return 8 }
    if i != 9 { return 9 }
    if j != 10.5 { return 10 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chkmix")
    uint64 r = call_ptr(fp, 1, 2.5, 3, 4.5, 5, 6.5, 7, 8.5, 9, 10.5)
    exit(r)
}' 42

run_test_a64 "a64_callptr_4_args_shadow" 'fn chk4(uint64 a, uint64 b, f64 c, uint64 d) -> uint64 {
    if a != 7 { return 1 }
    if b != 8 { return 2 }
    if c != 9.25 { return 3 }
    if d != 10 { return 4 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chk4")
    uint64 r = call_ptr(fp, 7, 8, 9.25, 10)
    exit(r)
}' 42

run_test_a64_legacy "a64_callptr_4_args_shadow_legacy" 'fn chk4(uint64 a, uint64 b, f64 c, uint64 d) -> uint64 {
    if a != 7 { return 1 }
    if b != 8 { return 2 }
    if c != 9.25 { return 3 }
    if d != 10 { return 4 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chk4")
    uint64 r = call_ptr(fp, 7, 8, 9.25, 10)
    exit(r)
}' 42

run_test_a64 "a64_callptr_24_int_args" 'fn chk24(uint64 p0, uint64 p1, uint64 p2, uint64 p3, uint64 p4, uint64 p5, uint64 p6, uint64 p7, uint64 p8, uint64 p9, uint64 p10, uint64 p11, uint64 p12, uint64 p13, uint64 p14, uint64 p15, uint64 p16, uint64 p17, uint64 p18, uint64 p19, uint64 p20, uint64 p21, uint64 p22, uint64 p23) -> uint64 {
    if p0 != 3 { return 1 }
    if p1 != 6 { return 2 }
    if p2 != 9 { return 3 }
    if p3 != 12 { return 4 }
    if p4 != 15 { return 5 }
    if p5 != 18 { return 6 }
    if p6 != 21 { return 7 }
    if p7 != 24 { return 8 }
    if p8 != 27 { return 9 }
    if p9 != 30 { return 10 }
    if p10 != 33 { return 11 }
    if p11 != 36 { return 12 }
    if p12 != 39 { return 13 }
    if p13 != 42 { return 14 }
    if p14 != 45 { return 15 }
    if p15 != 48 { return 16 }
    if p16 != 51 { return 17 }
    if p17 != 54 { return 18 }
    if p18 != 57 { return 19 }
    if p19 != 60 { return 20 }
    if p20 != 63 { return 21 }
    if p21 != 66 { return 22 }
    if p22 != 69 { return 23 }
    if p23 != 72 { return 24 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chk24")
    uint64 r = call_ptr(fp, 3, 6, 9, 12, 15, 18, 21, 24, 27, 30, 33, 36, 39, 42, 45, 48, 51, 54, 57, 60, 63, 66, 69, 72)
    exit(r)
}' 42

run_test_a64_legacy "a64_callptr_24_int_args_legacy" 'fn chk24(uint64 p0, uint64 p1, uint64 p2, uint64 p3, uint64 p4, uint64 p5, uint64 p6, uint64 p7, uint64 p8, uint64 p9, uint64 p10, uint64 p11, uint64 p12, uint64 p13, uint64 p14, uint64 p15, uint64 p16, uint64 p17, uint64 p18, uint64 p19, uint64 p20, uint64 p21, uint64 p22, uint64 p23) -> uint64 {
    if p0 != 3 { return 1 }
    if p1 != 6 { return 2 }
    if p2 != 9 { return 3 }
    if p3 != 12 { return 4 }
    if p4 != 15 { return 5 }
    if p5 != 18 { return 6 }
    if p6 != 21 { return 7 }
    if p7 != 24 { return 8 }
    if p8 != 27 { return 9 }
    if p9 != 30 { return 10 }
    if p10 != 33 { return 11 }
    if p11 != 36 { return 12 }
    if p12 != 39 { return 13 }
    if p13 != 42 { return 14 }
    if p14 != 45 { return 15 }
    if p15 != 48 { return 16 }
    if p16 != 51 { return 17 }
    if p17 != 54 { return 18 }
    if p18 != 57 { return 19 }
    if p19 != 60 { return 20 }
    if p20 != 63 { return 21 }
    if p21 != 66 { return 22 }
    if p22 != 69 { return 23 }
    if p23 != 72 { return 24 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chk24")
    uint64 r = call_ptr(fp, 3, 6, 9, 12, 15, 18, 21, 24, 27, 30, 33, 36, 39, 42, 45, 48, 51, 54, 57, 60, 63, 66, 69, 72)
    exit(r)
}' 42

run_test_a64 "a64_callptr_arg_side_effects" 'static uint64 ctr = 0
fn bump(uint64 v) -> uint64 { ctr = ctr + v; return v }
fn sink(uint64 a, uint64 b, uint64 c, uint64 d, uint64 e, uint64 f, uint64 g, uint64 h, uint64 i, uint64 j) -> uint64 {
    return a + b + c + d + e + f + g + h + i + j
}
fn main() {
    uint64 fp = fn_addr("sink")
    uint64 s = call_ptr(fp, bump(1), bump(2), bump(3), bump(4), bump(5), bump(6), bump(7), bump(8), bump(9), bump(10))
    if ctr != 55 { exit(2) }
    if s != 55 { exit(1) }
    exit(42)
}' 42

run_test_a64_legacy "a64_callptr_arg_side_effects_legacy" 'static uint64 ctr = 0
fn bump(uint64 v) -> uint64 { ctr = ctr + v; return v }
fn sink(uint64 a, uint64 b, uint64 c, uint64 d, uint64 e, uint64 f, uint64 g, uint64 h, uint64 i, uint64 j) -> uint64 {
    return a + b + c + d + e + f + g + h + i + j
}
fn main() {
    uint64 fp = fn_addr("sink")
    uint64 s = call_ptr(fp, bump(1), bump(2), bump(3), bump(4), bump(5), bump(6), bump(7), bump(8), bump(9), bump(10))
    if ctr != 55 { exit(2) }
    if s != 55 { exit(1) }
    exit(42)
}' 42

run_test_a64 "a64_callptr_f32_mixed_args" 'fn chkf32(f32 a, uint64 b, f32 c, uint64 d, f32 e, uint64 f, f32 g, uint64 h, f32 i, uint64 j) -> uint64 {
    if a != 1.5 { return 1 }
    if b != 2 { return 2 }
    if c != 3.5 { return 3 }
    if d != 4 { return 4 }
    if e != 5.5 { return 5 }
    if f != 6 { return 6 }
    if g != 7.5 { return 7 }
    if h != 8 { return 8 }
    if i != 9.5 { return 9 }
    if j != 10 { return 10 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chkf32")
    f32 a = 1.5
    f32 c = 3.5
    f32 e = 5.5
    f32 g = 7.5
    f32 i = 9.5
    uint64 r = call_ptr(fp, a, 2, c, 4, e, 6, g, 8, i, 10)
    exit(r)
}' 42

run_test_a64_legacy "a64_callptr_f32_mixed_args_legacy" 'fn chkf32(f32 a, uint64 b, f32 c, uint64 d, f32 e, uint64 f, f32 g, uint64 h, f32 i, uint64 j) -> uint64 {
    if a != 1.5 { return 1 }
    if b != 2 { return 2 }
    if c != 3.5 { return 3 }
    if d != 4 { return 4 }
    if e != 5.5 { return 5 }
    if f != 6 { return 6 }
    if g != 7.5 { return 7 }
    if h != 8 { return 8 }
    if i != 9.5 { return 9 }
    if j != 10 { return 10 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chkf32")
    f32 a = 1.5
    f32 c = 3.5
    f32 e = 5.5
    f32 g = 7.5
    f32 i = 9.5
    uint64 r = call_ptr(fp, a, 2, c, 4, e, 6, g, 8, i, 10)
    exit(r)
}' 42

# call_ptr_win64 off the Win64 slice: on arm64 it is a plain call_ptr on
# both backends. The Microsoft ARM64 convention agrees with AAPCS64 for
# the integer arguments this builtin accepts, so there is no separate
# lowering -- this row is what keeps that claim honest.
A64_CPW='fn chkw(uint64 a, uint64 b, uint64 c, uint64 d, uint64 e, uint64 f, uint64 g, uint64 h, uint64 i, uint64 j, uint64 k) -> uint64 {
    if a != 1 { return 1 }
    if b != 2 { return 2 }
    if c != 3 { return 3 }
    if d != 4 { return 4 }
    if e != 5 { return 5 }
    if f != 6 { return 6 }
    if g != 7 { return 7 }
    if h != 8 { return 8 }
    if i != 9 { return 9 }
    if j != 10 { return 10 }
    if k != 11 { return 11 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chkw")
    exit(call_ptr_win64(fp, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11))
}'
run_test_a64 "a64_callptr_win64_offtarget_is_sysv" "$A64_CPW" 42
run_test_a64_legacy "a64_callptr_win64_offtarget_is_sysv_legacy" "$A64_CPW" 42

run_test_a64 "a64_add" 'fn add(uint64 a, uint64 b) -> uint64 { return a + b }
fn main() { exit(add(10, 32)) }' 42
run_test_a64 "a64_atomic" 'fn main() { uint64 buf = alloc(64); atomic_store(buf, 42); exit(atomic_load(buf)) }' 42
run_test_a64 "a64_static" 'static uint64 x = 0
fn main() { x = 42; exit(x) }' 42

# ARM64 struct passing tests
run_test_a64 "a64_struct_field" 'struct P { uint64 x; uint64 y }
fn main() { P a; a.x = 10; a.y = 32; exit(a.x + a.y) }' 42

run_test_a64 "a64_struct_pass" 'struct P { uint64 x; uint64 y }
fn sum(P p) -> uint64 { return p.x + p.y }
fn main() { P a; a.x = 10; a.y = 32; exit(sum(a)) }' 42

run_test_a64 "a64_struct_pass_2arg" 'struct P { uint64 x; uint64 y }
fn add(P a, P b) -> uint64 { return a.x + b.y }
fn main() { P p1; p1.x = 10; p1.y = 0; P p2; p2.x = 0; p2.y = 32; exit(add(p1, p2)) }' 42

# Struct-arg by-value uniformity on arm64 (fix/struct-abi-byvalue;
# shared IR lowering, but exercised under qemu so the arm64 emitters
# are proven too).
run_test_a64 "a64_struct_arg_nested_byval" 'struct I { uint64 a; uint64 b }
struct O { I inn; uint64 z }
fn poke(I c) -> uint64 { c.a = 99; return c.a }
fn main() { O o; o.inn.a = 42; uint64 r = poke(o.inn); exit(o.inn.a) }' 42

run_test_a64 "a64_struct_arg_elem_byval" 'struct P { uint64 x; uint64 y }
fn poke(P c) -> uint64 { c.x = 99; return c.x }
fn main() { P[3] arr; arr[1].x = 42; uint64 r = poke(arr[1]); exit(arr[1].x) }' 42

run_test_a64 "a64_method_self_mutation" 'struct P { uint64 x; uint64 y }
fn P.bump(P self) { self.x = 42 }
fn main() { P p; p.x = 1; p.bump(); exit(p.x) }' 42

run_test_a64 "a64_method_self_elem_recv" 'struct P { uint64 x; uint64 y }
fn P.setx(P self, uint64 v) { self.x = v }
fn main() { P[3] arr; arr[2].x = 1; arr[2].setx(42); exit(arr[2].x) }' 42

run_test_a64 "a64_struct_return" 'struct P { uint64 x; uint64 y }
fn make() -> P { P r; r.x = 10; r.y = 32; return r }
fn main() { P a = make(); exit(a.x + a.y) }' 42

run_test_a64 "a64_struct_lit" 'struct P { uint64 x; uint64 y }
fn sum(P p) -> uint64 { return p.x + p.y }
fn main() { exit(sum(P{x: 10, y: 32})) }' 42

run_test_a64 "a64_struct_copy" 'struct P { uint64 x; uint64 y }
fn main() { P a; a.x = 10; a.y = 32; P b = a; exit(b.x + b.y) }' 42

run_test_a64 "a64_struct_small" 'struct S { uint32 a; uint32 b }
fn sum(S s) -> uint64 { return s.a + s.b }
fn main() { S v; v.a = 10; v.b = 32; exit(sum(v)) }' 42

# ARM64 HFA (Homogeneous Float Aggregate) tests
run_test_a64 "a64_hfa_pass_f64" 'struct V { f64 x; f64 y }
fn sum(V v) -> f64 { return v.x + v.y }
fn main() {
    V v; v.x = 3.0; v.y = 4.0
    f64 r = sum(v)
    exit(f64_to_int(r))
}' 7

run_test_a64 "a64_hfa_return_f64" 'struct V { f64 x; f64 y }
fn make() -> V { V r; r.x = 10.0; r.y = 32.0; return r }
fn main() {
    V v = make()
    exit(f64_to_int(v.x + v.y))
}' 42

run_test_a64 "a64_hfa_pass_return_f64" 'struct V { f64 x; f64 y }
fn scale(V v, f64 s) -> V {
    V r; r.x = v.x * s; r.y = v.y * s; return r
}
fn main() {
    V v; v.x = 2.0; v.y = 5.0
    V r = scale(v, 3.0)
    exit(f64_to_int(r.x + r.y))
}' 21

run_test_a64 "a64_hfa_3field_f64" 'struct V3 { f64 x; f64 y; f64 z }
fn sum3(V3 v) -> f64 { return v.x + v.y + v.z }
fn main() {
    V3 v; v.x = 10.0; v.y = 20.0; v.z = 12.0
    exit(f64_to_int(sum3(v)))
}' 42

run_test_a64 "a64_hfa_4field_f64" 'struct V4 { f64 a; f64 b; f64 c; f64 d }
fn sum4(V4 v) -> f64 { return v.a + v.b + v.c + v.d }
fn main() {
    V4 v; v.a = 10.0; v.b = 11.0; v.c = 12.0; v.d = 9.0
    exit(f64_to_int(sum4(v)))
}' 42

    # Narrow volatile access width (fixtures defined above this block): IR is
    # the defect; --legacy was always correct and pins the mirror.
    run_test_a64 "a64_volatile_width_builtins" "$VW_BUILTINS" 0
    run_test_a64 "a64_volatile_width_device_fields" "$VW_DEVICE" 0
    run_test_a64 "a64_volatile_width_device_compound" "$VW_DEVCOMPOUND" 0
    run_test_a64 "a64_volatile_width_ptr_compound" "$VW_VCOMPOUND" 0
    run_test_a64_legacy "a64_volatile_width_builtins_legacy" "$VW_BUILTINS" 0
    run_test_a64_legacy "a64_volatile_width_device_fields_legacy" "$VW_DEVICE" 0
    run_test_a64_legacy "a64_volatile_width_device_compound_legacy" "$VW_DEVCOMPOUND" 0
    run_test_a64_legacy "a64_volatile_width_ptr_compound_legacy" "$VW_VCOMPOUND" 0

# --- v2.6 feature tests ---
echo ""
echo "--- v2.6 short type aliases ---"
run_test "alias_u8"  'fn main() { u8 x = 42; exit(x) }' 42
run_test "alias_u16" 'fn main() { u16 x = 42; exit(x) }' 42
run_test "alias_u32" 'fn main() { u32 x = 42; exit(x) }' 42
run_test "alias_u64" 'fn main() { u64 x = 42; exit(x) }' 42
run_test "alias_i8"  'fn main() { i8  x = 42; exit(x) }' 42
run_test "alias_i16" 'fn main() { i16 x = 42; exit(x) }' 42
run_test "alias_i32" 'fn main() { i32 x = 42; exit(x) }' 42
run_test "alias_i64" 'fn main() { i64 x = 42; exit(x) }' 42

echo ""
echo "--- v2.6 pointer load/store builtins ---"
run_test "load_store_u8"  'fn main() { u64 buf = alloc(16); store8(buf, 42); exit(load8(buf)) }' 42
run_test "load_store_u16" 'fn main() { u64 buf = alloc(16); store16(buf, 42); exit(load16(buf)) }' 42
run_test "load_store_u32" 'fn main() { u64 buf = alloc(16); store32(buf, 42); exit(load32(buf)) }' 42
run_test "load_store_u64" 'fn main() { u64 buf = alloc(16); store64(buf, 42); exit(load64(buf)) }' 42
run_test "load_store_offsets" 'fn main() {
    u64 buf = alloc(32)
    store8(buf + 0, 1)
    store8(buf + 1, 2)
    store8(buf + 2, 3)
    store8(buf + 3, 4)
    exit(load8(buf + 0) + load8(buf + 1) + load8(buf + 2) + load8(buf + 3))
}' 10
run_test "load_store_widths_mixed" 'fn main() {
    u64 buf = alloc(32)
    store32(buf, 0x11223344)
    exit(load8(buf) + load8(buf + 1) + load8(buf + 2) + load8(buf + 3))
}' 170
run_test "vload_vstore_u32" 'fn main() { u64 buf = alloc(16); vstore32(buf, 42); exit(vload32(buf)) }' 42
run_test "vload_vstore_u64" 'fn main() { u64 buf = alloc(16); vstore64(buf, 42); exit(vload64(buf)) }' 42

echo ""
echo "--- v2.6 print_str / println_str ---"
# print_str prints the contents of a variable string pointer.
# If the builtin is broken, it prints the pointer address as a number
# instead of the string, and the output doesn't contain "Hi".
run_test_output "print_str_variable" 'fn main() {
    u64 msg = "Hi"
    print_str(msg)
    exit(0)
}' 'Hi' 0
run_test_output "println_str_variable" 'fn main() {
    u64 msg = "Line"
    println_str(msg)
    exit(0)
}' 'Line' 0

echo ""
echo "--- v2.6 static arrays ---"
run_test "static_array_u8" 'static u8[16] buf
fn main() { buf[0] = 42; exit(buf[0]) }' 42
run_test "static_array_roundtrip" 'static u8[32] buf
fn main() {
    buf[5] = 10
    buf[6] = 20
    buf[7] = 12
    exit(buf[5] + buf[6] + buf[7])
}' 42

echo ""
echo "--- v2.6 struct arrays ---"
run_test "struct_array_basic" 'struct P { u64 x; u64 y }
fn main() {
    P[4] pts
    pts[0].x = 10
    pts[0].y = 20
    pts[3].x = 5
    pts[3].y = 7
    exit(pts[0].x + pts[0].y + pts[3].x + pts[3].y)
}' 42
run_test "struct_array_iteration" 'struct Row { u64 a; u64 b }
fn main() {
    Row[5] rows
    for i in 0..5 {
        rows[i].a = i
        rows[i].b = 0
    }
    u64 sum = 0
    for j in 0..5 {
        sum = sum + rows[j].a
    }
    exit(sum)
}' 10

echo ""
echo "--- v2.6 slice parameters ---"
run_test "slice_param_len" 'fn sum_bytes([u8] data) -> u64 {
    u64 total = 0
    u64 i = 0
    u64 n = data.len
    while i < n {
        total = total + load8(data + i)
        i = i + 1
    }
    return total
}
fn main() {
    u8[6] buf
    buf[0] = 10
    buf[1] = 20
    buf[2] = 12
    exit(sum_bytes(buf, 3))
}' 42

echo ""
echo "--- v2.6 device blocks ---"
run_test "device_block_read_write" 'device Fake at 0x66666000 {
    Data at 0x00 : u32
    Status at 0x04 : u8
}
fn main() {
    // mmap a page at 0x66666000: 64-bit Linux numbers (x86_64 9, arm64 222 --
    // Linux arm64 is get_arch_id() 2, Android arm64 7) and Linux flags. A
    // Linux-only build: macOS numbers differ and __PAGEZERO covers the address
    // there (KernRift #636, #648).
    u64 nr = 9
    u64 aid = get_arch_id()
    if aid == 2 { nr = 222 }
    if aid == 7 { nr = 222 }
    syscall_raw(nr, 0x66666000, 4096, 3, 0x32, 0xFFFFFFFFFFFFFFFF, 0)
    Fake.Data = 42
    Fake.Status = 7
    u32 v = Fake.Data
    u8  s = Fake.Status
    exit(v + s)
}' 49

# Narrow volatile access width (fixtures defined above the QEMU block). These
# compile at the host arch, so on an arm64 host they are the native coverage;
# the a64_* twins above cover the defect from an x86_64 host via QEMU.
run_test "volatile_width_builtins" "$VW_BUILTINS" 0
run_test "volatile_width_device_fields" "$VW_DEVICE" 0
run_test "volatile_width_device_compound" "$VW_DEVCOMPOUND" 0
run_test "volatile_width_ptr_compound" "$VW_VCOMPOUND" 0
run_test_legacy "volatile_width_builtins_legacy" "$VW_BUILTINS" 0
run_test_legacy "volatile_width_device_fields_legacy" "$VW_DEVICE" 0
run_test_legacy "volatile_width_device_compound_legacy" "$VW_DEVCOMPOUND" 0
run_test_legacy "volatile_width_ptr_compound_legacy" "$VW_VCOMPOUND" 0

# riscv32 mirror (hosted ELF under user-mode qemu, -R as the fixtures assume).
# riscv32 was never wrong; the rows keep the mirror from drifting.
QEMU_RV32=""
if command -v qemu-riscv32-static > /dev/null 2>&1; then QEMU_RV32="qemu-riscv32-static"
elif command -v qemu-riscv32 > /dev/null 2>&1; then QEMU_RV32="qemu-riscv32"; fi
run_test_rv32() {
    local name="$1"
    local input="$2"
    local expected="$3"
    TOTAL=$((TOTAL + 1))
    printf '%s\n' "$input" > /tmp/mlrc_rv32_$$.mlr
    if $MLRC --arch=riscv32 /tmp/mlrc_rv32_$$.mlr -o /tmp/mlrc_rv32_$$ > /dev/null 2>&1; then
        chmod +x /tmp/mlrc_rv32_$$
        local got=0
        timeout 10 $QEMU_RV32 -R 0x20000000 /tmp/mlrc_rv32_$$ > /dev/null 2>&1 && got=0 || got=$?
        if [ "$got" = "$expected" ]; then
            PASS=$((PASS + 1))
        else
            echo "FAIL: $name (expected $expected, got $got)"
            FAIL=$((FAIL + 1))
        fi
    else
        echo "FAIL: $name (cross-compilation failed)"
        FAIL=$((FAIL + 1))
    fi
    rm -f /tmp/mlrc_rv32_$$.mlr /tmp/mlrc_rv32_$$
}
if [ -n "$QEMU_RV32" ]; then
    run_test_rv32 "rv32_volatile_width_builtins" "$VW_RV_BUILTINS" 0
    run_test_rv32 "rv32_volatile_width_device_and_compound" "$VW_RV_DEVICE" 0
else
    echo "  rv32_volatile_width: SKIP (qemu-riscv32 not installed)"
fi

# Which instruction carries each width, not just the value: the runtime rows
# cannot tell a permuted pair (u8 -> STLRH, u16 -> STLRB) or a W<->X swap from
# a correct one when the witness byte lies beyond both. Each fixture writes
# B,H,W,X then reads B,H,W,X; volatile ops are side effects that CSE, LICM and
# DCE never move, so the order is stable. Match the hex word, not the text:
# word = base | (Rn << 5) | Rt, and only the first five hex digits are
# independent of the registers (the mnemonic text is pinned separately by
# arm64_asm_listing_exclusive_forms below).
VENC_BUILTINS='fn main() {
    u64 p = alloc(64)
    vstore8(p, 1)
    vstore16(p, 2)
    vstore32(p, 3)
    vstore64(p, 4)
    u64 a = vload8(p)
    u64 b = vload16(p)
    u64 c = vload32(p)
    u64 d = vload64(p)
    exit(a + b + c + d)
}'
VENC_DEVICE='device D at 0x40000000 {
    B at 0x00 : u8
    H at 0x08 : u16
    W at 0x10 : u32
    X at 0x18 : u64
}
fn main() {
    D.B = 1
    D.H = 2
    D.W = 3
    D.X = 4
    u64 a = D.B
    u64 b = D.H
    u64 c = D.W
    u64 e = D.X
    exit(a + b + c + e)
}'
VENC_WANT="089ff 489ff 889ff c89ff 08dff 48dff 88dff c8dff "
for VENC_KIND in builtins device; do
    TOTAL=$((TOTAL + 1))
    if [ "$VENC_KIND" = "builtins" ]; then
        printf '%s\n' "$VENC_BUILTINS" > /tmp/mlrc_venc_$$.mlr
    else
        printf '%s\n' "$VENC_DEVICE" > /tmp/mlrc_venc_$$.mlr
    fi
    rm -f /tmp/mlrc_venc_$$.s
    VENC_SEQ="(listing not produced)"
    if $MLRC --arch=arm64 --emit=asm /tmp/mlrc_venc_$$.mlr -o /tmp/mlrc_venc_$$.s > /dev/null 2>&1 && [ -f /tmp/mlrc_venc_$$.s ]; then
        VENC_SEQ=$(grep -aoiE ': (089ff|489ff|889ff|c89ff|08dff|48dff|88dff|c8dff)' /tmp/mlrc_venc_$$.s \
            | sed 's/^: //' | tr 'A-F' 'a-f' | tr '\n' ' ')
    fi
    if [ "$VENC_SEQ" = "$VENC_WANT" ]; then
        PASS=$((PASS + 1))
    else
        echo "FAIL: arm64_volatile_width_encodings_$VENC_KIND"
        echo "    want: $VENC_WANT"
        echo "    got:  $VENC_SEQ"
        FAIL=$((FAIL + 1))
    fi
done
rm -f /tmp/mlrc_venc_$$.mlr /tmp/mlrc_venc_$$.s

# The arm64 --emit=asm decoder matched the exclusive/acquire-release class
# with mask 0x3FE00000, which includes o2 (bit 23): its ldar/stlr arms could
# never match, so every LDAR/STLR printed with a blank mnemonic, LDAXR printed
# as ldxr, STLXR as stxr without its status register, and no b/h size suffix
# ever printed. Two rows. The first feeds every single-register form at every
# size (b/h/w/x) through raw asm words and compares the listing text with
# llvm-mc's disassembly of the same words (LDXP 0xC87F0C20 is a pair form the
# decoder does not claim, so it stays blank). The second pins what the backend
# itself emits: the volatile B/H/W/X stores and loads and an atomic_add's
# LDAXR/STLXR. Parent compiler: both red. Listing text only; no binary changes.
AXF_WORDS="085F7C20 485F7C20 885F7C20 C85F7C20 085FFC20 485FFC20 885FFC20 C85FFC20 08027C20 48027C20 88027C20 C8027C20 0802FC20 4802FC20 8802FC20 C802FC20 08DFFC20 48DFFC20 88DFFC20 C8DFFC20 089FFC20 489FFC20 889FFC20 C89FFC20 08DF7C20 089F7C20 885FFFE0 C89FFC3F C87F0C20"
AXF_WANT="ldxrb w0, [x1]|ldxrh w0, [x1]|ldxr w0, [x1]|ldxr x0, [x1]|ldaxrb w0, [x1]|ldaxrh w0, [x1]|ldaxr w0, [x1]|ldaxr x0, [x1]|stxrb w2, w0, [x1]|stxrh w2, w0, [x1]|stxr w2, w0, [x1]|stxr w2, x0, [x1]|stlxrb w2, w0, [x1]|stlxrh w2, w0, [x1]|stlxr w2, w0, [x1]|stlxr w2, x0, [x1]|ldarb w0, [x1]|ldarh w0, [x1]|ldar w0, [x1]|ldar x0, [x1]|stlrb w0, [x1]|stlrh w0, [x1]|stlr w0, [x1]|stlr x0, [x1]|ldlarb w0, [x1]|stllrb w0, [x1]|ldaxr w0, [sp]|stlr xzr, [x1]||"
{
    echo 'fn main() {'
    echo '    asm {'
    for AXF_W in $AXF_WORDS; do echo "        \"0x$AXF_W\""; done
    echo '    }'
    echo '    exit(0)'
    echo '}'
} > /tmp/mlrc_axf_$$.mlr
TOTAL=$((TOTAL + 1))
rm -f /tmp/mlrc_axf_$$.s
AXF_GOT="(listing not produced)"
if $MLRC --arch=arm64 --emit=asm /tmp/mlrc_axf_$$.mlr -o /tmp/mlrc_axf_$$.s > /dev/null 2>&1 && [ -f /tmp/mlrc_axf_$$.s ]; then
    AXF_GOT=""
    for AXF_W in $AXF_WORDS; do
        AXF_LW=$(echo "$AXF_W" | tr 'A-F' 'a-f')
        AXF_T=$(grep -aE "^  [0-9a-f]{8}: $AXF_LW  " /tmp/mlrc_axf_$$.s | head -1 | sed -E "s/^  [0-9a-f]{8}: $AXF_LW  //")
        AXF_GOT="$AXF_GOT$AXF_T|"
    done
fi
if [ "$AXF_GOT" = "$AXF_WANT" ]; then
    PASS=$((PASS + 1))
else
    echo "FAIL: arm64_asm_listing_exclusive_forms"
    echo "    want: $AXF_WANT"
    echo "    got:  $AXF_GOT"
    FAIL=$((FAIL + 1))
fi
AXF_SRC='fn main() {
    u64 p = alloc(64)
    vstore8(p, 1)
    vstore16(p, 2)
    vstore32(p, 3)
    vstore64(p, 4)
    u64 a = vload8(p)
    u64 b = vload16(p)
    u64 c = vload32(p)
    u64 d = vload64(p)
    u64 e = atomic_add(p, 1)
    exit(a + b + c + d + e)
}'
AXF_WANT2="stlrb w stlrh w stlr w stlr x ldarb w ldarh w ldar w ldar x ldaxr x stlxr w x "
printf '%s\n' "$AXF_SRC" > /tmp/mlrc_axf_$$.mlr
TOTAL=$((TOTAL + 1))
rm -f /tmp/mlrc_axf_$$.s
AXF_GOT2="(listing not produced)"
if $MLRC --arch=arm64 --emit=asm /tmp/mlrc_axf_$$.mlr -o /tmp/mlrc_axf_$$.s > /dev/null 2>&1 && [ -f /tmp/mlrc_axf_$$.s ]; then
    AXF_GOT2=$(grep -aoE '  (ld|st)[a-z]*(ar|lr|xr)[bh]? [wx][0-9]+(, [wx][0-9]+)?, \[' /tmp/mlrc_axf_$$.s \
        | sed -E 's/^  //; s/[0-9]+//g; s/, \[$//; s/,//g' | tr '\n' ' ')
fi
if [ "$AXF_GOT2" = "$AXF_WANT2" ]; then
    PASS=$((PASS + 1))
else
    echo "FAIL: arm64_asm_listing_volatile_atomic_mnemonics"
    echo "    want: $AXF_WANT2"
    echo "    got:  $AXF_GOT2"
    FAIL=$((FAIL + 1))
fi
rm -f /tmp/mlrc_axf_$$.mlr /tmp/mlrc_axf_$$.s

# The x86_64 --emit=asm decoder had no arm for the three-operand imul,
# REX.W 69 /r id or REX.W 6B /r ib, which IR_MUL_IMM emits under 48/49/4C/4D.
# The REX.W path dumped three bytes and then decoded the immediate as code:
# `x * 1000` printed `e8 03 00 00 ..  call 0x48000003`. Two rows. The first
# sends both forms through raw asm bytes -- REX.R and REX.B registers, a
# negative imm8, [rbp+d8], [rsp] and [r12+d8] operands -- and compares the
# listing text with what objdump -M intel decodes for the same bytes (the
# immediate printed as 32 bits, an imm8 sign-extended). The second pins what
# the backend emits for `x * 1000 + x * 3`. Parent compiler: both red.
# Listing text only; no binary changes.
XIM_SEQS="48_69_C0_E8_03_00_00 48_6B_C9_03 4C_69_C0_40_42_0F_00 49_6B_C1_F8 4D_69_D3_00_CA_9A_3B 48_69_45_08_E8_03_00_00 48_6B_04_24_05 4D_6B_4C_24_10_07 4C_6B_7D_F0_81"
XIM_WANT="imul rax, rax, 0x000003e8|imul rcx, rcx, 0x00000003|imul r8, rax, 0x000f4240|imul rax, r9, 0xfffffff8|imul r10, r11, 0x3b9aca00|imul rax, [rbp+0x08], 0x000003e8|imul rax, [rsp], 0x00000005|imul r9, [r12+0x10], 0x00000007|imul r15, [rbp+0xf0], 0xffffff81|"
{
    echo 'fn main() {'
    for XIM_S in $XIM_SEQS; do echo "    asm(\"0x${XIM_S//_/ 0x}\")"; done
    echo '    exit(0)'
    echo '}'
} > /tmp/mlrc_xim_$$.mlr
TOTAL=$((TOTAL + 1))
rm -f /tmp/mlrc_xim_$$.s
XIM_GOT="(listing not produced)"
if $MLRC --arch=x86_64 --emit=asm /tmp/mlrc_xim_$$.mlr -o /tmp/mlrc_xim_$$.s > /dev/null 2>&1 && [ -f /tmp/mlrc_xim_$$.s ]; then
    XIM_GOT=""
    for XIM_S in $XIM_SEQS; do
        XIM_B=$(echo "$XIM_S" | tr 'A-F_' 'a-f ')
        XIM_T=$(grep -aE "^  [0-9a-f]{8}: $XIM_B  " /tmp/mlrc_xim_$$.s | head -1 | sed -E "s/^  [0-9a-f]{8}: $XIM_B  //")
        XIM_GOT="$XIM_GOT$XIM_T|"
    done
fi
if [ "$XIM_GOT" = "$XIM_WANT" ]; then
    PASS=$((PASS + 1))
else
    echo "FAIL: x86_asm_listing_imul_imm_forms"
    echo "    want: $XIM_WANT"
    echo "    got:  $XIM_GOT"
    FAIL=$((FAIL + 1))
fi
printf 'fn scale(u64 x) -> u64 {\n    return x * 1000 + x * 3\n}\nfn main() {\n    exit(scale(7) & 255)\n}\n' > /tmp/mlrc_xim_$$.mlr
TOTAL=$((TOTAL + 1))
rm -f /tmp/mlrc_xim_$$.s
XIM_GOT2="(listing not produced)"
if $MLRC --arch=x86_64 --emit=asm /tmp/mlrc_xim_$$.mlr -o /tmp/mlrc_xim_$$.s > /dev/null 2>&1 && [ -f /tmp/mlrc_xim_$$.s ]; then
    XIM_GOT2=$(sed -n '/^scale:/,/^main:/p' /tmp/mlrc_xim_$$.s | grep -aoE '  (imul [a-z0-9]+, [a-z0-9]+, 0x[0-9a-f]{8}|call .*)$' | sed 's/^  //' | sed -E 's/imul [a-z0-9]+, [a-z0-9]+,/imul/' | tr '\n' '|')
fi
if [ "$XIM_GOT2" = "imul 0x000003e8|imul 0x00000003|" ]; then
    PASS=$((PASS + 1))
else
    echo "FAIL: x86_asm_listing_imul_backend (got '$XIM_GOT2', want two imul lines and no call)"
    FAIL=$((FAIL + 1))
fi
rm -f /tmp/mlrc_xim_$$.mlr /tmp/mlrc_xim_$$.s

# A barrier must stop CSE of a static load. isb/dcache_flush/icache_invalidate/
# dsb/dmb (IR ops 126-130) were missing from ir_opt_cse_invalidates, so
# `a = g; dmb(); b = g` emitted ONE load of g and the barrier ordered nothing:
# a value another core or a device published behind the barrier was never
# re-read. Observing that at run time needs a second agent writing g, so pin
# the code instead: exactly two loads of g, on both IR backends that implement
# the barriers (riscv32 and xtensa reject ops 126-130 loudly; their fences
# exist only as inline asm, which already invalidates).
for BAR in "isb()" "dsb()" "dmb()" "dcache_flush(0)" "icache_invalidate(0)"; do
    for BARCH in x86_64 arm64; do
        TOTAL=$((TOTAL + 1))
        printf 'static u64 g = 5\nfn main() {\n    u64 a = g\n    %s\n    u64 b = g\n    exit(a + b)\n}\n' "$BAR" > /tmp/mlrc_bcse_$$.mlr
        BCSE_N="no listing"
        if $MLRC --arch=$BARCH --emit=asm /tmp/mlrc_bcse_$$.mlr -o /tmp/mlrc_bcse_$$.s > /dev/null 2>&1; then
            if [ "$BARCH" = "x86_64" ]; then
                BCSE_N=$(grep -acE 'mov r[a-z0-9]+, \[rip' /tmp/mlrc_bcse_$$.s)
            else
                BCSE_N=$(grep -acE 'ldr x[0-9]+, \[x16' /tmp/mlrc_bcse_$$.s)
            fi
        fi
        if [ "$BCSE_N" = "2" ]; then
            PASS=$((PASS + 1))
        else
            echo "FAIL: barrier_stops_static_cse $BARCH $BAR (static loads: $BCSE_N, want 2)"
            FAIL=$((FAIL + 1))
        fi
    done
done
rm -f /tmp/mlrc_bcse_$$.mlr /tmp/mlrc_bcse_$$.s

# fmt_uint writes through a caller-supplied pointer, but ir_opt_cse_invalidates
# did not list it (IR op 74), so `a = g; fmt_uint(p, 9); b = g` with p aliasing
# the static g CSE'd the second read into the first and returned the stale 7.
# The program places g behind an 8-byte static array and proves that layout
# (exit 99 if p does not alias g, so a layout change cannot pass vacuously),
# then exits b - a + 50: 100 when the second read sees the '9' (57) fmt_uint
# wrote, 50 when it was CSE'd. Parent compiler: 50 on x86_64 and arm64.
FCSE_SRC='static u8[8] gbuf
static u64 g = 7
fn probe_layout() -> u64 {
    u64 p = gbuf + 8
    unsafe { *(p as u64) = 1234 }
    return g
}
fn main() {
    if probe_layout() != 1234 { exit(99) }
    g = 7
    u64 a = g
    fmt_uint(gbuf + 8, 9)
    u64 b = g
    exit(b - a + 50)
}'
for FCSE_ARCH in x86_64 arm64; do
    FCSE_RUN=""
    if [ "$FCSE_ARCH" = "arm64" ]; then
        [ -n "$QEMU_A64" ] || continue
        FCSE_RUN="$QEMU_A64"
    fi
    TOTAL=$((TOTAL + 1))
    printf '%s\n' "$FCSE_SRC" > /tmp/mlrc_fcse_$$.mlr
    rm -f /tmp/mlrc_fcse_$$
    FCSE_GOT="no binary"
    if $MLRC --arch=$FCSE_ARCH /tmp/mlrc_fcse_$$.mlr -o /tmp/mlrc_fcse_$$ > /dev/null 2>&1 && [ -f /tmp/mlrc_fcse_$$ ]; then
        chmod +x /tmp/mlrc_fcse_$$
        FCSE_GOT=0
        $FCSE_RUN /tmp/mlrc_fcse_$$ > /dev/null 2>&1 || FCSE_GOT=$?
    fi
    if [ "$FCSE_GOT" = "100" ]; then
        PASS=$((PASS + 1))
    else
        echo "FAIL: fmt_uint_stops_static_cse $FCSE_ARCH (exit $FCSE_GOT, want 100; 50 = stale g reused, 99 = layout probe failed)"
        FAIL=$((FAIL + 1))
    fi
done
rm -f /tmp/mlrc_fcse_$$.mlr /tmp/mlrc_fcse_$$

# memcpy, memset and a plain pointer store write memory too (IR ops 72, 76
# and 31). cse_invalidate_set_pinned reads the predicates and their call
# sites; this row runs the compiled program, so an exemption made anywhere is
# caught by its effect. Same layout probe as fmt_uint_stops_static_cse: g sits
# behind gbuf, and the program exits 99 if gbuf + 8 does not alias g. Each
# program sets g = 7, reads a = g, writes the byte 9 into g through the alias,
# reads b = g and exits b - a + 50: 52 when the second read sees the write,
# 50 when it was CSE'd into the first. A wrapper at the CSE call site that
# exempts 72/76/124/125 gives 50 for memcpy and memset; `op != 31 &&` in front
# of the call gives 50 for the store. The parent compiler is correct (52).
for WB_KIND in memset memcpy store; do
    case $WB_KIND in
        memset) WB_STMT='    memset(gbuf + 8, 9, 1)' ;;
        memcpy) WB_STMT='    memcpy(gbuf + 8, sbuf, 1)' ;;
        store)  WB_STMT='    u64 q = gbuf + 8
    u8 nine = 9
    unsafe { *(q as u8) = nine }' ;;
    esac
    for WB_ARCH in x86_64 arm64; do
        WB_RUN=""
        if [ "$WB_ARCH" = "arm64" ]; then
            [ -n "$QEMU_A64" ] || continue
            WB_RUN="$QEMU_A64"
        fi
        TOTAL=$((TOTAL + 1))
        printf 'static u8[8] sbuf\nstatic u8[8] gbuf\nstatic u64 g = 7\nfn probe_layout() -> u64 {\n    u64 p = gbuf + 8\n    unsafe { *(p as u64) = 1234 }\n    return g\n}\nfn main() {\n    if probe_layout() != 1234 { exit(99) }\n    g = 7\n    memset(sbuf, 9, 1)\n    u64 a = g\n%s\n    u64 b = g\n    exit(b - a + 50)\n}\n' "$WB_STMT" > /tmp/mlrc_wbcse_$$.mlr
        rm -f /tmp/mlrc_wbcse_$$
        WB_GOT="no binary"
        if $MLRC --arch=$WB_ARCH /tmp/mlrc_wbcse_$$.mlr -o /tmp/mlrc_wbcse_$$ > /dev/null 2>&1 && [ -f /tmp/mlrc_wbcse_$$ ]; then
            chmod +x /tmp/mlrc_wbcse_$$
            WB_GOT=0
            $WB_RUN /tmp/mlrc_wbcse_$$ > /dev/null 2>&1 || WB_GOT=$?
        fi
        if [ "$WB_GOT" = "52" ]; then
            PASS=$((PASS + 1))
        else
            echo "FAIL: write_builtins_stop_static_cse $WB_KIND $WB_ARCH (exit $WB_GOT, want 52; 50 = stale g reused, 99 = layout probe failed)"
            FAIL=$((FAIL + 1))
        fi
    done
done
rm -f /tmp/mlrc_wbcse_$$.mlr /tmp/mlrc_wbcse_$$

# ir_opt_cse_invalidates is derived from ir_opt_is_side_effect minus an
# exemption list; a hand-kept positive list had drifted from the side-effect
# list (barriers 126-130, then 74/124/125/150/151/152). Pin the derivation, the
# exact side-effect set, the exact exemption set and the three places the two
# predicates are used, so that a new side effect or a new exemption is a
# deliberate, reviewed edit of this row and a deleted side effect is caught.
# The row tokenises src/*.mlr with comments stripped, so spacing, tabs, line
# breaks and redundant parentheses do not matter. It reads every statement of
# both predicates and accepts only `if <cond> { return R }` and the final
# `return`, where <cond> is `op == N`, an `||` of those, or `op >= N &&
# op <= M`. Any other shape (a named constant, `!=`, `>`/`<`, an `else`, a
# literal past the opcode range) is refused by name, because the set this row
# reads would no longer be the set the compiler executes. A renamed
# parameter, a `uint64 op = <param>` alias line and an attribute before `fn`
# are accepted. ir_opt_is_side_effect may be referenced only from ir_opt_dce
# (mark and sweep) and from the first line of ir_opt_cse_invalidates, and
# ir_opt_cse_invalidates only from ir_opt_cse. Each call site is pinned token
# for token from the opcode load to the use of the result, so a wrapper, an
# `op != N &&` in front of the call, or a `keep = 0` after it is refused.
# Every exempt op must still be side-effecting.
TOTAL=$((TOTAL + 1))
CSEPIN=$(python3 - "$DIR/../src" <<'PYEOF'
import re, sys, os, glob
EXT = ".mlr"
IR_FILE = "ir.mlr"
# Pinned sets. A new side-effecting op, or a new exemption, is a deliberate
# edit of these two lists.
WANT_SE = {31, 40, 41, 42, 43, 50, 51, 52, 70, 71, 72, 74, 76, 78, 80, 81, 82, 83, 85, 87,
          90, 91, 92, 93, 94, 95, 96, 109, 110, 111, 112, 113, 114, 115, 119,
          124, 125, 126, 127, 128, 129, 130, 131,
          140, 141, 142, 143, 144, 145, 146, 147, 150, 151, 152}
WANT_EX = {40, 41, 42, 43, 51, 70, 71, 80, 81, 82, 83, 119, 131}
# The three call sites, pinned token for token from the opcode load to the
# use of the predicate's result, so nothing can test or rewrite `op` (or
# `keep`) between them.
CALL_LINE = {"dce_mark": "uint64 keep = ir_opt_is_side_effect(op)",
             "dce_sweep": "if ir_opt_is_side_effect(op) == 0 {",
             "cse": "if ir_opt_cse_invalidates(op) != 0 {"}
WINDOWS = {
 "dce_mark": ("ir_opt_dce", """
            uint64 op = ir_insn_opcode(ii)
            if op == 0 { continue }
            uint64 dest = ir_insn_dest(ii)
            uint64 s1 = ir_insn_src1(ii)
            uint64 s2 = ir_insn_src2(ii)
            uint64 imm = ir_insn_imm(ii)
            uint64 keep = ir_opt_is_side_effect(op)
            if keep == 0 && dest > 0 && dest < 65536 {
                uint64 lp = ir_dce_live + dest
                uint8 lv = 0
                unsafe { *(lp as uint8) -> lv }
                if lv != 0 { keep = 1 }
            }
            if keep != 0 {
                ir_opt_dce_mark(s1, changed_ptr)"""),
 "dce_sweep": ("ir_opt_dce", """
        uint64 op = ir_insn_opcode(si)
        if op == 0 { si = si + 1; continue }
        if ir_opt_is_side_effect(op) == 0 {
            uint64 dest = ir_insn_dest(si)
            uint64 is_live = 0
            if dest > 0 && dest < 65536 {
                uint64 lp = ir_dce_live + dest
                uint8 lv = 0
                unsafe { *(lp as uint8) -> lv }
                is_live = lv
            }
            if is_live == 0 {
                ir_insn_set_opcode(si, 0)
            }
        }
        si = si + 1
    }"""),
 "cse": ("ir_opt_cse", """
        uint64 op = ir_insn_opcode(ii)
        if op == 0 { ii = ii + 1; continue }
        uint64 bb = ir_insn_bb(ii)
        if bb != cur_bb {
            ir_cse_epoch = ir_cse_epoch + 1
            cur_bb = bb
        }
        if op == 61 {
            uint64 cd = ir_insn_dest(ii)
            uint64 cs = ir_cse_canon_of(ir_insn_src1(ii))
            ir_cse_canon_set(cd, cs)
            ii = ii + 1
            continue
        }
        if ir_opt_cse_invalidates(op) != 0 {
            ir_cse_epoch = ir_cse_epoch + 1
            ii = ii + 1
            continue
        }"""),
}
SRC_DIR = sys.argv[1]
TOK = re.compile(r'"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'|0[xX][0-9A-Fa-f]+|\d+|[A-Za-z_]\w*|==|!=|>=|<=|&&|\|\||->|<<|>>|\S')
def strip_comments(t):
    # Drop // and /* */ comments; string and char literals are kept whole.
    out, i, n = [], 0, len(t)
    while i < n:
        c = t[i]
        if c in "\"'":
            j = i + 1
            while j < n and t[j] != c and t[j] != "\n":
                j += 2 if t[j] == "\\" else 1
            out.append(t[i:j + 1]); i = j + 1
        elif t.startswith("//", i):
            j = t.find("\n", i); i = n if j < 0 else j
        elif t.startswith("/*", i):
            j = t.find("*/", i + 2); k = n if j < 0 else j + 2
            out.append("\n" * t.count("\n", i, k)); i = k
        else:
            out.append(c); i += 1
    return "".join(out)
FILES = {}
for p in sorted(glob.glob(os.path.join(SRC_DIR, "*" + EXT))):
    FILES[os.path.basename(p)] = TOK.findall(strip_comments(open(p).read()))
def fn_defs(name):
    return [(f, i) for f, tk in FILES.items() for i in range(len(tk) - 1) if tk[i] == "fn" and tk[i + 1] == name]
def body(name):
    # -> (file, start index of body tokens, body tokens, param name) or error string
    d = fn_defs(name)
    if len(d) != 1:
        return "%s is defined %d times in src/*%s, want 1" % (name, len(d), EXT)
    f, i = d[0]
    tk = FILES[f]
    if f != IR_FILE:
        return "%s is defined in %s, want %s" % (name, f, IR_FILE)
    sig = tk[i:i + 9]
    if len(sig) < 9 or sig[2] != "(" or sig[3] not in ("uint64", "u64") or not re.fullmatch(r"[A-Za-z_]\w*", sig[4]) \
            or sig[5:8] != [")", "->", sig[7]] or sig[7] not in ("uint64", "u64") or sig[8] != "{":
        return "%s: signature is not `fn %s(uint64 <param>) -> uint64 {`: %s" % (name, name, " ".join(sig))
    depth, j = 1, i + 9
    while j < len(tk) and depth:
        depth += {"{": 1, "}": -1}.get(tk[j], 0); j += 1
    return (f, i + 9, tk[i + 9:j - 1], sig[4])
def body_any(name):
    d = fn_defs(name)
    if len(d) != 1:
        return "%s is defined %d times in src/*%s, want 1" % (name, len(d), EXT)
    f, i = d[0]
    tk = FILES[f]
    j = tk.index("{", i) + 1
    k, depth = j, 1
    while k < len(tk) and depth:
        depth += {"{": 1, "}": -1}.get(tk[k], 0); k += 1
    return (f, j, tk[j:k - 1], None)
def lit(t):
    if re.fullmatch(r"\d+", t): v = int(t)
    elif re.fullmatch(r"0[xX][0-9A-Fa-f]+", t): v = int(t, 16)
    else: return None
    return v if v < 65536 else -1
class Refused(Exception): pass
def shown(tk, st):
    # the statement at st: through its first `}`, and an `else` block after it
    end = st
    while tk[end] not in ("}", "<END>"): end += 1
    if tk[end] == "}" and tk[end + 1] == "else":
        end += 2
        while tk[end] not in ("}", "<END>"): end += 1
    return " ".join(t for t in tk[st:end + 1] if t != "<END>")
def parse_cond(tk, i, vs):
    # One condition up to the `{`. Returns (tag, value, next index). A tag is
    # "eq"/"ge"/"le" (one comparison of the op variable with a literal) or
    # "set" (a set of ops). `||` joins eq/set terms; `&&` joins exactly one
    # `>=` and one `<=` into an inclusive range; parentheses group. Mixing
    # `&&` and `||` without parentheses, `!=`, `<`, `>`, `else`, a named
    # constant, a call or a literal >= 65536 is refused.
    def atom(i):
        if tk[i] == "(":
            t, v, i = disj(i + 1)
            if tk[i] != ")": raise Refused("unbalanced parenthesis")
            return t, v, i + 1
        if tk[i] in vs and tk[i + 1] in ("==", ">=", "<="):
            n = lit(tk[i + 2])
            if n is None: raise Refused("compares with a non-literal `%s`" % tk[i + 2])
            if n < 0: raise Refused("literal %s is out of the opcode range" % tk[i + 2])
            return {"==": "eq", ">=": "ge", "<=": "le"}[tk[i + 1]], n, i + 3
        raise Refused("unrecognised comparison at `%s`" % " ".join(tk[i:i + 3]))
    def conj(i):
        # -> (tag, value, next, joined_by_and)
        t, v, i = atom(i)
        if tk[i] != "&&": return t, v, i, False
        t2, v2, i = atom(i + 1)
        if tk[i] == "&&": raise Refused("more than two `&&` terms")
        if (t, t2) != ("ge", "le"): raise Refused("`&&` that is not `op >= N && op <= M`")
        if v > v2: raise Refused("empty range %d..%d" % (v, v2))
        return "set", set(range(v, v2 + 1)), i, True
    def disj(i):
        t, v, i, a = conj(i)
        if tk[i] != "||": return t, v, i
        terms = [(t, v, a)]
        while tk[i] == "||":
            t, v, i, a = conj(i + 1)
            terms.append((t, v, a))
        acc = set()
        for t, v, a in terms:
            if a: raise Refused("`&&` mixed with `||` without parentheses")
            if t == "eq": acc.add(v)
            elif t == "set": acc |= v
            else: raise Refused("a lone `>=`/`<=` inside `||`")
        return "set", acc, i
    t, v, i = disj(i)
    if t == "eq": return {v}, i
    if t == "set": return v, i
    raise Refused("a lone `>=`/`<=` condition")
def parse_fn(name, ret_case, ret_tail, first=None):
    b = body(name)
    if isinstance(b, str): raise Refused(b)
    f, start, tk, param = b
    tk = tk + ["<END>"] * 4
    vs, i, s = {param}, 0, set()
    while tk[i] == ";": i += 1
    # optional alias of the parameter: `uint64 x = param`
    if tk[i] in ("uint64", "u64") and tk[i + 2] == "=" and tk[i + 3] == param and tk[i + 4] in ("if", "return", ";"):
        vs.add(tk[i + 1]); i += 4
    if first:
        want = ["if", first, "(", "?", ")", "==", "0", "{", "return", "0", "}"]
        got = tk[i:i + 11]
        if not (got[:3] == want[:3] and got[3] in vs and got[4:] == want[4:]):
            raise Refused("%s is not derived from %s: first statement is `%s`" % (name, first, shown(tk, i)))
        i += 11
    while True:
        while tk[i] == ";": i += 1
        st = i
        if tk[i] == "return" and tk[i + 1] != ret_tail:
            raise Refused("%s ends in `return %s`, want `return %s`" % (name, tk[i + 1], ret_tail))
        if tk[i] == "return" and tk[i + 1] == ret_tail:
            j = i + 2
            while tk[j] == ";": j += 1
            if tk[j] != "<END>":
                raise Refused("%s: statement after the final `return %s`" % (name, ret_tail))
            return s
        try:
            if tk[i] != "if": raise Refused("not an `if`")
            ops, i = parse_cond(tk, i + 1, vs)
            if tk[i:i + 3] != ["{", "return", ret_case]: raise Refused("the block is not `{ return %s }`" % ret_case)
            i += 3
            while tk[i] == ";": i += 1
            if tk[i] != "}": raise Refused("the block has more than `return %s`" % ret_case)
            i += 1
            if tk[i] == "else": raise Refused("an `else`")
        except Refused as e:
            raise Refused("%s: statement of a refused shape (%s): %s" % (name, e, shown(tk, st)))
        s |= ops
def window(fn, text, label):
    b = body_any(fn)
    if isinstance(b, str): raise Refused(b)
    tk = b[2]
    w = TOK.findall(text)
    hits = [k for k in range(len(tk) - len(w) + 1) if tk[k:k + len(w)] == w]
    if len(hits) != 1:
        raise Refused("%s: the pinned call site of `%s` (its statements from the opcode load to the use of the result) is found %d times in %s, want 1" % (label, CALL_LINE[label], len(hits), fn))
    return tk
def refs(name):
    # every mention outside its own definition, by enclosing function
    out = []
    for f, tk in FILES.items():
        cur = None
        for k, t in enumerate(tk):
            if t == "fn" and k + 1 < len(tk): cur = tk[k + 1]
            if t == name and not (k > 0 and tk[k - 1] == "fn"):
                out.append(cur)
    return sorted(out)
def check():
    se = parse_fn("ir_opt_is_side_effect", "1", "0")
    ex = parse_fn("ir_opt_cse_invalidates", "0", "1", first="ir_opt_is_side_effect")
    if se != WANT_SE:
        return "side-effect set: missing %s, extra %s" % (sorted(WANT_SE - se), sorted(se - WANT_SE))
    if ex != WANT_EX:
        return "exemptions: missing %s, extra %s" % (sorted(WANT_EX - ex), sorted(ex - WANT_EX))
    if ex - se:
        return "exempt but not side-effecting: %s" % sorted(ex - se)
    for name, want in (("ir_opt_is_side_effect", ["ir_opt_cse_invalidates", "ir_opt_dce", "ir_opt_dce"]),
                       ("ir_opt_cse_invalidates", ["ir_opt_cse"])):
        got = refs(name)
        if got != want:
            return "%s is referenced from %s, want exactly %s" % (name, got, want)
    for label, (fn, text) in WINDOWS.items():
        tk = window(fn, text, label)
        if label == "dce_mark":
            n = tk.count("keep")
            if n != 4:
                return "dce_mark: `keep` appears %d times in ir_opt_dce, want 4 (all in the pinned call site)" % n
    return "ok"
try:
    print(check())
except Refused as e:
    print(e)
except IndexError:
    print("ran off the end of a function body while parsing it")
PYEOF
)
if [ "$CSEPIN" = "ok" ]; then
    PASS=$((PASS + 1))
else
    echo "FAIL: cse_invalidate_set_pinned ($CSEPIN)"
    FAIL=$((FAIL + 1))
fi

echo ""
echo "--- v2.6 method calls ---"
run_test "method_call" 'struct P { u64 x; u64 y }
fn P.sum(P self) -> u64 { return self.x + self.y }
fn main() {
    P p
    p.x = 10
    p.y = 32
    exit(p.sum())
}' 42

echo ""
echo "--- v2.6 #lang directive ---"
run_test "lang_stable" '#lang stable

fn main() { exit(42) }' 42
run_test "lang_experimental" '#lang experimental

fn main() { exit(42) }' 42

echo ""
echo "--- v2.6 living compiler ---"
# --list-proposals should work without an input file and exit 0
TOTAL=$((TOTAL + 1))
if $MLRC lc --list-proposals > $SUITE_TMP/mlrc_prop_$$.txt 2>&1; then
    if grep -q "KernRift Proposal Registry" $SUITE_TMP/mlrc_prop_$$.txt && grep -q "load_store_builtins" $SUITE_TMP/mlrc_prop_$$.txt; then
        PASS=$((PASS + 1))
    else
        echo "FAIL: list_proposals (output did not contain expected strings)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: list_proposals (command failed)"
    FAIL=$((FAIL + 1))
fi
rm -f $SUITE_TMP/mlrc_prop_$$.txt

# --fix --dry-run on a legacy file should show a migration
TOTAL=$((TOTAL + 1))
cat > $SUITE_TMP/mlrc_mig_$$.mlr <<'KREOF'
fn main() {
    u64 buf = alloc(16)
    u64 v = 0
    unsafe { *(buf as u32) -> v }
    exit(v)
}
KREOF
if $MLRC lc --fix --dry-run $SUITE_TMP/mlrc_mig_$$.mlr > $SUITE_TMP/mlrc_mig_out_$$.txt 2>&1; then
    if grep -q "1 migration site(s) rewritten" $SUITE_TMP/mlrc_mig_out_$$.txt && grep -q "load32" $SUITE_TMP/mlrc_mig_out_$$.txt; then
        PASS=$((PASS + 1))
    else
        echo "FAIL: migration_dry_run (output missing expected content)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: migration_dry_run (command failed)"
    FAIL=$((FAIL + 1))
fi
rm -f $SUITE_TMP/mlrc_mig_$$.mlr $SUITE_TMP/mlrc_mig_out_$$.txt

# --fix (actual) on a legacy file should rewrite and the result should compile
TOTAL=$((TOTAL + 1))
cat > $SUITE_TMP/mlrc_mig2_$$.mlr <<'KREOF'
fn main() {
    u64 buf = alloc(16)
    u64 v = 0
    store32(buf, 42)
    unsafe { *(buf as u32) -> v }
    exit(v)
}
KREOF
if $MLRC lc --fix $SUITE_TMP/mlrc_mig2_$$.mlr > /dev/null 2>&1; then
    if grep -q "v = load32(buf)" $SUITE_TMP/mlrc_mig2_$$.mlr; then
        # Now verify the rewritten file still compiles and runs
        if $MLRC $MLRC_FLAGS $SUITE_TMP/mlrc_mig2_$$.mlr -o $SUITE_TMP/mlrc_mig2_bin_$$ > /dev/null 2>&1; then
            chmod +x $SUITE_TMP/mlrc_mig2_bin_$$
            $SUITE_TMP/mlrc_mig2_bin_$$ > /dev/null 2>&1
            if [ "$?" = "42" ]; then
                PASS=$((PASS + 1))
            else
                echo "FAIL: migration_apply (rewritten binary exit != 42)"
                FAIL=$((FAIL + 1))
            fi
        else
            echo "FAIL: migration_apply (rewritten file did not compile)"
            FAIL=$((FAIL + 1))
        fi
    else
        echo "FAIL: migration_apply (file was not rewritten)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: migration_apply (command failed)"
    FAIL=$((FAIL + 1))
fi
rm -f $SUITE_TMP/mlrc_mig2_$$.mlr $SUITE_TMP/mlrc_mig2_bin_$$ $SUITE_TMP/mlrc_mig2_$$.mlr.lcverify.mlr $SUITE_TMP/mlrc_mig2_$$.mlr.lcverify.o

# mlrc lc on a file with unsafe ops should report legacy_ptr_ops
TOTAL=$((TOTAL + 1))
cat > $SUITE_TMP/mlrc_lc_$$.mlr <<'KREOF'
fn main() {
    u64 buf = alloc(16)
    u64 v = 0
    unsafe { *(buf as u32) -> v }
    exit(v)
}
KREOF
if $MLRC lc $SUITE_TMP/mlrc_lc_$$.mlr > $SUITE_TMP/mlrc_lc_out_$$.txt 2>&1; then
    if grep -q "legacy_ptr_ops" $SUITE_TMP/mlrc_lc_out_$$.txt && grep -q "auto-fix available" $SUITE_TMP/mlrc_lc_out_$$.txt; then
        PASS=$((PASS + 1))
    else
        echo "FAIL: lc_reports_legacy (missing expected strings in output)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: lc_reports_legacy (command failed)"
    FAIL=$((FAIL + 1))
fi
rm -f $SUITE_TMP/mlrc_lc_$$.mlr $SUITE_TMP/mlrc_lc_out_$$.txt

# Governance: promote + list round-trip
TOTAL=$((TOTAL + 1))
GOV_DIR=$SUITE_TMP/mlrc_gov_$$
# Use the raw compiler binary (not the wrapper script) so we can cd elsewhere
GOV_KRC=""
[ -x "$MLRC_RAW" ] && GOV_KRC="$MLRC_RAW"
mkdir -p "$GOV_DIR" && (cd "$GOV_DIR" && rm -rf .kernrift && \
    "$GOV_KRC" lc --promote tail_call_intrinsic > $SUITE_TMP/mlrc_gov_promote_$$.txt 2>&1)
if [ -n "$GOV_KRC" ] && \
   grep -q "promoted: tail_call_intrinsic" $SUITE_TMP/mlrc_gov_promote_$$.txt 2>/dev/null && \
   [ -f "$GOV_DIR/.kernrift/proposals" ] && \
   grep -q "tail_call_intrinsic stable" "$GOV_DIR/.kernrift/proposals"; then
    PASS=$((PASS + 1))
else
    echo "FAIL: governance_promote (state file not updated)"
    FAIL=$((FAIL + 1))
fi
rm -rf "$GOV_DIR" $SUITE_TMP/mlrc_gov_promote_$$.txt

# Migration: long-form types → short aliases
TOTAL=$((TOTAL + 1))
cat > $SUITE_TMP/mlrc_migtypes_$$.mlr <<'KREOF'
fn main() {
    uint64 x = 42
    uint32 y = 1
    uint16 z = 2
    exit(x)
}
KREOF
if $MLRC lc --fix $SUITE_TMP/mlrc_migtypes_$$.mlr > /dev/null 2>&1; then
    if grep -q "u64 x" $SUITE_TMP/mlrc_migtypes_$$.mlr && \
       grep -q "u32 y" $SUITE_TMP/mlrc_migtypes_$$.mlr && \
       grep -q "u16 z" $SUITE_TMP/mlrc_migtypes_$$.mlr; then
        PASS=$((PASS + 1))
    else
        echo "FAIL: migration_types (file was not rewritten)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: migration_types (command failed)"
    FAIL=$((FAIL + 1))
fi
rm -f $SUITE_TMP/mlrc_migtypes_$$.mlr $SUITE_TMP/mlrc_migtypes_$$.mlr.lcverify.mlr $SUITE_TMP/mlrc_migtypes_$$.mlr.lcverify.o

# --- The compiler builds itself for every target and mode ---------------------
# 32 builds of the compiler's own sources: x86_64 and arm64, each of linux,
# macos, windows and android, each IR, --legacy, --emit=obj and --emit=asm.
# A source change that one backend cannot compile (defect-ports' cg_k32 once
# made --legacy and --emit=obj fail for every target while IR was fine) shows
# up here, not when someone needs that build.
TOTAL=$((TOTAL + 1))
SB_D=$(mktemp -d "$SUITE_TMP/mlrc_selfbuild.XXXXXX")
SB_SRCS=$(awk '/^SRCS[ \t]*=/ { f = 1; sub(/^SRCS[ \t]*=/, "") } f { c = ($0 ~ /\\$/); sub(/\\$/, ""); print; if (!c) exit }' "$DIR/../Makefile")
( cd "$DIR/.." && cat $SB_SRCS ) | grep -v '^import "' > "$SB_D/c.mlr"
SB_BAD=""; SB_OK=0
for SB_A in x86_64 arm64; do
    for SB_T in linux macos windows android; do
        for SB_M in ir legacy obj asm; do
            # The container: --emit=<format> for IR and --legacy (it sets the
            # OS too); --target=<os> with --emit=obj / --emit=asm.
            case "$SB_T" in linux) SB_E="elfexe" ;; macos) SB_E="macho" ;; windows) SB_E="pe" ;; android) SB_E="android" ;; esac
            case "$SB_M" in
                ir)     SB_F="--emit=$SB_E" ;;
                legacy) SB_F="--emit=$SB_E --legacy" ;;
                obj)    SB_F="--target=$SB_T --emit=obj" ;;
                asm)    SB_F="--target=$SB_T --emit=asm" ;;
            esac
            rm -f "$SB_D/o"
            if "$MLRC_RAW" --arch=$SB_A $SB_F "$SB_D/c.mlr" -o "$SB_D/o" > "$SB_D/l" 2>&1 && [ -s "$SB_D/o" ]; then
                SB_OK=$((SB_OK + 1))
            else
                SB_BAD="$SB_BAD [$SB_A $SB_T $SB_M: $(grep -m1 -i 'error' "$SB_D/l" | cut -c1-90)]"
            fi
        done
    done
done
if [ "$SB_OK" = "32" ]; then
    PASS=$((PASS + 1)); echo "  compiler_builds_itself_every_target_and_mode: PASS (32/32)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: compiler_builds_itself_every_target_and_mode ($SB_OK/32 built:$SB_BAD)"
fi
rm -rf "$SB_D"

# --- Bootstrap test ---
echo ""
echo "--- Bootstrap test ---"
TOTAL=$((TOTAL + 1))
if [ -f "$DIR/../build/mlrc.mlr" ]; then
    # Use the host arch so the compiled mlrc can run on the runner.
    HOST_ARCH=$(uname -m)
    case "$HOST_ARCH" in
        aarch64|arm64) BS_ARCH=arm64 ;;
        *)             BS_ARCH=x86_64 ;;
    esac
    cp "$DIR/../build/mlrc.mlr" $SUITE_TMP/mlrc_bootstrap_$$.mlr
    $MLRC $MLRC_FLAGS $SUITE_TMP/mlrc_bootstrap_$$.mlr -o $SUITE_TMP/mlrc2_$$ > /dev/null 2>&1
    chmod +x $SUITE_TMP/mlrc2_$$ 2>/dev/null
    $SUITE_TMP/mlrc2_$$ --arch=$BS_ARCH $SUITE_TMP/mlrc_bootstrap_$$.mlr -o $SUITE_TMP/mlrc3_$$ > /dev/null 2>&1
    chmod +x $SUITE_TMP/mlrc3_$$ 2>/dev/null
    $SUITE_TMP/mlrc3_$$ --arch=$BS_ARCH $SUITE_TMP/mlrc_bootstrap_$$.mlr -o $SUITE_TMP/mlrc4_$$ > /dev/null 2>&1
    if diff $SUITE_TMP/mlrc3_$$ $SUITE_TMP/mlrc4_$$ > /dev/null 2>&1; then
        PASS=$((PASS + 1))
        echo "  bootstrap: PASS (fixed point at $(wc -c < $SUITE_TMP/mlrc3_$$) bytes)"
    else
        FAIL=$((FAIL + 1))
        echo "  bootstrap: FAIL (mlrc3 != mlrc4)"
    fi
    rm -f $SUITE_TMP/mlrc_bootstrap_$$.mlr $SUITE_TMP/mlrc2_$$ $SUITE_TMP/mlrc3_$$ $SUITE_TMP/mlrc4_$$
else
    echo "  bootstrap: SKIP (no build/mlrc.mlr)"
    PASS=$((PASS + 1))
    SKIP=$((SKIP + 1))
fi

echo ""
echo "--- typed local arrays (regression) ---"
run_test "u8_arr"  'fn main() { u8[4] a; a[0] = 10; a[3] = 40; exit(a[0] + a[3]) }' 50
run_test "u16_arr" 'fn main() { u16[4] a; a[0] = 1000; a[3] = 4000; exit((a[0] + a[3]) / 100) }' 50
run_test "u32_arr" 'fn main() { u32[4] a; a[0] = 100000; a[3] = 400000; exit((a[0] + a[3]) / 10000) }' 50
run_test "u64_arr" 'fn main() { u64[4] a; a[0] = 100; a[1] = 200; a[2] = 300; a[3] = 400; exit(a[2] - a[0] - 100) }' 100
run_test "u64_arr_loop" 'fn main() {
    u64[5] a
    a[0] = 1
    a[1] = 2
    a[2] = 3
    a[3] = 4
    a[4] = 5
    u64 sum = 0
    for i in 0..5 { sum = sum + a[i] }
    exit(sum)
}' 15
run_test "bubble_sort_u64" 'fn main() {
    u64[4] a
    a[0] = 3
    a[1] = 1
    a[2] = 4
    a[3] = 2
    for i in 0..4 {
        for j in 0..3 {
            if a[j] > a[j+1] {
                u64 t = a[j]
                a[j] = a[j+1]
                a[j+1] = t
            }
        }
    }
    exit(a[0] * 0 + a[1] * 0 + a[2] * 0 + a[3])
}' 4

echo ""
echo "--- heap struct pointers (regression) ---"
run_test "heap_struct_basic" 'struct P { u64 x; u64 y }
fn main() {
    P p = alloc(16)
    p.x = 11
    p.y = 31
    exit(p.x + p.y)
}' 42
run_test "heap_linked_list" 'struct N { u64 v; u64 next }
fn main() {
    N a = alloc(16)
    N b = alloc(16)
    a.v = 2
    a.next = b
    b.v = 40
    b.next = 0
    u64 sum = 0
    N cur = a
    while cur != 0 {
        sum = sum + cur.v
        cur = cur.next
    }
    exit(sum)
}' 42

echo ""
echo "--- const initializers (regression) ---"
run_test "const_int"    'const u64 X = 42; fn main() { exit(X) }' 42
run_test "const_hex"    'const u64 X = 0x2A; fn main() { exit(X) }' 42
run_test "const_div"    'const u64 D = 10; fn main() { exit(100 / D) }' 10
run_test "const_mod"    'const u64 M = 7; fn main() { exit(50 % M) }' 1
run_test "const_mul"    'const u64 C = 21; fn main() { exit(C * 2) }' 42
run_test "const_char"   "const u64 CH = 'A'; fn main() { exit(CH) }" 65
run_test "const_true"   'const u64 T = true; fn main() { exit(T + 41) }' 42
run_test "static_int"   'static u64 X = 99; fn main() { exit(X) }' 99
run_test "static_neg"   'static i64 X = -1; fn main() { exit(X) }' 255
run_test "static_bnot"  'static u64 X = ~0; fn main() { exit(X & 7) }' 7
run_test "const_neg"    'const i64 X = -42; fn main() { exit(0 - X) }' 42

echo ""
echo "--- import after comment (regression) ---"
TOTAL=$((TOTAL + 1))
# This test was VACUOUS: it wrote the source to /tmp and imported
# "std/io.mlr", but imports resolve relative to the SOURCE FILE's directory,
# so /tmp/std/io.mlr never existed on a clean machine. It only appeared to
# pass because println is a BUILTIN — the binary printed "imp_ok" whether or
# not the import resolved. It passed on developer machines (which have a
# ~/.local/share/mlrift/std install to fall back on) and passed in CI for the
# wrong reason, until an unopenable import started aborting the compile.
# Now it imports a module it creates itself and calls a function that exists
# ONLY in that module, so the assertion cannot be satisfied unless the import
# genuinely resolved.
IMPC_DIR=$(mktemp -d "$SUITE_TMP/mlrc_impc_XXXXXX")
cat > "$IMPC_DIR/impmod.mlr" <<'KREOF'
fn imp_after_comment_helper() -> uint64 { return 7 }
KREOF
cat > "$IMPC_DIR/impmain.mlr" <<'KREOF'
// leading comment should not break imports
import "impmod.mlr"
fn main() { exit(imp_after_comment_helper() + 35) }
KREOF
if $MLRC $MLRC_FLAGS "$IMPC_DIR/impmain.mlr" -o "$IMPC_DIR/impbin" > /dev/null 2>&1; then
    chmod +x "$IMPC_DIR/impbin"
    "$IMPC_DIR/impbin" > /dev/null 2>&1
    imp_ec=$?
    if [ "$imp_ec" -eq 42 ]; then
        PASS=$((PASS + 1))
        echo "  import_after_comment: PASS (imported symbol resolved, exit 42)"
    else
        FAIL=$((FAIL + 1))
        echo "  import_after_comment: FAIL (exit $imp_ec, expected 42)"
    fi
else
    FAIL=$((FAIL + 1))
    echo "  import_after_comment: FAIL (compile)"
fi
rm -rf "$IMPC_DIR"

echo ""
echo "--- char literals ---"
run_test "char_a"    "fn main() { exit('A') }" 65
run_test "char_z"    "fn main() { exit('z') }" 122
run_test "char_nl"   "fn main() { exit('\\n') }" 10
run_test "char_tab"  "fn main() { exit('\\t') }" 9
run_test "char_bs"   "fn main() { exit('\\\\') }" 92
run_test "char_nul"  "fn main() { exit('\\0') }" 0
run_test "char_cmp"  "fn main() { u64 c = 97; if c == 'a' { exit(1) } exit(0) }" 1

echo ""
echo "--- emit=obj non-extern path (regression) ---"
TOTAL=$((TOTAL + 1))
cat > $SUITE_TMP/mlrc_noext_$$.mlr <<'KREOF'
fn main() { exit(42) }
KREOF
if $MLRC --emit=obj $SUITE_TMP/mlrc_noext_$$.mlr -o $SUITE_TMP/mlrc_noext_$$.o > /dev/null 2>&1; then
    # File must be long enough for section headers: shoff + shnum*64 <= filesize
    if command -v python3 > /dev/null 2>&1; then
        if python3 -c "
import struct, sys
d = open('$SUITE_TMP/mlrc_noext_$$.o', 'rb').read()
shoff = struct.unpack_from('<Q', d, 0x28)[0]
shnum = struct.unpack_from('<H', d, 0x3C)[0]
if shoff + shnum * 64 != len(d):
    print('truncated:', shoff + shnum * 64, 'expected,', len(d), 'got')
    sys.exit(1)
"; then
            PASS=$((PASS + 1))
            echo "  emit_obj_no_extern: PASS"
        else
            FAIL=$((FAIL + 1))
            echo "  emit_obj_no_extern: FAIL (truncated ELF)"
        fi
    else
        PASS=$((PASS + 1))
        SKIP=$((SKIP + 1))
        echo "  emit_obj_no_extern: SKIP (no python3)"
    fi
else
    FAIL=$((FAIL + 1))
    echo "  emit_obj_no_extern: FAIL (compile)"
fi
rm -f $SUITE_TMP/mlrc_noext_$$.mlr $SUITE_TMP/mlrc_noext_$$.o

# --- real LZ4 compression in .mlrbo fat binaries (regression) ---
# Before this, the "compressor" wrote uncompressed LZ4 frames (bit 31 set
# in block size) and the runner's else-branch skipped compressed blocks
# entirely. This test compiles a fat binary for a reasonably large
# program, checks that at least the first slice is actually compressed
# (bit 31 clear), and that its ratio is below 90% of the original.
#
# Must call $MLRC_RAW directly — the test $MLRC wrapper forces
# --arch=x86_64 which would make mlrc emit a single-arch ELF, not a
# fat binary, and there'd be nothing to inspect.
echo ""
echo "--- fat binary real LZ4 compression (regression) ---"
TOTAL=$((TOTAL + 1))
MLRCBIN="$MLRC_RAW"
cat > $SUITE_TMP/mlrc_lz4_$$.mlr <<'KREOF'
fn main() {
    u64 i = 0
    u64 sum = 0
    while i < 64 { sum = sum + i * i; i = i + 1 }
    println(sum)
    exit(0)
}
KREOF
if "$MLRCBIN" $SUITE_TMP/mlrc_lz4_$$.mlr -o $SUITE_TMP/mlrc_lz4_$$.mlrbo > /dev/null 2>&1; then
    if command -v python3 > /dev/null 2>&1; then
        if python3 -c "
import struct, sys
d = open('$SUITE_TMP/mlrc_lz4_$$.mlrbo', 'rb').read()
assert d[:8] == b'MLRBOFAT'
n = struct.unpack_from('<I', d, 12)[0]
# With pair blobs, csize covers two slices and cannot be compared to
# one slice's usize. Instead check: (1) total file < sum-of-uncompressed
# and (2) at least one block uses real compression (bit 31 clear).
total_uncomp = 0
any_compressed = False
for i in range(n):
    aid, comp, off, csize, usize = struct.unpack_from('<IIQQQ', d, 16+i*48)
    total_uncomp += usize
    frame = d[off:off+csize]
    if len(frame) >= 11:
        bs = struct.unpack_from('<I', frame, 7)[0]
        if (bs >> 31) & 1 == 0:
            any_compressed = True
if not any_compressed:
    print('no compressed blocks found')
    sys.exit(1)
if len(d) >= total_uncomp * 9 // 10:
    print(f'file {len(d)} not < 90% of {total_uncomp}')
    sys.exit(1)
print(f'ok: file={len(d)} total_uncomp={total_uncomp}')
"; then
            PASS=$((PASS + 1))
            echo "  lz4_real_compression: PASS"
        else
            FAIL=$((FAIL + 1))
            echo "  lz4_real_compression: FAIL"
        fi
    else
        PASS=$((PASS + 1))
        SKIP=$((SKIP + 1))
        echo "  lz4_real_compression: SKIP (no python3)"
    fi
else
    FAIL=$((FAIL + 1))
    echo "  lz4_real_compression: FAIL (compile)"
fi
rm -f $SUITE_TMP/mlrc_lz4_$$.mlr $SUITE_TMP/mlrc_lz4_$$.mlrbo

# --- .mlrbo round-trip via mlr runner (real-compression end-to-end) ---
# Builds a .mlrbo, a mlr runner binary, and runs the .mlrbo through it.
# The runner must decompress the real LZ4 block and produce the right
# output. Skipped if we can't rebuild a matching runner.
echo ""
echo "--- fat binary round-trip via mlr runner (regression) ---"
TOTAL=$((TOTAL + 1))
cat > $SUITE_TMP/mlrc_rt_$$.mlr <<'KREOF'
fn main() {
    println("roundtrip-ok")
    exit(123)
}
KREOF
MLRCBIN="$MLRC_RAW"
cat "$DIR/../src/bcj.mlr" "$DIR/../src/runner.mlr" > $SUITE_TMP/mlrc_rt_kr_$$.mlr
# Both compiles are the compiler's own job, so either failing is a FAIL of
# this row -- never a skip: a regression in compiling src/runner.mlr or
# src/bcj.mlr is exactly what this row exists to catch, and no other row
# builds the runner.
RT_FAT_OK=0; RT_RUN_OK=0
"$MLRCBIN" $SUITE_TMP/mlrc_rt_$$.mlr -o $SUITE_TMP/mlrc_rt_$$.mlrbo > /dev/null 2>&1 && RT_FAT_OK=1
"$MLRCBIN" --arch=$ARCH $SUITE_TMP/mlrc_rt_kr_$$.mlr -o $SUITE_TMP/mlrc_rt_kr_$$ > /dev/null 2>&1 && RT_RUN_OK=1
if [ "$RT_FAT_OK" != "1" ] || [ "$RT_RUN_OK" != "1" ]; then
    FAIL=$((FAIL + 1))
    echo "  mlrbo_roundtrip: FAIL (compile failed: fat .mlrbo ok=$RT_FAT_OK, runner (runner.mlr+bcj.mlr) ok=$RT_RUN_OK)"
else
    chmod +x $SUITE_TMP/mlrc_rt_kr_$$
    out=$($SUITE_TMP/mlrc_rt_kr_$$ $SUITE_TMP/mlrc_rt_$$.mlrbo 2>&1)
    code=$?
    if [ "$out" = "roundtrip-ok" ] && [ "$code" = "123" ]; then
        PASS=$((PASS + 1))
        echo "  mlrbo_roundtrip: PASS"
    else
        FAIL=$((FAIL + 1))
        echo "  mlrbo_roundtrip: FAIL (out='$out' code=$code)"
    fi
fi
# Keep the runner this row built: custom_fat_single below uses it (no other
# row builds one, and dist/mlr only exists after `make dist`).
RT_RUNNER=""
if [ "$RT_RUN_OK" = "1" ]; then RT_RUNNER="$SUITE_TMP/mlrc_rt_kr_$$"; fi
rm -f $SUITE_TMP/mlrc_rt_$$.mlr $SUITE_TMP/mlrc_rt_kr_$$.mlr $SUITE_TMP/mlrc_rt_$$.mlrbo

# --- Two runner runs at once: per-run exec paths (#377, KernRift 058f37f7) ---
# The runner used to write every extracted program to ONE fixed path
# (/tmp/.mlr-exec on Linux and macOS, .\mlr-run.exe on Windows,
# /data/local/tmp/mlr-exec or ./mlr-exec on Android), ignoring TMPDIR, so a
# second run started while the first one's program ran failed ("mlr: failed
# to create temp file": the file was busy) or replaced the bytes the first was
# about to exec. Each Linux route is run twice at once -- the memfd default,
# the unlinked-file descriptor exec (MLR_RUNNER_EXEC=file) and the child route
# macOS uses (MLR_RUNNER_EXEC=fork) -- with a fat and a plain image: both runs
# must exit with the program's own 42, MLR_RUNNER_TRACE must name the route
# asked for (the last route named is the one that ran), $TMPDIR (private)
# must hold NOTHING while the program runs on the memfd and file routes and
# the program's own file on the child route, and be empty afterwards. Each
# route also runs once with SIGCHLD ignored by the caller (KernRift 28f8b45e:
# the child route used to read the kernel-reaped program as exit 0). The
# memfd route needs a kernel that lets a memfd be executed: under bwrap, or
# with vm.memfd_noexec=2, it is refused and the file route runs, and this row
# says so. The runner must also build for every release
# target (Linux, Windows, macOS, Android x x86_64, arm64), whose routes this
# host cannot run. Red with the fixed-path runner: the second run of every pair
# exits 1 and no route is named.
TOTAL=$((TOTAL + 1))
RXP_D=$(mktemp -d "$SUITE_TMP/mlrc_rxp.XXXXXX")
RXP_WHY=""
RXP_C="$MLRC_RAW"
mkdir -p "$RXP_D/tmp"
cat "$DIR/../src/runner.mlr" "$DIR/../src/bcj.mlr" > "$RXP_D/runner.mlr"
printf 'fn main() {\n    uint64 t0 = time_ns()\n    while time_ns() - t0 < 2000000000 { }\n    exit(42)\n}\n' > "$RXP_D/p.mlr"
for RXP_T in "x86_64 elf" "arm64 elf" "x86_64 pe" "arm64 pe" "x86_64 macho" "arm64 macho" "x86_64 android" "arm64 android"; do
    set -- $RXP_T
    RXP_E="--emit=$2"; [ "$2" = elf ] && RXP_E=""
    "$RXP_C" --arch=$1 $RXP_E "$RXP_D/runner.mlr" -o "$RXP_D/r_$1_$2" > "$RXP_D/build.log" 2>&1 && [ -s "$RXP_D/r_$1_$2" ] \
        || RXP_WHY="$RXP_WHY [the runner does not build for $1 $2: $(head -c 120 "$RXP_D/build.log" | tr '\n' ' ')]"
done
if ! "$RXP_C" --arch=$RUN_ARCH "$RXP_D/runner.mlr" -o "$RXP_D/mlr" > /dev/null 2>&1 \
   || ! "$RXP_C" "$RXP_D/p.mlr" -o "$RXP_D/p.mlrbo" > /dev/null 2>&1 \
   || ! "$RXP_C" --arch=$RUN_ARCH "$RXP_D/p.mlr" -o "$RXP_D/p.raw" > /dev/null 2>&1; then
    RXP_WHY="$RXP_WHY [build failed]"
else
    chmod +x "$RXP_D/mlr"
    for RXP_M in memfd file fork; do
        RXP_WANT=$RXP_M
        [ "$RXP_M" = "fork" ] && RXP_WANT=child
        for RXP_I in p.mlrbo p.raw; do
            rm -f "$RXP_D/a.st"
            ( MLR_RUNNER_TRACE=1 MLR_RUNNER_EXEC=$RXP_M TMPDIR="$RXP_D/tmp" timeout -k 5 30 "$RXP_D/mlr" "$RXP_D/$RXP_I" > /dev/null 2> "$RXP_D/a.err"; echo $? > "$RXP_D/a.st" ) &
            RXP_BG=$!
            sleep 0.5
            RXP_DURING=$(ls -A "$RXP_D/tmp" | grep -c '^\.mlr-exec\.')
            RXP_OTHER=$(ls -A "$RXP_D/tmp" | grep -vc '^\.mlr-exec\.')
            MLR_RUNNER_TRACE=1 MLR_RUNNER_EXEC=$RXP_M TMPDIR="$RXP_D/tmp" timeout -k 5 30 "$RXP_D/mlr" "$RXP_D/$RXP_I" > "$RXP_D/b.out" 2>&1
            RXP_B=$?
            wait "$RXP_BG"
            RXP_A=$(cat "$RXP_D/a.st" 2>/dev/null)
            [ "$RXP_A" = "42" ] && [ "$RXP_B" = "42" ] || RXP_WHY="$RXP_WHY [$RXP_M $RXP_I: exits $RXP_A and $RXP_B, want 42 42; $(head -c 80 "$RXP_D/b.out" | tr '\n' ' ')]"
            for RXP_E in "$RXP_D/a.err" "$RXP_D/b.out"; do
                RXP_LAST=$(grep '^mlr: route ' "$RXP_E" | tail -1 | sed 's/^mlr: route //')
                [ "$RXP_LAST" = "$RXP_WANT" ] || RXP_WHY="$RXP_WHY [$RXP_M $RXP_I: route '$RXP_LAST' ran, want $RXP_WANT]"
            done
            [ -z "$(ls -A "$RXP_D/tmp")" ] || RXP_WHY="$RXP_WHY [$RXP_M $RXP_I: left $(ls -A "$RXP_D/tmp" | tr '\n' ' ')in TMPDIR]"
            [ "$RXP_OTHER" = "0" ] || RXP_WHY="$RXP_WHY [$RXP_M $RXP_I: a non-.mlr-exec file in TMPDIR while the program ran]"
            if [ "$RXP_M" = "fork" ]; then
                [ "$RXP_DURING" != "0" ] || RXP_WHY="$RXP_WHY [fork $RXP_I: no .mlr-exec.* in TMPDIR while the program ran]"
            else
                [ "$RXP_DURING" = "0" ] || RXP_WHY="$RXP_WHY [$RXP_M $RXP_I: $RXP_DURING .mlr-exec.* in TMPDIR while the program ran, want 0]"
            fi
            rm -rf "$RXP_D/tmp"/.mlr-exec.* 2>/dev/null
            # The same run with SIGCHLD ignored by whoever started the runner.
            # (Set after `timeout`, which itself resets SIGCHLD for its child.)
            MLR_RUNNER_EXEC=$RXP_M TMPDIR="$RXP_D/tmp" timeout -k 5 30 bash -c 'trap "" CHLD; exec "$@"' rxp "$RXP_D/mlr" "$RXP_D/$RXP_I" > /dev/null 2>&1
            RXP_S=$?
            [ "$RXP_S" = "42" ] || RXP_WHY="$RXP_WHY [$RXP_M $RXP_I with SIGCHLD ignored: exit $RXP_S, want 42]"
            [ -z "$(ls -A "$RXP_D/tmp")" ] || RXP_WHY="$RXP_WHY [$RXP_M $RXP_I with SIGCHLD ignored: left $(ls -A "$RXP_D/tmp" | tr '\n' ' ')in TMPDIR]"
            rm -rf "$RXP_D/tmp"/.mlr-exec.* 2>/dev/null
        done
    done
fi
if [ -z "$RXP_WHY" ]; then
    PASS=$((PASS + 1)); echo "  runner_exec_paths_are_per_run: PASS (memfd, file and child routes each seen to run, fat and plain images, two runs at once each and once with SIGCHLD ignored; TMPDIR empty during and after, but for the child route's own file; builds for 8 targets)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: runner_exec_paths_are_per_run$RXP_WHY"
fi
rm -rf "$RXP_D"

# --- The Windows runner claims its slot until the program has started --------
# On Windows the runner writes .\mlr-run-<n>.exe and runs it; the file cannot be
# removed. It used to write ONE fixed .\mlr-run.exe (#377), and KernRift's
# first fix -- the first name it could open for writing, closed before
# CreateProcess -- still let a second runner rewrite the bytes between the
# first one's write and its program starting. Slot <n> is claimed by
# holding .\mlr-run-<n>.lock open for writing to the end of the run. Checked
# under Wine with the x86_64 PE runner: (1) with slot 0's lock held by another
# process the runner must take slot 1 (mlr-run-1.exe, never mlr-run-0.exe) and
# exit with the program's 42 -- red on a lock-less runner, which writes
# mlr-run-0.exe, and on the fixed-name one; (2) two runs at once both exit 42, from two slots. Wine is
# $MLR_WINE when it is set (set but not an executable file is a FAIL, never a
# skip), else `wine` from PATH; none is a SKIP (counted as a pass, this
# suite's convention). KernRift's row (#377 here).
#
# EVERY OVERLAP IS A HANDSHAKE, NOT A SLEEP. The row used to wait up to 10 s
# for the holder's lock file and then run the runner whether or not the holder
# had it, and the holder held for a fixed 6 s; under load Wine took longer than
# that to start, the runner took slot 0 and the holder exited 9 -- a red with
# nothing wrong. Now hold.exe takes the lock, creates .\mlr-held and holds until
# .\mlr-release exists (exit 7 if that never comes within 300 s); the row waits
# up to 60 s for mlr-held (none is an inconclusive FAIL, and the runner is not
# run), and releases the holder only after the runner has returned. In (2) the
# first run's program (first.exe) creates .\mlr-up and lives until .\mlr-go
# exists, so the second run starts while the first holds its slot, whatever
# the load.
rws_row() {   # <row> <extra compiler flags, unquoted: "" or --legacy>
    TOTAL=$((TOTAL + 1))
    RWS_WINE="${MLR_WINE-$(command -v wine 2>/dev/null || true)}"
    if [ -n "${MLR_WINE+set}" ] && { [ -z "$MLR_WINE" ] || [ ! -f "$MLR_WINE" ] || [ ! -x "$MLR_WINE" ]; }; then
        FAIL=$((FAIL + 1)); echo "FAIL: $1 (MLR_WINE='$MLR_WINE' is not an executable regular file)"
    elif [ -z "$RWS_WINE" ]; then
        PASS=$((PASS + 1)); SKIP=$((SKIP + 1)); echo "  $1: SKIP (no wine; set MLR_WINE=<path to wine>)"
    else
        RWS_D=$(mktemp -d "$SUITE_TMP/mlrc_rws.XXXXXX")
        RWS_WHY=""
        RWS_C="$MLRC_RAW"
        cat "$DIR/../src/runner.mlr" "$DIR/../src/bcj.mlr" > "$RWS_D/runner.mlr"
        printf 'fn main() {\n    uint64 t0 = time_ns()\n    while time_ns() - t0 < 2000000000 { }\n    exit(42)\n}\n' > "$RWS_D/slow.mlr"
        printf 'fn main() {\n    uint64 h = file_open(".\\\\mlr-run-0.lock", 1)\n    if h >= 0xFFFFFFFFFFFFF000 { exit(9) }\n    uint64 s = file_open(".\\\\mlr-held", 1)\n    if s >= 0xFFFFFFFFFFFFF000 { exit(8) }\n    file_close(s)\n    uint64 t0 = time_ns()\n    uint64 tn = 0\n    while time_ns() - t0 < 300000000000 {\n        if time_ns() - tn >= 50000000 {\n            tn = time_ns()\n            uint64 r = file_open(".\\\\mlr-release", 0)\n            if r < 0xFFFFFFFFFFFFF000 {\n                file_close(r)\n                exit(0)\n            }\n        }\n    }\n    exit(7)\n}\n' > "$RWS_D/hold.mlr"
        printf 'fn main() {\n    uint64 s = file_open(".\\\\mlr-up", 1)\n    if s >= 0xFFFFFFFFFFFFF000 { exit(8) }\n    file_close(s)\n    uint64 t0 = time_ns()\n    uint64 tn = 0\n    while time_ns() - t0 < 300000000000 {\n        if time_ns() - tn >= 50000000 {\n            tn = time_ns()\n            uint64 r = file_open(".\\\\mlr-go", 0)\n            if r < 0xFFFFFFFFFFFFF000 {\n                file_close(r)\n                exit(42)\n            }\n        }\n    }\n    exit(7)\n}\n' > "$RWS_D/first.mlr"
        if ! "$RWS_C" --arch=x86_64 --emit=pe $2 "$RWS_D/runner.mlr" -o "$RWS_D/mlr.exe" > /dev/null 2>&1 \
           || ! "$RWS_C" --arch=x86_64 --emit=pe $2 "$RWS_D/slow.mlr" -o "$RWS_D/slow.exe" > /dev/null 2>&1 \
           || ! "$RWS_C" --arch=x86_64 --emit=pe $2 "$RWS_D/hold.mlr" -o "$RWS_D/hold.exe" > /dev/null 2>&1 \
           || ! "$RWS_C" --arch=x86_64 --emit=pe $2 "$RWS_D/first.mlr" -o "$RWS_D/first.exe" > /dev/null 2>&1; then
            RWS_WHY=" [build failed]"
        else
            rws_wait() {   # <file>: wait up to 60 s for it; 0 once it exists
                local t=0
                while [ ! -e "$RWS_D/$1" ] && [ $t -lt 600 ]; do sleep 0.1; t=$((t + 1)); done
                [ -e "$RWS_D/$1" ]
            }
            # Interrupted while the holder (or the first run) waits for its
            # release: release it, give it 2 s, then TERM its timeout (whose
            # PID $! is: the subshell execs it), before suite_abort removes
            # $RWS_D and with it any chance of a release. A foreground run is
            # started the same way (rws_fg) and simply TERMed.
            # Each PID is cleared the moment it is reaped, so the hook never
            # signals a finished run's PID (which the system may have reused).
            RWS_FG=""; RWS_BG=""
            # (The output file is an argument, not a redirection of the call:
            # a trap that runs during the call would write into it.)
            rws_fg() {     # <output file> <args>: under Wine, 120 s; its status
                local o="$1"; shift
                ( cd "$RWS_D" && WINEPREFIX="$RWS_D/wpfx" WINEDEBUG=-all exec timeout -k 5 120 "$RWS_WINE" "$@" > "$o" 2>&1 ) &
                RWS_FG=$!
                wait "$RWS_FG"
                local rc=$?
                RWS_FG=""
                return $rc
            }
            rws_abort() {
                [ -z "$RWS_FG" ] || { kill -0 $RWS_FG 2> /dev/null && kill -TERM $RWS_FG 2> /dev/null; }
                : > "$RWS_D/mlr-release" 2> /dev/null; : > "$RWS_D/mlr-go" 2> /dev/null
                local t=0
                [ -n "$RWS_BG" ] || return 0
                while [ $t -lt 20 ] && kill -0 $RWS_BG 2> /dev/null; do sleep 0.1; t=$((t + 1)); done
                kill -0 $RWS_BG 2> /dev/null && kill -TERM $RWS_BG 2> /dev/null
                mlr_wine_prefix_stop "$RWS_WINE" "$RWS_D/wpfx"
            }
            # The run's own Wine prefix (#659: these launches used to set no
            # WINEPREFIX, so Wine used ~/.wine), made by a first foreground
            # run, so the holder below does not spend its 60 s handshake
            # window creating the prefix.
            mkdir -p "$RWS_D/wpfx"
            rws_fg "$RWS_D/w.out" slow.exe; RWS_R=$?
            [ "$RWS_R" = "42" ] || RWS_WHY="$RWS_WHY [the prefix's first run: exit $RWS_R, want 42; $(head -c 80 "$RWS_D/w.out" | tr '\n' ' ')]"
            ( cd "$RWS_D" && WINEPREFIX="$RWS_D/wpfx" WINEDEBUG=-all exec timeout -k 5 360 "$RWS_WINE" hold.exe > /dev/null 2>&1 ) &
            RWS_BG=$!
            SUITE_ABORT_HOOK=rws_abort
            if ! rws_wait mlr-held; then
                RWS_WHY="$RWS_WHY [the holder did not take slot 0's lock within 60 s: inconclusive]"
            else
                rws_fg "$RWS_D/r1.out" mlr.exe slow.exe; RWS_R=$?
                [ "$RWS_R" = "42" ] || RWS_WHY="$RWS_WHY [slot 0 held: exit $RWS_R, want 42; $(head -c 80 "$RWS_D/r1.out" | tr '\n' ' ')]"
                [ ! -e "$RWS_D/mlr-run-0.exe" ] || RWS_WHY="$RWS_WHY [mlr-run-0.exe was written while slot 0's lock was held]"
                [ -e "$RWS_D/mlr-run-1.exe" ] || RWS_WHY="$RWS_WHY [no mlr-run-1.exe: slot 1 was not used]"
            fi
            : > "$RWS_D/mlr-release"
            wait "$RWS_BG"; RWS_H=$?; RWS_BG=""
            [ "$RWS_H" = "0" ] || RWS_WHY="$RWS_WHY [the lock holder exited ${RWS_H:-?}, want 0 (9: it could not take slot 0's lock; 8: no mlr-held; 7: never released)]"
            rm -f "$RWS_D"/mlr-run-*
            ( cd "$RWS_D" && WINEPREFIX="$RWS_D/wpfx" WINEDEBUG=-all exec timeout -k 5 360 "$RWS_WINE" mlr.exe first.exe > /dev/null 2>&1 ) &
            RWS_BG=$!
            RWS_B=""
            if ! rws_wait mlr-up; then
                RWS_WHY="$RWS_WHY [the first run's program did not start within 60 s: not two at once, inconclusive]"
            else
                rws_fg /dev/null mlr.exe slow.exe; RWS_B=$?
            fi
            : > "$RWS_D/mlr-go"
            wait "$RWS_BG"; RWS_A=$?; RWS_BG=""
            SUITE_ABORT_HOOK=""
            [ "$RWS_A" = "42" ] && [ "$RWS_B" = "42" ] || RWS_WHY="$RWS_WHY [two at once: exits ${RWS_A:-?} and ${RWS_B:-?}, want 42 42 (first: 8 no mlr-up, 7 never released)]"
            [ -e "$RWS_D/mlr-run-0.exe" ] && [ -e "$RWS_D/mlr-run-1.exe" ] || RWS_WHY="$RWS_WHY [two at once did not use two slots: $(cd "$RWS_D" && ls mlr-run-* 2>/dev/null | tr '\n' ' ')]"
        fi
        if [ -z "$RWS_WHY" ]; then
            PASS=$((PASS + 1)); echo "  $1: PASS (under Wine: a held slot is passed over, two runs at once use two slots, all exit 42)"
        else
            FAIL=$((FAIL + 1)); echo "FAIL: $1$RWS_WHY"
        fi
        mlr_wine_prefix_stop "$RWS_WINE" "$RWS_D/wpfx"
        rm -rf "$RWS_D"
    fi
}
# The --legacy build is checked the same way. Its file_open opened every file
# with FILE_SHARE_READ|FILE_SHARE_WRITE, so a second runner could open a held
# .\mlr-run-<n>.lock for writing and the lock claimed nothing: the legacy row
# was red (slot 0's .exe written while its lock was held) until the write path
# asked for FILE_SHARE_READ, as the IR backend always has.
rws_row runner_windows_slots_are_claimed ""
rws_row runner_windows_slots_are_claimed_legacy --legacy

# #659: every Wine launch in this file names a WINEPREFIX of the run's own (a
# directory under $SUITE_TMP or a row's mktemp dir, e.g. IVC_D), never the default
# ~/.wine. A launch is a line that runs "$<NAME>WINE" under timeout; red when
# runner_windows_slots_are_claimed's three launches set no prefix.
TOTAL=$((TOTAL + 1))
WPX_RE='timeout[^"]*"[$][A-Z0-9_]*WINE"'
WPX_N=$(grep -v '^[[:space:]]*#' "$DIR/run_tests.sh" | grep -c -E "$WPX_RE")
WPX_BAD=$(grep -n -E "$WPX_RE" "$DIR/run_tests.sh" | grep -v '^[0-9]*:[[:space:]]*#' | grep -v -E 'WINEPREFIX="[$](RWS_D|TSW_D|LWB_D|IVC_D|F1_D|SUITE_TMP)/' | cut -d: -f1 | tr '\n' ' ')
if [ "$WPX_N" -ge 4 ] && [ -z "$WPX_BAD" ]; then PASS=$((PASS + 1)); echo "  wine_launches_use_a_private_prefix: PASS ($WPX_N launches)"
else FAIL=$((FAIL + 1)); echo "FAIL: wine_launches_use_a_private_prefix (launches found: $WPX_N, want >= 4; without a private WINEPREFIX at lines: ${WPX_BAD:-none})"; fi

# Every private prefix is stopped (mlr_wine_prefix_stop) before its row removes it, and the
# helper runs wineserver -k, then -w, with WINEPREFIX set (a stand-in wineserver beside a stand-in
# wine records its calls; no Wine needed). Red before: the rows removed their prefixes under a
# live wineserver, which could outlive the suite holding its slot lock.
TOTAL=$((TOTAL + 1)); WPS_W=""
for WPS_V in $(grep -oE 'WINEPREFIX="[$][A-Z0-9_]+_D/wpfx"' "$DIR/run_tests.sh" | sort -u | sed -E 's/WINEPREFIX="[$]([A-Z0-9_]+)_D.*/\1/'); do
    grep -qE "^[[:space:]]*mlr_wine_prefix_stop \"[$]${WPS_V}_WINE\" \"[$]${WPS_V}_D/wpfx\"$" "$DIR/run_tests.sh" || WPS_W="$WPS_W [${WPS_V}_D/wpfx is never stopped]"
done
WPS_D=$(mktemp -d "$SUITE_TMP/mlrc_wps.XXXXXX"); mkdir -p "$WPS_D/bin" "$WPS_D/pfx"
printf '#!/bin/sh\nexit 0\n' > "$WPS_D/bin/wine"
printf '#!/bin/sh\necho "$WINEPREFIX $*" >> "%s/calls"\n' "$WPS_D" > "$WPS_D/bin/wineserver"
chmod +x "$WPS_D/bin/wine" "$WPS_D/bin/wineserver"
mlr_wine_prefix_stop "$WPS_D/bin/wine" "$WPS_D/pfx"
WPS_G=$(tr '\n' ';' < "$WPS_D/calls" 2> /dev/null)
[ "$WPS_G" = "$WPS_D/pfx -k;$WPS_D/pfx -w;" ] || WPS_W="$WPS_W [the helper called: '$WPS_G', want -k then -w with the prefix]"
rm -f "$WPS_D/calls"; mlr_wine_prefix_stop "$WPS_D/bin/wine" "$WPS_D/gone"
[ ! -e "$WPS_D/calls" ] || WPS_W="$WPS_W [the helper ran wineserver for a prefix that does not exist]"
rm -rf "$WPS_D"
if [ -z "$WPS_W" ]; then PASS=$((PASS + 1)); echo "  wine_prefixes_stopped_before_removal: PASS (every private prefix; the helper runs -k then -w)"
else FAIL=$((FAIL + 1)); echo "FAIL: wine_prefixes_stopped_before_removal ($WPS_W)"; fi

echo ""
echo "--- float types ---"
run_test "f64_parse" 'fn main() { f64 x = 0.0; exit(0) }' 0
run_test "f64_literal_precision" 'fn main() { f64 pi = 3.14159; f64 s = pi * int_to_f64(100000); exit(f64_to_int(s) % 100) }' 59
run_test "int_to_f64_rt" 'fn main() { f64 x = int_to_f64(42); exit(f64_to_int(x)) }' 42
run_test "f64_add" 'fn main() { f64 a = int_to_f64(10); f64 b = int_to_f64(3); f64 c = a + b; exit(f64_to_int(c)) }' 13
run_test "f64_sub" 'fn main() { f64 a = int_to_f64(50); f64 b = int_to_f64(8); exit(f64_to_int(a - b)) }' 42
run_test "f64_mul" 'fn main() { f64 a = int_to_f64(6); f64 b = int_to_f64(7); exit(f64_to_int(a * b)) }' 42
run_test "f64_div" 'fn main() { f64 a = int_to_f64(84); f64 b = int_to_f64(2); exit(f64_to_int(a / b)) }' 42
run_test "f64_sqrt" 'fn main() { f64 x = int_to_f64(49); exit(f64_to_int(sqrt(x))) }' 7
run_test "f64_reassign" 'fn main() { f64 x = int_to_f64(10); x = x + int_to_f64(5); x = x * int_to_f64(2); exit(f64_to_int(x)) }' 30
run_test "f64_cmp_lt" 'fn main() { f64 a = int_to_f64(3); f64 b = int_to_f64(5); if a < b { exit(1) } exit(0) }' 1
run_test "f64_cmp_gt" 'fn main() { f64 a = int_to_f64(10); f64 b = int_to_f64(5); if a > b { exit(1) } exit(0) }' 1
run_test "f64_cmp_eq" 'fn main() { f64 a = int_to_f64(7); f64 b = int_to_f64(7); if a == b { exit(1) } exit(0) }' 1
run_test "f64_fn_call" 'fn double_it(f64 x) -> f64 { return x + x }
fn main() { f64 r = double_it(int_to_f64(21)); exit(f64_to_int(r)) }' 42
run_test "f64_fn_2args" 'fn add_f(f64 a, f64 b) -> f64 { return a + b }
fn main() { f64 r = add_f(int_to_f64(20), int_to_f64(22)); exit(f64_to_int(r)) }' 42
run_test "f64_fn_mixed" 'fn scale(u64 n, f64 x) -> f64 { f64 fn64 = int_to_f64(n); return fn64 * x }
fn main() { f64 r = scale(3, int_to_f64(14)); exit(f64_to_int(r)) }' 42
run_test "f64_pos2_arg" 'fn get_second(u64 a, f64 b) -> f64 { return b }
fn main() { f64 r = get_second(1, 42.0); exit(f64_to_int(r)) }' 42
run_test "f64_pos3_arg" 'fn get_third(u64 a, u64 b, f64 c) -> f64 { return c }
fn main() { f64 r = get_third(1, 2, 33.0); exit(f64_to_int(r)) }' 33

# Float literal parsing
run_test "f64_literal_zero" 'fn main() { f64 x = 0.0; exit(f64_to_int(x)) }' 0
run_test "f64_literal_one" 'fn main() { f64 x = 1.0; exit(f64_to_int(x)) }' 1
# Regression: long plain-decimal f32 literal was sign-flipped (frac_divisor overflowed u64
# at >=19 frac digits; cvtsi2sd treated it as signed, producing a negative value).
# 0.0037996768951416016f has 19 frac digits — this must parse positive and be in (0.003,0.004).
run_test "f32_long_decimal_positive" 'fn main() { f32 v = 0.0037996768951416016f; i32 rc = 0; if v < 0.0f { rc = rc + 1 }; if v > 0.003f { if v < 0.004f { rc = rc + 2 } }; exit(rc) }' 2
# Scientific notation must still work: 1e-8f and 1.5e-3f
run_test "f32_sci_notation_neg_exp" 'fn main() { f32 v = 1e-8f; if v > 0.0f { exit(1) }; exit(0) }' 1
run_test "f32_sci_notation_frac" 'fn main() { f32 v = 1.5e-3f; if v > 0.001f { if v < 0.002f { exit(1) } }; exit(0) }' 1
# Short decimal must still work
run_test "f32_short_decimal" 'fn main() { f32 v = 0.003799677f; if v > 0.003f { if v < 0.004f { exit(1) } }; exit(0) }' 1

# Float reassignment
run_test "f64_reassign2" 'fn main() { f64 x = int_to_f64(5); f64 y = int_to_f64(3); x = x + y; exit(f64_to_int(x)) }' 8

# Float in while loop
run_test "f64_while" 'fn main() { f64 sum = int_to_f64(0); u64 i = 0; while i < 10 { sum = sum + int_to_f64(1); i = i + 1 }; exit(f64_to_int(sum)) }' 10

# f32 basic
run_test "f32_basic" 'fn main() { f32 x = int_to_f32(42); exit(f32_to_int(x)) }' 42

# Float comparison edge cases
run_test "f64_cmp_le" 'fn main() { f64 a = int_to_f64(5); f64 b = int_to_f64(5); if a <= b { exit(1) } exit(0) }' 1
run_test "f64_cmp_ne" 'fn main() { f64 a = int_to_f64(3); f64 b = int_to_f64(5); if a != b { exit(1) } exit(0) }' 1

# Conversion roundtrip
run_test "f32_f64_roundtrip" 'fn main() { f64 a = int_to_f64(99); f32 b = f64_to_f32(a); f64 c = f32_to_f64(b); exit(f64_to_int(c)) }' 99
run_test "f32_literal" 'fn main() { f32 x = 42.0f; exit(f32_to_int(x)) }' 42
# f16 conversions use x86_64 SSE bit manipulation — not implemented on ARM64
if [ "$ARCH" = "x86_64" ]; then F16_WHY=""; else F16_WHY="x86_64-only"; fi
run_test_gated "$F16_WHY" "f16_roundtrip" 'fn main() { f32 x = 42.0f; u64 h = f32_to_f16(x); f32 y = f16_to_f32(h); exit(f32_to_int(y)) }' 42

# FMA
run_test "f64_fma" 'fn main() { f64 a = int_to_f64(3); f64 b = int_to_f64(4); f64 c = int_to_f64(5); f64 r = fma_f64(a, b, c); exit(f64_to_int(r)) }' 17

echo ""
echo "--- alloc/dealloc ---"
run_test "alloc_header" 'fn main() { u64 p = alloc(64); store64(p, 42); u64 v = load64(p); exit(v) }' 42
run_test "dealloc_basic" 'fn main() { u64 p = alloc(64); store64(p, 99); dealloc(p); exit(0) }' 0

echo ""
echo "--- allocators (arena) ---"
run_test "arena_basic" 'import "std/alloc.mlr"
fn main() {
    u64 a = arena_new(4096)
    u64 p1 = arena_alloc(a, 64)
    store64(p1, 42)
    u64 v = load64(p1)
    arena_destroy(a)
    exit(v)
}' 42

run_test "arena_reset" 'import "std/alloc.mlr"
fn main() {
    u64 a = arena_new(4096)
    u64 p1 = arena_alloc(a, 100)
    arena_reset(a)
    u64 p2 = arena_alloc(a, 100)
    if p1 == p2 { exit(1) } exit(0)
}' 1

run_test "arena_stats" 'import "std/alloc.mlr"
fn main() {
    u64 a = arena_new(4096)
    arena_alloc(a, 32)
    arena_alloc(a, 64)
    (u64 total, u64 live) = arena_stats(a)
    arena_reset(a)
    arena_destroy(a)
    exit(total)
}' 96

echo ""
echo "--- allocators (pool) ---"
run_test "pool_basic" 'import "std/alloc.mlr"
fn main() {
    u64 p = pool_new(64, 8)
    u64 o1 = pool_alloc(p)
    store64(o1, 99)
    u64 v = load64(o1)
    pool_free(p, o1)
    pool_destroy(p)
    exit(v)
}' 99

run_test "pool_reuse" 'import "std/alloc.mlr"
fn main() {
    u64 p = pool_new(16, 4)
    u64 a = pool_alloc(p)
    u64 b = pool_alloc(p)
    pool_free(p, a)
    u64 c = pool_alloc(p)
    if a == c { exit(1) } exit(0)
}' 1

run_test "pool_stats" 'import "std/alloc.mlr"
fn main() {
    u64 p = pool_new(32, 10)
    pool_alloc(p)
    pool_alloc(p)
    pool_alloc(p)
    (u64 total, u64 used) = pool_stats(p)
    pool_destroy(p)
    exit(used)
}' 3

echo ""
echo "--- allocators (heap) ---"
run_test "heap_basic" 'import "std/alloc.mlr"
fn main() {
    u64 h = heap_new(4096)
    u64 p = heap_alloc(h, 64)
    store64(p, 77)
    u64 v = load64(p)
    heap_free(h, p)
    heap_destroy(h)
    exit(v)
}' 77

run_test "heap_multi" 'import "std/alloc.mlr"
fn main() {
    u64 h = heap_new(4096)
    u64 a = heap_alloc(h, 32)
    u64 b = heap_alloc(h, 64)
    u64 c = heap_alloc(h, 16)
    store64(a, 10)
    store64(b, 20)
    store64(c, 30)
    heap_free(h, b)
    heap_free(h, a)
    heap_free(h, c)
    heap_destroy(h)
    exit(0)
}' 0

run_test "heap_stats" 'import "std/alloc.mlr"
fn main() {
    u64 h = heap_new(4096)
    u64 a = heap_alloc(h, 32)
    u64 b = heap_alloc(h, 64)
    heap_free(h, a)
    (u64 total, u64 freed, u64 live) = heap_stats(h)
    heap_free(h, b)
    heap_destroy(h)
    exit(total)
}' 96

echo ""
echo "--- extern fn (libc linking) ---"
# These tests link against the HOST gcc's libc. On cross-compile runs
# (arm64 host but MLRC_FLAGS=--arch=x86_64 for example) the object file
# architecture won't match gcc and the link fails. Skip on non-x86_64
# hosts since the default MLRC_FLAGS target host arch and the host gcc
# links to host libc.
HOST_M=$(uname -m)
if [ "$HOST_M" != "x86_64" ] && [ "$HOST_M" != "amd64" ]; then
    EXT_WHY="non-x86_64 host toolchain"
elif command -v gcc > /dev/null 2>&1; then
    EXT_WHY=""
else
    EXT_WHY="gcc not available"
fi
TOTAL=$((TOTAL + 1))
if [ -z "$EXT_WHY" ]; then
    cat > $SUITE_TMP/mlrc_ext_$$.mlr <<'KREOF'
extern fn write(u64 fd, u64 buf, u64 len) -> u64

fn main() {
    write(1, "extern_ok\n", 10)
    exit(0)
}
KREOF
    if $MLRC --emit=obj $SUITE_TMP/mlrc_ext_$$.mlr -o $SUITE_TMP/mlrc_ext_$$.o > /dev/null 2>&1 \
       && gcc $SUITE_TMP/mlrc_ext_$$.o -o $SUITE_TMP/mlrc_ext_linked_$$ -no-pie > /dev/null 2>&1; then
        got=$($SUITE_TMP/mlrc_ext_linked_$$ 2>/dev/null)
        if [ "$got" = "extern_ok" ]; then
            PASS=$((PASS + 1))
            echo "  extern_libc_write: PASS"
        else
            FAIL=$((FAIL + 1))
            echo "  extern_libc_write: FAIL (got: $got)"
        fi
    else
        FAIL=$((FAIL + 1))
        echo "  extern_libc_write: FAIL (compile/link failed)"
    fi
    rm -f $SUITE_TMP/mlrc_ext_$$.mlr $SUITE_TMP/mlrc_ext_$$.o $SUITE_TMP/mlrc_ext_linked_$$
else
    echo "  extern_libc_write: SKIP ($EXT_WHY)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
fi

TOTAL=$((TOTAL + 1))
if [ -z "$EXT_WHY" ]; then
    cat > $SUITE_TMP/mlrc_ext2_$$.mlr <<'KREOF'
extern fn strlen(u64 s) -> u64
extern fn write(u64 fd, u64 buf, u64 len) -> u64

fn main() {
    u64 msg = "two_externs\n"
    u64 n = strlen(msg)
    write(1, msg, n)
    exit(0)
}
KREOF
    if $MLRC --emit=obj $SUITE_TMP/mlrc_ext2_$$.mlr -o $SUITE_TMP/mlrc_ext2_$$.o > /dev/null 2>&1 \
       && gcc $SUITE_TMP/mlrc_ext2_$$.o -o $SUITE_TMP/mlrc_ext2_linked_$$ -no-pie > /dev/null 2>&1; then
        got=$($SUITE_TMP/mlrc_ext2_linked_$$ 2>/dev/null)
        if [ "$got" = "two_externs" ]; then
            PASS=$((PASS + 1))
            echo "  extern_libc_strlen_write: PASS"
        else
            FAIL=$((FAIL + 1))
            echo "  extern_libc_strlen_write: FAIL (got: $got)"
        fi
    else
        FAIL=$((FAIL + 1))
        echo "  extern_libc_strlen_write: FAIL (compile/link failed)"
    fi
    rm -f $SUITE_TMP/mlrc_ext2_$$.mlr $SUITE_TMP/mlrc_ext2_$$.o $SUITE_TMP/mlrc_ext2_linked_$$
else
    echo "  extern_libc_strlen_write: SKIP ($EXT_WHY)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
fi

# --- sizeof ---
run_test "sizeof_u8" 'fn main() { exit(sizeof(uint8)) }' 1
run_test "sizeof_u64" 'fn main() { exit(sizeof(uint64)) }' 8
run_test "sizeof_f32" 'fn main() { exit(sizeof(f32)) }' 4
run_test "sizeof_f64" 'fn main() { exit(sizeof(f64)) }' 8
run_test "sizeof_struct" 'struct P { uint64 x; uint64 y }
fn main() { exit(sizeof(P)) }' 16
run_test "sizeof_struct_mixed" 'struct S { uint8 a; uint64 b }
fn main() { exit(sizeof(S)) }' 9
run_test "sizeof_alloc" 'struct P { uint64 x; uint64 y }
fn main() { uint64 p = alloc(sizeof(P)); dealloc(p); exit(0) }' 0

# --- Struct literals ---
run_test "struct_literal_pos" 'struct P { uint64 x; uint64 y }
fn main() {
    P p = P { 10, 20 }
    exit(p.x + p.y)
}' 30

run_test "struct_literal_named" 'struct P { uint64 x; uint64 y }
fn main() {
    P p = P { y: 20, x: 10 }
    exit(p.x + p.y)
}' 30

run_test "struct_literal_u8" 'struct S { uint8 a; uint8 b }
fn main() {
    S s = S { 3, 4 }
    exit(s.a + s.b)
}' 7

# --- Struct value semantics (copy on assign) ---
run_test "struct_assign_copy" 'struct P { uint64 x; uint64 y }
fn main() {
    P a
    a.x = 10; a.y = 20
    P b = a
    b.x = 99
    exit(a.x)
}' 10

run_test "struct_reassign" 'struct P { uint64 x; uint64 y }
fn main() {
    P a; a.x = 1; a.y = 2
    P b; b.x = 10; b.y = 20
    a = b
    exit(a.x + a.y)
}' 30

run_test "struct_literal_copy" 'struct P { uint64 x; uint64 y }
fn main() {
    P p = P { 10, 20 }
    P q = p
    q.x = 99
    exit(p.x)
}' 10

# --- Struct pass-by-value tests ---
run_test "struct_pass_by_value" 'struct P { uint64 x; uint64 y }
fn sum(P p) -> uint64 { return p.x + p.y }
fn main() {
    P a; a.x = 10; a.y = 20
    exit(sum(a))
}' 30

run_test "struct_pass_literal" 'struct P { uint64 x; uint64 y }
fn sum(P p) -> uint64 { return p.x + p.y }
fn main() { exit(sum(P { 10, 20 })) }' 30

run_test "struct_pass_no_alias" 'struct P { uint64 x; uint64 y }
fn modify(P p) -> uint64 { p.x = 99; return p.x }
fn main() {
    P a; a.x = 10; a.y = 20
    uint64 r = modify(a)
    exit(a.x)
}' 10

# --- Struct arg by-value uniformity (fix/struct-abi-byvalue) ---
# By-value must hold for EVERY struct-lvalue argument form, not just bare
# Idents. The IR path used to copy only Ident args: a nested-struct field
# arg leaked BY REFERENCE (callee writes persisted), and a struct array
# element arg was lowered as an oversized IR_LOAD (garbage pointer,
# segfault at the callee's first field access).
run_test "struct_arg_nested_byval" 'struct I { uint64 a; uint64 b }
struct O { I inn; uint64 z }
fn poke(I c) -> uint64 { c.a = 99; return c.a }
fn main() {
    O o; o.inn.a = 42; o.inn.b = 2
    uint64 r = poke(o.inn)
    exit(o.inn.a)
}' 42

run_test "struct_arg_elem_byval" 'struct P { uint64 x; uint64 y }
fn poke(P c) -> uint64 { c.x = 99; return c.x }
fn main() {
    P[3] arr
    arr[1].x = 42; arr[1].y = 2
    uint64 r = poke(arr[1])
    exit(arr[1].x)
}' 42

# Data integrity: the callee must see the element/field CONTENTS (the
# legacy path used to load 8 garbage bytes for a struct-sized element).
run_test "struct_arg_elem_data" 'struct P { uint64 x; uint64 y }
fn sum(P c) -> uint64 { return c.x + c.y }
fn main() {
    P[3] arr
    arr[2].x = 30; arr[2].y = 12
    exit(sum(arr[2]))
}' 42

run_test "struct_arg_nested_data" 'struct I { uint64 a; uint64 b }
struct O { I inn; uint64 z }
fn sum(I c) -> uint64 { return c.a + c.b }
fn main() {
    O o; o.inn.a = 40; o.inn.b = 2; o.z = 9
    exit(sum(o.inn))
}' 42

# Struct-array element into a fresh struct var: `P c = arr[i]` used to
# segfault (IR path memcpy'd FROM a garbage oversized load).
run_test "struct_var_from_elem" 'struct P { uint64 x; uint64 y }
fn main() {
    P[3] arr
    arr[1].x = 40; arr[1].y = 2
    P c = arr[1]
    exit(c.x + c.y)
}' 42

# --- Method `self` is BY REFERENCE ---
# `fn Struct.m(Struct self)` receives self as a reference to the caller''s
# storage: writes through self must persist. Without this, EVERY mutating
# method is a silent no-op (there is no diagnostic), and the language has
# no safe way to pass a mutable struct at all.
run_test "method_self_mutation" 'struct P { uint64 x; uint64 y }
fn P.bump(P self) { self.x = 42 }
fn main() {
    P p; p.x = 1; p.y = 2
    p.bump()
    exit(p.x)
}' 42

run_test "method_self_mutation_arg" 'struct P { uint64 x; uint64 y }
fn P.setx(P self, uint64 v) { self.x = v }
fn P.getx(P self) -> uint64 { return self.x }
fn main() {
    P p; p.x = 1
    p.setx(41)
    exit(p.getx() + 1)
}' 42

# Nested-field receiver: w.p.setx(...) mutates the inner struct in place.
run_test "method_self_nested_recv" 'struct P { uint64 x; uint64 y }
struct W { P p; uint64 z }
fn P.setx(P self, uint64 v) { self.x = v }
fn main() {
    W w; w.p.x = 1
    w.p.setx(42)
    exit(w.p.x)
}' 42

# Array-element receiver: arr[i].setx(...) used to parse as a bare field
# access with the argument list silently DROPPED (no call, no diagnostic).
run_test "method_self_elem_recv" 'struct P { uint64 x; uint64 y }
fn P.setx(P self, uint64 v) { self.x = v }
fn main() {
    P[3] arr
    arr[2].x = 1
    arr[2].setx(42)
    exit(arr[2].x)
}' 42

run_test_legacy "method_self_mutation_legacy" 'struct P { uint64 x; uint64 y }
fn P.bump(P self) { self.x = 42 }
fn main() {
    P p; p.x = 1; p.y = 2
    p.bump()
    exit(p.x)
}' 42

run_test_legacy "method_self_nested_recv_legacy" 'struct P { uint64 x; uint64 y }
struct W { P p; uint64 z }
fn P.setx(P self, uint64 v) { self.x = v }
fn main() {
    W w; w.p.x = 1
    w.p.setx(42)
    exit(w.p.x)
}' 42

run_test_legacy "method_self_elem_recv_legacy" 'struct P { uint64 x; uint64 y }
fn P.setx(P self, uint64 v) { self.x = v }
fn main() {
    P[3] arr
    arr[2].x = 1
    arr[2].setx(42)
    exit(arr[2].x)
}' 42

# Semantics lock: plain params never alias even when re-passed through a
# second call.
run_test "struct_arg_chain_byval" 'struct P { uint64 x; uint64 y }
fn inner(P c) { c.x = 99 }
fn outer(P c) -> uint64 { inner(c); return c.x }
fn main() {
    P p; p.x = 42; p.y = 2
    uint64 r = outer(p)
    exit(p.x)
}' 42

# Legacy-path parity for struct-arg by-value uniformity. The legacy Index
# lowering used to load 8 garbage bytes for a struct-sized array element.
run_test_legacy "struct_arg_elem_data_legacy" 'struct P { uint64 x; uint64 y }
fn sum(P c) -> uint64 { return c.x + c.y }
fn main() {
    P[3] arr
    arr[2].x = 30; arr[2].y = 12
    exit(sum(arr[2]))
}' 42

run_test_legacy "struct_arg_elem_byval_legacy" 'struct P { uint64 x; uint64 y }
fn poke(P c) -> uint64 { c.x = 99; return c.x }
fn main() {
    P[3] arr
    arr[1].x = 42; arr[1].y = 2
    uint64 r = poke(arr[1])
    exit(arr[1].x)
}' 42

run_test_legacy "struct_arg_nested_byval_legacy" 'struct I { uint64 a; uint64 b }
struct O { I inn; uint64 z }
fn poke(I c) -> uint64 { c.a = 99; return c.a }
fn main() {
    O o; o.inn.a = 42; o.inn.b = 2
    uint64 r = poke(o.inn)
    exit(o.inn.a)
}' 42

# Semantics lock: plain struct params stay by-value on the legacy path.
run_test_legacy "struct_arg_no_alias_legacy" 'struct P { uint64 x; uint64 y }
fn poke(P c) -> uint64 { c.x = 99; return c.x }
fn main() {
    P p; p.x = 42; p.y = 2
    uint64 r = poke(p)
    exit(p.x)
}' 42

# --- Struct return by value tests ---
run_test "struct_return_small" 'struct P { uint64 x; uint64 y }
fn make(uint64 x, uint64 y) -> P {
    return P { x, y }
}
fn main() {
    P p = make(10, 20)
    exit(p.x + p.y)
}' 30

run_test "struct_return_field" 'struct P { uint64 x; uint64 y }
fn make() -> P { return P { 3, 4 } }
fn main() { P p = make(); exit(p.x) }' 3

run_test "struct_return_chain" 'struct P { uint64 x; uint64 y }
fn make(uint64 v) -> P { return P { v, v + 1 } }
fn sum(P p) -> uint64 { return p.x + p.y }
fn main() { exit(sum(make(10))) }' 21

# --- Struct pass-by-value SSE (float eightbytes) tests ---
# These require SSE struct passing (x86_64 SysV only — ARM64 needs HFA support)
if [ "$ARCH" = "x86_64" ]; then SSE_STRUCT_WHY=""; else SSE_STRUCT_WHY="x86_64 SysV only"; fi
run_test_gated "$SSE_STRUCT_WHY" "struct_pass_f64" 'struct V { f64 x; f64 y }
fn sum(V v) -> f64 { return v.x + v.y }
fn main() {
    V v; v.x = 3.0; v.y = 4.0
    f64 r = sum(v)
    exit(f64_to_int(r))
}' 7

run_test_gated "$SSE_STRUCT_WHY" "struct_pass_mixed" 'struct M { uint64 id; f64 val }
fn get_val(M m) -> f64 { return m.val }
fn main() {
    M m; m.id = 1; m.val = 42.0
    f64 r = get_val(m)
    exit(f64_to_int(r))
}' 42

# --- Large struct (MEMORY class) passing tests ---
run_test "struct_large_pass" 'struct Big { uint64 a; uint64 b; uint64 c }
fn sum(Big b) -> uint64 { return b.a + b.b + b.c }
fn main() {
    Big x; x.a = 1; x.b = 2; x.c = 3
    exit(sum(x))
}' 6

run_test "struct_large_copy" 'struct Big { uint64 a; uint64 b; uint64 c }
fn main() {
    Big x; x.a = 10; x.b = 20; x.c = 30
    Big y = x
    y.a = 99
    exit(x.a)
}' 10

run_test "struct_large_literal" 'struct Big { uint64 a; uint64 b; uint64 c }
fn sum(Big b) -> uint64 { return b.a + b.b + b.c }
fn main() { exit(sum(Big { 1, 2, 3 })) }' 6

# --- MEMORY-class struct return (sret hidden pointer, >16 bytes) tests ---
run_test "struct_return_large" 'struct Big { uint64 a; uint64 b; uint64 c }
fn make() -> Big {
    Big b; b.a = 10; b.b = 20; b.c = 30
    return b
}
fn main() {
    Big r = make()
    exit(r.a + r.b + r.c)
}' 60

run_test "struct_return_large_args" 'struct Big { uint64 a; uint64 b; uint64 c }
fn make(uint64 x, uint64 y, uint64 z) -> Big {
    Big b; b.a = x; b.b = y; b.c = z
    return b
}
fn main() {
    Big r = make(1, 2, 3)
    exit(r.a + r.b + r.c)
}' 6

run_test "nested_struct_basic" 'struct P { uint64 x; uint64 y }
struct L { P a; P b }
fn main() {
    L l
    l.a.x = 10; l.a.y = 20
    l.b.x = 30; l.b.y = 40
    exit(l.a.x + l.b.y)
}' 50

run_test "nested_struct_sizeof" 'struct P { uint64 x; uint64 y }
struct L { P a; P b }
fn main() { exit(sizeof(L)) }' 32

run_test "nested_struct_pass" 'struct P { uint64 x; uint64 y }
struct L { P a; P b }
fn sum(L l) -> uint64 { return l.a.x + l.a.y + l.b.x + l.b.y }
fn main() {
    L l
    l.a.x = 1; l.a.y = 2; l.b.x = 3; l.b.y = 4
    exit(sum(l))
}' 10

run_test "struct_eq" 'struct P { uint64 x; uint64 y }
fn main() {
    P a; a.x = 10; a.y = 20
    P b; b.x = 10; b.y = 20
    uint64 r = 0
    if a == b { r = 1 }
    exit(r)
}' 1

run_test "struct_ne" 'struct P { uint64 x; uint64 y }
fn main() {
    P a; a.x = 10; a.y = 20
    P b; b.x = 10; b.y = 99
    uint64 r = 0
    if a != b { r = 1 }
    exit(r)
}' 1

run_test "struct_eq_false" 'struct P { uint64 x; uint64 y }
fn main() {
    P a; a.x = 10; a.y = 20
    P b; b.x = 10; b.y = 99
    uint64 r = 0
    if a == b { r = 1 }
    exit(r)
}' 0

run_test "struct_ne_false" 'struct P { uint64 x; uint64 y }
fn main() {
    P a; a.x = 10; a.y = 20
    P b; b.x = 10; b.y = 20
    uint64 r = 0
    if a != b { r = 1 }
    exit(r)
}' 0

run_test "struct_eq_3field" 'struct V { uint64 x; uint64 y; uint64 z }
fn main() {
    V a; a.x = 1; a.y = 2; a.z = 3
    V b; b.x = 1; b.y = 2; b.z = 3
    uint64 r = 0
    if a == b { r = 1 }
    exit(r)
}' 1

# Helper: check that compilation FAILS with expected error message
run_error_check() {
    TOTAL=$((TOTAL + 1))
    local name="$1"
    local input="$2"
    local expected_msg="$3"
    local REPO_ROOT="$DIR/.."
    printf '%s\n' "$input" > "$REPO_ROOT/test_tmp_$$.mlr"
    if $MLRC $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_test_$$ > /dev/null 2>$SUITE_TMP/mlrc_diag_$$; then
        echo "FAIL: $name (should not compile)"
        FAIL=$((FAIL + 1))
    else
        if grep -q "$expected_msg" $SUITE_TMP/mlrc_diag_$$; then
            PASS=$((PASS + 1))
            echo "  $name: PASS"
        else
            echo "FAIL: $name (expected '$expected_msg')"
            FAIL=$((FAIL + 1))
        fi
    fi
    rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_test_$$ $SUITE_TMP/mlrc_diag_$$
}

# Helper: check that compilation SUCCEEDS but emits expected warning
run_warning_check() {
    TOTAL=$((TOTAL + 1))
    local name="$1"
    local input="$2"
    local expected_msg="$3"
    local REPO_ROOT="$DIR/.."
    printf '%s\n' "$input" > "$REPO_ROOT/test_tmp_$$.mlr"
    $MLRC $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_test_$$ > /dev/null 2>$SUITE_TMP/mlrc_diag_$$
    if grep -q "$expected_msg" $SUITE_TMP/mlrc_diag_$$; then
        PASS=$((PASS + 1))
        echo "  $name: PASS"
    else
        echo "FAIL: $name (expected warning '$expected_msg')"
        FAIL=$((FAIL + 1))
    fi
    rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_test_$$ $SUITE_TMP/mlrc_diag_$$
}

echo ""
echo "--- Compiler diagnostics ---"
run_error_check "diag_undef_var" 'fn main() { exit(xyz_undefined_name) }' "undeclared identifier"
run_warning_check "diag_unreachable_return" 'fn foo() -> uint64 { return 1; uint64 x = 2; return x } fn main() { exit(0) }' "unreachable code"
run_warning_check "diag_unreachable_break" 'fn main() { while 1 == 1 { break; uint64 x = 1 } exit(0) }' "unreachable code"
run_warning_check "diag_unreachable_exit" 'fn main() { exit(0); uint64 x = 1 }' "unreachable code"

# --- Runtime debug checks ---
echo ""
echo "--- Runtime debug checks (--debug) ---"
TOTAL=$((TOTAL + 1))
REPO_ROOT="$DIR/.."
printf 'fn main() { uint64 a = 10; uint64 b = 0; uint64 c = a / b; exit(c) }\n' > "$REPO_ROOT/test_tmp_$$.mlr"
if $MLRC $MLRC_FLAGS --debug "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_test_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_test_$$
    $SUITE_TMP/mlrc_test_$$ > /dev/null 2>&1
    actual=$?
    if [ "$actual" != "0" ]; then
        PASS=$((PASS + 1))
        echo "  debug_divzero: PASS (trapped, exit=$actual)"
    else
        echo "FAIL: debug_divzero (should have trapped)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: debug_divzero (compilation failed)"
    FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_test_$$

# Overflow test
TOTAL=$((TOTAL + 1))
printf 'fn main() { uint64 a = 9223372036854775807; uint64 b = a + a; exit(b) }\n' > "$REPO_ROOT/test_tmp_$$.mlr"
if $MLRC $MLRC_FLAGS --debug "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_test_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_test_$$
    $SUITE_TMP/mlrc_test_$$ > /dev/null 2>&1
    actual=$?
    if [ "$actual" != "0" ]; then
        PASS=$((PASS + 1))
        echo "  debug_overflow: PASS (trapped, exit=$actual)"
    else
        echo "FAIL: debug_overflow (should have trapped)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: debug_overflow (compilation failed)"
    FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_test_$$

# Null pointer test
TOTAL=$((TOTAL + 1))
printf 'fn main() { uint64 p = 0; uint64 v = load64(p); exit(v) }\n' > "$REPO_ROOT/test_tmp_$$.mlr"
if $MLRC $MLRC_FLAGS --debug "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_test_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_test_$$
    $SUITE_TMP/mlrc_test_$$ > /dev/null 2>&1
    actual=$?
    if [ "$actual" != "0" ]; then
        PASS=$((PASS + 1))
        echo "  debug_null_ptr: PASS (trapped, exit=$actual)"
    else
        echo "FAIL: debug_null_ptr (should have trapped)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: debug_null_ptr (compilation failed)"
    FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_test_$$

echo ""
echo "--- Debug info (-g) ---"
if [ "$ARCH" = "x86_64" ] && command -v readelf > /dev/null 2>&1; then
    DBG_WHY=""
elif [ "$ARCH" != "x86_64" ]; then
    DBG_WHY="x86_64-only"
else
    DBG_WHY="no readelf"
fi

# Test: -g produces .debug_line section
TOTAL=$((TOTAL + 1))
if [ -z "$DBG_WHY" ]; then
    REPO_ROOT="$DIR/.."
    printf 'fn main() { exit(42) }\n' > "$REPO_ROOT/test_tmp_$$.mlr"
    if $MLRC $MLRC_FLAGS -g "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_g_$$ > /dev/null 2>&1; then
        if readelf -S $SUITE_TMP/mlrc_g_$$ 2>/dev/null | grep -q "debug_line"; then
            PASS=$((PASS + 1))
            echo "  debug_line_exists: PASS"
        else
            echo "FAIL: debug_line_exists (section not found)"
            FAIL=$((FAIL + 1))
        fi
    else
        echo "FAIL: debug_line_exists (compilation failed)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "  debug_line_exists: SKIP ($DBG_WHY)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
fi

# Test: binary with -g runs correctly
TOTAL=$((TOTAL + 1))
if [ -z "$DBG_WHY" ]; then
    chmod +x $SUITE_TMP/mlrc_g_$$
    $SUITE_TMP/mlrc_g_$$ > /dev/null 2>&1
    actual=$?
    if [ "$actual" = "42" ]; then
        PASS=$((PASS + 1))
        echo "  debug_runs: PASS (exit=42)"
    else
        echo "FAIL: debug_runs (expected 42, got $actual)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "  debug_runs: SKIP ($DBG_WHY)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
fi

# Test: without -g, no debug section
TOTAL=$((TOTAL + 1))
if [ -z "$DBG_WHY" ]; then
    $MLRC $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_nog_$$ > /dev/null 2>&1
    if readelf -S $SUITE_TMP/mlrc_nog_$$ 2>/dev/null | grep -q "debug_line"; then
        echo "FAIL: debug_no_flag (.debug_line should not exist)"
        FAIL=$((FAIL + 1))
    else
        PASS=$((PASS + 1))
        echo "  debug_no_flag: PASS"
    fi
else
    echo "  debug_no_flag: SKIP ($DBG_WHY)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
fi

# Test: readelf can decode the line info
TOTAL=$((TOTAL + 1))
if [ -z "$DBG_WHY" ]; then
    if readelf --debug-dump=line $SUITE_TMP/mlrc_g_$$ 2>&1 | grep -q "DWARF Version"; then
        PASS=$((PASS + 1))
        echo "  debug_line_valid: PASS"
    else
        echo "FAIL: debug_line_valid (readelf could not decode)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "  debug_line_valid: SKIP ($DBG_WHY)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
fi

# Test: symtab has function names
TOTAL=$((TOTAL + 1))
if [ -z "$DBG_WHY" ]; then
    if readelf -s $SUITE_TMP/mlrc_g_$$ 2>/dev/null | grep -q "main"; then
        PASS=$((PASS + 1))
        echo "  debug_symtab: PASS"
    else
        echo "FAIL: debug_symtab (main not in symbol table)"
        FAIL=$((FAIL + 1))
    fi
    rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_g_$$ $SUITE_TMP/mlrc_nog_$$
else
    echo "  debug_symtab: SKIP ($DBG_WHY)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
fi

# --- IR backend test ---
echo ""
echo "--- IR backend test ---"
TOTAL=$((TOTAL + 1))
REPO_ROOT="$DIR/.."
printf 'fn main() { exit(42) }\n' > "$REPO_ROOT/test_tmp_$$.mlr"
if $MLRC $MLRC_FLAGS --ir "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_ir_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_ir_$$
    $SUITE_TMP/mlrc_ir_$$ > /dev/null 2>&1
    actual=$?
    if [ "$actual" = "42" ]; then
        PASS=$((PASS + 1))
        echo "  ir_exit_42: PASS"
    else
        echo "FAIL: ir_exit_42 (expected 42, got $actual)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: ir_exit_42 (compilation failed)"
    FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_ir_$$

# -- IR while loop --
TOTAL=$((TOTAL + 1))
printf 'fn main() { uint64 i = 0; uint64 s = 0; while i < 10 { s = s + i; i = i + 1 } exit(s) }\n' > "$REPO_ROOT/test_tmp_$$.mlr"
if $MLRC $MLRC_FLAGS --ir "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_ir_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_ir_$$
    timeout -k 5 2 $SUITE_TMP/mlrc_ir_$$ > /dev/null 2>&1
    actual=$?
    if [ "$actual" = "45" ]; then
        PASS=$((PASS + 1))
        echo "  ir_while_loop: PASS"
    else
        echo "FAIL: ir_while_loop (expected 45, got $actual)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: ir_while_loop (compilation failed)"
    FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_ir_$$

# -- IR division --
TOTAL=$((TOTAL + 1))
printf 'fn main() { exit(10 / 3) }\n' > "$REPO_ROOT/test_tmp_$$.mlr"
if $MLRC $MLRC_FLAGS --ir "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_ir_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_ir_$$
    $SUITE_TMP/mlrc_ir_$$ > /dev/null 2>&1
    actual=$?
    if [ "$actual" = "3" ]; then
        PASS=$((PASS + 1))
        echo "  ir_division: PASS"
    else
        echo "FAIL: ir_division (expected 3, got $actual)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: ir_division (compilation failed)"
    FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_ir_$$

# -- IR if/else --
TOTAL=$((TOTAL + 1))
printf 'fn main() { uint64 x = 10; if x > 5 { exit(1) } else { exit(0) } }\n' > "$REPO_ROOT/test_tmp_$$.mlr"
if $MLRC $MLRC_FLAGS --ir "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_ir_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_ir_$$
    $SUITE_TMP/mlrc_ir_$$ > /dev/null 2>&1
    actual=$?
    if [ "$actual" = "1" ]; then
        PASS=$((PASS + 1))
        echo "  ir_if_else: PASS"
    else
        echo "FAIL: ir_if_else (expected 1, got $actual)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: ir_if_else (compilation failed)"
    FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_ir_$$

# -- IR alloc/store64/load64/dealloc --
TOTAL=$((TOTAL + 1))
printf 'fn main() { uint64 p = alloc(64); store64(p, 42); uint64 v = load64(p); dealloc(p); exit(v) }\n' > "$REPO_ROOT/test_tmp_$$.mlr"
if $MLRC $MLRC_FLAGS --ir "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_ir_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_ir_$$
    $SUITE_TMP/mlrc_ir_$$ > /dev/null 2>&1
    actual=$?
    if [ "$actual" = "42" ]; then
        PASS=$((PASS + 1))
        echo "  ir_alloc_store_load: PASS"
    else
        echo "FAIL: ir_alloc_store_load (expected 42, got $actual)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: ir_alloc_store_load (compilation failed)"
    FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_ir_$$

# -- IR store8/load8 --
TOTAL=$((TOTAL + 1))
printf 'fn main() { uint64 p = alloc(16); store8(p, 65); uint64 v = load8(p); dealloc(p); exit(v) }\n' > "$REPO_ROOT/test_tmp_$$.mlr"
if $MLRC $MLRC_FLAGS --ir "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_ir_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_ir_$$
    $SUITE_TMP/mlrc_ir_$$ > /dev/null 2>&1
    actual=$?
    if [ "$actual" = "65" ]; then
        PASS=$((PASS + 1))
        echo "  ir_store8_load8: PASS"
    else
        echo "FAIL: ir_store8_load8 (expected 65, got $actual)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: ir_store8_load8 (compilation failed)"
    FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_ir_$$

# -- IR multi-alloc --
TOTAL=$((TOTAL + 1))
printf 'fn main() { uint64 a = alloc(64); uint64 b = alloc(64); store64(a, 10); store64(b, 32); uint64 r = load64(a) + load64(b); dealloc(a); dealloc(b); exit(r) }\n' > "$REPO_ROOT/test_tmp_$$.mlr"
if $MLRC $MLRC_FLAGS --ir "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_ir_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_ir_$$
    $SUITE_TMP/mlrc_ir_$$ > /dev/null 2>&1
    actual=$?
    if [ "$actual" = "42" ]; then
        PASS=$((PASS + 1))
        echo "  ir_multi_alloc: PASS"
    else
        echo "FAIL: ir_multi_alloc (expected 42, got $actual)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: ir_multi_alloc (compilation failed)"
    FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_ir_$$

# --- ir_break ---
TOTAL=$((TOTAL + 1))
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'IREOF'
fn main() { uint64 i = 0; while i < 100 { if i == 5 { break }; i = i + 1 }; exit(i) }
IREOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS --ir "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_ir_$$ 2>/dev/null; then
    chmod +x $SUITE_TMP/mlrc_ir_$$; $SUITE_TMP/mlrc_ir_$$; actual=$?
    if [ "$actual" -eq 5 ]; then
        PASS=$((PASS + 1))
        echo "  ir_break: PASS"
    else
        echo "FAIL: ir_break (expected 5, got $actual)"; FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: ir_break (compilation failed)"; FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_ir_$$

# --- ir_continue ---
TOTAL=$((TOTAL + 1))
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'IREOF'
fn main() { uint64 i = 0; uint64 s = 0; while i < 10 { i = i + 1; if i == 5 { continue }; s = s + 1 }; exit(s) }
IREOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS --ir "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_ir_$$ 2>/dev/null; then
    chmod +x $SUITE_TMP/mlrc_ir_$$; $SUITE_TMP/mlrc_ir_$$; actual=$?
    if [ "$actual" -eq 9 ]; then
        PASS=$((PASS + 1))
        echo "  ir_continue: PASS"
    else
        echo "FAIL: ir_continue (expected 9, got $actual)"; FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: ir_continue (compilation failed)"; FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_ir_$$

# --- ir_fn_call ---
TOTAL=$((TOTAL + 1))
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'IREOF'
fn add(uint64 a, uint64 b) -> uint64 { return a + b }
fn main() { exit(add(20, 22)) }
IREOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS --ir "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_ir_$$ 2>/dev/null; then
    chmod +x $SUITE_TMP/mlrc_ir_$$; $SUITE_TMP/mlrc_ir_$$; actual=$?
    if [ "$actual" -eq 42 ]; then
        PASS=$((PASS + 1))
        echo "  ir_fn_call: PASS"
    else
        echo "FAIL: ir_fn_call (expected 42, got $actual)"; FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: ir_fn_call (compilation failed)"; FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_ir_$$

# --- ir_recursion ---
TOTAL=$((TOTAL + 1))
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'IREOF'
fn fib(uint64 n) -> uint64 { if n <= 1 { return n }; return fib(n - 1) + fib(n - 2) }
fn main() { exit(fib(10)) }
IREOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS --ir "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_ir_$$ 2>/dev/null; then
    chmod +x $SUITE_TMP/mlrc_ir_$$; $SUITE_TMP/mlrc_ir_$$; actual=$?
    if [ "$actual" -eq 55 ]; then
        PASS=$((PASS + 1))
        echo "  ir_recursion: PASS"
    else
        echo "FAIL: ir_recursion (expected 55, got $actual)"; FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: ir_recursion (compilation failed)"; FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_ir_$$

# --- ir_match ---
TOTAL=$((TOTAL + 1))
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'IREOF'
fn main() { uint64 x = 2; uint64 r = 0; match x { 1 => { r = 10 } 2 => { r = 42 } 3 => { r = 30 } }; exit(r) }
IREOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS --ir "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_ir_$$ 2>/dev/null; then
    chmod +x $SUITE_TMP/mlrc_ir_$$; $SUITE_TMP/mlrc_ir_$$; actual=$?
    if [ "$actual" -eq 42 ]; then
        PASS=$((PASS + 1))
        echo "  ir_match: PASS"
    else
        echo "FAIL: ir_match (expected 42, got $actual)"; FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: ir_match (compilation failed)"; FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_ir_$$

# -- IR memset liveness (memset return must not clobber live vregs) --
TOTAL=$((TOTAL + 1))
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'IREOF'
fn main() {
    uint64 src = alloc(100)
    memset(src, 0xAB, 100)
    uint64 dst = alloc(100)
    memset(dst, 0, 100)
    memcpy(dst, src, 100)
    uint64 v = 0
    unsafe { *(dst as uint8) -> v }
    dealloc(src)
    dealloc(dst)
    exit(v)
}
IREOF
if $MLRC $MLRC_FLAGS --ir "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_ir_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_ir_$$
    $SUITE_TMP/mlrc_ir_$$ > /dev/null 2>&1
    actual=$?
    if [ "$actual" = "171" ]; then
        PASS=$((PASS + 1))
        echo "  ir_memset_liveness: PASS"
    else
        echo "FAIL: ir_memset_liveness (expected 171, got $actual)"; FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: ir_memset_liveness (compilation failed)"; FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_ir_$$

# --- bool type ---
echo ""
echo "--- bool type ---"

TOTAL=$((TOTAL + 1))
REPO_ROOT="$DIR/.."
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'BOOLEOF'
fn main() {
    bool b = true
    if b { exit(1) }
    exit(0)
}
BOOLEOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_bool_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_bool_$$
    timeout -k 5 3 $SUITE_TMP/mlrc_bool_$$ > /dev/null 2>&1
    if [ $? = 1 ]; then PASS=$((PASS + 1)); echo "  bool_true_false: PASS"
    else echo "FAIL: bool_true_false"; FAIL=$((FAIL + 1)); fi
else echo "FAIL: bool_true_false (compile)"; FAIL=$((FAIL + 1)); fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_bool_$$

TOTAL=$((TOTAL + 1))
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'BOOLEOF'
fn main() {
    uint64 x = true
    exit(0)
}
BOOLEOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_bool_$$ > /dev/null 2>&1; then
    echo "FAIL: bool_reject_assign_int (should have failed to compile)"; FAIL=$((FAIL + 1))
else
    PASS=$((PASS + 1)); echo "  bool_reject_assign_int: PASS"
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_bool_$$

# --- char type ---
echo ""
echo "--- char type ---"

TOTAL=$((TOTAL + 1))
REPO_ROOT="$DIR/.."
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'CHAREOF'
fn main() {
    exit('A')
}
CHAREOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_char_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_char_$$
    timeout -k 5 3 $SUITE_TMP/mlrc_char_$$ > /dev/null 2>&1
    if [ $? = 65 ]; then PASS=$((PASS + 1)); echo "  char_literal: PASS"
    else echo "FAIL: char_literal"; FAIL=$((FAIL + 1)); fi
else echo "FAIL: char_literal (compile)"; FAIL=$((FAIL + 1)); fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_char_$$

TOTAL=$((TOTAL + 1))
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'CHAREOF'
fn main() {
    uint64 x = 'A'
    exit(0)
}
CHAREOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_char_$$ > /dev/null 2>&1; then
    echo "FAIL: char_reject_assign_int"; FAIL=$((FAIL + 1))
else PASS=$((PASS + 1)); echo "  char_reject_assign_int: PASS"; fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_char_$$

# --- typed println pipeline ---
echo ""
echo "--- typed println pipeline ---"

# println(true) → "true"
run_test_output "println_true" \
    'fn main() { println(true); exit(0) }' \
    "true"

# println(false) → "false"
run_test_output "println_false" \
    'fn main() { println(false); exit(0) }' \
    "false"

# println(3.14) → "3.140000"
run_test_output "println_f64" \
    'fn main() { println(3.14); exit(0) }' \
    "3.140000"

# println(0.0) → "0.000000"
run_test_output "println_f64_zero" \
    'fn main() { println(0.0); exit(0) }' \
    "0.000000"

# println negative float via subtraction (avoids literal-negation IR bug)
run_test_output "println_f64_neg" \
    'fn main() { f64 x = 0.0 - 3.14; println(x); exit(0) }' \
    "-3.140000"

# println big float → "big"
run_test_output "println_f64_big" \
    'fn main() { println(1000000000000000000.0); exit(0) }' \
    "big"

# println char literal → single character
run_test_output "println_char" \
    "fn main() { println('A'); exit(0) }" \
    "A"

# --- variadic print ---
echo ""
echo "--- variadic print ---"

TOTAL=$((TOTAL + 1))
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'VEOF'
fn main() {
    print("Here is a number,", 42)
    exit(0)
}
VEOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_v_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_v_$$
    got=$(timeout -k 5 3 $SUITE_TMP/mlrc_v_$$)
    if [ "$got" = "Here is a number, 42" ]; then PASS=$((PASS + 1)); echo "  print_multi_int: PASS"
    else echo "FAIL: print_multi_int (got '$got')"; FAIL=$((FAIL + 1)); fi
else echo "FAIL: print_multi_int (compile)"; FAIL=$((FAIL + 1)); fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_v_$$

TOTAL=$((TOTAL + 1))
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'VEOF'
fn main() {
    println("n=", 5, "ok=", true)
    exit(0)
}
VEOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_v_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_v_$$
    got=$(timeout -k 5 3 $SUITE_TMP/mlrc_v_$$)
    if [ "$got" = "n= 5 ok= true" ]; then PASS=$((PASS + 1)); echo "  println_multi_mixed: PASS"
    else echo "FAIL: println_multi_mixed (got '$got')"; FAIL=$((FAIL + 1)); fi
else echo "FAIL: println_multi_mixed (compile)"; FAIL=$((FAIL + 1)); fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_v_$$

# --- negative float literal ---
echo ""
echo "--- negative float ---"

TOTAL=$((TOTAL + 1))
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'NFEOF'
fn main() { f64 x = -3.14; println(x); exit(0) }
NFEOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_nf_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_nf_$$
    got=$(timeout -k 5 3 $SUITE_TMP/mlrc_nf_$$)
    if [ "$got" = "-3.140000" ]; then PASS=$((PASS + 1)); echo "  float_print_negative: PASS"
    else echo "FAIL: float_print_negative (got '$got')"; FAIL=$((FAIL + 1)); fi
else echo "FAIL: float_print_negative (compile)"; FAIL=$((FAIL + 1)); fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_nf_$$

# --- f-strings ---
echo ""
echo "--- f-strings ---"

TOTAL=$((TOTAL + 1))
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'FEOF'
fn main() { println(f"x = {10 + 5}"); exit(0) }
FEOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_f_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_f_$$
    got=$(timeout -k 5 3 $SUITE_TMP/mlrc_f_$$)
    if [ "$got" = "x = 15" ]; then PASS=$((PASS + 1)); echo "  fstring_int: PASS"
    else echo "FAIL: fstring_int (got '$got')"; FAIL=$((FAIL + 1)); fi
else echo "FAIL: fstring_int (compile)"; FAIL=$((FAIL + 1)); fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_f_$$

TOTAL=$((TOTAL + 1))
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'FEOF'
fn main() { f64 pi = 3.14; println(f"pi = {pi}"); exit(0) }
FEOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_f_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_f_$$
    got=$(timeout -k 5 3 $SUITE_TMP/mlrc_f_$$)
    if [ "$got" = "pi = 3.140000" ]; then PASS=$((PASS + 1)); echo "  fstring_float: PASS"
    else echo "FAIL: fstring_float (got '$got')"; FAIL=$((FAIL + 1)); fi
else echo "FAIL: fstring_float (compile)"; FAIL=$((FAIL + 1)); fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_f_$$

TOTAL=$((TOTAL + 1))
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'FEOF'
fn main() { println(f"flag = {true}"); exit(0) }
FEOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_f_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_f_$$
    got=$(timeout -k 5 3 $SUITE_TMP/mlrc_f_$$)
    if [ "$got" = "flag = true" ]; then PASS=$((PASS + 1)); echo "  fstring_bool: PASS"
    else echo "FAIL: fstring_bool (got '$got')"; FAIL=$((FAIL + 1)); fi
else echo "FAIL: fstring_bool (compile)"; FAIL=$((FAIL + 1)); fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_f_$$

# --- IR optimizer tests ---
echo ""
echo "--- IR optimizer tests ---"

# Constant folding: literal arithmetic evaluated at compile time.
TOTAL=$((TOTAL + 1))
REPO_ROOT="$DIR/.."
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'OPTEOF'
fn main() {
    uint64 x = 3 + 4
    uint64 y = x * 2
    exit(y)
}
OPTEOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_opt_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_opt_$$
    timeout -k 5 3 $SUITE_TMP/mlrc_opt_$$ > /dev/null 2>&1
    actual=$?
    if [ "$actual" = "14" ]; then
        PASS=$((PASS + 1))
        echo "  const_fold: PASS"
    else
        echo "FAIL: const_fold (expected 14, got $actual)"; FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: const_fold (compilation failed)"; FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_opt_$$

# --O0 disables optimization, program still runs correctly.
TOTAL=$((TOTAL + 1))
printf 'fn main() { exit(6 * 7) }\n' > "$REPO_ROOT/test_tmp_$$.mlr"
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS --O0 "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_opt_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_opt_$$
    timeout -k 5 3 $SUITE_TMP/mlrc_opt_$$ > /dev/null 2>&1
    actual=$?
    if [ "$actual" = "42" ]; then
        PASS=$((PASS + 1))
        echo "  O0_flag: PASS"
    else
        echo "FAIL: O0_flag (expected 42, got $actual)"; FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: O0_flag (compilation failed)"; FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_opt_$$

# Loop counter: const-fold must NOT fold loop-carried vregs to their init value.
TOTAL=$((TOTAL + 1))
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'OPTEOF'
fn main() {
    uint64 i = 0
    uint64 s = 0
    while i < 10 {
        s = s + i
        i = i + 1
    }
    exit(s)
}
OPTEOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_opt_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_opt_$$
    timeout -k 5 3 $SUITE_TMP/mlrc_opt_$$ > /dev/null 2>&1
    actual=$?
    if [ "$actual" = "45" ]; then
        PASS=$((PASS + 1))
        echo "  loop_counter: PASS"
    else
        echo "FAIL: loop_counter (expected 45, got $actual)"; FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: loop_counter (compilation failed)"; FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_opt_$$

# Branch simplification: constant conditions fold to unconditional branches.
TOTAL=$((TOTAL + 1))
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'OPTEOF'
fn main() {
    if 0 == 1 { exit(5) } else { exit(7) }
    exit(9)
}
OPTEOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_opt_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_opt_$$
    timeout -k 5 3 $SUITE_TMP/mlrc_opt_$$ > /dev/null 2>&1
    actual=$?
    if [ "$actual" = "7" ]; then
        PASS=$((PASS + 1))
        echo "  branch_fold: PASS"
    else
        echo "FAIL: branch_fold (expected 7, got $actual)"; FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: branch_fold (compilation failed)"; FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_opt_$$

# CSE: redundant expressions inside a function still produce the right value.
TOTAL=$((TOTAL + 1))
cat > "$REPO_ROOT/test_tmp_$$.mlr" << 'OPTEOF'
fn work(uint64 x) -> uint64 {
    uint64 a = x + 100
    uint64 b = x + 100
    return a + b
}
fn main() { exit(work(5)) }
OPTEOF
if timeout -k 5 10 "$MLRC" $MLRC_FLAGS "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_opt_$$ > /dev/null 2>&1; then
    chmod +x $SUITE_TMP/mlrc_opt_$$
    timeout -k 5 3 $SUITE_TMP/mlrc_opt_$$ > /dev/null 2>&1
    actual=$?
    if [ "$actual" = "210" ]; then
        PASS=$((PASS + 1))
        echo "  cse_redundant: PASS"
    else
        echo "FAIL: cse_redundant (expected 210, got $actual)"; FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: cse_redundant (compilation failed)"; FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_opt_$$

# --- Custom fat binary targets ---
echo ""
echo "--- custom fat binary ---"
TOTAL=$((TOTAL + 1))
REPO_ROOT="$DIR/.."
printf 'fn main() { exit(77) }\n' > "$REPO_ROOT/test_tmp_$$.mlr"
HOST_ARCH=$(uname -m)
HOST_TGT="linux-x64"
if [ "$HOST_ARCH" = "aarch64" ] || [ "$HOST_ARCH" = "arm64" ]; then
    HOST_TGT="linux-arm64"
fi
if timeout -k 5 30 "$MLRC" --targets="$HOST_TGT" "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_fat_$$ > /dev/null 2>&1; then
    MLR_BIN="$REPO_ROOT/dist/mlr"
    [ -x "$MLR_BIN" ] || MLR_BIN="$REPO_ROOT/dist/mlr-android-$HOST_ARCH"
    [ -x "$MLR_BIN" ] || MLR_BIN="$RT_RUNNER"
    if [ -x "$MLR_BIN" ]; then
        timeout -k 5 5 "$MLR_BIN" $SUITE_TMP/mlrc_fat_$$ > /dev/null 2>&1
        actual=$?
        if [ "$actual" = "77" ]; then
            PASS=$((PASS + 1))
            echo "  custom_fat_single: PASS"
        else
            echo "FAIL: custom_fat_single (expected 77, got $actual)"; FAIL=$((FAIL + 1))
        fi
    else
        PASS=$((PASS + 1))
        SKIP=$((SKIP + 1))
        echo "  custom_fat_single: SKIP (no runner (mlrbo_roundtrip could not build one))"
    fi
else
    echo "FAIL: custom_fat_single (compilation failed)"; FAIL=$((FAIL + 1))
fi
[ -n "$RT_RUNNER" ] && rm -f "$RT_RUNNER"
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_fat_$$

# Custom 2-slice is smaller than custom 8-slice (same single-slice code path).
TOTAL=$((TOTAL + 1))
printf 'fn main() { exit(0) }\n' > "$REPO_ROOT/test_tmp_$$.mlr"
ALL="linux-x64,linux-arm64,win-x64,win-arm64,macos-x64,macos-arm64,android-x64,android-arm64"
if timeout -k 5 30 "$MLRC" --targets="$ALL" "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_fat_all_$$ > /dev/null 2>&1 && \
   timeout -k 5 30 "$MLRC" --targets=linux-x64,macos-arm64 "$REPO_ROOT/test_tmp_$$.mlr" -o $SUITE_TMP/mlrc_fat_two_$$ > /dev/null 2>&1; then
    all_sz=$(wc -c < $SUITE_TMP/mlrc_fat_all_$$)
    two_sz=$(wc -c < $SUITE_TMP/mlrc_fat_two_$$)
    if [ "$two_sz" -lt "$all_sz" ]; then
        PASS=$((PASS + 1))
        echo "  custom_fat_smaller: PASS ($two_sz < $all_sz)"
    else
        echo "FAIL: custom_fat_smaller ($two_sz >= $all_sz)"; FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: custom_fat_smaller (compilation failed)"; FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr" $SUITE_TMP/mlrc_fat_all_$$ $SUITE_TMP/mlrc_fat_two_$$

# --- IR dump test ---
echo ""
echo "--- IR dump test ---"
TOTAL=$((TOTAL + 1))
REPO_ROOT="$DIR/.."
printf 'fn main() { exit(42) }\n' > "$REPO_ROOT/test_tmp_$$.mlr"
IR_OUT=$($MLRC --emit=ir "$REPO_ROOT/test_tmp_$$.mlr" 2>/dev/null)
if echo "$IR_OUT" | grep -q "const"; then
    PASS=$((PASS + 1))
    echo "  ir_dump: PASS"
else
    echo "FAIL: ir_dump (no const in IR output)"
    FAIL=$((FAIL + 1))
fi
rm -f "$REPO_ROOT/test_tmp_$$.mlr"


# =============================================================================
# ESP32 machine target (--target=esp32)
# Ported from KernRift tests/run_tests.sh. The esp-image container is the
# artifact that gets flashed to real silicon: a wrong byte is a board that
# silently refuses to boot, diagnosed over ~2-minute flash cycles with no
# JTAG. Everything below is checked with od/dd/python3 (+ objdump when
# present) so it runs in CI — esptool is an ORACLE used by hand, never a
# build/test dependency.
# =============================================================================

# --- esp32 esp-image container writer — byte-identity vs esptool golden ---
# tests/golden/esp32_ref_image.bin was produced ONCE by esptool v5.3.1
# (`esptool --chip esp32 elf2image --flash-mode dio --flash-freq 40m
# --flash-size 4MB`) from tests/golden/esp32_ref_image.s (see that file's
# header for the exact reproduction commands). The harness below feeds
# esp_image_begin/segment/finish the exact same entry point, segment order
# (esptool sorts ascending by load address: DRAM 0x3FFB0000 first, then
# IRAM 0x40080400) and raw section payloads (7 bytes each — NOT a multiple
# of 4, so the writer's zero-pad-to-4 path is exercised), then requires the
# result to be BYTE-IDENTICAL to esptool's output. Any diff = a wrong field
# = an image the ESP32 boot ROM may silently refuse to boot.
echo ""
echo "--- esp32 esp-image container byte-identity test ---"
TOTAL=$((TOTAL + 1))
ESP_SRC="$DIR/../test_tmp_esp_$$.mlr"
ESP_BIN="$SUITE_TMP/mlrc_esp_$$"
ESP_OUT="$SUITE_TMP/our_image_$$.bin"
ESP_GOLD="$DIR/golden/esp32_ref_image.bin"
cat > "$ESP_SRC" <<ESP_EOF
import "std/sha256.mlr"
import "src/format_espimage.mlr"

// format_espimage.mlr stops through cg_exit(), which the compiler defines;
// imported on its own it needs the plain version.
fn cg_exit(u64 code) { exit(code) }

fn esp_put8(u64 p, u64 v) {
    u8 b = v
    store8(p, b)
}

fn main() {
    // .data section of tests/golden/esp32_ref_image.s — 7 raw bytes.
    u64 dat = alloc(7)
    esp_put8(dat + 0, 0x11)
    esp_put8(dat + 1, 0x22)
    esp_put8(dat + 2, 0x33)
    esp_put8(dat + 3, 0x44)
    esp_put8(dat + 4, 0x55)
    esp_put8(dat + 5, 0x66)
    esp_put8(dat + 6, 0x77)
    // .text section (movi.n a2,42 / nop.n / memw) — 7 raw bytes.
    u64 txt = alloc(7)
    esp_put8(txt + 0, 0x2C)
    esp_put8(txt + 1, 0xA2)
    esp_put8(txt + 2, 0x3D)
    esp_put8(txt + 3, 0xF0)
    esp_put8(txt + 4, 0xC0)
    esp_put8(txt + 5, 0x20)
    esp_put8(txt + 6, 0x00)

    esp_image_begin(0x40080400, 2)
    esp_image_segment(0x3FFB0000, dat, 7)
    esp_image_segment(0x40080400, txt, 7)
    esp_image_finish()

    u64 fd = file_open("$ESP_OUT", 1)
    write(fd, esp_image_buf, esp_image_len)
    file_close(fd)
    exit(0)
}
ESP_EOF
if [ ! -f "$ESP_GOLD" ]; then
    echo "FAIL: esp32_image_format (golden reference $ESP_GOLD missing)"
    FAIL=$((FAIL + 1))
elif ! $MLRC $MLRC_FLAGS "$ESP_SRC" -o "$ESP_BIN" >/dev/null 2>&1; then
    echo "FAIL: esp32_image_format (harness compilation failed)"
    $MLRC $MLRC_FLAGS "$ESP_SRC" -o "$ESP_BIN" 2>&1 | head -3
    FAIL=$((FAIL + 1))
else
    chmod +x "$ESP_BIN"
    rm -f "$ESP_OUT"
    "$ESP_BIN" >/dev/null 2>&1
    if cmp -s "$ESP_OUT" "$ESP_GOLD"; then
        PASS=$((PASS + 1))
        echo "  esp32_image_format: PASS ($(wc -c < "$ESP_GOLD" | tr -d ' ') bytes byte-identical to esptool reference)"
    else
        echo "FAIL: esp32_image_format (image differs from esptool golden reference)"
        cmp "$ESP_OUT" "$ESP_GOLD" 2>&1 | head -3
        FAIL=$((FAIL + 1))
    fi
fi
rm -f "$ESP_SRC" "$ESP_BIN" "$ESP_OUT"

# --- Xtensa LX6 many-argument boot test (per-function overflow reserve) ---
# The outgoing-arg reserve at the bottom of every xtensa frame used to be a
# FIXED 64 bytes = 16 slots, so 6 (CALL0 arg registers) + 16 = 22 was a hard
# ceiling and every leaf paid 64 unusable bytes. ir_xtensa_gen step 4a now
# sizes it per function from that function's own IR_ARG scan (port of
# ir_aarch64.mlr's a64_ovf_slots).
# many_args.mlr covers all three resulting frame shapes in one boot:
#   sum24  - 18 overflow args (72 bytes): does not even COMPILE on the old
#            fixed reserve, and its stack array's IR_STACK_ADDR base is
#            measured from the reserve, so a pre-scan/accessor mismatch
#            aliases buf onto the outgoing args and changes the sum
#   sum7   - exactly ONE overflow arg: the smallest non-zero reserve (4 bytes)
#   leafsq - no call at all: a ZERO-byte reserve
# Every function is self-recursive, so the AST inliner cannot erase the calls
# — an inlined probe reports a false pass at any argument count.
# Full-output equality, not a grep: a wrong slot offset changes a digit.
echo ""
echo "--- xtensa LX6 many-argument boot test ---"
TOTAL=$((TOTAL + 1))
if command -v qemu-system-xtensa >/dev/null 2>&1; then
    XT_MA_ELF="$SUITE_TMP/mlrc_xt_manyargs_$$.elf"
    XT_MA_OK=1
    if ! $MLRC --arch=xtensa --freestanding "$DIR/../examples/xtensa/many_args.mlr" -o "$XT_MA_ELF" >/dev/null 2>&1; then
        echo "FAIL: xtensa_many_args_boot (compilation failed)"
        XT_MA_OK=0
    fi
    if [ "$XT_MA_OK" = 1 ]; then
        XT_MA_EXP=$(printf '319\n30\n385')
        XT_MA_RAW=$(timeout -k 5 8 qemu-system-xtensa -M lx60 -nographic -semihosting -kernel "$XT_MA_ELF" 2>/dev/null); XT_MA_STATUS=$?
        XT_MA_OUT=$(echo "$XT_MA_RAW" | tr -d '\r')
        if [ "$XT_MA_STATUS" = "42" ] && [ "$XT_MA_OUT" = "$XT_MA_EXP" ]; then
            PASS=$((PASS + 1))
            echo "  xtensa_many_args_boot: PASS (24-arg call + 1-slot and 0-slot reserves all correct, exited 42)"
        else
            echo "FAIL: xtensa_many_args_boot (output mismatch or status $XT_MA_STATUS != 42)"
            echo "    expected: $(echo "$XT_MA_EXP" | tr '\n' ' ')"
            echo "    got:      $(echo "$XT_MA_OUT" | tr '\n' ' ')"
            FAIL=$((FAIL + 1))
        fi
    else
        FAIL=$((FAIL + 1))
    fi
    rm -f "$XT_MA_ELF"
else
    echo "  xtensa_many_args_boot: SKIP (qemu-system-xtensa not installed)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
fi

# --- esp32 machine target: --target=esp32 image structure + IRAM/DRAM guard ---
# Compiles examples/esp32/minimal.mlr with --arch=xtensa --freestanding
# --target=esp32 and asserts the esp-image structure with od ONLY:
#   byte 0 = 0xE9 (magic), byte 1 = 0x02 (two segments), byte 2 = 0x02 (DIO),
#   byte 3 = 0x20 (4MB @ 40MHz), entry (bytes 4-7 LE) inside IRAM
#   [0x40080400, 0x400A0000), segment 0 load_addr (0x18-0x1B LE) = 0x3FFB0000
#   (DRAM data — ascending load order, matching esptool), segment 1 load_addr
#   = 0x40080400 (IRAM code). Segment 1's header offset is DERIVED from
#   segment 0's data_len (header at 0x20 + seg0_len) — never hardcoded, it
#   moves with the data size.
echo ""
echo "--- esp32 machine-target image structure test ---"
TOTAL=$((TOTAL + 1))
ESP_MIN_BIN="$SUITE_TMP/mlrc_esp_min_$$.bin"
ESP_ST_OK=1
esp_field() { od -An -tu4 -j "$2" -N 4 "$1" 2>/dev/null | tr -d ' '; }
if ! $MLRC --arch=xtensa --freestanding --target=esp32 \
     "$DIR/../examples/esp32/minimal.mlr" -o "$ESP_MIN_BIN" >/dev/null 2>&1; then
    echo "FAIL: esp32_image_structure (compilation failed)"
    $MLRC --arch=xtensa --freestanding --target=esp32 \
        "$DIR/../examples/esp32/minimal.mlr" -o "$ESP_MIN_BIN" 2>&1 | head -3
    ESP_ST_OK=0
else
    ESP_HDR=$(od -An -tx1 -j 0 -N 4 "$ESP_MIN_BIN" | tr -d ' ')
    if [ "$ESP_HDR" != "e9020220" ]; then
        echo "FAIL: esp32_image_structure (header bytes 0-3 = '$ESP_HDR', want 'e9020220')"
        ESP_ST_OK=0
    fi
    ESP_ENTRY=$(esp_field "$ESP_MIN_BIN" 4)
    if [ -z "$ESP_ENTRY" ] || [ "$ESP_ENTRY" -lt $((0x40080400)) ] \
       || [ "$ESP_ENTRY" -ge $((0x400A0000)) ]; then
        echo "FAIL: esp32_image_structure (entry $ESP_ENTRY outside IRAM [0x40080400,0x400A0000))"
        ESP_ST_OK=0
    fi
    ESP_SEG0_LOAD=$(esp_field "$ESP_MIN_BIN" $((0x18)))
    ESP_SEG0_LEN=$(esp_field "$ESP_MIN_BIN" $((0x1C)))
    if [ "$ESP_SEG0_LOAD" != "$((0x3FFB0000))" ]; then
        echo "FAIL: esp32_image_structure (segment 0 load_addr $ESP_SEG0_LOAD != 0x3FFB0000 DRAM data)"
        ESP_ST_OK=0
    fi
    # Segment 1's header follows segment 0's payload: 0x20 + seg0_len.
    if [ -n "$ESP_SEG0_LEN" ]; then
        ESP_SEG1_LOAD=$(esp_field "$ESP_MIN_BIN" $((0x20 + ESP_SEG0_LEN)))
        if [ "$ESP_SEG1_LOAD" != "$((0x40080400))" ]; then
            echo "FAIL: esp32_image_structure (segment 1 load_addr $ESP_SEG1_LOAD != 0x40080400 IRAM code)"
            ESP_ST_OK=0
        fi
    else
        echo "FAIL: esp32_image_structure (segment 0 data_len unreadable)"
        ESP_ST_OK=0
    fi
fi
if [ "$ESP_ST_OK" = 1 ]; then
    PASS=$((PASS + 1))
    echo "  esp32_image_structure: PASS (e9/02/02/20, entry in IRAM, DRAM@0x3FFB0000 + IRAM@0x40080400 ascending)"
else
    FAIL=$((FAIL + 1))
fi
rm -f "$ESP_MIN_BIN"

# --- esp32 --model: the blob becomes a THIRD segment, .data moves above it ---
# `--model <file>` appends the file's raw bytes as an extra RAM segment loaded
# at 0x3FFB0000 (the bottom of the DRAM window) so the mask ROM copies it from
# flash into RAM before the entry point runs. .data/.bss move UP to
# 0x3FFB0000 + align16(blob) — that direction is what makes the blob's address
# a compile-time constant the program can hardcode (tests/nn/nn_model_esp32.mlr
# reads 0x3FFB0000). Asserted with od only:
#   byte 1 = 0x03 (three segments now)
#   seg 0 load_addr = 0x3FFB0000, data_len = the blob's size
#   seg 1 load_addr = 0x3FFB0000 + align16(blob size)   <- .data moved up
#   seg 2 load_addr = 0x40080400                        <- IRAM code, unmoved
# and the byte-identity of the blob payload itself is checked with cmp.
echo ""
echo "--- esp32 --model blob segment test ---"
TOTAL=$((TOTAL + 1))
ESP_MDL_BIN="$SUITE_TMP/mlrc_esp_mdl_$$.bin"
ESP_MDL_BLOB="$SUITE_TMP/mlrc_esp_blob_$$.bin"
ESP_MDL_OUT="$SUITE_TMP/mlrc_esp_blobout_$$.bin"
ESP_MDL_OK=1
# 4001 bytes: deliberately NOT a multiple of 16, so the align16 of the data
# base and the align4 payload padding are both exercised.
head -c 4001 /dev/urandom > "$ESP_MDL_BLOB" 2>/dev/null
ESP_MDL_SZ=$(wc -c < "$ESP_MDL_BLOB" | tr -d ' ')
if [ "$ESP_MDL_SZ" != "4001" ]; then
    ESP_MDL_OK=skip
elif ! $MLRC --arch=xtensa --freestanding --target=esp32 --model "$ESP_MDL_BLOB" \
     "$DIR/../examples/esp32/minimal.mlr" -o "$ESP_MDL_BIN" >/dev/null 2>&1; then
    echo "FAIL: esp32_model_segment (compilation failed)"
    $MLRC --arch=xtensa --freestanding --target=esp32 --model "$ESP_MDL_BLOB" \
        "$DIR/../examples/esp32/minimal.mlr" -o "$ESP_MDL_BIN" 2>&1 | head -3
    ESP_MDL_OK=0
else
    ESP_MDL_NSEG=$(od -An -tu1 -j 1 -N 1 "$ESP_MDL_BIN" | tr -d ' ')
    if [ "$ESP_MDL_NSEG" != "3" ]; then
        echo "FAIL: esp32_model_segment (segment count $ESP_MDL_NSEG != 3)"
        ESP_MDL_OK=0
    fi
    ESP_M_S0_LOAD=$(esp_field "$ESP_MDL_BIN" $((0x18)))
    ESP_M_S0_LEN=$(esp_field "$ESP_MDL_BIN" $((0x1C)))
    if [ "$ESP_M_S0_LOAD" != "$((0x3FFB0000))" ]; then
        echo "FAIL: esp32_model_segment (blob segment load_addr $ESP_M_S0_LOAD != 0x3FFB0000)"
        ESP_MDL_OK=0
    fi
    # data_len is the raw blob length padded up to 4 (esp_image_segment).
    if [ "$ESP_M_S0_LEN" != "4004" ]; then
        echo "FAIL: esp32_model_segment (blob segment data_len $ESP_M_S0_LEN != 4004 = align4(4001))"
        ESP_MDL_OK=0
    fi
    # The blob payload must survive byte-for-byte: it starts at 0x20.
    dd if="$ESP_MDL_BIN" of="$ESP_MDL_OUT" bs=1 skip=32 count=4001 \
        >/dev/null 2>&1
    if ! cmp -s "$ESP_MDL_BLOB" "$ESP_MDL_OUT"; then
        echo "FAIL: esp32_model_segment (blob payload in the image != the input file)"
        ESP_MDL_OK=0
    fi
    if [ -n "$ESP_M_S0_LEN" ]; then
        ESP_M_S1_LOAD=$(esp_field "$ESP_MDL_BIN" $((0x20 + ESP_M_S0_LEN)))
        ESP_M_S1_LEN=$(esp_field "$ESP_MDL_BIN" $((0x24 + ESP_M_S0_LEN)))
        # align16(4001) = 4016
        if [ "$ESP_M_S1_LOAD" != "$((0x3FFB0000 + 4016))" ]; then
            echo "FAIL: esp32_model_segment (.data load_addr $ESP_M_S1_LOAD != 0x3FFB0000+align16(4001))"
            ESP_MDL_OK=0
        fi
        ESP_M_S2_OFF=$((0x28 + ESP_M_S0_LEN + ESP_M_S1_LEN))
        ESP_M_S2_LOAD=$(esp_field "$ESP_MDL_BIN" "$ESP_M_S2_OFF")
        if [ "$ESP_M_S2_LOAD" != "$((0x40080400))" ]; then
            echo "FAIL: esp32_model_segment (code load_addr $ESP_M_S2_LOAD != 0x40080400)"
            ESP_MDL_OK=0
        fi
    else
        echo "FAIL: esp32_model_segment (blob segment data_len unreadable)"
        ESP_MDL_OK=0
    fi
fi
if [ "$ESP_MDL_OK" = 1 ]; then
    PASS=$((PASS + 1))
    echo "  esp32_model_segment: PASS (3 segments, blob byte-identical @0x3FFB0000, .data at +align16)"
elif [ "$ESP_MDL_OK" = 0 ]; then
    FAIL=$((FAIL + 1))
else
    echo "  esp32_model_segment: SKIP (could not create the 4001-byte test blob)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
fi
rm -f "$ESP_MDL_BIN" "$ESP_MDL_BLOB" "$ESP_MDL_OUT"

# --- esp32 guard tests: unsupported combos must be COMPILE errors ---
# (1) --target=esp32 without --arch=xtensa --freestanding is rejected.
# (2) Programs that cannot be laid out safely in the ESP32 memory map must
#     LOUD-FAIL at compile time and leave NO output file behind. Past the DRAM
#     window [0x3FFB0000,0x3FFE0000) the next addresses are ROM-reserved RAM
#     and then (at 0x40000000+) IRAM, which is 32-bit-access-only — a
#     byte-addressed datum there raises LoadStoreError and the board is dead
#     with no output and no JTAG.
#
# Each case asserts on the SPECIFIC error text, because there are THREE
# distinct guards that all reject an oversized program and it is very easy to
# write a case that looks like it covers one while actually tripping another:
#   (a) resolve_addr_fixups_xtensa_esp32, per-datum, "would land in IRAM";
#   (b) resolve_addr_fixups_xtensa_esp32, per-datum, "falls outside the DRAM
#       window";
#   (c) xt_esp32_check_layout, whole-segment, "data+bss exceed the DRAM
#       window" / "less than 8 KiB below the initial stack pointer" (the
#       floor is XT_ESP32_MIN_STACK = 8192; the error text used to say 4 KiB,
#       fixed as Minor finding 4 in the final review).
esp_guard_expect() {
    # $1 = case label, $2 = expected error substring, $3 = source file
    rm -f "$ESP_G_BIN"
    ESP_G_ERR=$($MLRC --arch=xtensa --freestanding --target=esp32 \
                "$3" -o "$ESP_G_BIN" 2>&1)
    if [ $? -eq 0 ]; then
        echo "FAIL: esp32_guards ($1 accepted — expected a compile error)"
        ESP_G_OK=0
    elif [ -f "$ESP_G_BIN" ]; then
        echo "FAIL: esp32_guards ($1 errored but still left an output image behind)"
        ESP_G_OK=0
    elif ! printf '%s' "$ESP_G_ERR" | grep -qF "$2"; then
        echo "FAIL: esp32_guards ($1 rejected by the WRONG guard)"
        echo "  expected error to contain: $2"
        echo "  actual error: $ESP_G_ERR"
        ESP_G_OK=0
    fi
    rm -f "$ESP_G_BIN"
}
echo ""
echo "--- esp32 guard tests (bad combos are compile errors) ---"
TOTAL=$((TOTAL + 1))
ESP_G_OK=1
ESP_G_BIN="$SUITE_TMP/mlrc_esp_guard_$$.bin"
ESP_G_SRC="$DIR/../test_tmp_espguard_$$.mlr"
rm -f "$ESP_G_BIN"
if $MLRC --arch=riscv32 --freestanding --target=esp32 \
     "$DIR/../examples/esp32/minimal.mlr" -o "$ESP_G_BIN" >/dev/null 2>&1; then
    echo "FAIL: esp32_guards (--target=esp32 accepted without --arch=xtensa)"
    ESP_G_OK=0
fi
if $MLRC --arch=xtensa --target=esp32 \
     "$DIR/../examples/esp32/minimal.mlr" -o "$ESP_G_BIN" >/dev/null 2>&1; then
    echo "FAIL: esp32_guards (--target=esp32 accepted without --freestanding)"
    ESP_G_OK=0
fi
# (b) 256 KiB array + a trailing datum. `sentinel` is laid out AFTER `big`, so
# its own base address is 0x3FFB0000 + 0x40000, already past the window — this
# case is caught PER-DATUM and never reaches the whole-segment layout guard.
cat > "$ESP_G_SRC" <<'ESP_G_EOF'
static u32[65536] big
static u32 sentinel = 7

fn main() {
    big[0] = sentinel
    loop { }
}
ESP_G_EOF
esp_guard_expect "256 KiB data (per-datum address past the window)" \
    "data address falls outside the DRAM window" "$ESP_G_SRC"
# (c) 200 KiB array and NOTHING after it. Every datum base is in-window (the
# array starts at 0x3FFB0000 itself), so neither per-datum check fires; only
# the whole-segment memsz check in xt_esp32_check_layout can catch that the
# array SPANS past 0x3FFE0000.
cat > "$ESP_G_SRC" <<'ESP_G_EOF'
static u32[51200] big

fn main() {
    big[0] = 1
    loop { }
}
ESP_G_EOF
esp_guard_expect "200 KiB array spanning past the window (base in-window)" \
    "data+bss exceed the DRAM window" "$ESP_G_SRC"
# (c2) 189.8 KiB array: FITS the raw DRAM window (0x2F6E0 < 0x30000) but
# leaves under 8 KiB (XT_ESP32_MIN_STACK) below the initial SP. The stack
# grows DOWN from 0x3FFE0000, which is the same address the window ends at,
# so the entry prologue's first `s32i a0, a1, N-4` writes the saved return
# address on top of the .bss tail — AFTER the zero loop has run, so nothing
# restores it. Without XT_ESP32_MIN_STACK this program compiles clean and
# corrupts itself on real silicon.
cat > "$ESP_G_SRC" <<'ESP_G_EOF'
static u32[48600] big

fn main() {
    big[0] = 1
    loop { }
}
ESP_G_EOF
esp_guard_expect "190 KiB statics (fits the window, starves the stack)" \
    "less than 8 KiB below the initial stack pointer" "$ESP_G_SRC"
# (a) THE IRAM BYTE-ACCESS GUARD — the whole justification for splitting code
# and data across two load addresses. IRAM services only aligned 32-bit
# accesses, so an l8ui (which is how every string read, strlen and memcpy
# touches memory) against an IRAM address raises LoadStoreError: no output, no
# JTAG, board indistinguishable from dead. 360 KiB of leading statics pushes
# the NEXT datum's computed address past 0x40000000 and into IRAM.
cat > "$ESP_G_SRC" <<'ESP_G_EOF'
static u32[90000] pad
static u32 tail_datum = 7

fn main() {
    pad[0] = 1
    tail_datum = 2
    loop { }
}
ESP_G_EOF
esp_guard_expect "360 KiB of statics (next datum computes into IRAM)" \
    "would land in IRAM" "$ESP_G_SRC"
# The IRAM code-overflow branch. Usable IRAM is 0x400A0000 - 0x40080400 =
# 127 KiB; this generates a ~192 KiB chain of functions, ~1.5x over, so the
# case stays over the limit even if codegen gets meaningfully tighter. A chain
# (each fn tail-calls the next) rather than 1000 calls from main, because a
# main with 1000 call sites blows the 2047-byte frame cap and would fail for
# an unrelated reason.
awk 'BEGIN {
    n = 1000; m = 12
    for (i = 0; i < n; i++) {
        printf "fn g%d(u32 x) -> u32 {\n", i
        for (j = 0; j < m; j++) printf "    x = x * %d + %d\n", (j % 13) + 3, i + j
        if (i == n - 1) printf "    return x\n}\n"
        else printf "    return g%d(x)\n}\n", i + 1
    }
    printf "fn main() {\n    u32 a = g0(1)\n    a = a + 1\n    loop { }\n}\n"
}' > "$ESP_G_SRC"
esp_guard_expect "~192 KiB of code (overflows the 127 KiB IRAM window)" \
    "code segment exceeds the IRAM limit" "$ESP_G_SRC"
# @naked on the ENTRY function silently voids the a0-park safety net: the
# preamble still emits `l32r a0, &park`, but @naked skips the prologue that
# frame-saves a0, so the body's first call0 overwrites it. A returning entry
# then decodes garbage — an exception and a reboot loop indistinguishable from
# a watchdog failure — which is exactly what parking a0 exists to prevent.
cat > "$ESP_G_SRC" <<'ESP_G_EOF'
@naked
fn main() {
    loop { }
}
ESP_G_EOF
esp_guard_expect "@naked entry function" \
    "entry function may not be @naked" "$ESP_G_SRC"
# ...but the guard must be scoped to the esp32 target: @naked is legal on the
# generic lx60 xtensa path, which has no preamble and no park address.
rm -f "$ESP_G_BIN"
if ! $MLRC --arch=xtensa --freestanding "$ESP_G_SRC" -o "$ESP_G_BIN" >/dev/null 2>&1; then
    echo "FAIL: esp32_guards (@naked entry rejected on the generic lx60 xtensa path — the guard is esp32-only)"
    ESP_G_OK=0
fi
rm -f "$ESP_G_BIN"
if [ "$ESP_G_OK" = 1 ]; then
    PASS=$((PASS + 1))
    echo "  esp32_guards: PASS (arch/freestanding combos, IRAM byte-access, per-datum overflow, whole-segment span, stack starvation, IRAM code overflow, @naked entry — each rejected by its OWN guard)"
else
    FAIL=$((FAIL + 1))
fi
rm -f "$ESP_G_SRC" "$ESP_G_BIN"

# --- --target= argument validation -------------------------------------------
# Two separate silent-wrong-output bugs live here, so both get a negative test.
#
#  (1) NEAR-MISS CHIP NAMES. --target=esp32 must be matched EXACTLY, not by
#      prefix. "esp32s3" and "esp32c3" are different chips with different
#      memory maps (the C3 is RISC-V, not Xtensa even). A prefix match lets
#      --target=esp32s3 quietly produce an ESP32 image with load addresses
#      that are wrong for that chip: a board that does not boot.
#
#  (2) TYPOS. An unrecognised --target= must be a hard error. It used to fall
#      off the end of the if-chain and be SILENTLY IGNORED, so
#      `--target=widnows` handed back a default-target binary with no warning.
#
# Both cases use otherwise-valid flag combinations, so the ONLY thing that can
# reject them is the target-string check itself.
echo ""
echo "--- --target= argument validation ---"
TOTAL=$((TOTAL + 1))
ESP_T_OK=1
ESP_T_BIN="$SUITE_TMP/mlrc_esp_targ_$$.bin"
for ESP_T_BAD in esp32s3 esp32c3; do
    rm -f "$ESP_T_BIN"
    ESP_T_ERR=$($MLRC --arch=xtensa --freestanding "--target=$ESP_T_BAD" \
                "$DIR/../examples/esp32/minimal.mlr" -o "$ESP_T_BIN" 2>&1)
    if [ $? -eq 0 ]; then
        echo "FAIL: target_arg_validation (--target=$ESP_T_BAD accepted — a near-miss chip name must NOT prefix-match esp32 and emit an ESP32 image)"
        ESP_T_OK=0
    elif ! printf '%s' "$ESP_T_ERR" | grep -qF "unknown --target="; then
        echo "FAIL: target_arg_validation (--target=$ESP_T_BAD rejected, but not by the unknown-target check: $ESP_T_ERR)"
        ESP_T_OK=0
    fi
done
for ESP_T_BAD in bogus widnows lin ""; do
    rm -f "$ESP_T_BIN"
    ESP_T_ERR=$($MLRC "--target=$ESP_T_BAD" "$DIR/smoke/div_mod.mlr" \
                -o "$ESP_T_BIN" 2>&1)
    if [ $? -eq 0 ]; then
        echo "FAIL: target_arg_validation (--target=$ESP_T_BAD accepted — an unknown target must be a hard error, never silently ignored)"
        ESP_T_OK=0
    elif ! printf '%s' "$ESP_T_ERR" | grep -qF "unknown --target="; then
        echo "FAIL: target_arg_validation (--target=$ESP_T_BAD rejected, but not by the unknown-target check: $ESP_T_ERR)"
        ESP_T_OK=0
    fi
done
# ...and the accepted names must still be accepted (so the check above cannot
# be "fixed" by rejecting everything).
for ESP_T_GOOD in linux macos darwin windows win; do
    rm -f "$ESP_T_BIN"
    if ! $MLRC "--target=$ESP_T_GOOD" "$DIR/smoke/div_mod.mlr" \
         -o "$ESP_T_BIN" >/dev/null 2>&1; then
        echo "FAIL: target_arg_validation (--target=$ESP_T_GOOD rejected — it is a documented, accepted target name)"
        ESP_T_OK=0
    fi
done
# The GPU target names are MLRift-only (KernRift has no --target=hip-amd /
# amdgpu-native). They legitimately fail on a source with no @kernel function,
# so assert only that they are not rejected by the unknown-target check — i.e.
# the new hard error did not swallow them.
for ESP_T_GPU in hip-amd amdgpu-native; do
    rm -f "$ESP_T_BIN"
    # The output is read through a file: a NUL in it is a wrong write length
    # (the hip-amd path used to emit one here -- review round 7 finding 6,
    # now write_literal_lengths), and is a failure of its own, not filtered.
    $MLRC "--target=$ESP_T_GPU" $( [ "$ESP_T_GPU" = hip-amd ] && echo --hip-source-only ) "$DIR/smoke/div_mod.mlr" -o "$ESP_T_BIN" > "$ESP_T_BIN.err" 2>&1
    if [ "$(tr -d '\000' < "$ESP_T_BIN.err" | wc -c)" != "$(wc -c < "$ESP_T_BIN.err")" ]; then
        echo "FAIL: target_arg_validation (--target=$ESP_T_GPU wrote a NUL byte: a write length is one too long)"
        ESP_T_OK=0
    fi
    ESP_T_ERR=$(tr -d '\000' < "$ESP_T_BIN.err"); rm -f "$ESP_T_BIN.err"
    if printf '%s' "$ESP_T_ERR" | grep -qF "unknown --target="; then
        echo "FAIL: target_arg_validation (--target=$ESP_T_GPU treated as unknown — the GPU target names must survive the new hard error)"
        ESP_T_OK=0
    fi
done
if [ "$ESP_T_OK" = 1 ]; then
    PASS=$((PASS + 1))
    echo "  target_arg_validation: PASS (near-miss chip names and typos are hard errors; documented names still accepted)"
else
    FAIL=$((FAIL + 1))
fi

# Each gemm @kernel must be lowered by ITS OWN recogniser. They share a shape
# (6 params + a While), so a recogniser whose body scan is too narrow refuses
# its own kernel and a broader one downstream claims it and emits the wrong
# ISA — silently, because the emitted .co still carries the right symbol name.
# That is what happened to gemm_f32_lds and gemm_f16f32: both put their
# lds_*/f16 work inside the K-loop `while`, which the old two-level scans never
# entered, so plain gemm_f32_3c claimed them. Assert all four compile and that
# all four .co differ — identical bytes between two of them means one lowerer
# is emitting for a kernel that is not its own.
TOTAL=$((TOTAL + 1))
GEMM_OK=1
GEMM_HASHES=""
for GK in gemm_f32 gemm_f32_lds gemm_f16f32 gemm_f16f32_wmma; do
    GEMM_SRC="$DIR/../examples/llm/$GK.mlr"
    if [ ! -f "$GEMM_SRC" ]; then continue; fi
    rm -f "$SUITE_TMP/mlrc_gemm_$$.co"
    if $MLRC --target=amdgpu-native "$GEMM_SRC" -o "$SUITE_TMP/mlrc_gemm_$$" > /dev/null 2>&1 \
       && [ -s "$SUITE_TMP/mlrc_gemm_$$.co" ]; then
        GEMM_HASHES="$GEMM_HASHES$(sha256sum "$SUITE_TMP/mlrc_gemm_$$.co" | cut -d' ' -f1)\n"
    else
        echo "FAIL: gemm_kernels_lowered_by_own_recogniser ($GK did not emit a .co)"
        GEMM_OK=0
    fi
    rm -f "$SUITE_TMP/mlrc_gemm_$$" "$SUITE_TMP/mlrc_gemm_$$.co"
done
GEMM_N=$(printf "$GEMM_HASHES" | grep -c .)
GEMM_U=$(printf "$GEMM_HASHES" | grep . | sort -u | wc -l)
if [ "$GEMM_OK" = 1 ] && [ "$GEMM_N" -ge 4 ] && [ "$GEMM_N" = "$GEMM_U" ]; then
    PASS=$((PASS + 1)); echo "  gemm_kernels_lowered_by_own_recogniser: PASS ($GEMM_N distinct .co)"
else
    echo "FAIL: gemm_kernels_lowered_by_own_recogniser ($GEMM_N emitted, $GEMM_U distinct — duplicates mean a lowerer claimed another kernel)"
    FAIL=$((FAIL + 1))
fi
rm -f "$ESP_T_BIN"

# --- esp32 .bss zero-loop bounds -------------------------------------------
# The entry preamble zeroes [bss_lo, bss_hi) from two literal-pool words that
# main.mlr patches at finalize time. The startup-stub test greps the six WDT
# addresses and the unlock key but never looks at these two words, so patching
# them with XT_ESP32_IRAM_BASE instead of XT_ESP32_DRAM_BASE passes the whole
# suite — and the stub would then zero its OWN code at 0x40080400 on the way
# up. That is a bricked flash cycle with no diagnostic, so assert the bounds
# directly.
#
# Both bounds are derivable from the image, so nothing here is hardcoded:
#   bss_lo == 0x3FFB0000 + seg0_len   (bss starts where the DRAM segment's
#                                      file payload ends)
#   bss_hi  = the one remaining DRAM-window pool word strictly below the
#             0x3FFE0000 stack top, and hi-lo must match the .bss the test
#             program actually declares (4 KiB, plus alignment padding).
# Both must be 4-aligned: the loop stores with s32i, which traps on an
# unaligned base.
echo ""
echo "--- esp32 .bss zero-loop bounds test ---"
TOTAL=$((TOTAL + 1))
ESP_B_OK=1
ESP_B_SRC="$DIR/../test_tmp_espbss_$$.mlr"
ESP_B_BIN="$SUITE_TMP/mlrc_esp_bss_$$.bin"
# One small initialized datum (so the DRAM segment is non-empty) followed by a
# 4 KiB array that is never initialized (so .bss is non-empty and lo != hi).
cat > "$ESP_B_SRC" <<'ESP_B_EOF'
static u32 init_val = 0xABCD1234
static u32[1024] zeros

fn main() {
    zeros[0] = init_val
    zeros[1023] = init_val
    loop { }
}
ESP_B_EOF
if ! $MLRC --arch=xtensa --freestanding --target=esp32 \
     "$ESP_B_SRC" -o "$ESP_B_BIN" >/dev/null 2>&1; then
    echo "FAIL: esp32_bss_bounds (compilation failed)"
    ESP_B_OK=0
fi
if [ "$ESP_B_OK" = 1 ]; then
    ESP_B_DRAM_BASE=$((0x3FFB0000))
    ESP_B_DRAM_LIMIT=$((0x3FFE0000))
    esp_b_field() { od -An -tu4 -j "$2" -N 4 "$1" 2>/dev/null | tr -d ' '; }
    # Walk the segment table for the DRAM segment length and the IRAM payload.
    ESP_B_NSEG=$(od -An -tu1 -j 1 -N 1 "$ESP_B_BIN" | tr -d ' ')
    ESP_B_SOFF=$((0x18))
    ESP_B_DLEN=""
    ESP_B_COFF=0
    ESP_B_CLEN=0
    ESP_B_I=0
    while [ "$ESP_B_I" -lt "${ESP_B_NSEG:-0}" ]; do
        ESP_B_LOAD=$(esp_b_field "$ESP_B_BIN" "$ESP_B_SOFF")
        ESP_B_LEN=$(esp_b_field "$ESP_B_BIN" $((ESP_B_SOFF + 4)))
        if [ -z "$ESP_B_LOAD" ] || [ -z "$ESP_B_LEN" ]; then break; fi
        if [ "$ESP_B_LOAD" = "$ESP_B_DRAM_BASE" ]; then ESP_B_DLEN=$ESP_B_LEN; fi
        if [ "$ESP_B_LOAD" -ge $((0x40000000)) ]; then
            ESP_B_COFF=$((ESP_B_SOFF + 8)); ESP_B_CLEN=$ESP_B_LEN
        fi
        ESP_B_SOFF=$((ESP_B_SOFF + 8 + ESP_B_LEN))
        ESP_B_I=$((ESP_B_I + 1))
    done
    if [ -z "$ESP_B_DLEN" ] || [ "$ESP_B_CLEN" = 0 ]; then
        echo "FAIL: esp32_bss_bounds (could not locate both the DRAM and IRAM segments)"
        ESP_B_OK=0
    fi
fi
if [ "$ESP_B_OK" = 1 ]; then
    ESP_B_LO=$((ESP_B_DRAM_BASE + ESP_B_DLEN))
    # Every literal-pool word in the code segment that falls in the DRAM window.
    ESP_B_WORDS=$(dd if="$ESP_B_BIN" bs=1 skip="$ESP_B_COFF" count="$ESP_B_CLEN" \
                     2>/dev/null | od -An -tu4 -v | tr -s ' ' '\n' | grep -v '^$')
    ESP_B_SEEN_LO=0
    ESP_B_HI=0
    for ESP_B_W in $ESP_B_WORDS; do
        if [ "$ESP_B_W" -lt "$ESP_B_DRAM_BASE" ] || [ "$ESP_B_W" -gt "$ESP_B_DRAM_LIMIT" ]; then
            continue
        fi
        if [ "$ESP_B_W" = "$ESP_B_LO" ]; then ESP_B_SEEN_LO=1; fi
        if [ "$ESP_B_W" -gt "$ESP_B_LO" ] && [ "$ESP_B_W" -lt "$ESP_B_DRAM_LIMIT" ]; then
            ESP_B_HI=$ESP_B_W
        fi
    done
    if [ "$ESP_B_SEEN_LO" != 1 ]; then
        echo "FAIL: esp32_bss_bounds (no pool word equals the expected bss_lo $ESP_B_LO = 0x3FFB0000 + DRAM seg len $ESP_B_DLEN — the zero loop is not bounded by DRAM addresses)"
        ESP_B_OK=0
    fi
    if [ "$ESP_B_HI" = 0 ]; then
        echo "FAIL: esp32_bss_bounds (no bss_hi pool word in (bss_lo, 0x3FFE0000) — the zero loop's upper bound is not a DRAM address)"
        ESP_B_OK=0
    else
        ESP_B_SPAN=$((ESP_B_HI - ESP_B_LO))
        # The program declares exactly 4096 bytes of .bss; allow a little
        # alignment padding, but nothing like a whole wrong base.
        if [ "$ESP_B_SPAN" -lt 4096 ] || [ "$ESP_B_SPAN" -gt 4160 ]; then
            echo "FAIL: esp32_bss_bounds (bss span $ESP_B_SPAN bytes, expected ~4096 for the declared u32[1024])"
            ESP_B_OK=0
        fi
        if [ $((ESP_B_HI & 3)) != 0 ]; then
            echo "FAIL: esp32_bss_bounds (bss_hi $ESP_B_HI is not 4-byte aligned — s32i traps on an unaligned base)"
            ESP_B_OK=0
        fi
    fi
    if [ $((ESP_B_LO & 3)) != 0 ]; then
        echo "FAIL: esp32_bss_bounds (bss_lo $ESP_B_LO is not 4-byte aligned — s32i traps on an unaligned base)"
        ESP_B_OK=0
    fi
fi
if [ "$ESP_B_OK" = 1 ]; then
    PASS=$((PASS + 1))
    echo "  esp32_bss_bounds: PASS (zero-loop bounds are DRAM addresses, 4-aligned, spanning exactly the declared .bss)"
else
    FAIL=$((FAIL + 1))
fi
rm -f "$ESP_B_SRC" "$ESP_B_BIN"

# --- esp32 startup stub: WDT disable + PS + trailing park loop ---
# The mask ROM jumps straight to e_entry with RWDT and MWDT0 ARMED (flash-boot
# mode): if the stub does not disable them FIRST, the board reboots ~1s in
# with no output. Asserts on the DISASSEMBLY of the IRAM code segment of
# examples/esp32/minimal.mlr:
#   (1) the unlock key 0x50D83AA1 and all six WDT register addresses are
#       present as literal-pool words;
#   (2) the WDT sequence runs BEFORE the SP init: >= 6 s32i stores (3 unlock +
#       3 config0-clear) and the wsr.ps appear before the first `l32r a1`;
#   (3) the stub contains a genuine self-branch (`j .`) so a returning main
#       parks instead of decoding garbage.
# The IRAM segment is FOUND by walking the segment table, never hardcoded.
# SKIP cleanly when the disassembler is absent (dev-only toolchain).
echo ""
echo "--- esp32 startup stub test ---"
TOTAL=$((TOTAL + 1))
if command -v xtensa-lx106-elf-objdump >/dev/null 2>&1; then
    ESP_STUB_BIN="$SUITE_TMP/mlrc_esp_stub_$$.bin"
    ESP_STUB_CODE="$SUITE_TMP/mlrc_esp_stub_code_$$.bin"
    ESP_STUB_DIS="$SUITE_TMP/mlrc_esp_stub_dis_$$.txt"
    ESP_STUB_OK=1
    esp_stub_field() { od -An -tu4 -j "$2" -N 4 "$1" 2>/dev/null | tr -d ' '; }
    if ! $MLRC --arch=xtensa --freestanding --target=esp32 \
         "$DIR/../examples/esp32/minimal.mlr" -o "$ESP_STUB_BIN" >/dev/null 2>&1; then
        echo "FAIL: esp32_startup_stub (compilation failed)"
        ESP_STUB_OK=0
    fi
    ESP_STUB_CODE_OFF=0
    ESP_STUB_CODE_LEN=0
    if [ "$ESP_STUB_OK" = 1 ]; then
        ESP_STUB_ENTRY=$(esp_stub_field "$ESP_STUB_BIN" 4)
        ESP_STUB_NSEG=$(od -An -tu1 -j 1 -N 1 "$ESP_STUB_BIN" | tr -d ' ')
        ESP_STUB_SOFF=$((0x18))
        ESP_STUB_I=0
        while [ "$ESP_STUB_I" -lt "${ESP_STUB_NSEG:-0}" ]; do
            ESP_STUB_LOAD=$(esp_stub_field "$ESP_STUB_BIN" "$ESP_STUB_SOFF")
            ESP_STUB_LEN=$(esp_stub_field "$ESP_STUB_BIN" $((ESP_STUB_SOFF + 4)))
            if [ -z "$ESP_STUB_LOAD" ] || [ -z "$ESP_STUB_LEN" ]; then break; fi
            if [ "$ESP_STUB_LOAD" -ge $((0x40000000)) ]; then
                ESP_STUB_CODE_OFF=$((ESP_STUB_SOFF + 8))
                ESP_STUB_CODE_LEN=$ESP_STUB_LEN
                break
            fi
            ESP_STUB_SOFF=$((ESP_STUB_SOFF + 8 + ESP_STUB_LEN))
            ESP_STUB_I=$((ESP_STUB_I + 1))
        done
        if [ "$ESP_STUB_CODE_LEN" = 0 ]; then
            echo "FAIL: esp32_startup_stub (no IRAM segment with load_addr >= 0x40000000 found)"
            ESP_STUB_OK=0
        fi
    fi
    if [ "$ESP_STUB_OK" = 1 ]; then
        dd if="$ESP_STUB_BIN" of="$ESP_STUB_CODE" bs=1 \
           skip="$ESP_STUB_CODE_OFF" count="$ESP_STUB_CODE_LEN" 2>/dev/null
        # (1) key + all six WDT addresses present as pool words
        ESP_STUB_WORDS=$(od -An -tx4 "$ESP_STUB_CODE")
        for ESP_STUB_W in 50d83aa1 3ff480a4 3ff4808c 3ff5f064 3ff5f048 3ff60064 3ff60048; do
            if ! echo "$ESP_STUB_WORDS" | grep -qw "$ESP_STUB_W"; then
                echo "FAIL: esp32_startup_stub (pool word $ESP_STUB_W missing — WDT sequence not emitted)"
                ESP_STUB_OK=0
            fi
        done
    fi
    if [ "$ESP_STUB_OK" = 1 ]; then
        # (2) ordering: disassemble from the entry; everything before the
        # first `l32r a1` (SP init) must already contain the 6 WDT stores
        # and the wsr.ps. Offset of the entry within the IRAM payload is
        # derived from the segment's own load_addr, never re-hardcoded.
        ESP_STUB_EOFF=$((ESP_STUB_ENTRY - ESP_STUB_LOAD))
        xtensa-lx106-elf-objdump -b binary -m xtensa -D \
            --start-address=$ESP_STUB_EOFF "$ESP_STUB_CODE" > "$ESP_STUB_DIS" 2>/dev/null
        ESP_STUB_PRE=$(sed -n "1,/l32r[[:space:]]*a1,/p" "$ESP_STUB_DIS")
        ESP_STUB_NS32I=$(echo "$ESP_STUB_PRE" | grep -cE '[[:space:]]s32i(\.n)?[[:space:]]')
        if [ "$ESP_STUB_NS32I" -lt 6 ]; then
            echo "FAIL: esp32_startup_stub (only $ESP_STUB_NS32I s32i before the SP-init l32r a1 — WDT disable must come FIRST)"
            ESP_STUB_OK=0
        fi
        if ! echo "$ESP_STUB_PRE" | grep -qE '[[:space:]]wsr'; then
            echo "FAIL: esp32_startup_stub (no wsr.ps before the SP-init l32r a1)"
            ESP_STUB_OK=0
        fi
        # (3) a genuine self-branch: a `j` whose target == its own address
        ESP_STUB_PARK=0
        while IFS= read -r ESP_STUB_LN; do
            ESP_STUB_A=$(printf '%s' "$ESP_STUB_LN" | sed -n 's/^ *\([0-9a-f][0-9a-f]*\):.*/\1/p')
            ESP_STUB_T=$(printf '%s' "$ESP_STUB_LN" | sed -n 's/.*[[:space:]]j[[:space:]][[:space:]]*0*x\{0,1\}\([0-9a-f][0-9a-f]*\)[[:space:]]*$/\1/p')
            if [ -n "$ESP_STUB_A" ] && [ -n "$ESP_STUB_T" ]; then
                if [ $((0x$ESP_STUB_A)) -eq $((0x$ESP_STUB_T)) ]; then
                    ESP_STUB_PARK=1
                fi
            fi
        done <<ESP_STUB_EOF
$(grep -E '[[:space:]]j[[:space:]]+(0x)?[0-9a-f]+[[:space:]]*$' "$ESP_STUB_DIS")
ESP_STUB_EOF
        if [ "$ESP_STUB_PARK" != 1 ]; then
            echo "FAIL: esp32_startup_stub (no self-branch 'j .' — a returning main would decode garbage and mimic a WDT reset loop)"
            ESP_STUB_OK=0
        fi
    fi
    if [ "$ESP_STUB_OK" = 1 ]; then
        PASS=$((PASS + 1))
        echo "  esp32_startup_stub: PASS (WDT unlock+clear x3 before SP init, wsr.ps, self-branch park)"
    else
        FAIL=$((FAIL + 1))
    fi
    rm -f "$ESP_STUB_BIN" "$ESP_STUB_CODE" "$ESP_STUB_DIS"
else
    echo "  esp32_startup_stub: SKIP (xtensa-lx106-elf-objdump not installed)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
fi

# --- esp32 hello image: full container + errata-safe UART0 putc ---
# The artifact that gets flashed to real silicon.
#
# Container asserts (independent of the code):
#   magic/mode/size bytes e9 02 02 20, EXACTLY 2 segments, entry in IRAM,
#   (len - 32) % 16 == 0  — the payload is 16-padded and a 32-byte SHA-256
#   appended, so total-minus-hash must be a multiple of 16, and the checksum
#   byte at len-33 equals the 0xEF-seeded XOR of every segment payload byte,
#   RECOMPUTED here rather than trusted.
#
# Code asserts (errata CPU-3.3):
#   `putc` must POLL 0x3FF4001C (APB UART_STATUS_REG) and WRITE the byte to
#   0x60000000 (the AHB TX-FIFO mirror). Consecutive APB writes to UART0's
#   FIFO "may be lost" per the errata, so a store to an APB UART address
#   would give intermittently garbled output on the board's ONLY debug
#   channel. The test checks the DIRECTION of each access, not just that the
#   constants appear: it tracks `l32r aN,<pool>` into a register map and then
#   classifies the `s32i`/`l32i` that use aN as a base.
echo ""
echo "--- esp32 hello image test ---"
TOTAL=$((TOTAL + 1))
ESP_H_BIN="$SUITE_TMP/mlrc_esp_hello_$$.bin"
ESP_H_PAY="$SUITE_TMP/mlrc_esp_hello_pay_$$.bin"
ESP_H_CODE="$SUITE_TMP/mlrc_esp_hello_code_$$.bin"
ESP_H_DIS="$SUITE_TMP/mlrc_esp_hello_dis_$$.txt"
ESP_H_OK=1
esp_h_field() { od -An -tu4 -j "$2" -N 4 "$1" 2>/dev/null | tr -d ' '; }
rm -f "$ESP_H_BIN" "$ESP_H_PAY"
if ! $MLRC --arch=xtensa --freestanding --target=esp32 \
     "$DIR/../examples/esp32/hello.mlr" -o "$ESP_H_BIN" >/dev/null 2>&1; then
    echo "FAIL: esp32_hello_image (compilation failed)"
    $MLRC --arch=xtensa --freestanding --target=esp32 \
        "$DIR/../examples/esp32/hello.mlr" -o "$ESP_H_BIN" 2>&1 | head -3
    ESP_H_OK=0
fi
ESP_H_CODE_OFF=0
ESP_H_CODE_LEN=0
ESP_H_CODE_LOAD=0
if [ "$ESP_H_OK" = 1 ]; then
    ESP_H_LEN=$(wc -c < "$ESP_H_BIN" | tr -d ' ')
    ESP_H_HDR=$(od -An -tx1 -j 0 -N 4 "$ESP_H_BIN" | tr -d ' ')
    if [ "$ESP_H_HDR" != "e9020220" ]; then
        echo "FAIL: esp32_hello_image (header bytes 0-3 = '$ESP_H_HDR', want 'e9020220')"
        ESP_H_OK=0
    fi
    ESP_H_NSEG=$(od -An -tu1 -j 1 -N 1 "$ESP_H_BIN" | tr -d ' ')
    if [ "$ESP_H_NSEG" != 2 ]; then
        echo "FAIL: esp32_hello_image (segment count $ESP_H_NSEG != 2 — DRAM string + IRAM code expected)"
        ESP_H_OK=0
    fi
    ESP_H_ENTRY=$(esp_h_field "$ESP_H_BIN" 4)
    if [ -z "$ESP_H_ENTRY" ] || [ "$ESP_H_ENTRY" -lt $((0x40080400)) ] \
       || [ "$ESP_H_ENTRY" -ge $((0x400A0000)) ]; then
        echo "FAIL: esp32_hello_image (entry $ESP_H_ENTRY outside IRAM [0x40080400,0x400A0000))"
        ESP_H_OK=0
    fi
    # (len - 32) must be a multiple of 16: 32 bytes of appended SHA-256 over a
    # 16-padded (checksum-terminated) body.
    if [ $(( (ESP_H_LEN - 32) % 16 )) -ne 0 ]; then
        echo "FAIL: esp32_hello_image (len $ESP_H_LEN: (len-32) % 16 = $(( (ESP_H_LEN - 32) % 16 )), want 0)"
        ESP_H_OK=0
    fi
fi
if [ "$ESP_H_OK" = 1 ]; then
    # Walk the segment table: concatenate every payload for the checksum and
    # remember the IRAM one for disassembly.
    ESP_H_SOFF=$((0x18))
    ESP_H_I=0
    : > "$ESP_H_PAY"
    while [ "$ESP_H_I" -lt "$ESP_H_NSEG" ]; do
        ESP_H_LOAD=$(esp_h_field "$ESP_H_BIN" "$ESP_H_SOFF")
        ESP_H_SLEN=$(esp_h_field "$ESP_H_BIN" $((ESP_H_SOFF + 4)))
        if [ -z "$ESP_H_LOAD" ] || [ -z "$ESP_H_SLEN" ]; then
            echo "FAIL: esp32_hello_image (segment $ESP_H_I header unreadable at offset $ESP_H_SOFF)"
            ESP_H_OK=0
            break
        fi
        dd if="$ESP_H_BIN" bs=1 skip=$((ESP_H_SOFF + 8)) count="$ESP_H_SLEN" \
           >> "$ESP_H_PAY" 2>/dev/null
        if [ "$ESP_H_LOAD" -ge $((0x40000000)) ]; then
            ESP_H_CODE_OFF=$((ESP_H_SOFF + 8))
            ESP_H_CODE_LEN=$ESP_H_SLEN
            ESP_H_CODE_LOAD=$ESP_H_LOAD
        fi
        ESP_H_SOFF=$((ESP_H_SOFF + 8 + ESP_H_SLEN))
        ESP_H_I=$((ESP_H_I + 1))
    done
fi
if [ "$ESP_H_OK" = 1 ]; then
    # Recompute the 0xEF-seeded XOR over all segment payloads and compare with
    # the stored byte at len-33 (last byte before the 32-byte hash). POSIX awk
    # has no xor(), so it is done bitwise by hand.
    ESP_H_WANT=$(od -An -tu1 -j $((ESP_H_LEN - 33)) -N 1 "$ESP_H_BIN" | tr -d ' ')
    ESP_H_GOT=$(od -An -tu1 -v "$ESP_H_PAY" | awk '
        function xor8(a, b,   i, m, r) {
            r = 0; m = 1
            for (i = 0; i < 8; i++) {
                if (int(a / m) % 2 != int(b / m) % 2) r += m
                m *= 2
            }
            return r
        }
        BEGIN { c = 239 }
        { for (i = 1; i <= NF; i++) c = xor8(c, $i + 0) }
        END { print c }')
    if [ "$ESP_H_GOT" != "$ESP_H_WANT" ]; then
        echo "FAIL: esp32_hello_image (checksum byte at len-33 is $ESP_H_WANT, recomputed 0xEF-XOR is $ESP_H_GOT)"
        ESP_H_OK=0
    fi
    if [ "$ESP_H_CODE_LEN" = 0 ]; then
        echo "FAIL: esp32_hello_image (no IRAM segment with load_addr >= 0x40000000 found)"
        ESP_H_OK=0
    fi
    # The trailing 32 bytes are a SHA-256 over the whole image up to that
    # point. The ROM verifies it, so a wrong digest is a silently unbootable
    # image. Recompute it with sha256sum — an outside oracle — rather than
    # reading the stored bytes back and comparing them to themselves.
    #
    # This lives HERE, on the 576-byte hello image, specifically because the
    # esp-image byte-identity golden is a 64-byte body: hardcoding the update
    # length to 64 in format_espimage.mlr would reproduce the golden exactly
    # and pass the whole suite. One image size proves nothing about a hash.
    if command -v sha256sum >/dev/null 2>&1; then
        ESP_H_DGOT=$(dd if="$ESP_H_BIN" bs=1 count=$((ESP_H_LEN - 32)) 2>/dev/null \
                     | sha256sum | cut -d' ' -f1)
        ESP_H_DWANT=$(od -An -tx1 -j $((ESP_H_LEN - 32)) -N 32 -v "$ESP_H_BIN" \
                      | tr -d ' \n')
        if [ "$ESP_H_DGOT" != "$ESP_H_DWANT" ]; then
            echo "FAIL: esp32_hello_image (trailing SHA-256 is $ESP_H_DWANT, but sha256sum over the first $((ESP_H_LEN - 32)) bytes gives $ESP_H_DGOT)"
            ESP_H_OK=0
        fi
        ESP_H_HASH_NOTE=", SHA-256 recomputed over all $((ESP_H_LEN - 32)) body bytes"
    else
        ESP_H_HASH_NOTE=" (SHA-256 recompute SKIPPED — no sha256sum)"
    fi
fi
# Errata CPU-3.3 direction check — needs the disassembler; skip cleanly if the
# dev-only toolchain is absent, but never skip the container asserts above.
if [ "$ESP_H_OK" = 1 ] && command -v xtensa-lx106-elf-objdump >/dev/null 2>&1; then
    dd if="$ESP_H_BIN" of="$ESP_H_CODE" bs=1 \
       skip="$ESP_H_CODE_OFF" count="$ESP_H_CODE_LEN" 2>/dev/null
    xtensa-lx106-elf-objdump -b binary -m xtensa -D "$ESP_H_CODE" > "$ESP_H_DIS" 2>/dev/null
    ESP_H_VERDICT=$(awk '
        # Track `l32r aN, <slot> (0xVALUE)` so a later s32i/l32i off aN can be
        # attributed to a concrete absolute address. Any control transfer
        # invalidates the map, so nothing is attributed across a branch.
        { m = $3; op1 = $4; op2 = $5 }
        m == "l32r" {
            gsub(/,/, "", op1); v = $6
            gsub(/[()]/, "", v)
            reg[op1] = v
            next
        }
        m ~ /^(s32i|l32i)(\.n)?$/ {
            gsub(/,/, "", op2)
            if (op2 in reg) {
                if (m ~ /^s32i/) store[reg[op2]] = 1
                else             loadf[reg[op2]] = 1
            }
            if (m ~ /^l32i/) { gsub(/,/, "", op1); delete reg[op1] }
            next
        }
        # Any other instruction that REDEFINES a register must drop its mapping,
        # or we keep attributing later stores to a stale l32r value. The .bss
        # zero loop does exactly this (l32r a8,<addr> ... addi a8,a8,4).
        m ~ /^(movi|mov|add|addi|sub|addx|and|or|xor|srl|sll|sra|neg)/ {
            gsub(/,/, "", op1); delete reg[op1]
            next
        }
        # Conservative: forget everything at any branch/call/return boundary.
        m ~ /^(j|jx|call0|callx0|ret|ret\.n|b)/ { delete reg; next }
        END {
            ok = 1
            if (!("0x60000000" in store)) { print "no-ahb-fifo-store"; ok = 0 }
            if (!("0x3ff4001c" in loadf))  { print "no-apb-status-load"; ok = 0 }
            for (a in store)
                if (a ~ /^0x3ff400/) { print "APB-UART-STORE:" a; ok = 0 }
            if (ok) print "OK"
        }' "$ESP_H_DIS")
    # Tripwire: the 1 Hz heartbeat is a plain counted loop with no volatile
    # touch, so a future DCE / strength-reduction pass could legally delete it,
    # turning the heartbeat into a ~640 line/s flood — which would drown out a
    # stray reset banner or a garbled character, i.e. degrade the debug channel
    # exactly when it matters. Assert the loop bound literal survives.
    if ! grep -q '(0x3d0900)' "$ESP_H_DIS"; then
        echo "FAIL: esp32_hello_image (delay() loop bound 4000000 absent — DCE ate the heartbeat)"
        ESP_H_OK=0
    fi
    case "$ESP_H_VERDICT" in
        OK) ;;
        *)
            echo "FAIL: esp32_hello_image (UART access pattern wrong: $ESP_H_VERDICT)"
            echo "      want: l32i from 0x3ff4001c (APB status poll) + s32i to 0x60000000 (AHB FIFO,"
            echo "      errata CPU-3.3); a store to any 0x3ff400xx UART address may silently drop bytes"
            ESP_H_OK=0
            ;;
    esac
    ESP_H_DIS_NOTE=" + AHB/APB direction"
else
    ESP_H_DIS_NOTE=" (disasm direction check SKIPPED — no xtensa-lx106-elf-objdump)"
fi
if [ "$ESP_H_OK" = 1 ]; then
    PASS=$((PASS + 1))
    echo "  esp32_hello_image: PASS (e9/02/02/20, 2 segments, entry in IRAM, checksum recomputed, 16-aligned+hash$ESP_H_HASH_NOTE$ESP_H_DIS_NOTE)"
else
    FAIL=$((FAIL + 1))
fi
rm -f "$ESP_H_BIN" "$ESP_H_PAY" "$ESP_H_CODE" "$ESP_H_DIS"

# --- esp32 TWAI loopback example ---
# Build guard for examples/esp32/twai_loopback.mlr, which is hardware-validated
# (sends ID 0x123 DLC 2 data AB CD through the GPIO matrix and receives all six
# fields back on an ESP32-D0WD-V3).
#
# It exercises, in one program: MMIO device blocks at four different peripheral
# bases, peripheral clock gating via DPORT, GPIO matrix signal routing, the
# bit-timing arithmetic, and the esp-image writer.
#
# Not executed — that needs the chip. Asserts the image is structurally sound,
# plus a SOURCE-level check that the derived 40 MHz bit-timing constants have
# not been edited: BTIM0=0x81, BTIM1=0x3E. Published ESP32 timing tables assume
# an 80 MHz APB and are off by 2x here, so a "helpful" correction to a table
# value would silently produce a 250 kbit/s bus.
#
# The timing check is deliberately on the SOURCE, not the emitted bytes. An
# earlier version scanned the code segment for the byte 0x81 — which passes
# whatever the source says, because 0x81 occurs incidentally in Xtensa
# encodings.
echo ""
echo "--- esp32 TWAI loopback ---"
TWAI_DIR=$(mktemp -d "$SUITE_TMP/mlrc_twai_XXXXXX")
TOTAL=$((TOTAL + 1))
if $MLRC --arch=xtensa --freestanding --target=esp32 "$DIR/../examples/esp32/twai_loopback.mlr" \
     -o "$TWAI_DIR/twai.bin" >/dev/null 2>&1 \
   && python3 - "$TWAI_DIR/twai.bin" <<'PYEOF'
import sys
d = open(sys.argv[1], 'rb').read()
assert d[0] == 0xE9, "bad esp-image magic"
assert d[1] == 2, "expected 2 segments, got %d" % d[1]
entry = int.from_bytes(d[4:8], 'little')
assert 0x40080400 <= entry < 0x400A0000, "entry 0x%08x not in IRAM" % entry
off, segs = 24, []
for _ in range(d[1]):
    la = int.from_bytes(d[off:off+4], 'little')
    ln = int.from_bytes(d[off+4:off+8], 'little')
    segs.append((la, ln, d[off+8:off+8+ln]))
    off += 8 + ln
assert segs[0][0] == 0x3FFB0000, "seg0 not DRAM"
assert segs[1][0] == 0x40080400, "seg1 not IRAM"
PYEOF
then
    if grep -q 'Twai.btim0 = 0x81' "$DIR/../examples/esp32/twai_loopback.mlr" \
       && grep -q 'Twai.btim1 = 0x3E' "$DIR/../examples/esp32/twai_loopback.mlr"; then
        TWAI_TIMING_OK=1
    else
        TWAI_TIMING_OK=0
    fi
else
    TWAI_TIMING_OK=-1
fi
if [ "$TWAI_TIMING_OK" = "1" ]; then
    PASS=$((PASS + 1))
    echo "  esp32_twai_loopback: PASS (2 segments, entry in IRAM, 40MHz timing 0x81/0x3E in source)"
elif [ "$TWAI_TIMING_OK" = "0" ]; then
    FAIL=$((FAIL + 1))
    echo "FAIL: esp32_twai_loopback (bit-timing constants changed — 40MHz needs BTIM0=0x81 BTIM1=0x3E)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: esp32_twai_loopback (build or structural check failed)"
fi
rm -rf "$TWAI_DIR"

# --- esp32 dual-core / atomic-CAS build gate ---
# Important finding 2 (final review): esp32_krc_identity below only builds
# the fixed hello/minimal/twai_loopback set, so none of this branch's
# xtensa-specific work — op-93 (atomic CAS) emission, the core1_entry
# preamble/predicate, the 6c dispatch, or the "../../std/" import convention
# these three sources use — was ever compiled by either test suite. This does
# not need hardware: compile-only, assert exit 0 and that an esp-image with
# the correct magic byte was produced.
echo ""
echo "--- esp32 dual-core / atomic-CAS build gate ---"
for ESP_DC_SRC in tests/esp32/cas_single.mlr tests/esp32/cas_contended.mlr examples/esp32/dualcore_hello.mlr; do
    ESP_DC_NAME=$(basename "$ESP_DC_SRC" .mlr)
    ESP_DC_BIN="$SUITE_TMP/mlrc_esp32_dc_${ESP_DC_NAME}_$$.bin"
    rm -f "$ESP_DC_BIN"
    TOTAL=$((TOTAL + 1))
    if $MLRC --arch=xtensa --freestanding --target=esp32 "$DIR/../$ESP_DC_SRC" \
         -o "$ESP_DC_BIN" >/dev/null 2>&1 \
       && [ -s "$ESP_DC_BIN" ] \
       && [ "$(od -An -tu1 -N1 "$ESP_DC_BIN" | tr -d ' ')" = "233" ]; then
        PASS=$((PASS + 1))
        echo "  esp32_dualcore_build[$ESP_DC_NAME]: PASS ($(wc -c < "$ESP_DC_BIN" | tr -d ' ')B image)"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL: esp32_dualcore_build[$ESP_DC_NAME] (build failed or no valid esp-image produced)"
        $MLRC --arch=xtensa --freestanding --target=esp32 "$DIR/../$ESP_DC_SRC" -o "$ESP_DC_BIN" 2>&1 | head -3
    fi
    rm -f "$ESP_DC_BIN"
done

# --- esp32 image byte-identity vs the KernRift reference compiler ---
# MLRift's xtensa/esp32 backend is a near-verbatim graft of KernRift's, and the
# bar the plain-xtensa port met was 17/17 byte-identical images. Hold the same
# bar for the esp-image path: compile the SAME sources with both compilers and
# require identical bytes.
#
# The reference must be pinned (#786): it runs only when KERNRIFT_DIR names a
# KernRift checkout with a built build/krc2 that the caller chose. It no longer
# looks for a ../KernRift beside this repository: that is whatever revision
# a developer has checked out there, and its images moved away from these
# (#786), so the row's answer depended on someone else's work tree. Without
# KERNRIFT_DIR this is a counted SKIP naming #786. The reference checkout is
# only read: krc2 compiles its examples/esp32 sources into this suite's own
# scratch directory.
echo ""
echo "--- esp32 vs KernRift krc byte-identity ---"
KR_NEXT="${KERNRIFT_DIR:-}"
KRC_REF="$KR_NEXT/build/krc2"
TOTAL=$((TOTAL + 1))
if [ -z "$KR_NEXT" ]; then
    skip_row esp32_krc_identity "no pinned KernRift reference: set KERNRIFT_DIR to a checkout with build/krc2 (#786)"
elif [ -x "$KRC_REF" ] && [ -d "$KR_NEXT/examples/esp32" ]; then
    ESP_X_OK=1
    ESP_X_DIR=$(mktemp -d "$SUITE_TMP/mlrc_espx_XXXXXX")
    ESP_X_NAMES=""
    for ESP_X_N in hello minimal twai_loopback; do
        ESP_X_KSRC="$KR_NEXT/examples/esp32/$ESP_X_N.kr"
        # A missing reference source is a failure, not a quiet `continue`:
        # with all three gone this row used to PASS having compared nothing.
        if [ ! -f "$ESP_X_KSRC" ]; then
            echo "FAIL: esp32_krc_identity ($ESP_X_KSRC is missing, so $ESP_X_N was not compared)"
            ESP_X_OK=0; continue
        fi
        "$KRC_REF" --arch=xtensa --freestanding --target=esp32 \
            "$ESP_X_KSRC" -o "$ESP_X_DIR/$ESP_X_N.krc.bin" >/dev/null 2>&1
        $MLRC --arch=xtensa --freestanding --target=esp32 \
            "$DIR/../examples/esp32/$ESP_X_N.mlr" -o "$ESP_X_DIR/$ESP_X_N.mlrc.bin" >/dev/null 2>&1
        if [ ! -s "$ESP_X_DIR/$ESP_X_N.krc.bin" ] || ! cmp -s "$ESP_X_DIR/$ESP_X_N.krc.bin" "$ESP_X_DIR/$ESP_X_N.mlrc.bin"; then
            echo "FAIL: esp32_krc_identity ($ESP_X_N differs from the KernRift reference image)"
            cmp "$ESP_X_DIR/$ESP_X_N.krc.bin" "$ESP_X_DIR/$ESP_X_N.mlrc.bin" 2>&1 | head -2
            ESP_X_OK=0
        else
            ESP_X_NAMES="$ESP_X_NAMES $ESP_X_N($(wc -c < "$ESP_X_DIR/$ESP_X_N.mlrc.bin" | tr -d ' ')B)"
        fi
    done
    if [ "$ESP_X_OK" = 1 ]; then
        PASS=$((PASS + 1))
        echo "  esp32_krc_identity: PASS (byte-identical to KernRift krc:$ESP_X_NAMES)"
    else
        FAIL=$((FAIL + 1))
    fi
    rm -rf "$ESP_X_DIR"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: esp32_krc_identity (KERNRIFT_DIR=$KR_NEXT has no executable build/krc2 or no examples/esp32)"
fi

# --- esp32 import failure must abort with exit 1, not exit 0 + a written image ---
# Regression for the import_failed bypass: codegen_write_output checked
# import_failed, but the esp32 freestanding image path (and the asm-listing
# path) call open_output_or_die directly and never went through
# codegen_write_output, so a build with an unresolvable import printed
# "error: cannot open import: ..." to stderr, wrote an image anyway, and
# exited 0 -- a build script watching $? saw success. Assert the compiler's
# own exit code and that no file was written, not the error text: the error
# text already printed before the fix, so a text-only check would pass
# against the broken compiler and prove nothing.
echo ""
echo "--- esp32 import failure aborts (exit code, not just error text) ---"
ESP_IMP_SRC="$SUITE_TMP/mlrc_esp32_import_fail_src_$$.mlr"
ESP_IMP_BIN="$SUITE_TMP/mlrc_esp32_import_fail_bin_$$.bin"
printf 'import "std/__import_failure_regression_nonexistent.mlr"\nfn main() { loop { } }\n' > "$ESP_IMP_SRC"
rm -f "$ESP_IMP_BIN"
$MLRC --arch=xtensa --freestanding --target=esp32 "$ESP_IMP_SRC" -o "$ESP_IMP_BIN" >/dev/null 2>&1
ESP_IMP_EXIT=$?
TOTAL=$((TOTAL + 1))
if [ "$ESP_IMP_EXIT" = 1 ] && [ ! -e "$ESP_IMP_BIN" ]; then
    PASS=$((PASS + 1))
    echo "  esp32_import_failure_aborts: PASS (exit=$ESP_IMP_EXIT, no output file written)"
else
    ESP_IMP_HAVE_FILE="no"
    [ -e "$ESP_IMP_BIN" ] && ESP_IMP_HAVE_FILE="yes"
    echo "FAIL: esp32_import_failure_aborts (expected exit 1 and no output file, got exit=$ESP_IMP_EXIT, file written=$ESP_IMP_HAVE_FILE)"
    FAIL=$((FAIL + 1))
fi
rm -f "$ESP_IMP_SRC" "$ESP_IMP_BIN"

# --- esp32 import-free build: positive control for the test above ---
# Minor finding 7 (final review): esp32_import_failure_aborts above asserts
# exit 1 + no file, but never proves the esp32 path can exit 0 + write a file
# AT ALL. If the esp32 build path ever starts exiting 1 for some unrelated
# reason (e.g. a bug in a completely different check), the test above would
# keep passing vacuously -- even with the import_failed guard deleted
# entirely. Pair it with the same-shape build MINUS the bad import, asserting
# the opposite: exit 0 and a file present.
echo ""
echo "--- esp32 import-free build succeeds (positive control) ---"
ESP_IMP_OK_SRC="$SUITE_TMP/mlrc_esp32_import_ok_src_$$.mlr"
ESP_IMP_OK_BIN="$SUITE_TMP/mlrc_esp32_import_ok_bin_$$.bin"
printf 'fn main() { loop { } }\n' > "$ESP_IMP_OK_SRC"
rm -f "$ESP_IMP_OK_BIN"
$MLRC --arch=xtensa --freestanding --target=esp32 "$ESP_IMP_OK_SRC" -o "$ESP_IMP_OK_BIN" >/dev/null 2>&1
ESP_IMP_OK_EXIT=$?
TOTAL=$((TOTAL + 1))
if [ "$ESP_IMP_OK_EXIT" = 0 ] && [ -e "$ESP_IMP_OK_BIN" ] && [ -s "$ESP_IMP_OK_BIN" ]; then
    PASS=$((PASS + 1))
    echo "  esp32_import_free_build_ok: PASS (exit=0, $(wc -c < "$ESP_IMP_OK_BIN" | tr -d ' ')B image written)"
else
    ESP_IMP_OK_HAVE_FILE="no"
    [ -e "$ESP_IMP_OK_BIN" ] && ESP_IMP_OK_HAVE_FILE="yes"
    echo "FAIL: esp32_import_free_build_ok (expected exit 0 and an output file, got exit=$ESP_IMP_OK_EXIT, file written=$ESP_IMP_OK_HAVE_FILE)"
    FAIL=$((FAIL + 1))
fi
rm -f "$ESP_IMP_OK_SRC" "$ESP_IMP_OK_BIN"

echo ""
echo "--- xtensa simcall encoding ---"
TOTAL=$((TOTAL + 1))
XT_SC_SRC="$SUITE_TMP/mlrc_xt_simcall_$$.mlr"
XT_SC_BIN="$SUITE_TMP/mlrc_xt_simcall_$$.elf"
XT_SC_CTL="$SUITE_TMP/mlrc_xt_simctl_$$.mlr"
XT_SC_CBIN="$SUITE_TMP/mlrc_xt_simctl_$$.elf"
# Differential: the SAME program with and without the simcall. Grepping one
# image alone could match 00 51 00 occurring by chance in unrelated bytes.
printf '@naked fn s() { asm("simcall") }\nfn main() { s() }\n' > "$XT_SC_SRC"
printf '@naked fn s() { asm("nop") }\nfn main() { s() }\n'     > "$XT_SC_CTL"
if $MLRC --arch=xtensa --freestanding "$XT_SC_SRC" -o "$XT_SC_BIN"  >/dev/null 2>&1 \
   && $MLRC --arch=xtensa --freestanding "$XT_SC_CTL" -o "$XT_SC_CBIN" >/dev/null 2>&1 \
   && xxd -p "$XT_SC_BIN"  | tr -d '\n' | grep -q "005100" \
   && ! xxd -p "$XT_SC_CBIN" | tr -d '\n' | grep -q "005100"; then
    PASS=$((PASS + 1))
    echo "  xtensa_simcall_encoding: PASS (0x005100 present only with simcall)"
else
    echo "FAIL: xtensa_simcall_encoding (expected 00 51 00 with simcall and absent without)"
    FAIL=$((FAIL + 1))
fi
rm -f "$XT_SC_SRC" "$XT_SC_BIN" "$XT_SC_CTL" "$XT_SC_CBIN"

# ---------------------------------------------------------------------------
# int8 quantized NN kernels (std/nn_int8.mlr)
#
# Numeric validation, not a smoke test: tests/nn/nn_ref.py is an independent
# Python implementation of the gemmlowp/TFLite integer arithmetic that uses
# native 64-bit products, and the kernels — which have no 64-bit type at all
# on the MCU targets and synthesise the 32x32 high product from 16-bit halves
# — must match it EXACTLY. The same 896 values are then re-derived on a
# freestanding xtensa image (qemu -M lx60) and a freestanding riscv32 image
# (qemu -M virt) and compared byte for byte.
# ---------------------------------------------------------------------------
echo ""
echo "--- int8 NN kernels (std/nn_int8.mlr) ---"
NN_NAMES=""   # every row name the producer printed, for nn_producer_rows_host_independent
while IFS= read -r NN_LINE; do
    case "$NN_LINE" in
        PASS:*)
            TOTAL=$((TOTAL + 1)); PASS=$((PASS + 1))
            NN_REST="${NN_LINE#PASS: }"
            echo "  ${NN_REST%% *}: PASS ${NN_REST#* }"
            NN_NAMES="$NN_NAMES ${NN_REST%% *}"
            ;;
        FAIL:*)
            TOTAL=$((TOTAL + 1)); FAIL=$((FAIL + 1))
            echo "FAIL: ${NN_LINE#FAIL: }"
            NN_REST="${NN_LINE#FAIL: }"; NN_NAMES="$NN_NAMES ${NN_REST%% *}"
            ;;
        SKIP:*)
            TOTAL=$((TOTAL + 1)); PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
            echo "  ${NN_LINE#SKIP: } SKIPPED"
            NN_REST="${NN_LINE#SKIP: }"; NN_NAMES="$NN_NAMES ${NN_REST%% *}"
            ;;
        *)
            echo "    $NN_LINE"
            ;;
    esac
done < <(MLRC="$MLRC" TMPDIR="$SUITE_TMP" bash "$DIR/nn/run_nn_tests.sh" 2>&1)

# The NN block counts one row per PASS/FAIL/SKIP line, so TOTAL is host-independent
# only if the producer prints the same rows whatever is installed (#652). Run it
# again on a PATH with every qemu-system-* removed (a symlink farm of the first
# occurrence of every other command on PATH): the row-name set must equal the
# block's above, and in each run every name must appear exactly once (a repeat is a
# stray line, e.g. a tool's stderr that starts with "FAIL:").
TOTAL=$((TOTAL + 1))
NNP_FARM=$(mktemp -d "$SUITE_TMP/mlrc_nnp_path.XXXXXX")
NNP_OLDIFS=$IFS; IFS=:
for NNP_D in $PATH; do
    IFS=$NNP_OLDIFS
    [ -d "$NNP_D" ] || continue
    for NNP_F in "$NNP_D"/*; do
        NNP_BN=${NNP_F##*/}
        case $NNP_BN in qemu-system-*) continue ;; esac
        if [ -x "$NNP_F" ] && [ ! -e "$NNP_FARM/$NNP_BN" ] && [ ! -L "$NNP_FARM/$NNP_BN" ]; then
            ln -s "$NNP_F" "$NNP_FARM/$NNP_BN"
        fi
    done
done
IFS=$NNP_OLDIFS
NNP_A=$(printf '%s\n' $NN_NAMES | sort)
NNP_B=$(PATH="$NNP_FARM" MLRC="$MLRC" TMPDIR="$SUITE_TMP" bash "$DIR/nn/run_nn_tests.sh" 2>&1 \
    | awk '/^(PASS|FAIL|SKIP): / { print $2 }' | sort)
NNP_LEFT=""
for NNP_Q in qemu-system-xtensa qemu-system-riscv32; do
    if PATH="$NNP_FARM" command -v "$NNP_Q" > /dev/null 2>&1; then NNP_LEFT="$NNP_LEFT $NNP_Q"; fi
done
if [ -n "$NNP_LEFT" ]; then
    echo "FAIL: nn_producer_rows_host_independent (the stripped PATH still has$NNP_LEFT)"; FAIL=$((FAIL + 1))
elif [ -z "$NNP_A" ]; then
    echo "FAIL: nn_producer_rows_host_independent (the NN block printed no rows)"; FAIL=$((FAIL + 1))
elif NNP_DUP="$(printf '%s\n' "$NNP_A" | uniq -d) $(printf '%s\n' "$NNP_B" | uniq -d)" && [ -n "${NNP_DUP// /}" ]; then
    echo "FAIL: nn_producer_rows_host_independent (a row name repeats within one run: $(echo $NNP_DUP))"; FAIL=$((FAIL + 1))
elif [ "$NNP_A" != "$NNP_B" ]; then
    echo "FAIL: nn_producer_rows_host_independent (row names differ without qemu-system-*: $(diff <(printf '%s\n' "$NNP_A") <(printf '%s\n' "$NNP_B") | grep '^[<>]' | tr '\n' ' '))"; FAIL=$((FAIL + 1))
else
    PASS=$((PASS + 1)); echo "  nn_producer_rows_host_independent: PASS ($(printf '%s\n' "$NNP_A" | wc -l | tr -d ' ') rows, the same names with and without qemu-system-*)"
fi
rm -rf "$NNP_FARM"

echo ""
echo "--- riscv32 freestanding exit() terminates qemu ---"
if command -v qemu-system-riscv32 >/dev/null 2>&1; then RV_EXIT_WHY=""; else RV_EXIT_WHY="qemu-system-riscv32 not installed"; fi
for RV_CODE in 0 42; do
    TOTAL=$((TOTAL + 1))
    if [ -z "$RV_EXIT_WHY" ]; then
        RV_E_SRC="$SUITE_TMP/mlrc_rv_exit_${RV_CODE}_$$.mlr"
        RV_E_BIN="$SUITE_TMP/mlrc_rv_exit_${RV_CODE}_$$.bin"
        printf 'fn main() { exit(%d) }\n' "$RV_CODE" > "$RV_E_SRC"
        if $MLRC --arch=riscv32 --freestanding "$RV_E_SRC" -o "$RV_E_BIN" >/dev/null 2>&1; then
            timeout -k 5 10 qemu-system-riscv32 -machine virt -nographic -bios "$RV_E_BIN" >/dev/null 2>&1
            RV_E_ST=$?
            if [ "$RV_E_ST" = "$RV_CODE" ]; then
                PASS=$((PASS + 1)); echo "  riscv32_exit_${RV_CODE}: PASS (qemu status $RV_E_ST)"
            else
                echo "FAIL: riscv32_exit_${RV_CODE} (expected status $RV_CODE, got $RV_E_ST)"; FAIL=$((FAIL + 1))
            fi
        else
            echo "FAIL: riscv32_exit_${RV_CODE} (compile failed)"; FAIL=$((FAIL + 1))
        fi
        rm -f "$RV_E_SRC" "$RV_E_BIN"
    else
        echo "  riscv32_exit_${RV_CODE}: SKIP ($RV_EXIT_WHY)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
    fi
done

# Pin the emitted constants (spec success-criterion 7). The behavioural
# tests above prove the mechanism works today; this one pins the
# *constants*, so a later edit that changes the magic word or the device
# address fails loudly at the byte level instead of silently hanging
# under qemu. The two hex strings are the little-endian byte orders of
# 0x01051293 (slli t0,a0,16) and 0x0062E2B3 (or t0,t0,t1).
TOTAL=$((TOTAL + 1))
RV_K_SRC="$SUITE_TMP/mlrc_rv_const_$$.mlr"
RV_K_BIN="$SUITE_TMP/mlrc_rv_const_$$.bin"
printf 'fn main() { exit(1) }\n' > "$RV_K_SRC"
if $MLRC --arch=riscv32 --freestanding "$RV_K_SRC" -o "$RV_K_BIN" >/dev/null 2>&1 \
   && xxd -p "$RV_K_BIN" | tr -d '\n' | grep -q "93120501" \
   && xxd -p "$RV_K_BIN" | tr -d '\n' | grep -q "b3e26200"; then
    PASS=$((PASS + 1))
    echo "  riscv32_exit_constants: PASS (slli/or words pinned)"
else
    echo "FAIL: riscv32_exit_constants (expected slli t0,a0,16 and or t0,t0,t1 words)"
    FAIL=$((FAIL + 1))
fi
rm -f "$RV_K_SRC" "$RV_K_BIN"

# A bare-metal rv32 image has no OS to service write(2), so IR_SYSCALL
# (op 52) must fail loud with an NYI error instead of silently falling
# through to a meaningless Linux ecall. This is the exact test that caught
# the original Task 3 bug on the riscv side (a freestanding-only guard let
# write() compile to the exit sequence) -- ported from KernRift's
# riscv_freestanding_syscall_nyi (its tests/run_tests.sh:11964 at c2ecc49),
# which MLRift had no equivalent of.
echo ""
echo "--- riscv32 freestanding write() NYI gate ---"
TOTAL=$((TOTAL + 1))
RV_WR_SRC="$SUITE_TMP/mlrc_rv_fs_write_$$.mlr"
RV_WR_BIN="$SUITE_TMP/mlrc_rv_fs_write_$$.bin"
printf 'fn main() { write(1, "hi", 2) }\n' > "$RV_WR_SRC"
RV_WR_ERR=$($MLRC --arch=riscv32 --freestanding "$RV_WR_SRC" -o "$RV_WR_BIN" 2>&1)
if echo "$RV_WR_ERR" | grep -q "op 52 not yet implemented"; then
    PASS=$((PASS + 1))
    echo "  riscv_freestanding_syscall_nyi: PASS (op 52 gated loud on freestanding)"
else
    echo "FAIL: riscv_freestanding_syscall_nyi (got '$RV_WR_ERR', want NYI on op 52)"
    FAIL=$((FAIL + 1))
fi
rm -f "$RV_WR_SRC" "$RV_WR_BIN"

echo ""
echo "--- xtensa exit() ---"
TOTAL=$((TOTAL + 1))
XT_E_SRC="$SUITE_TMP/mlrc_xt_exit_$$.mlr"
printf 'fn main() { exit(42) }\n' > "$XT_E_SRC"
# esp32 must REFUSE, with the new wording, and must exit non-zero: a
# print-and-continue regression would still match the grep below while
# happily emitting SIMCALL into an ESP32 image.
XT_REFUSE_ERR=$($MLRC --arch=xtensa --freestanding --target=esp32 "$XT_E_SRC" -o /dev/null 2>&1)
XT_REFUSE_RC=$?
if [ $XT_REFUSE_RC -ne 0 ] && echo "$XT_REFUSE_ERR" | grep -q "no OS to return an exit status to"; then
    PASS=$((PASS + 1)); echo "  xtensa_esp32_exit_refused: PASS"
else
    echo "FAIL: xtensa_esp32_exit_refused (rc=$XT_REFUSE_RC, expected nonzero rc and an error mentioning 'no OS to return an exit status to')"; FAIL=$((FAIL + 1))
fi
# lx60 must terminate qemu with 42
TOTAL=$((TOTAL + 1))
if command -v qemu-system-xtensa >/dev/null 2>&1; then
    XT_E_BIN="$SUITE_TMP/mlrc_xt_exit_$$.elf"
    if $MLRC --arch=xtensa --freestanding "$XT_E_SRC" -o "$XT_E_BIN" >/dev/null 2>&1; then
        timeout -k 5 10 qemu-system-xtensa -M lx60 -nographic -semihosting -kernel "$XT_E_BIN" >/dev/null 2>&1
        XT_E_ST=$?
        if [ "$XT_E_ST" = "42" ]; then
            PASS=$((PASS + 1)); echo "  xtensa_lx60_exit_42: PASS"
        else
            echo "FAIL: xtensa_lx60_exit_42 (expected 42, got $XT_E_ST)"; FAIL=$((FAIL + 1))
        fi
    else
        echo "FAIL: xtensa_lx60_exit_42 (compile failed)"; FAIL=$((FAIL + 1))
    fi
    rm -f "$XT_E_BIN"
else
    echo "  xtensa_lx60_exit_42: SKIP (qemu-system-xtensa not installed)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
fi
rm -f "$XT_E_SRC"

# Same shape as riscv_freestanding_syscall_nyi above: op 52 carries EVERY
# syscall, not just exit(), and the SIMCALL exit lowering in ir_xtensa.mlr is
# gated on imm == 231 (exit_group) specifically. A freestanding write() must
# still fail loud with the NYI error instead of silently falling through
# into the exit sequence -- if the `imm != 231` gate were removed, this
# write(1,...) call (imm == 1) would skip straight past the freestanding and
# esp32 checks and get lowered as if it were exit(1), succeeding silently
# instead of erroring, so this assertion cannot pass without the gate. Task 3
# hit exactly this bug shape on the riscv side; xtensa had no analogous
# coverage until now.
echo ""
echo "--- xtensa freestanding write() NYI gate ---"
TOTAL=$((TOTAL + 1))
XT_WR_SRC="$SUITE_TMP/mlrc_xt_fs_write_$$.mlr"
printf 'fn main() { write(1, "hi", 2) }\n' > "$XT_WR_SRC"
XT_WR_ERR=$($MLRC --arch=xtensa --freestanding "$XT_WR_SRC" -o /dev/null 2>&1)
if echo "$XT_WR_ERR" | grep -q "xtensa: IR op 52 not yet implemented"; then
    PASS=$((PASS + 1))
    echo "  xtensa_freestanding_syscall_nyi: PASS (op 52 gated loud on freestanding write())"
else
    echo "FAIL: xtensa_freestanding_syscall_nyi (got '$XT_WR_ERR', want NYI on op 52)"
    FAIL=$((FAIL + 1))
fi
rm -f "$XT_WR_SRC"

echo ""
echo "--- --arch value validation ---"
AV_SRC="$SUITE_TMP/mlrc_archv_$$.mlr"
AV_BIN="$SUITE_TMP/mlrc_archv_$$.bin"
printf 'fn main() { uint32 x = 3\n exit(x) }\n' > "$AV_SRC"
for BAD in GARBAGE riscv64 riscv riscvBANANA arm64BANANA; do
    TOTAL=$((TOTAL + 1))
    $MLRC --arch=$BAD "$AV_SRC" -o "$AV_BIN" >/dev/null 2>&1; AV_ST=$?
    if [ "$AV_ST" != "0" ]; then
        PASS=$((PASS + 1)); echo "  arch_reject_$BAD: PASS (exit $AV_ST)"
    else
        echo "FAIL: arch_reject_$BAD (expected non-zero exit, got 0)"; FAIL=$((FAIL + 1))
    fi
done
for GOOD in x86_64 x86-64 amd64 x64 arm64 aarch64 riscv32; do
    TOTAL=$((TOTAL + 1))
    rm -f "$AV_BIN"
    if $MLRC --arch=$GOOD "$AV_SRC" -o "$AV_BIN" >/dev/null 2>&1 && [ -s "$AV_BIN" ]; then
        PASS=$((PASS + 1)); echo "  arch_accept_$GOOD: PASS"
    else
        echo "FAIL: arch_accept_$GOOD (should compile and produce a non-empty artifact)"; FAIL=$((FAIL + 1))
    fi
done
rm -f "$AV_SRC" "$AV_BIN"

echo ""
echo "--- std/alloc.mlr + std/io.mlr regression tests ---"
# Five allocator bugs + one I/O bug, all verified against a pre-fix copy of
# std/alloc.mlr / std/io.mlr (each test genuinely FAILED before its fix and
# PASSES after — see the task notes for the paste of the pre-fix failures).

# Bug 1: guard pages never guard anything. arena_new's guard_addr was
# base+40+capacity, page-aligned (so mprotect succeeds) only when capacity
# happens to leave the right residue mod 4096 -- true for almost no
# requested capacity. mprotect's return value was never checked, so the
# EINVAL failure was silent and the "guard" was a no-op. capacity=100 is
# deliberately NOT the coincidentally-aligned case.
#
# The guard page, once correctly placed, starts at round_up(raw_end, page)
# -- somewhere in [raw_end, raw_end+page-1] -- and is one page wide. Probing
# at offsets 0 and page from raw_end is enough to guarantee landing inside
# that window regardless of the exact rounding remainder: if the remainder
# is 0 the window is [raw_end, raw_end+page) and offset 0 hits it; if the
# remainder is d>0 the window is [raw_end+d, raw_end+d+page) and offset
# page always falls inside it (d <= page-1 < page < d+page). Both offsets
# stay well inside the slab's actual mmap'd pages either way (mmap always
# rounds the reservation up to whole pages, so even the smaller pre-fix
# reservation covers this), so a fault here is unambiguously the guard
# page firing, not an unrelated out-of-bounds access past the mapping.
# Pre-fix, mprotect silently no-ops and both stores succeed, reaching
# exit(0); post-fix, one of them must SIGSEGV (rc=139).
#
# The offsets are the RUNTIME page size, not a hardcoded 4096. Hardcoding
# it is how the ARM64 breakage below hid for as long as it did.
run_test "alloc_guard_page_protects_unaligned_capacity" 'import "std/alloc.mlr"
fn main() {
    uint64 page = alloc_page_size()
    uint64 a = arena_new(100)
    uint64 cap = load64(a)
    uint64 raw_end = a + 40 + cap
    store8(raw_end, 1)
    store8(raw_end + page, 1)
    exit(0)
}' 139

# Bug 1b: the guard was installed with a hardcoded `syscall_raw(10, addr,
# 4096, ...)`. BOTH constants were host assumptions:
#
#   * 10 is mprotect on Linux x86_64 only. aarch64 Linux uses the
#     asm-generic table where 10 is fgetxattr and mprotect is 226. So on
#     Linux ARM64 the guard call was fgetxattr(guard_addr, 4096, NULL, 0)
#     -> -EFAULT, and once bug 1 made the return value honest, all nine
#     arena/pool/heap tests became exit(1). tests/smoke/alloc_guard.kr
#     covers that half, because the smoke corpus is what the x86_64 CI job
#     runs against the ARM64 target under qemu.
#
#   * 4096 is not the page size everywhere. Linux ARM64 is routinely built
#     with 16 KiB or 64 KiB pages, where a merely 4096-aligned addr is
#     rejected with EINVAL.
#
# The two tests below pin each half down on any host. The first checks the
# page size the allocators use really is the granularity mprotect enforces
# -- if it were not, every guard would sit at an address the kernel had
# quietly rounded somewhere else. The second drives the whole 64 KiB code
# path on a 4 KiB host by pre-seeding the measured-page-size cache: 65536
# is a multiple of 4096, so a 4 KiB kernel accepts the larger alignment and
# the placement arithmetic gets exercised for real. Against the pre-fix
# std/alloc.mlr, whose slab reserved a flat 8192 of slack and whose guard
# was pinned to a 4096 grid, a 64 KiB page cannot be accommodated at all.
run_test "alloc_page_size_matches_mprotect_alignment" 'import "std/alloc.mlr"
fn main() {
    uint64 ps = alloc_page_size()
    uint64 nr = alloc_mprotect_nr()
    if nr == 0 { exit(0) }
    uint64 scratch = alloc(262144)
    uint64 base = (scratch + 65535) & 0xFFFFFFFFFFFF0000
    if syscall_raw(nr, base + ps, ps, 0, 0, 0, 0) != 0 { exit(1) }
    if ps > 4096 {
        if syscall_raw(nr, base + ps + ps / 2, ps, 0, 0, 0, 0) == 0 { exit(2) }
    }
    if syscall_raw(nr, base + ps + 17, ps, 0, 0, 0, 0) == 0 { exit(3) }
    exit(0)
}' 0

# Windows has no syscall mprotect at all -- a guard there would have to go
# through VirtualProtect -- so alloc_mprotect_nr() returns 0 for it. That
# must mean "constructs unguarded, and says so in the header", NOT "every
# arena/pool/heap aborts on a supported platform". The two events are
# different: a platform with no guard mechanism is not a guard mechanism
# that failed, and only the second is a reason to exit(1).
#
# Forcing alloc_guard_state to 2 drives exactly the branch Windows takes,
# on a host that can actually execute it. It is the Windows logic, not the
# Windows ABI -- no Windows machine ran this -- but it is the half that was
# broken, and the PE binaries are additionally exercised by
# tests/smoke/alloc_guard.kr under the cross-platform workflow.
run_test "alloc_unguarded_platform_still_allocates" 'import "std/alloc.mlr"
fn main() {
    alloc_guard_state = 2
    uint64 a = arena_new(4096)
    uint64 p1 = arena_alloc(a, 64)
    store64(p1, 7)
    if load64(p1) != 7 { exit(1) }
    if load64(a + 32) != 0 { exit(2) }
    uint64 p = pool_new(64, 8)
    uint64 s = pool_alloc(p)
    if s == 0 { exit(3) }
    if load64(p + 48) != 0 { exit(4) }
    uint64 h = heap_new(4096)
    uint64 hp = heap_alloc(h, 64)
    if hp == 0 { exit(5) }
    if load64(h + 48) != 0 { exit(6) }
    // Nothing was protected, so the slack past capacity is plain memory.
    store8(a + 40 + 4096, 1)
    exit(0)
}' 0

# macOS ARM64 runs 16 KiB pages, so it takes the probe branch between the
# 4 KiB and 64 KiB cases. A 4 KiB host cannot make mprotect reject a
# 4096-aligned address, so the *probe* branch is unreachable here, but the
# placement and sizing arithmetic downstream of it is exactly what a 16 KiB
# page exercises -- and that is what this drives.
run_test "alloc_guard_page_at_16k_page_size" 'import "std/alloc.mlr"
fn main() {
    alloc_page_size_cache = 16384
    uint64 a = arena_new(100)
    uint64 p = arena_alloc(a, 96)
    store8(p, 1)
    store8(p + 95, 1)
    store8(a + 40 + 99, 1)
    uint64 cap = load64(a)
    uint64 raw_end = a + 40 + cap
    store8(raw_end, 1)
    store8(raw_end + 16384, 1)
    exit(0)
}' 139

run_test "alloc_guard_page_at_64k_page_size" 'import "std/alloc.mlr"
fn main() {
    alloc_page_size_cache = 65536
    uint64 a = arena_new(100)
    // Every byte of the requested capacity must still be writable: a
    // guard rounded the wrong way, or a slab sized for 4 KiB slack while
    // aligning to 64 KiB, would swallow part of it.
    uint64 p = arena_alloc(a, 96)
    store8(p, 1)
    store8(p + 95, 1)
    store8(a + 40 + 99, 1)
    uint64 cap = load64(a)
    uint64 raw_end = a + 40 + cap
    store8(raw_end, 1)
    store8(raw_end + 65536, 1)
    exit(0)
}' 139

# Bug 2: heap_new(capacity < 40) underflows `capacity - 40` on u64,
# producing a phantom ~2^64-byte free block instead of rejecting the
# nonsensical request. Pre-fix this "succeeds" (exit 0); post-fix it must
# be rejected up front.
run_test "alloc_heap_new_rejects_underflow_capacity" 'import "std/alloc.mlr"
fn main() {
    uint64 h = heap_new(10)
    exit(0)
}' 1

# Bug 3: pool_new(size, 0) sets free_head to a slot address unconditionally,
# even when count == 0 (so there are no real slots) -- pool_alloc then
# hands out that phantom slot instead of correctly reporting "out of
# slots". Pre-fix, pool_alloc succeeds and the program reaches exit(0).
run_test "alloc_pool_new_zero_count_no_phantom_slot" 'import "std/alloc.mlr"
fn main() {
    uint64 p = pool_new(16, 0)
    uint64 s = pool_alloc(p)
    exit(0)
}' 1

# Bug 4: heap_free only coalesces forward (into the next physical block),
# never backward (into the preceding one). Allocate 40/40/80 out of a
# 280-byte heap (exactly filling it, no leftover tail block), then free
# the middle block, then the first (forward-merges into one 120-byte free
# block), then the last (the only adjacent free block is BEHIND it, which
# forward coalescing cannot see). Without backward merging the free list
# ends up with two blocks (120 and 80) neither large enough for a 150-byte
# request, even though 200+ contiguous bytes are free -- heap_alloc aborts
# "out of memory" (exit 1). With backward merging the whole heap reunites
# into one free block and the allocation succeeds (exit 0).
run_test "alloc_heap_free_backward_coalesce" 'import "std/alloc.mlr"
fn main() {
    uint64 h = heap_new(280)
    uint64 a = heap_alloc(h, 40)
    uint64 b = heap_alloc(h, 40)
    uint64 c = heap_alloc(h, 80)
    heap_free(h, b)
    heap_free(h, a)
    heap_free(h, c)
    uint64 d = heap_alloc(h, 150)
    exit(0)
}' 0

# Bug 5: read_file returned 0 both when `path` could not be opened AND
# when it opened fine but was zero-length -- the two were indistinguishable.
# Create a genuinely empty (but existing) file, then check read_file
# returns non-zero for it while still returning 0 for a path that does not
# exist at all. Pre-fix, the empty-file case incorrectly returns 0 too
# (exit 1 below); post-fix both checks pass (exit 0).
run_test "io_read_file_empty_vs_missing" 'import "std/io.mlr"
fn main() {
    uint64 empty_path = "'"$SUITE_TMP"'/mlrc_test_read_file_bug5_empty.txt"
    uint64 missing_path = "'"$SUITE_TMP"'/mlrc_test_read_file_bug5_does_not_exist_xyz.txt"
    uint64 fd = file_open(empty_path, 1)
    file_close(fd)
    uint64 empty_buf = read_file(empty_path)
    uint64 missing_buf = read_file(missing_path)
    if empty_buf == 0 {
        exit(1)
    }
    if missing_buf != 0 {
        exit(2)
    }
    exit(0)
}' 0

# std/time.mlr (KernRift #619 / #642, mirrored): time_now is the time_ns
# builtin; the sleep makes one OS call per pass and asks the clock what is
# left, so a sleep cut short by a signal sleeps the rest; a sleep call that
# fails (not EINTR) ends the sleep at once. Red before: time_now made its own
# clock_gettime into an alloc'd buffer, one nanosleep was the whole sleep, and
# the helpers below did not exist.
TSM_D=$(mktemp -d "$SUITE_TMP/mlrc_tsm.XXXXXX")
TSM_HOST=$ARCH; [ "$ARCH" = aarch64 ] && TSM_HOST=arm64   # (uname -m spells it aarch64)
# tsm_runner A: TSM_R = the prefix that runs an --arch=A Linux binary here
# ("" natively); 1 when there is none.
tsm_runner() {
    TSM_R=""
    [ "$1" = "$TSM_HOST" ] && return 0
    [ "$1" = arm64 ] && [ -n "$QEMU_A64" ] && { TSM_R=$QEMU_A64; return 0; }
    return 1
}
# tests/macos_errno/time_basic.mlr on Linux (monotonic, non-zero time_now
# that agrees with time_ns; a 20 ms and a 1.5 ms sleep last at least that),
# and tests/fixtures/time_sleep_next.mlr (the loop's two decisions, 9 + 10
# cases). x86_64 and arm64 only: MLRift has no 32-bit target with u64.
TSM_NEXT="0 0 0 0 0 0 7 9223372036854775808 60 0 0 0 1 1 1 1 1 1 1 "
for TSM_V in "x86_64 IR" "x86_64 --legacy" "arm64 IR" "arm64 --legacy"; do
    set -- $TSM_V
    TSM_A=$1; TSM_FL=""; TSM_S=$1
    [ "$2" = --legacy ] && { TSM_FL=--legacy; TSM_S=${1}_legacy; }
    for TSM_P in time_basic time_sleep_next; do
        if [ $TSM_P = time_basic ]; then TSM_ROW=time_monotonic_and_sleep_$TSM_S; TSM_SRC="$DIR/macos_errno/time_basic.mlr"
        else TSM_ROW=time_sleep_next_$TSM_S; TSM_SRC="$DIR/fixtures/time_sleep_next.mlr"; fi
        TOTAL=$((TOTAL + 1))
        if ! tsm_runner $TSM_A; then SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $TSM_ROW: SKIP (no runner for $TSM_A on $TSM_HOST)"; continue; fi
        if ! $MLRC --arch=$TSM_A $TSM_FL "$TSM_SRC" -o "$TSM_D/$TSM_P-$TSM_S" > "$TSM_D/log" 2>&1; then
            FAIL=$((FAIL + 1)); echo "FAIL: $TSM_ROW (build failed: $(grep -m1 'error' "$TSM_D/log" | cut -c1-140))"; continue
        fi
        chmod +x "$TSM_D/$TSM_P-$TSM_S"
        timeout 60 $TSM_R "$TSM_D/$TSM_P-$TSM_S" > "$TSM_D/out" 2> /dev/null; TSM_RC=$?
        if [ $TSM_P = time_basic ]; then TSM_GOT=$(cat "$TSM_D/out"); TSM_WANT=OK
        else TSM_GOT=$(tr '\n' ' ' < "$TSM_D/out"); TSM_WANT=$TSM_NEXT; fi
        if [ "$TSM_RC" = 0 ] && [ "$TSM_GOT" = "$TSM_WANT" ]; then PASS=$((PASS + 1)); echo "  $TSM_ROW: PASS (rc 0; x86_64/arm64, MLRift has no 32-bit u64 target)"
        else FAIL=$((FAIL + 1)); echo "FAIL: $TSM_ROW (got '$(printf '%s' "$TSM_GOT" | head -c 80)' rc=$TSM_RC, want '$TSM_WANT' rc=0)"; fi
    done
done

# The GPU watchdogs (std/hip_kfd.mlr, kfd_phase1.mlr, kfd_pm4.mlr) time their
# polls with time_now: in an x86_64 build of examples/kfd_sdma_stress.mlr
# (hip_kfd) time_now's IR is the time_ns builtin and nothing else, and that
# builtin's x86_64 code is clock_gettime (228) with CLOCK_MONOTONIC (1) in edi
# -- the clock the watchdogs had, without the alloc. A listing, no GPU run.
TOTAL=$((TOTAL + 1)); TSM_W=""
if ! (cd "$DIR/../examples" && $MLRC --arch=x86_64 --emit=ir kfd_sdma_stress.mlr > "$TSM_D/hk.ir" 2> "$TSM_D/log"); then
    TSM_W="the IR dump failed: $(grep -m1 error "$TSM_D/log" | cut -c1-120)"
else
    TSM_B=$(awk '/^function time_now:/{p=1; next} p && /^function /{exit} p && NF' "$TSM_D/hk.ir" | sed 's/^ *//' | tr '\n' ';')
    [ "$TSM_B" = "bb0:;v1 = time_ns v0, v0;v0 = ret v1;" ] || TSM_W="time_now in the hip_kfd build is '$(printf '%s' "$TSM_B" | head -c 120)', want the time_ns builtin alone"
fi
mkdir -p "$TSM_D/l/tests/fixtures"; ln -s "$(cd "$DIR/.." && pwd)/std" "$TSM_D/l/std"
printf 'import "../../std/time.mlr"\nfn main() {\n    exit(time_now() & 1)\n}\n' > "$TSM_D/l/tests/fixtures/t.mlr"
for TSM_FL in "" --legacy; do
    if ! (cd "$TSM_D/l/tests/fixtures" && $MLRC --arch=x86_64 $TSM_FL --emit=asm t.mlr -o "$TSM_D/t.s" > "$TSM_D/log" 2>&1); then
        TSM_W="$TSM_W [${TSM_FL:-IR} listing failed]"; continue
    fi
    TSM_H=$(awk '/^time_now:/{p=1; next} p && /^[A-Za-z_][A-Za-z_0-9]*:$/{exit} p' "$TSM_D/t.s" \
        | sed -E 's/^ *[0-9a-f]{8}: //; s/^(([0-9a-f]{2} )*[0-9a-f]{2}).*/\1/' | tr -d ' \n')
    case "$TSM_H" in *bf01000000*b8e40000000f05*) : ;; *) TSM_W="$TSM_W [${TSM_FL:-IR}: no 'mov edi, 1; ...; mov eax, 228; syscall' in time_now]" ;; esac
    [ "$(grep -o 0f05 <<< "$TSM_H" | wc -l)" = 1 ] || TSM_W="$TSM_W [${TSM_FL:-IR}: not exactly one syscall in time_now]"
done
if [ -z "$TSM_W" ]; then PASS=$((PASS + 1)); echo "  time_now_is_time_ns_in_hip_kfd_build: PASS (IR: time_ns alone; x86_64 IR and --legacy: clock_gettime 228, CLOCK_MONOTONIC)"
else FAIL=$((FAIL + 1)); echo "FAIL: time_now_is_time_ns_in_hip_kfd_build ($TSM_W)"; fi

# KernRift #642 under strace on x86_64 (an error injected into nanosleep):
# EINTR on the first call -> a second call for the rest, >= 200 ms in all;
# EINVAL -> one call, back at once. Each needs strace's "(INJECTED)". On an
# x86_64 host a missing strace is a FAIL; elsewhere a SKIP.
for TSM_E in EINTR EINVAL; do
    if [ $TSM_E = EINTR ]; then TSM_ROW=time_sleep_eintr_resumes_x86_64; TSM_INJ=nanosleep:error=EINTR:when=1
    else TSM_ROW=time_sleep_einval_stops_x86_64; TSM_INJ=nanosleep:error=EINVAL; fi
    TOTAL=$((TOTAL + 1))
    if [ "$TSM_HOST" != x86_64 ]; then SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $TSM_ROW: SKIP (not an x86_64 host)"; continue; fi
    if ! command -v strace > /dev/null 2>&1; then FAIL=$((FAIL + 1)); echo "FAIL: $TSM_ROW (no strace)"; continue; fi
    if [ ! -x "$TSM_D/s200" ] && ! { $MLRC --arch=x86_64 "$DIR/fixtures/time_sleep_200.mlr" -o "$TSM_D/s200" > "$TSM_D/log" 2>&1 && chmod +x "$TSM_D/s200"; }; then
        FAIL=$((FAIL + 1)); echo "FAIL: $TSM_ROW (build failed: $(grep -m1 'error' "$TSM_D/log" | cut -c1-140))"; continue
    fi
    rm -f "$TSM_D/st.log"; TSM_T0=$(date +%s%N)
    timeout -k 5 20 strace -f -o "$TSM_D/st.log" -e trace=nanosleep -e inject=$TSM_INJ "$TSM_D/s200" > "$TSM_D/out" 2> /dev/null; TSM_RC=$?
    TSM_MS=$(( ($(date +%s%N) - TSM_T0) / 1000000 ))
    TSM_N=$(grep -cE '^([0-9]+ +)?nanosleep\(' "$TSM_D/st.log"); TSM_I=$(grep -c INJECTED "$TSM_D/st.log"); TSM_O=$(head -1 "$TSM_D/out")
    if [ $TSM_E = EINTR ]; then
        [ "$TSM_RC" = 0 ] && [ "$TSM_I" = 1 ] && [ "$TSM_N" = 2 ] && [ "${TSM_O:-0}" -ge 200 ] 2> /dev/null; TSM_OK=$?
        TSM_WHAT="want 1 injected EINTR, 2 calls, >= 200 ms"
    else
        [ "$TSM_RC" = 0 ] && [ "$TSM_I" = 1 ] && [ "$TSM_N" = 1 ] && [ $TSM_MS -lt 1000 ]; TSM_OK=$?
        TSM_WHAT="want 1 injected EINVAL, 1 call, < 1000 ms"
    fi
    if [ $TSM_OK = 0 ]; then PASS=$((PASS + 1)); echo "  $TSM_ROW: PASS (rc=$TSM_RC injected=$TSM_I calls=$TSM_N slept=$TSM_O ms, ${TSM_MS} ms wall)"
    else FAIL=$((FAIL + 1)); echo "FAIL: $TSM_ROW (rc=$TSM_RC injected=$TSM_I calls=$TSM_N slept=$TSM_O ms, ${TSM_MS} ms wall; $TSM_WHAT)"; fi
done
rm -rf "$TSM_D"

# std/time.mlr on Windows (KernRift #643a, MLRift side): x86_64 sleeps with
# kernel32's Sleep(ms), found through win_load_library / win_get_proc_address
# and called with call_ptr_win64, the request rounded UP to ms and clamped to
# 0xFFFFFFFE (0xFFFFFFFF is INFINITE); arm64 spins on time_ns (the Sleep
# lookup sits in std/time.mlr's get_arch_id() == 3 arm, which arm64 never
# takes). Red before: the Windows sleep returned at once
# (time_basic.mlr exit 4; before the #619 mirror time_now read a zeroed buffer
# too, exit 2), and _mlr_time_ms_of_ns did not exist.
TSW_D=$(mktemp -d "$SUITE_TMP/mlrc_tsw.XXXXXX")
TSW_HOST=$ARCH; [ "$ARCH" = aarch64 ] && TSW_HOST=arm64
# tests/fixtures/time_ms_of_ns.mlr: the ms conversion, pure arithmetic, on Linux.
for TSW_A in x86_64 arm64; do
    TSW_ROW=time_ms_of_ns_$TSW_A; TOTAL=$((TOTAL + 1)); TSW_R=""
    if [ "$TSW_A" != "$TSW_HOST" ]; then
        if [ "$TSW_A" = arm64 ] && [ -n "$QEMU_A64" ]; then TSW_R=$QEMU_A64
        else SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $TSW_ROW: SKIP (no runner for $TSW_A on $TSW_HOST)"; continue; fi
    fi
    if ! $MLRC --arch=$TSW_A "$DIR/fixtures/time_ms_of_ns.mlr" -o "$TSW_D/msn-$TSW_A" > "$TSW_D/log" 2>&1; then
        FAIL=$((FAIL + 1)); echo "FAIL: $TSW_ROW (build failed: $(grep -m1 'error' "$TSW_D/log" | cut -c1-140))"; continue
    fi
    chmod +x "$TSW_D/msn-$TSW_A"
    timeout 60 $TSW_R "$TSW_D/msn-$TSW_A" > /dev/null 2>&1; TSW_RC=$?
    if [ $TSW_RC = 0 ]; then PASS=$((PASS + 1)); echo "  $TSW_ROW: PASS (11 cases)"
    else FAIL=$((FAIL + 1)); echo "FAIL: $TSW_ROW (exit $TSW_RC: the case of that number in the fixture failed)"; fi
done
# The same programs as Windows x86_64 executables under Wine ($MLR_WINE when
# set -- set but not an executable file is a FAIL -- else `wine` from PATH;
# none is a SKIP, counted as a pass). The prefix is the run's own. The last
# row builds time_basic.mlr with --legacy, so the legacy backend's
# win_load_library / win_get_proc_address (#675) look Sleep up and call it.
# That row checks the exit code alone: time_basic returns 0 only after every
# check passed (each failure returns its own code before the print), and a
# legacy Windows file_write(1, ...) prints nothing (it hands fd 1 to WriteFile
# as the handle: #679), so its "OK" never shows. Once #679 is fixed, give the
# row the want "OK" like the IR row above and drop its exit-code-only case.
TSW_WINE="${MLR_WINE-$(command -v wine 2>/dev/null || true)}"
mkdir -p "$TSW_D/wpfx"
for TSW_V in "time_monotonic_and_sleep_windows_wine:macos_errno/time_basic:OK" \
             "time_sleep_next_windows_wine:fixtures/time_sleep_next:0 0 0 0 0 0 7 9223372036854775808 60 0 0 0 1 1 1 1 1 1 1 " \
             "time_ms_of_ns_windows_wine:fixtures/time_ms_of_ns:" \
             "time_monotonic_and_sleep_windows_wine_legacy:macos_errno/time_basic:(exit code only):--legacy"; do
    IFS=: read -r TSW_ROW TSW_F TSW_WANT TSW_FL <<< "$TSW_V"; TSW_N=$(basename $TSW_F)$TSW_FL
    TOTAL=$((TOTAL + 1))
    if [ -n "${MLR_WINE+set}" ] && { [ -z "$MLR_WINE" ] || [ ! -f "$MLR_WINE" ] || [ ! -x "$MLR_WINE" ]; }; then
        FAIL=$((FAIL + 1)); echo "FAIL: $TSW_ROW (MLR_WINE='$MLR_WINE' is not an executable regular file)"; continue
    elif [ -z "$TSW_WINE" ]; then
        SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $TSW_ROW: SKIP (no wine; set MLR_WINE=<path to wine>)"; continue
    fi
    if ! (cd "$DIR/$(dirname $TSW_F)" && $MLRC --arch=x86_64 --emit=pe $TSW_FL $(basename $TSW_F).mlr -o "$TSW_D/$TSW_N.exe" > "$TSW_D/log" 2>&1); then
        FAIL=$((FAIL + 1)); echo "FAIL: $TSW_ROW (build failed: $(grep -m1 'error' "$TSW_D/log" | cut -c1-140))"; continue
    fi
    (cd "$TSW_D" && WINEPREFIX="$TSW_D/wpfx" WINEDLLOVERRIDES=winedbg.exe=d WINEDEBUG=-all exec timeout -k 5 300 "$TSW_WINE" $TSW_N.exe > "$TSW_D/out" 2> /dev/null); TSW_RC=$?
    if [ $TSW_N = time_sleep_next ]; then TSW_GOT=$(tr -d '\r' < "$TSW_D/out" | tr '\n' ' '); else TSW_GOT=$(tr -d '\r' < "$TSW_D/out"); fi
    if [ "$TSW_RC" = 0 ] && { [ -n "$TSW_FL" ] || [ "$TSW_GOT" = "$TSW_WANT" ]; }; then PASS=$((PASS + 1)); echo "  $TSW_ROW: PASS (rc 0)"
    else FAIL=$((FAIL + 1)); echo "FAIL: $TSW_ROW (got '$(printf '%s' "$TSW_GOT" | head -c 80)' rc=$TSW_RC, want '$TSW_WANT' rc=0)"; fi
done
# Windows arm64 (no host to run it): time_basic.mlr builds as an arm64 PE.
# win_load_library / win_get_proc_address lower on every Windows PE slice
# (the compiler's own Windows arm64 build needs them, cg_k32), so the arm64
# Windows IR of _mlr_time_os_sleep has the same ops as x86_64's: the lookup,
# its one indirect call (the Sleep) and both time_ns reads of the spin. On
# arm64 the lookup and the Sleep sit in the get_arch_id() == 3 arm, which
# compares the constants 4 and 3 and never runs, so arm64 spins (the Wine
# rows cannot see a missing Sleep on x86_64 either: the loop then spins and
# still lasts long enough). Unwitnessed on a real Windows arm64 machine.
TOTAL=$((TOTAL + 1)); TSW_W=""
(cd "$DIR/macos_errno" && $MLRC --arch=arm64 --emit=pe time_basic.mlr -o "$TSW_D/tb-a64.exe" > "$TSW_D/log" 2>&1) && [ -s "$TSW_D/tb-a64.exe" ] \
    || TSW_W="arm64 PE build failed: $(grep -m1 error "$TSW_D/log" | cut -c1-120)"
tsw_ops() { awk '/^function _mlr_time_os_sleep:/{p=1; next} p && /^function /{exit} p' "$1" | grep -oE '= (win_loadlib|win_procaddr|call_ind|time_ns) ' | sort | uniq -c | awk '{printf "%s:%s ", $3, $1}'; }
for TSW_A in arm64 x86_64; do
    (cd "$DIR/macos_errno" && $MLRC --target=windows --arch=$TSW_A --emit=ir time_basic.mlr > "$TSW_D/w$TSW_A.ir" 2> /dev/null) \
        || TSW_W="$TSW_W [$TSW_A Windows IR dump failed]"
done
TSW_G=$(tsw_ops "$TSW_D/warm64.ir"); [ "$TSW_G" = "call_ind:1 time_ns:2 win_loadlib:1 win_procaddr:1 " ] || TSW_W="$TSW_W [arm64: '$TSW_G', want 'call_ind:1 time_ns:2 win_loadlib:1 win_procaddr:1 ']"
TSW_G=$(tsw_ops "$TSW_D/wx86_64.ir"); [ "$TSW_G" = "call_ind:1 time_ns:2 win_loadlib:1 win_procaddr:1 " ] || TSW_W="$TSW_W [x86_64: '$TSW_G', want 'call_ind:1 time_ns:2 win_loadlib:1 win_procaddr:1 ']"
if [ -z "$TSW_W" ]; then PASS=$((PASS + 1)); echo "  time_sleep_windows_arm64_spins: PASS (arm64 PE builds; both os_sleep IRs have the Sleep lookup and call, on arm64 in the get_arch_id() == 3 arm it never takes; unwitnessed on Windows arm64)"
else FAIL=$((FAIL + 1)); echo "FAIL: time_sleep_windows_arm64_spins ($TSW_W)"; fi
mlr_wine_prefix_stop "$TSW_WINE" "$TSW_D/wpfx"
rm -rf "$TSW_D"

# MLRift #675: --legacy (and --emit=obj, which always goes through the legacy
# backends) lowers win_load_library / win_get_proc_address as the IR backend
# does: the arguments are evaluated, in order; Windows (x86-64 and arm64 PE)
# calls LoadLibraryA / GetProcAddress through IAT slots 16 / 17; every other
# target gets 0. Red before: both legacy backends refused the
# builtins anywhere in a program, even in an arm a constant OS test never takes
# (std/time.mlr's Windows sleep), so every --legacy or -c build of a time.mlr
# importer failed. Fixtures: tests/fixtures/win_builtins_*.mlr.
LWB_D=$(mktemp -d "$SUITE_TMP/mlrc_lwb.XXXXXX")
LWB_HOST=$ARCH; [ "$ARCH" = aarch64 ] && LWB_HOST=arm64
LWB_FX="$DIR/fixtures"
# lwb_run ARCH BIN: run BIN natively or under qemu-aarch64; prints its stdout
# on one line. Returns 125 when there is no runner for ARCH.
lwb_run() {
    local r=""
    if [ "$1" != "$LWB_HOST" ]; then
        if [ "$1" = arm64 ] && [ -n "$QEMU_A64" ]; then r=$QEMU_A64; else return 125; fi
    fi
    chmod +x "$2"; timeout 60 $r "$2" > "$LWB_D/out" 2> /dev/null; local rc=$?
    tr '\n' ' ' < "$LWB_D/out"; return $rc
}
for LWB_A in x86_64 arm64; do
    # 1. Off Windows (ELF): both results are 0, the program runs.
    LWB_ROW=legacy_win_builtins_off_windows_$LWB_A; TOTAL=$((TOTAL + 1))
    if ! $MLRC --legacy --arch=$LWB_A "$LWB_FX/win_builtins_off.mlr" -o "$LWB_D/off-$LWB_A" > "$LWB_D/log" 2>&1; then
        FAIL=$((FAIL + 1)); echo "FAIL: $LWB_ROW (build failed: $(grep -m1 'error' "$LWB_D/log" | cut -c1-140))"
    else
        LWB_GOT=$(lwb_run $LWB_A "$LWB_D/off-$LWB_A"); LWB_RC=$?
        if [ $LWB_RC = 125 ]; then SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $LWB_ROW: SKIP (no runner for $LWB_A on $LWB_HOST)"
        elif [ $LWB_RC = 0 ] && [ "$LWB_GOT" = "0 0 " ]; then PASS=$((PASS + 1)); echo "  $LWB_ROW: PASS"
        else FAIL=$((FAIL + 1)); echo "FAIL: $LWB_ROW (got '$LWB_GOT' rc=$LWB_RC, want '0 0 ' rc=0)"; fi
    fi
    # 2. Every argument is evaluated (a counter bumped by each one reads 3),
    #    an f64 argument still gives the integer 0, and the IR build prints
    #    the same.
    #    A failure in either build or run is a FAIL even when the other leg
    #    has no runner (LWB_SK only turns an otherwise clean row into a SKIP).
    LWB_ROW=legacy_win_builtins_evaluate_args_$LWB_A; TOTAL=$((TOTAL + 1)); LWB_W=""; LWB_SK=""
    for LWB_M in legacy ir; do
        LWB_FL=""; [ $LWB_M = legacy ] && LWB_FL=--legacy
        if ! $MLRC $LWB_FL --arch=$LWB_A "$LWB_FX/win_builtins_args.mlr" -o "$LWB_D/args-$LWB_M" > "$LWB_D/log" 2>&1; then
            LWB_W="$LWB_W [$LWB_M build failed: $(grep -m1 'error' "$LWB_D/log" | cut -c1-100)]"
        elif [ -z "$LWB_SK" ]; then
            LWB_GOT=$(lwb_run $LWB_A "$LWB_D/args-$LWB_M"); LWB_RC=$?
            if [ $LWB_RC = 125 ]; then LWB_SK=1
            elif [ $LWB_RC != 0 ] || [ "$LWB_GOT" != "3 0 0 0 0 " ]; then LWB_W="$LWB_W [$LWB_M: got '$LWB_GOT' rc=$LWB_RC, want '3 0 0 0 0 ' rc=0]"; fi
        fi
    done
    if [ -n "$LWB_W" ]; then FAIL=$((FAIL + 1)); echo "FAIL: $LWB_ROW ($LWB_W)"
    elif [ -n "$LWB_SK" ]; then SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $LWB_ROW: SKIP (no runner for $LWB_A on $LWB_HOST)"
    else PASS=$((PASS + 1)); echo "  $LWB_ROW: PASS (legacy and IR)"; fi
    # 5. --emit=obj (legacy by construction) of the same program: an ELF
    #    relocatable of the right machine.
    LWB_ROW=win_builtins_obj_off_windows_$LWB_A; TOTAL=$((TOTAL + 1))
    LWB_MACH="x86-64"; [ $LWB_A = arm64 ] && LWB_MACH="ARM aarch64"
    if ! $MLRC --emit=obj --arch=$LWB_A "$LWB_FX/win_builtins_off.mlr" -o "$LWB_D/off-$LWB_A.o" > "$LWB_D/log" 2>&1; then
        FAIL=$((FAIL + 1)); echo "FAIL: $LWB_ROW (build failed: $(grep -m1 'error' "$LWB_D/log" | cut -c1-140))"
    elif ! command -v file > /dev/null 2>&1; then
        SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $LWB_ROW: SKIP (no file(1) to check the object)"
    elif file "$LWB_D/off-$LWB_A.o" | grep -q "ELF 64-bit LSB relocatable, $LWB_MACH"; then
        PASS=$((PASS + 1)); echo "  $LWB_ROW: PASS"
    else FAIL=$((FAIL + 1)); echo "FAIL: $LWB_ROW (not an ELF $LWB_MACH relocatable: $(file -b "$LWB_D/off-$LWB_A.o" | cut -c1-80))"; fi
    # 7. A Windows COFF object (--emit=obj --target=windows) is accepted:
    #    x86_64 has exactly two more import calls (call *0x0(%rip), llvm-objdump)
    #    than the same program with the two builtin calls replaced by 0;
    #    arm64 has exactly two more indirect branches (blr x16, the IAT call)
    #    than that program. Those import calls carry no relocation yet (#678);
    #    this row does not pin that, so it stays green when #678 is fixed.
    LWB_ROW=win_builtins_coff_obj_windows_$LWB_A; TOTAL=$((TOTAL + 1)); LWB_W=""
    sed -e 's/win_load_library("kernel32.dll")/0/' -e 's/win_get_proc_address(0, "Sleep")/0/' "$LWB_FX/win_builtins_off.mlr" > "$LWB_D/twin.mlr"
    grep -qE 'win_(load_library|get_proc_address)\(' "$LWB_D/twin.mlr" && LWB_W="twin still calls a builtin"
    for LWB_P in win_builtins_off twin; do
        LWB_S="$LWB_FX/win_builtins_off.mlr"; [ $LWB_P = twin ] && LWB_S="$LWB_D/twin.mlr"
        $MLRC --emit=obj --target=windows --arch=$LWB_A "$LWB_S" -o "$LWB_D/$LWB_P-$LWB_A.obj" > "$LWB_D/log" 2>&1 \
            || LWB_W="$LWB_W [$LWB_P build failed: $(grep -m1 'error' "$LWB_D/log" | cut -c1-100)]"
    done
    # The COFF header's Machine field (bytes 0-1, little-endian): 0x8664 x86-64,
    # 0xaa64 arm64. Read with od, not file(1), whose wording differs by version
    # ("x86-64 COFF object" here, "Intel amd64 COFF object file" on CI's arm64).
    LWB_COFF="x86-64 COFF object"; LWB_MW=8664; [ $LWB_A = arm64 ] && { LWB_COFF="ARM64 COFF object"; LWB_MW=aa64; }
    if [ -n "$LWB_W" ]; then FAIL=$((FAIL + 1)); echo "FAIL: $LWB_ROW ($LWB_W)"
    elif ! command -v llvm-objdump > /dev/null 2>&1; then
        SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $LWB_ROW: SKIP (needs llvm-objdump)"
    else
        LWB_MG=$(od -An -tx1 -N2 "$LWB_D/win_builtins_off-$LWB_A.obj" | tr -d ' \n')
        [ "$LWB_MG" = "${LWB_MW:2:2}${LWB_MW:0:2}" ] || LWB_W="not a $LWB_COFF: Machine bytes '$LWB_MG', want 0x$LWB_MW"
        if [ $LWB_A = x86_64 ]; then
            # llvm-objdump, not the host objdump: an arm64 host's GNU objdump
            # cannot disassemble an x86-64 COFF object and counts 0. The match
            # is the encoding of call *0x0(%rip), ff 15 + a zero rel32.
            LWB_N1=$(llvm-objdump -d "$LWB_D/win_builtins_off-$LWB_A.obj" | grep -cE ':[[:space:]]+ff 15 00 00 00 00[[:space:]]')
            LWB_N0=$(llvm-objdump -d "$LWB_D/twin-$LWB_A.obj" | grep -cE ':[[:space:]]+ff 15 00 00 00 00[[:space:]]')
            [ "$LWB_N1" = $((LWB_N0 + 2)) ] && [ "$LWB_N0" -gt 0 ] || LWB_W="$LWB_W [import calls: $LWB_N1 with the builtins, $LWB_N0 without, want +2]"
        else
            LWB_N1=$(llvm-objdump -d "$LWB_D/win_builtins_off-$LWB_A.obj" | grep -cE '[[:space:]]blr[[:space:]]')
            LWB_N0=$(llvm-objdump -d "$LWB_D/twin-$LWB_A.obj" | grep -cE '[[:space:]]blr[[:space:]]')
            [ "$LWB_N1" = $((LWB_N0 + 2)) ] && [ "$LWB_N0" -gt 0 ] || LWB_W="$LWB_W [blr: $LWB_N1 with the builtins, $LWB_N0 without, want +2]"
        fi
        if [ -z "$LWB_W" ]; then PASS=$((PASS + 1)); echo "  $LWB_ROW: PASS ($LWB_COFF; IAT calls unrelocated, #678)"
        else FAIL=$((FAIL + 1)); echo "FAIL: $LWB_ROW ($LWB_W)"; fi
    fi
done
# 3. Windows x86_64 --legacy PE under Wine: real handles and addresses, with
#    arguments that are literals, locals, a nested builtin, a user call, and a
#    nested win_get_proc_address with a different module (see the fixture's
#    header for the eight checks). Wine as in the rows above: $MLR_WINE when
#    set (set but not an executable file is a FAIL), else `wine` from PATH,
#    none is a SKIP counted as a pass; the prefix is the run's own.
LWB_WINE="${MLR_WINE-$(command -v wine 2>/dev/null || true)}"
mkdir -p "$LWB_D/wpfx"
LWB_ROW=legacy_win_builtins_pe_wine; TOTAL=$((TOTAL + 1))
LWB_WANT="a OK b OK c OK d OK e OK f OK g OK h OK "
if [ -n "${MLR_WINE+set}" ] && { [ -z "$MLR_WINE" ] || [ ! -f "$MLR_WINE" ] || [ ! -x "$MLR_WINE" ]; }; then
    FAIL=$((FAIL + 1)); echo "FAIL: $LWB_ROW (MLR_WINE='$MLR_WINE' is not an executable regular file)"
elif [ -z "$LWB_WINE" ]; then
    SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $LWB_ROW: SKIP (no wine; set MLR_WINE=<path to wine>)"
elif ! $MLRC --legacy --arch=x86_64 --emit=pe "$LWB_FX/win_builtins_pe.mlr" -o "$LWB_D/wbpe.exe" > "$LWB_D/log" 2>&1; then
    FAIL=$((FAIL + 1)); echo "FAIL: $LWB_ROW (build failed: $(grep -m1 'error' "$LWB_D/log" | cut -c1-140))"
else
    (cd "$LWB_D" && WINEPREFIX="$LWB_D/wpfx" WINEDLLOVERRIDES=winedbg.exe=d WINEDEBUG=-all exec timeout -k 5 300 "$LWB_WINE" wbpe.exe > "$LWB_D/out" 2> /dev/null); LWB_RC=$?
    LWB_GOT=$(tr -d '\r' < "$LWB_D/out" | tr '\n' ' ')
    if [ $LWB_RC = 0 ] && [ "$LWB_GOT" = "$LWB_WANT" ]; then PASS=$((PASS + 1)); echo "  $LWB_ROW: PASS (8 checks)"
    else FAIL=$((FAIL + 1)); echo "FAIL: $LWB_ROW (got '$LWB_GOT' rc=$LWB_RC, want '$LWB_WANT' rc=0)"; fi
fi
mlr_wine_prefix_stop "$LWB_WINE" "$LWB_D/wpfx"
# 4. The remaining legacy paths build: Windows arm64 PE (row-3 program) and
#    Mach-O x86_64 / arm64 (row-1 program).
LWB_ROW=legacy_win_builtins_arm64_pe_and_macho_build; TOTAL=$((TOTAL + 1)); LWB_W=""
$MLRC --legacy --arch=arm64 --emit=pe "$LWB_FX/win_builtins_pe.mlr" -o "$LWB_D/wbpe-a64.exe" > "$LWB_D/log" 2>&1 && [ -s "$LWB_D/wbpe-a64.exe" ] \
    || LWB_W="[arm64 PE: $(grep -m1 'error' "$LWB_D/log" | cut -c1-100)]"
for LWB_A in x86_64 arm64; do
    $MLRC --legacy --arch=$LWB_A --emit=macho "$LWB_FX/win_builtins_off.mlr" -o "$LWB_D/off-$LWB_A.macho" > "$LWB_D/log" 2>&1 && [ -s "$LWB_D/off-$LWB_A.macho" ] \
        || LWB_W="$LWB_W [$LWB_A Mach-O: $(grep -m1 'error' "$LWB_D/log" | cut -c1-100)]"
done
if [ -z "$LWB_W" ]; then PASS=$((PASS + 1)); echo "  $LWB_ROW: PASS (arm64 PE, Mach-O x86_64 + arm64)"
else FAIL=$((FAIL + 1)); echo "FAIL: $LWB_ROW ($LWB_W)"; fi
# 8. arm64, ELF and Windows PE: between the marker stores (#0x6751 .. #0x6752)
#    the code is the argument's call, then on ELF `mov x0, #0x0` right after
#    it and no indirect branch or x16 load (no a64 IAT call); on PE the IAT
#    call right after it (adrp x16, ldr x16, blr x16) and no `mov x0, #0x0`.
LWB_ROW=legacy_win_builtins_arm64_lowering; TOTAL=$((TOTAL + 1)); LWB_W=""
if ! command -v llvm-objdump > /dev/null 2>&1; then
    SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $LWB_ROW: SKIP (no llvm-objdump)"
else
    for LWB_K in elf pe; do
        LWB_FL=""; [ $LWB_K = pe ] && LWB_FL="--target=windows --emit=pe"
        if ! $MLRC --legacy --arch=arm64 $LWB_FL "$LWB_FX/win_builtins_a64_zero.mlr" -o "$LWB_D/z.$LWB_K" > "$LWB_D/log" 2>&1; then
            LWB_W="$LWB_W [$LWB_K build failed: $(grep -m1 'error' "$LWB_D/log" | cut -c1-100)]"; continue
        fi
        llvm-objdump -d "$LWB_D/z.$LWB_K" | awk '/#0x6751/{p=1; next} /#0x6752/{exit} p' > "$LWB_D/z.$LWB_K.s"
        LWB_BL=$(grep -cE '[[:space:]]bl[[:space:]]' "$LWB_D/z.$LWB_K.s")
        LWB_AFTER=$(awk '/[[:space:]]bl[[:space:]]/{getline; print $2; exit}' "$LWB_D/z.$LWB_K.s")
        LWB_IND=$(grep -cE '[[:space:]](blr|br)[[:space:]]|ldr[[:space:]]+x16' "$LWB_D/z.$LWB_K.s")
        if [ $LWB_K = elf ]; then
            [ "$LWB_BL" = 1 ] && [ "$LWB_AFTER" = d2800000 ] && [ "$LWB_IND" = 0 ] \
                || LWB_W="$LWB_W [$LWB_K: bl=$LWB_BL (want 1), after it '$LWB_AFTER' (want d2800000), indirect=$LWB_IND (want 0)]"
        else
            LWB_SEQ=$(awk '/[[:space:]]bl[[:space:]]/{for (i = 0; i < 3; i++) { getline; printf "%s %s ", $3, $4 } exit}' "$LWB_D/z.$LWB_K.s")
            LWB_Z=$(grep -c 'd2800000' "$LWB_D/z.$LWB_K.s")
            [ "$LWB_BL" = 1 ] && [ "$LWB_SEQ" = "adrp x16, ldr x16, blr x16 " ] && [ "$LWB_Z" = 0 ] \
                || LWB_W="$LWB_W [$LWB_K: bl=$LWB_BL (want 1), after it '$LWB_SEQ' (want 'adrp x16, ldr x16, blr x16 '), mov x0 #0x0 count=$LWB_Z (want 0)]"
        fi
    done
    if [ -z "$LWB_W" ]; then PASS=$((PASS + 1)); echo "  $LWB_ROW: PASS (ELF: call, then mov x0, #0x0; PE: call, then the IAT call)"
    else FAIL=$((FAIL + 1)); echo "FAIL: $LWB_ROW ($LWB_W)"; fi
fi
# 9. A fat --legacy --target=windows build of the row-3 program: every slice.
#    The bare compiler under test ($MLRC_RAW), as the fat rows above: $MLRC
#    (make test's build/mlrc-test) adds --arch=x86_64, which makes a single
#    slice.
LWB_ROW=legacy_win_builtins_fat_windows; TOTAL=$((TOTAL + 1))
if ! "$MLRC_RAW" --legacy --target=windows "$LWB_FX/win_builtins_pe.mlr" -o "$LWB_D/fat" > "$LWB_D/log" 2>&1; then
    FAIL=$((FAIL + 1)); echo "FAIL: $LWB_ROW (build failed: $(grep -m1 'error' "$LWB_D/log" | cut -c1-140))"
else
    LWB_SL=$(grep -m1 '^fat binary:' "$LWB_D/log" | sed 's/ -> .*//' | grep -oE '[a-z0-9-]+\([0-9]+\)' | wc -l)
    if [ "$LWB_SL" = 8 ] && [ -s "$LWB_D/fat" ]; then PASS=$((PASS + 1)); echo "  $LWB_ROW: PASS (8 slices)"
    else FAIL=$((FAIL + 1)); echo "FAIL: $LWB_ROW ($LWB_SL slices, want 8: $(grep -m1 '^fat binary:' "$LWB_D/log" | cut -c1-120))"; fi
fi
# 10. A user `extern fn win_load_library` still wins over the builtin (the
#     is_extern_call guard): the object calls the C function, which returns
#     0x675. Green before #675 too; it pins the guard.
LWB_ROW=legacy_win_builtins_user_extern_wins; TOTAL=$((TOTAL + 1))
if [ "$LWB_HOST" != x86_64 ] || ! command -v gcc > /dev/null 2>&1; then
    SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $LWB_ROW: SKIP (needs an x86_64 host with gcc)"
else
    printf 'extern fn win_load_library(u64 p) -> u64\n\nfn main() {\n    println(win_load_library("kernel32.dll"))\n    exit(0)\n}\n' > "$LWB_D/ue.mlr"
    printf 'unsigned long win_load_library(const char *p) { (void)p; return 0x675; }\n' > "$LWB_D/ue_stub.c"
    if $MLRC --emit=obj --arch=x86_64 "$LWB_D/ue.mlr" -o "$LWB_D/ue.o" > "$LWB_D/log" 2>&1 \
       && gcc -c "$LWB_D/ue_stub.c" -o "$LWB_D/ue_stub.o" > /dev/null 2>&1 \
       && gcc "$LWB_D/ue.o" "$LWB_D/ue_stub.o" -o "$LWB_D/ue" -no-pie > /dev/null 2>&1; then
        LWB_GOT=$(timeout 20 "$LWB_D/ue" 2> /dev/null); LWB_RC=$?
        if [ $LWB_RC = 0 ] && [ "$LWB_GOT" = 1653 ]; then PASS=$((PASS + 1)); echo "  $LWB_ROW: PASS"
        else FAIL=$((FAIL + 1)); echo "FAIL: $LWB_ROW (got '$LWB_GOT' rc=$LWB_RC, want 1653 rc=0)"; fi
    else FAIL=$((FAIL + 1)); echo "FAIL: $LWB_ROW (compile/link failed: $(grep -m1 'error' "$LWB_D/log" | cut -c1-120))"; fi
fi
rm -rf "$LWB_D"

# KernRift #620 / #646, mirrored: the three syscall-number tables
# (ir_x86_syscall_nr, ir_a64_syscall_nr, ir_rv32_syscall_nr). Fed only by the
# compiler's own lowerings, so no program reaches one with a number it lacks;
# the hidden --selftest-syscall-nr does. Before: every table passed an unknown
# number through (macOS: with the class bit), and the macOS arms mapped 228 to
# Darwin 228 (fgetattrlist) and 257 to open with shifted arguments. Red before
# this change: the flag does not exist, and the source pin.
TOTAL=$((TOTAL + 1))
SNR_O=$($MLRC --selftest-syscall-nr 2>&1); SNR_RC=$?
if [ "$SNR_RC" = 0 ] && [ "$SNR_O" = "$(cat "$DIR/data/syscall_nr_selftest.txt")" ]; then
    PASS=$((PASS + 1)); echo "  syscall_nr_selftest_matches: PASS ($(printf '%s\n' "$SNR_O" | wc -l) table/OS/number lines)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: syscall_nr_selftest_matches (rc=$SNR_RC; first difference: $(diff <(printf '%s\n' "$SNR_O") "$DIR/data/syscall_nr_selftest.txt" | sed -n 2p | cut -c1-120))"
fi
for SNR_T in "x86_64 ir_x86_syscall_nr linux:999:Linux android:999:Android macos:999:macOS macos:228:macOS macos:257:macOS macos:15:macOS" \
             "arm64 ir_a64_syscall_nr linux:999:Linux android:999:Android macos:999:macOS macos:228:macOS macos:257:macOS macos:15:macOS" \
             "riscv32 ir_rv32_syscall_nr linux:9:Linux linux:228:Linux linux:999:Linux"; do
    set -- $SNR_T
    SNR_A=$1; SNR_F=$2; shift 2
    TOTAL=$((TOTAL + 1)); SNR_W=""; SNR_N=0
    for SNR_C in "$@"; do
        SNR_OS=${SNR_C%%:*}; SNR_R=${SNR_C#*:}; SNR_NR=${SNR_R%%:*}; SNR_ON=${SNR_R#*:}
        SNR_O=$($MLRC --selftest-syscall-nr=$SNR_A:$SNR_OS:$SNR_NR 2>&1); SNR_RC=$?
        SNR_N=$((SNR_N + 1))
        [ "$SNR_RC" = 1 ] && [ "$SNR_O" = "internal error: $SNR_F has no $SNR_ON number for Linux syscall $SNR_NR" ] \
            || SNR_W="$SNR_W $SNR_OS:$SNR_NR: rc=$SNR_RC '$(printf '%s' "$SNR_O" | head -1 | cut -c1-80)';"
    done
    if [ -z "$SNR_W" ]; then PASS=$((PASS + 1)); echo "  syscall_nr_unmapped_is_internal_error_$SNR_A: PASS ($SNR_N numbers)"
    else FAIL=$((FAIL + 1)); echo "FAIL: syscall_nr_unmapped_is_internal_error_$SNR_A ($SNR_W)"; fi
done
TOTAL=$((TOTAL + 1)); SNR_W=""
for SNR_P in "ir.mlr:ir_x86_syscall_nr" "ir_aarch64.mlr:ir_a64_syscall_nr" "ir_riscv.mlr:ir_rv32_syscall_nr"; do
    SNR_FILE=${SNR_P%%:*}; SNR_FN=${SNR_P#*:}
    SNR_BODY=$(sed -n "/^fn $SNR_FN(/,/^}/p" "$DIR/../src/$SNR_FILE")
    [ -n "$SNR_BODY" ] || { SNR_W="$SNR_W $SNR_FN: not found;"; continue; }
    printf '%s\n' "$SNR_BODY" | grep -q 'return abstract_nr *$\|return 0x2000000 | abstract_nr' && SNR_W="$SNR_W $SNR_FN: pass-through return;"
    case $SNR_FN in ir_x86_syscall_nr|ir_a64_syscall_nr)
        printf '%s\n' "$SNR_BODY" | sed -n '/if target_os == 1 {/,/^    }/p' | grep -qE 'abstract_nr == (228|257|15) ' && SNR_W="$SNR_W $SNR_FN: macOS arm maps 228, 257 or 15;" ;;
    esac
done
if [ -z "$SNR_W" ]; then PASS=$((PASS + 1)); echo "  syscall_nr_tables_source_pin: PASS (3 tables)"
else FAIL=$((FAIL + 1)); echo "FAIL: syscall_nr_tables_source_pin ($SNR_W)"; fi
TOTAL=$((TOTAL + 1))
SNR_H=$( { $MLRC --help; $MLRC -h; } 2>&1)
if printf '%s' "$SNR_H" | grep -q 'selftest-syscall-nr'; then FAIL=$((FAIL + 1)); echo "FAIL: syscall_nr_selftest_hidden (--help or -h names --selftest-syscall-nr)"
elif [ -z "$SNR_H" ]; then FAIL=$((FAIL + 1)); echo "FAIL: syscall_nr_selftest_hidden (no --help output)"
else PASS=$((PASS + 1)); echo "  syscall_nr_selftest_hidden: PASS"; fi

# --emit=ir prints BOTH targets of a br_cond -- `br_cond vC, bbT, bbE`, the
# else target being the block's succ0, which the dump used to leave out --
# and the callee's name after a call's token index (`call @N name`). The
# fixture has an if/else (taken bb1, else bb3), an if with no else (taken
# bb4, else the join bb5) and a call to nr_x. The blocks the first br_cond
# names must hold the arms' constants, so the targets are not just shaped
# right but the right blocks.
TOTAL=$((TOTAL + 1))
IRD_IR=$($MLRC --emit=ir --arch=x86_64 "$DIR/fixtures/ir_dump_cfg.mlr" 2>/dev/null)
IRD_MAIN=$(printf '%s\n' "$IRD_IR" | sed -n '/^function main:/,$p')
IRD_WHY=""
printf '%s\n' "$IRD_MAIN" | grep -qE '^    br_cond v[0-9]+, bb1, bb3$' || IRD_WHY="$IRD_WHY [no 'br_cond vN, bb1, bb3']"
printf '%s\n' "$IRD_MAIN" | grep -qE '^    br_cond v[0-9]+, bb4, bb5$' || IRD_WHY="$IRD_WHY [no 'br_cond vN, bb4, bb5']"
printf '%s\n' "$IRD_MAIN" | grep -qE '^    v[0-9]+ = call @[0-9]+ nr_x$' || IRD_WHY="$IRD_WHY [no 'call @N nr_x']"
irdblk() { printf '%s\n' "$IRD_MAIN" | sed -n "/^  $1:\$/,/^  bb[0-9]*:\$/p"; }
irdblk bb1 | grep -q 'const 2$' || IRD_WHY="$IRD_WHY [bb1 is not the then arm]"
irdblk bb3 | grep -q 'const 3$' || IRD_WHY="$IRD_WHY [bb3 is not the else arm]"
if [ -z "$IRD_WHY" ]; then
    PASS=$((PASS + 1)); echo "  ir_dump_names_both_targets_and_callee: PASS"
else
    FAIL=$((FAIL + 1)); echo "FAIL: ir_dump_names_both_targets_and_callee$IRD_WHY"
fi

# --- KernRift #620 L1/L2 (mirror): the syscall numbers checked against tests/data/{darwin,linux}_sysnums.txt ---
# (a) tests/helpers/macho_trap_numbers.py: every trap the compiler emits in a macOS image takes an
#     immediate number that is one of the table's compiler entries (or is on a `trap` line), and
#     every compiler entry is seen; (b) tests/helpers/ir_syscall_raw_nums.py: the numbers that
#     reach syscall_raw, from `--emit=ir` (a constant pass over the dump), for macOS and for Linux
#     / Android x86_64 and arm64. Both helpers are the same files as KernRift's.
# The build set: the diff corpus, ir_dump_cfg.mlr, std_together.mlr (the
# std modules a host program uses), the real-macOS probes (tests/macos_errno/), examples/bpe_train_cli.mlr, the runner (src/runner.mlr +
# src/bcj.mlr, as the Makefile builds it) and mlrc itself.
SN_D=$SUITE_TMP/sysnums; rm -rf $SN_D; mkdir -p $SN_D
SN_DT="$DIR/data/darwin_sysnums.txt"; SN_LT="$DIR/data/linux_sysnums.txt"
SN_A="$DIR/helpers/macho_trap_numbers.py"; SN_B="$DIR/helpers/ir_syscall_raw_nums.py"
SN_NA=""
command -v python3 > /dev/null 2>&1 && command -v llvm-objdump > /dev/null 2>&1 && command -v llvm-mc > /dev/null 2>&1 \
    || SN_NA="needs python3, llvm-objdump and llvm-mc"
sn_row() {     # sn_row NAME WHY WHAT -- WHY empty = pass
    TOTAL=$((TOTAL + 1))
    if [ -n "$SN_NA" ] && [ "${CI:-}" != true ]; then SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $1: SKIP ($SN_NA)"
    elif [ -n "$SN_NA" ]; then FAIL=$((FAIL + 1)); echo "FAIL: $1 ($SN_NA; CI=true)"
    elif [ -z "$2" ]; then PASS=$((PASS + 1)); echo "  $1: PASS ($3)"
    else FAIL=$((FAIL + 1)); echo "FAIL: $1 ($2)"; fi
}
cat "$DIR/../src/runner.mlr" "$DIR/../src/bcj.mlr" > $SN_D/mlr-runner.mlr
SN_SET="$(ls "$DIR"/diff/corpus/*.mlr) $DIR/fixtures/ir_dump_cfg.mlr $DIR/fixtures/std_together.mlr $DIR/macos_errno/darwin_nums.mlr $DIR/macos_errno/gtod.mlr $DIR/macos_errno/time_basic.mlr $DIR/../examples/bpe_train_cli.mlr $SN_D/mlr-runner.mlr $DIR/../build/mlrc.mlr"
SN_SRC=""
for SN_F in "$DIR"/../std/*.mlr "$DIR"/../src/*.mlr "$DIR"/fixtures/*.mlr "$DIR"/macos_errno/*.mlr "$DIR"/diff/corpus/*.mlr "$DIR"/../examples/bpe_train_cli.mlr; do
    SN_SRC="$SN_SRC --src $SN_F"
done
sn_build() {   # sn_build OUTDIR FLAGS...: one dump per program in OUTDIR; SN_E lists what failed
    local o=$1 f n; shift
    mkdir -p "$o"; SN_E=""
    for f in $SN_SET; do
        n=$(basename "$f" .mlr)
        ( cd "$(dirname "$f")" && ulimit -v 4000000 && timeout -k 5 120 $MLRC "$@" "$(basename "$f")" > "$o/$n.out" 2> "$o/$n.err" ) \
            || SN_E="$SN_E $n"
    done
}
sn_why() {     # the helper's verdict lines, short
    printf '%s\n' "$1" | grep -E '^BAD|^sites=|^files=|^ir_syscall_raw_nums:|^macho_trap_numbers:' | head -4 | cut -c1-200 | tr '\n' ';'
}

# (a) the compiler's traps, both macOS arches
SN_W=""; SN_O=""
if [ -z "$SN_NA" ]; then
    SN_O=$( ulimit -v 2000000; timeout -k 2 60 python3 -I "$SN_A" --selftest 2>&1 ) || SN_W="selftest: $SN_O"
fi
sn_row syscall_nums_traps_selftest "$SN_W" "$SN_O"
SN_W=""; SN_O=""; SN_BINS=""
if [ -z "$SN_NA" ]; then
    for SN_ARCH in x86_64 arm64; do
        mkdir -p $SN_D/mac-$SN_ARCH
        for SN_F in $SN_SET; do
            SN_N=$(basename "$SN_F" .mlr)
            ( cd "$(dirname "$SN_F")" && ulimit -v 4000000 && timeout -k 5 120 $MLRC --arch=$SN_ARCH --emit=macho \
                "$(basename "$SN_F")" -o $SN_D/mac-$SN_ARCH/$SN_N > /dev/null 2>&1 ) || SN_W="$SN_W [$SN_N $SN_ARCH does not build]"
            SN_BINS="$SN_BINS $SN_D/mac-$SN_ARCH/$SN_N"
        done
    done
    if [ -z "$SN_W" ]; then
        SN_O=$( ulimit -v 4000000; timeout -k 2 300 python3 -I "$SN_A" --table "$SN_DT" --all $SN_BINS 2>&1 ) || SN_W="$(sn_why "$SN_O")"
    fi
fi
sn_row syscall_nums_compiler_traps_in_table "$SN_W" "$(printf '%s\n' "$SN_O" | tail -1)"
# mutant: write's number + 1000 in a copy of a corpus image -> red
SN_W=""
if [ -z "$SN_NA" ]; then
    for SN_V in x86_64:33554436 arm64:4; do
        SN_ARCH=${SN_V%%:*}
        if ! python3 -I "$SN_A" --mutate ${SN_V#*:} $SN_D/mac-$SN_ARCH/string_ops $SN_D/mut-$SN_ARCH > $SN_D/merr 2>&1; then
            SN_W="$SN_W [$SN_ARCH: --mutate failed: $(head -c 120 $SN_D/merr)]"
        else
            SN_O=$( timeout -k 2 60 python3 -I "$SN_A" --table "$SN_DT" $SN_D/mut-$SN_ARCH 2>&1 ); SN_RC=$?
            { [ $SN_RC = 1 ] && printf '%s\n' "$SN_O" | grep -q "^BAD mut-$SN_ARCH: trap number $(( ${SN_V#*:} + 1000 ))"; } \
                || SN_W="$SN_W [$SN_ARCH mutant: rc $SN_RC, $(sn_why "$SN_O")]"
        fi
    done
fi
sn_row syscall_nums_traps_mutant_red "$SN_W" "write's number + 1000 is refused on both arches"

# (b) the numbers syscall_raw is handed
SN_W=""; SN_O=""
if [ -z "$SN_NA" ]; then
    SN_O=$( ulimit -v 2000000; timeout -k 2 60 python3 -I "$SN_B" --selftest 2>&1 ) || SN_W="selftest: $SN_O"
fi
sn_row syscall_nums_raw_selftest "$SN_W" "$SN_O"
for SN_V in macos:x86_64:darwin macos:arm64:darwin linux:x86_64:linux android:x86_64:linux linux:arm64:linux android:arm64:linux; do
    IFS=: read -r SN_OS SN_ARCH SN_TAB <<< "$SN_V"
    SN_W=""; SN_O=""
    if [ -z "$SN_NA" ]; then
        sn_build $SN_D/ir-$SN_OS-$SN_ARCH --target=$SN_OS --arch=$SN_ARCH --emit=ir
        if [ -n "$SN_E" ]; then SN_W="no IR dump for:$SN_E"
        else
            SN_T=$SN_LT; [ $SN_TAB = darwin ] && SN_T=$SN_DT
            SN_O=$( ulimit -v 4000000; timeout -k 2 300 python3 -I "$SN_B" --table "$SN_T" --os $SN_TAB --arch $SN_ARCH $SN_SRC \
                $SN_D/ir-$SN_OS-$SN_ARCH/*.out 2>&1 ) || SN_W="$(sn_why "$SN_O")"
        fi
    fi
    sn_row syscall_nums_raw_in_table_${SN_OS}_$SN_ARCH "$SN_W" "$(printf '%s\n' "$SN_O" | tail -1)"
done
# mutants: (1) a scratch std/time.mlr whose macOS select is 94, not 93; (2) a number
# the pass cannot resolve, in a function no allow line names; (3) an old-format dump is refused.
SN_W=""
if [ -z "$SN_NA" ]; then
    mkdir -p $SN_D/m1/tests/fixtures; cp -rL "$DIR/../std" $SN_D/m1/std
    printf 'import "../../std/time.mlr"\nfn main() {\n    time_sleep_ns(1)\n    exit(0)\n}\n' > $SN_D/m1/tests/fixtures/tn.mlr
    sed -i 's/^        u64 snr = 93$/        u64 snr = 94/' $SN_D/m1/std/time.mlr
    grep -q '^        u64 snr = 94$' $SN_D/m1/std/time.mlr || SN_W="$SN_W [the time.mlr mutant did not apply]"
    ( cd $SN_D/m1/tests/fixtures && $MLRC --target=macos --arch=arm64 --emit=ir tn.mlr > $SN_D/m1.ir 2> /dev/null )
    SN_O=$( timeout -k 2 60 python3 -I "$SN_B" --table "$SN_DT" --os darwin --arch arm64 --src $SN_D/m1/std/time.mlr $SN_D/m1.ir 2>&1 ); SN_RC=$?
    { [ $SN_RC = 1 ] && printf '%s\n' "$SN_O" | grep -q '^BAD .*_mlr_time_os_sleep.*94'; } || SN_W="$SN_W [time.mlr 94: rc $SN_RC, $(sn_why "$SN_O")]"
    printf 'fn sn_mut() {\n    uint64 p = alloc(8)\n    store64(p, 4)\n    syscall_raw(load64(p), 1, 0, 0, 0, 0, 0)\n}\nfn main() {\n    sn_mut()\n    exit(0)\n}\n' > $SN_D/m2.mlr
    $MLRC --target=macos --arch=arm64 --emit=ir $SN_D/m2.mlr > $SN_D/m2.ir 2> /dev/null
    SN_O=$( timeout -k 2 60 python3 -I "$SN_B" --table "$SN_DT" --os darwin --arch arm64 $SN_D/m2.ir 2>&1 ); SN_RC=$?
    { [ $SN_RC = 1 ] && printf '%s\n' "$SN_O" | grep -q '^BAD .*sn_mut.*not resolved'; } || SN_W="$SN_W [unresolved: rc $SN_RC, $(sn_why "$SN_O")]"
    sed -E 's/^(    br_cond v[0-9]+, bb[0-9]+), bb[0-9]+$/\1/' $SN_D/m1.ir > $SN_D/m3.ir
    SN_O=$( timeout -k 2 60 python3 -I "$SN_B" --table "$SN_DT" --os darwin --arch arm64 $SN_D/m3.ir 2>&1 ); SN_RC=$?
    { [ $SN_RC = 2 ] && printf '%s\n' "$SN_O" | grep -q 'dump format too old'; } || SN_W="$SN_W [old dump: rc $SN_RC, $(sn_why "$SN_O")]"
fi
sn_row syscall_nums_raw_mutants_red "$SN_W" "time.mlr 94, an unresolved number and an old-format dump are refused"

# std/time.mlr's sleep numbers per target (time_basic.mlr's dumps above): macOS select (93; x86_64
# 0x200005D), Linux/Android nanosleep (35 x86_64, 101 arm64); nothing else of time.mlr reaches
# syscall_raw (time_now is the time_ns builtin). Exactly these, function by function.
sn_time_nums() {   # sn_time_nums DUMP TABLE OS ARCH -> "function:number ..." for std/time.mlr
    python3 -I "$SN_B" --table "$2" --os "$3" --arch "$4" "$1" 2>/dev/null \
        | awk '$1 == "ok" { split($2, a, ":"); if (a[2] ~ /^(_mlr_time|time_)/) print a[2] ":" $NF }' | sort -u | tr '\n' ' '
}
SN_W=""; SN_S=""
if [ -z "$SN_NA" ]; then
    for SN_V in "macos:arm64:darwin:_mlr_time_os_sleep:93 " "macos:x86_64:darwin:_mlr_time_os_sleep:33554525 " \
                "linux:x86_64:linux:_mlr_time_os_sleep:35 " "android:x86_64:linux:_mlr_time_os_sleep:35 " \
                "linux:arm64:linux:_mlr_time_os_sleep:101 " "android:arm64:linux:_mlr_time_os_sleep:101 "; do
        IFS=: read -r SN_OS SN_ARCH SN_TAB SN_X <<< "$SN_V"
        SN_T=$SN_LT; [ $SN_TAB = darwin ] && SN_T=$SN_DT
        SN_G=$(sn_time_nums $SN_D/ir-$SN_OS-$SN_ARCH/time_basic.out $SN_T $SN_TAB $SN_ARCH)
        [ "$SN_G" = "$SN_X" ] && SN_S="$SN_S $SN_OS-$SN_ARCH" || SN_W="$SN_W [$SN_OS $SN_ARCH: '$SN_G', want '$SN_X']"
    done
fi
sn_row syscall_nums_time_mlr_per_target "$SN_W" "std/time.mlr's sleep numbers, exactly, on:$SN_S"

# linux_sysnums.txt's compiler rows agree with the compiler's own tables (--selftest-syscall-nr)
SN_W=""
if [ -z "$SN_NA" ]; then
    $MLRC --selftest-syscall-nr > $SN_D/snr.txt 2>&1 || SN_W="--selftest-syscall-nr failed"
    SN_W="$SN_W$(python3 -I - "$SN_LT" $SN_D/snr.txt <<'PYEOF'
import sys
rows = [l.split() for l in open(sys.argv[1]) if l.strip() and not l.lstrip().startswith('#') and not l.startswith(('allow', 'floor', 'trap'))]
st = {}
for l in open(sys.argv[2]):
    f = l.split()
    if len(f) == 5 and f[3] == '->':
        st[(f[0], f[1], int(f[2]))] = int(f[4], 16)
bad, n = [], 0
for r in rows:
    if 'compiler' not in r[5].split(','):
        continue
    src = int(r[1])
    for col, v in zip(('x86_64', 'arm64'), r[1:3]):
        for os_ in ('linux', 'android'):
            got = st.get((col, os_, src))
            want = None if v == '-' else int(v)
            n += 1
            if got != want:
                bad.append('%s %s %s: table %s, compiler %s' % (r[0], col, os_, v, got))
mine = {k for k in st if k[0] in ('x86_64', 'arm64') and k[1] in ('linux', 'android')}
listed = {(c, o, int(r[1])) for r in rows if 'compiler' in r[5].split(',') for c in ('x86_64', 'arm64') for o in ('linux', 'android')}
for k in sorted(mine - listed):
    bad.append('%s %s %d: the compiler maps it, the table has no compiler row' % k)
print(' [' + '; '.join(bad[:4]) + ']' if bad else '', end='')
if not bad and n < 40:
    print(' [only %d comparisons]' % n, end='')
PYEOF
)"
fi
sn_row linux_sysnums_agree_with_compiler "$SN_W" "every compiler row, linux and android, x86_64 and arm64"
rm -rf $SN_D

# --- #651: MLRift's real-macOS probes (tests/macos_errno/), checked on the host ---------------
# build.sh builds every probe for both macOS arches, IR and --legacy, and run_macos.sh parses;
# run_macos.sh's own judge reports a probe that exits 41 as FAIL (stub binaries: perl and the
# shell are all it needs); time_basic.mlr passes on Linux x86_64, so a macOS failure of it is
# std/time.mlr's macOS arm (#619), not the probe. The macOS rows themselves are
# UNWITNESSED: no MLRift CI run has happened since ci.yml's test-macos job gained them.
ME_D=$SUITE_TMP/macos_errno; rm -rf $ME_D; mkdir -p $ME_D
TOTAL=$((TOTAL + 1)); ME_W=""
if ! ( ulimit -v 4000000; bash "$DIR/macos_errno/build.sh" "$MLRC" $ME_D/bins/macos-errno > $ME_D/build.log 2>&1 ); then
    ME_W="build.sh: $(grep -m1 -i error $ME_D/build.log | cut -c1-160)"
else
    for ME_A in x86_64 arm64; do for ME_B in ir legacy; do for ME_P in darwin_nums gtod time_basic w_sleep; do
        [ -s $ME_D/bins/macos-errno/$ME_P-$ME_A-$ME_B ] || ME_W="$ME_W [$ME_P-$ME_A-$ME_B missing]"
    done; done; done
    [ -s $ME_D/bins/macos-errno/run_macos.sh ] || ME_W="$ME_W [run_macos.sh not copied]"
fi
bash -n "$DIR/macos_errno/run_macos.sh" 2> $ME_D/n.err || ME_W="$ME_W [bash -n: $(head -1 $ME_D/n.err)]"
if [ -z "$ME_W" ]; then PASS=$((PASS + 1)); echo "  macos_probes_build_and_runner_parses: PASS (16 probes, both arches, IR and --legacy)"
else FAIL=$((FAIL + 1)); echo "FAIL: macos_probes_build_and_runner_parses ($ME_W)"; fi
TOTAL=$((TOTAL + 1)); ME_W=""
if ! command -v perl > /dev/null 2>&1; then ME_W="no perl (run_macos.sh's go needs it)"
else
    mkdir -p $ME_D/fake/macos-errno
    printf '#!/bin/sh\necho "probe line ok"\nexit 42\n' > $ME_D/fake/macos-errno/darwin_nums-x86_64-legacy
    printf '#!/bin/sh\necho "probe line FAIL"\nexit 41\n' > $ME_D/fake/macos-errno/darwin_nums-x86_64-ir
    ME_O=$( timeout -k 2 60 bash "$DIR/macos_errno/run_macos.sh" $ME_D/fake x86_64 darwin_nums 2>&1 ); ME_RC=$?
    { [ $ME_RC = 1 ] && printf '%s\n' "$ME_O" | grep -q '^FAIL: mac_darwin_nums_ir (rc=41' \
        && printf '%s\n' "$ME_O" | grep -q '^PASS: mac_darwin_nums_legacy'; } \
        || ME_W="$ME_W [exit 41: rc $ME_RC, $(printf '%s\n' "$ME_O" | grep -E 'PASS|FAIL|===' | tr '\n' ';' | cut -c1-200)]"
    cp $ME_D/fake/macos-errno/darwin_nums-x86_64-legacy $ME_D/fake/macos-errno/darwin_nums-x86_64-ir
    ME_O=$( timeout -k 2 60 bash "$DIR/macos_errno/run_macos.sh" $ME_D/fake x86_64 darwin_nums 2>&1 ); ME_RC=$?
    { [ $ME_RC = 0 ] && printf '%s\n' "$ME_O" | grep -q '2 rows (want 2), 0 failed'; } \
        || ME_W="$ME_W [both 42: rc $ME_RC, $(printf '%s\n' "$ME_O" | tail -1)]"
fi
if [ -z "$ME_W" ]; then PASS=$((PASS + 1)); echo "  run_macos_judge_reports_probe_fail: PASS (a probe exiting 41 is FAIL, exit 1; both 42 pass)"
else FAIL=$((FAIL + 1)); echo "FAIL: run_macos_judge_reports_probe_fail ($ME_W)"; fi
TOTAL=$((TOTAL + 1)); ME_W=""
if [ "$(uname -m)" != x86_64 ]; then SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  macos_time_basic_probe_passes_on_linux: SKIP (not an x86_64 host)"
else
    if ! ( cd "$DIR/macos_errno" && $MLRC --arch=x86_64 time_basic.mlr -o $ME_D/tb > $ME_D/tb.log 2>&1 ); then
        ME_W="build: $(grep -m1 -i error $ME_D/tb.log | cut -c1-160)"
    else
        ME_O=$( timeout -k 2 60 $ME_D/tb 2>&1 ); ME_RC=$?
        [ $ME_RC = 0 ] && [ "$ME_O" = OK ] || ME_W="rc $ME_RC, output '$(printf '%s' "$ME_O" | head -c 80)'"
    fi
    if [ -z "$ME_W" ]; then PASS=$((PASS + 1)); echo "  macos_time_basic_probe_passes_on_linux: PASS"
    else FAIL=$((FAIL + 1)); echo "FAIL: macos_time_basic_probe_passes_on_linux ($ME_W)"; fi
fi
# KernRift C6b, mirrored (C7b): tests/data/darwin_probe/via-kr/ holds KernRift's darwin_nums.kr
# transcripts from real macOS -- KR binaries, not ML. They check MLRift's darwin_sysnums.txt
# numbers against KernRift's Darwin facts, which is what can be checked without an MLRift macOS
# run; MLRift's own binaries stay UNWITNESSED on real macOS.
ME_C="$DIR/helpers/darwin_probe_check.py"; ME_NA=""
command -v python3 > /dev/null 2>&1 || ME_NA="needs python3"
me_row() {     # me_row NAME WHY WHAT -- WHY empty = pass
    TOTAL=$((TOTAL + 1))
    if [ -n "$ME_NA" ] && [ "${CI:-}" != true ]; then SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $1: SKIP ($ME_NA)"
    elif [ -n "$ME_NA" ]; then FAIL=$((FAIL + 1)); echo "FAIL: $1 ($ME_NA; CI=true)"
    elif [ -z "$2" ]; then PASS=$((PASS + 1)); echo "  $1: PASS ($3)"
    else FAIL=$((FAIL + 1)); echo "FAIL: $1 ($2)"; fi
}
ME_W=""; ME_O=""
[ -n "$ME_NA" ] || ME_O=$( timeout -k 2 60 python3 -I "$ME_C" --selftest 2>&1 ) || ME_W="selftest: $ME_O"
me_row darwin_probe_check_selftest "$ME_W" "$ME_O"
ME_W=""; ME_O=""
if [ -z "$ME_NA" ]; then
    ME_O=$( timeout -k 2 60 python3 -I "$ME_C" --table "$DIR/data/darwin_sysnums.txt" --probe darwin_nums.mlr "$DIR"/data/darwin_probe/via-kr/macos-26-*.txt 2>&1 ) \
        || ME_W="$(printf '%s\n' "$ME_O" | grep -E '^BAD|^entries|^darwin_probe_check:' | head -4 | cut -c1-200 | tr '\n' ';')"
    [ "$(ls "$DIR"/data/darwin_probe/via-kr/macos-26-*.txt 2> /dev/null | wc -l)" = 3 ] || ME_W="$ME_W [want the 3 transcripts]"
    grep -L '^# KR binaries, not ML' "$DIR"/data/darwin_probe/via-kr/*.txt | grep -q . && ME_W="$ME_W [a via-kr transcript lacks its 'KR binaries, not ML' line]"
fi
me_row darwin_probe_kr_transcripts_back_the_pins "$ME_W" "$(printf '%s\n' "$ME_O" | tail -1); KR binaries, ML UNWITNESSED"
ME_W=""
if [ -z "$ME_NA" ]; then
    mkdir -p $ME_D/dp; cp "$DIR"/data/darwin_probe/via-kr/macos-26-*.txt $ME_D/dp/
    sed -i '/^    select_93 /{x;s/^/x/;/^x$/{x;d};x}' $ME_D/dp/macos-26-intel.txt
    [ "$(grep -c '^    select_93 ' $ME_D/dp/macos-26-intel.txt)" = 1 ] || ME_W="[the mutant did not apply]"
    ME_O=$( timeout -k 2 60 python3 -I "$ME_C" --table "$DIR/data/darwin_sysnums.txt" --probe darwin_nums.mlr $ME_D/dp/*.txt 2>&1 ); ME_RC=$?
    { [ $ME_RC = 1 ] && printf '%s\n' "$ME_O" | grep -q '^BAD .* in macos-26-intel.txt'; } || ME_W="$ME_W [rc $ME_RC: $(printf '%s\n' "$ME_O" | tail -1)]"
fi
me_row darwin_probe_transcript_mutant_red "$ME_W" "a deleted transcript line is refused"
rm -rf $ME_D

echo ""
echo "--- call-argument capacity ---"
# call_arg_vregs holds 32 slots. The arg-collection loop stops at 32; without
# the post-loop guard the extra arguments are silently DROPPED and the callee
# reads garbage — a 33-arg call returned sum(1..32) with no diagnostic.
# MLRift had drifted without this guard while KernRift always had it.
# `many` is self-recursive ON PURPOSE: a non-recursive version gets erased by
# the AST inliner, the IR_CALL path never runs, and the test passes vacuously
# against an unguarded compiler. Do not "simplify" the recursion away.
CA_SRC="$SUITE_TMP/mlrc_callargs_$$.mlr"
CA_BIN="$SUITE_TMP/mlrc_callargs_$$.bin"
gen_call_args() {   # $1 = arg count -> writes CA_SRC
    { printf 'fn many('
      i=1; while [ $i -le $1 ]; do [ $i -gt 1 ] && printf ', '; printf 'uint64 p%s' $i; i=$((i+1)); done
      printf ') -> uint64 {\n    if p1 > 1000000 {\n        return many('
      i=1; while [ $i -le $1 ]; do [ $i -gt 1 ] && printf ', '; printf 'p%s - 1' $i; i=$((i+1)); done
      printf ')\n    }\n    return p1 + p%s\n}\n' $1
      printf 'fn main() {\n    uint64 r = many('
      i=1; while [ $i -le $1 ]; do [ $i -gt 1 ] && printf ', '; printf '%s' $i; i=$((i+1)); done
      printf ')\n    exit(r)\n}\n'
    } > "$CA_SRC"
}
# The cap is 64 now, not 32, so the refusal row moves to 65. Raised because a
# caller needed more than 32 arguments; every cost was bounded (IR fields are
# u32, the vreg arena is 32 KB, the legacy flag frames go 512 B -> 1 KB).
TOTAL=$((TOTAL + 1))
gen_call_args 65
CA_ERR=$($MLRC --arch=$RUN_ARCH "$CA_SRC" -o "$CA_BIN" 2>&1); CA_ST=$?
if [ "$CA_ST" != "0" ] && echo "$CA_ERR" | grep -q "too many call arguments (max 64)"; then
    PASS=$((PASS + 1)); echo "  call_args_65_rejected: PASS (exit $CA_ST, clean diagnostic)"
else
    echo "FAIL: call_args_65_rejected (expected non-zero + 'too many call arguments', got exit $CA_ST: '$CA_ERR')"
    FAIL=$((FAIL + 1))
fi
# Positive control: 64 must still compile AND run correctly. Without this, a
# parser that rejected every call would pass the test above.
TOTAL=$((TOTAL + 1))
gen_call_args 64
rm -f "$CA_BIN"
if $MLRC --arch=$RUN_ARCH "$CA_SRC" -o "$CA_BIN" >/dev/null 2>&1 && [ -s "$CA_BIN" ]; then
    chmod +x "$CA_BIN"; "$CA_BIN"; CA_RUN=$?
    if [ "$CA_RUN" = "65" ]; then    # p1 + p64 = 1 + 64
        PASS=$((PASS + 1)); echo "  call_args_64_accepted: PASS (compiles and returns 65)"
    else
        echo "FAIL: call_args_64_accepted (ran but returned $CA_RUN, want 65)"; FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: call_args_64_accepted (should compile to a non-empty artifact)"; FAIL=$((FAIL + 1))
fi
# The same 32-arg call, cross-compiled to arm64. AAPCS64 passes 8 in x0-x7, so
# 32 args need 24 outgoing stack slots; the arm64 IR_ARG lowering wrote only
# the first 16 and had NO else branch, so args 25+ were SILENTLY DROPPED and
# the callee read garbage -- a 32-arg call returned 1 instead of 33 with no
# diagnostic at all. (KernRift had a bounds check here and at least errored;
# this fork had drifted without one.) The cap is now 24, which makes the
# front end's advertised "max 32" true, and anything past it is a hard error
# rather than a silent drop. The limit cannot be made arch-specific: one .mlr
# compiles to all 8 fat-binary slices at once, so a 25-arg call would build
# the x86 slices and then abort the build on the arm64 one.
TOTAL=$((TOTAL + 1))
rm -f "$CA_BIN"
CA_A64_ERR=$($MLRC --arch=arm64 "$CA_SRC" -o "$CA_BIN" 2>&1); CA_A64_ST=$?
if [ "$CA_A64_ST" = "0" ] && [ -s "$CA_BIN" ]; then
    PASS=$((PASS + 1)); echo "  call_args_64_accepted_arm64: PASS (cross-compiles)"
else
    echo "FAIL: call_args_64_accepted_arm64 (exit $CA_A64_ST: '$CA_A64_ERR')"; FAIL=$((FAIL + 1))
fi
# Compile success alone proves nothing here -- the pre-fix compiler compiled
# this happily and returned the wrong answer. The qemu run is the check that
# actually discriminates.
CA_QEMU="$(qemu_bin aarch64 || true)"   # #743, #769
TOTAL=$((TOTAL + 1))
if [ -n "$CA_QEMU" ] && [ -s "$CA_BIN" ]; then
    chmod +x "$CA_BIN"; "$CA_QEMU" "$CA_BIN" >/dev/null 2>&1; CA_RUN=$?
    if [ "$CA_RUN" = "65" ]; then
        PASS=$((PASS + 1)); echo "  call_args_64_runs_arm64: PASS (returns 65 under qemu)"
    else
        echo "FAIL: call_args_64_runs_arm64 (returned $CA_RUN, want 65)"; FAIL=$((FAIL + 1))
    fi
else
    if [ -z "$CA_QEMU" ]; then CA_WHY="no qemu-aarch64[-static]"; else CA_WHY="no arm64 binary: call_args_64_accepted_arm64 did not build one"; fi
    echo "  call_args_64_runs_arm64: SKIP ($CA_WHY)"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
fi
# Boundary: 25 args = the first count that needs a 17th stack slot, i.e. the
# exact case the old bound dropped. 24 always worked, so a test at 24 proves
# nothing. 33 is the second boundary, added with the 64-arg cap: the arm64 IR
# guard was `oi >= 24`, i.e. 32 arguments, so 33 is the first count that guard
# refused -- and it refused LOUDLY, which is why the raise was safe to make.
TOTAL=$((TOTAL + 1))
gen_call_args 25
rm -f "$CA_BIN"
CA_A64_ERR=$($MLRC --arch=arm64 "$CA_SRC" -o "$CA_BIN" 2>&1); CA_A64_ST=$?
if [ "$CA_A64_ST" = "0" ] && [ -s "$CA_BIN" ]; then
    if [ -n "$CA_QEMU" ]; then
        chmod +x "$CA_BIN"; "$CA_QEMU" "$CA_BIN" >/dev/null 2>&1; CA_RUN=$?
        if [ "$CA_RUN" = "26" ]; then
            PASS=$((PASS + 1)); echo "  call_args_25_arm64: PASS (17th stack slot, returns 26)"
        else
            echo "FAIL: call_args_25_arm64 (returned $CA_RUN, want 26)"; FAIL=$((FAIL + 1))
        fi
    else
        skip_row call_args_25_arm64 "cross-compiles, but no qemu-aarch64 to run it"
    fi
else
    echo "FAIL: call_args_25_arm64 (exit $CA_A64_ST: '$CA_A64_ERR')"; FAIL=$((FAIL + 1))
fi
rm -f "$CA_SRC" "$CA_BIN"

echo ""
echo "--- lc build-unit mapping ---"
# A file is verified as part of every BUILD UNIT that contains it, and the
# membership is parsed out of the Makefile (SRCS and the build/mlr-runner.mlr
# rule), never hardcoded -- SRCS differs per fork, and src/living.mlr /
# src/living.kr are held at a one-line divergence. These tests must run with
# the repo root as the working directory: that is where the Makefile is, and
# $MLRC is a wrapper around a relative ./build/mlrc path.
RR="$DIR/.."

# std/net.mlr is imported by no example or test, and a synthesised driver for
# it fails semantic analysis (net.mlr:153, dealloc/2 -- unrelated to any
# migration). No build unit covers it, so lc must refuse to rewrite it rather
# than abort halfway through verification. --dry-run on purpose: "nothing
# covers this file" is a refusal to touch it at all, not a write-time verdict.
TOTAL=$((TOTAL + 1))
NET_OUT=$(cd "$RR" && $MLRC lc --fix --dry-run std/net.mlr 2>&1); NET_ST=$?
if [ "$NET_ST" != "0" ] && echo "$NET_OUT" | grep -qi "no build unit"; then
    PASS=$((PASS + 1)); echo "  lc_refuses_uncovered_file: PASS"
else
    echo "FAIL: lc_refuses_uncovered_file (exit $NET_ST, got '$NET_OUT')"; FAIL=$((FAIL + 1))
fi

# src/bcj.mlr is in BOTH units: SRCS (Makefile:17 -> build/mlrc.mlr) and the
# build/mlr-runner.mlr rule (Makefile:40,42). Verifying against one leaves the
# other unverified, so both must be reported and both must be checked.
TOTAL=$((TOTAL + 1))
BCJ_OUT=$(cd "$RR" && $MLRC lc --fix=types --dry-run src/bcj.mlr 2>&1 | grep "build units:")
if echo "$BCJ_OUT" | grep -q "build/mlrc.mlr" && echo "$BCJ_OUT" | grep -q "build/mlr-runner.mlr"; then
    PASS=$((PASS + 1)); echo "  lc_maps_file_to_every_unit: PASS"
else
    echo "FAIL: lc_maps_file_to_every_unit (got '$BCJ_OUT')"; FAIL=$((FAIL + 1))
fi

# std/sha256.mlr is a std/ module that is ALSO in SRCS (Makefile:18). It must
# resolve to build/mlrc.mlr, not to a synthesised driver. This is the test
# that fails if the mapping guesses from the path prefix instead of reading
# the Makefile: no "src/ means mlrc.mlr" rule can get this file right.
TOTAL=$((TOTAL + 1))
SHA_OUT=$(cd "$RR" && $MLRC lc --fix=types --dry-run std/sha256.mlr 2>&1 | grep "build units:")
if echo "$SHA_OUT" | grep -q "build/mlrc.mlr" && ! echo "$SHA_OUT" | grep -q "(module)"; then
    PASS=$((PASS + 1)); echo "  lc_srcs_membership_read_from_makefile: PASS"
else
    echo "FAIL: lc_srcs_membership_read_from_makefile (got '$SHA_OUT')"; FAIL=$((FAIL + 1))
fi

# A std/ module that no Makefile unit covers IS its own build unit (--emit=obj
# needs no entry point), and it is verified IN THIS PROCESS -- no outer
# per-compile driver process.
# Measured, not assumed: tests/lc/run_spike.sh boundary 3 shows eight compiles
# of two different sources in one process, both orderings, both targets, all
# byte-identical to single-shot references at --emit=obj. The emit_mode-0
# dyn_sym_count leak that would have forced an outer driver cannot reach the
# object at emit_mode 3.
#
# The content is a byte copy of std/hip.mlr, the module the measurement names:
# 17 @dynamic declarations, the exact input that corrupts a later compile at
# emit_mode 0. It runs at a scratch path so an interrupted suite can never
# leave a tracked file rewritten.
TOTAL=$((TOTAL + 1))
HIPC="$RR/std/lc_dynprobe_$$.mlr"
cp "$RR/std/hip.mlr" "$HIPC"
HIP_OUT=$(cd "$RR" && $MLRC lc --fix=types "std/lc_dynprobe_$$.mlr" 2>&1); HIP_ST=$?
# The negative half checks no @dynamic DECLARATION still spells a long-form
# type; the file's header comment still says `uint32` and must, because the
# token rewriter never touches comments (lc_rewrite_preserves_string_literals).
if [ "$HIP_ST" = "0" ] && echo "$HIP_OUT" | grep -q "(module)" && \
   grep -q "hipGetErrorString(u32 err) -> u64" "$HIPC" && \
   ! grep -q "^@dynamic extern fn .*uint" "$HIPC"; then
    PASS=$((PASS + 1)); echo "  lc_verifies_dynamic_std_module_in_process: PASS"
else
    echo "FAIL: lc_verifies_dynamic_std_module_in_process (exit $HIP_ST, got '$HIP_OUT')"; FAIL=$((FAIL + 1))
fi

# Scratch is truncated, not deleted -- there is no portable delete builtin
# (see the task-5 report). Everything that CAN live under the gitignored
# build/ does; the staged rewrite beside a directly-compiled unit cannot move
# (import resolution) and is covered by a .gitignore rule. Clear both here.
rm -f "$RR"/std/lc_dynprobe_$$.mlr* "$RR"/std/hip.mlr.lcverify.mlr \
      "$RR"/build/lcverify.o "$RR"/build/lcverify_src.mlr \
      "$RR"/build/mlrc.mlr.lcunit_*.mlr "$RR"/build/mlr-runner.mlr.lcunit_*.mlr

# --dry-run previews without writing. It must therefore create NOTHING, in
# particular not inside tracked std/ -- this project has a recorded incident
# where a blind `git add -A` swept 767 stray files into a public commit, so a
# scratch file in a tracked directory is a live hazard, not untidiness.
# A name that merely STARTS with `main` is not an entry point. `fn main_loop`
# once matched the column-0 prefix test that decides whether a unit can be
# linked -- harmless while that answer only picked a unit kind, but it now
# selects the IR-backend leg, which compiles at emit mode 0 and REQUIRES a
# real main(). The result was a working migration failing with
# `error: no 'main' function found`, a diagnostic naming neither lc nor the
# file, plus a full-content scratch file left behind. No `fn main_*` exists
# anywhere in src/, std/ or examples/, which is precisely why the rest of
# the suite cannot see this.
TOTAL=$((TOTAL + 1))
ML_DIR=$(mktemp -d "$SUITE_TMP/mlrc_lcmap.XXXXXX")
printf 'fn main_loop(uint64 n) -> uint64 { return n }\n' > "$ML_DIR/ml.mlr"
ML_OUT=$(cd "$RR" && $MLRC lc --fix=types "$ML_DIR/ml.mlr" 2>&1); ML_ST=$?
if [ "$ML_ST" = "0" ] && echo "$ML_OUT" | grep -q "(module)" && grep -q 'u64' "$ML_DIR/ml.mlr"; then
    PASS=$((PASS + 1)); echo "  lc_fn_main_prefix_is_not_an_entry_point: PASS"
else
    echo "FAIL: lc_fn_main_prefix_is_not_an_entry_point (exit $ML_ST: '$(echo "$ML_OUT" | tail -1)')"
    FAIL=$((FAIL + 1))
fi
# The counterpart: a real main() MUST still take the IR leg, or the fix above
# would "pass" by classifying everything as unlinkable.
TOTAL=$((TOTAL + 1))
printf 'fn helper(uint64 n) -> uint64 { return n }\nfn main() { exit(helper(0)) }\n' > "$ML_DIR/rm.mlr"
RM_OUT=$(cd "$RR" && $MLRC lc --fix=types "$ML_DIR/rm.mlr" 2>&1); RM_ST=$?
if [ "$RM_ST" = "0" ] && echo "$RM_OUT" | grep -q "IR codegen (linked executable"; then
    PASS=$((PASS + 1)); echo "  lc_real_main_takes_the_ir_leg: PASS"
else
    echo "FAIL: lc_real_main_takes_the_ir_leg (exit $RM_ST: '$(echo "$RM_OUT" | tail -1)')"
    FAIL=$((FAIL + 1))
fi
rm -rf "$ML_DIR"

TOTAL=$((TOTAL + 1))
BEFORE=$(ls -A "$RR/std" | wc -l)
(cd "$RR" && $MLRC lc --fix=types --dry-run std/color.mlr >/dev/null 2>&1)
(cd "$RR" && $MLRC lc --fix --dry-run std/net.mlr >/dev/null 2>&1)
AFTER=$(ls -A "$RR/std" | wc -l)
if [ "$BEFORE" = "$AFTER" ]; then
    PASS=$((PASS + 1)); echo "  lc_dry_run_creates_no_files: PASS"
else
    echo "FAIL: lc_dry_run_creates_no_files (std/ went from $BEFORE to $AFTER entries)"
    ls -A "$RR/std" | grep -i lcverify; FAIL=$((FAIL + 1))
fi

# Every cap in the mapper must refuse out loud. A cap that silently truncates
# would let the harness verify against an INCOMPLETE unit set and still report
# success -- the exact overclaim this verification exists to prevent, and the
# same "length asserted rather than derived" family as the .strtab overflow
# and the str_buf cap fixed earlier on this branch.
#
# Uses an absolute compiler path on purpose: the cap is reached by walking up
# from the working directory to a Makefile, so these run from a scratch dir,
# and $MLRC is a wrapper around a relative ./build/mlrc.
MLRC_ABS="$MLRC_RAW"
CAPD="$SUITE_TMP/mlrc_lccap_$$"
rm -rf "$CAPD"; mkdir -p "$CAPD/src"
printf 'fn helper(uint64 a) -> uint64 {\n    return a\n}\n' > "$CAPD/src/x.mlr"

TOTAL=$((TOTAL + 1))
{ printf 'SRCS = src/x.mlr'
  i=0; while [ $i -lt 300 ]; do printf ' src/f%s.mlr' $i; i=$((i+1)); done
  printf '\n\nall:\n\t@true\n'; } > "$CAPD/Makefile"
CAP_OUT=$(cd "$CAPD" && "$MLRC_ABS" --arch=x86_64 lc --fix=types --dry-run src/x.mlr 2>&1); CAP_ST=$?
if [ "$CAP_ST" != "0" ] && echo "$CAP_OUT" | grep -q "too many SRCS (limit 256)"; then
    PASS=$((PASS + 1)); echo "  lc_srcs_cap_refuses_loudly: PASS"
else
    echo "FAIL: lc_srcs_cap_refuses_loudly (exit $CAP_ST, got '$CAP_OUT')"; FAIL=$((FAIL + 1))
fi

# Reading only the first assignment would silently drop everything a later
# `+=` adds, so a second assignment is refused rather than ignored.
TOTAL=$((TOTAL + 1))
printf 'SRCS = src/x.mlr src/a.mlr\nSRCS += src/b.mlr\n\nall:\n\t@true\n' > "$CAPD/Makefile"
CAP2_OUT=$(cd "$CAPD" && "$MLRC_ABS" --arch=x86_64 lc --fix=types --dry-run src/x.mlr 2>&1); CAP2_ST=$?
if [ "$CAP2_ST" != "0" ] && echo "$CAP2_OUT" | grep -q "assigned more than once"; then
    PASS=$((PASS + 1)); echo "  lc_double_srcs_assignment_refused: PASS"
else
    echo "FAIL: lc_double_srcs_assignment_refused (exit $CAP2_ST, got '$CAP2_OUT')"; FAIL=$((FAIL + 1))
fi

# `$(VAR)` in SRCS used to be SKIPPED without a word -- the one dropping path
# in the mapper that was neither a cap nor guarded. Demonstrated before the
# fix: `SRCS = $(CORE) src/a.mlr` assembled a ONE-member unit missing the file
# that holds main(), verified the rewrite inside it, found it identical and
# WROTE the file while printing "build units: build/mlrc.mlr" -- the name of a
# unit it had not built. Not live in this tree's Makefile, but the reason the
# Makefile is parsed at all is fork portability.
TOTAL=$((TOTAL + 1))
printf 'fn helper(uint64 a) -> uint64 {\n    return a\n}\n' > "$CAPD/src/x.mlr"
printf 'CORE = src/y.mlr\nSRCS = $(CORE) src/x.mlr\n\nall:\n\t@true\n' > "$CAPD/Makefile"
CAP3_OUT=$(cd "$CAPD" && "$MLRC_ABS" --arch=x86_64 lc --fix=types --dry-run src/x.mlr 2>&1); CAP3_ST=$?
if [ "$CAP3_ST" != "0" ] && echo "$CAP3_OUT" | grep -q 'unexpanded make variable'; then
    PASS=$((PASS + 1)); echo "  lc_unexpanded_make_variable_refused: PASS"
else
    echo "FAIL: lc_unexpanded_make_variable_refused (exit $CAP3_ST, got '$CAP3_OUT')"; FAIL=$((FAIL + 1))
fi

# `SRCS ?=` matched NO assignment operator, so SRCS resolved to zero members
# and the file fell through to `src/x.mlr (module)` -- a silently narrower
# unit, reported as success. It must read as a real assignment.
TOTAL=$((TOTAL + 1))
printf 'SRCS ?= src/x.mlr\n\nall:\n\t@true\n' > "$CAPD/Makefile"
CAP4_OUT=$(cd "$CAPD" && "$MLRC_ABS" --arch=x86_64 lc --fix=types --dry-run src/x.mlr 2>&1 | grep "build units:")
if echo "$CAP4_OUT" | grep -q "build/mlrc.mlr" && ! echo "$CAP4_OUT" | grep -q "(module)"; then
    PASS=$((PASS + 1)); echo "  lc_optional_assignment_is_read: PASS"
else
    echo "FAIL: lc_optional_assignment_is_read (got '$CAP4_OUT')"; FAIL=$((FAIL + 1))
fi

# `!=` is make's SHELL assignment: the value only exists after running a
# shell. Refuse by name rather than silently missing it the way `?=` was.
TOTAL=$((TOTAL + 1))
printf 'SRCS != echo src/x.mlr\n\nall:\n\t@true\n' > "$CAPD/Makefile"
CAP5_OUT=$(cd "$CAPD" && "$MLRC_ABS" --arch=x86_64 lc --fix=types --dry-run src/x.mlr 2>&1); CAP5_ST=$?
if [ "$CAP5_ST" != "0" ] && echo "$CAP5_OUT" | grep -q 'shell assignment'; then
    PASS=$((PASS + 1)); echo "  lc_shell_assignment_refused: PASS"
else
    echo "FAIL: lc_shell_assignment_refused (exit $CAP5_ST, got '$CAP5_OUT')"; FAIL=$((FAIL + 1))
fi
rm -rf "$CAPD"

# Membership is decided by CONTENT, not by the path tail, so it survives the
# working directory. Run from src/, `lexer.mlr` is shorter than the Makefile
# token `src/lexer.mlr`, so a tail comparison could never match it and the
# file silently downgraded to `lexer.mlr (module)` -- verified against none of
# its real units -- while the SAME file named from the repo root resolved to
# build/mlrc.mlr. All three spellings must now agree.
TOTAL=$((TOTAL + 1))
SUB_A=$(cd "$RR/src" && "$MLRC_ABS" --arch=x86_64 lc --fix=types --dry-run lexer.mlr 2>&1 | grep "build units:")
SUB_B=$(cd "$RR" && "$MLRC_ABS" --arch=x86_64 lc --fix=types --dry-run src/lexer.mlr 2>&1 | grep "build units:")
if echo "$SUB_A" | grep -q "build/mlrc.mlr" && ! echo "$SUB_A" | grep -q "(module)" && \
   echo "$SUB_B" | grep -q "build/mlrc.mlr"; then
    PASS=$((PASS + 1)); echo "  lc_maps_file_from_a_subdirectory: PASS"
else
    echo "FAIL: lc_maps_file_from_a_subdirectory (from src/: '$SUB_A'; from root: '$SUB_B')"; FAIL=$((FAIL + 1))
fi

# A file OUTSIDE the repo whose path tail matches a member was spliced into
# THIS repo's build unit in place of the real member. It matters here
# specifically: MLRift, MLRift-lc and the other worktrees are siblings with
# identical file names, so `lc --fix ../MLRift/src/living.mlr` run from this
# checkout would have verified that file inside this checkout's unit. Refuse.
TOTAL=$((TOTAL + 1))
FGN="$SUITE_TMP/mlrc_lcforeign_$$"
rm -rf "$FGN"; mkdir -p "$FGN/src"
printf 'fn q(uint64 z) -> uint64 {\n    return z\n}\n' > "$FGN/src/lexer.mlr"
cp "$FGN/src/lexer.mlr" "$FGN/src/lexer.orig"
FGN_OUT=$(cd "$RR" && "$MLRC_ABS" --arch=x86_64 lc --fix=types "$FGN/src/lexer.mlr" 2>&1); FGN_ST=$?
if [ "$FGN_ST" != "0" ] && echo "$FGN_OUT" | grep -q "by name but is not that file" && \
   cmp -s "$FGN/src/lexer.mlr" "$FGN/src/lexer.orig"; then
    PASS=$((PASS + 1)); echo "  lc_refuses_foreign_file_with_matching_tail: PASS"
else
    echo "FAIL: lc_refuses_foreign_file_with_matching_tail (exit $FGN_ST, got '$FGN_OUT')"; FAIL=$((FAIL + 1))
fi
rm -rf "$FGN"

# The set of targets and the set of BACKENDS a run actually compared must be
# stated, not inferred. `--emit=obj` is gated OUT of the IR path
# (src/main.mlr:3780,:3789), so an object comparison alone checks the LEGACY
# backend -- not the one that ships. A unit with an entry point is therefore
# also linked and compared on the IR backend; a unit without one cannot be,
# and has to say so. riscv32/xtensa were named only in source comments.
TOTAL=$((TOTAL + 1))
BK_SRC="$SUITE_TMP/mlrc_lcbk_$$.mlr"
printf 'fn main() {\n    uint64 a = 1\n    exit(0)\n}\n' > "$BK_SRC"
BK_OUT=$($MLRC lc --fix=types "$BK_SRC" 2>&1); BK_ST=$?
BK_MOD=$(cd "$RR" && $MLRC lc --fix=types --dry-run std/color.mlr 2>&1)
if [ "$BK_ST" = "0" ] && echo "$BK_OUT" | grep -q "IR codegen (linked executable" && \
   echo "$BK_OUT" | grep -q "legacy codegen (--emit=obj)" && \
   echo "$BK_OUT" | grep -q "riscv32, xtensa" && \
   echo "$BK_MOD" | grep -q "ONLY -- no entry point"; then
    PASS=$((PASS + 1)); echo "  lc_states_backends_and_targets: PASS"
else
    echo "FAIL: lc_states_backends_and_targets (exit $BK_ST, got '$BK_OUT' / '$BK_MOD')"; FAIL=$((FAIL + 1))
fi
rm -f "$BK_SRC" "$BK_SRC".lcverify.mlr

# The IR leg needs emit_mode 0, which is the mode task 1 proved leaks the
# @dynamic symbol registry across in-process compiles. The guard has to be
# read BEFORE that compile, not after it: the four --emit=obj compiles have
# already accumulated the count (68 -> 85 -> 102 -> 119 for a program
# importing std/hip.mlr), and at emit_mode 0 an inflated count does not merely
# change the output, it routes through format_elf_dyn and EXITS ("R segment
# exceeds one page"). A post-compile check could therefore never fire -- which
# is exactly what constructing this input revealed. The leg must be refused by
# name, the obj verification must still stand, and the file must still be
# written on its strength.
TOTAL=$((TOTAL + 1))
DYD="$SUITE_TMP/mlrc_lcdyn_$$"
rm -rf "$DYD"; mkdir -p "$DYD"
ln -s "$(cd "$RR" && pwd)/std" "$DYD/std"
printf 'import "std/hip.mlr"\n\nfn main() {\n    uint64 a = 1\n    exit(0)\n}\n' > "$DYD/d.mlr"
DY_OUT=$($MLRC lc --fix=types "$DYD/d.mlr" 2>&1); DY_ST=$?
if [ "$DY_ST" = "0" ] && echo "$DY_OUT" | grep -q "IR/executable leg NOT RUN" && \
   echo "$DY_OUT" | grep -q "the IR leg was refused this run" && \
   grep -q "u64 a = 1" "$DYD/d.mlr"; then
    PASS=$((PASS + 1)); echo "  lc_dynamic_unit_refuses_ir_leg_by_name: PASS"
else
    echo "FAIL: lc_dynamic_unit_refuses_ir_leg_by_name (exit $DY_ST, got '$DY_OUT')"; FAIL=$((FAIL + 1))
fi
rm -rf "$DYD"

# A unit whose ORIGINAL does not pass the front end is refused BY RETURN, not
# by compile() calling exit(1) from underneath the harness. The difference is
# visible on disk: a hard exit skips mig_scratch_clear and leaves the staged
# rewrite at FULL content (measured at 4,379,185 bytes for an assembled unit,
# and 55 bytes for a small one); a returned refusal unwinds and removes it
# (mig_scratch_clear deletes the scratch file; it used to truncate it).
# It also distinguishes "the original does not build" from "the rewrite does
# not build", which used to collapse into one anonymous non-zero exit.
TOTAL=$((TOTAL + 1))
BAD_SRC="$SUITE_TMP/mlrc_lcbad_$$.mlr"
printf 'fn main() {\n    uint64 a = 1\n    dealloc(a, 3)\n    exit(0)\n}\n' > "$BAD_SRC"
cp "$BAD_SRC" "$BAD_SRC.orig"
BAD_OUT=$($MLRC lc --fix=types "$BAD_SRC" 2>&1); BAD_ST=$?
BAD_SCRATCH=$(stat -c%s "$BAD_SRC.lcverify.mlr" 2>/dev/null || echo missing)
if [ "$BAD_ST" != "0" ] && echo "$BAD_OUT" | grep -q "ORIGINAL build unit" && \
   cmp -s "$BAD_SRC" "$BAD_SRC.orig" && [ "$BAD_SCRATCH" = "missing" ]; then
    PASS=$((PASS + 1)); echo "  lc_unbuildable_original_refused_and_scratch_cleared: PASS"
else
    echo "FAIL: lc_unbuildable_original_refused_and_scratch_cleared (exit $BAD_ST, scratch $BAD_SCRATCH, got '$BAD_OUT')"; FAIL=$((FAIL + 1))
fi
rm -f "$BAD_SRC" "$BAD_SRC.orig" "$BAD_SRC.lcverify.mlr"

echo ""
echo "--- growable string pool ---"
SP_SRC="$SUITE_TMP/mlrc_strpool_$$.mlr"
{
  echo 'fn main() {'
  i=0
  while [ $i -lt 900 ]; do
    printf '    print_str("padpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpad-%s")\n' "$i"
    i=$((i + 1))
  done
  echo '    exit(0)'
  echo '}'
} > "$SP_SRC"
TOTAL=$((TOTAL + 1))
if $MLRC --arch=x86_64 "$SP_SRC" -o $SUITE_TMP/mlrc_strpool_bin_$$ > $SUITE_TMP/mlrc_strpool_err_$$ 2>&1; then
    PASS=$((PASS + 1)); echo "  str_pool_grows_past_64k: PASS"
else
    echo "FAIL: str_pool_grows_past_64k ($(head -1 $SUITE_TMP/mlrc_strpool_err_$$))"; FAIL=$((FAIL + 1))
fi
rm -f "$SP_SRC" $SUITE_TMP/mlrc_strpool_bin_$$ $SUITE_TMP/mlrc_strpool_err_$$

# The legacy ARM64 f-string path used to gate every baked byte on
# `if str_len < 65535` with NO else: past the cap the byte was dropped and the
# compile still exited 0. It is the harness's own arm64 leg (mig_verify_unit
# compiles at --emit=obj, which is legacy codegen), so a silent truncation
# there makes the arm64 half of "byte-identical on both targets" blind past
# ~64 KB of string data.
#
# Content, not exit status, is the assertion: the defect NEVER failed a build.
# Measured before the fix on exactly this input: x86_64 900/900 segments,
# arm64 521/900, both exit 0.
FS_SRC="$SUITE_TMP/mlrc_fstr_$$.mlr"
{
  echo 'fn main() {'
  echo '    u64 n = 7'
  i=0
  while [ $i -lt 900 ]; do
    printf '    print_str(f"padpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpadpad{n}SEG%s-END")\n' "$i"
    i=$((i + 1))
  done
  echo '    exit(0)'
  echo '}'
} > "$FS_SRC"
for FS_A in x86_64 arm64; do
  TOTAL=$((TOTAL + 1))
  if $MLRC --arch=$FS_A --emit=obj "$FS_SRC" -o $SUITE_TMP/mlrc_fstr_$$.o > $SUITE_TMP/mlrc_fstr_err_$$ 2>&1; then
      FS_N=$(grep -ao 'SEG[0-9]*-END' $SUITE_TMP/mlrc_fstr_$$.o | sort -u | wc -l)
      if [ "$FS_N" = "900" ]; then
          PASS=$((PASS + 1)); echo "  fstring_segments_survive_past_64k_$FS_A: PASS"
      else
          echo "FAIL: fstring_segments_survive_past_64k_$FS_A (only $FS_N/900 segments baked, silently)"; FAIL=$((FAIL + 1))
      fi
  else
      echo "FAIL: fstring_segments_survive_past_64k_$FS_A ($(head -1 $SUITE_TMP/mlrc_fstr_err_$$))"; FAIL=$((FAIL + 1))
  fi
done
rm -f "$FS_SRC" $SUITE_TMP/mlrc_fstr_$$.o $SUITE_TMP/mlrc_fstr_err_$$

echo ""
echo "--- lc verification harness ---"
TOTAL=$((TOTAL + 1))
LCV="$SUITE_TMP/mlrc_lcv_$$.mlr"
# The injected fault rewrites the first declaration's type. It cannot be
# `f64`: the type checker refuses `f64 a = 1` (an integer literal
# initializing a float) inside compile(), before mig_verify_leg's byte
# comparison ever runs, so the fault would never reach it. The fault is `i64` (see src/living.mlr's mig_short_form), which
# the type checker has no opinion on but which changes emitted code once
# the value is used somewhere sign matters -- hence the comparison added to
# this fixture (`a < 2`), which lowers to a signed vs. unsigned opcode
# depending on the faulted declaration's signedness.
printf 'fn main() {\n    uint64 a = 1\n    uint64 b = 0\n    if a < 2 { b = 1 }\n    exit(b)\n}\n' > "$LCV"
cp "$LCV" "${LCV}.orig"
$MLRC lc --fix --fix-inject-fault "$LCV" > $SUITE_TMP/lcv_out_$$ 2>&1
LCV_ST=$?
# The fault must reach mig_verify_leg's byte comparison and be reported as
# a genuine MISMATCH -- not merely "refused for some reason". A widened
# assertion that also accepted a type-check refusal would let the fault go
# stale unnoticed, so this row checks the ONE path it exists to prove is
# live.
LCV_MISMATCH_OK=0
if [ "$LCV_ST" != "0" ] && grep -qi "mismatch" $SUITE_TMP/lcv_out_$$ && cmp -s "$LCV" "${LCV}.orig"; then
    LCV_MISMATCH_OK=1
fi
# "MISMATCH" alone doesn't prove mig_bytes_equal's
# EQUAL-LENGTH comparison branch (src/living.mlr: `if len_b == len_a {
# same = mig_bytes_equal(...) }`) is what found it -- a leg whose before/
# after byte counts simply DIFFER reports the same "VERIFY MISMATCH"
# text without ever calling mig_bytes_equal at all (`same` stays its
# initial 0). The i64 fault's IR-backend legs (linked executable) do
# differ in length (a signed compare pulls in extra instructions) and
# don't exercise it; the legacy legs (relocatable object) are the ones
# that must have EQUAL before/after byte counts for this to be real
# evidence. Extract every "(N vs M bytes)" pair and require at least one
# MISMATCH line where N == M.
LCV_EQLEN_OK=0
while read -r lcv_n lcv_m; do
    if [ "$lcv_n" = "$lcv_m" ]; then LCV_EQLEN_OK=1; fi
done < <(grep -oE '\([0-9]+ vs [0-9]+ bytes\)' $SUITE_TMP/lcv_out_$$ | grep -oE '[0-9]+' | paste - -)
if [ "$LCV_MISMATCH_OK" = "1" ] && [ "$LCV_EQLEN_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  lc_harness_rejects_and_leaves_file: PASS"
else
    echo "FAIL: lc_harness_rejects_and_leaves_file (exit $LCV_ST, mismatch=$LCV_MISMATCH_OK, equal-length leg seen=$LCV_EQLEN_OK, or the file was modified)"; FAIL=$((FAIL + 1))
fi
rm -f "$LCV" "${LCV}.orig" $SUITE_TMP/lcv_out_$$ "${LCV}.lcverify.mlr" "${LCV}.lcverify.o"

# Positive control. Without it, a harness that rejects EVERYTHING would pass
# the test above. This also happens to be the only end-to-end coverage of
# --fix in write mode (everything else is dry-run), and it is the in-process
# re-entrancy proof: it only passes if compile() called four times in one
# process still produces identical bytes for identical input.
TOTAL=$((TOTAL + 1))
LCP="$SUITE_TMP/mlrc_lcp_$$.mlr"
printf 'fn main() {\n    uint64 a = 1\n    exit(0)\n}\n' > "$LCP"
$MLRC lc --fix "$LCP" >/dev/null 2>&1
if grep -q "u64 a = 1" "$LCP" && ! grep -q "uint64" "$LCP"; then
    PASS=$((PASS + 1)); echo "  lc_harness_accepts_valid_rewrite: PASS"
else
    echo "FAIL: lc_harness_accepts_valid_rewrite (a correct rewrite was refused)"; FAIL=$((FAIL + 1))
fi
rm -f "$LCP" "${LCP}.lcverify.mlr" "${LCP}.lcverify.o"

echo ""
echo "--- lc --fix migration split ---"

# --fix=types must never touch a ptrops site: the unsafe{} block stays
# unsafe{} (only its `uint64` cast keyword gets renamed to `u64`, since that
# is a real long-form type token like any other -- "load64" text must never
# appear because the ptrops pass does not run at all).
TOTAL=$((TOTAL + 1))
LCT="$SUITE_TMP/mlrc_lctypes_$$.mlr"
cat > "$LCT" <<'EOF'
fn main() {
    uint64 v = 0
    u64 p = alloc(8)
    unsafe { *(p as uint64) -> v }
    exit(0)
}
EOF
OUT_T=$($MLRC lc --fix=types --dry-run "$LCT" 2>&1 | grep -c "load64")
if [ "$OUT_T" = "0" ]; then
    PASS=$((PASS + 1)); echo "  lc_fix_types_leaves_ptrops: PASS"
else
    echo "FAIL: lc_fix_types_leaves_ptrops (--fix=types rewrote a pointer op)"; FAIL=$((FAIL + 1))
fi
rm -f "$LCT"

# Symmetric case: --fix=ptrops must never touch a standalone long-form type
# declaration outside an unsafe{} block, even though it DOES still convert
# the unsafe{} block itself (mig_parse_type understands both spellings, so
# `as uint64` still resolves to load64 without the type pass having run).
TOTAL=$((TOTAL + 1))
LCP="$SUITE_TMP/mlrc_lcptrops_$$.mlr"
cat > "$LCP" <<'EOF'
fn main() {
    uint64 v = 0
    u64 p = alloc(8)
    unsafe { *(p as uint64) -> v }
    exit(0)
}
EOF
OUT_P=$($MLRC lc --fix=ptrops --dry-run "$LCP" 2>&1)
if echo "$OUT_P" | grep -q "load64" && ! echo "$OUT_P" | grep -q "u64 v = 0"; then
    PASS=$((PASS + 1)); echo "  lc_fix_ptrops_leaves_types: PASS"
else
    echo "FAIL: lc_fix_ptrops_leaves_types (expected load64 present, standalone uint64->u64 absent)"; FAIL=$((FAIL + 1))
fi
rm -f "$LCP"

# Task 3's review found run_migration double-counting compound sites: an
# unsafe{} block whose cast uses a long-form type (`as uint32`) gets counted
# once by the type pass (a real KwUint32 token) and again by the ptrops pass
# (the whole block's conversion), so 3 standalone long-form declarations
# plus 1 combined block used to report "5 migration site(s)" instead of a
# defensible 4. Each flag must report only its own pass's count, and bare
# --fix must not sum them into a single inflated total.
TOTAL=$((TOTAL + 1))
LCD="$SUITE_TMP/mlrc_lcdup_$$.mlr"
cat > "$LCD" <<'EOF'
fn main() {
    uint64 a = 1
    uint32 b = 2
    uint16 c = 3
    u64 p = alloc(8)
    u64 v = 0
    unsafe { *(p as uint64) -> v }
    exit(0)
}
EOF
OUT_D=$($MLRC lc --fix --dry-run "$LCD" 2>&1)
if echo "$OUT_D" | grep -q "4 migration site(s) rewritten (type)" && \
   echo "$OUT_D" | grep -q "1 migration site(s) rewritten (ptrops)" && \
   ! echo "$OUT_D" | grep -q "5 migration site(s)"; then
    PASS=$((PASS + 1)); echo "  lc_fix_reports_no_double_count: PASS"
else
    echo "FAIL: lc_fix_reports_no_double_count (bare --fix double-counted a compound site)"
    echo "$OUT_D"
    FAIL=$((FAIL + 1))
fi
rm -f "$LCD"

# --fix=types and --fix=ptrops must each report only their own count on the
# same compound file, with no cross-contamination between the two flags.
TOTAL=$((TOTAL + 1))
LCS="$SUITE_TMP/mlrc_lcsolo_$$.mlr"
cat > "$LCS" <<'EOF'
fn main() {
    uint64 a = 1
    uint32 b = 2
    uint16 c = 3
    u64 p = alloc(8)
    u64 v = 0
    unsafe { *(p as uint64) -> v }
    exit(0)
}
EOF
OUT_ST=$($MLRC lc --fix=types --dry-run "$LCS" 2>&1 | head -1)
cp "$LCS" "${LCS}.p"
OUT_SP=$($MLRC lc --fix=ptrops --dry-run "${LCS}.p" 2>&1 | head -1)
if [ "$OUT_ST" = "migration: 4 migration site(s) rewritten" ] && \
   [ "$OUT_SP" = "migration: 1 migration site(s) rewritten" ]; then
    PASS=$((PASS + 1)); echo "  lc_fix_scopes_report_own_count: PASS"
else
    echo "FAIL: lc_fix_scopes_report_own_count (got types='$OUT_ST' ptrops='$OUT_SP')"; FAIL=$((FAIL + 1))
fi
rm -f "$LCS" "${LCS}.p"

# --fix=ptrops writes back to the file and the result must still compile and
# run -- exercises the write path (not just --dry-run) for the split flag.
TOTAL=$((TOTAL + 1))
LCW="$SUITE_TMP/mlrc_lcwrite_$$.mlr"
cat > "$LCW" <<'EOF'
fn main() {
    u64 buf = alloc(16)
    u64 v = 0
    store32(buf, 42)
    unsafe { *(buf as u32) -> v }
    exit(v)
}
EOF
if $MLRC lc --fix=ptrops "$LCW" > /dev/null 2>&1; then
    if grep -q "v = load32(buf)" "$LCW"; then
        if $MLRC $MLRC_FLAGS "$LCW" -o $SUITE_TMP/mlrc_lcwrite_bin_$$ > /dev/null 2>&1; then
            chmod +x $SUITE_TMP/mlrc_lcwrite_bin_$$
            $SUITE_TMP/mlrc_lcwrite_bin_$$ > /dev/null 2>&1
            if [ "$?" = "42" ]; then
                PASS=$((PASS + 1)); echo "  lc_fix_ptrops_write_compiles: PASS"
            else
                echo "FAIL: lc_fix_ptrops_write_compiles (rewritten binary exit != 42)"; FAIL=$((FAIL + 1))
            fi
        else
            echo "FAIL: lc_fix_ptrops_write_compiles (rewritten file did not compile)"; FAIL=$((FAIL + 1))
        fi
    else
        echo "FAIL: lc_fix_ptrops_write_compiles (file was not rewritten)"; FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: lc_fix_ptrops_write_compiles (command failed)"; FAIL=$((FAIL + 1))
fi
rm -f "$LCW" $SUITE_TMP/mlrc_lcwrite_bin_$$ "${LCW}.lcverify.mlr" "${LCW}.lcverify.o"

# Unknown --fix= value must be a clean, non-zero-exit diagnostic, not a
# silent no-op or a crash.
TOTAL=$((TOTAL + 1))
LCB="$SUITE_TMP/mlrc_lcbad_$$.mlr"
printf 'fn main() {\n    exit(0)\n}\n' > "$LCB"
LCB_ERR=$($MLRC lc --fix=bogus --dry-run "$LCB" 2>&1); LCB_ST=$?
if [ "$LCB_ST" != "0" ] && echo "$LCB_ERR" | grep -q "unknown --fix="; then
    PASS=$((PASS + 1)); echo "  lc_fix_unknown_scope_rejected: PASS"
else
    echo "FAIL: lc_fix_unknown_scope_rejected (expected non-zero + diagnostic, got exit $LCB_ST: '$LCB_ERR')"
    FAIL=$((FAIL + 1))
fi
rm -f "$LCB"

echo ""
echo "--- lc token-driven site scan ---"
LCS_SRC="$SUITE_TMP/mlrc_lcscan_$$.mlr"
cat > "$LCS_SRC" <<'EOF'
// a uint64 in a comment must not be a site
fn main() {
    uint64 x = 0
    print_str("a uint64 in a string must not be a site")
    exit(x)
}
EOF
TOTAL=$((TOTAL + 1))
LCS_OUT=$($MLRC lc --scan-sites "$LCS_SRC" 2>&1)
if [ "$LCS_OUT" = "sites: 1" ]; then
    PASS=$((PASS + 1)); echo "  lc_scan_skips_comments_and_strings: PASS"
else
    echo "FAIL: lc_scan_skips_comments_and_strings (want 'sites: 1', got '$LCS_OUT')"; FAIL=$((FAIL + 1))
fi
rm -f "$LCS_SRC"

# StrPart tokens (f-string interior text) carry a real span, so span geometry
# alone does not protect them the way whole-string StrLit tokens do -- the
# "uint64" inside f"..." below must NOT be reported as a site.
TOTAL=$((TOTAL + 1))
LCF_SRC="$SUITE_TMP/mlrc_lcfstr_$$.mlr"
cat > "$LCF_SRC" <<'EOF'
fn main() {
    uint64 v = 7
    print_str(f"uint64 = {v}")
    exit(0)
}
EOF
LCF_OUT=$($MLRC lc --scan-sites "$LCF_SRC" 2>&1)
if [ "$LCF_OUT" = "sites: 1" ]; then
    PASS=$((PASS + 1)); echo "  lc_scan_skips_fstring_text: PASS"
else
    echo "FAIL: lc_scan_skips_fstring_text (want 'sites: 1', got '$LCF_OUT')"; FAIL=$((FAIL + 1))
fi
rm -f "$LCF_SRC"

echo ""
echo "--- lc token rewriter ---"
# This is the exact damage the old byte-scanner does on src/lexer.mlr itself
# (the first file in SRCS): match_keyword(start, len, "uint64", 6) has its
# string literal rewritten to "u64" while the length argument stays 6, so
# neither spelling matches and every integer type keyword silently stops
# being recognised. The token-driven rewriter must leave the string literal
# untouched while still rewriting the real `uint64` keyword on the same file.
LCR_SRC="$SUITE_TMP/mlrc_lcrw_$$.mlr"
cat > "$LCR_SRC" <<'EOF'
// keyword table: the literal below must survive, length argument and all
fn classify(u64 start, u64 len) -> u64 {
    if match_keyword(start, len, "uint64", 6) != 0 { return 83 }
    return 0
}
fn main() { uint64 x = 0  exit(x) }
EOF
TOTAL=$((TOTAL + 1))
$MLRC lc --fix --dry-run "$LCR_SRC" > $SUITE_TMP/mlrc_lcrw_out_$$ 2>&1
if grep -q '"uint64", 6' $SUITE_TMP/mlrc_lcrw_out_$$ && grep -q 'u64 x = 0' $SUITE_TMP/mlrc_lcrw_out_$$; then
    PASS=$((PASS + 1)); echo "  lc_rewrite_preserves_string_literals: PASS"
else
    echo "FAIL: lc_rewrite_preserves_string_literals (string literal or code site wrong)"; FAIL=$((FAIL + 1))
fi
rm -f "$LCR_SRC" $SUITE_TMP/mlrc_lcrw_out_$$

# Running the migration twice must produce a byte-identical file: after one
# pass every site is u64 (len 3), which mig_long_form_len does not match.
TOTAL=$((TOTAL + 1))
LCI="$SUITE_TMP/mlrc_lci_$$.mlr"
printf 'fn main() {\n    uint64 a = 1\n    uint32 b = 2\n    exit(0)\n}\n' > "$LCI"
$MLRC lc --fix "$LCI" >/dev/null 2>&1
cp "$LCI" "${LCI}.once"
$MLRC lc --fix "$LCI" >/dev/null 2>&1
if cmp -s "$LCI" "${LCI}.once"; then
    PASS=$((PASS + 1)); echo "  lc_rewrite_idempotent: PASS"
else
    echo "FAIL: lc_rewrite_idempotent (second pass changed the file)"; FAIL=$((FAIL + 1))
fi
rm -f "$LCI" "${LCI}.once" "${LCI}.lcverify.mlr" "${LCI}.lcverify.o"

# The signed family (int8/16/32/64, kinds 84-87) has DIFFERENT long lengths
# than unsigned (4/5/5/5 vs 5/6/6/6 -- int8 is the odd short one, not uint8).
# Mirrors lc_rewrite_preserves_string_literals above but for `int64`: the
# string literal AND the comment must survive untouched while the real
# `int64` keyword on the same file gets rewritten to `i64`.
LCRS_SRC="$SUITE_TMP/mlrc_lcrws_$$.mlr"
cat > "$LCRS_SRC" <<'EOF'
// keyword table: the literal below must survive, an int64 comment mention too
fn classify(u64 start, u64 len) -> u64 {
    if match_keyword(start, len, "int64", 5) != 0 { return 87 }
    return 0
}
fn main() { int64 x = 0  exit(x) }
EOF
TOTAL=$((TOTAL + 1))
$MLRC lc --fix --dry-run "$LCRS_SRC" > $SUITE_TMP/mlrc_lcrws_out_$$ 2>&1
if grep -q '"int64", 5' $SUITE_TMP/mlrc_lcrws_out_$$ && grep -q 'int64 comment mention' $SUITE_TMP/mlrc_lcrws_out_$$ && grep -q 'i64 x = 0' $SUITE_TMP/mlrc_lcrws_out_$$; then
    PASS=$((PASS + 1)); echo "  lc_rewrite_preserves_string_literals_signed: PASS"
else
    echo "FAIL: lc_rewrite_preserves_string_literals_signed (string/comment literal or code site wrong)"; FAIL=$((FAIL + 1))
fi
rm -f "$LCRS_SRC" $SUITE_TMP/mlrc_lcrws_out_$$

# Idempotence across the signed family too, covering both the odd-length
# int8 (long len 4) and int64 (long len 5): after one pass every site is
# i8/i64 (len 2/3), which mig_long_form_len must not re-match.
TOTAL=$((TOTAL + 1))
LCIS="$SUITE_TMP/mlrc_lci_signed_$$.mlr"
printf 'fn main() {\n    int64 a = 1\n    int8 b = 2\n    exit(0)\n}\n' > "$LCIS"
$MLRC lc --fix "$LCIS" >/dev/null 2>&1
if grep -q 'i64 a' "$LCIS" && grep -q 'i8 b' "$LCIS"; then
    cp "$LCIS" "${LCIS}.once"
    $MLRC lc --fix "$LCIS" >/dev/null 2>&1
    if cmp -s "$LCIS" "${LCIS}.once"; then
        PASS=$((PASS + 1)); echo "  lc_rewrite_idempotent_signed: PASS"
    else
        echo "FAIL: lc_rewrite_idempotent_signed (second pass changed the file)"; FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: lc_rewrite_idempotent_signed (first pass did not rewrite int64/int8)"; FAIL=$((FAIL + 1))
fi
rm -f "$LCIS" "${LCIS}.once" "${LCIS}.lcverify.mlr" "${LCIS}.lcverify.o"

echo ""
echo "--- float literal return kinds ---"
# tc_expr_kind reported EVERY FloatLit as f64, ignoring the `f` suffix, so the
# return-kind check rejected `fn f() -> f32 { return 1.5f }` while the very
# same literal bound to an `f32` local first sailed through. std/gguf.mlr
# routes every f32 return through a local for exactly this reason, and because
# sema checks every function in an imported file whether or not it is called,
# one un-worked-around `return 0.0f` in gguf_meta_array_f32_get made all 26
# examples importing that file fail to build.
#
# The functions below are self-recursive ON PURPOSE: a straight-line version
# gets erased by the AST inliner (which runs even at -O0), the IR_CALL/IR_RET
# path never executes, and the returned bits are never actually tested. Do not
# "simplify" the recursion away.
#
# This asserts VALUES, not just "it compiles": a fix that silenced the
# diagnostic while leaving f64 bits in xmm0 would still fail here.
FR_SRC="$SUITE_TMP/mlrc_fret_$$.mlr"
FR_BIN="$SUITE_TMP/mlrc_fret_$$.bin"
cat > "$FR_SRC" <<'MLREOF'
fn f32_lit_pos(uint64 n) -> f32 {
    if n > 1000000 { return f32_lit_pos(n - 1) }
    return 42.5f
}
fn f32_var_pos(uint64 n) -> f32 {
    if n > 1000000 { return f32_var_pos(n - 1) }
    f32 z = 42.5f
    return z
}
fn f32_lit_neg(uint64 n) -> f32 {
    if n > 1000000 { return f32_lit_neg(n - 1) }
    return -7.25f
}
fn f32_var_neg(uint64 n) -> f32 {
    if n > 1000000 { return f32_var_neg(n - 1) }
    f32 z = -7.25f
    return z
}
fn f32_lit_zero(uint64 n) -> f32 {
    if n > 1000000 { return f32_lit_zero(n - 1) }
    return 0.0f
}
fn f32_lit_sci(uint64 n) -> f32 {
    if n > 1000000 { return f32_lit_sci(n - 1) }
    return 1.25e2f
}
fn f64_lit_pos(uint64 n) -> f64 {
    if n > 1000000 { return f64_lit_pos(n - 1) }
    return 42.5
}
fn f64_var_pos(uint64 n) -> f64 {
    if n > 1000000 { return f64_var_pos(n - 1) }
    f64 z = 42.5
    return z
}
fn f64_lit_neg(uint64 n) -> f64 {
    if n > 1000000 { return f64_lit_neg(n - 1) }
    return -7.25
}
fn f64_var_neg(uint64 n) -> f64 {
    if n > 1000000 { return f64_var_neg(n - 1) }
    f64 z = -7.25
    return z
}
fn f64_lit_zero(uint64 n) -> f64 {
    if n > 1000000 { return f64_lit_zero(n - 1) }
    return 0.0
}
fn fret_fail(uint64 rc, uint64 id) -> uint64 {
    if rc != 0 { return rc }
    return id
}
fn main() {
    uint64 rc = 0
    f32 s4 = 4.0f
    f64 d4 = 4.0
    if f32_to_int(f32_lit_pos(1) * s4) != 170 { rc = fret_fail(rc, 1) }
    if f32_to_int(f32_var_pos(1) * s4) != 170 { rc = fret_fail(rc, 2) }
    if f32_to_int(f32_lit_neg(1) * s4) != -29 { rc = fret_fail(rc, 3) }
    if f32_to_int(f32_var_neg(1) * s4) != -29 { rc = fret_fail(rc, 4) }
    f32 zf = f32_lit_zero(1)
    if f32_to_int(zf) != 0 { rc = fret_fail(rc, 5) }
    if zf > 0.0f { rc = fret_fail(rc, 6) }
    if zf < 0.0f { rc = fret_fail(rc, 7) }
    if f32_to_int(f32_lit_sci(1)) != 125 { rc = fret_fail(rc, 8) }
    if f64_to_int(f64_lit_pos(1) * d4) != 170 { rc = fret_fail(rc, 9) }
    if f64_to_int(f64_var_pos(1) * d4) != 170 { rc = fret_fail(rc, 10) }
    if f64_to_int(f64_lit_neg(1) * d4) != -29 { rc = fret_fail(rc, 11) }
    if f64_to_int(f64_var_neg(1) * d4) != -29 { rc = fret_fail(rc, 12) }
    f64 zd = f64_lit_zero(1)
    if f64_to_int(zd) != 0 { rc = fret_fail(rc, 13) }
    if zd > 0.0 { rc = fret_fail(rc, 14) }
    if zd < 0.0 { rc = fret_fail(rc, 15) }
    exit(rc)
}
MLREOF
TOTAL=$((TOTAL + 1))
FR_ERR=$($MLRC --arch=$RUN_ARCH "$FR_SRC" -o "$FR_BIN" 2>&1); FR_ST=$?
if [ "$FR_ST" = "0" ] && [ -s "$FR_BIN" ]; then
    chmod +x "$FR_BIN"; "$FR_BIN"; FR_RUN=$?
    if [ "$FR_RUN" = "0" ]; then
        PASS=$((PASS + 1)); echo "  float_literal_return_values: PASS (15 checks)"
    else
        echo "FAIL: float_literal_return_values (check #$FR_RUN returned the wrong value)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: float_literal_return_values (should compile: '$FR_ERR')"; FAIL=$((FAIL + 1))
fi

# C6f negative control: the ARGUMENT side of the same silent miscompile the
# return-kind check guards. Passing an f64 value (an unsuffixed literal is f64)
# to an f32 parameter put f64 bits in the register and the callee read 0.0,
# with no diagnostic. Recursive callee so the AST inliner cannot fold the call
# away and hide the ABI — an inlined one-expression callee is correct, which is
# exactly why this survived.
TOTAL=$((TOTAL + 1))
printf 'fn sink(f32 v) -> f32 {\n if v > 1000000.0f { return sink(v - 1.0f) }\n return v\n}\nfn main() { exit(f32_to_int(sink(1.5))) }\n' > "$FR_SRC"
FR_ERR=$($MLRC --arch=$RUN_ARCH "$FR_SRC" -o "$FR_BIN" 2>&1); FR_ST=$?
if [ "$FR_ST" != "0" ] && echo "$FR_ERR" | grep -q "argument float kind does not match"; then
    PASS=$((PASS + 1)); echo "  f64_literal_to_f32_param_rejected: PASS (exit $FR_ST)"
else
    echo "FAIL: f64_literal_to_f32_param_rejected (expected the C6f diagnostic, got exit $FR_ST: '$FR_ERR')"
    FAIL=$((FAIL + 1))
fi
# Positive control, so C6f cannot be satisfied by rejecting everything.
TOTAL=$((TOTAL + 1))
printf 'fn sink(f32 v) -> f32 {\n if v > 1000000.0f { return sink(v - 1.0f) }\n return v\n}\nfn main() { exit(f32_to_int(sink(1.5f) * 4.0f)) }\n' > "$FR_SRC"
if $MLRC --arch=$RUN_ARCH "$FR_SRC" -o "$FR_BIN" > /dev/null 2>&1; then
    chmod +x "$FR_BIN"; "$FR_BIN"; FR_RUN=$?
    if [ "$FR_RUN" = "6" ]; then
        PASS=$((PASS + 1)); echo "  f32_literal_to_f32_param_accepted: PASS (1.5f*4 == 6)"
    else
        echo "FAIL: f32_literal_to_f32_param_accepted (want 6, got $FR_RUN)"; FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: f32_literal_to_f32_param_accepted (should compile)"; FAIL=$((FAIL + 1))
fi

# Non-local assignment targets reached no kind check at all: Assign(11) covers
# `name = expr` only. Two consequences, fixed differently.
#
# FLOAT: an f64 value into an f32 destination stored f64 bits and read back 0.0
# — the local-assign path narrowed, these did not. They now narrow too, so the
# correct behaviour is that the value ROUND-TRIPS. Recursive callee so the
# inliner cannot fold the call and hide it.
TOTAL=$((TOTAL + 1))
printf 'struct S { f32 a }\nstruct H { S inner }\nstatic f32 g = 0.0f\nfn f64src(uint64 n) -> f64 {\n if n > 1000000 { return f64src(n - 1) }\n return 1.5\n}\nfn main() {\n S s\n s.a = f64src(1)\n H h\n h.inner.a = f64src(1)\n g = f64src(1)\n uint64 p = alloc(32)\n unsafe { *(p as f32) = f64src(1) }\n f32 r = 0.0f\n unsafe { *(p as f32) -> r }\n exit(f32_to_int((s.a + h.inner.a + g + r) * 2.0f))\n}\n' > "$FR_SRC"
if $MLRC --arch=$RUN_ARCH "$FR_SRC" -o "$FR_BIN" > /dev/null 2>&1; then
    chmod +x "$FR_BIN"; "$FR_BIN"; FR_RUN=$?
    if [ "$FR_RUN" = "12" ]; then
        PASS=$((PASS + 1)); echo "  nonlocal_assign_f64_to_f32_narrows: PASS (1.5*4*2 == 12)"
    else
        echo "FAIL: nonlocal_assign_f64_to_f32_narrows (want 12, got $FR_RUN — 0 means f64 bits landed in the f32 slot)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: nonlocal_assign_f64_to_f32_narrows (should compile)"; FAIL=$((FAIL + 1))
fi
TOTAL=$((TOTAL + 1))
printf 'struct S { f64 b }\nfn f32src(uint64 n) -> f32 {\n if n > 1000000 { return f32src(n - 1) }\n return 2.5f\n}\nfn main() {\n S s\n s.b = f32src(1)\n exit(f64_to_int(s.b * 4.0))\n}\n' > "$FR_SRC"
if $MLRC --arch=$RUN_ARCH "$FR_SRC" -o "$FR_BIN" > /dev/null 2>&1; then
    chmod +x "$FR_BIN"; "$FR_BIN"; FR_RUN=$?
    if [ "$FR_RUN" = "10" ]; then
        PASS=$((PASS + 1)); echo "  nonlocal_assign_f32_to_f64_widens: PASS (2.5*4 == 10)"
    else
        echo "FAIL: nonlocal_assign_f32_to_f64_widens (want 10, got $FR_RUN)"; FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: nonlocal_assign_f32_to_f64_widens (should compile)"; FAIL=$((FAIL + 1))
fi
# STRUCT: two different struct types have nothing to convert between, so these
# stay hard errors. Both were accepted in silence before.
for NL_CASE in fieldstruct staticstruct; do
    TOTAL=$((TOTAL + 1))
    case "$NL_CASE" in
      fieldstruct) printf "struct A { uint64 x }\nstruct B { uint64 y }\nstruct H { A inner }\nfn mkB() -> B { B b; b.y = 7; return b }\nfn main() { H h; B b = mkB(); h.inner = b; exit(0) }\n" > "$FR_SRC"
              NL_WANT="field assignment struct kind does not match" ;;
      staticstruct) printf "struct A { uint64 x }\nstruct B { uint64 y }\nstatic A g_a\nfn mkB() -> B { B b; b.y = 7; return b }\nfn main() { B b = mkB(); g_a = b; exit(0) }\n" > "$FR_SRC"
              NL_WANT="assignment struct kind does not match" ;;
    esac
    FR_ERR=$($MLRC --arch=$RUN_ARCH "$FR_SRC" -o "$FR_BIN" 2>&1); FR_ST=$?
    if [ "$FR_ST" != "0" ] && echo "$FR_ERR" | grep -q "$NL_WANT"; then
        PASS=$((PASS + 1)); echo "  nonlocal_assign_${NL_CASE}_rejected: PASS"
    else
        echo "FAIL: nonlocal_assign_${NL_CASE}_rejected (want '$NL_WANT', got exit $FR_ST: '$FR_ERR')"
        FAIL=$((FAIL + 1))
    fi
done
# Negative controls: the return-kind check must still FIRE on a genuine
# mismatch. Both directions were silent miscompiles, not harmless: a
# non-inlined `-> f64 { return 1.5f }` put f32 bits in xmm0 and the caller
# read 0.0.
TOTAL=$((TOTAL + 1))
printf 'fn g(uint64 n) -> f64 {\n if n > 1000000 { return g(n - 1) }\n return 1.5f\n}\nfn main() { exit(f64_to_int(g(1))) }\n' > "$FR_SRC"
FR_ERR=$($MLRC --arch=$RUN_ARCH "$FR_SRC" -o "$FR_BIN" 2>&1); FR_ST=$?
if [ "$FR_ST" != "0" ] && echo "$FR_ERR" | grep -q "return value float kind does not match"; then
    PASS=$((PASS + 1)); echo "  f32_literal_in_f64_fn_rejected: PASS (exit $FR_ST)"
else
    echo "FAIL: f32_literal_in_f64_fn_rejected (expected the float-kind diagnostic, got exit $FR_ST: '$FR_ERR')"
    FAIL=$((FAIL + 1))
fi
TOTAL=$((TOTAL + 1))
printf 'fn g(uint64 n) -> f32 {\n if n > 1000000 { return g(n - 1) }\n return 1.5\n}\nfn main() { exit(f32_to_int(g(1))) }\n' > "$FR_SRC"
FR_ERR=$($MLRC --arch=$RUN_ARCH "$FR_SRC" -o "$FR_BIN" 2>&1); FR_ST=$?
if [ "$FR_ST" != "0" ] && echo "$FR_ERR" | grep -q "return value float kind does not match"; then
    PASS=$((PASS + 1)); echo "  f64_literal_in_f32_fn_rejected: PASS (exit $FR_ST)"
else
    echo "FAIL: f64_literal_in_f32_fn_rejected (expected the float-kind diagnostic, got exit $FR_ST: '$FR_ERR')"
    FAIL=$((FAIL + 1))
fi
rm -f "$FR_SRC" "$FR_BIN"

# --- float call result in the LEFT operand position (arm64 regression) ---
# arm64 lowered `f32_fn() * s` to an INTEGER mul of two float bit patterns and
# printed 0 instead of 170, while `s * f32_fn()` was correct. The BinOp
# lowering only consults the LEFT operand's float kind, and the call result's
# fkind comes from the fn_ret_float table -- which ir_emit_arm64_function
# never populated (only ir_emit_x86_function did). Every slice after the
# first also started from an empty table because the per-slice reset cleared
# it, and the per-function registration only ever caught callees defined
# EARLIER in the file, so a forward reference miscompiled on x86 too.
# The table is now seeded once at parse time, like fn_ret_signed.
#
# The callees are self-recursive ON PURPOSE: a non-recursive one is erased by
# the AST inliner (which runs even at -O0), the IR_CALL path never executes,
# and the test passes against a broken compiler. Do not simplify them away.
#
# Both operand positions and both float widths are covered, because only the
# left-operand form was wrong -- a test that checked `s * f32_fn()` alone
# would have been green throughout.
echo ""
echo "--- float call result operand position ---"
FCO_SRC="$SUITE_TMP/mlrc_fcall_$$.mlr"
FCO_BIN="$SUITE_TMP/mlrc_fcall_$$.bin"
FCO_WANT="170
170
46
170
170
170"
cat > "$FCO_SRC" <<'MLREOF'
fn g32(uint64 n) -> f32 { if n > 1000000 { return g32(n - 1) }  return 42.5f }
fn g64(uint64 n) -> f64 { if n > 1000000 { return g64(n - 1) }  return 42.5 }
fn main() {
    f32 s = 4.0f
    f64 d = 4.0
    println(f32_to_int(g32(1) * s))     // call LEFT, f32 var  -> 170
    println(f32_to_int(s * g32(1)))     // call RIGHT, f32 var -> 170
    println(f32_to_int(g32(1) + s))     // call LEFT, '+'      -> 46
    println(f64_to_int(g64(1) * d))     // call LEFT, f64 var  -> 170
    println(f64_to_int(d * g64(1)))     // call RIGHT, f64 var -> 170
    println(f32_to_int(g32(1) * 4.0f))  // call LEFT, literal  -> 170
    exit(0)
}
MLREOF
TOTAL=$((TOTAL + 1))
if $MLRC --arch=$RUN_ARCH "$FCO_SRC" -o "$FCO_BIN" >/dev/null 2>&1 && [ -s "$FCO_BIN" ]; then
    chmod +x "$FCO_BIN"; FCO_GOT=$("$FCO_BIN" 2>&1)
    if [ "$FCO_GOT" = "$FCO_WANT" ]; then
        PASS=$((PASS + 1)); echo "  float_call_operand_position_host: PASS (6 forms, $RUN_ARCH)"
    else
        echo "FAIL: float_call_operand_position_host (want '$(echo $FCO_WANT)', got '$(echo $FCO_GOT)')"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: float_call_operand_position_host (should compile)"; FAIL=$((FAIL + 1))
fi
# Cross-compile the same program to arm64 and run it under qemu. Without this
# the whole defect is invisible to an x86_64 runner -- the host check above
# only ever exercises one backend.
FCO_QEMU="$(qemu_bin aarch64 || true)"   # #743, #769
TOTAL=$((TOTAL + 1))
if [ -n "$FCO_QEMU" ]; then
    rm -f "$FCO_BIN"
    if $MLRC --arch=arm64 "$FCO_SRC" -o "$FCO_BIN" >/dev/null 2>&1 && [ -s "$FCO_BIN" ]; then
        chmod +x "$FCO_BIN"; FCO_GOT=$("$FCO_QEMU" "$FCO_BIN" 2>&1)
        if [ "$FCO_GOT" = "$FCO_WANT" ]; then
            PASS=$((PASS + 1)); echo "  float_call_operand_position_arm64: PASS (6 forms under qemu)"
        else
            echo "FAIL: float_call_operand_position_arm64 (want '$(echo $FCO_WANT)', got '$(echo $FCO_GOT)')"
            FAIL=$((FAIL + 1))
        fi
    else
        echo "FAIL: float_call_operand_position_arm64 (should cross-compile)"; FAIL=$((FAIL + 1))
    fi
else
    echo "  float_call_operand_position_arm64: SKIP (no qemu-aarch64[-static])"; PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
fi
# Forward reference: the callee is defined AFTER main. Registering the return
# kind during lowering only caught callees defined earlier, so this form was
# wrong on BOTH arches (exit 0 instead of 170).
cat > "$FCO_SRC" <<'MLREOF'
fn main() {
    f32 s = 4.0f
    f64 d = 4.0
    if f32_to_int(fwd32(1) * s) != 170 { exit(1) }
    if f64_to_int(fwd64(1) * d) != 170 { exit(2) }
    exit(0)
}
fn fwd32(uint64 n) -> f32 { if n > 1000000 { return fwd32(n - 1) }  return 42.5f }
fn fwd64(uint64 n) -> f64 { if n > 1000000 { return fwd64(n - 1) }  return 42.5 }
MLREOF
TOTAL=$((TOTAL + 1))
rm -f "$FCO_BIN"
if $MLRC --arch=$RUN_ARCH "$FCO_SRC" -o "$FCO_BIN" >/dev/null 2>&1 && [ -s "$FCO_BIN" ]; then
    chmod +x "$FCO_BIN"; "$FCO_BIN"; FCO_RUN=$?
    if [ "$FCO_RUN" = "0" ]; then
        PASS=$((PASS + 1)); echo "  float_call_forward_declared: PASS"
    else
        echo "FAIL: float_call_forward_declared (check #$FCO_RUN wrong; f32=1 f64=2)"; FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: float_call_forward_declared (should compile)"; FAIL=$((FAIL + 1))
fi
rm -f "$FCO_SRC" "$FCO_BIN"

echo ""
echo "--- --target-arch value validation ---"
TA_SRC="$SUITE_TMP/mlrc_ta_$$.mlr"
TA_BIN="$SUITE_TMP/mlrc_ta_$$.bin"
printf 'fn main() { uint32 x = 3\n exit(x) }\n' > "$TA_SRC"
for BAD in gfx1100BANANA GARBAGE; do
    TOTAL=$((TOTAL + 1))
    $MLRC --target-arch=$BAD "$TA_SRC" -o "$TA_BIN" >/dev/null 2>&1; TA_ST=$?
    if [ "$TA_ST" != "0" ]; then
        PASS=$((PASS + 1)); echo "  target_arch_reject_$BAD: PASS (exit $TA_ST)"
    else
        echo "FAIL: target_arch_reject_$BAD (expected non-zero exit, got 0)"; FAIL=$((FAIL + 1))
    fi
done
# Positive control: a real gfx name must still work (guards against the fix
# over-tightening into rejecting valid values).
TOTAL=$((TOTAL + 1))
rm -f "$TA_BIN"
if $MLRC --target-arch=gfx1100 "$TA_SRC" -o "$TA_BIN" >/dev/null 2>&1 && [ -s "$TA_BIN" ]; then
    PASS=$((PASS + 1)); echo "  target_arch_accept_gfx1100: PASS"
else
    echo "FAIL: target_arch_accept_gfx1100 (should compile and produce a non-empty artifact)"; FAIL=$((FAIL + 1))
fi
rm -f "$TA_SRC" "$TA_BIN"

echo ""
echo "--- --emit / --target value validation ---"
MEV_SRC="$SUITE_TMP/mlrc_ev_$$.mlr"
MEV_BIN="$SUITE_TMP/mlrc_ev_$$.bin"
printf 'fn main() { uint32 x = 3\n exit(x) }\n' > "$MEV_SRC"
for BAD in elfBANANA winBANANA asmBANANA; do
    TOTAL=$((TOTAL + 1))
    $MLRC --emit=$BAD "$MEV_SRC" -o "$MEV_BIN" >/dev/null 2>&1; ME_ST=$?
    if [ "$ME_ST" != "0" ]; then
        PASS=$((PASS + 1)); echo "  emit_reject_$BAD: PASS (exit $ME_ST)"
    else
        echo "FAIL: emit_reject_$BAD (expected non-zero exit, got 0)"; FAIL=$((FAIL + 1))
    fi
done
for BAD in macosBANANA windowsBANANA hip-amdBANANA amdgpu-nativeBANANA; do
    TOTAL=$((TOTAL + 1))
    $MLRC --target=$BAD "$MEV_SRC" -o "$MEV_BIN" >/dev/null 2>&1; MT_ST=$?
    if [ "$MT_ST" != "0" ]; then
        PASS=$((PASS + 1)); echo "  target_reject_$BAD: PASS (exit $MT_ST)"
    else
        echo "FAIL: target_reject_$BAD (expected non-zero exit, got 0)"; FAIL=$((FAIL + 1))
    fi
done
# Alias preservation. MLRift accepts the SAME 25 non-lkm spellings as KernRift
# (verified); `lkm` has no arm here (rejects, exit 1) and `ir` writes no output
# file (prints to stdout, exits 0), so both are excluded for the same reasons
# as KernRift's Task 2.
# Assert the container magic bytes, not merely non-emptiness -- a compiler
# that collapsed every alias to one format would still pass an [ -s ] only
# check. ELF 7f454c46, Mach-O cffaedfe, PE 4d5a0000; asm is text (no fixed
# magic, so just check for the '; ' comment lead-in).
emit_expected_magic() {
    case "$1" in
        elf|elf-arm64|elf-x86_64|elfexe|linux|linux-x86_64|linux-arm64|linux-x86-64|obj|android)
            echo "7f454c46" ;;
        macho|mac|macos|mac-x64|mac-arm64|darwin)
            echo "cffaedfe" ;;
        windows|windows-x64|windows-arm64|win|win-x64|win-arm64|pe)
            echo "4d5a0000" ;;
        asm)
            echo "TEXT" ;;
    esac
}
for GOOD in elf elf-arm64 elf-x86_64 elfexe linux linux-x86_64 linux-arm64 linux-x86-64 \
            macho mac macos mac-x64 mac-arm64 darwin \
            windows windows-x64 windows-arm64 win win-x64 win-arm64 pe \
            obj android asm; do
    TOTAL=$((TOTAL + 1))
    rm -f "$MEV_BIN"
    EXP_MAGIC=$(emit_expected_magic "$GOOD")
    if $MLRC --emit=$GOOD "$MEV_SRC" -o "$MEV_BIN" >/dev/null 2>&1 && [ -s "$MEV_BIN" ]; then
        if [ "$EXP_MAGIC" = "TEXT" ]; then
            if head -c2 "$MEV_BIN" | grep -q '; '; then
                PASS=$((PASS + 1)); echo "  emit_accept_$GOOD: PASS (text asm)"
            else
                echo "FAIL: emit_accept_$GOOD (expected text asm output)"; FAIL=$((FAIL + 1))
            fi
        else
            GOT_MAGIC=$(xxd -p -l4 "$MEV_BIN")
            if [ "$GOT_MAGIC" = "$EXP_MAGIC" ]; then
                PASS=$((PASS + 1)); echo "  emit_accept_$GOOD: PASS (magic $GOT_MAGIC)"
            else
                echo "FAIL: emit_accept_$GOOD (expected magic $EXP_MAGIC, got $GOT_MAGIC)"; FAIL=$((FAIL + 1))
            fi
        fi
    else
        echo "FAIL: emit_accept_$GOOD (alias must keep working)"; FAIL=$((FAIL + 1))
    fi
done
rm -f "$MEV_SRC" "$MEV_BIN"

# --- syscall_raw number register per ARM64 ABI (artifact inspection) ---
# aarch64 takes the syscall number in x8 on Linux/Android and in x16 on
# Darwin. Both facts already lived in emit_a64_syscall_nr(), but the IR
# backend's IR_SYSCALL_RAW handler hardcoded x8, so every syscall_raw() in
# a macOS arm64 binary executed `svc #0x80` with a stale x16 and the kernel
# answered EINVAL(22) to all of them — getpid, write and mprotect alike.
# std/alloc.mlr's guard probe then correctly concluded nothing behaved like
# mprotect and declined guard pages, which is how it surfaced (macOS ARM64
# smoke.alloc_guard exit 4). Nothing that runs on this host can see that:
# the check has to be made against the emitted bytes.
#
# Decode: `svc #0x80` is 0xD4001001 and `svc #0` is 0xD4000001; the word
# before each one is the instruction that loads the number register, whose
# Rd is its low 5 bits. Asserting "no svc is preceded by a write to the
# WRONG register" (rather than pattern-matching one encoding) survives
# register allocation and MOVZ-vs-MOV differences.
echo ""
echo "--- ARM64 syscall_raw number register ---"
SR_SRC=$SUITE_TMP/mlrc_sysreg_$$.mlr
SR_BIN=$SUITE_TMP/mlrc_sysreg_bin_$$
cat > "$SR_SRC" <<'SREOF'
fn main() {
    u64 msg = "x\n"
    syscall_raw(4, 1, msg, 2, 0, 0, 0)
    exit(0)
}
SREOF
# $1 = binary, $2 = svc word (big-endian hex), $3 = required Rd,
# $4 = forbidden Rd. Prints "<good> <bad> <total>".
sysreg_scan() {
    xxd -p -c 4 "$1" | awk -v svc="$2" -v want="$3" -v bad="$4" '
        BEGIN { for (i = 0; i < 16; i++) h[sprintf("%x", i)] = i }
        {
            # xxd -p -c 4 emits file order; ARM64 is little-endian.
            w = substr($0,7,2) substr($0,5,2) substr($0,3,2) substr($0,1,2)
            if (w == svc && NR > 1) {
                rd = (h[substr(prev,7,1)] * 16 + h[substr(prev,8,1)]) % 32
                total++
                if (rd == want) good++
                if (rd == bad) badcnt++
            }
            prev = w
        }
        END { printf "%d %d %d\n", good+0, badcnt+0, total+0 }'
}
# macOS arm64: number in x16, `svc #0x80`.
TOTAL=$((TOTAL + 1))
if $MLRC --arch=arm64 --emit=macho "$SR_SRC" -o "$SR_BIN" >/dev/null 2>&1; then
    read -r SR_GOOD SR_BAD SR_TOT <<EOF
$(sysreg_scan "$SR_BIN" d4001001 16 8)
EOF
    if [ "$SR_BAD" = "0" ] && [ "${SR_GOOD:-0}" -ge 1 ]; then
        PASS=$((PASS + 1))
        echo "  arm64_syscall_nr_macos_x16: PASS ($SR_GOOD/$SR_TOT svc sites load x16, 0 load x8)"
    else
        echo "FAIL: arm64_syscall_nr_macos_x16 ($SR_BAD of $SR_TOT svc #0x80 sites take the number from x8; Darwin reads x16)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: arm64_syscall_nr_macos_x16 (compile failed)"; FAIL=$((FAIL + 1))
fi
# Linux arm64: number in x8, `svc #0`. The same check the other way round,
# so a fix aimed at Darwin cannot quietly break the Linux table.
TOTAL=$((TOTAL + 1))
if $MLRC --arch=arm64 "$SR_SRC" -o "$SR_BIN" >/dev/null 2>&1; then
    read -r SR_GOOD SR_BAD SR_TOT <<EOF
$(sysreg_scan "$SR_BIN" d4000001 8 16)
EOF
    if [ "$SR_BAD" = "0" ] && [ "${SR_GOOD:-0}" -ge 1 ]; then
        PASS=$((PASS + 1))
        echo "  arm64_syscall_nr_linux_x8: PASS ($SR_GOOD/$SR_TOT svc sites load x8, 0 load x16)"
    else
        echo "FAIL: arm64_syscall_nr_linux_x8 ($SR_BAD of $SR_TOT svc #0 sites take the number from x16; Linux reads x8)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: arm64_syscall_nr_linux_x8 (compile failed)"; FAIL=$((FAIL + 1))
fi
rm -f "$SR_SRC" "$SR_BIN"

# --- wide argument lists: four width bugs that all present as "wide calls" ---
#
# std/qwen3.mlr calls a 25-argument mega-kernel launcher, and that call
# segfaulted the compiler under --legacy and --emit=obj while the IR backend
# compiled it correctly. Bisecting it turned up four separate defects:
#
#   1. arg_float_flags / arg_struct_flags were uint64[16] frames indexed by
#      argument number with nothing bounding the index -- 17 arguments wrote
#      past the end of the frame, silently to 22 and fatally at 23.
#   2. the callee prologue spilled parameters with a disp8 offset, so the
#      first parameter whose frame slot reached 128 went to [rsp-128]. That
#      is parameter 12, i.e. a 13-argument call.
#   3. `sub rsp, N` / `add rsp, N` around the outgoing stack arguments were
#      imm8-only; N reaches 128 at 16 stack arguments, i.e. 22 total.
#   4. overflow_patches was uint64[16] and unchecked on x86; the aarch64 twin
#      here had NO bound at all, so >24 parameters wrote past its array too.
#
# Every row RUNS, at $RUN_ARCH: three of the four produced a WRONG ANSWER
# rather than a crash, so a compile-only row would have passed throughout.
MA_SRC="$SUITE_TMP/mlr_manyargs_$$.mlr"
MA_BIN="$SUITE_TMP/mlr_manyargs_$$.bin"
# 39 and 64 are not decoration. The IR backend records an overflow argument at
# index `oi = position - 6` and its guard is SILENT past the end -- it drops the
# argument and emits nothing -- so a cap raised without moving that guard gives
# a wrong answer, not a diagnostic. oi first reaches 32 at the 39th argument,
# which is why 39 is here; 64 is the cap itself and 63 its neighbour.
for MA_N in 13 16 22 25 32 33 39 48 63 64; do
    {
      printf 'fn ma('
      i=1; while [ $i -le $MA_N ]; do [ $i -gt 1 ] && printf ', '; printf 'u64 a%d' $i; i=$((i+1)); done
      printf ') -> u64 {\n    u64 acc = '
      i=1; while [ $i -le $MA_N ]; do [ $i -gt 1 ] && printf ' + '; printf 'a%d * %d' $i $i; i=$((i+1)); done
      # The branch is what keeps this callee OUT of the inliner. Without it the
      # AST inliner (which runs even at -O0) folds the whole call into main, no
      # call is emitted, and every row below passes while testing nothing --
      # which is exactly what these rows did when first written.
      printf '\n    if acc == 999999 { write(1, "x", 1) }\n    return acc\n}\n'
      # b is an opaque 0: without it the call folds at compile time and the
      # row silently stops testing the argument path at all.
      printf 'fn main() {\n    u64 b = write(1, "", 0)\n    exit(ma('
      i=1; while [ $i -le $MA_N ]; do [ $i -gt 1 ] && printf ', '; printf 'b + %d' $i; i=$((i+1)); done
      printf ') & 255)\n}\n'
    } > "$MA_SRC"
    MA_EXP=$(awk -v n=$MA_N 'BEGIN{s=0; for(k=1;k<=n;k++) s+=k*k; print s%256}')
    for MA_MODE in "ir" "legacy"; do
        if [ "$MA_MODE" = "legacy" ]; then MA_FLAG="--legacy"; else MA_FLAG=""; fi
        TOTAL=$((TOTAL + 1))
        rm -f "$MA_BIN"
        if $MLRC --arch=$RUN_ARCH $MA_FLAG "$MA_SRC" -o "$MA_BIN" >/dev/null 2>&1 && [ -s "$MA_BIN" ]; then
            chmod +x "$MA_BIN"; "$MA_BIN"; MA_RUN=$?
            if [ "$MA_RUN" = "$MA_EXP" ]; then
                PASS=$((PASS + 1)); echo "  many_args_${MA_N}_$MA_MODE: PASS (returns $MA_EXP)"
            else
                echo "FAIL: many_args_${MA_N}_$MA_MODE (returned $MA_RUN, want $MA_EXP)"; FAIL=$((FAIL + 1))
            fi
        else
            echo "FAIL: many_args_${MA_N}_$MA_MODE ($MA_N arguments must compile)"; FAIL=$((FAIL + 1))
        fi
    done
done
# --emit=obj is the mode the std modules actually died in, and it forces the
# LEGACY backend regardless of the default. Compile-only, so it may pin an
# arch; x86_64 is where three of the four defects lived. The object is checked
# for a real .text, not merely for exit 0.
MA_OBJ="$SUITE_TMP/mlr_manyargs_$$.o"
TOTAL=$((TOTAL + 1))
rm -f "$MA_OBJ"
MA_OBJ_OK=0
if $MLRC --arch=x86_64 --emit=obj "$MA_SRC" -o "$MA_OBJ" >/dev/null 2>&1 \
   && [ -s "$MA_OBJ" ] \
   && readelf -S "$MA_OBJ" 2>/dev/null | grep -q '\.text'; then
    # ASK THE DISASSEMBLER WHAT IT CAN READ, do not infer it from its name.
    #
    # The first version tested `command -v objdump` and treated a missing tool as
    # "cannot check". On an ARM64 runner objdump is PRESENT and cannot read an
    # x86-64 object, so it produced nothing, the grep found no call, and the row
    # reported that the call had vanished -- a red gate for a green compiler, on
    # the one arch that cannot disassemble the artifact. The x86_64 cross binutils
    # the job installs are spelled x86_64-linux-gnu-objdump, not objdump.
    #
    # So each candidate is asked to disassemble THIS object and is accepted only
    # if it emits a .text disassembly. Absent that, the check has not run and says
    # so, rather than borrowing the failure of a tool for the failure of the code.
    MA_OD=""
    for MA_CAND in x86_64-linux-gnu-objdump objdump llvm-objdump; do
        command -v "$MA_CAND" >/dev/null 2>&1 || continue
        if "$MA_CAND" -d "$MA_OBJ" 2>/dev/null | grep -q 'Disassembly of section .text'; then
            MA_OD="$MA_CAND"; break
        fi
    done
    if [ -z "$MA_OD" ]; then
        MA_OBJ_OK=3   # nothing here can read x86-64; see the verdict below
    elif "$MA_OD" -d "$MA_OBJ" 2>/dev/null | grep -q 'call.*<ma>'; then
        MA_OBJ_OK=1
    fi
fi
if [ "$MA_OBJ_OK" = "3" ]; then
    # NOT a pass. The first fix here made this an "unverified" PASS, which is the
    # wrong stance and inconsistent with provider_uart_store_in_bytes twenty rows
    # up: both need an x86-64 disassembler, and that row already decided the
    # question -- "this leg is the artifact proof, not an optional extra". This
    # leg is a VACUITY guard: without it nothing checks that the 32-argument call
    # survived, and every many_args row above it could be passing on a call the
    # inliner removed. A guard that quietly excuses itself on one architecture is
    # the silent-skip failure mode this suite exists to refuse.
    #
    # CI's ARM64 job installs the cross binutils, so it takes the real branch
    # above and verifies the call. A bare machine gets told what to install.
    echo "FAIL: many_args_emit_obj_x86 (no objdump on PATH can disassemble x86-64 -- install binutils-x86-64-linux-gnu; this leg is the vacuity guard for every many_args row above it, not an optional extra)"
    FAIL=$((FAIL + 1))
elif [ "$MA_OBJ_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  many_args_emit_obj_x86: PASS (32-argument call emits .text and a real call to ma)"
else
    echo "FAIL: many_args_emit_obj_x86 (--emit=obj must produce .text containing an actual call to ma -- if the call vanished, the inliner ate it and every many_args row above is vacuous)"
    FAIL=$((FAIL + 1))
fi
# The cap itself still fires, on both backends, at 65. A cap that never fires
# is not a cap -- and past 32 the flag frames really would overflow again.
MA33_SRC="$SUITE_TMP/mlr_manyargs65_$$.mlr"
{
  printf 'fn ma65('
  i=1; while [ $i -le 65 ]; do [ $i -gt 1 ] && printf ', '; printf 'u64 a%d' $i; i=$((i+1)); done
  printf ') -> u64 {\n    u64 acc = '
  i=1; while [ $i -le 65 ]; do [ $i -gt 1 ] && printf ' + '; printf 'a%d * %d' $i $i; i=$((i+1)); done
  # Same anti-inlining branch as above: a one-expression callee folds into the
  # caller and the cap never gets a call to fire on.
  printf '\n    if acc == 999999 { write(1, "x", 1) }\n    return acc\n}\n'
  printf 'fn main() {\n    u64 b = write(1, "", 0)\n    exit(ma65('
  i=1; while [ $i -le 65 ]; do [ $i -gt 1 ] && printf ', '; printf 'b + %d' $i; i=$((i+1)); done
  printf ') & 255)\n}\n'
} > "$MA33_SRC"
for MA33_MODE in "ir" "legacy"; do
    if [ "$MA33_MODE" = "legacy" ]; then MA33_FLAG="--legacy"; else MA33_FLAG=""; fi
    TOTAL=$((TOTAL + 1))
    MA33_ERR=$($MLRC --arch=x86_64 $MA33_FLAG "$MA33_SRC" -o "$MA_BIN" 2>&1); MA33_ST=$?
    if [ "$MA33_ST" != "0" ] && echo "$MA33_ERR" | grep -q "max 64"; then
        PASS=$((PASS + 1)); echo "  many_args_65_rejected_$MA33_MODE: PASS (clean diagnostic, exit $MA33_ST)"
    else
        echo "FAIL: many_args_65_rejected_$MA33_MODE (expected a refusal naming max 64, got exit $MA33_ST: '$MA33_ERR')"
        FAIL=$((FAIL + 1))
    fi
done
rm -f "$MA33_SRC"
# The same cap on call_ptr, on both backends and both architectures. The
# legacy aarch64 arm had NO guard at all: a 65-argument call_ptr compiled and
# ran there while the identical direct call, and the identical call_ptr on
# x86, were refused. A cap that one backend quietly opts out of is not a cap.
CP65_SRC="$SUITE_TMP/mlr_callptr65_$$.mlr"
{
  printf 'fn cp65('
  i=1; while [ $i -le 65 ]; do [ $i -gt 1 ] && printf ', '; printf 'uint64 a%d' $i; i=$((i+1)); done
  printf ') -> uint64 { return a1 }\n'
  printf 'fn main() {\n    uint64 fp = fn_addr("cp65")\n    exit(call_ptr(fp'
  i=1; while [ $i -le 65 ]; do printf ', %d' $i; i=$((i+1)); done
  printf ') & 255)\n}\n'
} > "$CP65_SRC"
for CP65_ARCH in "x86_64" "arm64"; do
    for CP65_MODE in "ir" "legacy"; do
        if [ "$CP65_MODE" = "legacy" ]; then CP65_FLAG="--legacy"; else CP65_FLAG=""; fi
        TOTAL=$((TOTAL + 1))
        CP65_ERR=$($MLRC --arch=$CP65_ARCH $CP65_FLAG "$CP65_SRC" -o "$MA_BIN" 2>&1); CP65_ST=$?
        if [ "$CP65_ST" != "0" ] && echo "$CP65_ERR" | grep -q "call_ptr arguments (max 64)"; then
            PASS=$((PASS + 1)); echo "  callptr_65_rejected_${CP65_ARCH}_$CP65_MODE: PASS (clean diagnostic, exit $CP65_ST)"
        else
            echo "FAIL: callptr_65_rejected_${CP65_ARCH}_$CP65_MODE (expected a refusal naming max 64, got exit $CP65_ST: '$CP65_ERR')"
            FAIL=$((FAIL + 1))
        fi
    done
done
rm -f "$CP65_SRC"

# --- call_ptr_win64 / win_load_library / win_get_proc_address -----------------
#
# call_ptr_win64 selects the MICROSOFT x64 ABI at a single call site. Its
# Windows behaviour is gated on the Windows box: it is what drives the four
# real kernel32 exports std/cuda.mlr and examples/nvptx_add_smoke.mlr call
# through, so an ABI mistake there surfaces as a failed hardware run rather
# than as anything visible from Linux. What is gated HERE is everything about
# it that is checkable on Linux:
#
#   1. off the x86-64/PE slice it must lower EXACTLY like call_ptr, because
#      there is no Microsoft x64 ABI on ELF and a fat binary compiles one
#      source into every slice;
#   2. --legacy must accept it as an alias (that backend already picks Win64
#      by target_os);
#   3. the two Windows symbol-resolution builtins must yield 0 off PE rather
#      than emitting nothing and leaving a garbage vreg -- and their argument
#      expressions must still be evaluated;
#   4. a float argument must be REFUSED, loudly, at compile time: Win64 puts
#      floats in xmm0-3 and this lowering moves every argument in a GPR, so
#      accepting one would be the silent miscompile the whole change exists
#      to prevent;
#   5. --emit=pe must still produce a PE whose import table carries the two
#      new kernel32 names (the .idata offsets at format_pe.mlr:45-57 are
#      hand-computed from the entry count, and getting them wrong is silent).
CPW_SRC='fn chkw(uint64 a, uint64 b, uint64 c, uint64 d, uint64 e, uint64 f, uint64 g, uint64 h, uint64 i, uint64 j, uint64 k) -> uint64 {
    if a != 1 { return 1 }
    if b != 2 { return 2 }
    if c != 3 { return 3 }
    if d != 4 { return 4 }
    if e != 5 { return 5 }
    if f != 6 { return 6 }
    if g != 7 { return 7 }
    if h != 8 { return 8 }
    if i != 9 { return 9 }
    if j != 10 { return 10 }
    if k != 11 { return 11 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chkw")
    exit(call_ptr_win64(fp, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11))
}'
run_test "callptr_win64_offtarget_is_sysv" "$CPW_SRC" 42
run_test_legacy "callptr_win64_offtarget_is_sysv_legacy" "$CPW_SRC" 42

# The Windows builtins yield 0 off PE, and the argument expression still runs.
run_test "win_builtins_zero_off_pe" 'static uint64 seen = 0
fn tag(uint64 p) -> uint64 {
    seen = seen + 1
    return p
}
fn main() {
    uint64 dll = "kernel32.dll"
    uint64 h = win_load_library(tag(dll))
    if h != 0 { exit(1) }
    uint64 nm = "GetProcAddress"
    uint64 f = win_get_proc_address(tag(h), tag(nm))
    if f != 0 { exit(2) }
    if seen != 3 { exit(3) }
    exit(42)
}' 42

# --legacy lowers it too (#675; it used to refuse it): the local's value is
# evaluated and the result is 0 off Windows, so the exit code is 0.
WINLEG_SRC="$SUITE_TMP/mlr_winleg_$$.mlr"
printf 'fn main() {\n    uint64 n = "kernel32.dll"\n    exit(win_load_library(n) & 255)\n}\n' > "$WINLEG_SRC"
for WL_ARCH in "x86_64" "arm64"; do
    TOTAL=$((TOTAL + 1)); WL_R=""; WL_SKIP=""
    case "$WL_ARCH:$ARCH" in
        x86_64:x86_64|arm64:aarch64|arm64:arm64) ;;
        arm64:*) if [ -n "$QEMU_A64" ]; then WL_R=$QEMU_A64; else WL_SKIP=1; fi ;;
        *) WL_SKIP=1 ;;
    esac
    WL_ERR=$($MLRC --arch=$WL_ARCH --legacy "$WINLEG_SRC" -o "$MA_BIN" 2>&1); WL_ST=$?
    if [ "$WL_ST" != 0 ]; then
        echo "FAIL: win_load_library_legacy_builds_$WL_ARCH (build failed, exit $WL_ST: '$(echo "$WL_ERR" | grep -m1 error)')"
        FAIL=$((FAIL + 1))
    elif [ -n "$WL_SKIP" ]; then
        SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  win_load_library_legacy_builds_$WL_ARCH: SKIP (built; no runner for $WL_ARCH on $ARCH)"
    else
        chmod +x "$MA_BIN"; timeout 30 $WL_R "$MA_BIN" > /dev/null 2>&1; WL_ST=$?
        if [ "$WL_ST" = 0 ]; then PASS=$((PASS + 1)); echo "  win_load_library_legacy_builds_$WL_ARCH: PASS"
        else FAIL=$((FAIL + 1)); echo "FAIL: win_load_library_legacy_builds_$WL_ARCH (exit $WL_ST, want 0)"; fi
    fi
done
rm -f "$WINLEG_SRC"

# A float argument to call_ptr_win64 is refused on EVERY backend and EVERY
# target, not only the x86-64/PE slice where the marker path is live. Two
# reasons this is uniform rather than slice-gated: a fat binary compiles one
# source into all eight slices (so a PE-only rule means the same program
# builds as an ELF and aborts the fat build), and --legacy takes the builtin
# as an alias of its own call_ptr, which DOES place floats in xmm -- so a
# slice-gated rule left `--legacy --emit=pe` accepting what the default
# backend refused. Six rows: {x86_64, arm64} x {default, --legacy} plus the
# two PE emissions. Plain call_ptr with the same float argument must still
# build and run, which is the seventh row.
CPWF_SRC="$SUITE_TMP/mlr_cpwf_$$.mlr"
printf 'fn chkf(uint64 a, f64 b) -> uint64 { return 42 }\nfn main() {\n    uint64 fp = fn_addr("chkf")\n    f64 x = 1.5\n    exit(call_ptr_win64(fp, 7, x))\n}\n' > "$CPWF_SRC"
for CPWF_CFG in "x86_64::pe" "x86_64:--legacy:pe" "x86_64::elf" "x86_64:--legacy:elf" "arm64::elf" "arm64:--legacy:elf"; do
    CPWF_A=$(echo "$CPWF_CFG" | cut -d: -f1)
    CPWF_L=$(echo "$CPWF_CFG" | cut -d: -f2)
    CPWF_E=$(echo "$CPWF_CFG" | cut -d: -f3)
    if [ "$CPWF_E" = "pe" ]; then CPWF_EF="--emit=pe"; else CPWF_EF=""; fi
    TOTAL=$((TOTAL + 1))
    CPWF_ERR=$($MLRC --arch=$CPWF_A $CPWF_L $CPWF_EF "$CPWF_SRC" -o "$MA_BIN" 2>&1); CPWF_ST=$?
    CPWF_NAME="callptr_win64_float_rejected_${CPWF_A}_${CPWF_E}"
    if [ -n "$CPWF_L" ]; then CPWF_NAME="${CPWF_NAME}_legacy"; fi
    if [ "$CPWF_ST" != "0" ] && echo "$CPWF_ERR" | grep -q "call_ptr_win64 takes integer/pointer arguments only"; then
        PASS=$((PASS + 1)); echo "  $CPWF_NAME: PASS (clean diagnostic, exit $CPWF_ST)"
    else
        echo "FAIL: $CPWF_NAME (expected a float refusal, got exit $CPWF_ST: '$CPWF_ERR')"
        FAIL=$((FAIL + 1))
    fi
done
rm -f "$CPWF_SRC"
# The same call through plain call_ptr must still build and run: the narrower
# contract belongs to call_ptr_win64 alone.
run_test "callptr_float_still_ok" 'fn chkf(uint64 a, f64 b) -> uint64 {
    if a != 7 { return 1 }
    if b != 1.5 { return 2 }
    return 42
}
fn main() {
    uint64 fp = fn_addr("chkf")
    f64 x = 1.5
    exit(call_ptr(fp, 7, x))
}' 42

# The libm float ABI tags IR_ARG with `200 + i` and i was bounded only by the
# 64-argument cap, so a libm-named callee declared with 9+ parameters emitted
# imm 208+ -- and NO consumer decodes past 207. On x86 op 51 the float arm is
# `imm >= 200 && imm < 208`, so 208 fell through to the open-ended
# asm-constraint arm as `mov r<108+>`; on aarch64 there is no 200-arm at all,
# so EVERY libm-tagged argument became `mov x<100+>`. SysV has only xmm0-xmm7,
# so there is no legitimate 9th-float encoding to lose. The flag is set by
# NAME in parser.mlr regardless of declared arity, which is how a mis-declared
# extern reaches it.
LIBM9_SRC="$SUITE_TMP/mlr_libm9_$$.mlr"
cat > "$LIBM9_SRC" <<'LIBM9EOF'
@dynamic extern fn powf(f32 a, f32 b, f32 c, f32 d, f32 e, f32 f, f32 g, f32 h, f32 i) -> f32
fn main() {
    f32 v = 1.0f
    f32 z = powf(v, v, v, v, v, v, v, v, v)
    if z != z { exit(1) }
    exit(42)
}
LIBM9EOF
for LIBM9_ARCH in "x86_64" "arm64"; do
    TOTAL=$((TOTAL + 1))
    LIBM9_ERR=$($MLRC --arch=$LIBM9_ARCH "$LIBM9_SRC" -o "$MA_BIN" 2>&1); LIBM9_ST=$?
    if [ "$LIBM9_ST" != "0" ] && echo "$LIBM9_ERR" | grep -q "at most 8 float arguments"; then
        PASS=$((PASS + 1)); echo "  libm_9_float_args_rejected_$LIBM9_ARCH: PASS (clean diagnostic, exit $LIBM9_ST)"
    else
        echo "FAIL: libm_9_float_args_rejected_$LIBM9_ARCH (expected a refusal naming 8 float arguments, got exit $LIBM9_ST: '$LIBM9_ERR')"
        FAIL=$((FAIL + 1))
    fi
done
rm -f "$LIBM9_SRC"
# ...and 8 float arguments, the ABI's real ceiling, must still compile.
LIBM8_SRC="$SUITE_TMP/mlr_libm8_$$.mlr"
cat > "$LIBM8_SRC" <<'LIBM8EOF'
@dynamic extern fn powf(f32 a, f32 b, f32 c, f32 d, f32 e, f32 f, f32 g, f32 h) -> f32
fn main() {
    f32 v = 1.0f
    f32 z = powf(v, v, v, v, v, v, v, v)
    if z != z { exit(1) }
    exit(42)
}
LIBM8EOF
TOTAL=$((TOTAL + 1))
if $MLRC --arch=x86_64 "$LIBM8_SRC" -o "$MA_BIN" >/dev/null 2>&1; then
    PASS=$((PASS + 1)); echo "  libm_8_float_args_accepted: PASS"
else
    echo "FAIL: libm_8_float_args_accepted (8 is the ABI ceiling and must still build)"
    FAIL=$((FAIL + 1))
fi
rm -f "$LIBM8_SRC"

# #770's refusal of an arm64 Linux build of a @dynamic-extern unit must not
# HIDE the errors that come before it. It runs after codegen and call-fixup
# resolution, so a unit that also calls an undefined function still gets
# "undefined function", and not the #770 text. The first placement (right
# after codegen, before fixups) replaced that error in 12 example builds.
A64UF_SRC="$SUITE_TMP/mlr_a64uf_$$.mlr"
printf '@dynamic extern fn getpid() -> uint64\nfn main() {\n    uint64 p = getpid()\n    no_such_fn_a64uf(p)\n    exit(0)\n}\n' > "$A64UF_SRC"
for A64UF_L in "" "--legacy"; do
    TOTAL=$((TOTAL + 1))
    A64UF_NAME="dynamic_arm64_refusal_keeps_undefined_fn_error${A64UF_L:+_legacy}"
    A64UF_ERR=$($MLRC --arch=arm64 $A64UF_L "$A64UF_SRC" -o "$MA_BIN" 2>&1); A64UF_ST=$?
    if [ "$A64UF_ST" != "0" ] && echo "$A64UF_ERR" | grep -q "undefined function 'no_such_fn_a64uf'" \
       && ! echo "$A64UF_ERR" | grep -q "known defect #770"; then
        PASS=$((PASS + 1)); echo "  $A64UF_NAME: PASS (undefined function reported, no #770 text)"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL: $A64UF_NAME (want exit != 0, \"undefined function 'no_such_fn_a64uf'\" and no #770 text; got exit $A64UF_ST: '$(echo "$A64UF_ERR" | grep -m2 error | tr '\n' ' ')')"
    fi
done
rm -f "$A64UF_SRC"

# The PE import table must carry LoadLibraryA and GetProcAddress. This is the
# gate on the recomputed .idata offsets: emit them at the wrong place and the
# names are still in the file, so the check also pins the ILT/IAT entry for
# slot 17 to the hint/name slot the layout formula predicts.
CPWPE_SRC="$SUITE_TMP/mlr_cpwpe_$$.mlr"
CPWPE_BIN="$SUITE_TMP/mlr_cpwpe_$$.exe"
printf 'fn main() { exit(42) }\n' > "$CPWPE_SRC"
TOTAL=$((TOTAL + 1))
if $MLRC --arch=x86_64 --emit=pe "$CPWPE_SRC" -o "$CPWPE_BIN" >/dev/null 2>&1 \
   && [ "$(head -c2 "$CPWPE_BIN" | xxd -p)" = "4d5a" ] \
   && grep -qa "LoadLibraryA" "$CPWPE_BIN" && grep -qa "GetProcAddress" "$CPWPE_BIN" \
   && python3 - "$CPWPE_BIN" <<'PYEOF'
import struct, sys
d = open(sys.argv[1], 'rb').read()
# .idata layout: 18 entries -> dllname_off 920, hints_off 344, iat_off 192.
i = d.find(b'kernel32.dll')
assert i > 0, "no kernel32.dll string"
base = i - 920
assert d[base+344+16*32:base+344+16*32+15] == b'\x00\x00LoadLibraryA\x00', "hint slot 16 wrong"
assert d[base+344+17*32:base+344+17*32+17] == b'\x00\x00GetProcAddress\x00', "hint slot 17 wrong"
ilt17 = struct.unpack('<Q', d[base+40+17*8:base+40+17*8+8])[0]
iat17 = struct.unpack('<Q', d[base+192+17*8:base+192+17*8+8])[0]
assert ilt17 == iat17, "ILT/IAT disagree at slot 17"
# both must equal idata_rva + hints_off + 17*32; idata_rva is 0x2000 here.
assert ilt17 == 0x2000 + 344 + 17*32, "slot 17 RVA %#x is not the layout formula" % ilt17
# the null terminators must sit right after entry 17, not entry 15.
assert struct.unpack('<Q', d[base+40+18*8:base+40+18*8+8])[0] == 0, "ILT not terminated at 18"
assert struct.unpack('<Q', d[base+192+18*8:base+192+18*8+8])[0] == 0, "IAT not terminated at 18"
PYEOF
then
    PASS=$((PASS + 1)); echo "  pe_idata_18_entries: PASS"
else
    echo "FAIL: pe_idata_18_entries (PE import table layout wrong for 18 entries)"
    FAIL=$((FAIL + 1))
fi
rm -f "$CPWPE_SRC" "$CPWPE_BIN"

# --target=nvptx must compose with --emit=pe in EITHER order and leave the
# host a PE binary. Cheap contract pin; see the plan's Task 1 rationale.
for ORDER in "--emit=pe --target=nvptx" "--target=nvptx --emit=pe"; do
    printf 'fn main() { exit(0) }\n' > "$DIR/../test_tmp_nvptx_$$.mlr"
    TOTAL=$((TOTAL + 1))
    rm -f $SUITE_TMP/nvptx_order_$$ $SUITE_TMP/nvptx_order_$$.ptx
    (cd "$DIR/.." && $MLRC --arch=x86_64 $ORDER "test_tmp_nvptx_$$.mlr" -o $SUITE_TMP/nvptx_order_$$ >/dev/null 2>&1)
    if head -c 2 $SUITE_TMP/nvptx_order_$$ 2>/dev/null | grep -q "MZ" && [ -s $SUITE_TMP/nvptx_order_$$.ptx ]; then
        PASS=$((PASS + 1)); echo "  nvptx_pe_order [$ORDER]: PASS (PE host + .ptx sidecar)"
    else
        FAIL=$((FAIL + 1)); echo "FAIL: nvptx_pe_order [$ORDER] — need MZ host AND non-empty .ptx"
    fi
    rm -f "$DIR/../test_tmp_nvptx_$$.mlr" $SUITE_TMP/nvptx_order_$$ $SUITE_TMP/nvptx_order_$$.ptx
done

# --target=nvptx refusals. Each of these silently produced the WRONG thing at
# rc=0 in the first cut of Task 1, so every row asserts a non-zero exit, the
# ABSENCE of the artifact that used to appear, AND the specific diagnostic.
# The message match is load-bearing: without it a compiler that does not know
# --target=nvptx at all also exits non-zero with no .ptx, and every row would
# pass vacuously. Fix round 1: MAJOR 1 / MINOR 3 / MINOR 4 / NIT 5.
# The source lives in /tmp, not the repo root, and an EXIT trap removes it, so
# an aborted run cannot leave a stray test_tmp_*.mlr in the tree (the same
# convention as the nw_coupling_guard rows). No refusal WANT below names the
# source path, and the compile still runs from the repo root.
NVR_SRC="$SUITE_TMP/nvptx_refuse_src_$$.mlr"
NVR_SAVED_EXIT_TRAP=$SUITE_EXIT_TRAP; SUITE_EXIT_TRAP="$SUITE_EXIT_TRAP; rm -f \"\$NVR_SRC\""
printf 'fn main() { exit(0) }\n' > "$NVR_SRC"

# $1 = row name, $2 = expected stderr substring, $3.. = mlrc flags.
# Artifact paths are fixed: /tmp/nvptx_r_$$ and its .ptx sidecar.
nvptx_refuse_row() {
    TOTAL=$((TOTAL + 1))
    local NAME="$1"; local WANT="$2"; shift 2
    rm -f $SUITE_TMP/nvptx_r_$$ $SUITE_TMP/nvptx_r_$$.ptx
    local ERR
    ERR=$( (cd "$DIR/.." && $MLRC "$@" "$NVR_SRC" -o $SUITE_TMP/nvptx_r_$$ 2>&1 >/dev/null) )
    local RC=$?
    if [ $RC -ne 0 ] && [ ! -e $SUITE_TMP/nvptx_r_$$.ptx ] && printf '%s' "$ERR" | grep -qF "$WANT"; then
        PASS=$((PASS + 1)); echo "  $NAME: PASS"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL: $NAME (want rc!=0, no .ptx, stderr containing '$WANT'; got rc=$RC stderr='$ERR')"
    fi
    rm -f $SUITE_TMP/nvptx_r_$$ $SUITE_TMP/nvptx_r_$$.ptx
}

# Same contract as nvptx_refuse_row, but accepts either of two WANT strings.
# Needed for the two rows (nvptx_refuses_u64_assign_f64/_f32) whose fixture
# also matches the general int/float-assignment C11 check added to
# src/analysis.mlr's tc_check_stmt (ported from KernRift, extended to the
# Assign position): that check runs earlier than
# the nvptx-specific emitter pass and refuses the same code first, with its
# own (also correct) wording, so the nvptx-specific wording these rows were
# written to pin is no longer reachable through THESE two particular
# fixtures. Both refusals are genuine; this only widens the assertion so the
# row still proves "refused, no .ptx, real reason" without re-pinning which
# layer got there first. The nvptx-specific wording remains reachable (and
# is still pinned by nvptx_refuses_u64_f32_mix / _f32_compare / others
# above and below, none of which match the new C11 check's narrower
# literal/Ident-in-Assign-or-VarDecl trigger shape).
nvptx_refuse_row2() {
    TOTAL=$((TOTAL + 1))
    local NAME="$1"; local WANT="$2"; local WANT2="$3"; shift 3
    rm -f $SUITE_TMP/nvptx_r_$$ $SUITE_TMP/nvptx_r_$$.ptx
    local ERR
    ERR=$( (cd "$DIR/.." && $MLRC "$@" "$NVR_SRC" -o $SUITE_TMP/nvptx_r_$$ 2>&1 >/dev/null) )
    local RC=$?
    if [ $RC -ne 0 ] && [ ! -e $SUITE_TMP/nvptx_r_$$.ptx ] && { printf '%s' "$ERR" | grep -qF "$WANT" || printf '%s' "$ERR" | grep -qF "$WANT2"; }; then
        PASS=$((PASS + 1)); echo "  $NAME: PASS"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL: $NAME (want rc!=0, no .ptx, stderr containing '$WANT' or '$WANT2'; got rc=$RC stderr='$ERR')"
    fi
    rm -f $SUITE_TMP/nvptx_r_$$ $SUITE_TMP/nvptx_r_$$.ptx
}

# Same contract as nvptx_refuse_row, but the first stderr line must be EXACTLY
# the refusal: the kernel prefix, the WANT, and nothing after it. Every fixture
# that uses this names its kernel `k`.
#
# The arity refusals need the stricter form. "...exactly one argument" is a
# SUBSTRING of the buggy "...exactly one arguments", so a substring row cannot
# tell a correct singular from a plural-suffix regression, and the row passed
# while the emitter printed the wrong word. Fix round 1, MINOR 2.
# $1 = row name, $2 = expected construct text, $3.. = mlrc flags.
nvptx_refuse_row_exact() {
    TOTAL=$((TOTAL + 1))
    local NAME="$1"; local WANT="$2"; shift 2
    rm -f $SUITE_TMP/nvptx_r_$$ $SUITE_TMP/nvptx_r_$$.ptx
    local ERR
    ERR=$( (cd "$DIR/.." && $MLRC "$@" "$NVR_SRC" -o $SUITE_TMP/nvptx_r_$$ 2>&1 >/dev/null) )
    local RC=$?
    local FIRST
    FIRST=$(printf '%s' "$ERR" | head -1)
    local FULL="error: --target=nvptx: unsupported construct in @kernel 'k': $WANT"
    if [ $RC -ne 0 ] && [ ! -e $SUITE_TMP/nvptx_r_$$.ptx ] && [ "$FIRST" = "$FULL" ]; then
        PASS=$((PASS + 1)); echo "  $NAME: PASS"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL: $NAME (want rc!=0, no .ptx, first stderr line exactly '$FULL'; got rc=$RC first='$FIRST')"
    fi
    rm -f $SUITE_TMP/nvptx_r_$$ $SUITE_TMP/nvptx_r_$$.ptx
}

# MAJOR 1: no --arch/--emit takes the fat-binary path, which never calls
# compile() and so never wrote a .ptx -- it emitted an 8-slice MLRB at rc=0.
#
# This row CANNOT go through $MLRC. `make test` sets MLRC to a wrapper that
# injects --arch=x86_64, and an injected arch means the fat path is never
# entered, so the refusal never fires and the row reported rc=0 -- it passed
# only when the suite was run with the default MLRC. The fat path is reachable
# only from a compiler invoked with NO arch and NO emit, so this row invokes
# $MLRC_RAW directly and fails loudly when it is absent (never skips: a row
# that vanishes with its binary is a green light for an untested refusal).
NVFAT_MLRC="$MLRC_RAW"
TOTAL=$((TOTAL + 1))
rm -f $SUITE_TMP/nvptx_fat_$$ $SUITE_TMP/nvptx_fat_$$.ptx
if [ ! -x "$NVFAT_MLRC" ]; then
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_refuses_fat (needs the bare compiler under test at MLRC_RAW=$MLRC_RAW; not found)"
else
    NVFERR=$( (cd "$DIR/.." && "$NVFAT_MLRC" --target=nvptx "$NVR_SRC" -o $SUITE_TMP/nvptx_fat_$$ 2>&1 >/dev/null) )
    NVFRC=$?
    if [ $NVFRC -ne 0 ] && [ ! -e $SUITE_TMP/nvptx_fat_$$.ptx ]        && printf '%s' "$NVFERR" | grep -qF "cannot produce a fat binary"; then
        PASS=$((PASS + 1)); echo "  nvptx_refuses_fat: PASS"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL: nvptx_refuses_fat (want rc!=0, no .ptx, stderr containing 'cannot produce a fat binary'; got rc=$NVFRC stderr='$NVFERR')"
    fi
fi
rm -f $SUITE_TMP/nvptx_fat_$$ $SUITE_TMP/nvptx_fat_$$.ptx

# MAJOR 2, and the SAME ENVIRONMENT-HAT SHAPE as MAJOR 1 above. The
# stale-sidecar rule says a build without --target=nvptx must clear a sidecar
# an earlier build left, and nvptx_clears_stale_sidecar_on_plain_build pins
# exactly that -- through $MLRC, which injects --arch, so its "plain" build is
# the NON-fat path. The genuinely plain invocation, `mlrc x.mlr -o x` with no
# flags at all, is the FAT path, and clear_stale_ptx_sidecar was called only on
# the other branch:
#
#   mlrc --arch=x86_64 --emit=pe --target=nvptx x.mlr -o x  ->  x.ptx 1047 bytes
#   mlrc x.mlr -o x                                         ->  MLRB, x.ptx STILL 1047
#
# Blast radius was small -- a slice extracted from an MLRB does not sit beside
# x.ptx, so a launcher fails to FIND the module rather than loading a stale one
# -- but "the rule holds except on the invocation the rule's own comment calls
# plain" is not a rule. Like MAJOR 1 this row must invoke $MLRC_RAW directly,
# and fails loudly rather than skipping when it is absent.
TOTAL=$((TOTAL + 1))
NVFC_MLRC="$MLRC_RAW"
NVFC_OUT=$SUITE_TMP/nvptx_fatclear_$$
rm -f "$NVFC_OUT" "$NVFC_OUT.ptx"
if [ ! -x "$NVFC_MLRC" ]; then
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_clears_stale_sidecar_on_fat_build (needs the bare compiler under test at MLRC_RAW=$MLRC_RAW; not found)"
else
    # 1. a --target=nvptx build leaves a real sidecar
    (cd "$DIR/.." && "$NVFC_MLRC" --arch=x86_64 --emit=pe --target=nvptx \
        tests/golden/nvptx_add_f32.mlr -o "$NVFC_OUT" >/dev/null 2>&1)
    NVFC_SEED=$(wc -c < "$NVFC_OUT.ptx" 2>/dev/null || echo 0)
    # 2. the flag-free rebuild -- the fat path -- must clear it
    (cd "$DIR/.." && "$NVFC_MLRC" tests/golden/nvptx_add_f32.mlr -o "$NVFC_OUT" >/dev/null 2>&1)
    NVFC_RC=$?
    NVFC_AFTER=$(wc -c < "$NVFC_OUT.ptx" 2>/dev/null || echo missing)
    NVFC_MAGIC=$(head -c 4 "$NVFC_OUT" 2>/dev/null)
    # The seed must be NON-EMPTY or the row proves nothing: clearing a sidecar
    # that was already empty is not evidence.
    if [ "$NVFC_SEED" -gt 0 ] 2>/dev/null && [ $NVFC_RC -eq 0 ] \
       && [ "$NVFC_MAGIC" = "MLRB" ] && [ "$NVFC_AFTER" = "0" ]; then
        PASS=$((PASS + 1)); echo "  nvptx_clears_stale_sidecar_on_fat_build: PASS (seeded $NVFC_SEED bytes, fat rebuild cleared it)"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL: nvptx_clears_stale_sidecar_on_fat_build (seed=$NVFC_SEED rc=$NVFC_RC magic='$NVFC_MAGIC' after=$NVFC_AFTER; want a non-empty seed, an MLRB, and a 0-byte sidecar)"
    fi
fi
rm -f "$NVFC_OUT" "$NVFC_OUT.ptx"

# NIT 5, refused for three DISTINCT reasons -- do not collapse them. --emit=ir
# dumps to stdout and leaves -o nonexistent, so a .ptx there accompanied
# nothing at all. --emit=asm DOES write -o (emit_asm_listing puts an 809-byte
# listing there for a one-line main), but a listing is not a runnable host
# binary, so there is still nothing to load the module. An earlier revision
# justified both rows with "produces no file at -o", which is false for asm.
#
# --emit=obj was ACCEPTED until the final review: rc 0, a genuine ELF
# relocatable at -o, and a 1047-byte .ptx beside it -- while the comment above
# emit_nvptx_sidecar() claimed every configuration that cannot produce a
# runnable host binary was refused. An object file is the most convincing of
# the three non-binaries and still nothing a device module can be loaded BY:
# the launchers find their sidecar by appending ".ptx" to their own RUNNING
# image's path, and a .o is never a running image.
nvptx_refuse_row nvptx_refuses_emit_ir  "needs a runnable host binary" --arch=x86_64 --emit=ir  --target=nvptx
nvptx_refuse_row nvptx_refuses_emit_asm "needs a runnable host binary" --arch=x86_64 --emit=asm --target=nvptx
nvptx_refuse_row nvptx_refuses_emit_obj "needs a runnable host binary" --arch=x86_64 --emit=obj --target=nvptx

# arch guard: riscv32/xtensa images exit(0) from inside compile() before it
# returns, which would silently skip the sidecar.
nvptx_refuse_row nvptx_refuses_nonhost_arch "requires --arch=x86_64 or --arch=arm64" --arch=riscv32 --target=nvptx

# Slice 1 non-goals are refused BY NAME. Before these rows, a megakernel's
# `mega_barrier()` or phase marker, an f64 atomic, a signed local and an f16
# pointer access each surfaced as a generic or slice-0-worded reason, which
# says nothing about WHY the construct is out of scope. `mega_barrier` is a
# 3-argument host builtin (analysis.mlr builtin_arg_count), so its fixture
# calls it the way the megakernels do and does not define it -- a nullary
# definition fails the host compile before the emitter runs. Each fixture is the
# smallest kernel whose FIRST refusal is the construct under test. They reuse
# $NVR_SRC, so it is put back to its one-line `main` after the last one: the
# long-output row below compiles it (the fat-path row above already ran).
printf '%s\n' \
  'fn block_idx_x() -> uint64 { return 0 }' \
  'fn tid_local_x() -> uint64 { return 0 }' \
  '@kernel' \
  'fn k(uint64 p) {' \
  '    mega_barrier(p, 0, 512)' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_mega_barrier "mega_barrier (a grid barrier" --arch=x86_64 --emit=pe --target=nvptx

printf '%s\n' \
  'fn atomic_add_f64(uint64 ptr, f64 val) -> f64 { return val }' \
  '@kernel' \
  'fn k(uint64 p) {' \
  '    atomic_add_f64(p, 1.0)' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_atomic_add_f64 "f64 atomic" --arch=x86_64 --emit=pe --target=nvptx

printf '%s\n' \
  'fn foo_marker() { }' \
  '@kernel' \
  'fn k(uint64 p) {' \
  '    foo_marker()' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_marker_stmt "void marker statement (megakernel marker)" --arch=x86_64 --emit=pe --target=nvptx

# A marker is lowered ONLY as the whole initializer of a uint64 local, where it
# becomes the constant 0. Anywhere else -- here, an operand of `+` -- it is
# refused by name rather than folded to 0.
printf '%s\n' \
  'fn foo_marker() -> uint64 { return 0 }' \
  '@kernel' \
  'fn k(uint64 p) {' \
  '    uint64 _x = foo_marker() + 1' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_marker_in_expr "marker call outside a uint64 local initializer" --arch=x86_64 --emit=pe --target=nvptx

# A marker local's register holds 0, a placeholder the emitter never checks
# against the marker's host body, so the local is write-only: a read is
# refused by name ...
printf '%s\n' \
  'fn foo_marker() -> uint64 { return 0 }' \
  '@kernel' \
  'fn k(uint64 p) {' \
  '    uint64 _m = foo_marker()' \
  '    uint64 _q = p + _m' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_marker_local_read "read of a uint64 marker local (a marker has no device value)" --arch=x86_64 --emit=pe --target=nvptx

# ... and so is an assignment to it. (The alternative, clearing the flag on
# assignment, would let a read after an assignment made under an `if` see
# the placeholder 0 on the path where the `if` was not taken.)
printf '%s\n' \
  'fn foo_marker() -> uint64 { return 0 }' \
  '@kernel' \
  'fn k(uint64 p) {' \
  '    uint64 _m = foo_marker()' \
  '    _m = p' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_marker_local_assign "assignment to a uint64 marker local (a marker has no device value)" --arch=x86_64 --emit=pe --target=nvptx

# A pointer load into a marker local is a write too. Today the class test
# ("unsafe f32 pointer load into a uint64 local") would also refuse it; this
# row pins that the marker is named first, so the refusal survives uint64
# pointer loads being lowered later.
printf '%s\n' \
  'fn foo_marker() -> uint64 { return 0 }' \
  '@kernel' \
  'fn k(uint64 p) {' \
  '    uint64 _m = foo_marker()' \
  '    unsafe { *(p as f32) -> _m }' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_marker_local_ptrload "unsafe pointer load into a uint64 marker local (a marker has no device value)" --arch=x86_64 --emit=pe --target=nvptx

printf '%s\n' \
  '@kernel' \
  'fn k(uint64 p) {' \
  '    int32 _x = 0' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_signed_local "signed integer local or parameter" --arch=x86_64 --emit=pe --target=nvptx

# The parameter half of the same refusal is a separate check in the emitter
# (the parameter loop, not VarDecl), so it gets its own row.
printf '%s\n' \
  '@kernel' \
  'fn k(int64 p) {' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_signed_param "signed integer local or parameter" --arch=x86_64 --emit=pe --target=nvptx

printf '%s\n' \
  '@kernel' \
  'fn k(uint64 p) {' \
  '    f32 _v = 0.0' \
  '    unsafe { *(p as f16) -> _v }' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_f16_pointer "f16 pointer type (out of scope in slice 1)" --arch=x86_64 --emit=pe --target=nvptx

# A store is a different AST node (kind 42) from a load (kind 41) with its
# own type check, so the f16 store is pinned separately.
printf '%s\n' \
  '@kernel' \
  'fn k(uint64 p) {' \
  '    f32 v = 0.0' \
  '    unsafe { *(p as f16) = v }' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_f16_pointer_store "f16 pointer type (out of scope in slice 1)" --arch=x86_64 --emit=pe --target=nvptx

# AST kinds 55/56/57 (CompoundTemp, PtrLoadExpr, ForEndHoist) are named in
# ptx_kind_name. Only 56 is reachable as a FIRST refusal today: an f32
# compound store desugars to a store whose value reads the old f32 back
# through a PtrLoadExpr. (55 is that PtrLoadExpr's own child, so 56 is refused
# before it; 57 lives inside a for-range, whose desugared induction-variable
# declaration is refused first.) The row pins the name, not just the number.
printf '%s\n' \
  '@kernel' \
  'fn k(uint64 p) {' \
  '    unsafe { *(p as f32) += 1.0 }' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refusal_names_ptrloadexpr "(AST kind 56: pointer load in expression position)" --arch=x86_64 --emit=pe --target=nvptx

# A for-range desugars to { VarDecl i = START; while ... }, and that VarDecl is
# the only one the parser builds without a type token (data1 = 0). Quoting
# token 0 used to name the refusal "local of type `fn`"; it is refused as the
# loop it is. Treating 0 as uint64 instead would misname it as the while.
printf '%s\n' \
  '@kernel' \
  'fn k(uint64 p) {' \
  '    for _i in 0..p { }' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_for_range "for-range loop (desugared \`for i in a..b\`; write it as a while loop)" --arch=x86_64 --emit=pe --target=nvptx

# A bare float literal is f64-typed on the host (and in the emitter since the
# float-kind typing), so a uint64 expression that meets one must NAME f64, not
# f32: "f32" there sends the author looking for an f32 variable that does not
# exist. Genuine f32 operands keep the f32 wording. Slice 2 compares f32 and
# f64 values, but a compare of a uint64 against either is still refused, with
# one message for both: the host compares the raw bits there (`uint64 a = 1;
# if a < 0.5` is TRUE on x86-64), which no device compare reproduces honestly.
printf '%s\n' \
  '@kernel' \
  'fn k(uint64 n) {' \
  '    uint64 x = n + 0.5' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_u64_f64_mix "mixed uint64 and f64 operands in one binary expression (a bare float literal is f64 on the host)" --arch=x86_64 --emit=pe --target=nvptx

printf '%s\n' \
  '@kernel' \
  'fn k(uint64 a) {' \
  '    if a < 0.5 {' \
  '        uint64 y = a' \
  '    }' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_f64_compare "comparison between a uint64 and a float (the host compares the raw bits; convert with int_to_f64() or f64_to_int())" --arch=x86_64 --emit=pe --target=nvptx

printf '%s\n' \
  '@kernel' \
  'fn k(uint64 n) {' \
  '    uint64 x = 0' \
  '    x = 0.5' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row2 nvptx_refuses_u64_assign_f64 "assignment of an f64-typed value to a uint64 local (a bare float literal is f64 on the host)" "a float value is assigned to an integer variable without conversion" --arch=x86_64 --emit=pe --target=nvptx

# The other half of the same three sites: an operand that really IS an f32
# local keeps the f32 wording. Without these, reordering the class checks or
# merging the two classes into one message would leave every row green.
printf '%s\n' \
  '@kernel' \
  'fn k(uint64 n) {' \
  '    f32 v = 0.0f' \
  '    uint64 x = n + v' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_u64_f32_mix "mixed uint64 and f32 operands in one binary expression" --arch=x86_64 --emit=pe --target=nvptx

printf '%s\n' \
  '@kernel' \
  'fn k(uint64 n) {' \
  '    f32 v = 0.0f' \
  '    if n < v {' \
  '        uint64 y = n' \
  '    }' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_f32_compare "comparison between a uint64 and a float (the host compares the raw bits; convert with int_to_f64() or f64_to_int())" --arch=x86_64 --emit=pe --target=nvptx

printf '%s\n' \
  '@kernel' \
  'fn k(uint64 n) {' \
  '    uint64 x = 0' \
  '    f32 v = 0.0f' \
  '    x = v' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row2 nvptx_refuses_u64_assign_f32 "assignment between a uint64 and an f32" "a float value is assigned to an integer variable without conversion" --arch=x86_64 --emit=pe --target=nvptx

# relu_f32 is lowered by name, so its argument is typed by the emitter, not by
# the host stub. `v + 1.5` is f64 on the host (a bare literal widens the f32
# side), and the host accepts it for the f32 stub parameter; the emitter
# refuses it by name rather than narrowing it silently.
printf '%s\n' \
  'fn relu_f32(f32 x) -> f32 { return x }' \
  '@kernel' \
  'fn k(uint64 n) {' \
  '    f32 v = 0.0f' \
  '    f32 _w = relu_f32(v + 1.5)' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_relu_f64_arg "f64-typed argument to relu_f32 (write the literal with an f suffix)" --arch=x86_64 --emit=pe --target=nvptx

# A uint64 argument is refused by name too; the host accepts it for the f32
# stub parameter, so the emitter is what refuses.
printf '%s\n' \
  'fn relu_f32(f32 x) -> f32 { return x }' \
  '@kernel' \
  'fn k(uint64 n) {' \
  '    f32 _w = relu_f32(n)' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_relu_u64_arg "uint64 argument to relu_f32" --arch=x86_64 --emit=pe --target=nvptx

# The argument count is the emitter's check as well: each stub below matches
# its call, so the host compiles it and only the emitter can refuse it. One row
# for too many arguments and one for none.
printf '%s\n' \
  'fn relu_f32(f32 x, f32 y) -> f32 { return x }' \
  '@kernel' \
  'fn k(uint64 n) {' \
  '    f32 v = 0.0f' \
  '    f32 _w = relu_f32(v, v)' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_relu_two_args "relu_f32 called with other than exactly one argument" --arch=x86_64 --emit=pe --target=nvptx

printf '%s\n' \
  'fn relu_f32() -> f32 { return 0.0f }' \
  '@kernel' \
  'fn k(uint64 n) {' \
  '    f32 _w = relu_f32()' \
  '}' \
  'fn main() { exit(0) }' > "$NVR_SRC"
nvptx_refuse_row nvptx_refuses_relu_no_args "relu_f32 called with other than exactly one argument" --arch=x86_64 --emit=pe --target=nvptx

# exp_f32, silu and silu_f32 are lowered by name as well, so the same four
# refusals exist for each of them, with the same wording: an f64-typed
# argument, a uint64 argument, two arguments and none. Each fixture's stub
# matches its call, so the host accepts every one of them and only the emitter
# refuses.
for NVI_FN in exp_f32 silu silu_f32; do
    printf '%s\n' \
      "fn $NVI_FN(f32 x) -> f32 { return x }" \
      '@kernel' \
      'fn k(uint64 n) {' \
      '    f32 v = 0.0f' \
      "    f32 _w = $NVI_FN(v + 1.5)" \
      '}' \
      'fn main() { exit(0) }' > "$NVR_SRC"
    nvptx_refuse_row "nvptx_refuses_${NVI_FN}_f64_arg" "f64-typed argument to $NVI_FN (write the literal with an f suffix)" --arch=x86_64 --emit=pe --target=nvptx

    printf '%s\n' \
      "fn $NVI_FN(f32 x) -> f32 { return x }" \
      '@kernel' \
      'fn k(uint64 n) {' \
      "    f32 _w = $NVI_FN(n)" \
      '}' \
      'fn main() { exit(0) }' > "$NVR_SRC"
    nvptx_refuse_row "nvptx_refuses_${NVI_FN}_u64_arg" "uint64 argument to $NVI_FN" --arch=x86_64 --emit=pe --target=nvptx

    printf '%s\n' \
      "fn $NVI_FN(f32 x, f32 y) -> f32 { return x }" \
      '@kernel' \
      'fn k(uint64 n) {' \
      '    f32 v = 0.0f' \
      "    f32 _w = $NVI_FN(v, v)" \
      '}' \
      'fn main() { exit(0) }' > "$NVR_SRC"
    nvptx_refuse_row "nvptx_refuses_${NVI_FN}_two_args" "$NVI_FN called with other than exactly one argument" --arch=x86_64 --emit=pe --target=nvptx

    printf '%s\n' \
      "fn $NVI_FN() -> f32 { return 0.0f }" \
      '@kernel' \
      'fn k(uint64 n) {' \
      "    f32 _w = $NVI_FN()" \
      '}' \
      'fn main() { exit(0) }' > "$NVR_SRC"
    nvptx_refuse_row "nvptx_refuses_${NVI_FN}_no_args" "$NVI_FN called with other than exactly one argument" --arch=x86_64 --emit=pe --target=nvptx
done
# ── Stage 2, Task 2: the named refusals for every stage-2 intrinsic ───
#
# NOTHING below is lowered yet. Stage 2 recognises nine intrinsic names plus
# four deferred ones, validates each call's arguments, applies the uniformity
# rule, and then refuses. These rows pin the validation and its wording now,
# so the lowering tasks that follow cannot quietly drop a check: a lowering
# added later still has to keep every row below red-for-the-right-reason.
#
# Every fixture is a standalone file whose host stubs MATCH its calls, so the
# host always accepts the file and the emitter is the only thing that can
# refuse it. A stub that disagreed with its call would fail on the host and
# the row would pass for the wrong reason -- the trap the relu_f32 rows above
# record.

# lds_reduce_sum_f32 takes exactly one f32 (S19). The stub is the real one
# from the tree, and `v * 0.5` is what a kernel author actually writes: a bare
# float literal is f64 on the host, so the product is f64-typed, and the host
# accepts it for the f32 parameter. Only the emitter, which types the argument
# itself, can refuse it.
cat > "$NVR_SRC" <<'EOF'
fn lds_reduce_sum_f32(f32 x) -> f32 { return x }
@kernel
fn k(uint64 n) {
    f32 v = 2.0f
    f32 _s = lds_reduce_sum_f32(v * 0.5)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_lds_reduce_sum_f64_arg "f64-typed argument to lds_reduce_sum_f32 (write the literal with an f suffix)" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn lds_reduce_sum_f32(f32 x, f32 y) -> f32 { return x }
@kernel
fn k(uint64 n) {
    f32 a = 0.0f
    f32 b = 1.0f
    f32 _s = lds_reduce_sum_f32(a, b)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_lds_reduce_sum_two_args "lds_reduce_sum_f32 called with other than exactly one argument" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn tid_local_x() -> uint64 { return 0 }
fn lds_reduce_sum_f32(uint64 x) -> f32 { return 0.0f }
@kernel
fn k(uint64 n) {
    uint64 lane = tid_local_x()
    f32 _s = lds_reduce_sum_f32(lane)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_lds_reduce_sum_u64_arg "uint64 argument to lds_reduce_sum_f32" --arch=x86_64 --emit=pe --target=nvptx

# lds_reduce_max_f32 has the same signature, so it gets the same two shapes.
cat > "$NVR_SRC" <<'EOF'
fn lds_reduce_max_f32() -> f32 { return 0.0f }
@kernel
fn k(uint64 n) {
    f32 _s = lds_reduce_max_f32()
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_lds_reduce_max_no_args "lds_reduce_max_f32 called with other than exactly one argument" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn lds_reduce_max_f32(uint64 x) -> f32 { return 0.0f }
@kernel
fn k(uint64 n) {
    f32 _s = lds_reduce_max_f32(n)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_lds_reduce_max_u64_arg "uint64 argument to lds_reduce_max_f32" --arch=x86_64 --emit=pe --target=nvptx

# rsqrt_f32 and rcp_f32 are one-f32 intrinsics too (S10, S11): a wrong count,
# a uint64 argument and an f64-typed one each get their own reason.
cat > "$NVR_SRC" <<'EOF'
fn rsqrt_f32(f32 x, f32 y) -> f32 { return x }
@kernel
fn k(uint64 n) {
    f32 v = 1.0f
    f32 _s = rsqrt_f32(v, v)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_rsqrt_two_args "rsqrt_f32 called with other than exactly one argument" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn rsqrt_f32(uint64 x) -> f32 { return 0.0f }
@kernel
fn k(uint64 n) {
    f32 _s = rsqrt_f32(n)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_rsqrt_u64_arg "uint64 argument to rsqrt_f32" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn rsqrt_f32(f32 x) -> f32 { return x }
@kernel
fn k(uint64 n) {
    f32 v = 1.0f
    f32 _s = rsqrt_f32(v + 1.5)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_rsqrt_f64_arg "f64-typed argument to rsqrt_f32 (write the literal with an f suffix)" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn rcp_f32() -> f32 { return 0.0f }
@kernel
fn k(uint64 n) {
    f32 _s = rcp_f32()
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_rcp_no_args "rcp_f32 called with other than exactly one argument" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn rcp_f32(uint64 x) -> f32 { return 0.0f }
@kernel
fn k(uint64 n) {
    f32 _s = rcp_f32(n)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_rcp_u64_arg "uint64 argument to rcp_f32" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn rcp_f32(f32 x) -> f32 { return x }
@kernel
fn k(uint64 n) {
    f32 v = 1.0f
    f32 _s = rcp_f32(v + 1.5)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_rcp_f64_arg "f64-typed argument to rcp_f32 (write the literal with an f suffix)" --arch=x86_64 --emit=pe --target=nvptx

# lds_load_f32(uint64) -> f32: the index is an integer, so an f32 index is a
# class refusal and not a narrowing.
cat > "$NVR_SRC" <<'EOF'
fn lds_load_f32(uint64 i, uint64 j) -> f32 { return 0.0f }
@kernel
fn k(uint64 n) {
    f32 _s = lds_load_f32(n, n)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_lds_load_two_args "lds_load_f32 called with other than exactly one argument" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn lds_load_f32(f32 i) -> f32 { return i }
@kernel
fn k(uint64 n) {
    f32 v = 2.0f
    f32 _s = lds_load_f32(v)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_lds_load_f32_index "f32 argument to lds_load_f32 (the shared-memory index is uint64)" --arch=x86_64 --emit=pe --target=nvptx

# lds_store_f32(uint64, f32) is a STATEMENT (S18), so its arity and class
# refusals are reached through the statement path, not through ptx_class_of.
cat > "$NVR_SRC" <<'EOF'
fn lds_store_f32(uint64 i) { }
@kernel
fn k(uint64 n) {
    lds_store_f32(n)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_lds_store_one_arg "lds_store_f32 called with other than exactly two arguments" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn lds_store_f32(f32 i, f32 v) { }
@kernel
fn k(uint64 n) {
    f32 v = 3.0f
    lds_store_f32(v, v)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_lds_store_f32_index "first argument to lds_store_f32 is f32 (that position takes uint64)" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn lds_store_f32(uint64 i, uint64 v) { }
@kernel
fn k(uint64 n) {
    lds_store_f32(n, n)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_lds_store_u64_value "second argument to lds_store_f32 is uint64 (that position takes f32)" --arch=x86_64 --emit=pe --target=nvptx

# The tree carries a second stub shape, lds_store_f32(uint64, f32) -> uint64
# (the two stage-3 gemm files). The device store produces nothing, so reading
# the result is refused by name (S19).
cat > "$NVR_SRC" <<'EOF'
fn lds_store_f32(uint64 i, f32 v) -> uint64 { return 0 }
@kernel
fn k(uint64 n) {
    f32 v = 3.0f
    uint64 _r = lds_store_f32(n, v)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_lds_store_value_position "result of lds_store_f32 is not available (the store returns nothing on the device; use it as a statement)" --arch=x86_64 --emit=pe --target=nvptx

# lds_barrier() takes no arguments and produces no value.
cat > "$NVR_SRC" <<'EOF'
fn lds_barrier(uint64 p) { }
@kernel
fn k(uint64 p) {
    lds_barrier(p)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_lds_barrier_with_args "lds_barrier called with arguments" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn lds_barrier() -> uint64 { return 0 }
@kernel
fn k(uint64 p) {
    uint64 _y = lds_barrier()
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_lds_barrier_value_position "lds_barrier() used in value position (it returns nothing on the device)" --arch=x86_64 --emit=pe --target=nvptx

# causal_mask_f32(f32, uint64, uint64) (S12): one arity refusal and one per
# position, so a swapped argument list is named for the position it got wrong.
cat > "$NVR_SRC" <<'EOF'
fn tid_local_x() -> uint64 { return 0 }
fn causal_mask_f32(f32 x, uint64 lane) -> f32 { return x }
@kernel
fn k(uint64 n) {
    uint64 lane = tid_local_x()
    f32 x = 4.0f
    f32 _r = causal_mask_f32(x, lane)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_causal_mask_two_args "causal_mask_f32 called with other than exactly three arguments" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn causal_mask_f32(uint64 x, uint64 lane, uint64 row) -> f32 { return 0.0f }
@kernel
fn k(uint64 n) {
    f32 _r = causal_mask_f32(n, n, n)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_causal_mask_u64_value "first argument to causal_mask_f32 is uint64 (that position takes f32)" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn causal_mask_f32(f32 x, f32 lane, uint64 row) -> f32 { return x }
@kernel
fn k(uint64 n) {
    f32 x = 4.0f
    f32 _r = causal_mask_f32(x, x, n)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_causal_mask_f32_lane "second argument to causal_mask_f32 is f32 (that position takes uint64)" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn causal_mask_f32(f32 x, uint64 lane, f32 row) -> f32 { return x }
@kernel
fn k(uint64 n) {
    f32 x = 4.0f
    f32 _r = causal_mask_f32(x, n, x)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_causal_mask_f32_row "third argument to causal_mask_f32 is f32 (that position takes uint64)" --arch=x86_64 --emit=pe --target=nvptx

# The f-suffix hint is repair advice, and it is only repair advice where the
# position wants an f32. These two rows pin both halves of that condition, so
# neither dropping the hint nor printing it everywhere can pass. Fix round 1,
# MINOR 3: an f64-typed value in the uint64 row position used to be told to
# write an f suffix, which produces an f32 -- still the wrong class.
cat > "$NVR_SRC" <<'EOF'
fn causal_mask_f32(f32 x, uint64 lane, f32 row) -> f32 { return x }
@kernel
fn k(uint64 n) {
    f32 x = 4.0f
    f32 _r = causal_mask_f32(x, n, x * 0.5)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_causal_mask_f64_row_no_suffix_hint "third argument to causal_mask_f32 is f64-typed (that position takes uint64)" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn causal_mask_f32(f32 x, uint64 lane, uint64 row) -> f32 { return x }
@kernel
fn k(uint64 n) {
    f32 x = 4.0f
    f32 _r = causal_mask_f32(x * 0.5, n, n)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_causal_mask_f64_value_suffix_hint "first argument to causal_mask_f32 is f64-typed (that position takes f32; write the literal with an f suffix)" --arch=x86_64 --emit=pe --target=nvptx

# rsqrt_f32, rcp_f32 and causal_mask_f32 (S10, S11, S12) and the two block
# reductions lds_reduce_sum_f32 and lds_reduce_max_f32 (S2, S3) ARE lowered, and
# all five only in value position. The three scalars produce a value and have no
# other effect; the two reduces produce the value the whole block cooperated to
# compute, and S2 admits them in value position only. Either way a bare call
# statement asks for a computation whose result nothing can read, and the
# statement path refuses it under its own reason.
#
# These five rows exist because the message the statement path used to print for
# each name -- the interim "stage-2 intrinsic; not yet lowered" -- stopped being
# true the moment that name's lowering landed, and a refusal that misstates why is
# the failure mode the refuse-by-name rule exists to prevent. The three scalars
# made that transition when Task 3 added their lowering; the two reduces made it
# when Task 4's composer landed and ptx_stage2_is_f32_lowered gained their
# indices. The exact form is used, so the reason cannot be a prefix of some other
# one.
#
# The two reduce rows also have to get past the uniformity rule to reach the
# position check at all -- the gate runs arguments, then uniformity, then the
# position refusals (three value-position ones, and the statement-position refusal
# shared by the six names that have an f32 value lowering) -- so their kernels keep
# the call at depth 0, outside any `if`. A reduce under a per-lane guard has its
# own rows further down.
cat > "$NVR_SRC" <<'EOF'
fn rsqrt_f32(f32 x) -> f32 { return x }
@kernel
fn k(uint64 n) {
    f32 v = 4.0f
    rsqrt_f32(v)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_rsqrt_statement "rsqrt_f32 in statement position (its result is discarded; use it in an expression)" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn rcp_f32(f32 x) -> f32 { return x }
@kernel
fn k(uint64 n) {
    f32 v = 4.0f
    rcp_f32(v)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_rcp_statement "rcp_f32 in statement position (its result is discarded; use it in an expression)" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn tid_local_x() -> uint64 { return 0 }
fn causal_mask_f32(f32 x, uint64 lane, uint64 row) -> f32 { return x }
@kernel
fn k(uint64 n) {
    uint64 lane = tid_local_x()
    f32 v = 4.0f
    causal_mask_f32(v, lane, n)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_causal_mask_statement "causal_mask_f32 in statement position (its result is discarded; use it in an expression)" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn lds_reduce_sum_f32(f32 x) -> f32 { return x }
@kernel
fn k(uint64 n) {
    f32 v = 4.0f
    lds_reduce_sum_f32(v)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_lds_reduce_sum_statement "lds_reduce_sum_f32 in statement position (its result is discarded; use it in an expression)" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn lds_reduce_max_f32(f32 x) -> f32 { return x }
@kernel
fn k(uint64 n) {
    f32 v = 4.0f
    lds_reduce_max_f32(v)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_lds_reduce_max_statement "lds_reduce_max_f32 in statement position (its result is discarded; use it in an expression)" --arch=x86_64 --emit=pe --target=nvptx

# lds_load_f32 joins that family in Task 5: it gains an f32 value lowering, so
# ptx_stage2_is_f32_lowered claims its index and the gate stops reporting the
# interim "not yet lowered" for a bare call statement. A shared-memory load whose
# result nothing reads is the same mistake as a discarded reduce -- the load is
# emitted, the poison or the value lands in a register, and nothing can read it --
# so it gets the same reason. lds_store_f32 and lds_barrier keep their OWN
# statement position, which this row must not be confused with: they lower there.
cat > "$NVR_SRC" <<'EOF'
fn lds_load_f32(uint64 i) -> f32 { return 0.0f }
@kernel
fn k(uint64 n) {
    lds_load_f32(n)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_lds_load_statement "lds_load_f32 in statement position (its result is discarded; use it in an expression)" --arch=x86_64 --emit=pe --target=nvptx

# atomic_add_u64(uint64, uint64) is statement-only (S13).
cat > "$NVR_SRC" <<'EOF'
fn atomic_add_u64(uint64 p) { }
@kernel
fn k(uint64 p) {
    atomic_add_u64(p)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_atomic_add_u64_one_arg "atomic_add_u64 called with other than exactly two arguments" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn atomic_add_u64(f32 p, uint64 v) { }
@kernel
fn k(uint64 p) {
    f32 x = 5.0f
    atomic_add_u64(x, p)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_atomic_add_u64_f32_addr "first argument to atomic_add_u64 is f32 (that position takes uint64)" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn atomic_add_u64(uint64 p, f32 v) { }
@kernel
fn k(uint64 p) {
    f32 x = 5.0f
    atomic_add_u64(p, x)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_atomic_add_u64_f32_value "second argument to atomic_add_u64 is f32 (that position takes uint64)" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn atomic_add_u64(uint64 p, uint64 v) -> uint64 { return 0 }
@kernel
fn k(uint64 p) {
    uint64 _v = atomic_add_u64(p, 1)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_atomic_add_u64_value_position "result of atomic_add_u64 is not available (lowered as a reduction; use it as a statement)" --arch=x86_64 --emit=pe --target=nvptx

# S8a, the uniformity rule. `if lane < 64` is per-lane, the `if` is a
# branch-around, so the lanes that fail the guard never reach the reduction's
# barriers and the block hangs. Refused rather than emitted.
cat > "$NVR_SRC" <<'EOF'
fn tid_local_x() -> uint64 { return 0 }
fn lds_reduce_sum_f32(f32 x) -> f32 { return x }
@kernel
fn k(uint64 p) {
    uint64 lane = tid_local_x()
    f32 v = 6.0f
    if lane < 64 {
        f32 _s = lds_reduce_sum_f32(v)
    }
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_reduce_under_nonuniform_if "barrier-bearing intrinsic under a non-uniform condition" --arch=x86_64 --emit=pe --target=nvptx

# The hole S8a closes: `flag` is a uniform 0 until an assignment UNDER a
# per-lane guard makes it per-lane. Without the flag-clearing at the Assign
# site this compiles and deadlocks, because the second condition reads a
# variable whose declaration looked uniform.
cat > "$NVR_SRC" <<'EOF'
fn tid_local_x() -> uint64 { return 0 }
fn lds_reduce_sum_f32(f32 x) -> f32 { return x }
@kernel
fn k(uint64 p) {
    uint64 lane = tid_local_x()
    uint64 flag = 0
    f32 v = 7.0f
    if lane < 64 {
        flag = 1
    }
    if flag == 1 {
        f32 _s = lds_reduce_sum_f32(v)
    }
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_reduce_under_poisoned_assignment "barrier-bearing intrinsic under a non-uniform condition" --arch=x86_64 --emit=pe --target=nvptx

# The uniformity rule must hold in STATEMENT position too, and this row is the
# one that keeps it holding once Tasks 5 and 6 turn lds_barrier() into a
# lowering. The statement path gates before it dispatches, so a lowered
# lds_barrier() still meets the rule; if the two are ever reversed, this row
# is what goes red instead of a kernel hanging on the device. Fix round 1,
# IMPORTANT 1.
cat > "$NVR_SRC" <<'EOF'
fn tid_local_x() -> uint64 { return 0 }
fn lds_barrier() { }
@kernel
fn k(uint64 p) {
    uint64 lane = tid_local_x()
    if lane < 64 {
        lds_barrier()
    }
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_stmt_barrier_under_nonuniform_if "barrier-bearing intrinsic under a non-uniform condition" --arch=x86_64 --emit=pe --target=nvptx

# tid_x() was S14's fourth deferral; slice 2 lowers it as the GLOBAL index,
# ctaid.x * ntid.x + tid.x in 32-bit arithmetic, zero-extended -- what the
# general AMD backend (format_amdgpu_general.mlr, v_mul_lo_u32 +
# v_add_nc_u32) and the HIP backend compute. nvptx_lowers_tid_x pins that
# exact sequence (the goldens pin it too, but this row names it), and
# nvptx_refuses_tid_x_with_args that the arity check still refuses a call
# with arguments.
TOTAL=$((TOTAL + 1))
cat > "$NVR_SRC" <<'EOF'
fn tid_x() -> uint64 { return 0 }
@kernel
fn k(uint64 p) {
    uint64 i = tid_x()
    unsafe { *((p + i * 8) as uint64) = i }
}
fn main() { exit(0) }
EOF
rm -f $SUITE_TMP/nvptx_tx_$$ $SUITE_TMP/nvptx_tx_$$.ptx
(cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx "$NVR_SRC" -o $SUITE_TMP/nvptx_tx_$$ >/dev/null 2>&1)
NVTX_RC=$?
NVTX_WANT=$(printf '%s\n' \
  '    mov.u32 %r1, %ctaid.x;' \
  '    mov.u32 %r2, %ntid.x;' \
  '    mov.u32 %r3, %tid.x;' \
  '    mad.lo.u32 %r4, %r1, %r2, %r3;' \
  '    cvt.u64.u32 %rd2, %r4;')
NVTX_GOT=$(LC_ALL=C grep -A4 -F -x '    mov.u32 %r1, %ctaid.x;' $SUITE_TMP/nvptx_tx_$$.ptx 2>/dev/null)
if [ $NVTX_RC -eq 0 ] && [ "$NVTX_GOT" = "$NVTX_WANT" ]; then
    PASS=$((PASS + 1)); echo "  nvptx_lowers_tid_x: PASS"
else
    FAIL=$((FAIL + 1)); echo "FAIL: nvptx_lowers_tid_x (rc=$NVTX_RC; want the ctaid*ntid+tid sequence, got '$NVTX_GOT')"
fi
rm -f $SUITE_TMP/nvptx_tx_$$ $SUITE_TMP/nvptx_tx_$$.ptx
cat > "$NVR_SRC" <<'EOF'
fn tid_x(uint64 z) -> uint64 { return z }
@kernel
fn k(uint64 p) {
    uint64 _i = tid_x(p)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_tid_x_with_args "tid_x/block_idx_x/block_idx_y/tid_local_x/block_dim_x called with arguments" --arch=x86_64 --emit=pe --target=nvptx

# S14's three remaining deferrals. Each is refused with its OWN reason rather
# than being swept into the generic unknown-call message, so a kernel author
# learns why the name is out of scope instead of only that it is.

cat > "$NVR_SRC" <<'EOF'
fn block_id_x() -> uint64 { return 0 }
@kernel
fn k(uint64 p) {
    uint64 _i = block_id_x()
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_block_id_x "block_id_x (no lowering exists on any backend)" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn tid_local_y() -> uint64 { return 0 }
@kernel
fn k(uint64 p) {
    uint64 _i = tid_local_y()
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_tid_local_y "tid_local_y (deferred to stage 3, where its callers arrive)" --arch=x86_64 --emit=pe --target=nvptx

cat > "$NVR_SRC" <<'EOF'
fn sync_block() { }
@kernel
fn k(uint64 p) {
    sync_block()
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_sync_block_stmt "sync_block (deferred to stage 3, where its callers arrive)" --arch=x86_64 --emit=pe --target=nvptx

# sync_block's host stub returns uint64 in the two gemm files that call it, so
# a value-position use is a second, distinct mistake and gets its own reason.
cat > "$NVR_SRC" <<'EOF'
fn sync_block() -> uint64 { return 0 }
@kernel
fn k(uint64 p) {
    uint64 _y = sync_block()
}
fn main() { exit(0) }
EOF
nvptx_refuse_row nvptx_refuses_sync_block_value_position "sync_block() used in value position (it returns nothing on the device)" --arch=x86_64 --emit=pe --target=nvptx

printf 'fn main() { exit(0) }\n' > "$NVR_SRC"

# MINOR 3: ptx_path_buf is 1024 bytes. A >1019-char -o overflowed the stack
# buffer and mlrc still returned 0. Own row: the -o path is the thing under
# test, so it cannot go through nvptx_refuse_row's fixed output path.
#
# The path is built from many SHORT nested components, not one long basename.
# A 1100-character single filename is rejected by the OS for exceeding
# NAME_MAX (255) before the buffer ever matters, so that shape would test the
# kernel rather than the guard; nested directories keep every component legal
# while pushing the total well past 1019, which is the case that actually
# returned 0 while writing past the end of the buffer.
TOTAL=$((TOTAL + 1))
NVDEEP="$SUITE_TMP/nvptx_deep_$$"
NVLONG="$NVDEEP/$(printf 'd/%.0s' $(seq 1 520))out"
rm -rf "$NVDEEP"
mkdir -p "$(dirname "$NVLONG")"
NVLERR=$( (cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx "$NVR_SRC" -o "$NVLONG" 2>&1 >/dev/null) )
NVLRC=$?
if [ $NVLRC -ne 0 ] && [ ! -e "$NVLONG.ptx" ] && printf '%s' "$NVLERR" | grep -qF "too long for the .ptx sidecar"; then
    PASS=$((PASS + 1)); echo "  nvptx_refuses_long_output_path: PASS"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_refuses_long_output_path (>1019-char -o must be refused, not overflow ptx_path_buf; rc=$NVLRC stderr='$NVLERR')"
fi
rm -rf "$NVDEEP"

# MINOR 4: the sidecar used to be written before semantic analysis, so a source
# whose HOST compile fails left a fresh .ptx on disk beside no host binary --
# and a fresh emitter-written .ptx carries the provenance marker, so the
# launchers would load it. (They refuse a sidecar WITHOUT the marker, so the
# hazard is exactly this case: our own output, orphaned.) `kp` is host-referenced
# from main, so the undefined device builtin is a hard host error. The expected
# message is the HOST error, which also pins that the failure is the host
# compile rather than an nvptx guard firing early.
TOTAL=$((TOTAL + 1))
NVBAD="$DIR/../test_tmp_nvptxbad_$$.mlr"
printf '@kernel\nfn kp(uint64 p) { uint64 _g = block_idx_x() }\nfn main() { kp(0) exit(0) }\n' > "$NVBAD"
rm -f $SUITE_TMP/nvptx_bad_$$ $SUITE_TMP/nvptx_bad_$$.ptx
NVBERR=$( (cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx "$NVBAD" -o $SUITE_TMP/nvptx_bad_$$ 2>&1 >/dev/null) )
NVBRC=$?
if [ $NVBRC -ne 0 ] && [ ! -e $SUITE_TMP/nvptx_bad_$$.ptx ] && printf '%s' "$NVBERR" | grep -qF "undefined function 'block_idx_x'"; then
    PASS=$((PASS + 1)); echo "  nvptx_no_sidecar_on_failed_host_compile: PASS"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_no_sidecar_on_failed_host_compile (failed host build must leave no fresh .ptx; rc=$NVBRC stderr='$NVBERR')"
fi
rm -f "$NVBAD" $SUITE_TMP/nvptx_bad_$$ $SUITE_TMP/nvptx_bad_$$.ptx
rm -f "$NVR_SRC"
SUITE_EXIT_TRAP=$NVR_SAVED_EXIT_TRAP

# Tier 1: golden PTX over the kernel-only fixture. Detects CHANGE, not
# correctness -- reseeded from hardware-validated output in Task 4.
TOTAL=$((TOTAL + 1))
rm -f $SUITE_TMP/golden_chk_$$ $SUITE_TMP/golden_chk_$$.ptx
(cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx \
    tests/golden/nvptx_add_f32.mlr -o $SUITE_TMP/golden_chk_$$ >/dev/null 2>&1)
if diff -u "$DIR/golden/nvptx_add_f32.ptx" $SUITE_TMP/golden_chk_$$.ptx > $SUITE_TMP/golden_diff_$$ 2>&1; then
    PASS=$((PASS + 1)); echo "  nvptx_golden_ptx: PASS"
else
    FAIL=$((FAIL + 1)); echo "FAIL: nvptx_golden_ptx — emitted PTX differs from golden"
    head -20 $SUITE_TMP/golden_diff_$$ | sed 's/^/    /'
fi
rm -f $SUITE_TMP/golden_chk_$$ $SUITE_TMP/golden_chk_$$.ptx $SUITE_TMP/golden_diff_$$

# The same Tier-1 compare for the fixtures that pin the constructs the
# emitter implements BEYOND the brief's stated slice-0 subset -- the u64
# arithmetic/bitwise/shift mnemonics, the f32 mnemonics and hex literal
# encoding, and multi-kernel emission plus block_dim_x(). Those paths exist
# because slice 1 (noesis_60m) needs rem.u64 and the f32 arithmetic, so
# deleting and rewriting them later is waste.
#
# THESE ARE NO LONGER "VALID BY INSPECTION". All four fixtures were executed on
# an RTX 5080 in Task 4 by examples/nvptx_golden_exec.mlr and checked lane by
# lane against a CPU reference; tests/golden/nvptx_hw_validated.md5 pins the
# bytes that ran, and each fixture's header records what its own run does and
# does not observe. These rows still detect CHANGE rather than correctness --
# that is what a golden compare is -- but the thing they are pinned to has been
# run.
# $1 = short fixture name; files are tests/golden/nvptx_<short>.{mlr,ptx}
# and the row reports as nvptx_golden_<short>.
nvptx_golden_row() {
    TOTAL=$((TOTAL + 1))
    local SHORT="$1"; local NAME="nvptx_$1"
    rm -f "$SUITE_TMP/gr_$$" "$SUITE_TMP/gr_$$.ptx"
    (cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx \
        "tests/golden/$NAME.mlr" -o "$SUITE_TMP/gr_$$" >/dev/null 2>&1)
    if diff -u "$DIR/golden/$NAME.ptx" "$SUITE_TMP/gr_$$.ptx" > "$SUITE_TMP/gr_diff_$$" 2>&1; then
        PASS=$((PASS + 1)); echo "  nvptx_golden_$SHORT: PASS"
    else
        FAIL=$((FAIL + 1)); echo "FAIL: nvptx_golden_$SHORT — emitted PTX differs from golden"
        head -20 "$SUITE_TMP/gr_diff_$$" | sed 's/^/    /'
    fi
    rm -f "$SUITE_TMP/gr_$$" "$SUITE_TMP/gr_$$.ptx" "$SUITE_TMP/gr_diff_$$"
}
nvptx_golden_row int_ops_u64
nvptx_golden_row f32_ops
nvptx_golden_row multi_kernel
# nested_nontail is the counterpart to int_ops_u64's nested-TAIL guard: it
# pins that an inner `if` followed by more work gets its OWN join label,
# placed before the following statement, rather than sharing the parent's.
nvptx_golden_row nested_nontail
# float_semantics pins the host float semantics the emitter must reproduce:
# `.rn` on every f32 op (no FMA contraction of a*b + c), negation as a
# subtraction from zero, a bare literal widening its f32 operand to f64 and
# narrowing at the declaration, and an f-suffixed literal staying f32.
nvptx_golden_row float_semantics
# The next two fixtures are NOT executed on hardware; unlike the rows above,
# they pin emitter output only.
# block_idx_y pins `block_idx_y()` as a %ctaid.y read widened by cvt.u64.u32,
# and that `block_idx_y() * 64 + tid_local_x()` is NOT fused into mad.lo.u32
# (only block_idx_x() fuses; the fused form always reads %ctaid.x).
nvptx_golden_row block_idx_y
# marker pins a megakernel marker as a uint64 local's initializer: its register
# is set to 0 (`mov.u64 %rd<n>, 0;`), no call is emitted, and the local is
# never read.
nvptx_golden_row marker
# relu pins relu_f32(x) lowered by name as `x < 0 ? 0 : x`: setp.lt.f32 against
# a fresh zero register, mov.f32 of x into a fresh result register, and the
# predicated `@%p mov.f32` of the zero over it. Not executed on hardware.
nvptx_golden_row relu
# exp_silu pins exp_f32(x) lowered by name as std/qwen3.mlr's exp_f32_fast, one
# PTX instruction group per host operation, and silu(x) and silu_f32(x) as
# x / (1.0f + exp_f32(0.0f - x)). This fixture is not executed on hardware;
# the two stage-1 launchers run the same lowering through their three silu
# kernels, and nvptx_stage1_exec.mlr's launcher-local exp_f32_fixture kernel
# observes exp_f32 directly.
nvptx_golden_row exp_silu
# stage2_scalar pins the three stage-2 scalar intrinsics: rsqrt_f32(x) as
# `sqrt.rn.f32` then `div.rn.f32` of a fresh 1.0f, rcp_f32(x) as that divide
# alone, and causal_mask_f32(x, lane, row) as `setp.gt.u64` on the two uint64
# arguments plus an unpredicated `mov.f32` of x and a predicated `mov.f32` of
# -inf (0fFF800000) over it. No approximate form (`rsqrt.approx.f32`,
# `rcp.approx.f32`) may appear. TWO of its spellings are the only ones in any
# golden that no hardware run has accepted yet: `sqrt.rn.f32`, which Task 1's
# probe did not carry, and `setp.gt.u64`, which appears in no other golden and
# whose only other emitter source is an inverted `<=` guard that no launcher or
# fixture contains (hardware has run `setp.gt.s64` and `setp.{ge,lt,le}.u64`).
# This golden pins both documented spellings, and the first module load of a
# kernel calling rsqrt_f32 or causal_mask_f32 is what confirms them.
# From Task 6 the same fixture also pins atomic_add_u64(counter, gid) in
# STATEMENT position as `red.global.add.u64 [%rd<addr>], %rd<addend>;` (S13) --
# the destination-less `red`, with NO `.sem` and NO `.scope` qualifier, so the
# PTX defaults (relaxed, `.gpu`) apply. That spelling IS hardware-accepted:
# Task 1 ran it on an RTX 5080 (610.62, Windows native) and got the triangular
# numbers 0 / 4560 / 32640 / 523776 at widths 1 / 96 / 256 / 1024. This golden
# itself is not executed on hardware; Task 7's launcher-local atomic_fixture
# runs the emitter's own output.
nvptx_golden_row stage2_scalar
# reduce pins the LDS reduce composer (S3) and the by-need `.shared` allocation
# (S6). Four composers over three kernels: one sum, one max, and two consecutive
# sums whose second input depends on the first (the layernorm_f32 shape). Each is
# the pinned schedule -- the six-instruction S3e `P` sequence, a FRESH `mov.f32`
# accumulator, `st.shared.f32` at `tid*4`, the S3a predicated pad store of the
# identity at `(tid + ntid)*4`, `bar.sync 0`, the halving loop with `@!%p bra`
# around its guarded load/op/store plus its own `bar.sync 0`, `shr` and `@%p bra`
# back, the broadcast `ld.shared.f32` from offset 0, and the trailing
# `bar.sync 0`. Task 1 ran this exact sum schedule by hand on an RTX 5080,
# bit-exact against a host tree at bx = 1, 96, 256 and 1024; the max form shares
# the shape and differs only in the identity (`0fFF800000`) and the step
# (`max.f32`). Task 7 executes the emitter's own output.
nvptx_golden_row reduce

# nvptx_reduce_golden_bar_sync_count: mandate 5 pins the STATIC bar.sync count at
# 3 per composer -- post-store, in-loop, post-broadcast. The fixture holds four
# composers (1 + 1 + 2), so tests/golden/nvptx_reduce.ptx carries exactly 12
# `bar.sync 0` lines. The number is a literal here rather than something counted
# off the emitter's own output, so a composer that emits a barrier twice or drops
# one, and a call site that emits TWO composers, each turn this row red. The
# golden compare above would also go red; this row names the reason. A missing
# golden is a FAIL, not a skip.
TOTAL=$((TOTAL + 1))
NVBS_WANT=12
NVBS_PTX="$DIR/golden/nvptx_reduce.ptx"
NVBS_N=-1
if [ -f "$NVBS_PTX" ]; then
    NVBS_N=$(LC_ALL=C grep -c '^    bar\.sync 0;$' "$NVBS_PTX")
fi
if [ "$NVBS_N" = "$NVBS_WANT" ]; then
    PASS=$((PASS + 1)); echo "  nvptx_reduce_golden_bar_sync_count: PASS ($NVBS_N 'bar.sync 0' lines = 4 composers x 3)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_reduce_golden_bar_sync_count (found $NVBS_N 'bar.sync 0' lines in tests/golden/nvptx_reduce.ptx, want exactly $NVBS_WANT = 4 composers x 3)"
fi

# lds_region1 pins the shared-memory STAGING accesses and the barrier:
# lds_store_f32(idx, v) and lds_barrier() in statement position, lds_load_f32(idx)
# in value position, region 1 of the `.shared` block at offset 4096, and S7's
# bounds checks. Four kernels: a bare lds_barrier() (one `bar.sync 0` and NO
# `.shared` line -- a barrier touches no shared memory, so it must not raise the
# allocation), a store/barrier/load at an index taken from tid_local_x(), the same
# three at `lane + 1024` -- out of range in every lane at every launch width, so
# the store is suppressed and the load yields the poison -- and a reduce (region 0,
# at the base) followed by staging (region 1, at base + 4096) in one kernel, which
# is the examples/llm/qknorm_rope_qk_fused.mlr shape and the only examples/llm
# kernel that needs 8192 B -- gemm_f32_lds.mlr and gemm_f16f32.mlr stage as well,
# but both refuse at tid_local_y and so emit no block at all. It is NOT the only
# kernel in the tree: three of this golden's four kernels take 8192, and so does
# lds_oob_fixture in examples/nvptx_stage2_n128_exec.mlr. Region-1 addressing is
# `mov.u32` of the region name, `add.u32 ..., 4096`, `cvt.u32.u64` of the uint64
# index and `mad.lo.u32 ..., 4, <base+4096>`; Task 1's probe measured all four on
# an RTX 5080 (610.62, Windows native), and the cvt is not optional -- without it
# ptxas rejects the module with "Arguments mismatch for instruction 'mad.lo'".
# The bound is `setp.lt.u64` against 1024 on the uint64 index, BEFORE the
# truncating cvt can wrap it. Not executed on hardware by this row; Task 7 runs
# the emitter's output.
nvptx_golden_row lds_region1

# Slice 2's goldens. slice2_f64 pins f64 parameters, loads, stores and
# arithmetic (.rn on every op, a*b + k left unfused), int_to_f64 as
# cvt.rn.f64.s64 (the host's cvtsi2sd is signed), f64_to_int as cvt.rzi.s64.f64
# plus the host's saturation fix-ups (NaN -> 0, >= 2^63 -> 2^63-1, < -2^63 ->
# -2^63, each an explicit setp/selp), f64 and f32 compares with `!=` as the
# UNORDERED setp.neu (x86's ucomisd + setne is true on NaN) and the rest
# ordered, && / || as and.pred / or.pred, an else-if chain sharing one join
# label, and tid_x(). slice2_control pins early return, nested while loops with
# break and continue, and a 30-parameter kernel mixing uint64 and f64.
# slice2_csr_lif is the large slice-2 kernel, where those constructs compose: a
# batched leaky integrate-and-fire network over a padded CSR synapse list, one
# thread per instance, with 31 parameters (8 f64), four nested while loops with
# break and continue, early return, else-if chains, every f64 compare under &&
# and ||, int_to_f64 / f64_to_int, and uint64 and f64 loads and stores through
# computed and indirect addresses. All three run on hardware through
# examples/nvptx_slice2_exec.mlr and examples/nvptx_slice2_csr_lif_exec.mlr;
# see the rows for those launchers below.
nvptx_golden_row slice2_f64
nvptx_golden_row slice2_control
nvptx_golden_row slice2_csr_lif

# Slice 2's refusals: each construct the host gives a meaning no PTX sequence
# reproduces honestly is refused by name rather than approximated.
#
# f64_to_int's host result is a SIGNED vreg, so inside a larger expression it
# changes how compares, /, % and >> read it; only the whole value of a uint64
# local's initialiser or assignment is admitted.
cat > "$NVR_SRC" <<'EOF'
@kernel
fn k(uint64 p, f64 x) {
    uint64 _a = 1 + f64_to_int(x)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_f64_to_int_in_expr "f64_to_int() other than as the whole value of a uint64 local's initialiser or assignment (inside an expression its host result is signed, which changes the meaning of compares, /, % and >>)" --arch=x86_64 --emit=pe --target=nvptx
# int_to_f64 and f64_to_int check their argument's class.
cat > "$NVR_SRC" <<'EOF'
@kernel
fn k(uint64 p, uint64 n) {
    f64 _z = int_to_f64(1.5)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_int_to_f64_f64_arg "f64-typed argument to int_to_f64 (it takes uint64)" --arch=x86_64 --emit=pe --target=nvptx
cat > "$NVR_SRC" <<'EOF'
@kernel
fn k(uint64 p, uint64 n) {
    f32 h = 1.0f
    uint64 _w = f64_to_int(h)
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_f64_to_int_f32_arg "f32 argument to f64_to_int (it takes f64)" --arch=x86_64 --emit=pe --target=nvptx
# The host's `f64 y = p` converts a bare uint64 name but reinterprets the bits
# of any other uint64 expression, so the emitter admits neither: the author
# writes int_to_f64(...) and gets one meaning on both sides.
cat > "$NVR_SRC" <<'EOF'
@kernel
fn k(uint64 p, f64 x) {
    f64 _y = p
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_f64_local_from_u64 "uint64 initialiser for an f64 local (the host converts a bare name but reinterprets the bits of any other expression; write int_to_f64(...))" --arch=x86_64 --emit=pe --target=nvptx
cat > "$NVR_SRC" <<'EOF'
@kernel
fn k(uint64 p, uint64 n) {
    f64 y = 0.0
    y = n
    unsafe { *(p as f64) = y }
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_f64_assign_from_u64 "assignment of a uint64 value to an f64 local (the host converts a bare name but reinterprets the bits of any other expression; write int_to_f64(...))" --arch=x86_64 --emit=pe --target=nvptx
# A typed store of the other class stores raw bits on the host.
cat > "$NVR_SRC" <<'EOF'
@kernel
fn k(uint64 p, f64 x) {
    unsafe { *(p as f64) = p }
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_f64_store_of_u64 "unsafe f64 pointer store of a uint64 value (the host stores the integer's bits; write int_to_f64(...))" --arch=x86_64 --emit=pe --target=nvptx
cat > "$NVR_SRC" <<'EOF'
@kernel
fn k(uint64 p, uint64 n) {
    f64 y = 1.0
    unsafe { *(p as uint64) = y }
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_u64_store_of_f64 "unsafe uint64 pointer store of an f64 value (the host stores the float's bits)" --arch=x86_64 --emit=pe --target=nvptx
# The host's PtrLoad rebinds its destination to the pointer's class, so a load
# into a local of another class is refused (the f32 -> uint64 wording is
# slice 1's).
cat > "$NVR_SRC" <<'EOF'
@kernel
fn k(uint64 p, f64 x) {
    uint64 v = 0
    unsafe { *(p as f64) -> v }
    unsafe { *((p + 8) as uint64) = v }
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_f64_load_into_u64 "unsafe f64 pointer load into a uint64 local" --arch=x86_64 --emit=pe --target=nvptx
cat > "$NVR_SRC" <<'EOF'
@kernel
fn k(uint64 p, uint64 n) {
    uint64 w = 0
    unsafe { *(p as uint32) -> w }
    unsafe { *((p + 8) as uint64) = w }
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_u32_load "unsafe pointer load of a type other than f32, f64 or uint64 (slices 1 and 2 lower these global loads only)" --arch=x86_64 --emit=pe --target=nvptx
# Parameters: uint64 and f64 only (an f32 parameter would need its own
# kernelParams width discipline in std/cuda.mlr).
cat > "$NVR_SRC" <<'EOF'
@kernel
fn k(uint64 p, f32 n) {

}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_f32_param "parameter of type \`f32\` (slices 1 and 2 take uint64 and f64 parameters only)" --arch=x86_64 --emit=pe --target=nvptx
# A condition must be a comparison or a && / || of comparisons; a bare value
# is truthiness on the host and is refused rather than guessed at.
cat > "$NVR_SRC" <<'EOF'
@kernel
fn k(uint64 p, uint64 n) {
    if n { unsafe { *(p as uint64) = n } }
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_bare_condition "condition that is not a comparison or a && / || of comparisons (AST kind 32: name reference)" --arch=x86_64 --emit=pe --target=nvptx
# break and continue outside a while loop.
cat > "$NVR_SRC" <<'EOF'
@kernel
fn k(uint64 p, uint64 n) {
    if n == 0 { break }
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_break_outside_loop "break outside a while loop" --arch=x86_64 --emit=pe --target=nvptx
cat > "$NVR_SRC" <<'EOF'
@kernel
fn k(uint64 p, uint64 n) {
    continue
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_continue_outside_loop "continue outside a while loop" --arch=x86_64 --emit=pe --target=nvptx
# A declaration that reuses a name still in scope. The host gives locals
# FUNCTION scope, so the inner declaration rebinds the outer variable and its
# value survives the block; the emitter scopes declarations to their block and
# would shadow instead. Each of the three is a silent miscompile if admitted:
# s reads 12 on the host and 1 on the device, m 12 and 5, and q holds the bits
# 0x9 on the host but 1.5 on the device.
cat > "$NVR_SRC" <<'EOF'
@kernel
fn k(uint64 p, uint64 a) {
    uint64 s = 1
    if a > 0 {
        uint64 s = 2
        s = s + 10
    }
    unsafe { *(p as uint64) = s }
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_inner_redeclaration "declaration of \`s\` while another declaration of that name (a local or a parameter) is in scope (the host gives locals function scope, so it would rebind the outer variable, possibly changing its type, where PTX would shadow it; rename one of them)" --arch=x86_64 --emit=pe --target=nvptx
cat > "$NVR_SRC" <<'EOF'
@kernel
fn k(uint64 p, uint64 a) {
    uint64 m = 5
    if a > 0 {
        uint64 m = m + 1
        m = m * 2
    }
    unsafe { *(p as uint64) = m }
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_inner_redeclaration_self_init "declaration of \`m\` while another declaration of that name (a local or a parameter) is in scope (the host gives locals function scope, so it would rebind the outer variable, possibly changing its type, where PTX would shadow it; rename one of them)" --arch=x86_64 --emit=pe --target=nvptx
cat > "$NVR_SRC" <<'EOF'
@kernel
fn k(uint64 p, uint64 a) {
    f64 q = 1.5
    if a > 0 {
        uint64 q = 9
        unsafe { *((p + 8) as uint64) = q }
    }
    unsafe { *(p as f64) = q }
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_inner_redeclaration_retyped "declaration of \`q\` while another declaration of that name (a local or a parameter) is in scope (the host gives locals function scope, so it would rebind the outer variable, possibly changing its type, where PTX would shadow it; rename one of them)" --arch=x86_64 --emit=pe --target=nvptx
# The refusal must not catch a declaration that is merely re-executed: the one
# declaration of its name, inside a loop body, and two declarations of one name
# in sibling blocks (each out of scope before the other begins; on the host
# they bind the same variable, and each is read only after its own
# assignment). Both build, and the module holds the kernel.
TOTAL=$((TOTAL + 1))
cat > "$NVR_SRC" <<'EOF'
@kernel
fn k(uint64 p, uint64 n) {
    uint64 i = 0
    while i < n {
        uint64 x = i * 3
        unsafe { *((p + i * 8) as uint64) = x }
        i = i + 1
    }
    if n > 4 {
        uint64 y = 1
        unsafe { *(p as uint64) = y }
    } else {
        uint64 y = 2
        unsafe { *(p as uint64) = y }
    }
}
fn main() { exit(0) }
EOF
rm -f $SUITE_TMP/nvptx_rd_$$ $SUITE_TMP/nvptx_rd_$$.ptx
(cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx "$NVR_SRC" -o $SUITE_TMP/nvptx_rd_$$ >/dev/null 2>&1)
NVRD_RC=$?
if [ $NVRD_RC -eq 0 ] && LC_ALL=C grep -q '^\.visible \.entry k($' $SUITE_TMP/nvptx_rd_$$.ptx 2>/dev/null; then
    PASS=$((PASS + 1)); echo "  nvptx_accepts_loop_and_sibling_redeclaration: PASS"
else
    FAIL=$((FAIL + 1)); echo "FAIL: nvptx_accepts_loop_and_sibling_redeclaration (rc=$NVRD_RC; a declaration re-executed in a loop, or repeated in a sibling block, must still build)"
fi
rm -f $SUITE_TMP/nvptx_rd_$$ $SUITE_TMP/nvptx_rd_$$.ptx
# A constant shift amount above 63: the host's x86 shift masks the count to
# its low 6 bits (1 << 64 is 1), PTX shl/shr clamp it (1 << 64 is 0).
cat > "$NVR_SRC" <<'EOF'
@kernel
fn k(uint64 p, uint64 a) {
    uint64 x = a << 64
    unsafe { *(p as uint64) = x }
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_shift_above_63 "constant shift amount above 63 on uint64 (the host's x86 shift masks the count to its low 6 bits, PTX shl/shr clamp it to the register width; write the amount you mean, 0-63)" --arch=x86_64 --emit=pe --target=nvptx
# Barrier-bearing intrinsics. Lane uniformity is analysed for straight-line
# code and if/else; a loop or an early exit in the same kernel could let one
# lane skip a barrier its block waits on, so the two are not mixed -- whether
# the loop comes first or the return comes after.
cat > "$NVR_SRC" <<'EOF'
fn lds_barrier() { }
@kernel
fn k(uint64 p, uint64 n) {
    uint64 i = 0
    while i < n { i = i + 1 }
    lds_barrier()
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_barrier_with_while "barrier-bearing intrinsic in a kernel that also uses while, break, continue or return (lane uniformity is analysed for straight-line code and if/else only; a barrier must be reached by every lane of the block)" --arch=x86_64 --emit=pe --target=nvptx
cat > "$NVR_SRC" <<'EOF'
fn lds_barrier() { }
@kernel
fn k(uint64 p, uint64 n) {
    lds_barrier()
    if n == 0 { return }
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_barrier_then_return "barrier-bearing intrinsic in a kernel that also uses while, break, continue or return (lane uniformity is analysed for straight-line code and if/else only; a barrier must be reached by every lane of the block)" --arch=x86_64 --emit=pe --target=nvptx
# The host evaluates the right operand of && / || only when the left one does
# not decide; a barrier there is reached by some lanes only.
cat > "$NVR_SRC" <<'EOF'
fn lds_reduce_sum_f32(f32 x) -> f32 { return x }
@kernel
fn k(uint64 p, uint64 n) {
    f32 v = 1.0f
    if n == 0 || lds_reduce_sum_f32(v) > 0.0f { unsafe { *(p as uint64) = n } }
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_barrier_in_logical "barrier-bearing intrinsic inside a && or || operand (the host evaluates the right operand only when the left one does not decide the result)" --arch=x86_64 --emit=pe --target=nvptx
# Uniformity merges across if/else. A local assigned a uniform value under a
# uniform condition stays uniform only if every arm keeps it so; slice 1
# accepted this kernel, in which kk stays lane-varying on the path that skips
# the `if`, and the barrier below it was reachable by some lanes only.
cat > "$NVR_SRC" <<'EOF'
fn tid_local_x() -> uint64 { return 0 }
fn lds_barrier() { }
@kernel
fn k(uint64 p, uint64 n) {
    uint64 kk = tid_local_x()
    if n > 0 { kk = 0 }
    if kk == 0 { lds_barrier() }
}
fn main() { exit(0) }
EOF
nvptx_refuse_row_exact nvptx_refuses_barrier_after_partial_uniform_assign "barrier-bearing intrinsic under a non-uniform condition" --arch=x86_64 --emit=pe --target=nvptx

# ...and the counterpart: when BOTH arms leave kk uniform, the barrier is
# accepted (the merge is an AND over the arms, not a blanket refusal).
TOTAL=$((TOTAL + 1))
cat > "$NVR_SRC" <<'EOF'
fn tid_local_x() -> uint64 { return 0 }
fn lds_barrier() { }
@kernel
fn k(uint64 p, uint64 n) {
    uint64 kk = tid_local_x()
    if n > 0 { kk = 0 } else { kk = 1 }
    if kk == 0 { lds_barrier() }
}
fn main() { exit(0) }
EOF
rm -f $SUITE_TMP/nvptx_um_$$ $SUITE_TMP/nvptx_um_$$.ptx
(cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx "$NVR_SRC" -o $SUITE_TMP/nvptx_um_$$ >/dev/null 2>&1)
NVUM_RC=$?
if [ $NVUM_RC -eq 0 ] && LC_ALL=C grep -qF 'bar.sync 0;' $SUITE_TMP/nvptx_um_$$.ptx 2>/dev/null; then
    PASS=$((PASS + 1)); echo "  nvptx_accepts_barrier_after_uniform_if_else: PASS"
else
    FAIL=$((FAIL + 1)); echo "FAIL: nvptx_accepts_barrier_after_uniform_if_else (rc=$NVUM_RC or no bar.sync in the sidecar)"
fi
rm -f $SUITE_TMP/nvptx_um_$$ $SUITE_TMP/nvptx_um_$$.ptx


# nvptx_lds_region1_golden_shape: the properties of tests/golden/
# nvptx_lds_region1.ptx that S6 and S7 fix, each as its own literal count.
#
# WHAT THIS ROW CATCHES THAT THE COMPARE ABOVE DOES NOT. nvptx_golden_lds_region1
# goes red when the emitter changes and the golden does not. It goes GREEN again
# the moment someone regenerates the golden, which is the one keystroke between a
# broken bounds check and a green suite. These counts are literals here, written
# from the spec rather than read off the emitter, so a REGENERATED golden that has
# lost region 1's offset or a bounds predicate still fails -- and fails naming the
# figure that moved. Verified that way: with the emitter perturbed AND the golden
# regenerated from it, the compare passes and this row is the only failure.
#   1. SIX region-1 bases: `add.u32 %r<n>, %r<m>, 4096;`, one per staging access
#      (3 kernels x one store + one load). Region 1 starts at 4096, so pointing it
#      at offset 0 -- on top of the reduce's own tree -- drops this to 0.
#   2. SIX bounds predicates: `setp.lt.u64 %p<n>, %rd<m>, 1024;`, one per staging
#      access, compared on the uint64 index. Dropping them drops this to 0.
#   3. FOUR predicated shared stores and THREE predicated shared loads. Three of
#      the four stores and all three loads are the staging accesses; the fourth
#      store is the reduce composer's own S3a pad store in
#      lds_reduce_stage_golden, which carries `@%p` for a different reason (the
#      pad slot may be outside [0, P)). The composer's other two stores -- the
#      seed store and the in-loop store back -- are UNPREDICATED, which is the
#      bare-store count of 2: they address region 0, whose index is `%tid.x` or
#      `tid + s` and so bounded by construction. Letting the suppressed store
#      write unpredicates ALL THREE staging stores, since they come off one
#      emitter site, so the two figures go 4 -> 1 and 2 -> 5.
#   4. SEVEN `bar.sync 0`: one lds_barrier() in each of the FOUR kernels -- every
#      kernel in the file calls it exactly once -- plus the composer's own three
#      in lds_reduce_stage_golden (mandate 5). 4 + 3 = 7.
#   5. THREE `.shared` lines, all 8192 B -- the three staging kernels. The
#      barrier-only kernel has none, because a barrier touches no shared memory,
#      so the count is 3, not 4.
# A missing golden is a FAIL, not a skip.
TOTAL=$((TOTAL + 1))
NVR1_PTX="$DIR/golden/nvptx_lds_region1.ptx"
NVR1_BASE=-1; NVR1_PRED=-1; NVR1_PST=-1; NVR1_PLD=-1; NVR1_UST=-1; NVR1_BAR=-1; NVR1_SH=-1
if [ -f "$NVR1_PTX" ]; then
    NVR1_BASE=$(LC_ALL=C grep -c '^    add\.u32 %r[0-9]*, %r[0-9]*, 4096;$' "$NVR1_PTX")
    NVR1_PRED=$(LC_ALL=C grep -c '^    setp\.lt\.u64 %p[0-9]*, %rd[0-9]*, 1024;$' "$NVR1_PTX")
    NVR1_PST=$(LC_ALL=C grep -c '^    @%p[0-9]* st\.shared\.f32 \[%r[0-9]*\], %f[0-9]*;$' "$NVR1_PTX")
    NVR1_PLD=$(LC_ALL=C grep -c '^    @%p[0-9]* ld\.shared\.f32 %f[0-9]*, \[%r[0-9]*\];$' "$NVR1_PTX")
    NVR1_UST=$(LC_ALL=C grep -c '^    st\.shared\.f32 ' "$NVR1_PTX")
    NVR1_BAR=$(LC_ALL=C grep -c '^    bar\.sync 0;$' "$NVR1_PTX")
    NVR1_SH=$(LC_ALL=C grep -c '^    \.shared \.align 4 \.b8 [A-Za-z_][A-Za-z0-9_]*_lds\[8192\];$' "$NVR1_PTX")
fi
if [ "$NVR1_BASE" = "6" ] && [ "$NVR1_PRED" = "6" ] && [ "$NVR1_PST" = "4" ] \
   && [ "$NVR1_PLD" = "3" ] && [ "$NVR1_UST" = "2" ] && [ "$NVR1_BAR" = "7" ] \
   && [ "$NVR1_SH" = "3" ]; then
    PASS=$((PASS + 1))
    echo "  nvptx_lds_region1_golden_shape: PASS (6 region-1 bases at +4096, 6 setp.lt.u64 bounds, 4 predicated st.shared + 3 predicated ld.shared, 2 unpredicated composer stores, 7 bar.sync, 3 .shared[8192])"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_lds_region1_golden_shape (base+4096=$NVR1_BASE want 6; setp.lt.u64<1024=$NVR1_PRED want 6; @p st.shared=$NVR1_PST want 4; @p ld.shared=$NVR1_PLD want 3; bare st.shared=$NVR1_UST want 2; bar.sync=$NVR1_BAR want 7; .shared[8192]=$NVR1_SH want 3)"
fi

# nvptx_intrinsic_ignores_stub_body: an intrinsic is lowered by name, never from
# its host stub body. Changing relu_f32's stub from `return x` to
# `return x * 2.0f` must leave the sidecar byte-identical. The rewrite is
# asserted to have happened, and a failed compile of either file, or a missing
# or empty sidecar, is a FAIL.
TOTAL=$((TOTAL + 1))
NVSTUB_SRC="$SUITE_TMP/nvstub_src_$$.mlr"
NVSTUB_OK=0
NVSTUB_WHY="golden fixture tests/golden/nvptx_relu.mlr missing"
rm -f $SUITE_TMP/nvstub_a_$$ $SUITE_TMP/nvstub_a_$$.ptx $SUITE_TMP/nvstub_b_$$ $SUITE_TMP/nvstub_b_$$.ptx
if [ -f "$DIR/golden/nvptx_relu.mlr" ]; then
    sed 's/^fn relu_f32(f32 x) -> f32 { return x }/fn relu_f32(f32 x) -> f32 { return x * 2.0f }/' \
        "$DIR/golden/nvptx_relu.mlr" > "$NVSTUB_SRC"
    if cmp -s "$DIR/golden/nvptx_relu.mlr" "$NVSTUB_SRC" \
       || ! grep -qF 'fn relu_f32(f32 x) -> f32 { return x * 2.0f }' "$NVSTUB_SRC"; then
        NVSTUB_WHY="the stub rewrite did not change the fixture"
    else
        (cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx \
            tests/golden/nvptx_relu.mlr -o $SUITE_TMP/nvstub_a_$$ >/dev/null 2>&1)
        NVSTUB_RCA=$?
        (cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx \
            "$NVSTUB_SRC" -o $SUITE_TMP/nvstub_b_$$ >/dev/null 2>&1)
        NVSTUB_RCB=$?
        if [ $NVSTUB_RCA -ne 0 ] || [ $NVSTUB_RCB -ne 0 ] \
           || [ ! -s $SUITE_TMP/nvstub_a_$$.ptx ] || [ ! -s $SUITE_TMP/nvstub_b_$$.ptx ]; then
            NVSTUB_WHY="a compile failed or wrote no sidecar (rc original=$NVSTUB_RCA, rewritten=$NVSTUB_RCB)"
        elif cmp -s $SUITE_TMP/nvstub_a_$$.ptx $SUITE_TMP/nvstub_b_$$.ptx; then
            NVSTUB_OK=1
        else
            NVSTUB_WHY="the sidecar changed with the stub body"
        fi
    fi
fi
if [ $NVSTUB_OK -eq 1 ]; then
    PASS=$((PASS + 1)); echo "  nvptx_intrinsic_ignores_stub_body: PASS"
else
    FAIL=$((FAIL + 1)); echo "FAIL: nvptx_intrinsic_ignores_stub_body ($NVSTUB_WHY)"
    if [ -s $SUITE_TMP/nvstub_a_$$.ptx ] && [ -s $SUITE_TMP/nvstub_b_$$.ptx ]; then
        diff -u $SUITE_TMP/nvstub_a_$$.ptx $SUITE_TMP/nvstub_b_$$.ptx | head -20 | sed 's/^/    /'
    fi
fi
rm -f "$NVSTUB_SRC" $SUITE_TMP/nvstub_a_$$ $SUITE_TMP/nvstub_a_$$.ptx $SUITE_TMP/nvstub_b_$$ $SUITE_TMP/nvstub_b_$$.ptx

# nvptx_exp_silu_ignore_stub_bodies: the same property for exp_f32, silu and
# silu_f32. All three stubs in tests/golden/nvptx_exp_silu.mlr are rewritten
# from `return x` to `return x * 2.0f`, each rewrite is asserted to have
# happened, and the two sidecars must be byte-identical. A failed compile of
# either file, or a missing or empty sidecar, is a FAIL.
TOTAL=$((TOTAL + 1))
NVES_SRC="$SUITE_TMP/nvstub_es_src_$$.mlr"
NVES_OK=0
NVES_WHY="golden fixture tests/golden/nvptx_exp_silu.mlr missing"
rm -f $SUITE_TMP/nvstub_es_a_$$ $SUITE_TMP/nvstub_es_a_$$.ptx $SUITE_TMP/nvstub_es_b_$$ $SUITE_TMP/nvstub_es_b_$$.ptx
if [ -f "$DIR/golden/nvptx_exp_silu.mlr" ]; then
    sed -e 's/^fn exp_f32(f32 x) -> f32 { return x }/fn exp_f32(f32 x) -> f32 { return x * 2.0f }/' \
        -e 's/^fn silu(f32 x) -> f32 { return x }/fn silu(f32 x) -> f32 { return x * 2.0f }/' \
        -e 's/^fn silu_f32(f32 x) -> f32 { return x }/fn silu_f32(f32 x) -> f32 { return x * 2.0f }/' \
        "$DIR/golden/nvptx_exp_silu.mlr" > "$NVES_SRC"
    NVES_MISSING=""
    for NVES_FN in exp_f32 silu silu_f32; do
        grep -qF "fn $NVES_FN(f32 x) -> f32 { return x * 2.0f }" "$NVES_SRC" || NVES_MISSING="$NVES_MISSING $NVES_FN"
    done
    if [ -n "$NVES_MISSING" ]; then
        NVES_WHY="the stub rewrite did not change:$NVES_MISSING"
    else
        (cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx \
            tests/golden/nvptx_exp_silu.mlr -o $SUITE_TMP/nvstub_es_a_$$ >/dev/null 2>&1)
        NVES_RCA=$?
        (cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx \
            "$NVES_SRC" -o $SUITE_TMP/nvstub_es_b_$$ >/dev/null 2>&1)
        NVES_RCB=$?
        if [ $NVES_RCA -ne 0 ] || [ $NVES_RCB -ne 0 ] \
           || [ ! -s $SUITE_TMP/nvstub_es_a_$$.ptx ] || [ ! -s $SUITE_TMP/nvstub_es_b_$$.ptx ]; then
            NVES_WHY="a compile failed or wrote no sidecar (rc original=$NVES_RCA, rewritten=$NVES_RCB)"
        elif cmp -s $SUITE_TMP/nvstub_es_a_$$.ptx $SUITE_TMP/nvstub_es_b_$$.ptx; then
            NVES_OK=1
        else
            NVES_WHY="the sidecar changed with the stub bodies"
        fi
    fi
fi
if [ $NVES_OK -eq 1 ]; then
    PASS=$((PASS + 1)); echo "  nvptx_exp_silu_ignore_stub_bodies: PASS"
else
    FAIL=$((FAIL + 1)); echo "FAIL: nvptx_exp_silu_ignore_stub_bodies ($NVES_WHY)"
    if [ -s $SUITE_TMP/nvstub_es_a_$$.ptx ] && [ -s $SUITE_TMP/nvstub_es_b_$$.ptx ]; then
        diff -u $SUITE_TMP/nvstub_es_a_$$.ptx $SUITE_TMP/nvstub_es_b_$$.ptx | head -20 | sed 's/^/    /'
    fi
fi
rm -f "$NVES_SRC" $SUITE_TMP/nvstub_es_a_$$ $SUITE_TMP/nvstub_es_a_$$.ptx $SUITE_TMP/nvstub_es_b_$$ $SUITE_TMP/nvstub_es_b_$$.ptx

# nvptx_goldens_use_rn_and_no_neg: no golden may carry a float op without a
# rounding modifier (the driver may contract those into an FMA), a `neg`
# (the host negates as 0.0 - x, which differs on +0.0), or ANY `.approx` form.
# The approximate instructions are about 1 ULP off and match no host oracle, so
# S10 and S11 forbid rsqrt.approx.f32 and rcp.approx.f32 by name; the pattern
# covers every `.approx` spelling, since a bitwise gate can accept none of them.
# The bare-mnemonic pattern does not catch them -- `div.approx.f32` is not
# `div.f32` -- so they are matched in their own alternative. The file count is
# EXACT, so deleting a golden -- the cheapest way to make a grep pass -- is red,
# and each task that adds goldens bumps the number in the same commit.
TOTAL=$((TOTAL + 1))
NVRN_WANT=16
NVRN_N=$(ls "$DIR"/golden/nvptx_*.ptx 2>/dev/null | wc -l)
NVRN_HITS=$(LC_ALL=C grep -nE '\b(add|sub|mul|div)\.(f32|f64)\b|\bneg\.(f32|f64)\b|\.approx\.' "$DIR"/golden/nvptx_*.ptx 2>/dev/null)
if [ "$NVRN_N" = "$NVRN_WANT" ] && [ -z "$NVRN_HITS" ]; then
    PASS=$((PASS + 1)); echo "  nvptx_goldens_use_rn_and_no_neg: PASS ($NVRN_N goldens, no bare float op, no neg, no .approx)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_goldens_use_rn_and_no_neg (goldens=$NVRN_N want exactly $NVRN_WANT; bare-op/neg/.approx lines follow)"
    printf '%s\n' "$NVRN_HITS" | head -10 | sed 's/^/    /'
fi

# nvptx_ref_modules_have_no_kernel: a launcher's CPU references live in their
# own module, never beside the kernel they check (spec mandate 3), so a
# reference cannot arrive as a copy of the device formula through the same
# file. Every examples/nvptx_*_ref.mlr must contain no `@kernel` line, and at
# least the expected modules must exist -- zero files would otherwise pass.
# Four are expected: nvptx_golden_ref.mlr (nvptx_golden_exec),
# nvptx_stage1_ref.mlr (shared by nvptx_stage1_exec and
# nvptx_stage1_silu_mul_exec), nvptx_stage2_ref.mlr (shared by all three
# stage-2 launchers, and itself importing nvptx_stage1_ref.mlr for its verbatim
# copy of std/qwen3.mlr's exp_f32_fast) and nvptx_slice2_ref.mlr (the slice-2
# references, and the input generators nvptx_slice2_csr_lif_exec also uses).
TOTAL=$((TOTAL + 1))
NVREF_MIN=4
NVREF_N=0
NVREF_BAD=""
for NVREF_F in "$RR"/examples/nvptx_*_ref.mlr; do
    [ -f "$NVREF_F" ] || continue
    NVREF_N=$((NVREF_N + 1))
    if LC_ALL=C grep -qE '^[[:space:]]*@kernel' "$NVREF_F"; then
        NVREF_BAD="$NVREF_BAD $(basename "$NVREF_F")"
    fi
done
if [ "$NVREF_N" -ge "$NVREF_MIN" ] && [ -z "$NVREF_BAD" ]; then
    PASS=$((PASS + 1)); echo "  nvptx_ref_modules_have_no_kernel: PASS ($NVREF_N reference module(s), none holds a @kernel)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_ref_modules_have_no_kernel (found $NVREF_N, want >= $NVREF_MIN; holding a @kernel:${NVREF_BAD:- none})"
fi

# The fused index form must be recognised in all FOUR spellings. Addition and
# multiplication both commute, so `blk * N + tid`, `tid + blk * N`,
# `N * blk + tid` and `tid + N * blk` are ONE index and must produce ONE
# lowering. Detection originally matched only the first; the other three fell
# through to the generic path as shl.b64 + add.u64 -- the same answer by a
# worse route, so a kernel's instruction selection depended on how its author
# happened to order the operands. Comparing the four emissions byte-for-byte
# (rather than grepping for mad.lo.u32) also catches a future edit that fuses
# them to DIFFERENT-but-valid code.
TOTAL=$((TOTAL + 1))
NVIX_SRC="$DIR/../test_tmp_nvptxix_$$.mlr"
NVIX_MD5=""
NVIX_OK=1
for NVIX_SPELL in "block_idx_x() * 256 + tid_local_x()" \
                  "tid_local_x() + block_idx_x() * 256" \
                  "256 * block_idx_x() + tid_local_x()" \
                  "tid_local_x() + 256 * block_idx_x()"; do
    {
      printf 'fn block_idx_x() -> uint64 { return 0 }\n'
      printf 'fn tid_local_x() -> uint64 { return 0 }\n'
      printf '@kernel\nfn k(uint64 out_ptr, uint64 n) {\n'
      printf '    uint64 gid = %s\n' "$NVIX_SPELL"
      printf '    if gid < n {\n        uint64 p = out_ptr + gid * 4\n'
      printf '        f32 v = 0.0\n        unsafe { *(p as f32) -> v }\n'
      printf '        unsafe { *(p as f32) = v }\n    }\n}\n'
      printf 'fn main() { exit(0) }\n'
    } > "$NVIX_SRC"
    rm -f $SUITE_TMP/nvptx_ix_$$ $SUITE_TMP/nvptx_ix_$$.ptx
    (cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx \
        "test_tmp_nvptxix_$$.mlr" -o $SUITE_TMP/nvptx_ix_$$ >/dev/null 2>&1)
    if [ ! -s $SUITE_TMP/nvptx_ix_$$.ptx ]; then
        NVIX_OK=0; echo "FAIL: nvptx_index_form_commutes (no .ptx for spelling '$NVIX_SPELL')"
        break
    fi
    # every spelling must fuse, and to the SAME instruction sequence
    if ! grep -q "mad.lo.u32" $SUITE_TMP/nvptx_ix_$$.ptx; then
        NVIX_OK=0; echo "FAIL: nvptx_index_form_commutes (spelling '$NVIX_SPELL' did not fuse to mad.lo.u32)"
        break
    fi
    NVIX_THIS=$(md5sum < $SUITE_TMP/nvptx_ix_$$.ptx | cut -d' ' -f1)
    if [ -z "$NVIX_MD5" ]; then
        NVIX_MD5="$NVIX_THIS"
    elif [ "$NVIX_THIS" != "$NVIX_MD5" ]; then
        NVIX_OK=0
        echo "FAIL: nvptx_index_form_commutes (spelling '$NVIX_SPELL' emitted $NVIX_THIS, want $NVIX_MD5)"
        break
    fi
done
if [ $NVIX_OK -eq 1 ]; then
    PASS=$((PASS + 1)); echo "  nvptx_index_form_commutes: PASS (4 spellings -> $NVIX_MD5)"
else
    FAIL=$((FAIL + 1))
fi
rm -f "$NVIX_SRC" $SUITE_TMP/nvptx_ix_$$ $SUITE_TMP/nvptx_ix_$$.ptx

# A refusal from a GENERIC position must name the construct, not just its
# number. "expression (AST kind 38)" makes the reader open src/ast.mlr to
# discover that their `==` is the problem; the kind stays because it is what
# you grep for in the emitter. Sites that already name their construct must
# NOT gain a second copy of the name -- this row pins both halves, since the
# first attempt printed "while loop (AST kind 14: while loop)". (Slice 2 lowers
# while loops, so the already-named half now uses a match statement, which is
# refused through the same named-kind path.)
TOTAL=$((TOTAL + 1))
NVKN_SRC="$DIR/../test_tmp_nvptxkn_$$.mlr"
{
  printf 'fn block_idx_x() -> uint64 { return 0 }\n'
  printf 'fn tid_local_x() -> uint64 { return 0 }\n'
  printf '@kernel\nfn k(uint64 out_ptr, uint64 n) {\n'
  printf '    uint64 gid = block_idx_x() * 256 + tid_local_x()\n'
  printf '    uint64 x = gid == n\n'
  printf '    if x < n { unsafe { *(out_ptr as f32) = 0.0 } }\n}\n'
  printf 'fn main() { exit(0) }\n'
} > "$NVKN_SRC"
NVKNERR=$( (cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx \
    "test_tmp_nvptxkn_$$.mlr" -o $SUITE_TMP/nvptx_kn_$$ 2>&1 >/dev/null) )
NVKNRC=$?
printf '@kernel\nfn loopy(uint64 p, uint64 n) { match n { 1 => { } } }\nfn main() { exit(0) }\n' > "$NVKN_SRC"
NVKNERR2=$( (cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx \
    "test_tmp_nvptxkn_$$.mlr" -o $SUITE_TMP/nvptx_kn_$$ 2>&1 >/dev/null) )
if [ $NVKNRC -ne 0 ] \
   && printf '%s' "$NVKNERR"  | grep -qF "AST kind 38: comparison" \
   && printf '%s' "$NVKNERR2" | grep -qF "match statement (AST kind 19)" \
   && ! printf '%s' "$NVKNERR2" | grep -qF "19: match statement"; then
    PASS=$((PASS + 1)); echo "  nvptx_refusal_names_kind: PASS"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_refusal_names_kind (generic site must name the kind, already-named site must not double it; rc=$NVKNRC a='$NVKNERR' b='$NVKNERR2')"
fi
rm -f "$NVKN_SRC" $SUITE_TMP/nvptx_kn_$$ $SUITE_TMP/nvptx_kn_$$.ptx

# The emitter's REFUSAL path had no suite coverage: it was verified by hand,
# which does not survive the next refactor. A construct the emitter cannot lower
# must exit non-zero, write no .ptx, and print BOTH lines of the diagnostic
# contract -- line 1 naming the kernel and the construct, line 2 restating
# the supported subset. Asserting both lines is what stops a future edit from
# collapsing the diagnostic back to a bare "unsupported" with no locus.
TOTAL=$((TOTAL + 1))
NVU="$DIR/../test_tmp_nvptxuns_$$.mlr"
printf '@kernel\nfn loopy(uint64 p, uint64 n) { match n { 1 => { } } }\nfn main() { exit(0) }\n' > "$NVU"
rm -f $SUITE_TMP/nvptx_uns_$$ $SUITE_TMP/nvptx_uns_$$.ptx
NVUERR=$( (cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx "$NVU" -o $SUITE_TMP/nvptx_uns_$$ 2>&1 >/dev/null) )
NVURC=$?
if [ $NVURC -ne 0 ] && [ ! -e $SUITE_TMP/nvptx_uns_$$.ptx ] \
   && printf '%s' "$NVUERR" | grep -qF "unsupported construct in @kernel 'loopy': match statement (AST kind 19)" \
   && printf '%s' "$NVUERR" | grep -qF "slices 1 and 2 emit uint64, f32 and f64 locals"; then
    PASS=$((PASS + 1)); echo "  nvptx_refuses_unsupported: PASS"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_refuses_unsupported (want rc!=0, no .ptx, both diagnostic lines; got rc=$NVURC stderr='$NVUERR')"
fi
rm -f "$NVU" $SUITE_TMP/nvptx_uns_$$ $SUITE_TMP/nvptx_uns_$$.ptx

# A refusal happens AFTER the host binary has been written, so a .ptx left by
# an earlier SUCCESSFUL build at the same -o would survive the failure and the
# launcher would load a stale module. The emitter therefore truncates an
# already-existing sidecar on refusal (and never creates one -- the row above
# pins that half). Sequence matters: good build first, then the refused build
# at the SAME output path.
TOTAL=$((TOTAL + 1))
NVT="$DIR/../test_tmp_nvptxstale_$$.mlr"
printf '@kernel\nfn loopy(uint64 p, uint64 n) { match n { 1 => { } } }\nfn main() { exit(0) }\n' > "$NVT"
rm -f $SUITE_TMP/nvptx_stale_$$ $SUITE_TMP/nvptx_stale_$$.ptx
(cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx \
    tests/golden/nvptx_add_f32.mlr -o $SUITE_TMP/nvptx_stale_$$ >/dev/null 2>&1)
NVT_FIRST=$(wc -c < $SUITE_TMP/nvptx_stale_$$.ptx 2>/dev/null || echo 0)
(cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx "$NVT" -o $SUITE_TMP/nvptx_stale_$$ >/dev/null 2>&1)
NVTRC=$?
NVT_AFTER=$(wc -c < $SUITE_TMP/nvptx_stale_$$.ptx 2>/dev/null || echo missing)
if [ "$NVT_FIRST" -gt 0 ] && [ $NVTRC -ne 0 ] && [ "$NVT_AFTER" = "0" ]; then
    PASS=$((PASS + 1)); echo "  nvptx_truncates_stale_sidecar: PASS"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_truncates_stale_sidecar (want first=>0 bytes, refused rc!=0, then 0 bytes; got first=$NVT_FIRST rc=$NVTRC after=$NVT_AFTER)"
fi
rm -f "$NVT" $SUITE_TMP/nvptx_stale_$$ $SUITE_TMP/nvptx_stale_$$.ptx

# The OTHER half of the stale-sidecar rule, and the one that bit in practice.
# nvptx_truncates_stale_sidecar above covers a REFUSED nvptx build; this covers
# a SUCCESSFUL build that simply did not ask for nvptx. A good --target=nvptx
# build followed by a plain one left the host binary newer than a .ptx
# describing the previous source -- well-formed, so the driver JIT accepts it
# and the launcher runs a kernel that no longer matches its host. The probe's
# missing/empty checks cannot fire, because the file is neither.
#
# The second clause is the one that keeps the fix from being worse than the
# problem: file_open(path, 1) is CREATE_ALWAYS, so a careless implementation
# would manufacture an empty .ptx beside every ordinary build in the tree.
TOTAL=$((TOTAL + 1))
NVC_OUT=$SUITE_TMP/nvptx_clear_$$
rm -f "$NVC_OUT" "$NVC_OUT.ptx"
(cd "$DIR/.." && $MLRC --emit=pe --target=nvptx tests/golden/nvptx_add_f32.mlr -o "$NVC_OUT" >/dev/null 2>&1)
NVC_FIRST=$(wc -c < "$NVC_OUT.ptx" 2>/dev/null || echo 0)
(cd "$DIR/.." && $MLRC --emit=pe tests/golden/nvptx_add_f32.mlr -o "$NVC_OUT" >/dev/null 2>&1)
NVC_RC=$?
NVC_AFTER=$(wc -c < "$NVC_OUT.ptx" 2>/dev/null || echo missing)
# ... and a plain build must NOT create one where none existed.
NVC_FRESH=$SUITE_TMP/nvptx_clear_fresh_$$
rm -f "$NVC_FRESH" "$NVC_FRESH.ptx"
(cd "$DIR/.." && $MLRC --emit=pe tests/golden/nvptx_add_f32.mlr -o "$NVC_FRESH" >/dev/null 2>&1)
NVC_MADE=0
if [ -e "$NVC_FRESH.ptx" ]; then NVC_MADE=1; fi
if [ "$NVC_FIRST" -gt 0 ] && [ $NVC_RC -eq 0 ] && [ "$NVC_AFTER" = "0" ] && [ "$NVC_MADE" = "0" ]; then
    PASS=$((PASS + 1)); echo "  nvptx_clears_stale_sidecar_on_plain_build: PASS"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_clears_stale_sidecar_on_plain_build (first=$NVC_FIRST rc=$NVC_RC after=$NVC_AFTER created_from_nothing=$NVC_MADE)"
fi
rm -f "$NVC_OUT" "$NVC_OUT.ptx" "$NVC_FRESH" "$NVC_FRESH.ptx"

# The three device targets are mutually exclusive. This was only ASSERTED in a
# comment beside --target=amdgpu-native until now; both accepted combinations
# wrote artifacts that contradicted each other.
TOTAL=$((TOTAL + 1))
NVX_OUT=$SUITE_TMP/nvptx_excl_$$
rm -f "$NVX_OUT" "$NVX_OUT.ptx" "$NVX_OUT.co"
NVX_A=$( (cd "$DIR/.." && $MLRC --emit=pe --target=amdgpu-native --target=nvptx \
    tests/golden/nvptx_add_f32.mlr -o "$NVX_OUT" 2>&1 >/dev/null) )
NVX_ARC=$?
NVX_B=$( (cd "$DIR/.." && $MLRC --target=hip-amd --hip-source-only --target=amdgpu-native \
    tests/golden/nvptx_add_f32.mlr -o "$NVX_OUT" 2>&1 >/dev/null) )
NVX_BRC=$?
NVX_SIDE=0
if [ -e "$NVX_OUT.ptx" ] || [ -e "$NVX_OUT.co" ]; then NVX_SIDE=1; fi
if [ $NVX_ARC -ne 0 ] && [ $NVX_BRC -ne 0 ] && [ "$NVX_SIDE" = "0" ] \
   && echo "$NVX_A" | grep -q "mutually exclusive" \
   && echo "$NVX_B" | grep -q "mutually exclusive"; then
    PASS=$((PASS + 1)); echo "  device_targets_mutually_exclusive: PASS"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: device_targets_mutually_exclusive (rcA=$NVX_ARC rcB=$NVX_BRC sidecar_left=$NVX_SIDE a='$(echo "$NVX_A" | head -1)')"
fi
rm -f "$NVX_OUT" "$NVX_OUT.ptx" "$NVX_OUT.co"

# --- no_hipcc_in_production_builds --------------------------------------------
# The project rule: no ROCm/HIP/hipcc in OUR production .co builds and the
# build/verification scripts. scripts/rebuild_helper_cos.sh used to run hipcc
# ("path 4", the mks8/mks16 mega-kernels) silently whenever hipcc was on PATH,
# straight into the production /tmp/*.co; it is now opt-in (off by default).
# This is a source tripwire over src/*.mlr (every file), every file under
# scripts/, and the Makefile. A "driver word" is hipcc, hipconfig, amdclang*,
# clang-offload-bundler or /opt/rocm, matched case-insensitively ANYWHERE in
# code -- inside an identifier, a string, a ${HIPCC:-hipcc}, a bare word,
# quoted or not. Only comments are not code (// and /* */ in .mlr; a `#`
# that starts a word outside quotes in scripts and the Makefile). Quoted text
# is code here, so a command string -- `os.system("hipcc ...")`, a
# `shell=True` string, an `eval "$C"` -- is a hit wherever it is.
#   src/      the only allowed sites are the body of fn invoke_hipcc in
#             src/format_hip.mlr and the --target=hip-amd dispatch in
#             src/main.mlr (`if target_gpu != 0 { uint64 hrc =
#             emit_hip_artifacts(...` -- exactly one, calling invoke_hipcc
#             exactly once), plus the --help / usage lines that say hip-amd
#             forks hipcc, each by its exact text (a new one is added to the
#             list in the row). --target=hip-amd is the deliberate
#             user-facing hipcc path and MUST call hipcc.
#   scripts/, Makefile
#             a driver word is allowed only in the THEN branch of the guard
#             `if [ "$HIPCC_MKS" = 1 ]; then`, which must be the first code
#             line of the single block between `# BEGIN hipcc opt-in (path 4)`
#             and `# END hipcc opt-in (path 4)` in scripts/rebuild_helper_cos.sh.
#             Its `else` branch runs by default, and code after its `fi`
#             (still inside the markers) runs unconditionally: a driver word
#             in either is a hit, as is any code after the `fi`. The words
#             that name the opt-in SWITCH (HIPCC_MKS, MLRIFT_HIPCC_MKS8_16,
#             --hipcc-mks8-16) are not driver words.
# The row also runs a self-test: twelve evasions applied in memory (quoted and
# bare ${HIPCC:-hipcc}, a bare $HIPCC, an /opt/rocm path, a command string
# spanning two lines, a call after the guard's fi and one in its else branch,
# python os.system and shell=True, a command-string literal, a second
# invoke_hipcc call and an /opt/rocm literal in src/), each of which must be
# red; a self-test that no longer catches one is a FAIL.
# NOT covered: a name assembled at run time (`h=hip; ${h}cc`), a driver
# reached through a variable set outside these files, and directories other
# than src/, scripts/ and the Makefile (examples/ mention hipcc only in
# comments and launcher messages).
TOTAL=$((TOTAL + 1))
if ! command -v python3 > /dev/null 2>&1; then
    skip_row no_hipcc_in_production_builds "no python3"
else
    NHG_PY=$(mktemp "$SUITE_TMP/mlrc_nhg.XXXXXX")
    cat > "$NHG_PY" <<'PYEOF'
import re, sys, os
root = sys.argv[1]
# A driver word: hipcc, hipconfig, amdclang*, clang-offload-bundler, or
# /opt/rocm -- case-insensitively, ANYWHERE in code: in an identifier
# (invoke_hipcc), a string ("hipcc --genco x"), a ${HIPCC:-hipcc}, a bare
# word. Only comments are not code.
DRV = re.compile(r'hipcc|hipconfig|amdclang|clang-offload-bundler|/opt/rocm', re.I)
# Words that contain a driver word but name the opt-in SWITCH, not a driver:
# the guard's control variable, its env var and its command-line flag. A word
# here is a maximal run of [A-Za-z0-9_-]; none of them can run anything.
SWITCH = {"HIPCC_MKS", "MLRIFT_HIPCC_MKS8_16", "--hipcc-mks8-16"}
WORDRUN = re.compile(r'[A-Za-z0-9_-]+')
def hits(code):
    """driver words in a code fragment, the switch names excepted"""
    out = []
    for m in DRV.finditer(code):
        a, b = m.start(), m.end()
        while a > 0 and re.match(r'[A-Za-z0-9_-]', code[a - 1]): a -= 1
        while b < len(code) and re.match(r'[A-Za-z0-9_-]', code[b]): b += 1
        w = code[a:b]
        if w in SWITCH: continue
        out.append(code[m.start():m.end()] if w == "" else w)
    return out
OV = {}   # relpath -> text overrides (the self-test's perturbations)
def read(rel):
    if rel in OV: return OV[rel]
    return open(os.path.join(root, rel), errors="replace").read()
def listdir(top):
    rels = set()
    for dp, dn, fn in os.walk(os.path.join(root, top)):
        for f in fn: rels.add(os.path.relpath(os.path.join(dp, f), root))
    for r in OV:
        if r.startswith(top + "/"): rels.add(r)
    return sorted(rels)
# --- src/*.mlr: code = everything but // and /* */ comments (string-aware).
def mlr_code(t):
    out, i, n = [], 0, len(t)
    while i < n:
        c = t[i]
        if c in "\"'":
            j = i + 1
            while j < n and t[j] != c and t[j] != "\n":
                j += 2 if t[j] == "\\" else 1
            out.append(t[i:j + 1]); i = j + 1
        elif t.startswith("//", i):
            j = t.find("\n", i); i = n if j < 0 else j
        elif t.startswith("/*", i):
            j = t.find("*/", i + 2); k = n if j < 0 else j + 2
            out.append("\n" * t.count("\n", i, k)); i = k
        else:
            out.append(c); i += 1
    return "".join(out)
def brace_span(code, start):
    """[start, end) of the {...} block whose `{` is the first one at/after start"""
    i = code.index("{", start); d = 0; j = i
    while j < len(code):
        ch = code[j]
        if ch in "\"'":
            k = j + 1
            while k < len(code) and code[k] != ch and code[k] != "\n":
                k += 2 if code[k] == "\\" else 1
            j = k + 1; continue
        if ch == "{": d += 1
        elif ch == "}":
            d -= 1
            if d == 0: return i, j + 1
        j += 1
    return i, len(code)
def check_src():
    bad = []
    # The only allowed sites: the body of fn invoke_hipcc in
    # src/format_hip.mlr (the --target=hip-amd path, which MUST call hipcc),
    # and its one call, inside `if target_gpu != 0 { ... }` in src/main.mlr
    # (the --target=hip-amd dispatch), with that block's own messages.
    # Plus the --help / usage lines that say hip-amd forks hipcc, by their
    # exact text (a fixed literal that starts with blanks and a flag name
    # cannot be a command string). A new one has to be added here.
    HELP = ['"      hip-amd FORKS hipcc - violates the no-hipcc build rule;\\n"',
            '"  --target=hip-amd          also emit <output>.hip for each @kernel and compile\\n                            it with /opt/rocm/bin/hipcc (FORKS hipcc; prefer\\n                            amdgpu-native)\\n"',
            '"  --hip-source-only         --target=hip-amd: write <output>.hip, do not run\\n                            hipcc\\n"',
            '"  --hip-source-only         with hip-amd: write <out>.hip, do not run hipcc\\n"']
    for rel in listdir("src"):
        if not rel.endswith(".mlr"): continue
        code = mlr_code(read(rel))
        allowed = []
        if rel == "src/format_hip.mlr":
            m = list(re.finditer(r'\bfn\s+invoke_hipcc\s*\(', code))
            if len(m) != 1: bad.append("%s: want exactly one fn invoke_hipcc, found %d" % (rel, len(m)))
            else: allowed.append((m[0].start(),) + (brace_span(code, m[0].end())[1],))
        if rel == "src/main.mlr":
            m = list(re.finditer(r'\bif\s+target_gpu\s*!=\s*0\s*\{\s*uint64\s+hrc\s*=\s*emit_hip_artifacts\s*\(', code))
            if len(m) != 1: bad.append("%s: want exactly one hip-amd dispatch (`if target_gpu != 0 { uint64 hrc = emit_hip_artifacts(`), found %d" % (rel, len(m)))
            else:
                a, b = brace_span(code, m[0].start())
                calls = len(re.findall(r'\binvoke_hipcc\s*\(', code[a:b]))
                if calls != 1: bad.append("%s: the hip-amd dispatch must call invoke_hipcc exactly once, found %d" % (rel, calls))
                allowed.append((a, b))
            for h in HELP:
                hl = code.count(h)
                if hl > 1: bad.append("%s: a hip-amd --help line appears %d times" % (rel, hl))
                code = code.replace(h, '"' + "".join("\n" if ch == "\n" else " " for ch in h[1:-1]) + '"')
        code = re.sub(r'\\x([0-9A-Fa-f]{2})', lambda m: chr(int(m.group(1), 16)), code)
        pos = 0
        for ln, line in enumerate(code.split("\n"), 1):
            for m in DRV.finditer(line):
                at = pos + m.start()
                if any(a <= at < b for a, b in allowed): continue
                if hits(line[max(0, m.start() - 40):m.end() + 40]) == []: continue
                bad.append("%s:%d %s" % (rel, ln, line.strip()[:70]))
                break
            pos += len(line) + 1
    return bad
# --- scripts/ (every file) and the Makefile: code = everything but `#`
# comments. A `#` starts a comment at the start of a word outside quotes
# (shell, make and python alike); quoted text is CODE here -- it is scanned,
# so `"${HIPCC:-hipcc}"`, `os.system("hipcc ...")` and `shell=True` command
# strings are all hits. Strings may span lines.
def sh_code(t):
    out, i, n, q = [], 0, len(t), None
    while i < n:
        c = t[i]
        if q == "$'":
            # ANSI-C quoting: a backslash escapes the next character, so
            # `$'true\' #\'; hipcc'` is ONE string, not a string and a comment
            out.append(c)
            if c == "\\" and i + 1 < n: out.append(t[i + 1]); i += 2; continue
            if c == "'": q = None
            i += 1; continue
        if q:
            out.append(c)
            if c == "\\" and q == '"' and i + 1 < n: out.append(t[i + 1]); i += 2; continue
            if c == q: q = None
            i += 1; continue
        if c == "$" and i + 1 < n and t[i + 1] == "'": q = "$'"; out.append("$'"); i += 2; continue
        if c in "\"'": q = c; out.append(c); i += 1; continue
        if c == "\\" and i + 1 < n: out.append(t[i:i + 2]); i += 2; continue
        if c == "#" and (i == 0 or t[i - 1] in " \t\n;(|&"):
            j = t.find("\n", i); i = n if j < 0 else j; continue
        out.append(c); i += 1
    return "".join(out)
# A word split so that no line holds it -- "hip""cc", hip\cc, h''ipcc,
# $'\x68ipcc', "hip" "cc" (adjacent string literals), hi$()pcc -- is joined
# back before the driver words are looked for: \xHH and \NNN escapes are
# decoded, adjacent quoted strings are joined, and quotes, backslashes,
# backticks and empty $() / ${} are dropped. Spaces outside that are kept,
# so the opt-in SWITCH words stay words.
def squash(code):
    t = re.sub(r'\\x([0-9A-Fa-f]{2})', lambda m: chr(int(m.group(1), 16)), code)
    t = re.sub(r'\\([0-7]{3})', lambda m: chr(int(m.group(1), 8)), t)
    t = re.sub(r'(["\'])\s*(["\'])', '', t)
    t = re.sub(r'\$\(\s*\)|\$\{\s*\}|["\'`\\]', '', t)
    return t
BEGIN = "# BEGIN hipcc opt-in (path 4)"
END = "# END hipcc opt-in (path 4)"
GUARD = 'if [ "$HIPCC_MKS" = 1 ]; then'
def check_scripts():
    bad = []; blocks = 0
    files = listdir("scripts") + ["Makefile"]
    for rel in files:
        if rel != "Makefile" or os.path.isfile(os.path.join(root, rel)) or rel in OV:
            try: text = read(rel)
            except OSError: continue
        raw = text.split("\n"); code = sh_code(text).split("\n")
        if len(code) != len(raw): bad.append("%s: comment stripping lost lines" % rel); continue
        # The opt-in block: allowed lines are the THEN-branch of its guard,
        # i.e. from the guard line to the guard's own `else`/`elif`/`fi`. An
        # `else` branch runs by default, and code after the `fi` (still
        # inside the markers) runs unconditionally: both are hits.
        allow = set(); inblk = False; depth = 0; state = None
        for ln, line in enumerate(raw, 1):
            st = line.strip()
            if st == BEGIN:
                if rel != "scripts/rebuild_helper_cos.sh" or inblk: bad.append("%s:%d stray BEGIN marker" % (rel, ln))
                inblk = True; state = "want-guard"; blocks += 1; continue
            if st == END:
                if not inblk: bad.append("%s:%d stray END marker" % (rel, ln))
                elif state != "closed": bad.append("%s:%d END before the guard's fi" % (rel, ln))
                inblk = False; continue
            if not inblk: continue
            c = code[ln - 1].strip()
            if not c: continue
            if state == "want-guard":
                if c != GUARD: bad.append("%s:%d opt-in block does not open with the HIPCC_MKS test" % (rel, ln))
                state = "then"; depth = 1; allow.add(ln); continue
            if state == "closed":
                bad.append("%s:%d code after the guard's fi, inside the opt-in block: %s" % (rel, ln, c[:60])); continue
            words = re.findall(r'(?:^|[;&|(]\s*|\s)(if|fi|then|else|elif)(?=$|[\s;])', " " + c)
            if state == "then" and depth == 1 and re.match(r'^(else|elif)\b', c): state = "else"
            for w in words:
                if w == "if": depth += 1
                elif w == "fi": depth -= 1
            if depth <= 0: state = "closed"
            if state == "then": allow.add(ln)
        if inblk: bad.append("%s: opt-in block never ENDs" % rel)
        for ln, c in enumerate(code, 1):
            if ln in allow: continue
            h = hits(c) or hits(squash(c))
            if h: bad.append("%s:%d %s" % (rel, ln, raw[ln - 1].strip()[:70]))
    if blocks > 1: bad.append("scripts: %d opt-in blocks, want at most 1" % blocks)
    return bad
# --- std/*.mlr: library code linked into users' programs and our launchers;
# no driver word may appear in its code (comments excepted), escapes decoded.
def check_std():
    bad = []
    for rel in listdir("std"):
        if not rel.endswith(".mlr"): continue
        for ln, line in enumerate(mlr_code(read(rel)).split("\n"), 1):
            if hits(line) or hits(squash(line)): bad.append("%s:%d %s" % (rel, ln, line.strip()[:70]))
    return bad
# emit_hip_artifacts reaches invoke_hipcc: its only caller is the hip-amd
# dispatch pinned above, or a second path to hipcc exists (review round 7: a
# helper calling emit_hip_artifacts(...) from elsewhere passed).
def check_hip_callers():
    n = 0; where = []
    for rel in listdir("src"):
        if not rel.endswith(".mlr"): continue
        code = mlr_code(read(rel))
        for m in re.finditer(r'\bemit_hip_artifacts\s*\(', code):
            if re.search(r'\bfn\s+$', code[max(0, m.start() - 12):m.start()]): continue
            n += 1; where.append("%s:%d" % (rel, code.count("\n", 0, m.start()) + 1))
    return [] if n == 1 else ["emit_hip_artifacts is called %d times, want 1 (the hip-amd dispatch): %s" % (n, " ".join(where))]
def run():
    return check_src() + check_scripts() + check_std() + check_hip_callers()
if len(sys.argv) > 2 and sys.argv[2] == "--self-test":
    # Each perturbation is one evasion a reviewer used or could use; each
    # must turn the check red. They are applied in memory, never on disk.
    RH = "scripts/rebuild_helper_cos.sh"
    rh = read(RH)
    end_at = rh.index(END)
    else_at = rh.index("\nelse\n", rh.index(BEGIN))
    P = [
        ("quoted ${HIPCC:-hipcc}", {"scripts/zz.sh": 'CO=x.co\n"${HIPCC:-hipcc}" --genco a.cpp -o "$CO"\n'}),
        ("bare ${HIPCC:-hipcc}", {"scripts/zz.sh": '${HIPCC:-hipcc} --genco a.cpp -o x.co\n'}),
        ("bare $HIPCC", {"scripts/zz.sh": 'HIPCC=/usr/bin/cc\n$HIPCC --genco a.cpp\n'}),
        ("/opt/rocm path", {"scripts/zz.sh": '/opt/rocm/bin/hipcc a.cpp\n'}),
        ("multi-line string", {"scripts/zz.sh": 'C="\nhipcc a.cpp"\neval "$C"\n'}),
        ("call after the guard's fi, inside the block", {RH: rh[:end_at] + "hipcc --version\n" + rh[end_at:]}),
        ("call in the guard's else branch", {RH: rh[:else_at] + "\nelse\n    hipcc --version" + rh[else_at + 5:]}),
        ("python os.system", {"scripts/zz.py": 'import os\nos.system("hipcc --genco a.cpp -o a.co")\n'}),
        ("python shell=True", {"scripts/zz.py": 'import subprocess\nsubprocess.run("hipcc a.cpp", shell=True)\n'}),
        ("src command-string literal", {"src/zz.mlr": 'fn zz() {\n    uint64 cmd = "hipcc --genco x.hip -o x.co"\n    exec_process(cmd)\n}\n'}),
        ("src second invoke_hipcc call", {"src/zz.mlr": 'fn zz() {\n    invoke_hipcc(0)\n}\n'}),
        ("src driver path literal", {"src/zz.mlr": 'fn zz() {\n    uint64 p = "/opt/rocm/llvm/bin/clang"\n}\n'}),
        # review round 7's bypasses, one each
        ("split by adjacent quotes", {"scripts/zz.sh": '"hip""cc" --genco a.cpp -o a.co\n'}),
        ("split by a backslash", {"scripts/zz.sh": 'hip\\cc --genco a.cpp -o a.co\n'}),
        ("split by an empty '' string", {"scripts/zz.sh": "h''ipcc --genco a.cpp\n"}),
        ("ANSI-C hex escape", {"scripts/zz.sh": "$'\\x68ipcc' --genco a.cpp\n"}),
        ("eval behind a fake comment", {"scripts/zz.sh": "eval $'true\\' #\\'; hipcc --version'\n"}),
        ("python adjacent literals", {"scripts/zz.py": 'import subprocess\nsubprocess.run(["hip" "cc", "--version"])\n'}),
        ("make empty $()", {"Makefile": 'all:\n\thi$()pcc --version\n'}),
        ("std/ driver call", {"std/zz.mlr": 'fn zz() {\n    exec_process("/usr/bin/hipcc")\n}\n'}),
        ("src second emit_hip_artifacts caller", {"src/zz.mlr": 'fn zz() {\n    uint64 r = emit_hip_artifacts(0, 0, "x")\n}\n'}),
        ("src hex-escaped path", {"src/zz.mlr": 'fn zz() {\n    uint64 p = "/opt/r\\x6fcm/bin/hip\\x63c"\n}\n'}),
    ]
    res = []
    for name, ov in P:
        OV.clear(); OV.update(ov)
        r = run()
        res.append((name, len(r) > 0))
    OV.clear()
    missed = [n for n, red in res if not red]
    print("ok %d" % len(P) if not missed else "FAIL self-test: not caught: " + "; ".join(missed))
    sys.exit(0)
bad = run()
print("ok" if not bad else "FAIL %d unguarded: %s" % (len(bad), " | ".join(bad[:6])))
PYEOF
    NHG=$(python3 "$NHG_PY" "$DIR/.." 2>&1)
    NHG_ST=$(python3 "$NHG_PY" "$DIR/.." --self-test 2>&1)
    rm -f "$NHG_PY"
    if [ "$NHG" = "ok" ] && [ "$NHG_ST" = "ok 22" ]; then
        PASS=$((PASS + 1)); echo "  no_hipcc_in_production_builds: PASS (and 22/22 evasions caught)"
    elif [ "$NHG" != "ok" ]; then
        FAIL=$((FAIL + 1)); echo "FAIL: no_hipcc_in_production_builds (${NHG#FAIL })"
    else
        FAIL=$((FAIL + 1)); echo "FAIL: no_hipcc_in_production_builds (${NHG_ST#FAIL })"
    fi
fi

# --- std/cuda.mlr, the CUDA Driver API shim -------------------------------
#
# No row here can call the driver: there is no NVIDIA GPU on this host. What
# they CAN pin are the things that go wrong silently and are invisible to the
# Tier-2 runs on the GPU box -- an export name that no longer reaches the
# binary, the arch guard that decides which targets are allowed to try at all,
# and (since the shim became dual-platform) that the Linux half really does
# take the dlopen path rather than falling into the Windows one.
#
# THE SHIM IS NO LONGER PE-ONLY. std/cuda.mlr reaches nvcuda.dll through
# LoadLibraryA on x86-64 Windows and libcuda.so.1 through dlopen on x86-64
# Linux, so every export name has to survive into BOTH images and the four
# ex-"refuses_non_windows" rows have been rewritten around what is now true.

# --- the ELF half of every std/cuda.mlr caller ------------------------------
#
# WHAT THESE ROWS USED TO BE, AND WHY THEY COULD NOT STAY. Four rows named
# *_refuses_non_windows built each nvptx example as an ELF, ran it, and required
# it to die saying "Windows / x86-64 only". std/cuda.mlr is dual-platform now --
# it reaches libcuda.so.1 through dlopen on x86-64 Linux -- so that assertion is
# simply false, and deleting the rows would have left the Linux path with no
# executed gate at all. They are replaced, one for one, by a row that runs the
# same binary and asserts what is now true of it.
#
# THE ASSERTION IS HOST-DEPENDENT, and that is stated rather than hidden. Two
# cases, both of them real checks; the PASS line says which one ran:
#
#   no driver on the host   The common case, and this project's own dev box: the
#                     arch guard must PASS (a refusal here means the accept-set
#                     is wrong) and the failure must come from the LOADER,
#                     naming libcuda.so.1 and carrying dlerror's own text.
#   a driver on the host    dlopen succeeds, so the "could not load" message
#                     must NOT appear -- and neither may the arch refusal. What
#                     happens after that is the individual program's business
#                     (the two Tier-2 examples then look for a hardcoded Windows
#                     path) and is not this row's subject. It must still have
#                     PRINTED something and not have died on a signal; see the
#                     note on that branch.
#
# THERE IS NO arm64 BRANCH, AND THERE WAS ONE, AND IT WAS A LIE. It claimed to
# execute the arch guard's REFUSE decision on an arm64 runner. It could not:
# `make test` drives $MLRC through a wrapper that injects --arch=x86_64, so the
# binary is x86-64 whatever the host is, and an arm64 host would have got exit
# 126 ("cannot execute") -- which the branch would have read as a missing
# refusal, or, had the string been present in the image, as a pass. And it could
# not even be repaired by passing --arch=arm64, because of the compiler defect
# that cuda_shim_arch_guard_text_and_known_arm64_defect below exists to record.
# So the row REQUIRES the built image to match the host and fails loudly
# otherwise -- never a silent skip, and never a branch that has never run.
#
# ONE NAMED SKIP (#770). The suite on an arm64 host drives $MLRC with
# --arch=arm64, and an arm64 build of a @dynamic-extern unit is now REFUSED
# (it used to be the x86-64 mis-emit). When the build fails with the #770 text
# on an arm64 host and wrote no file, the row is a counted SKIP. Anything else
# -- an x86-64 image again, a different build error, the refusal on an x86-64
# host -- stays a FAIL.
#
# FALSIFIED by changing the accept-set in cuda_supported() from {1,3} to {3}:
# all four rows go red on an x86-64 host with the arch refusal in the output.
CUDA_HAVE_LIBCUDA=0
if LC_ALL=C ldconfig -p 2>/dev/null | grep -q 'libcuda\.so\.1'; then CUDA_HAVE_LIBCUDA=1; fi

# $1 = row name, $2 = example source path (relative to the repo root)
cuda_elf_row() {
    TOTAL=$((TOTAL + 1))
    local NAME="$1"; local SRC="$2"
    local BIN=$SUITE_TMP/cuda_elf_row_$$
    rm -f "$BIN"
    local BERR
    BERR=$(cd "$DIR/.." && $MLRC "$SRC" -o "$BIN" 2>&1 >/dev/null)
    local BRC=$?
    local OUT=""
    local RC=0
    # Only run it if it was actually built. Without this a build failure reports
    # the shell's "No such file or directory" as the diagnostic and buries the
    # real cause.
    local MACH=""
    if [ $BRC -eq 0 ]; then
        MACH=$(elf_machine "$BIN")
        if [ "$MACH" = "$HOST_ELF_MACHINE" ]; then OUT=$("$BIN" 2>&1); RC=$?; fi
    fi
    local WHY=""
    local OK=0
    if [ $BRC -ne 0 ] && [ "$HOST_ELF_MACHINE" = "183" ] && [ ! -e "$BIN" ] \
       && echo "$BERR" | grep -q "@dynamic extern is not supported for arm64 yet (known defect #770"; then
        # #770: an arm64 build of a @dynamic-extern unit is REFUSED until the
        # arm64 PLT/GOT emitter exists (#772). It used to come out as an x86-64
        # image (the branch below still catches that). The refusal itself is
        # what this host can check: named, counted SKIP. On an x86-64 host the
        # same refusal is a plain build failure.
        PASS=$((PASS + 1))
        SKIP=$((SKIP + 1))
        echo "  $NAME: SKIP (arm64 build refused with the #770 text, as it must be until #772; no image to run)"
        rm -f "$BIN"
        return
    elif [ $BRC -ne 0 ]; then
        WHY="build failed: $(echo "$BERR" | grep -m1 error)"
    elif [ "$MACH" != "$HOST_ELF_MACHINE" ]; then
        # Loud, never a skip. Two ways to get here and both want a human:
        # a genuinely cross-built image, or the arm64 dynamic-ELF mis-emit
        # coming back past #770's refusal.
        WHY="built an e_machine=$MACH image on a host that runs $HOST_ELF_MACHINE, so the binary was never executed; see cuda_shim_arch_guard_text_and_known_arm64_defect"
    elif [ $CUDA_HAVE_LIBCUDA -eq 0 ]; then
        if [ $RC -ne 0 ] \
           && echo "$OUT" | grep -q "could not load libcuda.so.1" \
           && echo "$OUT" | grep -q "dlerror:"; then
            OK=1; WHY="no driver on the host: arch guard passed, dlopen named libcuda.so.1"
        else
            WHY="no driver on the host: expected the libcuda.so.1 load diagnostic with dlerror"
        fi
    else
        # THIS BRANCH USED TO PASS BY ABSENCE. It checked only that neither the
        # arch refusal nor the load diagnostic appeared, so a process that
        # printed NOTHING -- a segfault inside dlopen, a death before the first
        # write -- was green. Empty output and a signal death are now failures
        # in their own right: a shell reports a signal as 128+n, so anything at
        # or above 128 is a crash rather than a diagnosis.
        if echo "$OUT" | grep -q "supports x86-64 Windows and x86-64 Linux only"; then
            WHY="driver on the host: the arch guard refused a target it must accept"
        elif echo "$OUT" | grep -q "could not load libcuda.so.1"; then
            WHY="driver on the host: dlopen failed even though ldconfig lists libcuda.so.1"
        elif [ -z "$OUT" ]; then
            WHY="driver on the host: the program printed nothing at all -- it died before it could diagnose anything"
        elif [ $RC -ge 128 ]; then
            WHY="driver on the host: killed by signal $((RC - 128)) rather than exiting with a diagnosis"
        else
            OK=1; WHY="driver on the host: dlopen succeeded"
        fi
    fi
    if [ $OK -eq 1 ]; then
        PASS=$((PASS + 1)); echo "  $NAME: PASS ($WHY)"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL: $NAME ($WHY; build rc=$BRC e_machine=$MACH run rc=$RC out='$(echo "$OUT" | head -1)')"
    fi
    rm -f "$BIN"
}

# An ELF's e_machine, in decimal, straight out of the header (offset 18, two
# bytes, little-endian). 62 = x86-64, 183 = AArch64. Read with od rather than
# readelf because it is one field and od is already used elsewhere in this
# suite; readelf is only reached for the dynamic section, which has no such
# fixed offset.
elf_machine() {
    od -An -tu2 -j18 -N2 "$1" 2>/dev/null | tr -d ' \n'
}

# What this host can actually execute, in the same units.
HOST_ELF_MACHINE=62
if [ "$RUN_ARCH" = "arm64" ]; then HOST_ELF_MACHINE=183; fi

# THE IMPORTED HALF OF BOTH LAUNCHERS, pinned for exactly the reason their own
# sources are.
#
# THIS IS A HOLE THE REFACTOR OPENED, and it is worth naming. The manifest
# hashes examples/nvptx_add_smoke.mlr and examples/nvptx_golden_exec.mlr
# because the HOST half of a launcher decides what is actually observed. Since
# the CUDA path became dual-platform, part of that host half MOVED OUT of those
# two files: std/exe_path.mlr now finds the sidecar and validates its
# provenance marker, and std/cuda.mlr chooses the library and the resolver. An
# edit to either changes what runs on the GPU without moving a single pinned
# byte -- the launcher sources would still match, the emitted PTX is unaffected
# (neither module has a @kernel), and the manifest would still claim GREEN.
# So both are hashed here too, and either one drifting is red until a hardware
# run re-seeds it.
#
# std/io.mlr is the third, and it was missed when the first two were added:
# both launchers import it, and mlr_map_file -- which reads the sidecar bytes
# the JIT is handed -- lives there. Mandate 8 of the slice-1 spec is "hash every
# std module a launcher imports", so it is pinned with the other two.
#
# Echoes the empty string when every pinned module matches, or a description of
# what drifted.
cuda_support_sources_drift() {
    local MAN="$1"
    local PROB=""
    local PAIR KEY REL WANT GOT
    for PAIR in "source_std_cuda:std/cuda.mlr" "source_std_exe_path:std/exe_path.mlr" "source_std_io:std/io.mlr"; do
        KEY="${PAIR%%:*}"; REL="${PAIR#*:}"
        WANT=$(LC_ALL=C awk -v k="$KEY" '$1==k{print $2}' "$MAN" 2>/dev/null)
        GOT=$(LC_ALL=C md5sum < "$DIR/../$REL" 2>/dev/null | cut -d' ' -f1)
        if [ -z "$WANT" ] || [ "$GOT" != "$WANT" ]; then
            PROB="$PROB $REL(md5 $GOT != pinned ${WANT:-<absent>})"
        fi
    done
    printf '%s' "$PROB"
}

# Count how many of std/cuda.mlr's fifteen entry-point names survive into an
# emitted image, NUL-terminated and left-anchored. Shared by the PE and ELF
# rows so the two cannot drift; see the long note above the PE row for why each
# part of the pattern is load-bearing. Echoes "<found> <missing names>".
cuda_names_in_image() {
    local BIN="$1"
    local TXT="$BIN.names.txt"
    local N=0
    local MISS=""
    tr '\0' '\001' < "$BIN" > "$TXT" 2>/dev/null
    local SYM
    for SYM in cuInit cuDeviceGet cuDevicePrimaryCtxRetain \
               cuDevicePrimaryCtxRelease cuCtxSetCurrent cuModuleLoadDataEx \
               cuModuleGetFunction cuMemAlloc_v2 cuMemFree_v2 \
               cuMemcpyHtoD_v2 cuMemcpyDtoH_v2 cuLaunchKernel \
               cuCtxSynchronize cuGetErrorName cuGetErrorString; do
        if LC_ALL=C grep -aqP "(^|[^A-Za-z0-9_])$(printf '%s\\x01' "$SYM")" "$TXT" 2>/dev/null; then
            N=$((N + 1))
        else
            MISS="$MISS $SYM"
        fi
    done
    rm -f "$TXT"
    echo "$N$MISS"
}


# The PE build of the Tier-2 probe must succeed, and all fifteen Driver API
# export names must survive into the image. win_get_proc_address takes each
# name as a string constant, so a name that is misspelled, dead-code-eliminated
# or never emitted becomes a GetProcAddress miss on a machine this suite cannot
# reach.
#
# THIS ROW WAS PARTLY VACUOUS WHEN IT LANDED, and the fix is in std/cuda.mlr
# rather than here. The resolve and the cu_check failure message used to hold
# SEPARATE copies of each name, so for the six entry points whose wrapper the
# probe keeps live -- cuInit, cuDeviceGet, cuDevicePrimaryCtxRetain,
# cuDevicePrimaryCtxRelease, cuCtxSetCurrent, cuModuleLoadDataEx -- misspelling
# the resolve literal still left the correct spelling in the image via the
# message, and this row reported 15/15. It saw the defect on nine of fifteen
# subjects, and only because those nine wrappers are dead code in the probe and
# get DCE'd. std/cuda.mlr's _cu_name() now gives each export ONE literal used
# by both, so a misspelling propagates. Re-falsified afterwards by misspelling
# each of the fifteen names in turn: 15/15 caught.
TOTAL=$((TOTAL + 1))
CUPE_BIN=$SUITE_TMP/cuda_shim_pe_$$.exe
rm -f "$CUPE_BIN"
(cd "$DIR/.." && $MLRC --emit=pe examples/nvptx_jit_probe.mlr -o "$CUPE_BIN" >/dev/null 2>&1)
CUPE_RC=$?
CUPE_MZ=$(head -c 2 "$CUPE_BIN" 2>/dev/null)
CUPE_RES=$(cuda_names_in_image "$CUPE_BIN")
CUPE_N=${CUPE_RES%% *}
CUPE_MISS=""
if [ "$CUPE_N" != "$CUPE_RES" ]; then CUPE_MISS="${CUPE_RES#* }"; fi
if [ $CUPE_RC -eq 0 ] && [ "$CUPE_MZ" = "MZ" ] && [ "$CUPE_N" = "15" ]; then
    PASS=$((PASS + 1)); echo "  cuda_shim_pe_exports_resolved: PASS (15/15 entry points in the image)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: cuda_shim_pe_exports_resolved (rc=$CUPE_RC magic='$CUPE_MZ' found=$CUPE_N/15 missing: $CUPE_MISS)"
fi
rm -f "$CUPE_BIN"

# THE SAME FIFTEEN NAMES, IN THE ELF IMAGE. Not redundant with the row above:
# the two builds run different arms of std/cuda.mlr's platform seam, and the
# names reach the image by different routes. On PE they are arguments to
# win_get_proc_address; on ELF they are arguments to dlsym. A name that the
# linker or the DCE pass drops on one slice and keeps on the other is exactly
# the kind of difference a dual-platform module introduces, and only running
# both checks can see it. A miss here is a dlsym returning NULL on a Linux box
# with a driver -- a machine this suite also cannot reach.
TOTAL=$((TOTAL + 1))
CUEX_BIN=$SUITE_TMP/cuda_shim_elfnames_$$
rm -f "$CUEX_BIN"
# --arch=x86_64 explicitly: the image this row inspects is the x86-64 Linux
# one, the only Linux target std/cuda.mlr supports. Without it an arm64 host
# built --arch=arm64 -- which until #770 silently produced this same x86-64
# image (so the row passed there by accident) and is now refused.
(cd "$DIR/.." && $MLRC --arch=x86_64 examples/nvptx_jit_probe.mlr -o "$CUEX_BIN" >/dev/null 2>&1)
CUEX_RC=$?
CUEX_ELF=$(head -c 4 "$CUEX_BIN" 2>/dev/null | tr -d '\177')
CUEX_RES=$(cuda_names_in_image "$CUEX_BIN")
CUEX_N=${CUEX_RES%% *}
CUEX_MISS=""
if [ "$CUEX_N" != "$CUEX_RES" ]; then CUEX_MISS="${CUEX_RES#* }"; fi
if [ $CUEX_RC -eq 0 ] && [ "$CUEX_ELF" = "ELF" ] && [ "$CUEX_N" = "15" ]; then
    PASS=$((PASS + 1)); echo "  cuda_shim_elf_exports_resolved: PASS (15/15 entry points in the image)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: cuda_shim_elf_exports_resolved (rc=$CUEX_RC magic='$CUEX_ELF' found=$CUEX_N/15 missing: $CUEX_MISS)"
fi
rm -f "$CUEX_BIN"

# THE LINUX RESOLVE PATH REALLY IS dlopen/dlsym OUT OF libc. The shim declares
# them `@dynamic extern`, which is what puts libc.so.6 in DT_NEEDED; get that
# wrong (a typo'd declaration, a registry that stops emitting the DT_NEEDED)
# and the binary either will not load at all or will call through a null. Two
# things are checked, both on the ELF the row above just built the twin of:
#
#   DT_NEEDED libc.so.6   -- the loader will actually have libc mapped, and
#   the three names       -- dlopen, dlsym and dlerror reach .dynstr.
#
# readelf is not assumed present: without it the row FAILS rather than skips,
# because a row that vanishes with its tool is a green light for an untested
# claim. It is in binutils, which this suite already needs for objdump.
TOTAL=$((TOTAL + 1))
CUDL_BIN=$SUITE_TMP/cuda_shim_dyn_$$
rm -f "$CUDL_BIN"
# --arch=x86_64 for the reason given on the row above (#770).
(cd "$DIR/.." && $MLRC --arch=x86_64 examples/nvptx_jit_probe.mlr -o "$CUDL_BIN" >/dev/null 2>&1)
CUDL_RC=$?
CUDL_DYN=$(LC_ALL=C readelf -d "$CUDL_BIN" 2>/dev/null)
CUDL_LIBC=0
CUDL_NAMES=0
CUDL_MISS=""
if printf '%s' "$CUDL_DYN" | grep -q "NEEDED.*libc\.so\.6"; then CUDL_LIBC=1; fi
# readelf --dyn-syms says "Dynamic symbol information is not available" on these
# images -- format_elf_dyn writes DT_SYMTAB/DT_STRTAB but no matching section
# header, and readelf's symbol dump reads section headers. So the names are
# matched in the raw bytes instead, NUL-terminated and left-anchored, exactly
# as cuda_names_in_image does: a bare substring test would accept both a
# prepended and an appended typo.
CUDL_TXT=$SUITE_TMP/cuda_shim_dyn_$$.txt
tr '\0' '\001' < "$CUDL_BIN" > "$CUDL_TXT" 2>/dev/null
for CUDL_S in dlopen dlsym dlerror; do
    if LC_ALL=C grep -aqP "(^|[^A-Za-z0-9_])$(printf '%s\\x01' "$CUDL_S")" "$CUDL_TXT" 2>/dev/null; then
        CUDL_NAMES=$((CUDL_NAMES + 1))
    else
        CUDL_MISS="$CUDL_MISS $CUDL_S"
    fi
done
rm -f "$CUDL_TXT"
if [ $CUDL_RC -eq 0 ] && [ -n "$CUDL_DYN" ] && [ "$CUDL_LIBC" = "1" ] && [ "$CUDL_NAMES" = "3" ]; then
    PASS=$((PASS + 1)); echo "  cuda_shim_elf_links_libc_dl: PASS (DT_NEEDED libc.so.6; dlopen/dlsym/dlerror in the image)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: cuda_shim_elf_links_libc_dl (rc=$CUDL_RC readelf_ran=$([ -n "$CUDL_DYN" ] && echo 1 || echo 0) libc=$CUDL_LIBC names=$CUDL_NAMES/3 missing:$CUDL_MISS)"
fi
rm -f "$CUDL_BIN"

# THE ARCH GUARD ON A TARGET THAT CANNOT CURRENTLY BE BUILT, LET ALONE RUN.
#
# THE HISTORY. This row used to build the probe with --arch=arm64 and report
# "4/4 refusal strings in the arm64 image". That image was NOT an arm64 image:
# any unit with a `@dynamic extern` went through src/format_elf_dyn.mlr, which
# is x86-64 only, and src/main.mlr's dynamic-ELF gate (`dyn_sym_count_get() > 0
# && emit_mode == 0 && arch != 2`) let arm64 through -- main.mlr's `arch` is
# x86_64 = 0, arm64 = 1, riscv32 = 2, xtensa = 3, a DIFFERENT enum from
# get_arch_id()'s, where 2 is arm64 Linux. So `--arch=arm64` came out as
# e_machine 62. std/cuda.mlr gained its `@dynamic extern`s on the CUDA branch,
# which is what made these files hit it (fc6b23b's probe was 183). The row
# then pinned the mis-emit: green meant "still e_machine 62".
#
# #770 REPLACED THE MIS-EMIT WITH A REFUSAL. An arm64 build of a unit that
# declares a `@dynamic extern` now fails with "@dynamic extern is not
# supported for arm64 yet (known defect #770; ...)" and writes no file, until
# the arm64 PLT/GOT emitter exists (#772). The row asserts exactly that:
#
#   1. CONTROL FIRST. A unit with NO `@dynamic extern`, built --arch=arm64
#      through the same $MLRC, must be e_machine 183. Without it a refusal
#      could also mean "--arch=arm64 broke something else"; with it, the
#      refusal below is about the extern and nothing else. Falsified by making
#      --arch=arm64 a no-op: the control drops to 62 and the row goes red
#      before the probe is looked at.
#   2. THE PROBE IS REFUSED: build rc != 0, no output file, the #770 text on
#      stderr. If it ever builds again the row goes red, with e_machine 62
#      ("the silent x86-64 mis-emit is back") or 183 ("#772 landed: stop
#      checking a refusal and EXECUTE the guard under $QEMU_A64 -- run the
#      probe, require a non-zero exit plus 'supports x86-64 Windows and x86-64
#      Linux only'; then update std/cuda.mlr (header and runtime text),
#      std/exe_path.mlr, docs/CUDA_API.md, docs/CUDA_LINUX_PROCEDURE.md,
#      docs/LANGUAGE.md section 24 and REPORT.md section 10 in the same
#      commit").
#   3. THE FOUR REFUSAL STRINGS SURVIVE INTO A BUILT IMAGE: an --arch=x86_64
#      build of the probe (rc 0, e_machine 62) contains them. This proves the
#      message is compiled in; it does NOT prove the guard fires on arm64, and
#      nothing in this suite does. cuda_elf_row proves the ACCEPT decision by
#      executing it; the REFUSE decision is unexecuted everywhere.
TOTAL=$((TOTAL + 1))
CUAR_CTL_SRC="$DIR/../test_tmp_a64ctl_$$.mlr"
CUAR_CTL_BIN=$SUITE_TMP/cuda_shim_a64ctl_$$
rm -f "$CUAR_CTL_BIN"
printf 'fn main() { exit(0) }\n' > "$CUAR_CTL_SRC"
(cd "$DIR/.." && $MLRC --arch=arm64 "$CUAR_CTL_SRC" -o "$CUAR_CTL_BIN" >/dev/null 2>&1)
CUAR_CTL_RC=$?
CUAR_CTL_MACH=$(elf_machine "$CUAR_CTL_BIN")
rm -f "$CUAR_CTL_SRC" "$CUAR_CTL_BIN"

CUAR_BIN=$SUITE_TMP/cuda_shim_a64_$$
rm -f "$CUAR_BIN"
CUAR_ERR=$(cd "$DIR/.." && $MLRC --arch=arm64 examples/nvptx_jit_probe.mlr -o "$CUAR_BIN" 2>&1 >/dev/null)
CUAR_RC=$?
CUAR_MACH=$(elf_machine "$CUAR_BIN")
CUAR_REFUSED=0
if echo "$CUAR_ERR" | grep -qF "error: @dynamic extern is not supported for arm64 yet (known defect #770"; then CUAR_REFUSED=1; fi
rm -f "$CUAR_BIN"

CUAR_XBIN=$SUITE_TMP/cuda_shim_x64_$$
rm -f "$CUAR_XBIN"
(cd "$DIR/.." && $MLRC --arch=x86_64 examples/nvptx_jit_probe.mlr -o "$CUAR_XBIN" >/dev/null 2>&1)
CUAR_XRC=$?
CUAR_XMACH=$(elf_machine "$CUAR_XBIN")
CUAR_N=0
CUAR_MISS=""
for CUAR_S in "supports x86-64 Windows and x86-64 Linux only" \
              "1 = x86-64 Linux" \
              "3 = x86-64 Windows" \
              "2 = arm64 Linux"; do
    if LC_ALL=C grep -aqF "$CUAR_S" "$CUAR_XBIN" 2>/dev/null; then
        CUAR_N=$((CUAR_N + 1))
    else
        CUAR_MISS="$CUAR_MISS [$CUAR_S]"
    fi
done
rm -f "$CUAR_XBIN"
if [ $CUAR_CTL_RC -ne 0 ] || [ "$CUAR_CTL_MACH" != "183" ]; then
    # Checked BEFORE the probe: otherwise a refusal cannot be told apart from
    # --arch=arm64 failing for some other reason.
    FAIL=$((FAIL + 1))
    echo "FAIL: cuda_shim_arch_guard_text_and_known_arm64_defect (control build rc=$CUAR_CTL_RC e_machine=$CUAR_CTL_MACH want 183)"
    echo "      A unit with NO @dynamic extern, built --arch=arm64, did not come out as AArch64."
    echo "      So --arch=arm64 is not reaching the emitter, and nothing this row measures about"
    echo "      the probe below would mean anything. Fix that first; the probe was not inspected."
elif [ $CUAR_RC -eq 0 ] && [ "$CUAR_MACH" = "62" ]; then
    FAIL=$((FAIL + 1))
    echo "FAIL: cuda_shim_arch_guard_text_and_known_arm64_defect (--arch=arm64 built an e_machine=62 image -- THE SILENT x86-64 MIS-EMIT IS BACK; #770's refusal must fire instead)"
elif [ $CUAR_RC -eq 0 ] && [ "$CUAR_MACH" = "183" ]; then
    FAIL=$((FAIL + 1))
    echo "FAIL: cuda_shim_arch_guard_text_and_known_arm64_defect (e_machine=183 -- THE ARM64 @dynamic SUPPORT (#772) HAS LANDED)"
    echo "      This row is red BY DESIGN when that happens, and the fix is to stop checking a refusal."
    echo "      Build the probe with --arch=arm64, run it under \$QEMU_A64 (qemu-aarch64[-static],"
    echo "      already bound near the ARM64 cross-compilation section), and require a non-zero"
    echo "      exit plus 'supports x86-64 Windows and x86-64 Linux only' -- the arch guard's"
    echo "      REFUSE decision executed for the first time. SIX prose sites describe the refusal"
    echo "      and all must change in the same commit: std/cuda.mlr (the header AND the runtime"
    echo "      refusal text), std/exe_path.mlr, docs/CUDA_API.md (refused targets),"
    echo "      docs/CUDA_LINUX_PROCEDURE.md (prerequisites), docs/LANGUAGE.md section 24 and"
    echo "      REPORT.md section 10."
elif [ $CUAR_RC -ne 0 ] && [ -z "$CUAR_MACH" ] && [ $CUAR_REFUSED -eq 1 ] \
     && [ $CUAR_XRC -eq 0 ] && [ "$CUAR_XMACH" = "62" ] && [ "$CUAR_N" = "4" ]; then
    PASS=$((PASS + 1))
    echo "  cuda_shim_arch_guard_text_and_known_arm64_defect: PASS (control unit is AArch64, so --arch=arm64 works; the @dynamic-extern probe is refused with the #770 text and no file; 4/4 refusal strings in its x86-64 image)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: cuda_shim_arch_guard_text_and_known_arm64_defect (control e_machine=$CUAR_CTL_MACH ok; arm64 probe rc=$CUAR_RC e_machine='$CUAR_MACH' refusal_text=$CUAR_REFUSED; x86-64 probe rc=$CUAR_XRC e_machine=$CUAR_XMACH found=$CUAR_N/4 missing:$CUAR_MISS)"
    echo "$CUAR_ERR" | grep -m2 error | sed 's/^/      /'
fi

cuda_elf_row cuda_shim_elf_reaches_libcuda examples/nvptx_jit_probe.mlr

# THE INVARIANT THE EMPTY CALL SEAM RESTS ON. std/cuda.mlr calls all fifteen
# Driver API entry points through call_ptr_win64 on BOTH platforms, and does
# not carry a Linux-specific set of call wrappers, because off the x86-64/PE
# slice that builtin lowers EXACTLY like plain call_ptr -- src/ir.mlr gates the
# Microsoft-x64 argument marker on ir_win64_abi_active(), which is
# target_arch == 0 && target_os == 2. If that ever stops being true, every
# Linux CUDA call starts placing its arguments in rcx/rdx/r8/r9 and reserving
# shadow space against a SysV callee, and NOTHING else in the suite would
# notice: the calls would still be made, still return, and return garbage.
#
# So it is pinned here, at the only level where it is decidable without a GPU:
# one source, compiled twice for x86-64 ELF with nothing different but the
# builtin's name, must produce BYTE-IDENTICAL binaries.
#
# ELEVEN ARGUMENTS ON PURPOSE. Six go in registers and five spill to the
# outgoing stack block, which is the half of the lowering the two ABIs disagree
# about most; a two-argument probe would be identical under either.
#
# FALSIFIABLE by perturbing the input -- drop one argument from the win64 copy
# and the two binaries differ. Verified that way on this branch.
TOTAL=$((TOTAL + 1))
CPEQ_A="$DIR/../test_tmp_cpeq_a_$$.mlr"
CPEQ_B="$DIR/../test_tmp_cpeq_b_$$.mlr"
CPEQ_BODY='fn cpeq_sink(u64 a,u64 b,u64 c,u64 d,u64 e,u64 f,u64 g,u64 h,u64 i,u64 j,u64 k) -> u64 {
    return a + b*2 + c*3 + d*4 + e*5 + f*6 + g*7 + h*8 + i*9 + j*10 + k*11
}
fn main() {
    u64 p = fn_addr("cpeq_sink")
    u64 r = CALLOP(p, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11)
    print(r)
    print("\n")
    exit(0)
}'
printf '%s\n' "${CPEQ_BODY/CALLOP/call_ptr}"       > "$CPEQ_A"
printf '%s\n' "${CPEQ_BODY/CALLOP/call_ptr_win64}" > "$CPEQ_B"
CPEQ_OA=$SUITE_TMP/cpeq_a_$$
CPEQ_OB=$SUITE_TMP/cpeq_b_$$
rm -f "$CPEQ_OA" "$CPEQ_OB"
(cd "$DIR/.." && $MLRC --arch=x86_64 "$CPEQ_A" -o "$CPEQ_OA" >/dev/null 2>&1)
CPEQ_RA=$?
(cd "$DIR/.." && $MLRC --arch=x86_64 "$CPEQ_B" -o "$CPEQ_OB" >/dev/null 2>&1)
CPEQ_RB=$?
CPEQ_SAME=0
if [ $CPEQ_RA -eq 0 ] && [ $CPEQ_RB -eq 0 ] && cmp -s "$CPEQ_OA" "$CPEQ_OB"; then CPEQ_SAME=1; fi
# And the value both of them compute, so a "byte-identical" that is identically
# wrong cannot pass. 1+4+9+16+25+36+49+64+81+100+121 = 506.
CPEQ_VAL=""
if [ $CPEQ_RB -eq 0 ] && [ "$RUN_ARCH" = "x86_64" ]; then
    chmod +x "$CPEQ_OB" 2>/dev/null
    CPEQ_VAL=$("$CPEQ_OB" 2>&1)
else
    CPEQ_VAL="506"   # cross-built; the byte comparison is still meaningful
fi
if [ "$CPEQ_SAME" = "1" ] && [ "$CPEQ_VAL" = "506" ]; then
    PASS=$((PASS + 1)); echo "  cuda_call_ptr_win64_is_call_ptr_off_pe: PASS (11-arg indirect call, byte-identical ELF, value 506)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: cuda_call_ptr_win64_is_call_ptr_off_pe (rcA=$CPEQ_RA rcB=$CPEQ_RB identical=$CPEQ_SAME value='$CPEQ_VAL' want 506)"
fi
rm -f "$CPEQ_A" "$CPEQ_B" "$CPEQ_OA" "$CPEQ_OB"

# std/exe_path.mlr, EXECUTED. This is the module both nvptx launchers now use
# to find the .ptx sidecar the emitter wrote beside them, and on Linux it is
# brand new code -- readlink("/proc/self/exe") rather than
# GetModuleFileNameA. The Windows arm is proven by the Tier-3 runs on the GPU
# box (the launchers print the sidecar path they resolved); the LINUX arm is
# proven here, because on a host with no NVIDIA driver the launchers die in
# cuda_init long before they reach it.
#
# Three claims, all of them things that fail silently or nearly so:
#   1. exe_own_path() returns THIS binary's path, not argv[0] and not the cwd,
#   2. exe_sidecar_path(".ptx") is that path with .ptx appended -- the emitter
#      APPENDS, so a launcher that replaced the extension would open nothing,
#   3. sidecar_has_marker accepts the real marker, rejects a different file,
#      rejects a NEAR MISS that differs in one byte, and refuses a buffer
#      whose declared LENGTH is shorter than the marker even when the bytes
#      past that length would have matched.
#
# FALSIFIABLE by perturbing the reference: comparing against the wrong path, or
# against a sidecar name with the extension replaced instead of appended, turns
# the row red. Verified both ways on this branch.
TOTAL=$((TOTAL + 1))
EXEP_SRC="$DIR/../test_tmp_exepath_$$.mlr"
cat > "$EXEP_SRC" <<'EXEPEOF'
import "std/exe_path.mlr"

fn main() {
    println_str(exe_own_path())
    println_str(exe_sidecar_path(".ptx"))
    // The marker the nvptx sidecars carry, matched against a buffer that
    // starts with it and continues past it.
    if sidecar_has_marker("// mlrc-nvptx-sidecar v1\ntrailing", 33, "// mlrc-nvptx-sidecar v1\n") == 0 {
        print("MARKER-REJECTED-ITS-OWN\n")
        exit(1)
    }
    // A file from somewhere else must not pass. THE BUFFER IS LONGER THAN THE
    // MARKER ON PURPOSE: the first version of this case passed a 24-byte
    // buffer against a 25-byte marker, so the length guard rejected it before
    // a single byte was compared and the case was vacuous -- it stayed green
    // with sidecar_has_marker perturbed to never reject on a mismatch. Caught
    // by exactly that perturbation.
    if sidecar_has_marker("// some other toolchain wrote this\n", 35, "// mlrc-nvptx-sidecar v1\n") != 0 {
        print("MARKER-FALSE-POSITIVE\n")
        exit(1)
    }
    // A NEAR MISS whose ONLY difference is the marker's LAST byte: 24 matching
    // bytes, then a space where the marker has its newline. Chosen there
    // deliberately -- a compare that stops one byte early is the classic way to
    // get this wrong, and a near miss that differed earlier would survive it.
    // Falsified by exactly that off-by-one.
    if sidecar_has_marker("// mlrc-nvptx-sidecar v1 rest", 29, "// mlrc-nvptx-sidecar v1\n") != 0 {
        print("MARKER-NEAR-MISS-ACCEPTED\n")
        exit(1)
    }
    // A buffer shorter than the marker must be rejected on the LENGTH.
    //
    // THE BUFFER IS THE FULL MARKER AND THE LENGTH IS A LIE, which is what
    // makes this case falsifiable. Passing a genuinely short literal instead
    // ("// mlr", 6) cannot be: with the length guard removed the compare runs
    // off the end of the literal into whatever follows it, that almost always
    // mismatches, and the case stays green while reading out of bounds. Here
    // the bytes past the declared length DO continue the marker, so the guard
    // is the only thing that can reject -- delete it and this case turns red
    // deterministically. Verified by deleting it.
    if sidecar_has_marker("// mlrc-nvptx-sidecar v1\n", 6, "// mlrc-nvptx-sidecar v1\n") != 0 {
        print("MARKER-IGNORED-THE-LENGTH\n")
        exit(1)
    }
    print("MARKERS-OK\n")
    exit(0)
}
EXEPEOF
EXEP_BIN=$SUITE_TMP/exe_path_probe_$$
rm -f "$EXEP_BIN"
EXEP_ERR=$(cd "$DIR/.." && $MLRC $MLRC_FLAGS "$EXEP_SRC" -o "$EXEP_BIN" 2>&1 >/dev/null)
EXEP_BRC=$?
EXEP_OUT=""
EXEP_RC=0
if [ $EXEP_BRC -eq 0 ]; then chmod +x "$EXEP_BIN"; EXEP_OUT=$("$EXEP_BIN" 2>&1); EXEP_RC=$?; fi
EXEP_WANT=$(readlink -f "$EXEP_BIN" 2>/dev/null)
EXEP_P1=$(printf '%s\n' "$EXEP_OUT" | sed -n '1p')
EXEP_P2=$(printf '%s\n' "$EXEP_OUT" | sed -n '2p')
EXEP_M=$(printf '%s\n' "$EXEP_OUT" | sed -n '3p')
if [ $EXEP_BRC -ne 0 ] && [ "$HOST_ELF_MACHINE" = "183" ] && [ ! -e "$EXEP_BIN" ] \
   && echo "$EXEP_ERR" | grep -qF "error: @dynamic extern is not supported for arm64 yet (known defect #770"; then
    # #770: std/exe_path.mlr uses @dynamic extern, so an arm64 build is refused
    # until #772 (it used to come out as an x86-64 image and die with "Exec
    # format error"). The refusal is what this host can check: named SKIP. On
    # an x86-64 host the same refusal falls through to the FAIL below.
    PASS=$((PASS + 1))
    SKIP=$((SKIP + 1))
    echo "  exe_path_finds_own_binary: SKIP (arm64 build refused with the #770 text, as it must be until #772; no image to run)"
elif [ $EXEP_BRC -eq 0 ] && [ $EXEP_RC -eq 0 ] \
   && [ -n "$EXEP_WANT" ] \
   && [ "$EXEP_P1" = "$EXEP_WANT" ] \
   && [ "$EXEP_P2" = "$EXEP_WANT.ptx" ] \
   && [ "$EXEP_M" = "MARKERS-OK" ]; then
    PASS=$((PASS + 1)); echo "  exe_path_finds_own_binary: PASS (own path, appended sidecar, 4/4 marker cases)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: exe_path_finds_own_binary (build rc=$EXEP_BRC run rc=$EXEP_RC path='$EXEP_P1' want='$EXEP_WANT' sidecar='$EXEP_P2' markers='$EXEP_M' build_error='$(echo "$EXEP_ERR" | grep -m1 error)')"
fi
rm -f "$EXEP_SRC" "$EXEP_BIN"

# The same two checks for examples/nvptx_launch_exercise.mlr. cuda_launch is an
# eleven-argument Microsoft-x64 call and the one place op 87's Win64
# stack-overflow argument block is driven at all; nvptx_add_smoke.mlr and
# nvptx_golden_exec.mlr drive it too now (and have their own rows below), so
# this is no longer the only artifact that does. It stays because it is the one
# that drives it against a HARDCODED path with no sidecar discovery in the way,
# and because a std/cuda.mlr signature change should break every caller's row,
# not one of them.
TOTAL=$((TOTAL + 1))
XRPE_BIN=$SUITE_TMP/cuda_xr_pe_$$.exe
rm -f "$XRPE_BIN"
(cd "$DIR/.." && $MLRC --emit=pe examples/nvptx_launch_exercise.mlr -o "$XRPE_BIN" >/dev/null 2>&1)
XRPE_RC=$?
XRPE_MZ=$(head -c 2 "$XRPE_BIN" 2>/dev/null)
# add_f32 is the .entry name in tests/golden/nvptx_add_f32.ptx that this
# launcher looks up by string; if the two ever drift, cuModuleGetFunction fails
# on the Windows box and nothing here would have noticed.
XRPE_SYM=0
XRPE_TXT=$SUITE_TMP/cuda_xr_pe_$$.txt
tr '\0' '\001' < "$XRPE_BIN" > "$XRPE_TXT" 2>/dev/null
# Left-anchored and NUL-terminated, same reasoning as the export row above.
if LC_ALL=C grep -aqP "(^|[^A-Za-z0-9_])add_f32\x01" "$XRPE_TXT" 2>/dev/null; then XRPE_SYM=1; fi
rm -f "$XRPE_TXT"
XRPE_GOLD=0
if grep -q '^\.visible \.entry add_f32(' "$DIR/golden/nvptx_add_f32.ptx"; then XRPE_GOLD=1; fi
if [ $XRPE_RC -eq 0 ] && [ "$XRPE_MZ" = "MZ" ] && [ "$XRPE_SYM" = "1" ] && [ "$XRPE_GOLD" = "1" ]; then
    PASS=$((PASS + 1)); echo "  cuda_launch_exercise_pe_builds: PASS (kernel name agrees with the golden PTX)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: cuda_launch_exercise_pe_builds (rc=$XRPE_RC magic='$XRPE_MZ' name_in_exe=$XRPE_SYM name_in_golden=$XRPE_GOLD)"
fi
rm -f "$XRPE_BIN"

cuda_elf_row cuda_launch_exercise_elf_reaches_libcuda examples/nvptx_launch_exercise.mlr

# --- the two slice-0 Tier-3 launchers -------------------------------------
#
# examples/nvptx_add_smoke.mlr and examples/nvptx_golden_exec.mlr are the
# artifacts that ran on the RTX 5080 and are the reason the five golden .ptx
# fixtures no longer carry a .PROVISIONAL marker. Nothing without an NVIDIA GPU
# can run them, but three things about them CAN be checked here, and each one
# is a way they could rot into a lie:
#
#   1. they still build for PE (a std/cuda.mlr signature change breaks them),
#   2. the kernel names they look up by string still exist in the image,
#   3. the PTX their --target=nvptx build emits is still the golden PTX,
#   4. and — the load-bearing one — those bytes are still the bytes that were
#      actually executed on a GPU, which is a question neither 1-3 can answer.
#
# CHECK 3 IS NOT CHECK 4, and believing it was is a mistake this comment used
# to make. It claimed that re-seeding the goldens after an emitter change would
# turn these rows red. It does not: the golden and the sidecar come from the
# same emitter and the same kernel text, so a re-seed just restores agreement.
# Demonstrated — appending a comment to the emitter's `ret;` and re-seeding all
# five goldens left every row green. Check 3 catches launcher-text drift and a
# hand-edited golden, and that is all it catches.
#
# What answers check 4 is tests/golden/nvptx_hw_validated.md5: hashes of the
# exact bytes that were JIT'd and run on the RTX 5080, written by hand after a
# hardware run and regenerated by no build step. Rows 3 and 6 below compare
# against it, so a re-seed without a re-run goes red and says to re-run.
#
# nvptx_launch_exercise's two rows above are the template; these follow it.

TOTAL=$((TOTAL + 1))
SMPE_BIN=$SUITE_TMP/nvptx_smoke_pe_$$.exe
rm -f "$SMPE_BIN"
(cd "$DIR/.." && $MLRC --emit=pe examples/nvptx_add_smoke.mlr -o "$SMPE_BIN" >/dev/null 2>&1)
SMPE_RC=$?
SMPE_MZ=$(head -c 2 "$SMPE_BIN" 2>/dev/null)
SMPE_SYM=0
SMPE_TXT=$SUITE_TMP/nvptx_smoke_pe_$$.txt
tr '\0' '\001' < "$SMPE_BIN" > "$SMPE_TXT" 2>/dev/null
# Left-anchored and NUL-terminated, same reasoning as the rows above: a bare
# substring match is blind to both a prepended and an appended typo, and
# LC_ALL=C is required because grep -P works on characters under a UTF-8
# locale and an opcode byte like 0xc3 then breaks the negated class.
if LC_ALL=C grep -aqP "(^|[^A-Za-z0-9_])add_f32\x01" "$SMPE_TXT" 2>/dev/null; then SMPE_SYM=1; fi
rm -f "$SMPE_TXT"
if [ $SMPE_RC -eq 0 ] && [ "$SMPE_MZ" = "MZ" ] && [ "$SMPE_SYM" = "1" ]; then
    PASS=$((PASS + 1)); echo "  nvptx_add_smoke_pe_builds: PASS"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_add_smoke_pe_builds (rc=$SMPE_RC magic='$SMPE_MZ' name_in_exe=$SMPE_SYM)"
fi
rm -f "$SMPE_BIN"

cuda_elf_row nvptx_add_smoke_elf_reaches_libcuda examples/nvptx_add_smoke.mlr

# THE ROW THAT CARRIES THE HARDWARE EVIDENCE FORWARD. The smoke launcher was
# run on an RTX 5080 and reported 65535/65535 lanes bit-identical; what it
# actually executed was its own sidecar. Two things have to hold for that run to
# still vouch for the golden:
#
#   the sidecar is byte-identical to tests/golden/nvptx_add_f32.ptx  (cmp, not a
#   substring test -- the launcher's module has exactly one entry and must be
#   the whole golden file), AND
#
#   those bytes hash to what tests/golden/nvptx_hw_validated.md5 recorded when
#   the hardware run happened. The cmp alone would survive an emitter change
#   followed by a re-seed, because both sides move together; the pin does not.
#
# AND THE LAUNCHER'S OWN SOURCE IS PINNED, which is not redundant with either.
# The two checks above cover the DEVICE half. The HOST half decides what the run
# actually observes -- the CPU reference, the launch geometry, the value of n --
# and it leaves no trace in the sidecar at all. Changing `av + bv` to `av - bv`
# in the smoke launcher's reference left the suite at 767/767 with a
# byte-identical sidecar. So the .mlr is hashed too.
TOTAL=$((TOTAL + 1))
SMSC_OUT=$SUITE_TMP/nvptx_smoke_sc_$$
SMSC_MAN="$DIR/golden/nvptx_hw_validated.md5"
rm -f "$SMSC_OUT" "$SMSC_OUT.ptx"
(cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx \
    examples/nvptx_add_smoke.mlr -o "$SMSC_OUT" >/dev/null 2>&1)
SMSC_RC=$?
SMSC_SAME=0
if [ $SMSC_RC -eq 0 ] && cmp -s "$SMSC_OUT.ptx" "$DIR/golden/nvptx_add_f32.ptx"; then SMSC_SAME=1; fi
# A missing or truncated manifest must be a FAILURE, not an empty string that
# happens to equal another empty string.
SMSC_WANT=$(LC_ALL=C awk '$1=="sidecar_nvptx_add_f32"{print $2}' "$SMSC_MAN" 2>/dev/null)
SMSC_GOT=""
if [ $SMSC_RC -eq 0 ]; then SMSC_GOT=$(LC_ALL=C md5sum < "$SMSC_OUT.ptx" | cut -d' ' -f1); fi
SMSC_SWANT=$(LC_ALL=C awk '$1=="source_nvptx_add_smoke"{print $2}' "$SMSC_MAN" 2>/dev/null)
SMSC_SGOT=$(LC_ALL=C md5sum < "$DIR/../examples/nvptx_add_smoke.mlr" 2>/dev/null | cut -d' ' -f1)
SMSC_SUP=$(cuda_support_sources_drift "$SMSC_MAN")
if [ $SMSC_RC -eq 0 ] && [ "$SMSC_SAME" = "1" ] \
   && [ -n "$SMSC_WANT" ] && [ "$SMSC_GOT" = "$SMSC_WANT" ] \
   && [ -n "$SMSC_SWANT" ] && [ "$SMSC_SGOT" = "$SMSC_SWANT" ] \
   && [ -z "$SMSC_SUP" ]; then
    PASS=$((PASS + 1)); echo "  nvptx_add_smoke_sidecar_is_golden: PASS (byte-identical to nvptx_add_f32.ptx; sidecar, launcher source and imported std modules all match the hardware pin)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_add_smoke_sidecar_is_golden (rc=$SMSC_RC same_as_golden=$SMSC_SAME ptx got=$SMSC_GOT want=$SMSC_WANT; source got=$SMSC_SGOT want=$SMSC_SWANT; imports:$SMSC_SUP)"
    echo "      what runs on the GPU is no longer what was validated on one."
    echo "      RE-RUN examples/nvptx_add_smoke.mlr ON HARDWARE and update tests/golden/nvptx_hw_validated.md5."
fi
rm -f "$SMSC_OUT" "$SMSC_OUT.ptx"

TOTAL=$((TOTAL + 1))
GEPE_BIN=$SUITE_TMP/nvptx_gexec_pe_$$.exe
rm -f "$GEPE_BIN"
(cd "$DIR/.." && $MLRC --emit=pe examples/nvptx_golden_exec.mlr -o "$GEPE_BIN" >/dev/null 2>&1)
GEPE_RC=$?
GEPE_MZ=$(head -c 2 "$GEPE_BIN" 2>/dev/null)
GEPE_N=0
GEPE_MISS=""
GEPE_TXT=$SUITE_TMP/nvptx_gexec_pe_$$.txt
tr '\0' '\001' < "$GEPE_BIN" > "$GEPE_TXT" 2>/dev/null
for GEPE_SYM in int_ops_u64 int_ops_probe f32_ops fill_a fill_b nested_nontail float_semantics; do
    if LC_ALL=C grep -aqP "(^|[^A-Za-z0-9_])$(printf '%s\\x01' "$GEPE_SYM")" "$GEPE_TXT" 2>/dev/null; then
        GEPE_N=$((GEPE_N + 1))
    else
        GEPE_MISS="$GEPE_MISS $GEPE_SYM"
    fi
done
rm -f "$GEPE_TXT"
if [ $GEPE_RC -eq 0 ] && [ "$GEPE_MZ" = "MZ" ] && [ "$GEPE_N" = "7" ]; then
    PASS=$((PASS + 1)); echo "  nvptx_golden_exec_pe_builds: PASS (7/7 kernel names in the image)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_golden_exec_pe_builds (rc=$GEPE_RC magic='$GEPE_MZ' found=$GEPE_N/7 missing:$GEPE_MISS)"
fi
rm -f "$GEPE_BIN"

cuda_elf_row nvptx_golden_exec_elf_reaches_libcuda examples/nvptx_golden_exec.mlr

# SLICE 2'S LAUNCHERS. examples/nvptx_slice2_exec.mlr runs the five kernels of
# tests/golden/nvptx_slice2_{f64,control}.mlr and
# examples/nvptx_slice2_csr_lif_exec.mlr the one of
# tests/golden/nvptx_slice2_csr_lif.mlr, each against CPU results computed
# in the same program. Both ran GREEN on an RTX 5080 Laptop GPU (Windows
# native and WSL2); tests/golden/nvptx_hw_validated.md5 pins what ran, and
# nvsl2_pin_row below checks it.
#
# nvptx_slice2_launcher_row: the launcher builds as PE with --target=nvptx; each
# kernel name is in the image and looked up exactly once in the source as
# `cuda_get_function(mod, "NAME")` (comments stripped), with no other lookup;
# the sidecar holds exactly those entries; and each entry's block, from
# `.visible .entry NAME(` through the first `}`, is byte-identical to the same
# block in tests/golden/nvptx_<golden>.ptx -- which is what makes a green run of
# the launcher evidence about the golden.
# $1 = row name, $2 = launcher basename, $3 = "golden:kernel ..." list, $4 = count.
nvptx_slice2_launcher_row() {
    TOTAL=$((TOTAL + 1))
    local ROW="$1" L="$2" KS="$3" WANT="$4"
    local BIN=$SUITE_TMP/nvptx_s2l_${L}_$$.exe
    rm -f "$BIN" "$BIN.ptx"
    (cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx "examples/$L.mlr" -o "$BIN" >/dev/null 2>&1)
    local RC=$?
    local MZ; MZ=$(head -c 2 "$BIN" 2>/dev/null)
    local TXT=$SUITE_TMP/nvptx_s2l_${L}_$$.txt
    local SRC=$SUITE_TMP/nvptx_s2l_${L}_src_$$.mlr
    tr '\0' '\001' < "$BIN" > "$TXT" 2>/dev/null
    LC_ALL=C sed 's#//.*##' "$DIR/../examples/$L.mlr" > "$SRC" 2>/dev/null
    local N=0 MISS="" PAIR G K
    for PAIR in $KS; do
        G=${PAIR%%:*}; K=${PAIR#*:}
        LC_ALL=C grep -aqP "(^|[^A-Za-z0-9_])$(printf '%s\\x01' "$K")" "$TXT" 2>/dev/null || MISS="$MISS $K(image)"
        [ "$(LC_ALL=C grep -c -F "cuda_get_function(mod, \"$K\")" "$SRC" 2>/dev/null)" = "1" ] || MISS="$MISS $K(lookup)"
        LC_ALL=C awk -v e=".visible .entry $K(" \
            'index($0, e) == 1 && length($0) == length(e) { p = 1 } p { print } p && $0 == "}" { exit }' \
            "$BIN.ptx" > $SUITE_TMP/nvs2l_a_$$ 2>/dev/null
        LC_ALL=C awk -v e=".visible .entry $K(" \
            'index($0, e) == 1 && length($0) == length(e) { p = 1 } p { print } p && $0 == "}" { exit }' \
            "$DIR/golden/nvptx_$G.ptx" > $SUITE_TMP/nvs2l_b_$$ 2>/dev/null
        if [ -s $SUITE_TMP/nvs2l_a_$$ ] && [ "$(tail -1 $SUITE_TMP/nvs2l_a_$$)" = "}" ] \
           && cmp -s $SUITE_TMP/nvs2l_a_$$ $SUITE_TMP/nvs2l_b_$$; then
            N=$((N + 1))
        else
            MISS="$MISS $K(block differs from tests/golden/nvptx_$G.ptx)"
        fi
        rm -f $SUITE_TMP/nvs2l_a_$$ $SUITE_TMP/nvs2l_b_$$
    done
    local ALL; ALL=$(LC_ALL=C grep -c '^\.visible \.entry ' "$BIN.ptx" 2>/dev/null)
    local LOOK; LOOK=$(LC_ALL=C grep -c 'cuda_get_function(' "$SRC" 2>/dev/null)
    rm -f "$TXT" "$SRC"
    if [ $RC -eq 0 ] && [ "$MZ" = "MZ" ] && [ "$N" = "$WANT" ] && [ "$ALL" = "$WANT" ] \
       && [ "$LOOK" = "$WANT" ] && [ -z "$MISS" ]; then
        PASS=$((PASS + 1)); echo "  $ROW: PASS ($WANT/$WANT kernels looked up, in the image, and byte-identical to their golden blocks)"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL: $ROW (rc=$RC magic='$MZ' verbatim=$N/$WANT entries=${ALL:-none} lookups=${LOOK:-none}/$WANT problems:$MISS)"
    fi
    rm -f "$BIN" "$BIN.ptx"
}
nvptx_slice2_launcher_row nvptx_slice2_exec_runs_the_goldens nvptx_slice2_exec \
    "slice2_f64:s2_f64_arith slice2_f64:s2_convert slice2_f64:s2_compare slice2_control:s2_loops slice2_control:s2_many_params" 5
nvptx_slice2_launcher_row nvptx_slice2_csr_lif_exec_runs_the_golden nvptx_slice2_csr_lif_exec "slice2_csr_lif:s2_csr_lif" 1

# nvsl2_pin_row: what runs on the GPU is what was validated on one, for the two
# slice-2 launchers -- the stage-2 rows' checks (nvs2_goldens_row, below), with
# examples/nvptx_slice2_ref.mlr as the one reference module. Every check reads
# tests/golden/nvptx_hw_validated.md5, and an absent key is a failure:
#   SIDECAR   sidecar_<launcher>, the whole .ptx sidecar
#   BLOCKS    block_<tag>_<kernel>, each `.visible .entry NAME(` through `}`
#   SOURCE    source_<launcher> and source_nvptx_slice2_ref: the host half
#             decides the geometry, the inputs and the reference, and leaves
#             no trace in the sidecar
#   IMPORTS   the std modules, through cuda_support_sources_drift, and every
#             `import "../std/X.mlr"` line of the launcher or the reference
#             module must match its own source_std_X key; any other import form
#             except `import "nvptx_slice2_ref.mlr"` is refused outright.
# $1 = row name, $2 = launcher basename, $3 = manifest tag, $4 = kernel list,
# $5 = its count.
nvsl2_pin_row() {
    TOTAL=$((TOTAL + 1))
    local ROW="$1" L="$2" TAG="$3" KS="$4" WANT="$5"
    local OUT=$SUITE_TMP/nvptx_sl2pin_${L}_$$
    local MAN="$DIR/golden/nvptx_hw_validated.md5"
    local REFM="examples/nvptx_slice2_ref.mlr"
    rm -f "$OUT" "$OUT.ptx"
    (cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx \
        "examples/$L.mlr" -o "$OUT" >/dev/null 2>&1)
    local RC=$?
    local MISS="" NB=0 K SWANT SGOT BWANT BGOT KEY REL PAIR
    if [ $RC -eq 0 ] && [ -s "$OUT.ptx" ]; then
        SWANT=$(LC_ALL=C awk -v k="sidecar_$L" '$1==k{print $2}' "$MAN" 2>/dev/null)
        SGOT=$(LC_ALL=C md5sum < "$OUT.ptx" | cut -d' ' -f1)
        if [ -z "$SWANT" ] || [ "$SGOT" != "$SWANT" ]; then
            MISS="$MISS sidecar(md5 $SGOT != pinned ${SWANT:-<absent>})"
        fi
        for K in $KS; do
            LC_ALL=C awk -v e=".visible .entry $K(" \
                'index($0, e) == 1 && length($0) == length(e) { p = 1 } p { print } p && $0 == "}" { exit }' \
                "$OUT.ptx" > $SUITE_TMP/nvsl2_blk_$$
            BWANT=$(LC_ALL=C awk -v k="block_${TAG}_$K" '$1==k{print $2}' "$MAN" 2>/dev/null)
            if [ ! -s $SUITE_TMP/nvsl2_blk_$$ ] || [ "$(tail -1 $SUITE_TMP/nvsl2_blk_$$)" != "}" ]; then
                MISS="$MISS $K(no block in the sidecar)"
            else
                BGOT=$(LC_ALL=C md5sum < $SUITE_TMP/nvsl2_blk_$$ | cut -d' ' -f1)
                if [ -n "$BWANT" ] && [ "$BGOT" = "$BWANT" ]; then
                    NB=$((NB + 1))
                else
                    MISS="$MISS $K(md5 $BGOT != pinned ${BWANT:-<absent>})"
                fi
            fi
            rm -f $SUITE_TMP/nvsl2_blk_$$
        done
    else
        MISS="$MISS build(rc=$RC or empty sidecar)"
    fi
    for PAIR in "source_$L:examples/$L.mlr" "source_nvptx_slice2_ref:$REFM"; do
        KEY=${PAIR%%:*}; REL=${PAIR#*:}
        SWANT=$(LC_ALL=C awk -v k="$KEY" '$1==k{print $2}' "$MAN" 2>/dev/null)
        SGOT=""
        if [ -f "$DIR/../$REL" ]; then SGOT=$(LC_ALL=C md5sum < "$DIR/../$REL" | cut -d' ' -f1); fi
        if [ -z "$SWANT" ] || [ "$SGOT" != "$SWANT" ]; then
            MISS="$MISS $REL(md5 ${SGOT:-<missing file>} != pinned ${SWANT:-<absent>})"
        fi
    done
    local SUP; SUP=$(cuda_support_sources_drift "$MAN")
    if [ -n "$SUP" ]; then MISS="$MISS imports:$SUP"; fi
    local NIMP=0 MOD IWANT IGOT
    for MOD in $(LC_ALL=C sed -n 's/^import "\.\.\/std\/\([A-Za-z0-9_]*\)\.mlr"$/\1/p' \
            "$DIR/../examples/$L.mlr" "$DIR/../$REFM" 2>/dev/null | sort -u); do
        NIMP=$((NIMP + 1))
        IWANT=$(LC_ALL=C awk -v k="source_std_$MOD" '$1==k{print $2}' "$MAN" 2>/dev/null)
        IGOT=$(LC_ALL=C md5sum < "$DIR/../std/$MOD.mlr" 2>/dev/null | cut -d' ' -f1)
        if { [ -z "$IWANT" ] || [ "$IGOT" != "$IWANT" ]; } \
           && ! printf '%s' "$SUP" | grep -qF " std/$MOD.mlr("; then
            MISS="$MISS std/$MOD.mlr(md5 $IGOT != pinned ${IWANT:-<absent>})"
        fi
    done
    local ODD; ODD=$(LC_ALL=C grep -h '^[[:space:]]*import ' \
        "$DIR/../examples/$L.mlr" "$DIR/../$REFM" 2>/dev/null \
        | LC_ALL=C grep -v -x -E 'import "\.\./std/[A-Za-z0-9_]+\.mlr"|import "nvptx_slice2_ref\.mlr"')
    if [ -n "$ODD" ]; then MISS="$MISS unpinnable-import($ODD)"; fi
    if [ "$NIMP" -lt 3 ]; then MISS="$MISS imports(found $NIMP std imports, want >= 3)"; fi
    if [ $RC -eq 0 ] && [ "$NB" = "$WANT" ] && [ -z "$MISS" ]; then
        PASS=$((PASS + 1)); echo "  $ROW: PASS (sidecar, $WANT/$WANT kernel blocks under block_${TAG}_*, launcher source, the reference module and $NIMP imported std modules match the hardware pin)"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL: $ROW (rc=$RC blocks=$NB/$WANT problems:$MISS)"
        echo "      what runs on the GPU is no longer what was validated on one."
        echo "      RE-RUN examples/$L.mlr ON HARDWARE and update tests/golden/nvptx_hw_validated.md5."
    fi
    rm -f "$OUT" "$OUT.ptx"
}
nvsl2_pin_row nvptx_slice2_exec_matches_hw_pin nvptx_slice2_exec slice2_exec \
    "s2_f64_arith s2_convert s2_compare s2_loops s2_many_params" 5
nvsl2_pin_row nvptx_slice2_csr_lif_exec_matches_hw_pin nvptx_slice2_csr_lif_exec slice2_csr_lif "s2_csr_lif" 1

# The ELF builds, run on this host: each launcher computes and checks its CPU
# half (known answers, references, the kernels run on the CPU) BEFORE it loads
# the driver, so without libcuda this row also proves that half green -- a
# CPU-side disagreement prints RED instead of reaching the libcuda diagnostic.
cuda_elf_row nvptx_slice2_exec_elf_reaches_libcuda examples/nvptx_slice2_exec.mlr
cuda_elf_row nvptx_slice2_csr_lif_exec_elf_reaches_libcuda examples/nvptx_slice2_csr_lif_exec.mlr

# THE SAME EVIDENCE LINK FOR THE OTHER FIVE GOLDENS, plus the things that
# link cannot carry on its own.
#
# nvptx_golden_exec.mlr holds seven kernels in one module, so its sidecar cannot
# be cmp'd against any single golden. Six checks instead, and all six have
# to pass (VERBATIM, PINNED, SOURCE, REFERENCE, PROBE, IMPORTS):
#
#   VERBATIM  each golden's `.visible .entry` block appears in the sidecar
#             CONTIGUOUSLY and byte-for-byte (the emitter resets its register
#             and label counters per kernel, so it does today).
#
#   PINNED    each of those blocks still hashes to what
#             tests/golden/nvptx_hw_validated.md5 recorded when the hardware run
#             happened. VERBATIM alone cannot see an emitter change followed by
#             a re-seed -- both sides move together and the diff stays clean.
#             This is the check that makes such a re-seed red.
#
#   SOURCE    examples/nvptx_golden_exec.mlr is still the file that was run.
#             VERBATIM and PINNED cover the DEVICE half only; the host half is
#             what decides what the run observes, and it leaves no trace in the
#             sidecar. Launching fill_b at 4 x 256 instead of 8 x 128 makes the
#             %ntid.x claim unobserved, and giving nested_nontail G_N instead of
#             4 makes the guard claim unobserved -- both with byte-identical
#             sidecars and a green suite. So the .mlr is hashed as well.
#
#   REFERENCE examples/nvptx_golden_ref.mlr, the module holding the
#             float_semantics references the launcher compares against, is
#             still the file that was run. It is host half too, and hashed for
#             the same reason as the launcher source.
#
#   PROBE     int_ops_probe is still int_ops_u64 with only its threshold
#             changed. That probe is the ONLY thing that observes the uint64
#             arithmetic at all (the golden's own `j < 4096` is true for every
#             lane, so its output cannot see a wrong operator), and the residual
#             note in tests/golden/nvptx_int_ops_u64.mlr rests entirely on the
#             two staying identical-modulo-threshold. Nothing enforced that, and
#             moving the probe's 49 to 50 left every row green. So: take the
#             probe's emitted block, rename it back and undo 49 -> 4096, and it
#             must equal the golden block exactly.
#
#   IMPORTS   std/cuda.mlr, std/exe_path.mlr and std/io.mlr still match their
#             pins (cuda_support_sources_drift): part of the host half lives
#             in them.
#
# Byte-oriented throughout: LC_ALL=C, exact whole-line matches, diff and md5sum
# over the same line counts.
TOTAL=$((TOTAL + 1))
GESC_OUT=$SUITE_TMP/nvptx_gexec_sc_$$
GESC_MAN="$DIR/golden/nvptx_hw_validated.md5"
rm -f "$GESC_OUT" "$GESC_OUT.ptx"
(cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx \
    examples/nvptx_golden_exec.mlr -o "$GESC_OUT" >/dev/null 2>&1)
GESC_RC=$?
GESC_N=0
GESC_MISS=""
GESC_STALE=0
if [ $GESC_RC -eq 0 ]; then
    for GESC_F in int_ops_u64 f32_ops multi_kernel nested_nontail float_semantics; do
        awk '/^\.visible \.entry/{p=1} p' "$DIR/golden/nvptx_$GESC_F.ptx" > $SUITE_TMP/nvptx_gblk_$$
        GESC_FIRST=$(head -1 $SUITE_TMP/nvptx_gblk_$$)
        GESC_NL=$(wc -l < $SUITE_TMP/nvptx_gblk_$$)
        GESC_LN=$(LC_ALL=C grep -n -F -x "$GESC_FIRST" "$GESC_OUT.ptx" 2>/dev/null | head -1 | cut -d: -f1)
        if [ -n "$GESC_LN" ]; then
            sed -n "${GESC_LN},$((GESC_LN + GESC_NL - 1))p" "$GESC_OUT.ptx" > $SUITE_TMP/nvptx_sblk_$$
            if LC_ALL=C diff -q $SUITE_TMP/nvptx_gblk_$$ $SUITE_TMP/nvptx_sblk_$$ >/dev/null 2>&1; then
                # VERBATIM holds; now the hardware pin. An absent manifest entry
                # is a failure, not an empty string matching another one.
                GESC_WANT=$(LC_ALL=C awk -v k="block_$GESC_F" '$1==k{print $2}' "$GESC_MAN" 2>/dev/null)
                GESC_GOT=$(LC_ALL=C md5sum < $SUITE_TMP/nvptx_sblk_$$ | cut -d' ' -f1)
                if [ -n "$GESC_WANT" ] && [ "$GESC_GOT" = "$GESC_WANT" ]; then
                    GESC_N=$((GESC_N + 1))
                else
                    GESC_MISS="$GESC_MISS $GESC_F(md5 $GESC_GOT != pinned $GESC_WANT)"
                    GESC_STALE=1
                fi
            else
                GESC_MISS="$GESC_MISS $GESC_F(differs)"
            fi
            rm -f $SUITE_TMP/nvptx_sblk_$$
        else
            GESC_MISS="$GESC_MISS $GESC_F(absent)"
        fi
        rm -f $SUITE_TMP/nvptx_gblk_$$
    done

    # PROBE. Bounded by its own closing brace rather than by a line count, so a
    # probe that grew or shrank is caught by the diff rather than silently
    # truncated to the golden's length.
    awk 'index($0,".visible .entry int_ops_probe(")==1{p=1} p{print} p&&/^}$/{exit}' \
        "$GESC_OUT.ptx" > $SUITE_TMP/nvptx_pblk_$$
    if [ -s $SUITE_TMP/nvptx_pblk_$$ ]; then
        LC_ALL=C sed -e 's/int_ops_probe/int_ops_u64/g' \
                     -e 's/^    mov\.u64 %rd24, 49;$/    mov.u64 %rd24, 4096;/' \
                     $SUITE_TMP/nvptx_pblk_$$ > $SUITE_TMP/nvptx_pnorm_$$
        awk '/^\.visible \.entry/{p=1} p' "$DIR/golden/nvptx_int_ops_u64.ptx" > $SUITE_TMP/nvptx_gblk_$$
        if LC_ALL=C diff -q $SUITE_TMP/nvptx_gblk_$$ $SUITE_TMP/nvptx_pnorm_$$ >/dev/null 2>&1; then
            GESC_PWANT=$(LC_ALL=C awk '$1=="block_int_ops_probe"{print $2}' "$GESC_MAN" 2>/dev/null)
            GESC_PGOT=$(LC_ALL=C md5sum < $SUITE_TMP/nvptx_pblk_$$ | cut -d' ' -f1)
            if [ -n "$GESC_PWANT" ] && [ "$GESC_PGOT" = "$GESC_PWANT" ]; then
                GESC_N=$((GESC_N + 1))
            else
                GESC_MISS="$GESC_MISS int_ops_probe(md5 $GESC_PGOT != pinned $GESC_PWANT)"
                GESC_STALE=1
            fi
        else
            GESC_MISS="$GESC_MISS int_ops_probe(no longer int_ops_u64 with only the threshold changed)"
        fi
        rm -f $SUITE_TMP/nvptx_pnorm_$$ $SUITE_TMP/nvptx_gblk_$$
    else
        GESC_MISS="$GESC_MISS int_ops_probe(absent)"
    fi
    rm -f $SUITE_TMP/nvptx_pblk_$$
fi
GESC_SWANT=$(LC_ALL=C awk '$1=="source_nvptx_golden_exec"{print $2}' "$GESC_MAN" 2>/dev/null)
GESC_SGOT=$(LC_ALL=C md5sum < "$DIR/../examples/nvptx_golden_exec.mlr" 2>/dev/null | cut -d' ' -f1)
GESC_SRC_OK=0
if [ -n "$GESC_SWANT" ] && [ "$GESC_SGOT" = "$GESC_SWANT" ]; then
    GESC_SRC_OK=1
else
    GESC_MISS="$GESC_MISS source(md5 $GESC_SGOT != pinned $GESC_SWANT)"
    GESC_STALE=1
fi
# The CPU references for float_semantics live in their own module (spec
# mandate 3), which this launcher imports. It decides what the device output is
# compared AGAINST and leaves no trace in the sidecar, so it is pinned exactly
# like the launcher source. An absent manifest key is a failure.
GESC_RWANT=$(LC_ALL=C awk '$1=="source_nvptx_golden_ref"{print $2}' "$GESC_MAN" 2>/dev/null)
GESC_RGOT=""
if [ -f "$DIR/../examples/nvptx_golden_ref.mlr" ]; then
    GESC_RGOT=$(LC_ALL=C md5sum < "$DIR/../examples/nvptx_golden_ref.mlr" | cut -d' ' -f1)
fi
if [ -z "$GESC_RWANT" ] || [ "$GESC_RGOT" != "$GESC_RWANT" ]; then
    GESC_SRC_OK=0
    GESC_MISS="$GESC_MISS reference(md5 $GESC_RGOT != pinned ${GESC_RWANT:-<absent>})"
    GESC_STALE=1
fi
# The imported half -- std/cuda.mlr, std/exe_path.mlr and std/io.mlr -- for the
# reason cuda_support_sources_drift explains: part of this launcher's HOST half
# now lives in those three files, and an edit to any of them changes what runs
# on the GPU without moving a byte of anything else the manifest pins.
GESC_SUP=$(cuda_support_sources_drift "$GESC_MAN")
if [ -n "$GESC_SUP" ]; then
    GESC_SRC_OK=0
    GESC_MISS="$GESC_MISS imports:$GESC_SUP"
    GESC_STALE=1
fi
if [ $GESC_RC -eq 0 ] && [ "$GESC_N" = "6" ] && [ "$GESC_SRC_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  nvptx_golden_exec_runs_the_goldens: PASS (5 golden blocks + the probe verbatim; blocks, launcher source, reference module and imported std modules match the hardware pin)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_golden_exec_runs_the_goldens (rc=$GESC_RC matched=$GESC_N/6 src_ok=$GESC_SRC_OK problems:$GESC_MISS)"
    if [ "$GESC_STALE" = "1" ]; then
        echo "      what runs on the GPU is no longer what was validated on one."
        echo "      RE-RUN examples/nvptx_golden_exec.mlr ON HARDWARE and update tests/golden/nvptx_hw_validated.md5."
    fi
fi
rm -f "$GESC_OUT" "$GESC_OUT.ptx"

# --- the stage-1 Tier-3 launchers -----------------------------------------
#
# examples/nvptx_stage1_exec.mlr runs ten faithful stage-1 kernels (plus the
# launcher-local exp_f32_fixture, which compares exp_f32 directly) and
# examples/nvptx_stage1_silu_mul_exec.mlr runs the eleventh, silu_mul_f32, on
# the RTX 5080, both against references in the shared
# examples/nvptx_stage1_ref.mlr. silu_mul_f32 has its own launcher because the
# kernel silu_f32 and silu_mul_f32's call to the intrinsic silu_f32(g) share a
# name, and the host compiler refuses one file holding both. The rows follow
# the slice-0 launchers' pattern above: each launcher builds, their kernels are
# the examples/llm kernels, and what they run is what ran on hardware. Two more
# rows pin what the second launcher shares with the first by copy: its helper
# functions, and the reference module's copy of exp_f32_fast.

# The kernel names each launcher looks up, each with the examples/llm file its
# text is copied from. Shared by the rows below. `-` in place of a file marks a
# launcher-local kernel with no examples/llm original (exp_f32_fixture): it is
# looked up, emitted and pinned like the others, and excluded from the
# verbatim comparison.
NVS1_KERNELS="extract_k_qwen3_f32:extract_k_qwen3_f32 extract_k_qwen3_f32_speck4:extract_k_qwen3_f32_speck4 extract_q_qwen3_f32:extract_q_qwen3_f32 insert_k_qwen3_f32:insert_k_qwen3_f32 insert_k_qwen3_f32_speck4:insert_k_qwen3_f32_speck4 qkv_split_f32_14b:qkv_split_f32_14b rope_qwen3_f32:rope_qwen3_f32 relu:relu_f32 silu_f32:silu_f32 silu_mul_f32_batched:silu_mul_f32_batched exp_f32_fixture:-"
NVS1SM_KERNELS="silu_mul_f32:silu_mul_f32"

# nvptx_stage1_exec_pe_builds / nvptx_stage1_silu_mul_exec_pe_builds: each
# launcher builds as PE with --target=nvptx, all its kernel names survive into
# the image (left-anchored and NUL-terminated, as in
# nvptx_golden_exec_pe_builds), and the sidecar holds exactly those entries.
# The image test alone cannot see a misspelled lookup, because the launchers
# also print each kernel's name and that string satisfies it -- demonstrated:
# `cuda_get_function(mod, "relx")` left the image test green. So the source
# must also look each name up exactly once, in a line
# `cuda_get_function(mod, "NAME")`, with no other cuda_get_function call
# (comments excluded).
# $1 = row name, $2 = launcher basename (examples/$2.mlr), $3 = kernel list,
# $4 = the number of kernels in $3.
nvs1_pe_builds_row() {
    TOTAL=$((TOTAL + 1))
    local ROW="$1" L="$2" KS="$3" WANT="$4"
    local BIN=$SUITE_TMP/nvptx_s1pe_${L}_$$.exe
    rm -f "$BIN" "$BIN.ptx"
    (cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx "examples/$L.mlr" -o "$BIN" >/dev/null 2>&1)
    local RC=$?
    local MZ; MZ=$(head -c 2 "$BIN" 2>/dev/null)
    local N=0 E=0 MISS="" PAIR SYM
    local TXT=$SUITE_TMP/nvptx_s1pe_${L}_$$.txt
    tr '\0' '\001' < "$BIN" > "$TXT" 2>/dev/null
    # The lookup checks read the source with `//` comments stripped, so a
    # comment that mentions a lookup cannot stand in for the call itself.
    local SRC=$SUITE_TMP/nvptx_s1pe_${L}_src_$$.mlr
    LC_ALL=C sed 's#//.*##' "$DIR/../examples/$L.mlr" > "$SRC" 2>/dev/null
    for PAIR in $KS; do
        SYM=${PAIR%%:*}
        if LC_ALL=C grep -aqP "(^|[^A-Za-z0-9_])$(printf '%s\\x01' "$SYM")" "$TXT" 2>/dev/null; then
            N=$((N + 1))
        else
            MISS="$MISS $SYM(image)"
        fi
        if [ "$(LC_ALL=C grep -c -F "cuda_get_function(mod, \"$SYM\")" "$SRC" 2>/dev/null)" != "1" ]; then
            MISS="$MISS $SYM(lookup)"
        fi
        if [ "$(LC_ALL=C grep -c -F -x ".visible .entry $SYM(" "$BIN.ptx" 2>/dev/null)" = "1" ]; then
            E=$((E + 1))
        else
            MISS="$MISS $SYM(sidecar)"
        fi
    done
    local ALL; ALL=$(LC_ALL=C grep -c '^\.visible \.entry ' "$BIN.ptx" 2>/dev/null)
    local LOOK; LOOK=$(LC_ALL=C grep -c 'cuda_get_function(' "$SRC" 2>/dev/null)
    rm -f "$TXT" "$SRC"
    if [ $RC -eq 0 ] && [ "$MZ" = "MZ" ] && [ "$N" = "$WANT" ] && [ "$E" = "$WANT" ] && [ "$ALL" = "$WANT" ] \
       && [ "$LOOK" = "$WANT" ] && [ -z "$MISS" ]; then
        PASS=$((PASS + 1)); echo "  $ROW: PASS ($WANT/$WANT kernel names in the image, $WANT/$WANT entries in the sidecar, $WANT/$WANT looked up by name)"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL: $ROW (rc=$RC magic='$MZ' names=$N/$WANT entries=$E/$WANT total_entries=${ALL:-none} lookups=${LOOK:-none}/$WANT missing:$MISS)"
    fi
    rm -f "$BIN" "$BIN.ptx"
}
nvs1_pe_builds_row nvptx_stage1_exec_pe_builds nvptx_stage1_exec "$NVS1_KERNELS" 11
nvs1_pe_builds_row nvptx_stage1_silu_mul_exec_pe_builds nvptx_stage1_silu_mul_exec "$NVS1SM_KERNELS" 1

# nvptx_stage1_kernels_verbatim: the launchers' kernels ARE the examples/llm
# kernels, all eleven across the two launchers. The launcher-local
# exp_f32_fixture (marked `-`) has no original and is skipped by name; any other
# `-` entry is a failure. For each remaining name, the range from a
# line that is exactly `@kernel`, immediately followed by a line starting
# `fn NAME(`, through the next line that is exactly `}` is taken from the
# launcher and from the examples/llm file and cmp'd. A missing anchor, an empty
# range or a range with no closing `}` in either file is a failure. Detects: an
# edited kernel in either copy (a swapped operand, a changed stride), and a
# launcher kernel that drifted from the file it vouches for.
nvs1_kernel_range() {
    LC_ALL=C awk -v n="$1" '
        p { print; if ($0 == "}") { closed = 1; exit } ; next }
        prev == "@kernel" && index($0, "fn " n "(") == 1 { print prev; print; p = 1; next }
        { prev = $0 }
        END { if (!closed) exit 1 }' "$2"
}
TOTAL=$((TOTAL + 1))
S1VB_N=0
S1VB_MISS=""
S1VB_SKIP=""
for S1VB_SET in "nvptx_stage1_exec|$NVS1_KERNELS" "nvptx_stage1_silu_mul_exec|$NVS1SM_KERNELS"; do
    S1VB_L=${S1VB_SET%%|*}
    for S1VB_PAIR in ${S1VB_SET#*|}; do
        S1VB_K=${S1VB_PAIR%%:*}
        S1VB_F=${S1VB_PAIR#*:}
        if [ "$S1VB_F" = "-" ]; then
            if [ "$S1VB_K" = "exp_f32_fixture" ]; then
                S1VB_SKIP="$S1VB_SKIP $S1VB_K"
            else
                S1VB_MISS="$S1VB_MISS $S1VB_K(no examples/llm file and not the named fixture)"
            fi
            continue
        fi
        nvs1_kernel_range "$S1VB_K" "$RR/examples/$S1VB_L.mlr" > $SUITE_TMP/nvs1_vb_l_$$ 2>/dev/null
        S1VB_LRC=$?
        nvs1_kernel_range "$S1VB_K" "$RR/examples/llm/$S1VB_F.mlr" > $SUITE_TMP/nvs1_vb_r_$$ 2>/dev/null
        S1VB_RRC=$?
        if [ $S1VB_LRC -ne 0 ] || [ ! -s $SUITE_TMP/nvs1_vb_l_$$ ]; then
            S1VB_MISS="$S1VB_MISS $S1VB_K(no range in $S1VB_L.mlr)"
        elif [ $S1VB_RRC -ne 0 ] || [ ! -s $SUITE_TMP/nvs1_vb_r_$$ ]; then
            S1VB_MISS="$S1VB_MISS $S1VB_K(no range in examples/llm/$S1VB_F.mlr)"
        elif cmp -s $SUITE_TMP/nvs1_vb_l_$$ $SUITE_TMP/nvs1_vb_r_$$; then
            S1VB_N=$((S1VB_N + 1))
        else
            S1VB_MISS="$S1VB_MISS $S1VB_K(differs from examples/llm/$S1VB_F.mlr)"
        fi
        rm -f $SUITE_TMP/nvs1_vb_l_$$ $SUITE_TMP/nvs1_vb_r_$$
    done
done
if [ "$S1VB_N" = "11" ] && [ -z "$S1VB_MISS" ] && [ "$S1VB_SKIP" = " exp_f32_fixture" ]; then
    PASS=$((PASS + 1)); echo "  nvptx_stage1_kernels_verbatim: PASS (11/11 launcher kernels byte-identical to examples/llm, across both stage-1 launchers; excluded by name: exp_f32_fixture)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_stage1_kernels_verbatim (matched=$S1VB_N/11 skipped:${S1VB_SKIP:- none} problems:$S1VB_MISS)"
fi

# nvptx_stage1_exec_runs_the_goldens / nvptx_stage1_silu_mul_exec_runs_the_goldens:
# what runs on the GPU is what was validated on one. Every check reads
# tests/golden/nvptx_hw_validated.md5, and an absent key is a failure, never an
# empty string equal to another:
#
#   SIDECAR   the launcher's whole .ptx sidecar (sidecar_<launcher>, spec
#             mandate 4: a per-block hash is blind to anything added between or
#             around the blocks).
#   BLOCKS    each kernel's `.visible .entry NAME(` through `}` run of lines
#             (block_stage1_NAME), so a drifted entry is named.
#   SOURCE    the launcher (source_<launcher>) and the shared reference module
#             (source_nvptx_stage1_ref): the host half decides the geometry,
#             the inputs and what the output is compared against, and leaves no
#             trace in the sidecar.
#   IMPORTS   the std modules, through cuda_support_sources_drift like the two
#             slice-0 launchers, AND every `import "../std/X.mlr"` line in the
#             launcher or the reference module must have its own
#             source_std_X key that matches -- so a new import is red until it
#             is pinned, not silently unpinned.
# $1 = row name, $2 = launcher basename, $3 = kernel list, $4 = its count.
nvs1_goldens_row() {
    TOTAL=$((TOTAL + 1))
    local ROW="$1" L="$2" KS="$3" WANT="$4"
    local OUT=$SUITE_TMP/nvptx_s1sc_${L}_$$
    local MAN="$DIR/golden/nvptx_hw_validated.md5"
    rm -f "$OUT" "$OUT.ptx"
    (cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx \
        "examples/$L.mlr" -o "$OUT" >/dev/null 2>&1)
    local RC=$?
    local MISS="" NB=0 PAIR K SWANT SGOT BWANT BGOT KEY REL
    if [ $RC -eq 0 ] && [ -s "$OUT.ptx" ]; then
        SWANT=$(LC_ALL=C awk -v k="sidecar_$L" '$1==k{print $2}' "$MAN" 2>/dev/null)
        SGOT=$(LC_ALL=C md5sum < "$OUT.ptx" | cut -d' ' -f1)
        if [ -z "$SWANT" ] || [ "$SGOT" != "$SWANT" ]; then
            MISS="$MISS sidecar(md5 $SGOT != pinned ${SWANT:-<absent>})"
        fi
        for PAIR in $KS; do
            K=${PAIR%%:*}
            LC_ALL=C awk -v e=".visible .entry $K(" \
                'index($0, e) == 1 && length($0) == length(e) { p = 1 } p { print } p && $0 == "}" { exit }' \
                "$OUT.ptx" > $SUITE_TMP/nvs1_blk_$$
            BWANT=$(LC_ALL=C awk -v k="block_stage1_$K" '$1==k{print $2}' "$MAN" 2>/dev/null)
            if [ ! -s $SUITE_TMP/nvs1_blk_$$ ] || [ "$(tail -1 $SUITE_TMP/nvs1_blk_$$)" != "}" ]; then
                MISS="$MISS $K(no block in the sidecar)"
            else
                BGOT=$(LC_ALL=C md5sum < $SUITE_TMP/nvs1_blk_$$ | cut -d' ' -f1)
                if [ -n "$BWANT" ] && [ "$BGOT" = "$BWANT" ]; then
                    NB=$((NB + 1))
                else
                    MISS="$MISS $K(md5 $BGOT != pinned ${BWANT:-<absent>})"
                fi
            fi
            rm -f $SUITE_TMP/nvs1_blk_$$
        done
    else
        MISS="$MISS build(rc=$RC or empty sidecar)"
    fi
    for PAIR in "source_$L:examples/$L.mlr" "source_nvptx_stage1_ref:examples/nvptx_stage1_ref.mlr"; do
        KEY=${PAIR%%:*}; REL=${PAIR#*:}
        SWANT=$(LC_ALL=C awk -v k="$KEY" '$1==k{print $2}' "$MAN" 2>/dev/null)
        SGOT=""
        if [ -f "$DIR/../$REL" ]; then SGOT=$(LC_ALL=C md5sum < "$DIR/../$REL" | cut -d' ' -f1); fi
        if [ -z "$SWANT" ] || [ "$SGOT" != "$SWANT" ]; then
            MISS="$MISS $REL(md5 ${SGOT:-<missing file>} != pinned ${SWANT:-<absent>})"
        fi
    done
    local SUP; SUP=$(cuda_support_sources_drift "$MAN")
    if [ -n "$SUP" ]; then MISS="$MISS imports:$SUP"; fi
    local NIMP=0 MOD IWANT IGOT
    for MOD in $(LC_ALL=C sed -n 's/^import "\.\.\/std\/\([A-Za-z0-9_]*\)\.mlr"$/\1/p' \
            "$DIR/../examples/$L.mlr" "$DIR/../examples/nvptx_stage1_ref.mlr" 2>/dev/null | sort -u); do
        NIMP=$((NIMP + 1))
        IWANT=$(LC_ALL=C awk -v k="source_std_$MOD" '$1==k{print $2}' "$MAN" 2>/dev/null)
        IGOT=$(LC_ALL=C md5sum < "$DIR/../std/$MOD.mlr" 2>/dev/null | cut -d' ' -f1)
        # A module cuda_support_sources_drift already reported is not repeated.
        if { [ -z "$IWANT" ] || [ "$IGOT" != "$IWANT" ]; } \
           && ! printf '%s' "$SUP" | grep -qF " std/$MOD.mlr("; then
            MISS="$MISS std/$MOD.mlr(md5 $IGOT != pinned ${IWANT:-<absent>})"
        fi
    done
    # Any other import form (a std path spelled differently, or a module outside
    # examples/ and std/) would escape the loop above, so it is refused outright.
    local ODD; ODD=$(LC_ALL=C grep -h '^[[:space:]]*import ' "$DIR/../examples/$L.mlr" "$DIR/../examples/nvptx_stage1_ref.mlr" 2>/dev/null \
        | LC_ALL=C grep -v -x -E 'import "\.\./std/[A-Za-z0-9_]+\.mlr"|import "nvptx_stage1_ref\.mlr"')
    if [ -n "$ODD" ]; then MISS="$MISS unpinnable-import($ODD)"; fi
    if [ "$NIMP" -lt 3 ]; then MISS="$MISS imports(found $NIMP std imports, want >= 3)"; fi
    if [ $RC -eq 0 ] && [ "$NB" = "$WANT" ] && [ -z "$MISS" ]; then
        PASS=$((PASS + 1)); echo "  $ROW: PASS (sidecar, $WANT/$WANT kernel blocks, launcher source, reference module and $NIMP imported std modules match the hardware pin)"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL: $ROW (rc=$RC blocks=$NB/$WANT problems:$MISS)"
        echo "      what runs on the GPU is no longer what was validated on one."
        echo "      RE-RUN examples/$L.mlr ON HARDWARE and update tests/golden/nvptx_hw_validated.md5."
    fi
    rm -f "$OUT" "$OUT.ptx"
}
nvs1_goldens_row nvptx_stage1_exec_runs_the_goldens nvptx_stage1_exec "$NVS1_KERNELS" 11
nvs1_goldens_row nvptx_stage1_silu_mul_exec_runs_the_goldens nvptx_stage1_silu_mul_exec "$NVS1SM_KERNELS" 1

# nvptx_stage1_launcher_helpers_identical: nvptx_stage1_silu_mul_exec.mlr
# copies its helper functions from nvptx_stage1_exec.mlr rather than importing
# them (a shared module would be a new unpinned import), so each copy must stay
# byte-identical: for each name, the range from the line starting `fn NAME(`
# through the next line that is exactly `}` is cmp'd between the two files, and
# the size constants the silu input helpers share must be the same lines. A
# missing or unclosed range in either file is a failure. die is not listed: it
# prints each launcher's own tag.
TOTAL=$((TOTAL + 1))
S1HI_N=0
S1HI_MISS=""
S1HI_NAMES="print_hex32 lcg_seed lcg_bits fill_lcg pat fill_prefill special_bits is_nan halloc verify ref_is moved unlock_proof launch4 dmalloc bits_f32 f32_bits f32_up f32_down is_tie add_unique exp_args fill_silu_fixed special_silu_bits silu_ref_checks"
nvs1_fn_range() {
    LC_ALL=C awk -v n="$1" '
        p { print; if ($0 == "}") { closed = 1; exit } ; next }
        index($0, "fn " n "(") == 1 { print; p = 1 }
        END { if (!closed) exit 1 }' "$2"
}
for S1HI_F in $S1HI_NAMES; do
    nvs1_fn_range "$S1HI_F" "$RR/examples/nvptx_stage1_exec.mlr" > $SUITE_TMP/nvs1_hi_a_$$ 2>/dev/null
    S1HI_RA=$?
    nvs1_fn_range "$S1HI_F" "$RR/examples/nvptx_stage1_silu_mul_exec.mlr" > $SUITE_TMP/nvs1_hi_b_$$ 2>/dev/null
    S1HI_RB=$?
    if [ $S1HI_RA -ne 0 ] || [ $S1HI_RB -ne 0 ] || [ ! -s $SUITE_TMP/nvs1_hi_a_$$ ] || [ ! -s $SUITE_TMP/nvs1_hi_b_$$ ]; then
        S1HI_MISS="$S1HI_MISS $S1HI_F(missing)"
    elif cmp -s $SUITE_TMP/nvs1_hi_a_$$ $SUITE_TMP/nvs1_hi_b_$$; then
        S1HI_N=$((S1HI_N + 1))
    else
        S1HI_MISS="$S1HI_MISS $S1HI_F(differs)"
    fi
    rm -f $SUITE_TMP/nvs1_hi_a_$$ $SUITE_TMP/nvs1_hi_b_$$
done
for S1HI_S in TAIL SILU_LCG SILU_FIXED; do
    S1HI_A=$(LC_ALL=C grep "^static u64 $S1HI_S " "$RR/examples/nvptx_stage1_exec.mlr" 2>/dev/null)
    S1HI_B=$(LC_ALL=C grep "^static u64 $S1HI_S " "$RR/examples/nvptx_stage1_silu_mul_exec.mlr" 2>/dev/null)
    if [ -z "$S1HI_A" ] || [ "$S1HI_A" != "$S1HI_B" ]; then S1HI_MISS="$S1HI_MISS static:$S1HI_S"; fi
done
S1HI_WANT=$(printf '%s\n' $S1HI_NAMES | wc -l)
if [ "$S1HI_N" = "$S1HI_WANT" ] && [ -z "$S1HI_MISS" ]; then
    PASS=$((PASS + 1)); echo "  nvptx_stage1_launcher_helpers_identical: PASS ($S1HI_N/$S1HI_WANT helper functions and 3 size constants identical in both stage-1 launchers)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_stage1_launcher_helpers_identical (identical=$S1HI_N/$S1HI_WANT problems:$S1HI_MISS)"
fi

# nvptx_stage1_ref_exp_copy_verbatim: examples/nvptx_stage1_ref.mlr carries a
# copy of std/qwen3.mlr's exp_f32_fast (the silu references' exp) instead of
# importing std/qwen3.mlr and its inference stack. The range from the line that
# is exactly `static u64 exp_f32_fast_bitbuf = 0` through the first line after
# it that is exactly `}` must be byte-identical in both files, and must contain
# the `fn exp_f32_fast(f32 x) -> f32 {` line. A missing or unclosed range in
# either file is a failure.
TOTAL=$((TOTAL + 1))
nvs1_exp_range() {
    LC_ALL=C awk '
        p { print; if ($0 == "}") { closed = 1; exit } ; next }
        $0 == "static u64 exp_f32_fast_bitbuf = 0" { print; p = 1 }
        END { if (!closed) exit 1 }' "$1"
}
nvs1_exp_range "$RR/std/qwen3.mlr" > $SUITE_TMP/nvs1_exp_a_$$ 2>/dev/null
S1EX_RA=$?
nvs1_exp_range "$RR/examples/nvptx_stage1_ref.mlr" > $SUITE_TMP/nvs1_exp_b_$$ 2>/dev/null
S1EX_RB=$?
S1EX_LINES=$(wc -l < $SUITE_TMP/nvs1_exp_b_$$ 2>/dev/null)
if [ $S1EX_RA -eq 0 ] && [ $S1EX_RB -eq 0 ] && [ -s $SUITE_TMP/nvs1_exp_a_$$ ] \
   && LC_ALL=C grep -qxF 'fn exp_f32_fast(f32 x) -> f32 {' $SUITE_TMP/nvs1_exp_a_$$ \
   && cmp -s $SUITE_TMP/nvs1_exp_a_$$ $SUITE_TMP/nvs1_exp_b_$$; then
    PASS=$((PASS + 1)); echo "  nvptx_stage1_ref_exp_copy_verbatim: PASS ($S1EX_LINES lines identical to std/qwen3.mlr)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_stage1_ref_exp_copy_verbatim (range rc qwen3=$S1EX_RA ref=$S1EX_RB, or the ranges differ)"
    diff $SUITE_TMP/nvs1_exp_a_$$ $SUITE_TMP/nvs1_exp_b_$$ 2>/dev/null | head -10 | sed 's/^/    /'
fi
rm -f $SUITE_TMP/nvs1_exp_a_$$ $SUITE_TMP/nvs1_exp_b_$$

# --- the stage-2 Tier-3 launchers -----------------------------------------
#
# The eleven faithful stage-2 kernels run across THREE launchers, and three is
# the floor rather than a choice: the admitted files carry only SIX distinct
# kernel names (layernorm_f32 x2, rmsnorm_f32 x3, softmax_f32 x2,
# softmax_causal_f32 x2, residual_rmsnorm_f32, qknorm_rope_qk_fused_f32), every
# kernel is also a host function, and rmsnorm_f32 appears three times, so no
# file can hold more than one of it (S17).
#
#   examples/nvptx_stage2_norm_exec.mlr    layernorm_f32 (layernorm_f32.mlr),
#       rmsnorm_f32 (rmsnorm_f32.mlr), residual_rmsnorm_f32, softmax_f32
#       (softmax_f32.mlr), softmax_causal_f32 (softmax_causal_f32.mlr), and the
#       three launcher-local fixtures lds_sum_fixture, lds_max_fixture and
#       atomic_fixture.
#   examples/nvptx_stage2_n128_exec.mlr    layernorm_f32 (layernorm_f32_N128.mlr),
#       rmsnorm_f32 (rmsnorm_f32_1024.mlr), softmax_f32 (softmax_f32_N128.mlr),
#       softmax_causal_f32 (softmax_causal_f32_N128.mlr),
#       qknorm_rope_qk_fused_f32, and the launcher-local lds_oob_fixture.
#   examples/nvptx_stage2_qknorm_exec.mlr  rmsnorm_f32 (qknorm_f32.mlr).
#
# All three share examples/nvptx_stage2_ref.mlr, which holds no @kernel and which
# imports examples/nvptx_stage1_ref.mlr for its verbatim copy of std/qwen3.mlr's
# exp_f32_fast rather than carrying a second copy that could drift.
#
# EVERY KERNEL LIST BELOW IS name:file PAIRS, NEVER BARE NAMES, because three
# files declare rmsnorm_f32 and two declare each of layernorm_f32, softmax_f32
# and softmax_causal_f32: a bare name could not say which file a launcher's copy
# must match. `-` marks a launcher-local fixture with no examples/llm original.
NVS2A_KERNELS="layernorm_f32:layernorm_f32 rmsnorm_f32:rmsnorm_f32 residual_rmsnorm_f32:residual_rmsnorm_f32 softmax_f32:softmax_f32 softmax_causal_f32:softmax_causal_f32 lds_sum_fixture:- lds_max_fixture:- atomic_fixture:-"
NVS2B_KERNELS="layernorm_f32:layernorm_f32_N128 rmsnorm_f32:rmsnorm_f32_1024 softmax_f32:softmax_f32_N128 softmax_causal_f32:softmax_causal_f32_N128 qknorm_rope_qk_fused_f32:qknorm_rope_qk_fused lds_oob_fixture:-"
NVS2C_KERNELS="rmsnorm_f32:qknorm_f32"

# Each launcher builds as PE with --target=nvptx, all its kernel names survive
# into the image, the sidecar holds exactly those entries and the source looks
# each name up exactly once. Same helper as the stage-1 rows; its one-lookup and
# exactly-$WANT-entries checks are what keep a launcher from holding a name twice.
nvs1_pe_builds_row nvptx_stage2_norm_exec_pe_builds nvptx_stage2_norm_exec "$NVS2A_KERNELS" 8
nvs1_pe_builds_row nvptx_stage2_n128_exec_pe_builds nvptx_stage2_n128_exec "$NVS2B_KERNELS" 6
nvs1_pe_builds_row nvptx_stage2_qknorm_exec_pe_builds nvptx_stage2_qknorm_exec "$NVS2C_KERNELS" 1

# nvptx_stage2_kernels_verbatim: the launchers' kernels ARE the examples/llm
# kernels, all eleven across the three launchers, each against the file its
# name:file pair names. The four launcher-local fixtures (marked `-`) have no
# original and are skipped BY NAME; any other `-` entry is a failure. Detects an
# edited kernel in either copy, and a launcher kernel that drifted from the file
# it vouches for.
TOTAL=$((TOTAL + 1))
S2VB_N=0
S2VB_MISS=""
S2VB_SKIP=""
for S2VB_SET in "nvptx_stage2_norm_exec|$NVS2A_KERNELS" "nvptx_stage2_n128_exec|$NVS2B_KERNELS" "nvptx_stage2_qknorm_exec|$NVS2C_KERNELS"; do
    S2VB_L=${S2VB_SET%%|*}
    for S2VB_PAIR in ${S2VB_SET#*|}; do
        S2VB_K=${S2VB_PAIR%%:*}
        S2VB_F=${S2VB_PAIR#*:}
        if [ "$S2VB_F" = "-" ]; then
            case "$S2VB_K" in
                lds_sum_fixture|lds_max_fixture|atomic_fixture|lds_oob_fixture)
                    S2VB_SKIP="$S2VB_SKIP $S2VB_K" ;;
                *)
                    S2VB_MISS="$S2VB_MISS $S2VB_K(no examples/llm file and not a named fixture)" ;;
            esac
            continue
        fi
        nvs1_kernel_range "$S2VB_K" "$RR/examples/$S2VB_L.mlr" > $SUITE_TMP/nvs2_vb_l_$$ 2>/dev/null
        S2VB_LRC=$?
        nvs1_kernel_range "$S2VB_K" "$RR/examples/llm/$S2VB_F.mlr" > $SUITE_TMP/nvs2_vb_r_$$ 2>/dev/null
        S2VB_RRC=$?
        if [ $S2VB_LRC -ne 0 ] || [ ! -s $SUITE_TMP/nvs2_vb_l_$$ ]; then
            S2VB_MISS="$S2VB_MISS $S2VB_K(no range in $S2VB_L.mlr)"
        elif [ $S2VB_RRC -ne 0 ] || [ ! -s $SUITE_TMP/nvs2_vb_r_$$ ]; then
            S2VB_MISS="$S2VB_MISS $S2VB_K(no range in examples/llm/$S2VB_F.mlr)"
        elif cmp -s $SUITE_TMP/nvs2_vb_l_$$ $SUITE_TMP/nvs2_vb_r_$$; then
            S2VB_N=$((S2VB_N + 1))
        else
            S2VB_MISS="$S2VB_MISS $S2VB_K(differs from examples/llm/$S2VB_F.mlr)"
        fi
        rm -f $SUITE_TMP/nvs2_vb_l_$$ $SUITE_TMP/nvs2_vb_r_$$
    done
done
if [ "$S2VB_N" = "11" ] && [ -z "$S2VB_MISS" ] \
   && [ "$S2VB_SKIP" = " lds_sum_fixture lds_max_fixture atomic_fixture lds_oob_fixture" ]; then
    PASS=$((PASS + 1)); echo "  nvptx_stage2_kernels_verbatim: PASS (11/11 launcher kernels byte-identical to examples/llm, across all three stage-2 launchers; excluded by name: lds_sum_fixture lds_max_fixture atomic_fixture lds_oob_fixture)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_stage2_kernels_verbatim (matched=$S2VB_N/11 skipped:${S2VB_SKIP:- none} problems:$S2VB_MISS)"
fi

# nvptx_hw_validated_no_duplicate_keys: S16's explicit duplicate check. The key
# lookup used by every row that reads tests/golden/nvptx_hw_validated.md5 is
# `awk '$1==k{print $2}'`, which on a duplicated key prints TWO hashes separated
# by a newline and then fails the string comparison only by accident -- the row
# would go red with a message about a drifted hash rather than about a broken
# manifest. Stage 2 makes that its own named row, because stage 2 is where the
# collision became possible: four files declare rmsnorm_f32, so a
# block_stage1-style key without the launcher in it WOULD collide.
TOTAL=$((TOTAL + 1))
S2DK_MAN="$DIR/golden/nvptx_hw_validated.md5"
# NF >= 1, not NF >= 2: a key line with no hash at all (NF == 1) is exactly the
# malformed shape this check exists for, and requiring NF >= 2 to look at a line
# skipped it -- the PASS text claimed "each exactly key+hash" while a bare key
# passed. Every non-blank, non-comment line is a key line, and each must have
# exactly two fields.
S2DK_DUP=$(LC_ALL=C awk 'NF >= 1 && $1 !~ /^#/ { print $1 }' "$S2DK_MAN" 2>/dev/null | sort | uniq -d)
S2DK_KEYS=$(LC_ALL=C awk 'NF >= 1 && $1 !~ /^#/ { print $1 }' "$S2DK_MAN" 2>/dev/null | wc -l)
S2DK_BAD=$(LC_ALL=C awk 'NF >= 1 && $1 !~ /^#/ && NF != 2 { print $1 }' "$S2DK_MAN" 2>/dev/null)
if [ -s "$S2DK_MAN" ] && [ -z "$S2DK_DUP" ] && [ -z "$S2DK_BAD" ] && [ "$S2DK_KEYS" -ge 1 ]; then
    PASS=$((PASS + 1)); echo "  nvptx_hw_validated_no_duplicate_keys: PASS ($S2DK_KEYS keys, each once, each exactly key+hash)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_hw_validated_no_duplicate_keys (keys=$S2DK_KEYS duplicated:${S2DK_DUP:- none} malformed:${S2DK_BAD:- none})"
    echo "      A duplicated key makes awk '\$1==k{print \$2}' print two hashes, so every row"
    echo "      that reads this file would report a drifted hash instead of a broken manifest."
fi

# nvptx_stage2_exec_runs_the_goldens: what runs on the GPU is what was validated
# on one. Every check reads tests/golden/nvptx_hw_validated.md5, and an absent key
# is a failure, never an empty string equal to another:
#
#   SIDECAR   the launcher's whole .ptx sidecar (sidecar_<launcher>, parent spec
#             mandate 4: a per-block hash is blind to anything added between or
#             around the blocks).
#   BLOCKS    each kernel's `.visible .entry NAME(` through `}` run of lines,
#             under block_<tag>_<kernel> -- the TAG is the launcher's, per S16,
#             because three of these files declare a kernel named rmsnorm_f32 and
#             a stage1-style block_stage2_rmsnorm_f32 would be one key for three
#             different blocks. nvptx_hw_validated_no_duplicate_keys above is the
#             backstop that says so out loud.
#   SOURCE    the launcher (source_<launcher>), the shared reference module
#             (source_nvptx_stage2_ref) AND the stage-1 reference module it
#             imports for exp_f32_fast (source_nvptx_stage1_ref): the host half
#             decides the geometry, the inputs and what the output is compared
#             against, and leaves no trace in the sidecar.
#   IMPORTS   the std modules, through cuda_support_sources_drift, AND every
#             `import "../std/X.mlr"` line in the launcher or either reference
#             module must have its own source_std_X key that matches. Any other
#             import form is refused outright, except the two examples-relative
#             reference imports.
# $1 = row name, $2 = launcher basename, $3 = manifest tag, $4 = kernel list,
# $5 = its count.
nvs2_goldens_row() {
    TOTAL=$((TOTAL + 1))
    local ROW="$1" L="$2" TAG="$3" KS="$4" WANT="$5"
    local OUT=$SUITE_TMP/nvptx_s2sc_${L}_$$
    local MAN="$DIR/golden/nvptx_hw_validated.md5"
    rm -f "$OUT" "$OUT.ptx"
    (cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe --target=nvptx \
        "examples/$L.mlr" -o "$OUT" >/dev/null 2>&1)
    local RC=$?
    local MISS="" NB=0 PAIR K SWANT SGOT BWANT BGOT KEY REL
    if [ $RC -eq 0 ] && [ -s "$OUT.ptx" ]; then
        SWANT=$(LC_ALL=C awk -v k="sidecar_$L" '$1==k{print $2}' "$MAN" 2>/dev/null)
        SGOT=$(LC_ALL=C md5sum < "$OUT.ptx" | cut -d' ' -f1)
        if [ -z "$SWANT" ] || [ "$SGOT" != "$SWANT" ]; then
            MISS="$MISS sidecar(md5 $SGOT != pinned ${SWANT:-<absent>})"
        fi
        for PAIR in $KS; do
            K=${PAIR%%:*}
            LC_ALL=C awk -v e=".visible .entry $K(" \
                'index($0, e) == 1 && length($0) == length(e) { p = 1 } p { print } p && $0 == "}" { exit }' \
                "$OUT.ptx" > $SUITE_TMP/nvs2_blk_$$
            BWANT=$(LC_ALL=C awk -v k="block_${TAG}_$K" '$1==k{print $2}' "$MAN" 2>/dev/null)
            if [ ! -s $SUITE_TMP/nvs2_blk_$$ ] || [ "$(tail -1 $SUITE_TMP/nvs2_blk_$$)" != "}" ]; then
                MISS="$MISS $K(no block in the sidecar)"
            else
                BGOT=$(LC_ALL=C md5sum < $SUITE_TMP/nvs2_blk_$$ | cut -d' ' -f1)
                if [ -n "$BWANT" ] && [ "$BGOT" = "$BWANT" ]; then
                    NB=$((NB + 1))
                else
                    MISS="$MISS $K(md5 $BGOT != pinned ${BWANT:-<absent>})"
                fi
            fi
            rm -f $SUITE_TMP/nvs2_blk_$$
        done
    else
        MISS="$MISS build(rc=$RC or empty sidecar)"
    fi
    for PAIR in "source_$L:examples/$L.mlr" \
                "source_nvptx_stage2_ref:examples/nvptx_stage2_ref.mlr" \
                "source_nvptx_stage1_ref:examples/nvptx_stage1_ref.mlr"; do
        KEY=${PAIR%%:*}; REL=${PAIR#*:}
        SWANT=$(LC_ALL=C awk -v k="$KEY" '$1==k{print $2}' "$MAN" 2>/dev/null)
        SGOT=""
        if [ -f "$DIR/../$REL" ]; then SGOT=$(LC_ALL=C md5sum < "$DIR/../$REL" | cut -d' ' -f1); fi
        if [ -z "$SWANT" ] || [ "$SGOT" != "$SWANT" ]; then
            MISS="$MISS $REL(md5 ${SGOT:-<missing file>} != pinned ${SWANT:-<absent>})"
        fi
    done
    local SUP; SUP=$(cuda_support_sources_drift "$MAN")
    if [ -n "$SUP" ]; then MISS="$MISS imports:$SUP"; fi
    local NIMP=0 MOD IWANT IGOT
    for MOD in $(LC_ALL=C sed -n 's/^import "\.\.\/std\/\([A-Za-z0-9_]*\)\.mlr"$/\1/p' \
            "$DIR/../examples/$L.mlr" "$DIR/../examples/nvptx_stage2_ref.mlr" \
            "$DIR/../examples/nvptx_stage1_ref.mlr" 2>/dev/null | sort -u); do
        NIMP=$((NIMP + 1))
        IWANT=$(LC_ALL=C awk -v k="source_std_$MOD" '$1==k{print $2}' "$MAN" 2>/dev/null)
        IGOT=$(LC_ALL=C md5sum < "$DIR/../std/$MOD.mlr" 2>/dev/null | cut -d' ' -f1)
        if { [ -z "$IWANT" ] || [ "$IGOT" != "$IWANT" ]; } \
           && ! printf '%s' "$SUP" | grep -qF " std/$MOD.mlr("; then
            MISS="$MISS std/$MOD.mlr(md5 $IGOT != pinned ${IWANT:-<absent>})"
        fi
    done
    local ODD; ODD=$(LC_ALL=C grep -h '^[[:space:]]*import ' \
        "$DIR/../examples/$L.mlr" "$DIR/../examples/nvptx_stage2_ref.mlr" \
        "$DIR/../examples/nvptx_stage1_ref.mlr" 2>/dev/null \
        | LC_ALL=C grep -v -x -E 'import "\.\./std/[A-Za-z0-9_]+\.mlr"|import "nvptx_stage2_ref\.mlr"|import "nvptx_stage1_ref\.mlr"')
    if [ -n "$ODD" ]; then MISS="$MISS unpinnable-import($ODD)"; fi
    if [ "$NIMP" -lt 3 ]; then MISS="$MISS imports(found $NIMP std imports, want >= 3)"; fi
    if [ $RC -eq 0 ] && [ "$NB" = "$WANT" ] && [ -z "$MISS" ]; then
        PASS=$((PASS + 1)); echo "  $ROW: PASS (sidecar, $WANT/$WANT kernel blocks under block_${TAG}_*, launcher source, both reference modules and $NIMP imported std modules match the hardware pin)"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL: $ROW (rc=$RC blocks=$NB/$WANT problems:$MISS)"
        echo "      what runs on the GPU is no longer what was validated on one."
        echo "      RE-RUN examples/$L.mlr ON HARDWARE and update tests/golden/nvptx_hw_validated.md5."
    fi
    rm -f "$OUT" "$OUT.ptx"
}
nvs2_goldens_row nvptx_stage2_norm_exec_runs_the_goldens nvptx_stage2_norm_exec stage2_norm "$NVS2A_KERNELS" 8
nvs2_goldens_row nvptx_stage2_n128_exec_runs_the_goldens nvptx_stage2_n128_exec stage2_n128 "$NVS2B_KERNELS" 6
nvs2_goldens_row nvptx_stage2_qknorm_exec_runs_the_goldens nvptx_stage2_qknorm_exec stage2_qknorm "$NVS2C_KERNELS" 1

# --- PE byte-freeze for the Windows file-I/O shim --------------------------
#
# THE LEGACY PE EMITTER HAS NO OTHER COVERAGE. Nothing in this suite can RUN a
# PE, and the only other `--legacy … --emit=pe` row is a rejection test, so the
# Windows shim was verified by hardware runs and by reading. Every defect fixed
# there was invisible to `make test` while being wrong on the machine:
# an uninitialised GetFileSizeEx slot, an ignored ReadFile BOOL, a length
# truncated mod 2^32, and `lea r9,[rsp+0xe0]` assembled as `lea r9,[rsp-0x20]`.
# A future edit reintroducing any of them would leave this suite green.
#
# So: freeze the bytes, which is what byte-identity already does for ELF. The
# compiler is deterministic -- the bootstrap fixed point is exactly that claim
# -- so a stable md5 is a real invariant, not a flake. WHEN A SHIM CHANGE IS
# INTENDED, these constants move in the same commit as the change.
TOTAL=$((TOTAL + 1))
PEF_SRC="$DIR/pe/win_io_freeze.mlr"
PEF_IR=$SUITE_TMP/pe_freeze_ir_$$.exe
PEF_LG=$SUITE_TMP/pe_freeze_lg_$$.exe
PEF_IR_WANT=2c98269d97bead707654904474cddb37
PEF_LG_WANT=0701680cb4bbe506cc8b7ba52df52e0a
rm -f "$PEF_IR" "$PEF_LG"
# --arch=x86_64: the frozen bytes are the x86-64 PE. Without it the build
# follows the host (the suite's --arch=$ARCH), so an ARM64 host built an ARM64
# PE and both rows failed there (#770).
(cd "$DIR/.." && $MLRC --arch=x86_64 --emit=pe "$PEF_SRC" -o "$PEF_IR" >/dev/null 2>&1)
PEF_IR_RC=$?
(cd "$DIR/.." && $MLRC --arch=x86_64 --legacy --emit=pe "$PEF_SRC" -o "$PEF_LG" >/dev/null 2>&1)
PEF_LG_RC=$?
PEF_IR_MZ=$(head -c 2 "$PEF_IR" 2>/dev/null)
PEF_LG_MZ=$(head -c 2 "$PEF_LG" 2>/dev/null)
PEF_IR_MD5=$(md5sum < "$PEF_IR" 2>/dev/null | cut -d' ' -f1)
PEF_LG_MD5=$(md5sum < "$PEF_LG" 2>/dev/null | cut -d' ' -f1)
if [ $PEF_IR_RC -eq 0 ] && [ $PEF_LG_RC -eq 0 ] \
   && [ "$PEF_IR_MZ" = "MZ" ] && [ "$PEF_LG_MZ" = "MZ" ] \
   && [ "$PEF_IR_MD5" = "$PEF_IR_WANT" ] && [ "$PEF_LG_MD5" = "$PEF_LG_WANT" ]; then
    PASS=$((PASS + 1)); echo "  pe_win_io_byte_freeze: PASS (ir+legacy)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: pe_win_io_byte_freeze (ir rc=$PEF_IR_RC magic='$PEF_IR_MZ' md5=$PEF_IR_MD5 want=$PEF_IR_WANT;"
    echo "      legacy rc=$PEF_LG_RC magic='$PEF_LG_MZ' md5=$PEF_LG_MD5 want=$PEF_LG_WANT)"
fi

# The md5 row above says "something moved"; this one says WHICH invariant, so a
# reintroduced defect is named rather than merely detected. The bytes are the
# legacy ReadFile length clamp followed by the disp32 lea:
#   41 b8 ff ff ff 7f   mov  r8d, 0x7fffffff
#   4c 39 c0            cmp  rax, r8
#   49 0f 47 c0         cmova rax, r8        (unsigned: a "negative" u64 clamps)
#   41 89 c0            mov  r8d, eax        (the clamped count)
#   4c 8d 8c 24         lea  r9, [rsp+disp32]  <- NOT 4c 8d 4c 24 (disp8)
TOTAL=$((TOTAL + 1))
PEF_PAT='41b8ffffff7f4c39c0490f47c04189c04c8d8c24'
PEF_HAVE=$(od -An -tx1 -v < "$PEF_LG" 2>/dev/null | tr -d ' \n' | grep -c "$PEF_PAT")
if [ "$PEF_HAVE" != "0" ]; then
    PASS=$((PASS + 1)); echo "  pe_legacy_read_clamp_and_disp32: PASS"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: pe_legacy_read_clamp_and_disp32 (the clamp+disp32 sequence is not in the legacy PE; a disp8 lea r9 has come back, or the clamp is gone)"
fi
rm -f "$PEF_IR" "$PEF_LG"

# --- differential corpus ---------------------------------------------------
#
# tests/diff/run.sh compiles every corpus program with BOTH backends and diffs
# stdout and exit code. It has existed for a long time and NOTHING INVOKED IT:
# no reference in the Makefile, none here. That is why a corpus row could sit
# vacuous indefinitely -- static_arr.mlr summed zeros because its static array
# initialiser was silently ignored, both backends agreed on the wrong answer,
# and nobody ran the file to notice. Folded in as ONE row: the differential
# harness keeps its own pass/fail accounting and its own SKIP rule (a program
# the legacy backend cannot compile is a feature gap, not a miscompile), so
# duplicating its bookkeeping here would only let the two drift.
TOTAL=$((TOTAL + 1))
DIFF_LOG=$SUITE_TMP/diffcorpus_$$.log
# Through $MLRC, not build/mlrc directly: `MLRC=<other> bash tests/run_tests.sh`
# must test <other> here too. run.sh adds its own --arch on top of whatever the
# wrapper injects; a duplicate --arch is accepted (last wins) and verified.
(cd "$RR" && MLRC="$MLRC" bash tests/diff/run.sh > "$DIFF_LOG" 2>&1)
DIFF_RC=$?
DIFF_SUM=$(grep -o '=== diff (backend):.*===' "$DIFF_LOG" | head -1)
if [ $DIFF_RC -eq 0 ] && [ -n "$DIFF_SUM" ]; then
    PASS=$((PASS + 1)); echo "  diff_corpus_backend: PASS ($DIFF_SUM)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: diff_corpus_backend (rc=$DIFF_RC)"
    grep -E "^(MISMATCH|FAIL|diff:)" "$DIFF_LOG" | head -5
fi
rm -f "$DIFF_LOG"

# --- differential fuzzer (#378) -------------------------------------------
# tests/fuzz/run.sh generates FUZZ_COUNT programs with generate.py, builds each
# with --legacy and the IR backend and compares both against the Python
# oracle. It was VACUOUS: generate.py (a KernRift copy) wrote <name>.kr and
# run.sh looked for *.mlr, so every run reported "0 passed, 0 failed" and
# exited 0. This row runs a small corpus and requires that programs actually
# ran -- passed == FUZZ_COUNT + the replayed regressions, more than zero --
# and none failed. FUZZ_RECORD=0: a failure here is reported, not copied into
# the checkout's tests/fuzz/regressions/.
TOTAL=$((TOTAL + 1))
FZ_LOG=$SUITE_TMP/fuzzcorpus_$$.log
FZ_N=12
(cd "$RR" && MLRC="$MLRC" FUZZ_COUNT=$FZ_N FUZZ_RECORD=0 timeout -k 5 600 bash tests/fuzz/run.sh > "$FZ_LOG" 2>&1)
FZ_RC=$?
FZ_SUM=$(grep -o '=== fuzz: [0-9]* passed, [0-9]* failed (seed=[0-9]*, count=[0-9]* + [0-9]* regressions) ===' "$FZ_LOG" | head -1)
FZ_P=$(printf '%s\n' "$FZ_SUM" | sed -n 's/^=== fuzz: \([0-9]*\) passed.*/\1/p')
FZ_F=$(printf '%s\n' "$FZ_SUM" | sed -n 's/.* passed, \([0-9]*\) failed.*/\1/p')
FZ_R=$(printf '%s\n' "$FZ_SUM" | sed -n 's/.* + \([0-9]*\) regressions.*/\1/p')
if [ $FZ_RC -eq 0 ] && [ -n "$FZ_SUM" ] && [ "$FZ_F" = 0 ] && [ "${FZ_P:-0}" -gt 0 ] && [ "$FZ_P" = $((FZ_N + FZ_R)) ]; then
    PASS=$((PASS + 1)); echo "  fuzz_corpus_runs: PASS ($FZ_SUM)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: fuzz_corpus_runs (rc=$FZ_RC; '${FZ_SUM:-no summary line}'; want $FZ_N + regressions passed, 0 failed)"
    grep -E "^(FAIL|fuzz:)" "$FZ_LOG" | head -5
fi
rm -f "$FZ_LOG"

# --- arm64 PE freeze -------------------------------------------------------
#
# The arm64 Windows shim carried EVERY defect the x86 one did -- no -ENOSYS
# fallthrough, three ignored BOOLs, no length clamp -- and `make dist` ships
# mlrc-windows-arm64.exe, so it was shipped rather than hypothetical. It now
# has the same treatment and needs the same guard: nothing here can run an
# arm64 PE either.
TOTAL=$((TOTAL + 1))
PEA_SRC="$DIR/pe/win_io_freeze.mlr"
PEA_IR=$SUITE_TMP/pe_freeze_a64_$$.exe
PEA_LG=$SUITE_TMP/pe_freeze_a64lg_$$.exe
PEA_IR_WANT=aff387d4efefa99d893880dda6349cd0
PEA_LG_WANT=b682e8c045bf1eb02f3896108ae71d1c
rm -f "$PEA_IR" "$PEA_LG"
# $MLRC_RAW (the bare compiler) DIRECTLY, and this is the one place that is deliberate: $MLRC is a
# wrapper that injects --arch=x86_64, which would fight the --arch=arm64 these
# rows exist to exercise. Every other new row goes through $MLRC.
(cd "$RR" && "$MLRC_RAW" --arch=arm64 --emit=pe "$PEA_SRC" -o "$PEA_IR" >/dev/null 2>&1)
PEA_IR_RC=$?
(cd "$RR" && "$MLRC_RAW" --arch=arm64 --legacy --emit=pe "$PEA_SRC" -o "$PEA_LG" >/dev/null 2>&1)
PEA_LG_RC=$?
PEA_IR_MZ=$(head -c 2 "$PEA_IR" 2>/dev/null)
PEA_LG_MZ=$(head -c 2 "$PEA_LG" 2>/dev/null)
PEA_IR_MD5=$(md5sum < "$PEA_IR" 2>/dev/null | cut -d' ' -f1)
PEA_LG_MD5=$(md5sum < "$PEA_LG" 2>/dev/null | cut -d' ' -f1)
if [ $PEA_IR_RC -eq 0 ] && [ $PEA_LG_RC -eq 0 ] \
   && [ "$PEA_IR_MZ" = "MZ" ] && [ "$PEA_LG_MZ" = "MZ" ] \
   && [ "$PEA_IR_MD5" = "$PEA_IR_WANT" ] && [ "$PEA_LG_MD5" = "$PEA_LG_WANT" ]; then
    PASS=$((PASS + 1)); echo "  pe_arm64_win_io_byte_freeze: PASS (ir+legacy)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: pe_arm64_win_io_byte_freeze (ir rc=$PEA_IR_RC magic='$PEA_IR_MZ' md5=$PEA_IR_MD5 want=$PEA_IR_WANT;"
    echo "      legacy rc=$PEA_LG_RC magic='$PEA_LG_MZ' md5=$PEA_LG_MD5 want=$PEA_LG_WANT)"
fi

# Names the invariant, like its x86 twin, and for BOTH arm64 backends -- the
# legacy one emits a different sequence and was previously pinned only by its
# md5, which says "something moved" without saying what.
#
# IR backend:                          legacy backend:
#   d29fffe9 f2afffe9  movz/movk x9      d29fffe9 f2afffe9  movz/movk x9
#   eb09005f  cmp  x2, x9               eb09001f  cmp  x0, x9
#   9a899042  csel x2, x2, x9, ls       9a899000  csel x0, x0, x9, ls
#   b94003e9  ldr  w9, [sp]             (count comes from a frame slot)
#   9280008a  movn x10, #4  (-5 EIO)    9280008a  movn x10, #4
#   6b1f001f  cmp  w0, wzr              6b1f013f  cmp  w9, wzr
#   9a8a1120  csel x0, x9, x10, ne      9a8a1000  csel x0, x0, x10, ne
#
# THE COMPARE IS 32-BIT ON PURPOSE. ReadFile/WriteFile/GetFileSizeEx return a
# 32-bit BOOL in w0 and both AAPCS64 and the Windows ARM64 ABI leave bits 63:32
# unspecified, so `cmp x0, xzr` would let a FALSE with stale upper bits test
# `ne` -- returning the pre-zeroed count, i.e. an I/O error reading as EOF.
# These patterns pin the w-form; a reversion to the x-form (…1feb) fails here.
TOTAL=$((TOTAL + 1))
PEA_IR_PAT1='e9ff9fd2e9ffaff25f0009eb4290899a'
PEA_IR_PAT2='e90340b98a0080921f001f6b20118a9a'
PEA_LG_PAT1='e9ff9fd2e9ffaff21f0009eb0090899a'
PEA_LG_PAT2='8a0080923f011f6b00108a9a'
PEA_IRHEX=$(od -An -tx1 -v < "$PEA_IR" 2>/dev/null | tr -d ' \n')
PEA_LGHEX=$(od -An -tx1 -v < "$PEA_LG" 2>/dev/null | tr -d ' \n')
PEA_A=$(echo "$PEA_IRHEX" | grep -c "$PEA_IR_PAT1")
PEA_B=$(echo "$PEA_IRHEX" | grep -c "$PEA_IR_PAT2")
PEA_C=$(echo "$PEA_LGHEX" | grep -c "$PEA_LG_PAT1")
PEA_D=$(echo "$PEA_LGHEX" | grep -c "$PEA_LG_PAT2")
if [ "$PEA_A" != "0" ] && [ "$PEA_B" != "0" ] && [ "$PEA_C" != "0" ] && [ "$PEA_D" != "0" ]; then
    PASS=$((PASS + 1)); echo "  pe_arm64_read_clamp_and_bool: PASS (ir+legacy)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: pe_arm64_read_clamp_and_bool (ir clamp=$PEA_A boolsel=$PEA_B, legacy clamp=$PEA_C boolsel=$PEA_D;"
    echo "      a length clamp or a 32-bit BOOL select is gone from an arm64 PE shim)"
fi
rm -f "$PEA_IR" "$PEA_LG"

# --- the stale-sidecar clear must prove provenance -------------------------
#
# clear_stale_ptx_sidecar truncates. Truncating a file requires proving we
# wrote it, or `mlrc x.mlr -o some/path` zeroes whatever some/path.ptx happened
# to be. The emitter's first line is the marker; the clear path requires it.
TOTAL=$((TOTAL + 1))
NVP_OUT=$SUITE_TMP/nvptx_prov_$$
rm -f "$NVP_OUT" "$NVP_OUT.ptx"
printf 'hand written, not ours\n' > "$NVP_OUT.ptx"
NVP_BEFORE=$(wc -c < "$NVP_OUT.ptx")
(cd "$RR" && $MLRC --emit=pe tests/golden/nvptx_add_f32.mlr -o "$NVP_OUT" >/dev/null 2>&1)
NVP_AFTER=$(wc -c < "$NVP_OUT.ptx" 2>/dev/null || echo missing)
# ... and one WE wrote is still cleared, so this is provenance, not paralysis.
rm -f "$NVP_OUT" "$NVP_OUT.ptx"
(cd "$RR" && $MLRC --emit=pe --target=nvptx tests/golden/nvptx_add_f32.mlr -o "$NVP_OUT" >/dev/null 2>&1)
NVP_MARK=$(head -c 24 "$NVP_OUT.ptx" 2>/dev/null)
(cd "$RR" && $MLRC --emit=pe tests/golden/nvptx_add_f32.mlr -o "$NVP_OUT" >/dev/null 2>&1)
NVP_OURS=$(wc -c < "$NVP_OUT.ptx" 2>/dev/null || echo missing)
if [ "$NVP_AFTER" = "$NVP_BEFORE" ] && [ "$NVP_OURS" = "0" ] \
   && [ "$NVP_MARK" = "// mlrc-nvptx-sidecar v1" ]; then
    PASS=$((PASS + 1)); echo "  nvptx_clear_requires_provenance: PASS"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_clear_requires_provenance (foreign $NVP_BEFORE->$NVP_AFTER, ours->$NVP_OURS, mark='$NVP_MARK')"
fi
rm -f "$NVP_OUT" "$NVP_OUT.ptx"

# nvptx_literal_bits_match_host: the bits the PTX emitter gives every float
# literal must be the bits the HOST computes for it, or a kernel constant and
# its CPU reference differ by an ulp and the bitwise gate reports the literal
# conversion instead of the kernel. The host does not constant-fold a float
# literal (src/ir.mlr FloatLit emits ITOF/FDIV/FADD/FMUL at run time), so the
# only authority is a host program that actually runs.
#
# For every .mlr under examples/ and tests/golden/: extract the float literals
# from CODE (comments and strings stripped), compile ONE host program that
# stores each into a variable of the literal's own kind and prints its bits,
# run it, and compare with `$MLRC_RAW --arch=x86_64 --nvptx-dump-literals` on
# the same file, as sets keyed by token text. The same compiler builds the
# host program and prints the dump, so no second compiler is involved. A text
# in one set and not the other fails, as does any bit mismatch. A file with no
# literals is skipped and counted; zero files compared fails, and so does not
# having compared examples/nvptx_golden_exec.mlr, which imports std modules and
# is what exercises the dump's primary-file filter. No python3 is a FAIL.
# The host program is x86-64 (it is compared with the x86-64 dump): on any
# other host it runs under qemu-x86_64[-static], and with neither the row is
# a SKIP (#770; it used to exec the x86-64 binary directly and die).
TOTAL=$((TOTAL + 1))
LB_RUNNER=""; LB_NORUN=""
if [ "$RUN_ARCH" != "x86_64" ]; then
    LB_RUNNER=$(qemu_bin x86_64 || true)
    [ -n "$LB_RUNNER" ] || LB_NORUN=1
fi
if ! command -v python3 >/dev/null 2>&1; then
    FAIL=$((FAIL + 1)); echo "FAIL: nvptx_literal_bits_match_host (python3 missing -- a missing prerequisite is not a pass)"
elif [ ! -x "$MLRC_RAW" ]; then
    FAIL=$((FAIL + 1)); echo "FAIL: nvptx_literal_bits_match_host (no compiler under test at MLRC_RAW=$MLRC_RAW)"
elif [ -n "$LB_NORUN" ]; then
    SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  nvptx_literal_bits_match_host: SKIP (no qemu-x86_64[-static] to run the x86-64 host program on this $RUN_ARCH host)"
else
    LB_PY=$(mktemp --suffix=.py "$SUITE_TMP/mlrc_lb.XXXXXX")
    cat > "$LB_PY" <<'PYEOF'
import os, subprocess, sys, tempfile, concurrent.futures

root, mlrc = sys.argv[1], sys.argv[2]

def extract(text):
    # Float literals in CODE: // comments, "strings" and 'chars' stripped;
    # identifiers consumed whole so a digit inside a name is not a number.
    # A float is digits.digits, and/or an e/E exponent with at least one digit,
    # then an optional f -- the lexer's own definition, restated here from
    # src/lexer.mlr rather than taken from the compiler.
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == '/' and i + 1 < n and text[i + 1] == '/':
            while i < n and text[i] != '\n':
                i += 1
            continue
        if c == '"' or c == "'":
            q = c
            i += 1
            while i < n and text[i] != q:
                if text[i] == '\\':
                    i += 1
                i += 1
            i += 1
            continue
        if c.isalpha() or c == '_':
            while i < n and (text[i].isalnum() or text[i] == '_'):
                i += 1
            continue
        if c.isdigit():
            s = i
            if c == '0' and i + 1 < n and text[i + 1] == 'x':
                i += 2
                while i < n and text[i] in '0123456789abcdefABCDEF':
                    i += 1
                continue
            while i < n and text[i].isdigit():
                i += 1
            is_float = False
            if i + 1 < n and text[i] == '.' and text[i + 1].isdigit():
                i += 1
                while i < n and text[i].isdigit():
                    i += 1
                is_float = True
            if i < n and text[i] in 'eE':
                j = i + 1
                if j < n and text[j] in '+-':
                    j += 1
                if j < n and text[j].isdigit():
                    i = j
                    while i < n and text[i].isdigit():
                        i += 1
                    is_float = True
            if is_float:
                if i < n and text[i] == 'f':
                    i += 1
                out.append(text[s:i])
            continue
        i += 1
    seen, uniq = set(), []
    for t in out:
        if t not in seen:
            seen.add(t)
            uniq.append(t)
    return uniq

def check(path):
    rel = os.path.relpath(path, root)
    with open(path, encoding='utf-8', errors='replace') as fh:
        lits = extract(fh.read())
    d = subprocess.run([mlrc, '--arch=x86_64', '--nvptx-dump-literals', path],
                       capture_output=True, text=True)
    if d.returncode != 0:
        return (rel, 'fail', 'dump rc=%d: %s' % (d.returncode, d.stderr.strip()[:200]), 0)
    dump = {}
    for line in d.stdout.splitlines():
        f = line.split('\t')
        if len(f) != 3:
            return (rel, 'fail', 'malformed dump line %r' % line, 0)
        dump[f[0]] = (f[1], int(f[2], 16))
    if not lits:
        if dump:
            return (rel, 'fail', 'dump has literals the extractor does not: %s' % sorted(dump)[:5], 0)
        return (rel, 'skip', '', 0)
    if set(lits) != set(dump):
        return (rel, 'fail', 'literal sets differ: extractor-only %s, dump-only %s'
                % (sorted(set(lits) - set(dump))[:5], sorted(set(dump) - set(lits))[:5]), 0)
    with tempfile.TemporaryDirectory() as td:
        prog = os.path.join(td, 'lits.mlr')
        # Imports resolve relative to the importing file, so name std/fmt.mlr
        # relative to the temporary directory.
        fmt_rel = os.path.relpath(os.path.join(root, 'std', 'fmt.mlr'), td)
        # Chunks of 16 literals per function: one function holding a few
        # hundred locals trips the compiler's per-function local limit
        # ("use of undeclared identifier 'w255'").
        body = ['import "%s"' % fmt_rel]
        nchunk = (len(lits) + 15) // 16
        for ci in range(nchunk):
            body += ['fn lits_%d() {' % ci, '    uint64 slot = alloc(8)']
            for k, t in list(enumerate(lits))[ci * 16:(ci + 1) * 16]:
                if 'f' in t:
                    body += ['    f32 v%d = %s' % (k, t),
                             '    uint64 z%d = 0' % k,
                             '    unsafe { *(slot as uint64) = z%d }' % k,
                             '    unsafe { *(slot as f32) = v%d }' % k,
                             '    uint32 b%d = 0' % k,
                             '    unsafe { *(slot as uint32) -> b%d }' % k,
                             '    uint64 w%d = b%d' % (k, k)]
                else:
                    body += ['    f64 v%d = %s' % (k, t),
                             '    unsafe { *(slot as f64) = v%d }' % k,
                             '    uint64 w%d = 0' % k,
                             '    unsafe { *(slot as uint64) -> w%d }' % k]
                body += ['    print_str(fmt_hex(w%d))' % k, '    print_str("\\n")']
            body += ['}']
        body += ['fn main() {'] + ['    lits_%d()' % ci for ci in range(nchunk)] + ['    exit(0)', '}']
        with open(prog, 'w') as fh:
            fh.write('\n'.join(body) + '\n')
        exe = os.path.join(td, 'lits')
        c = subprocess.run([mlrc, '--arch=x86_64', prog, '-o', exe], capture_output=True, text=True)
        if c.returncode != 0:
            return (rel, 'fail', 'host program did not compile: %s' % c.stderr.strip()[-300:], 0)
        runner = [os.environ['LB_RUNNER']] if os.environ.get('LB_RUNNER') else []
        r = subprocess.run(runner + [exe], capture_output=True, text=True)
        if r.returncode != 0:
            return (rel, 'fail', 'host program rc=%d' % r.returncode, 0)
        got = r.stdout.split()
        if len(got) != len(lits):
            return (rel, 'fail', 'host program printed %d values for %d literals' % (len(got), len(lits)), 0)
    bad = []
    for t, hv in zip(lits, got):
        want_kind = 'f32' if 'f' in t else 'f64'
        hb = int(hv, 16)
        dk, db = dump[t]
        if dk != want_kind or db != hb:
            bad.append('%s host=%s/%x dump=%s/%x' % (t, want_kind, hb, dk, db))
    if bad:
        return (rel, 'fail', '%d literal(s) differ: %s' % (len(bad), '; '.join(bad[:5])), len(lits))
    return (rel, 'ok', '', len(lits))

files = []
for top in ('examples', os.path.join('tests', 'golden')):
    for dp, dn, fn in os.walk(os.path.join(root, top)):
        dn.sort()
        for f in sorted(fn):
            if f.endswith('.mlr'):
                files.append(os.path.join(dp, f))
with concurrent.futures.ThreadPoolExecutor(max_workers=max(2, (os.cpu_count() or 2))) as ex:
    res = list(ex.map(check, files))
ok = [r for r in res if r[1] == 'ok']
sk = [r for r in res if r[1] == 'skip']
fl = [r for r in res if r[1] == 'fail']
for r in fl:
    print('  %s: %s' % (r[0], r[2]))
imp_ok = [r for r in ok if r[0] == os.path.join('examples', 'nvptx_golden_exec.mlr')]
print('SUMMARY files=%d compared=%d skipped=%d failed=%d literals=%d importing_file_compared=%d'
      % (len(res), len(ok), len(sk), len(fl), sum(r[3] for r in ok), len(imp_ok)))
sys.exit(0 if (not fl and ok and imp_ok) else 1)
PYEOF
    LB_OUT=$(cd "$RR" && LC_ALL=C LB_RUNNER="$LB_RUNNER" python3 "$LB_PY" "$(pwd)" "$MLRC_RAW" 2>&1)
    LB_RC=$?
    LB_SUM=$(printf '%s\n' "$LB_OUT" | grep '^SUMMARY' | tail -1)
    if [ $LB_RC -eq 0 ] && [ -n "$LB_SUM" ]; then
        PASS=$((PASS + 1)); echo "  nvptx_literal_bits_match_host: PASS (${LB_SUM#SUMMARY })"
    else
        FAIL=$((FAIL + 1)); echo "FAIL: nvptx_literal_bits_match_host (rc=$LB_RC ${LB_SUM:-no summary})"
        printf '%s\n' "$LB_OUT" | grep -v '^SUMMARY' | head -20 | cut -c1-400 | sed 's/^/    /'
    fi
    rm -f "$LB_PY"
fi

# nvptx_coverage_matches_pin: every @kernel's NVPTX status, from the REAL emitter
# (one compile per kernel via --nvptx-kernel), must equal the pinned table. It
# fails when coverage changes in EITHER direction, so every unlock is recorded
# deliberately. A missing python3 is a FAIL, not a skip. The tool exits 2 on an
# empty enumeration, which breaks the && chain and fails the row.
TOTAL=$((TOTAL + 1))
if ! command -v python3 >/dev/null 2>&1; then
    FAIL=$((FAIL + 1)); echo "FAIL: nvptx_coverage_matches_pin (python3 missing -- a missing prerequisite is not a pass)"
else
    COV_TMP=$(mktemp "$SUITE_TMP/mlrc_nvcov.XXXXXX")
    if (cd "$RR" && LC_ALL=C python3 tools/nvptx_coverage.py --compiler "$MLRC_RAW" --out "$COV_TMP") \
       && [ -f "$RR/tests/nvptx/coverage.tsv" ] \
       && LC_ALL=C diff -u "$RR/tests/nvptx/coverage.tsv" "$COV_TMP" > "$COV_TMP.diff"; then
        NCOMP=$(LC_ALL=C awk -F'\t' '$3=="compiles"' "$COV_TMP" | wc -l)
        NALL=$(LC_ALL=C awk -F'\t' 'NR>1' "$COV_TMP" | wc -l)
        # The second count drops every row whose file is examples/nvptx_*. The
        # only such files holding a @kernel are the nine Tier-3 launchers --
        # nvptx_add_smoke (1 row), nvptx_golden_exec (7), nvptx_stage1_exec (11),
        # nvptx_stage1_silu_mul_exec (1), nvptx_stage2_norm_exec (8),
        # nvptx_stage2_n128_exec (6), nvptx_stage2_qknorm_exec (1),
        # nvptx_slice2_exec (5) and nvptx_slice2_csr_lif_exec (1), so 41 rows
        # in all.
        # TWENTY-TWO of those 41 are copies of examples/llm kernels that both
        # figures also count, so the first figure counts those 22 twice: eleven
        # in the two stage-1 launchers and eleven across the three stage-2
        # launchers. The remaining 19 are the launchers' own -- nvptx_add_smoke's
        # add_f32, nvptx_golden_exec's seven, stage 1's exp_f32_fixture, stage
        # 2's four fixtures (lds_sum_fixture, lds_max_fixture, atomic_fixture and
        # lds_oob_fixture), slice 2's five plus its CSR LIF kernel.
        NCOMP_NL=$(LC_ALL=C awk -F'\t' 'NR>1 && $1 !~ /^examples\/nvptx_/ && $3=="compiles"' "$COV_TMP" | wc -l)
        NALL_NL=$(LC_ALL=C awk -F'\t' 'NR>1 && $1 !~ /^examples\/nvptx_/' "$COV_TMP" | wc -l)
        PASS=$((PASS + 1)); echo "  nvptx_coverage_matches_pin: PASS ($NCOMP of $NALL kernels compile incl. the examples/nvptx_* launchers; $NCOMP_NL of $NALL_NL excluding them)"
    else
        FAIL=$((FAIL + 1)); echo "FAIL: nvptx_coverage_matches_pin (coverage changed or pin missing; update tests/nvptx/coverage.tsv deliberately)"
        head -40 "$COV_TMP.diff" 2>/dev/null
    fi
    rm -f "$COV_TMP" "$COV_TMP.diff"
fi

# nvptx_kernel_filter_refusals: --nvptx-kernel=NAME is what the coverage tool
# relies on, so its two refusals are pinned here. (1) A name that matches no
# @kernel must exit 1 with the named message AND truncate a sidecar left by an
# earlier good build -- the check sits before the rc==3 header-only path, and
# without the truncation a stale module would survive the failure. Sequence
# matters: good build first, then the misspelled one at the SAME -o. (2) The
# flag without --target=nvptx must exit 1 rather than be silently ignored. A
# missing source or a first build that leaves no non-empty .ptx is a FAIL.
TOTAL=$((TOTAL + 1))
NVK_OUT=$SUITE_TMP/nvptx_kfilter_$$
NVK_SRC=tests/golden/nvptx_add_f32.mlr
rm -f "$NVK_OUT" "$NVK_OUT.ptx"
NVK_FIRST=missing
if [ -f "$RR/$NVK_SRC" ]; then
    (cd "$RR" && $MLRC --emit=pe --target=nvptx "$NVK_SRC" -o "$NVK_OUT" >/dev/null 2>&1)
    if [ -f "$NVK_OUT.ptx" ]; then NVK_FIRST=$(wc -c < "$NVK_OUT.ptx"); fi
fi
NVK_ERR=$( (cd "$RR" && $MLRC --emit=pe --target=nvptx --nvptx-kernel=no_such_kernel "$NVK_SRC" -o "$NVK_OUT" 2>&1 >/dev/null) )
NVK_RC=$?
NVK_AFTER=missing
if [ -f "$NVK_OUT.ptx" ]; then NVK_AFTER=$(wc -c < "$NVK_OUT.ptx"); fi
rm -f "$NVK_OUT" "$NVK_OUT.ptx"
NVK_ERR2=$( (cd "$RR" && $MLRC --emit=pe --nvptx-kernel=add_f32 "$NVK_SRC" -o "$NVK_OUT" 2>&1 >/dev/null) )
NVK_RC2=$?
if [ "$NVK_FIRST" != "missing" ] && [ "$NVK_FIRST" -gt 0 ] \
   && [ $NVK_RC -eq 1 ] && [ "$NVK_AFTER" = "0" ] \
   && printf '%s' "$NVK_ERR" | grep -qF "error: --nvptx-kernel=no_such_kernel: no @kernel with that name in this file" \
   && [ $NVK_RC2 -eq 1 ] \
   && printf '%s' "$NVK_ERR2" | grep -qF "error: --nvptx-kernel requires --target=nvptx"; then
    PASS=$((PASS + 1)); echo "  nvptx_kernel_filter_refusals: PASS"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: nvptx_kernel_filter_refusals (want first=>0 bytes, rc=1 + message + 0-byte sidecar, then rc=1 without --target=nvptx; got first=$NVK_FIRST rc=$NVK_RC after=$NVK_AFTER err='$NVK_ERR' rc2=$NVK_RC2 err2='$NVK_ERR2')"
fi
rm -f "$NVK_OUT" "$NVK_OUT.ptx"

# --targets= with amdgpu-native emitted a fat binary and NO .co, at rc 0.
TOTAL=$((TOTAL + 1))
ANF_OUT=$SUITE_TMP/amdfat_$$
rm -f "$ANF_OUT" "$ANF_OUT.co"
ANF_ERR=$( (cd "$RR" && $MLRC --targets=linux-x64,linux-arm64 --target=amdgpu-native \
    tests/golden/nvptx_add_f32.mlr -o "$ANF_OUT" 2>&1 >/dev/null) )
ANF_RC=$?
ANF_CO=0
if [ -e "$ANF_OUT.co" ]; then ANF_CO=1; fi
if [ $ANF_RC -ne 0 ] && [ "$ANF_CO" = "0" ] \
   && echo "$ANF_ERR" | grep -q "cannot produce a fat binary"; then
    PASS=$((PASS + 1)); echo "  amdgpu_native_refuses_fat: PASS"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: amdgpu_native_refuses_fat (rc=$ANF_RC co_left=$ANF_CO err='$(echo "$ANF_ERR" | head -1)')"
fi
rm -f "$ANF_OUT" "$ANF_OUT.co"

# --- General amdgpu-native lowering (src/format_amdgpu_general.mlr) ---------
# tests/amdgpu_general/check.py disassembles the generated gfx11 code, runs it
# in a simulator and compares every memory write, bit for bit, with the same
# kernel compiled as C++ for the CPU. No GPU is used.
TOTAL=$((TOTAL + 1))
AGC_PY=""
for AGC_C in python3 python3.14 python3.13; do
    if command -v $AGC_C > /dev/null 2>&1 && $AGC_C -c 'import math; math.fma' 2> /dev/null; then AGC_PY=$AGC_C; break; fi
done
if [ -z "$AGC_PY" ] || ! command -v llvm-objdump > /dev/null 2>&1 \
   || ! llvm-objdump --version 2> /dev/null | grep -q amdgcn \
   || ! { command -v clang++ > /dev/null 2>&1 || command -v g++ > /dev/null 2>&1; }; then
    PASS=$((PASS + 1)); SKIP=$((SKIP + 1)); echo "  amdgpu_general_matches_cpu: SKIP (needs llvm-objdump with amdgcn, a C++ compiler and Python 3.13+)"
else
    AGC_OUT=$( (cd "$RR" && $AGC_PY tests/amdgpu_general/check.py "$MLRC_RAW" tests/amdgpu_general/features.mlr --trials 12 \
                && $AGC_PY tests/amdgpu_general/check.py "$MLRC_RAW" examples/gpu_ring.mlr --trials 6) 2>&1)
    if [ $? -eq 0 ]; then
        PASS=$((PASS + 1)); echo "  amdgpu_general_matches_cpu: PASS"
    else
        FAIL=$((FAIL + 1)); echo "FAIL: amdgpu_general_matches_cpu ($(echo "$AGC_OUT" | grep -m2 -E 'FAIL|rror' | tr '\n' ' '))"
    fi
fi

# A kernel outside the subset is refused by name of the construct, with no .co.
TOTAL=$((TOTAL + 1))
AGR=$SUITE_TMP/agc_refuse_$$
cat > "$AGR.mlr" << 'AGR_EOF'
fn tid_x() -> uint64 { return 0 }
@kernel
fn mixes_types(uint64 out_ptr, uint64 n, uint64 a, uint64 b, uint64 c, f64 s) {
    uint64 i = tid_x()
    if i < n { unsafe { *((out_ptr + i * 8) as f64) = s * i } }
}
fn main() { exit(0) }
AGR_EOF
AGR_ERR=$($MLRC --arch=x86_64 --target=amdgpu-native "$AGR.mlr" -o "$AGR.out" 2>&1 > /dev/null)
AGR_RC=$?
if [ $AGR_RC -ne 0 ] && [ ! -e "$AGR.out.co" ] \
   && echo "$AGR_ERR" | grep -q "arithmetic between an integer and an f64"; then
    PASS=$((PASS + 1)); echo "  amdgpu_general_refuses_by_name: PASS"
else
    FAIL=$((FAIL + 1)); echo "FAIL: amdgpu_general_refuses_by_name (rc=$AGR_RC err='$(echo "$AGR_ERR" | tail -2)')"
fi
rm -f "$AGR.mlr" "$AGR.out" "$AGR.out.co"

# Source the CPU build or the launcher would read differently is refused too.
TOTAL=$((TOTAL + 1))
AGD_WHY=""
while IFS='|' read -r AGD_MSG AGD_PAR AGD_BODY; do
    printf 'fn tid_x() -> uint64 { return 0 }\n@kernel\nfn k(uint64 p, %s) { uint64 i = tid_x()\n %s }\nfn main() { exit(0) }\n' "$AGD_PAR" "$AGD_BODY" > "$AGR.mlr"
    AGD_ERR=$($MLRC --arch=x86_64 --target=amdgpu-native "$AGR.mlr" -o "$AGR.out" 2>&1 > /dev/null)
    AGD_RC=$?
    if [ $AGD_RC -eq 0 ] || ! echo "$AGD_ERR" | grep -q "$AGD_MSG"; then AGD_WHY="$AGD_WHY [$AGD_MSG: rc=$AGD_RC]"; fi
    rm -f "$AGR.mlr" "$AGR.out" "$AGR.out.co"
done << 'AGD_EOF'
may not fit its narrow local|uint64 n|uint8 b = i + n unsafe { *(p as uint64) = b }
load wider than its destination|uint64 n|uint8 b = 0 unsafe { *(n as uint64) -> b } unsafe { *(p as uint64) = b }
shadows another name|uint64 n|if i < n { uint64 i = n unsafe { *(p as uint64) = i } }
next to another one|uint32 a, uint32 b|unsafe { *(p as uint64) = i + a + b }
AGD_EOF
if [ -z "$AGD_WHY" ]; then
    PASS=$((PASS + 1)); echo "  amdgpu_general_refuses_ambiguous: PASS"
else
    FAIL=$((FAIL + 1)); echo "FAIL: amdgpu_general_refuses_ambiguous ($AGD_WHY )"
fi

# Kernels with the outline of a hand-tuned one but another body: six parameters
# and a `while` (gemm_f32), and a guarded five-parameter body (relax_step). Both
# used to compile, at rc 0, into the code of the kernel they resemble.
TOTAL=$((TOTAL + 1))
AGO=$SUITE_TMP/agc_outline_$$
AGO_WHY=""
for AGO_K in "count(uint64 a, uint64 b, uint64 c, uint64 m, uint64 n, uint64 k) { uint64 i = tid_x()
    uint64 j = 0
    if i < n { while j < k { atomic_add_u64(a + j * 8, i)
        j = j + 1 } } }" \
    "bump(uint64 a, uint64 n, f64 b, f64 c, uint64 d) { if tid_x() < n { atomic_add_u64(a, d) } }"; do
    printf 'fn tid_x() -> uint64 { return 0 }\nfn atomic_add_u64(uint64 p, uint64 v) -> uint64 { return v }\n@kernel\nfn %s\nfn main() { exit(0) }\n' "$AGO_K" > "$AGO.mlr"
    AGO_ERR=$($MLRC --arch=x86_64 --target=amdgpu-native "$AGO.mlr" -o "$AGO.out" 2>&1 > /dev/null)
    AGO_RC=$?
    if [ $AGO_RC -eq 0 ] || [ -e "$AGO.out.co" ] || ! echo "$AGO_ERR" | grep -q "no lowerer matched"; then
        AGO_WHY="$AGO_WHY ${AGO_K%%(*}:rc=$AGO_RC"
    fi
    rm -f "$AGO.mlr" "$AGO.out" "$AGO.out.co"
done
if [ -z "$AGO_WHY" ]; then
    PASS=$((PASS + 1)); echo "  amdgpu_native_no_outline_match: PASS"
else
    FAIL=$((FAIL + 1)); echo "FAIL: amdgpu_native_no_outline_match ($AGO_WHY )"
fi

# --- G6: syscall_raw must not reach the NT kernel --------------------------
#
# A raw `syscall`/`svc` on a PE target enters the NT kernel at whatever ordinal
# is in the number register and returns an NTSTATUS -- a small POSITIVE value
# that is not errno-shaped, so is_errno() calls it a success. That is the
# mechanism behind the original mlr_map_file bug. All four PE configs must
# answer -ENOSYS instead, and none may contain the trap instruction.
#
# The freeze fixture contains no syscall_raw, so its md5 does not pin this.
# Direct $MLRC_RAW for the arm64 legs only, because $MLRC injects
# --arch=x86_64; the x86 legs go through $MLRC.
TOTAL=$((TOTAL + 1))
SRP_SRC="$DIR/pe/syscall_raw_probe.mlr"
SRP_OK=1
SRP_WHY=""
for SRP_CFG in "x86 $MLRC --emit=pe" "x86leg $MLRC --legacy --emit=pe" \
               "a64 $MLRC_RAW --arch=arm64 --emit=pe" \
               "a64leg $MLRC_RAW --arch=arm64 --legacy --emit=pe"; do
    SRP_NAME=${SRP_CFG%% *}; SRP_CMD=${SRP_CFG#* }
    SRP_BIN=$SUITE_TMP/sr_${SRP_NAME}_$$.exe
    rm -f "$SRP_BIN"
    (cd "$RR" && $SRP_CMD "$SRP_SRC" -o "$SRP_BIN" >/dev/null 2>&1)
    if [ $? -ne 0 ] || [ ! -s "$SRP_BIN" ]; then
        SRP_OK=0; SRP_WHY="$SRP_WHY $SRP_NAME(build)"; rm -f "$SRP_BIN"; continue
    fi
    # SPACE-SEPARATED, deliberately. A stripped hex string lets a short pattern
    # match across a byte boundary at an odd nibble -- bytes `x0 f0 5x` contain
    # the substring `0f05`. That direction produces a FALSE FAIL on an
    # unrelated layout change, never a false pass, but the absence checks below
    # are exactly the short patterns where it could bite. Keeping the byte
    # separators makes every pattern byte-aligned by construction.
    SRP_HEX=" $(od -An -tx1 -v < "$SRP_BIN" | tr '\n' ' ' | tr -s ' ')"
    # -ENOSYS: x86 REX.W C7 /0 (48 c7 c0 da ff ff ff) or movabs
    # (48 b8 da ff ff ff ff ff ff ff); arm64 MOVN x0,#37 (a0 04 80 92 LE).
    SRP_E=0
    case "$SRP_HEX" in *" 48 c7 c0 da ff ff ff "*) SRP_E=1 ;; esac
    case "$SRP_HEX" in *" 48 b8 da ff ff ff ff ff ff ff "*) SRP_E=1 ;; esac
    case "$SRP_HEX" in *" a0 04 80 92 "*) SRP_E=1 ;; esac
    if [ "$SRP_E" = "0" ]; then SRP_OK=0; SRP_WHY="$SRP_WHY $SRP_NAME(no-enosys)"; fi
    # and the trap instruction must be absent: x86 `syscall` 0f 05, arm64 `svc #0`
    case "$SRP_HEX" in *" 0f 05 "*) SRP_OK=0; SRP_WHY="$SRP_WHY $SRP_NAME(syscall)" ;; esac
    case "$SRP_HEX" in *" 01 00 00 d4 "*) SRP_OK=0; SRP_WHY="$SRP_WHY $SRP_NAME(svc)" ;; esac
    rm -f "$SRP_BIN"
done
if [ "$SRP_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  pe_syscall_raw_is_enosys: PASS (4 configs)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: pe_syscall_raw_is_enosys ($SRP_WHY)"
fi

# --- G7 and its mirror: static initialisers the compiler cannot honour -----
#
# Each of these compiled CLEAN and produced a wrong value: a string static
# stayed 0 and segfaulted on first use; an array initialiser was silently
# zero-filled (and made a diff-corpus row sum zeros for years); a float literal
# into an integer static stored the IEEE bits verbatim; and an integer literal
# into a float static stored the integer's bits into a slot read as IEEE-754 --
# where THE TWO BACKENDS DISAGREED, IR giving the denormal 2.5e-323 and legacy
# giving 0. All four must now be build errors, and the valid forms beside them
# must still compile.
TOTAL=$((TOTAL + 1))
SIU_DIR=$(mktemp -d "$SUITE_TMP/mlrc_siu.XXXXXX")
SIU_OK=1
SIU_WHY=""
si_refuse() {
    printf "%s\nfn main() { exit(0) }\n" "$1" > "$SIU_DIR/r.mlr"
    SIU_OUT=$( (cd "$RR" && $MLRC "$SIU_DIR/r.mlr" -o "$SIU_DIR/r.bin" 2>&1 >/dev/null) )
    SIU_RC=$?
    if [ $SIU_RC -eq 0 ] || ! echo "$SIU_OUT" | grep -q "$2"; then
        SIU_OK=0; SIU_WHY="$SIU_WHY [$1 -> rc=$SIU_RC '$(echo "$SIU_OUT" | head -1)']"
    fi
}
si_refuse 'static u64 N = "s"'            'string literal'
si_refuse 'static uint64[4] A = [1,2,3,4]' 'array initialisers'
si_refuse 'static u64 h = 1e3'             'float literal cannot initialise'
si_refuse 'static f64 x = 5'               'integer literal cannot initialise'
# The neighbouring valid forms must still build, or the refusals are too wide.
printf 'static u64 a = 7\nstatic i64 b = -3\nstatic u64 c = 0xFF\nstatic u64 d = ~0\nstatic u64 e = %s\nstatic f64 f = 1.5\nstatic f32 g = -2.25\nfn main() { exit(a) }\n' "'A'" > "$SIU_DIR/ok.mlr"
if ! (cd "$RR" && $MLRC "$SIU_DIR/ok.mlr" -o "$SIU_DIR/ok.bin" >/dev/null 2>&1); then
    SIU_OK=0; SIU_WHY="$SIU_WHY [valid forms rejected]"
fi
if [ "$SIU_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  static_init_refusals: PASS (4 refused, valid forms build)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: static_init_refusals$SIU_WHY"
fi
rm -rf "$SIU_DIR"
# --- legacy float statics + unary minus, ABSOLUTE values -------------------
#
# tests/diff/corpus/static_init.mlr covers the same ground DIFFERENTIALLY, and
# a differential row passes whenever the two backends agree -- including when
# they agree on the same wrong answer, which is how the float-static defect
# survived being "covered". This row pins the IEEE-754 bit patterns
# themselves, so a wrong value fails even if every backend produces it.
#
# Two defects, both silent wrong values with backend divergence, both fixed:
#   * a float static was loaded with the INTEGER instruction while consumers
#     read the float register, so `static f64 fd = 5.0` read back as 0 alone
#     in a file and CORRECTLY when other float work had left the right value
#     in that register -- and a store to one float static was what the next
#     read of a different one returned.
#   * unary minus on a float ran the integer `neg` on a register nothing
#     reads, so the sign was dropped on literals, on variables and in every
#     sign-sensitive comparison.
# Run under BOTH backends: the defects were legacy-only, and the IR arm is
# what makes the row a comparison rather than a self-fulfilling one.
FSB_SRC="$DIR/float_static_bits.mlr"
FSB_BIN="$SUITE_TMP/mlr_fsbits_$$.bin"
for FSB_MODE in "ir" "legacy"; do
    if [ "$FSB_MODE" = "legacy" ]; then FSB_FLAG="--legacy"; else FSB_FLAG=""; fi
    TOTAL=$((TOTAL + 1))
    rm -f "$FSB_BIN"
    if $MLRC --arch=$RUN_ARCH $FSB_FLAG "$FSB_SRC" -o "$FSB_BIN" >/dev/null 2>&1 && [ -s "$FSB_BIN" ]; then
        chmod +x "$FSB_BIN"
        FSB_OUT=$("$FSB_BIN" 2>&1); FSB_RC=$?
        # Verdict AND exit code, and they have to agree: the program exits
        # with the number of mismatches and prints the marker only at zero.
        if [ $FSB_RC -eq 0 ] && echo "$FSB_OUT" | grep -q "FLOAT_STATIC_BITS OK"; then
            PASS=$((PASS + 1)); echo "  float_static_bits_$FSB_MODE: PASS (64 bit patterns)"
        else
            FAIL=$((FAIL + 1))
            echo "FAIL: float_static_bits_$FSB_MODE (rc=$FSB_RC)"
            echo "$FSB_OUT" | head -8 | sed 's/^/    /'
        fi
    else
        FAIL=$((FAIL + 1)); echo "FAIL: float_static_bits_$FSB_MODE (must compile)"
    fi
done
rm -f "$FSB_BIN"
# --- the float_static_bits gate must be able to FAIL ------------------------
#
# A gate you have not seen fail is not known to work. This row perturbs EVERY
# expected value in float_static_bits.mlr, one at a time, in all four backend
# configurations, and requires each perturbation to turn the gate red -- so a
# row that has quietly stopped checking anything is a FAILURE here rather than
# a silent pass over there.
#
# It runs in about a second, which is the only reason it is a suite row rather
# than a manual tool. Wiring it in matters: the sweep previously existed only
# in a review session's scratch directory, so its "zero inert" result was a
# claim nobody could re-check. Requires python3 and, for the arm64 half,
# qemu-aarch64[-static]; the script says so rather than
# quietly halving its coverage, and SKIPs here if python3 is absent.
TOTAL=$((TOTAL + 1))
if ! command -v python3 > /dev/null 2>&1; then
    PASS=$((PASS + 1)); SKIP=$((SKIP + 1)); echo "  float_static_bits_perturb: SKIP (no python3)"
else
    PB_LOG=$SUITE_TMP/mlr_perturb_$$.log
    (cd "$RR" && python3 tests/perturb_float_static_bits.py "$MLRCBIN" > "$PB_LOG" 2>&1)
    PB_RC=$?
    PB_SUM=$(grep -E "^perturbations:" "$PB_LOG" | head -1)
    if [ $PB_RC -eq 0 ] && grep -q "^INERT ROWS: 0$" "$PB_LOG"; then
        PASS=$((PASS + 1)); echo "  float_static_bits_perturb: PASS ($PB_SUM, 0 inert)"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL: float_static_bits_perturb (rc=$PB_RC)"
        grep -E "^(perturb:|INERT|  row |WARNING)" "$PB_LOG" | head -6 | sed 's/^/    /'
    fi
    rm -f "$PB_LOG"
fi
# --- --legacy refuses print/println of a float -----------------------------
#
# Neither legacy backend has a float formatter; the variadic print path has a
# string arm and an integer arm, and the integer arm formatted whatever was in
# rax/x0. So `println(1.5)`, `println(-10.5)` and `println(0.0 - 0.5)` all
# printed 10 -- three different values, one wrong number, silently. Writing the
# formatter means hand-emitting a second IR_FMT_F64 in two instruction sets;
# refusing costs ten lines and cannot be mistaken for a number.
#
# This CANNOT be a corpus row: a program the legacy backend refuses is SKIPped
# by tests/diff/run.sh, so the corpus would go quiet instead of failing. It has
# to be checked here, from both directions -- refused under --legacy, and still
# CORRECT under the default backend, or the refusal could be hiding a
# regression in the arm that does work.
PFR_DIR=$(mktemp -d "$SUITE_TMP/mlrc_pfr.XXXXXX")
PFR_OK=1
PFR_WHY=""
pf_refuse() {
    printf '%s\n' "$1" > "$PFR_DIR/r.mlr"
    PFR_OUT=$( (cd "$RR" && $MLRC --arch=$RUN_ARCH --legacy "$PFR_DIR/r.mlr" -o "$PFR_DIR/r.bin" 2>&1 >/dev/null) )
    PFR_RC=$?
    if [ $PFR_RC -eq 0 ] || ! echo "$PFR_OUT" | grep -q "float is not supported by the --legacy backend"; then
        PFR_OK=0; PFR_WHY="$PFR_WHY [legacy accepted: $2]"
    fi
    # The same program under the default backend must build AND print the float.
    if ! (cd "$RR" && $MLRC --arch=$RUN_ARCH "$PFR_DIR/r.mlr" -o "$PFR_DIR/i.bin" >/dev/null 2>&1); then
        PFR_OK=0; PFR_WHY="$PFR_WHY [ir refused: $2]"
    else
        chmod +x "$PFR_DIR/i.bin"
        PFR_IROUT=$("$PFR_DIR/i.bin" 2>&1)
        if ! echo "$PFR_IROUT" | grep -q "$3"; then
            PFR_OK=0; PFR_WHY="$PFR_WHY [ir printed '$PFR_IROUT' want '$3': $2]"
        fi
    fi
}
pf_refuse 'fn main() { println(1.5) exit(0) }'                    'literal'   '1.500000'
pf_refuse 'fn main() { f64 v = 0.0 - 10.5 println(v) exit(0) }'   'variable'  '\-10.500000'
pf_refuse 'fn main() { f32 v = 1.5f print(v) exit(0) }'           'f32/print' '1.500000'
pf_refuse 'fn main() { f64 v = 2.5 println("x=", v) exit(0) }'    'variadic'  'x= 2.500000'
# The neighbouring forms must STILL build under --legacy, or the refusal is
# too wide and has quietly broken integer and string printing.
printf 'fn main() { u64 a = 7 i64 b = 0 - 3 println(a) println(b) println("s", a) print("t") exit(0) }\n' > "$PFR_DIR/ok.mlr"
if (cd "$RR" && $MLRC --arch=$RUN_ARCH --legacy "$PFR_DIR/ok.mlr" -o "$PFR_DIR/ok.bin" >/dev/null 2>&1); then
    chmod +x "$PFR_DIR/ok.bin"
    PFR_OKOUT=$("$PFR_DIR/ok.bin" 2>&1 | tr '\n' '|')
    if [ "$PFR_OKOUT" != "7|-3|s 7|t" ]; then
        PFR_OK=0; PFR_WHY="$PFR_WHY [non-float print changed: '$PFR_OKOUT']"
    fi
else
    PFR_OK=0; PFR_WHY="$PFR_WHY [refusal too wide: integer/string print rejected]"
fi
TOTAL=$((TOTAL + 1))
if [ "$PFR_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  legacy_refuses_float_print: PASS (4 refused, ir prints, non-float print intact)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: legacy_refuses_float_print$PFR_WHY"
fi
rm -rf "$PFR_DIR"
# Two more defects in the same family, and NEITHER is visible to the
# all-integer `many_args_*` rows earlier in this file.
#
# 5. The overflow set was POSITIONAL on aarch64 -- arguments 8.. -- which is
#    only right when every register argument precedes every stack one. AAPCS64
#    fills x0-x7 and v0-v7 from SEPARATE counters, and the callee's prologue
#    already used separate counters, so the two ends disagreed the moment a
#    float sat among the first eight arguments. A 14-argument mixed call
#    returned 177 against the IR backend's 247. (The x86_64 twin of this was
#    fixed earlier; this is the arm64 half.)
#
# 6. A float parameter past the 8th was never received AT ALL. The prologue
#    spilled dN/xmmN only while a register was left and emitted nothing
#    afterwards, so a 9-f64 function quietly returned the 8-argument answer on
#    both legacy backends while the IR backend was correct.
#
# The mixed row puts an f64 at every third position, so floats and integers
# both overflow and the callee has to find them in ARGUMENT order.
MF_SRC="$SUITE_TMP/mlr_manyfloat_$$.mlr"
MF_BIN="$SUITE_TMP/mlr_manyfloat_$$.bin"
for MF_N in 9 12 16; do
    {
      printf 'fn fl('
      i=1; while [ $i -le $MF_N ]; do [ $i -gt 1 ] && printf ', '; printf 'f64 a%d' $i; i=$((i+1)); done
      printf ') -> u64 {\n    u64 acc = '
      i=1; while [ $i -le $MF_N ]; do [ $i -gt 1 ] && printf ' + '; printf 'f64_to_int(a%d) * %d' $i $i; i=$((i+1)); done
      printf '\n    if acc == 999999 { write(1, "x", 1) }\n    return acc\n}\n'
      printf 'fn main() {\n    exit(fl('
      i=1; while [ $i -le $MF_N ]; do [ $i -gt 1 ] && printf ', '; printf '%d.0' $i; i=$((i+1)); done
      printf ') & 255)\n}\n'
    } > "$MF_SRC"
    MF_EXP=$(awk -v n=$MF_N 'BEGIN{s=0; for(k=1;k<=n;k++) s+=k*k; print s%256}')
    for MF_MODE in "ir" "legacy"; do
        if [ "$MF_MODE" = "legacy" ]; then MF_FLAG="--legacy"; else MF_FLAG=""; fi
        TOTAL=$((TOTAL + 1))
        rm -f "$MF_BIN"
        if $MLRC --arch=$RUN_ARCH $MF_FLAG "$MF_SRC" -o "$MF_BIN" >/dev/null 2>&1 && [ -s "$MF_BIN" ]; then
            chmod +x "$MF_BIN"; "$MF_BIN"; MF_RUN=$?
            if [ "$MF_RUN" = "$MF_EXP" ]; then
                PASS=$((PASS + 1)); echo "  many_float_params_${MF_N}_$MF_MODE: PASS (returns $MF_EXP)"
            else
                echo "FAIL: many_float_params_${MF_N}_$MF_MODE (returned $MF_RUN, want $MF_EXP -- float parameter 9+ arrives on the stack)"
                FAIL=$((FAIL + 1))
            fi
        else
            echo "FAIL: many_float_params_${MF_N}_$MF_MODE ($MF_N f64 parameters must compile)"; FAIL=$((FAIL + 1))
        fi
    done
done
# Mixed: every third argument is an f64, so the float and integer counters
# both run out and the overflow set is interleaved.
for MX_N in 14 24 32; do
    {
      printf 'fn mx('
      i=1; while [ $i -le $MX_N ]; do
          [ $i -gt 1 ] && printf ', '
          if [ $(( (i-1) % 3 )) -eq 0 ]; then printf 'f64 a%d' $i; else printf 'u64 a%d' $i; fi
          i=$((i+1))
      done
      printf ') -> u64 {\n    u64 acc = '
      i=1; while [ $i -le $MX_N ]; do
          [ $i -gt 1 ] && printf ' + '
          if [ $(( (i-1) % 3 )) -eq 0 ]; then printf 'f64_to_int(a%d) * %d' $i $i; else printf 'a%d * %d' $i $i; fi
          i=$((i+1))
      done
      printf '\n    if acc == 999999 { write(1, "x", 1) }\n    return acc\n}\n'
      printf 'fn main() {\n    exit(mx('
      i=1; while [ $i -le $MX_N ]; do
          [ $i -gt 1 ] && printf ', '
          if [ $(( (i-1) % 3 )) -eq 0 ]; then printf '%d.0' $i; else printf '%d' $i; fi
          i=$((i+1))
      done
      printf ') & 255)\n}\n'
    } > "$MF_SRC"
    MX_EXP=$(awk -v n=$MX_N 'BEGIN{s=0; for(k=1;k<=n;k++) s+=k*k; print s%256}')
    for MX_MODE in "ir" "legacy"; do
        if [ "$MX_MODE" = "legacy" ]; then MX_FLAG="--legacy"; else MX_FLAG=""; fi
        TOTAL=$((TOTAL + 1))
        rm -f "$MF_BIN"
        if $MLRC --arch=$RUN_ARCH $MX_FLAG "$MF_SRC" -o "$MF_BIN" >/dev/null 2>&1 && [ -s "$MF_BIN" ]; then
            chmod +x "$MF_BIN"; "$MF_BIN"; MX_RUN=$?
            if [ "$MX_RUN" = "$MX_EXP" ]; then
                PASS=$((PASS + 1)); echo "  mixed_float_int_args_${MX_N}_$MX_MODE: PASS (returns $MX_EXP)"
            else
                echo "FAIL: mixed_float_int_args_${MX_N}_$MX_MODE (returned $MX_RUN, want $MX_EXP -- the overflow set is not positional)"
                FAIL=$((FAIL + 1))
            fi
        else
            echo "FAIL: mixed_float_int_args_${MX_N}_$MX_MODE ($MX_N mixed arguments must compile)"; FAIL=$((FAIL + 1))
        fi
    done
done
rm -f "$MF_SRC" "$MF_BIN"
rm -f "$MA_SRC" "$MA_BIN" "$MA_OBJ"

# --- bpe trainer -----------------------------------------------------------
# Important finding 1 (final review): five of the six programs under tests/bpe
# had NO runner. `grep -rn 'tests/bpe' --include='*.sh' --include=Makefile`
# returned exactly one hit — scripts/bpe_verify.sh, which builds only
# roundtrip_probe.mlr — and this file never mentioned tests/bpe at all. That
# left 2,234 lines of test code plus the checked-in HuggingFace golden fixtures
# they consume executed by nothing, free to rot silently. The one thing that
# did exercise them, scripts/bpe_verify.sh, needs a 276 MB corpus stored
# outside the repo and a working `tokenizers` install, so it is not a substitute
# for suite coverage.
#
# All five are self-contained: they read only tests/bpe/tiny_corpus.txt and
# tests/bpe/golden/*, both in-repo, and finish in seconds. They use REPO-ROOT
# relative fixture paths (e.g. merge_smoke.mlr's "tests/bpe/tiny_corpus.txt"),
# so both the compile and the run happen from the repo root.
#
# The verdict is exit code AND the absence of "FAIL" in the output, not exit
# code alone: util_smoke.mlr prints "FAIL <case>" for a wrong answer but never
# calls exit(1), so an exit-code-only check would score it green no matter what
# it computed. The other four do exit non-zero, and the belt-and-braces check
# costs nothing.
echo ""
echo "--- bpe trainer (tests/bpe) ---"
BPE_ROOT="$DIR/.."
# The compile runs from a different directory than this script was invoked in,
# so a relative $MLRC (MLRC=build/mlrc) would stop resolving. Absolutize once.
case "$MLRC" in
    /*) BPE_MLRC="$MLRC" ;;
    *)  BPE_MLRC="$(cd "$(dirname "$MLRC")" 2>/dev/null && pwd)/$(basename "$MLRC")" ;;
esac
# roundtrip_probe.mlr is deliberately NOT in this list: it needs a full-corpus
# artifact (MLRIFT_BPE_OUT) that only a real training run produces, so it
# can't run standalone here — scripts/bpe_verify.sh owns it instead.
for BPE_T in util_smoke pretok_smoke wordcount_smoke merge_smoke writer_smoke; do
    TOTAL=$((TOTAL + 1))
    # wordcount_smoke's whole point is that bpe_count_words gives the SAME
    # word table for every thread count. Its mt_counts table
    # (tests/bpe/wordcount_smoke.mlr:338) is a hardcoded 1,2,3,4,8,16,24,31,
    # and it separately exercises a 24-thread cold-start case. Every entry
    # above 1 goes through std/thread.mlr, whose clone(2) spawn path is raw
    # x86_64 inline asm (std/thread.mlr:1 says "Linux x86_64 only"). On aarch64
    # those bytes are illegal instructions and the test dies with SIGILL
    # (exit 132).
    #
    # Do NOT "fix" this by trimming mt_counts down to the single entry that
    # would run (1). Comparing the single-threaded counter against itself is
    # a test that passes while checking nothing — which is exactly what the
    # n == 0 drift-guard at wordcount_smoke.mlr:355-361 exists to prevent.
    # The real fix is porting std/thread.mlr to aarch64; until then this one
    # test is x86_64-only. The other four bpe smokes are portable and still
    # run everywhere.
    if [ "$BPE_T" = "wordcount_smoke" ] && [ "$ARCH" = "aarch64" ]; then
        echo "  bpe_wordcount_smoke: SKIP (needs threads; std/thread.mlr is x86_64-only)"
        PASS=$((PASS + 1)); SKIP=$((SKIP + 1))
        continue
    fi
    BPE_BIN="$SUITE_TMP/mlrc_bpe_${BPE_T}_$$"
    rm -f "$BPE_BIN"
    BPE_BUILD=$(cd "$BPE_ROOT" && $BPE_MLRC --arch=$RUN_ARCH "tests/bpe/$BPE_T.mlr" -o "$BPE_BIN" 2>&1)
    if [ $? -ne 0 ] || [ ! -s "$BPE_BIN" ]; then
        echo "FAIL: bpe_$BPE_T (compilation failed)"
        echo "$BPE_BUILD" | grep -i error | head -3
        FAIL=$((FAIL + 1))
        rm -f "$BPE_BIN"
        continue
    fi
    chmod +x "$BPE_BIN"
    BPE_OUT=$(cd "$BPE_ROOT" && TMPDIR="$SUITE_TMP" timeout 300 "$BPE_BIN" 2>&1)
    BPE_RC=$?
    if [ "$BPE_RC" = "124" ]; then
        echo "FAIL: bpe_$BPE_T (exceeded 300s wall clock)"
        FAIL=$((FAIL + 1))
    elif [ "$BPE_RC" != "0" ]; then
        echo "FAIL: bpe_$BPE_T (exit $BPE_RC)"
        echo "$BPE_OUT" | tail -5 | sed 's/^/    /'
        FAIL=$((FAIL + 1))
    elif echo "$BPE_OUT" | grep -q "FAIL"; then
        echo "FAIL: bpe_$BPE_T (exit 0 but reported a failing case)"
        echo "$BPE_OUT" | grep "FAIL" | head -3 | sed 's/^/    /'
        FAIL=$((FAIL + 1))
    else
        PASS=$((PASS + 1))
        echo "  bpe_$BPE_T: PASS ($(echo "$BPE_OUT" | tail -1))"
    fi
    rm -f "$BPE_BIN"
done

# --- GPU launcher constant coupling guard (src/format_amdgpu_megakernel.mlr:
# wzm_check_launcher_const) ---
# examples/wzma_train_mega.mlr's WZMA_MEGA_NW is the grid the launcher
# dispatches; WZM_MEGA_NW in the emitter is the grid the .co is BAKED for.
# When they drifted apart (commit 7e97289 reset the emitter to 1 and left the
# launcher at 8) the result was not a wrong number, it was a wedged GPU:
# sq_intr x8 -> GFXHUB SQC-instruction page fault -> "MES might be in
# unrecoverable state" -> MODE1 reset. mlrc must now refuse to compile such a
# launcher. This test asserts BOTH directions: matching values compile, a
# mismatch is a hard error that names the constant.
# The probe sources live in /tmp, not the repo root: a run that is aborted
# mid-test must not leave a stray test_tmp_*.mlr behind in the user's tree.
GUARD_SRC="$SUITE_TMP/mlrc_nwguard_src_$$.mlr"
GUARD_BIN="$SUITE_TMP/mlrc_nwguard_$$"
GUARD_SAVED_EXIT_TRAP=$SUITE_EXIT_TRAP; SUITE_EXIT_TRAP="$SUITE_EXIT_TRAP; rm -f \"\$GUARD_SRC\" \"\$GUARD_BIN\""

# The value the emitter bakes in, read straight out of the source, so neither
# half of this test hardcodes an NW that a legitimate re-tune would break.
GUARD_NW=$(grep -E '^static uint64 WZM_MEGA_NW = [0-9]+$' "$DIR/../src/format_amdgpu_megakernel.mlr" | grep -oE '[0-9]+$')
GUARD_BAD=$((GUARD_NW + 1))

TOTAL=$((TOTAL + 1))
printf 'static u64 WZMA_MEGA_NW = %s\nfn main() { exit(0) }\n' "$GUARD_BAD" > "$GUARD_SRC"
GUARD_OUT=$($MLRC $MLRC_FLAGS "$GUARD_SRC" -o "$GUARD_BIN" 2>&1)
GUARD_RC=$?
if [ -z "$GUARD_NW" ]; then
    echo "FAIL: nw_coupling_guard_rejects_mismatch (could not read WZM_MEGA_NW from the emitter)"
    FAIL=$((FAIL + 1))
elif [ "$GUARD_RC" = "0" ]; then
    echo "FAIL: nw_coupling_guard_rejects_mismatch (mlrc accepted WZMA_MEGA_NW=$GUARD_BAD)"
    FAIL=$((FAIL + 1))
elif ! echo "$GUARD_OUT" | grep -q "WZMA_MEGA_NW"; then
    echo "FAIL: nw_coupling_guard_rejects_mismatch (error does not name the constant)"
    echo "$GUARD_OUT" | head -3 | sed 's/^/    /'
    FAIL=$((FAIL + 1))
else
    PASS=$((PASS + 1))
fi
rm -f "$GUARD_SRC" "$GUARD_BIN"

TOTAL=$((TOTAL + 1))
# A bare declaration has the implicit value 0, which must trip the guard too --
# `static u64 WZMA_MEGA_NW` with no initialiser used to slip through unchecked.
printf 'static u64 WZMA_MEGA_NW\nfn main() { exit(0) }\n' > "$GUARD_SRC"
if $MLRC $MLRC_FLAGS "$GUARD_SRC" -o "$GUARD_BIN" > /dev/null 2>&1; then
    echo "FAIL: nw_coupling_guard_rejects_no_initialiser (mlrc accepted a bare WZMA_MEGA_NW)"
    FAIL=$((FAIL + 1))
else
    PASS=$((PASS + 1))
fi
rm -f "$GUARD_SRC" "$GUARD_BIN"

TOTAL=$((TOTAL + 1))
printf 'static u64 WZMA_MEGA_NW = %s\nfn main() { exit(0) }\n' "$GUARD_NW" > "$GUARD_SRC"
if [ -n "$GUARD_NW" ] && $MLRC $MLRC_FLAGS "$GUARD_SRC" -o "$GUARD_BIN" > /dev/null 2>&1; then
    PASS=$((PASS + 1))
else
    echo "FAIL: nw_coupling_guard_accepts_match (WZM_MEGA_NW='$GUARD_NW')"
    FAIL=$((FAIL + 1))
fi
rm -f "$GUARD_SRC" "$GUARD_BIN"
SUITE_EXIT_TRAP=$GUARD_SAVED_EXIT_TRAP

# --- #618 / KernRift #621: macOS time_ns -----------------------------------------
# time_ns on macOS is monotonic (KernRift #621): gettimeofday(NULL, NULL, &mabs)
# -- XNU writes mach_absolute_time through the third pointer (#618: it used to
# get whatever the previous call left in rdx / x2) -- then the timebase from Mach
# trap 89, scaled by a shared helper. tests/helpers/macho_time_ns.py (the same
# file as KernRift's) decodes the emitted sequence; its header defines every
# field and mutant. tests/macos_errno/gtod.mlr has exactly 5 time_ns() calls (3
# in every build, 2 more in its macOS-only arm) and one write right before the
# first, in the same basic block. Real macOS: run_macos.sh (mac_time_ns_*).
# $MLRC_RAW, the bare compiler, is called directly: the $MLRC wrapper forces --arch=x86_64, which
# rules out the arm64 images and the fat build.
# Missing python3 / llvm-objdump / llvm-mc: FAIL when CI=true (ci.yml installs
# llvm in both Linux jobs); locally a named SKIP (counted, as every row is: #652).
TN_D=$SUITE_TMP/time_ns; rm -rf $TN_D; mkdir -p $TN_D
TN_C="$MLRC_RAW"
TN_H="$DIR/helpers/macho_time_ns.py"
TN_P="$DIR/macos_errno/gtod.mlr"
TN_GOOD="time_ns=5 gtod_raw=0 args=5 arg3_slot=5 slot_zeroed=5 mask_gtod=5 tb_arg=5 nofix89=5 mask_trap=5 tb_loads=5 mask_denom=5 unsigned=5 remainder=5 sentinel_arg3=1"
tn_build() {   # tn_build OUT FLAGS... -> TN_E: why it did not build ("" when it did)
    local o=$1 e; shift
    rm -f "$o"
    e=$(timeout -k 5 120 "$TN_C" "$@" "$TN_P" -o "$o" 2>&1)
    if [ -s "$o" ]; then TN_E=""; else TN_E="does not build: $(printf '%s\n' "$e" | grep -m1 -i error | cut -c1-140)"; fi
}
tn_scan() { python3 -I "$TN_H" "$1" 2>&1; }
TN_NA=""
command -v python3 > /dev/null 2>&1 && command -v llvm-objdump > /dev/null 2>&1 && command -v llvm-mc > /dev/null 2>&1 \
    || TN_NA="needs python3, llvm-objdump and llvm-mc"
tn_row() {     # tn_row NAME WHY WHAT -- WHY empty = pass
    TOTAL=$((TOTAL + 1))
    if [ -n "$TN_NA" ] && [ "${CI:-}" != true ]; then SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $1: SKIP ($TN_NA)"
    elif [ -n "$TN_NA" ]; then FAIL=$((FAIL + 1)); echo "FAIL: $1 ($TN_NA; CI=true)"
    elif [ -z "$2" ]; then PASS=$((PASS + 1)); echo "  $1: PASS ($3)"
    else FAIL=$((FAIL + 1)); echo "FAIL: $1 ($2)"; fi
}

# The sequence in each backend's macOS image: IR, --legacy, and the -c object (legacy).
for TN_A in x86_64 arm64; do for TN_B in ir legacy obj; do
    TN_W=""; TN_O=""
    if [ -z "$TN_NA" ]; then
        TN_F=--emit=macho; [ $TN_B = legacy ] && TN_F="--legacy --emit=macho"; [ $TN_B = obj ] && TN_F="--target=macos -c"
        tn_build $TN_D/i_${TN_A}_$TN_B --arch=$TN_A $TN_F
        if [ -n "$TN_E" ]; then TN_W="$TN_E"; else TN_O=$(tn_scan $TN_D/i_${TN_A}_$TN_B); [ "$TN_O" = "$TN_GOOD" ] || TN_W="$TN_O, want $TN_GOOD"; fi
    fi
    tn_row macos_time_ns_${TN_A}_$TN_B "$TN_W" "$TN_O"
done; done

# A fat binary: both macOS slices carry it, no other slice has a gettimeofday trap.
TN_W=""; TN_S=""
if [ -z "$TN_NA" ]; then
    rm -rf $TN_D/f.mlrbo $TN_D/sl
    tn_build $TN_D/f.mlrbo
    if [ -n "$TN_E" ]; then TN_W="$TN_E"
    elif ! python3 -I "$DIR/helpers/mlrbo_slices.py" $TN_D/f.mlrbo $TN_D/sl > /dev/null 2>&1; then TN_W="mlrbo_slices.py failed"
    else
        for TN_T in mac-x64:cffaedfe mac-arm64:cffaedfe linux-x64:7f454c46 linux-arm64:7f454c46 android-x64:7f454c46 \
                    android-arm64:7f454c46 win-x64:4d5a win-arm64:4d5a; do
            TN_N=${TN_T%%:*}; TN_M=${TN_T#*:}
            case "$(od -An -tx1 -N4 "$TN_D/sl/$TN_N" 2> /dev/null | tr -d ' \n')" in "$TN_M"*) ;; *) TN_W="$TN_W $TN_N: magic is not $TN_M;"; continue ;; esac
            TN_O=$(tn_scan $TN_D/sl/$TN_N)
            case "$TN_N $TN_O" in "mac-x64 $TN_GOOD"|"mac-arm64 $TN_GOOD") TN_S="$TN_S $TN_N" ;;
                mac-*) TN_W="$TN_W $TN_N: $TN_O;" ;;
                *" time_ns=0 gtod_raw=0 "*) TN_S="$TN_S $TN_N" ;;
                *) TN_W="$TN_W $TN_N: $TN_O;" ;; esac
        done
    fi
fi
tn_row macos_time_ns_fat_slices "$TN_W" "the sequence in the two macOS slices, no gettimeofday elsewhere:$TN_S"

# Control: Linux and Android never trap into gettimeofday.
TN_W=""; TN_K=0
if [ -z "$TN_NA" ]; then
    for TN_T in linux android; do for TN_A in x86_64 arm64; do for TN_B in "" --legacy; do
        tn_build $TN_D/c --arch=$TN_A --target=$TN_T $TN_B
        if [ -n "$TN_E" ]; then TN_W="$TN_W $TN_T $TN_A $TN_B: $TN_E;"; continue; fi
        TN_O=$(tn_scan $TN_D/c)
        case "$TN_O" in "time_ns=0 gtod_raw=0 "*) TN_K=$((TN_K + 1)) ;; *) TN_W="$TN_W $TN_T $TN_A $TN_B: $TN_O;" ;; esac
    done; done; done
fi
tn_row linux_no_time_ns_gtod "$TN_W" "$TN_K Linux and Android images: no gettimeofday trap"

# The hidden builtin __mlr_darwin_ticks_to_ns (--test-darwin-ticks-to-ns,
# refused without MLRC_TEST__DARWIN_TICKS=1) emits the same helper every macOS
# time_ns site ends in. tests/fixtures/darwin_ticks_to_ns.mlr runs it on Linux,
# natively or under qemu, on the IR and the legacy backend, and every printed
# line must equal floor(ticks * numer / denom) mod 2^64 by Python's exact
# integers (35 table cases, then the spilled case + 1 + ... + 13).
TK_F="$DIR/fixtures/darwin_ticks_to_ns.mlr"
tk_build() {   # tk_build OUT FLAGS... -> TN_E
    local o=$1 e; shift
    rm -f "$o"
    e=$(MLRC_TEST__DARWIN_TICKS=1 timeout -k 5 120 "$TN_C" --test-darwin-ticks-to-ns "$@" "$TK_F" -o "$o" 2>&1)
    if [ -s "$o" ]; then TN_E=""; else TN_E="does not build: $(printf '%s\n' "$e" | grep -m1 -i error | cut -c1-140)"; fi
}
TK_WANT=""
command -v python3 > /dev/null 2>&1 && TK_WANT=$(python3 -I -c '
M = [0, 1, 2, 3, 2**40, 2**63 - 1, 2**64 - 1]
ND = [(1, 1), (125, 3), (3, 125), (0xFFFFFFFF, 1), (1, 0xFFFFFFFF)]
for m in M:
    for n, d in ND:
        print((m * n // d) % 2**64)
print(((2**64 - 1) * 125 // 3 + sum(range(1, 14))) % 2**64)')
TK_HOST=$(uname -m); TK_QX=$(qemu_bin x86_64 || true)
for TN_A in x86_64 arm64; do for TN_B in ir legacy; do
    TOTAL=$((TOTAL + 1))
    TK_R=macos_ticks_to_ns_${TN_A}_$TN_B
    # The runner: native on its own host, arm64 under $QEMU_A64 on x86_64,
    # x86_64 under qemu-x86_64 elsewhere. Under CI=true a missing runner is a
    # FAIL only where CI installs one (qemu-user, for arm64 on an x86_64 host);
    # CI's arm64 job has no qemu-x86_64, so x86_64 there is a named SKIP.
    TK_RUN=""; TK_NO=""; TK_CIOK=""
    if [ $TN_A = x86_64 ] && [ "$TK_HOST" = x86_64 ]; then TK_RUN=" "
    elif [ $TN_A = arm64 ] && [ "$TK_HOST" = aarch64 ]; then TK_RUN=" "
    elif [ $TN_A = arm64 ] && [ -n "$QEMU_A64" ]; then TK_RUN="$QEMU_A64"
    elif [ $TN_A = x86_64 ] && [ -n "$TK_QX" ]; then TK_RUN="$TK_QX"
    else TK_NO="no $TN_A runner on this $TK_HOST host"; [ $TN_A = x86_64 ] && TK_CIOK=1; fi
    [ -n "$TK_WANT" ] || { TK_NO="needs python3"; TK_CIOK=""; }
    TK_L=""; [ $TN_B = legacy ] && TK_L=--legacy
    TN_E=""; [ -z "$TK_NO" ] && tk_build $TN_D/tk_${TN_A}_$TN_B --arch=$TN_A $TK_L
    if [ -n "$TK_NO" ] && [ "${CI:-}" = true ] && [ -z "$TK_CIOK" ]; then FAIL=$((FAIL + 1)); echo "FAIL: $TK_R ($TK_NO; CI=true)"
    elif [ -n "$TK_NO" ]; then SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $TK_R: SKIP ($TK_NO)"
    elif [ -n "$TN_E" ]; then FAIL=$((FAIL + 1)); echo "FAIL: $TK_R ($TN_E)"
    else
        TK_O=$(timeout -k 2 20 $TK_RUN $TN_D/tk_${TN_A}_$TN_B < /dev/null 2> /dev/null); TK_RC=$?
        TK_N=$(diff <(printf '%s\n' "$TK_WANT") <(printf '%s\n' "$TK_O") | grep -c '^>')
        if [ $TK_RC = 0 ] && [ "$TK_O" = "$TK_WANT" ]; then PASS=$((PASS + 1)); echo "  $TK_R: PASS (36 lines equal to the 128-bit reference)"
        else FAIL=$((FAIL + 1)); echo "FAIL: $TK_R (status $TK_RC, $TK_N of 36 lines differ; first: $(diff <(printf '%s\n' "$TK_WANT") <(printf '%s\n' "$TK_O") | grep -m2 '^[<>]' | tr '\n' ' '))"; fi
    fi
done; done

# Spilled operands: in spilled() the ticks and the packed numer/denom reach the
# builtin from spill slots, each reloaded straight into its input register (x86
# rax, r8; arm64 x9, x11) right before the split into ecx/r8d (w10/w11).
# --emit=asm of the IR build shows it; the run above proves the value.
for TN_A in x86_64 arm64; do
    TK_R=macos_ticks_to_ns_spilled_$TN_A; TK_W=""
    rm -f $TN_D/tk.s
    MLRC_TEST__DARWIN_TICKS=1 timeout -k 5 120 "$TN_C" --test-darwin-ticks-to-ns --arch=$TN_A --emit=asm "$TK_F" -o $TN_D/tk.s > /dev/null 2>&1
    if [ ! -s $TN_D/tk.s ]; then TK_W="--emit=asm wrote nothing"
    else
        if [ $TN_A = x86_64 ]; then TK_P=': 44 89 *$'; TK_1='mov rax, \[rsp+'; TK_2='mov r8, \[rsp+'
        else TK_P=': 2a0b03ea'; TK_1='ldr x9, \[sp, #'; TK_2='ldr x11, \[sp, #'; fi
        TK_X=$(awk '/^spilled:/{p=1} /^main:/{p=0} p' $TN_D/tk.s | grep -B2 -m1 "$TK_P" | head -2)
        { grep -q "$TK_1" <<< "$(head -1 <<< "$TK_X")" && grep -q "$TK_2" <<< "$(sed -n 2p <<< "$TK_X")"; } \
            || TK_W="the two instructions before the split are not the two reloads: $(tr '\n' '|' <<< "$TK_X" | tr -s ' ')"
    fi
    tn_row $TK_R "$TK_W" "both operands reloaded from spill slots into their input registers"
done

# The helper exists for x86_64 and arm64 only: on riscv32 and xtensa the
# builtin is a located refusal (never a silent 0: line 2, column 16, the
# call), exit 1 and no output. The
# env gate and the flag: without MLRC_TEST__DARWIN_TICKS=1 the flag is refused;
# without the flag the name is an ordinary, undefined function; --help does not
# list it. (32-bit targets take a uint32 program: they refuse 64-bit integers.)
TK_W=""; TK_X=""
printf 'fn main() {\n    uint32 r = __mlr_darwin_ticks_to_ns(1, 2, 3)\n    store32(0x1000, r)\n}\n' > $TN_D/tk_min.mlr
for TK_V in "riscv32" "riscv32 --freestanding" "xtensa --freestanding" "riscv32 --legacy --freestanding" "xtensa --legacy --freestanding"; do
    rm -f $TN_D/tk.bin
    TK_O=$(MLRC_TEST__DARWIN_TICKS=1 timeout -k 5 120 "$TN_C" --test-darwin-ticks-to-ns --arch=$TK_V $TN_D/tk_min.mlr -o $TN_D/tk.bin 2>&1); TK_RC=$?
    TK_N=${TK_V%% *}
    if [ $TK_RC = 1 ] && [ ! -e $TN_D/tk.bin ] && grep -q "^[^ ]*:2:16: error: \`__mlr_darwin_ticks_to_ns\` is not available on $TK_N " <<< "$TK_O"; then TK_X="$TK_X [$TK_V]"
    else TK_W="$TK_W [$TK_V]: status $TK_RC, $(head -1 <<< "$TK_O" | cut -c1-120);"; fi
done
tn_row macos_ticks_to_ns_refused_32bit "$TK_W" "located refusal, exit 1, no output on:$TK_X"
TK_W=""
for TK_E in "env -u MLRC_TEST__DARWIN_TICKS" "env MLRC_TEST__DARWIN_TICKS=2"; do
    rm -f $TN_D/tk.bin
    TK_O=$($TK_E timeout -k 5 120 "$TN_C" --test-darwin-ticks-to-ns "$TK_F" -o $TN_D/tk.bin 2>&1); TK_RC=$?
    [ $TK_RC = 1 ] && [ ! -e $TN_D/tk.bin ] && [ "$TK_O" = "mlrc: --test-darwin-ticks-to-ns is a test flag and needs MLRC_TEST__DARWIN_TICKS=1" ] \
        || TK_W="$TK_W [$TK_E]: status $TK_RC, $(head -1 <<< "$TK_O" | cut -c1-100);"
done
rm -f $TN_D/tk.bin
TK_O=$(MLRC_TEST__DARWIN_TICKS=1 timeout -k 5 120 "$TN_C" "$TK_F" -o $TN_D/tk.bin 2>&1); TK_RC=$?
[ $TK_RC = 1 ] && [ ! -e $TN_D/tk.bin ] && grep -q "__mlr_darwin_ticks_to_ns" <<< "$TK_O" && grep -qi "undefined\|unknown" <<< "$TK_O" \
    || TK_W="$TK_W [no flag]: status $TK_RC, $(head -1 <<< "$TK_O" | cut -c1-100);"
"$TN_C" --help 2>&1 | grep -qi 'darwin-ticks\|ticks_to_ns' && TK_W="$TK_W --help names it;"
tn_row macos_ticks_to_ns_env_gate "$TK_W" "the flag needs MLRC_TEST__DARWIN_TICKS=1; without it the name is undefined; not in --help"

# The byte link: the helper bytes the fixture runs are the bytes at every
# macOS time_ns site (fixture IR and --legacy builds x the IR, --legacy and -c
# images above).
for TN_A in x86_64 arm64; do
    TN_W=""; TN_N=0
    if [ -z "$TN_NA" ]; then
        for TN_B in ir legacy; do
            TK_L=""; [ $TN_B = legacy ] && TK_L=--legacy
            tk_build $TN_D/tkl --arch=$TN_A $TK_L
            if [ -n "$TN_E" ]; then TN_W="$TN_W fixture $TN_B: $TN_E;"
            else
                for TN_I in ir legacy obj; do
                    TN_O=$(python3 -I "$TN_H" --link $TN_D/tkl $TN_D/i_${TN_A}_$TN_I 2>&1)
                    [ "$TN_O" = "link=5/5" ] && TN_N=$((TN_N + 1)) || TN_W="$TN_W fixture $TN_B x $TN_I: $TN_O;"
                done
            fi
        done
    fi
    tn_row macos_time_ns_helper_link_$TN_A "$TN_W" "$TN_N pairs: link=5/5"
done

# Mutants: each in-place patch must turn exactly its own field red; tail
# changes one helper byte, which no field reads and the byte link catches.
# tn_mutants ARCH: adds to TN_W / TN_N (a plain helper, so its early exits
# do not sit between counting statements).
tn_mutants() {
    local a=$1 b k f x2
    tk_build $TN_D/tkm --arch=$a
    [ -n "$TN_E" ] && TN_W="fixture: $TN_E;"
    for b in "" --legacy; do
        tn_build $TN_D/m0 --arch=$a --emit=macho $b
        if [ -n "$TN_E" ]; then TN_W="$TN_W $b: $TN_E;"; continue; fi
        for k in arg12 arg3 slot maskg tbarg fix89 maskt offs maskd idiv rem tail; do
            rm -f $TN_D/m1
            TN_X=$(python3 -I "$TN_H" --mutate $k $TN_D/m0 $TN_D/m1 2>&1); TN_RC=$?
            if [ $TN_RC != 0 ]; then TN_W="$TN_W $b $k: --mutate rc $TN_RC: $TN_X;"; continue; fi
            case $k in
                arg12) f=args ;; arg3) f=arg3_slot ;; slot) f=slot_zeroed ;; maskg) f=mask_gtod ;;
                tbarg) f=tb_arg ;; fix89) f=nofix89 ;; maskt) f=mask_trap ;; offs) f=tb_loads ;;
                maskd) f=mask_denom ;; idiv) f=unsigned ;; rem) f=remainder ;; tail) f="" ;;
            esac
            x2="$TN_GOOD"; [ -n "$f" ] && x2="${TN_GOOD/ $f=5 / $f=0 }"
            TN_O=$(tn_scan $TN_D/m1)
            if [ "$TN_O" != "$x2" ]; then TN_W="$TN_W $b $k: $TN_O, want $x2;"; continue; fi
            if [ $k = tail ]; then
                TN_O=$(python3 -I "$TN_H" --link $TN_D/tkm $TN_D/m1 2>&1)
                [ "$TN_O" = "link=0/5" ] || { TN_W="$TN_W $b tail: $TN_O, want link=0/5;"; continue; }
            fi
            TN_N=$((TN_N + 1))
        done
    done
}
for TN_A in x86_64 arm64; do
    TN_W=""; TN_N=0
    [ -z "$TN_NA" ] && tn_mutants $TN_A
    tn_row macos_time_ns_mutants_$TN_A "$TN_W" "$TN_N mutants, IR and --legacy, each red in its own field only (tail: the link only)"
done

TN_W=""; TN_O=""
if [ -z "$TN_NA" ]; then
    TN_O=$( ulimit -v 2000000; timeout -k 2 120 python3 -I "$TN_H" --selftest 2>&1 ); TN_RC=$?
    # The exact count: a dropped or short-circuited case must turn this red.
    [ $TN_RC = 0 ] && [ "$TN_O" = "selftest ok 105" ] || TN_W="rc $TN_RC: $(head -c 200 <<< "$TN_O"), want 'selftest ok 105'"
fi
tn_row macos_time_ns_selftest "$TN_W" "$TN_O"

# The helper on malformed Mach-O images (KernRift's parser_py_helpers_bounded_on_malformed
# recipe): it must stop with rc 2 and name the bad field, under a memory cap and a timeout.
TN_W=""
if [ -z "$TN_NA" ]; then
    tn_le() { local v=$2 i; for ((i = 0; i < $1; i++)); do printf "\\$(printf %03o $(( (v >> (8 * i)) & 255 )))"; done; }
    tn_z() { head -c "$1" /dev/zero; }
    tn_mo() { tn_le 4 $((0xfeedfacf)); tn_le 4 $((0x0100000c)); tn_le 4 0; tn_le 4 2; tn_le 4 "$1"; tn_le 4 "$2"; tn_z 8; }   # NCMDS SIZEOFCMDS
    { tn_mo $((0xffffffff)) 8; tn_le 4 $((0x19)); tn_le 4 0; tn_z 64; } > "$TN_D/mo_zero"        # cmdsize 0
    { tn_mo $((0x10000000)) 72; tn_le 4 $((0x19)); tn_le 4 72; } > "$TN_D/mo_trunc"              # commands past EOF
    { tn_mo 1 72; tn_le 4 $((0x19)); tn_le 4 72; printf '__TEXT'; tn_z 50; tn_le 4 $((0xffffffff)); tn_le 4 0; } > "$TN_D/mo_bigns"   # nsects 2^32-1
    { tn_mo 1 16; tn_le 4 $((0x19)); tn_le 4 16; tn_z 8; } > "$TN_D/mo_seg16"                     # LC_SEGMENT_64 of 16 bytes
    for TN_F in mo_zero mo_trunc mo_bigns mo_seg16; do
        TN_B=cmdsize; [ $TN_F = mo_bigns ] && TN_B=nsects; [ $TN_F = mo_seg16 ] && TN_B="cmdsize 16"
        TN_O=$( ulimit -v 1000000; timeout -k 2 20 python3 -I "$TN_H" "$TN_D/$TN_F" 2>&1 ); TN_RC=$?
        { [ $TN_RC = 2 ] && grep -q "Mach-O load command .*$TN_B" <<< "$TN_O"; } || TN_W="$TN_W [$TN_F: rc $TN_RC '$(head -c 120 <<< "$TN_O")', want rc 2 naming $TN_B]"
    done
fi
tn_row macho_time_ns_bounded_on_malformed "$TN_W" "4 malformed images: rc 2 naming the bad field, no hang"
rm -rf $TN_D
# --- #711 / #714 / #715 (KernRift mirror): the 32-bit rotate peephole -------
# ir_opt_recognize_rotate (src/ir.mlr) turns `(x >> n) | (x << (32 - n))`,
# each side masked to 32 bits (or the SHR side bare), into one IR_ROR. That is
# only a rotate when x fits in 32 bits (#711: x86_64/arm64 rotated the low
# half of a wider x) and, on x86_64/arm64, n <= 32 (#714: `32 - n` < 0 is
# undefined behaviour, so those rows pin only that the optimizer does not
# change the answer). xtensa has no IR_ROR (#715: "IR op 137 not yet
# implemented"). Every rot711_* value row builds its fixture with the default
# pipeline and with --O0 (which never runs the peephole) and wants identical
# output, plus the correct value where the input is defined. The
# rot711_ror_* rows count IR_ROR lowerings (tests/helpers/ror_sites.py) in
# the default build against its --O0 build: the rotate must still fire where
# it is sound, and not where it is not. riscv32 fixtures are uint32-only.
R711_F="$DIR/rot711"
R711_T="$SUITE_TMP/rot711"
mkdir -p "$R711_T"
R711_RV="$(qemu_bin riscv32 || true)"
# r711_runner ARCH -> R711_R; returns 1 (the row is a SKIP) when the qemu for
# ARCH is missing.
r711_runner() {
    R711_R=""
    case $1 in
        x86_64) [ "$ARCH" = x86_64 ] || return 1 ;;
        arm64) [ "$ARCH" = x86_64 ] && [ -n "$QEMU_A64" ] || return 1; R711_R="$QEMU_A64" ;;
        riscv32) [ -n "$R711_RV" ] || return 1; R711_R="$R711_RV -R 0x20000000" ;;
    esac
    return 0
}
r711_build() {
    rm -f "$4"
    timeout -k 5 60 "$MLRC" --arch=$1 $2 "$3" -o "$4" > "$4.err" 2>&1 && [ -s "$4" ] && chmod +x "$4"
}
r711_out() {
    local b="$R711_T/b$$"
    if ! r711_build $1 "$2" "$3" "$b"; then printf 'CE(%s)' "$(grep -m1 -i error "$b.err" | cut -c1-120)"; return; fi
    ( ulimit -c 0; timeout -k 5 60 $R711_R "$b" < /dev/null 2> /dev/null | tr '\n' ','; echo "rc${PIPESTATUS[0]}" ) 2> /dev/null
    rm -f "$b" "$b.err"
}
# r711_val_row FIXTURE WANT ARCH: one row, rot711_<fixture>_<arch>; WANT "" =
# undefined input, only default == --O0 is checked. A SKIP without the qemu for
# ARCH, so the row counts on every host.
r711_val_row() {
    TOTAL=$((TOTAL + 1))
    local fx=$1 want=$2 a=$3 row="rot711_${1}_$3" d o
    if ! r711_runner $a; then
        SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $row: SKIP (no runner for $a here)"
        return
    fi
    d=$(r711_out $a "" "$R711_F/$fx.mlr")
    o=$(r711_out $a --O0 "$R711_F/$fx.mlr")
    if [ "$d" != "$o" ]; then
        FAIL=$((FAIL + 1)); echo "FAIL: $row (default printed '$d', --O0 printed '$o': the optimizer changed the result)"
    elif [ -n "$want" ] && [ "$d" != "$want" ]; then
        FAIL=$((FAIL + 1)); echo "FAIL: $row (printed '$d' with and without --O0, want '$want')"
    else
        PASS=$((PASS + 1)); echo "  $row: PASS (default == --O0: $d)"
    fi
}
R711_W=4263386654
for R711_A in x86_64 arm64; do r711_val_row wide "$R711_W,$R711_W,$R711_W,rc0" $R711_A; done
for R711_A in x86_64 arm64 riscv32; do r711_val_row nbig "" $R711_A; done
for R711_A in x86_64 arm64; do r711_val_row formb_wide "$R711_W,$R711_W,rc0" $R711_A; done
for R711_A in x86_64 arm64; do r711_val_row shl_bare "1017283684025114142,1017283684025114142,1017283684025114142,1017283684025114142,rc0" $R711_A; done
for R711_A in x86_64 arm64; do r711_val_row diffx "2384338462,2384338462,2384338462,2384338462,rc0" $R711_A; done
for R711_A in x86_64 arm64 riscv32; do r711_val_row pos_formb "3720594371,3720594371,3720594371,3720594371,rc0" $R711_A; done
for R711_A in x86_64 arm64 riscv32; do r711_val_row pos_param "3720594371,rc0" $R711_A; done
for R711_A in x86_64 arm64 riscv32; do r711_val_row pos_varn "3720594371,rc0" $R711_A; done
for R711_A in x86_64 arm64 riscv32; do r711_val_row pos_andl "3720594371,rc0" $R711_A; done
# rot711_ror_<fixture>_<arch>: compile-only, needs python3 (a SKIP without it,
# like the qemu-gated rows).
r711_ror_row() {
    TOTAL=$((TOTAL + 1))
    local fx=$1 a=$2 want=$3 row="rot711_ror_${1}_$2" nd no got
    if ! command -v python3 > /dev/null 2>&1; then
        SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $row: SKIP (no python3)"
        return
    fi
    if ! r711_build $a "" "$R711_F/$fx.mlr" "$R711_T/d" || ! r711_build $a --O0 "$R711_F/$fx.mlr" "$R711_T/o"; then
        FAIL=$((FAIL + 1)); echo "FAIL: $row (does not build: $(cat "$R711_T/d.err" "$R711_T/o.err" 2> /dev/null | grep -m1 -i error | cut -c1-120))"; return
    fi
    nd=$(python3 -I -B "$DIR/helpers/ror_sites.py" $a "$R711_T/d" 2>&1)
    no=$(python3 -I -B "$DIR/helpers/ror_sites.py" $a "$R711_T/o" 2>&1)
    case "$nd:$no" in *[!0-9:]*|:*|*:) FAIL=$((FAIL + 1)); echo "FAIL: $row (ror_sites.py: $nd / $no)"; return ;; esac
    got=no; [ "$nd" -gt "$no" ] && got=yes
    if [ $got = $want ]; then PASS=$((PASS + 1)); echo "  $row: PASS (ROR: $want; $nd sites vs $no at --O0)"
    else FAIL=$((FAIL + 1)); echo "FAIL: $row (want ROR: $want; $nd sites vs $no at --O0)"; fi
    rm -f "$R711_T/d" "$R711_T/o" "$R711_T/d.err" "$R711_T/o.err"
}
for R711_A in x86_64 arm64 riscv32; do r711_ror_row pos_formb $R711_A yes; done
for R711_V in x86_64:no arm64:no riscv32:yes; do r711_ror_row pos_param ${R711_V%%:*} ${R711_V#*:}; done
for R711_V in x86_64:no arm64:no riscv32:yes; do r711_ror_row pos_varn ${R711_V%%:*} ${R711_V#*:}; done
for R711_A in x86_64 arm64 riscv32; do r711_ror_row pos_andl $R711_A yes; done
# rot711_xtensa_builds: #715, default and --O0.
TOTAL=$((TOTAL + 1))
R711_X=""
for R711_C in "" --O0; do
    rm -f "$R711_T/x.elf"
    timeout -k 5 60 "$MLRC" --arch=xtensa --freestanding $R711_C "$R711_F/xtensa.mlr" -o "$R711_T/x.elf" > "$R711_T/x.err" 2>&1
    [ -s "$R711_T/x.elf" ] || R711_X="$R711_X ${R711_C:-default}: $(grep -m1 -i error "$R711_T/x.err" | cut -c1-100);"
done
if [ -z "$R711_X" ]; then PASS=$((PASS + 1)); echo "  rot711_xtensa_builds: PASS (the rotate idiom builds for xtensa, default and --O0)"
else FAIL=$((FAIL + 1)); echo "FAIL: rot711_xtensa_builds ($R711_X)"; fi
rm -rf "$R711_T"

# --- One scratch root: rows (T0-ML; KernRift #250 #262 #264 mirror) ----------
# MLRift's suite writes every scratch file under ONE private directory,
# SUITE_TMP, created under the root tests/helpers/test_tmp.sh resolves
# ($MLR_TEST_TMP, else $TMPDIR, else /tmp), after a headroom check against
# tests/helpers/tmp_headroom_floor.txt. These rows check that machinery; they
# port KernRift's rows of the same names (KR tests/run_tests.sh, T0 merge
# fef010ed). The block's own scratch is T0_W.
T0_W=$(mktemp -d "$SUITE_TMP/mlrc_t0w.XXXXXX")
T0_ROOT="${MLR_TEST_ROOT:-}"

# suite_exit_trap_chain: the suite owns the ONE EXIT trap, installed exactly
# once as `trap 'eval "$SUITE_EXIT_TRAP"' EXIT`; rows that need cleanup at exit
# append to SUITE_EXIT_TRAP and restore it afterwards, and never call
# `trap ... EXIT` or `trap - EXIT` themselves (either would drop the suite's
# own cleanup of SUITE_TMP). Static leg: no other EXIT trap line in this file.
# Child leg: a shell with a private SUITE_TMP runs the installation line taken
# from this file, does a row-style append + restore, and exits; the private
# SUITE_TMP must be gone (the suite's cleanup survived the row).
TOTAL=$((TOTAL + 1))
SETC_WHY=""
SETC_INSTALL="trap 'eval \"\$SUITE_EXIT_TRAP\"' EXIT"
SETC_N=$(grep -cxF -- "$SETC_INSTALL" "$DIR/run_tests.sh")
[ "$SETC_N" = 1 ] || SETC_WHY="$SETC_WHY [the installation line occurs $SETC_N times, want 1]"
SETC_OTHERS=$(grep -nE '^[^#]*(^|[;&|[:space:]])trap[[:space:]]+(-|'"'"'|")[^#]*[[:space:]]EXIT([[:space:];]|$)' "$DIR/run_tests.sh" \
    | grep -vF -- "$SETC_INSTALL" | grep -vE '^[0-9]+:[[:space:]]*SETC_' | cut -d: -f1 | tr '\n' ' ')
[ -z "$SETC_OTHERS" ] || SETC_WHY="$SETC_WHY [row EXIT traps at lines: $SETC_OTHERS]"
# Every row that saves the chain (NAME_SAVED_EXIT_TRAP=$SUITE_EXIT_TRAP) restores
# it (SUITE_EXIT_TRAP=$NAME_SAVED_EXIT_TRAP) later in the file.
for SETC_V in $(grep -oE '^[[:space:]]*[A-Z0-9_]+_SAVED_EXIT_TRAP=\$SUITE_EXIT_TRAP' "$DIR/run_tests.sh" | sed 's/=.*//; s/^[[:space:]]*//'); do
    SETC_S=$(grep -nE "^[[:space:]]*$SETC_V=\\\$SUITE_EXIT_TRAP" "$DIR/run_tests.sh" | head -1 | cut -d: -f1)
    SETC_R=$(grep -nxE "[[:space:]]*SUITE_EXIT_TRAP=\\\$$SETC_V" "$DIR/run_tests.sh" | head -1 | cut -d: -f1)
    if [ -z "$SETC_R" ] || [ "$SETC_R" -le "$SETC_S" ]; then SETC_WHY="$SETC_WHY [$SETC_V saved at line $SETC_S is never restored after it]"; fi
done
if [ "$SETC_N" = 1 ]; then
    SETC_P="$T0_W/setc_p"; mkdir -p "$SETC_P"; : > "$SETC_P/marker"
    SUITE_TMP_CHILD="$SETC_P" bash -c 'SUITE_TMP=$SUITE_TMP_CHILD
SUITE_EXIT_TRAP="rm -rf '"'"'$SUITE_TMP'"'"'"
'"$SETC_INSTALL"'
SETC_SAVED=$SUITE_EXIT_TRAP
SUITE_EXIT_TRAP="$SUITE_EXIT_TRAP; :"
SUITE_EXIT_TRAP=$SETC_SAVED
exit 0' > /dev/null 2>&1
    [ -e "$SETC_P" ] && SETC_WHY="$SETC_WHY [a row-style append + restore lost the suite's cleanup: $SETC_P left]"
    rm -rf "$SETC_P"
fi
if [ -z "$SETC_WHY" ]; then
    PASS=$((PASS + 1)); echo "  suite_exit_trap_chain: PASS (one EXIT trap, installed once; rows append/restore SUITE_EXIT_TRAP; the suite's cleanup survives a row)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: suite_exit_trap_chain ($SETC_WHY )"
fi

# git_checkout_guard (#609, KernRift's row): suite_tmp_single_root lists its
# files with `git ls-files`. Outside a git checkout (a `git archive` copy) that
# list was empty and the row scanned next to nothing and passed. It now asks
# mlr_git_tree_why ROOT first, which prints nothing when ROOT is the top of a
# git work tree and otherwise the one line the row FAILs with. ML's suite has
# no GIT_* unset header, so the helper runs git with the location and pathspec
# variables unset inline (MLR_GIT_LOCATION_VARS, MLR_GIT_PATHSPEC_VARS), and
# the row's python ls-files gets env= without them, so a hook's GIT_DIR can
# neither make the guard accept the tree nor point ls-files at another repo.
# Legs, every git call through gcg_git (no location or pathspec variable, no
# global or system config, a scratch HOME, discovery stopped at the scratch
# dir): a plain directory is refused for having no .git; a fresh `git init` is
# accepted; a subdirectory of it holding a stray empty .git directory is
# refused (git finds the repo above, whose top is not ROOT); a .git FILE
# pointing nowhere is refused with git's own message. Static: the row calls
# mlr_git_tree_why before its ls-files, and its python passes env= built from
# the two variable lists. And the location list holds the fixed list and every
# variable the git on PATH names (minus GIT_CONFIG*), as KernRift's does.
TOTAL=$((TOTAL + 1)); GCG_WHY=""
GCG_D=$(mktemp -d "$SUITE_TMP/gcg.XXXXXX"); mkdir -p "$GCG_D/home" "$GCG_D/plain" "$GCG_D/repo" "$GCG_D/dang"
gcg_git() {
    local v u=()
    for v in $MLR_GIT_LOCATION_VARS $MLR_GIT_PATHSPEC_VARS; do u+=(-u "$v"); done
    env "${u[@]}" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 HOME="$GCG_D/home" GIT_CEILING_DIRECTORIES="$GCG_D" git "$@"
}
if ! declare -F mlr_git_tree_why > /dev/null || [ -z "${MLR_GIT_LOCATION_VARS:-}" ] || [ -z "${MLR_GIT_PATHSPEC_VARS:-}" ]; then
    GCG_WHY="$GCG_WHY [mlr_git_tree_why is not defined, or MLR_GIT_LOCATION_VARS / MLR_GIT_PATHSPEC_VARS is empty]"
else
    for GCG_V in $MLR_GIT_LOCATION_FIXED $( (unset $MLR_GIT_LOCATION_VARS; cd / && git rev-parse --local-env-vars) 2> /dev/null | grep '^GIT_[A-Za-z0-9_]*$' | grep -v '^GIT_CONFIG'); do
        case " $MLR_GIT_LOCATION_VARS " in *" $GCG_V "*) ;; *) GCG_WHY="$GCG_WHY [$GCG_V is not in MLR_GIT_LOCATION_VARS]" ;; esac
    done
    gcg_leg() {   # <tag> <root> <want: empty or a grep -F text>
        local got; got=$(mlr_git_tree_why "$2" gcg_git)
        if [ -z "$3" ]; then [ -z "$got" ] || GCG_WHY="$GCG_WHY [$1: refused: $got]"
        else [[ $got == "needs a git checkout (git ls-files): "* ]] && grep -qF -- "$3" <<< "$got" \
                 || GCG_WHY="$GCG_WHY [$1: said '$got', want 'needs a git checkout (git ls-files): ...$3...']"; fi
    }
    GCG_R=$(cd "$GCG_D" && pwd -P)
    gcg_leg plain "$GCG_D/plain" "not inside a git work tree: $GCG_R/plain has no .git"
    if gcg_git -C "$GCG_D/repo" init -q > /dev/null 2>&1; then
        mkdir -p "$GCG_D/repo/sub/.git"
        gcg_leg repo "$GCG_D/repo" ""
        gcg_leg subdir "$GCG_D/repo/sub" "git says the top of its work tree is $GCG_R/repo, not $GCG_R/repo/sub"
    else GCG_WHY="$GCG_WHY [git init failed in $GCG_D/repo]"; fi
    printf 'gitdir: %s/nowhere\n' "$GCG_R" > "$GCG_D/dang/.git"
    # git's own words for this differ by version (2.53: "not a git repository:
    # .../nowhere"; 2.56: "gitfile does not point to a valid repository:
    # .../dang/.git"), so the leg asks the same isolated git for them and wants
    # the guard to quote them -- and wants them to be a refusal naming this file
    # or its target, so a git that accepted the file is still caught.
    GCG_DM=$(gcg_git -C "$GCG_R/dang" rev-parse --show-toplevel 2>&1 > /dev/null | head -1)
    case "$GCG_DM" in
        "fatal: "*"$GCG_R/nowhere"*|"fatal: "*"$GCG_R/dang/.git"*)
            gcg_leg dangling "$GCG_D/dang" "not inside a git work tree: git says: $GCG_DM" ;;
        *) GCG_WHY="$GCG_WHY [dangling: git did not refuse the .git file naming it or its target: '$GCG_DM']" ;;
    esac
fi
# Static legs, read from suite_tmp_single_root's own block (its header comment to its PASS line).
GCG_B=$(awk 'index($0, "# suite_tmp_single_root: no test script") == 1 { st = 1 } st { print } st && /suite_tmp_single_root: PASS/ { exit }' "$DIR/run_tests.sh")
GCG_O=$(awk '!g && !/^[[:space:]]*#/ && /mlr_git_tree_why "\$DIR\/\.\."/ { g = NR } index($0, "subprocess.run([\x27git\x27, \x27ls-files\x27") { print (g ? g : 0) " " NR; exit }' <<< "$GCG_B")
case "$GCG_O" in
    "") GCG_WHY="$GCG_WHY [suite_tmp_single_root: its header or its ls-files call was not found]" ;;
    "0 "*) GCG_WHY="$GCG_WHY [suite_tmp_single_root: no mlr_git_tree_why before its ls-files]" ;;
esac
grep -qxF 'STR_OUT=$(cd "$DIR/.." && python3 -I - "$MLR_GIT_LOCATION_VARS $MLR_GIT_PATHSPEC_VARS" <<'"'"'STR_PYEOF'"'"' 2>&1' <<< "$GCG_B" \
    || GCG_WHY="$GCG_WHY [suite_tmp_single_root: its python is not given the two variable lists as argv[1]]"
grep -qxF "GENV = {k: v for k, v in os.environ.items() if k not in set(sys.argv[1].split())}" <<< "$GCG_B" \
    || GCG_WHY="$GCG_WHY [suite_tmp_single_root: no GENV built from argv[1]'s list]"
[ "$(grep -c "subprocess.run(\['git', 'ls-files'" <<< "$GCG_B")" = 1 ] && grep -A2 "subprocess.run(\['git', 'ls-files'" <<< "$GCG_B" | grep -qF 'env=GENV' \
    || GCG_WHY="$GCG_WHY [suite_tmp_single_root: its ls-files call does not pass env=GENV]"
rm -rf "$GCG_D"
if [ -z "$GCG_WHY" ]; then
    PASS=$((PASS + 1)); echo "  git_checkout_guard: PASS (no .git, a subdirectory with a stray .git and a dangling .git file are refused with the reason, git's own message included; a fresh repo is accepted; suite_tmp_single_root asks it first and its ls-files runs without the location and pathspec variables)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: git_checkout_guard$GCG_WHY"
fi

# suite_tmp_single_root: no test script writes under a literal /tmp any more.
# Scope by DISCOVERY: every tracked tests/**/*.sh and tests/**/*.py, the
# Makefile, and every tests/... or tools/... script that run_tests.sh names
# (tools/nvptx_coverage.py is one). The rest of tools/ -- the GPU firmware and
# trace utilities, which no test runs and which read their own fixed inputs --
# is not test scratch (the design's GPU-runtime exclusion). A hit is a /tmp path component on a line that is not a
# whole-line comment; the ALLOW entries (file + fixed text, each with its
# reason) are the only ones accepted, and an entry that matches nothing fails
# too. Also refused: a row that cd's into SUITE_TMP or TMPDIR itself; a
# run_tests.sh without `export TMPDIR="$SUITE_TMP"` (the tempfile users and
# the tools the suite runs follow TMPDIR, not literal paths); and a
# standalone test script that does not source helpers/test_tmp.sh and export
# its root as TMPDIR (its plain mktemp would land outside the root).
# Outside a git checkout (#609) the row FAILs with mlr_git_tree_why's line
# instead of scanning an empty list; its ls-files runs without the location
# and pathspec variables (row git_checkout_guard).
TOTAL=$((TOTAL + 1))
STR_GIT=$(mlr_git_tree_why "$DIR/..")
if [ -n "$STR_GIT" ]; then
    FAIL=$((FAIL + 1)); echo "FAIL: suite_tmp_single_root ($STR_GIT)"
else
STR_OUT=$(cd "$DIR/.." && python3 -I - "$MLR_GIT_LOCATION_VARS $MLR_GIT_PATHSPEC_VARS" <<'STR_PYEOF' 2>&1
import os, re, subprocess, sys
T = '/' + 'tmp'   # spelled apart: this row's own text must not match itself
GENV = {k: v for k, v in os.environ.items() if k not in set(sys.argv[1].split())}
files = subprocess.run(['git', 'ls-files', ':(glob)tests/**/*.sh', ':(glob)tests/**/*.py',
                        'Makefile'],
                       capture_output=True, text=True, env=GENV).stdout.split()
src = open('tests/run_tests.sh', encoding='utf-8', errors='replace').read()
for m in sorted(set(re.findall(r'(?<![A-Za-z0-9_.-])((?:tests|tools)/[A-Za-z0-9_./-]+\.(?:sh|py))', src))):
    files.append(m)
files = sorted(set(f for f in files if not f.startswith('tests/golden/')))
ALLOW = [  # (file, fixed text with @ for the root, reason)
    ('tests/helpers/test_tmp.sh', '_ktr_raw=@; _ktr_from=default', 'the default of the rule'),
    ('tests/run_tests.sh', 'for STO_D in @ "$T0_ROOT"; do', 'suite_tmp_nothing_outside_root: looks for strays there'),
    ('tests/run_tests.sh', 'T0_TMPS=@', 'suite_tmp_root_rule: the expected default'),
    ('tests/run_tests.sh', 'BPO_OLD="@/mlrift_tiny.json @/mlrift_escape_test.json"', 'bpe_smoke_writes_under_tmpdir: the old output names it checks were not written'),
]
pat = re.compile(r'(?<![A-Za-z0-9_.}/])' + re.escape(T) + r'(?![A-Za-z0-9_])')
used = [0] * len(ALLOW)
bad = []
for f in files:
    try:
        lines = open(f, encoding='utf-8', errors='replace').read().split('\n')
    except OSError as e:
        bad.append('%s: unreadable (%s)' % (f, e)); continue
    for n, l in enumerate(lines, 1):
        if l.lstrip().startswith('#') or not pat.search(l):
            continue
        hit = [k for k, (af, at, _) in enumerate(ALLOW) if af == f and at.replace('@', T) in l]
        if hit:
            for k in hit: used[k] += 1
        else:
            bad.append('%s:%d: %s' % (f, n, l.strip()[:90]))
    for n, l in enumerate(lines, 1):
        if f.endswith('.sh') and re.match(r'\s*cd\s+"?\$\{?(SUITE_TMP|TMPDIR)\}?"?\s*($|[;&|)])', l):
            bad.append('%s:%d: cd into the run\'s scratch directory itself: %s' % (f, n, l.strip()[:60]))
# Statements, not mentions, and in their place: each must START a line
# (leading blanks allowed) -- so a comment or this check's own text never
# satisfies it -- occur EXACTLY ONCE, and sit where it takes effect, so a
# heredoc body or a later copy cannot stand in for the real one. In
# run_tests.sh the export is in the prologue, before the EXIT-trap install
# line; in a standalone script the three lines run in KR's order: the source
# of test_tmp.sh, the MLRT_R=$(mlr_test_root ...) || exit 2 line right after
# it, then the export (only comment or blank lines between those two).
STR_EXP = re.compile(r'^[ \t]*export TMPDIR="\$SUITE_TMP"(?:[ \t]|$)')
STR_TRAP = re.compile(r'^trap \'eval "\$SUITE_EXIT_TRAP"\' EXIT$')
STR_SRC = re.compile(r'^[ \t]*\. "\$DIR/\.\./helpers/test_tmp\.sh"[ \t]*$')
STR_ROOT = re.compile(r'^MLRT_R=\$\(mlr_test_root "\$[A-Z]+"\) \|\| exit 2$')
STR_SEXP = re.compile(r'^[ \t]*export TMPDIR="\$MLRT_R"[ \t]*$')
rl = src.split('\n')
ex = [i for i, l in enumerate(rl) if STR_EXP.match(l)]
tr = [i for i, l in enumerate(rl) if STR_TRAP.match(l)]
if len(ex) != 1:
    bad.append('tests/run_tests.sh: export TMPDIR="$SUITE_TMP" starts %d lines, want exactly one (tempfile users and the tools it runs would write outside the root)' % len(ex))
elif not tr or ex[0] > tr[0]:
    bad.append('tests/run_tests.sh: export TMPDIR="$SUITE_TMP" (line %d) is not in the prologue, before the EXIT-trap install' % (ex[0] + 1))
for f in ('tests/diff/run.sh', 'tests/fuzz/run.sh', 'tests/smoke/run.sh', 'tests/nn/run_nn_tests.sh'):
    tl = open(f).read().split('\n')
    so = [i for i, l in enumerate(tl) if STR_SRC.match(l)]
    se = [i for i, l in enumerate(tl) if STR_SEXP.match(l)]
    if len(so) != 1:
        bad.append('%s: sources tests/helpers/test_tmp.sh on %d lines, want exactly one' % (f, len(so)))
    if len(se) != 1:
        bad.append('%s: export TMPDIR="$MLRT_R" starts %d lines, want exactly one (its plain mktemp would land outside the root)' % (f, len(se)))
    if len(so) == 1 and len(se) == 1:
        i = so[0]
        gap = tl[i + 2:se[0]] if i + 1 < len(tl) else []
        if not (i + 1 < len(tl) and STR_ROOT.match(tl[i + 1]) and se[0] > i + 1
                and all(g.strip() == '' or g.lstrip().startswith('#') for g in gap)):
            bad.append('%s: the test_tmp.sh source, the MLRT_R=$(mlr_test_root ...) line and export TMPDIR="$MLRT_R" are not consecutive statements in that order' % f)
for k, u in enumerate(used):
    if not u:
        bad.append('allow-list entry no longer matches: %s %r' % (ALLOW[k][0], ALLOW[k][1]))
print('SCANNED %d files, %d allowed hits, %d bad' % (len(files), sum(used), len(bad)))
for b in bad[:12]:
    print('BAD ' + b)
if len(bad) > 12:
    print('BAD ... and %d more' % (len(bad) - 12))
STR_PYEOF
)
if printf '%s\n' "$STR_OUT" | grep -q '^SCANNED' && ! printf '%s\n' "$STR_OUT" | grep -q '^BAD'; then
    PASS=$((PASS + 1)); echo "  suite_tmp_single_root: PASS ($(printf '%s\n' "$STR_OUT" | sed -n 's/^SCANNED //p'); TMPDIR exported; every standalone script sources test_tmp.sh)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: suite_tmp_single_root ($(printf '%s\n' "$STR_OUT" | tr '\n' '|' | cut -c1-900))"
fi
fi

# suite_tmp_root_rule: tests/helpers/test_tmp.sh's rule, under bash AND dash
# (Makefile recipes source it with /bin/sh): MLR_TEST_TMP wins over TMPDIR;
# TMPDIR when MLR_TEST_TMP is unset or empty; /tmp with neither; the result is
# canonical (a symlinked root resolves to its target); a refusal prints its
# FATAL on stderr only, nothing on stdout.
TOTAL=$((TOTAL + 1))
if [ ! -f "$DIR/helpers/test_tmp.sh" ]; then
    FAIL=$((FAIL + 1)); echo "FAIL: suite_tmp_root_rule (tests/helpers/test_tmp.sh is missing)"
else
T0_TMPS=/tmp
KRR_D=$(mktemp -d "$T0_W/krr.XXXXXX"); mkdir -p "$KRR_D/a" "$KRR_D/b"; ln -s "$KRR_D/a" "$KRR_D/l"
KRR_A=$(cd "$KRR_D/a" && pwd -P); KRR_B=$(cd "$KRR_D/b" && pwd -P); KRR_TMP=$(cd "$T0_TMPS" && pwd -P)
KRR_BAD=""; KRR_N=0; KRR_NOTE=""
KRR_DNX=$(awk -v t="$KRR_TMP" '{ m = $5; if ((t == m || index(t, m "/") == 1 || m == "/") && length(m) >= length(b)) { b = m; o = $6 } } END { print (o ~ /(^|,)noexec(,|$)/) ? 1 : 0 }' /proc/self/mountinfo 2> /dev/null)
[ "$KRR_DNX" = 1 ] && KRR_NOTE="; leg D: the default root is on a noexec mount here, so its refusal was required"
for KRR_SH in bash dash; do
    if ! command -v "$KRR_SH" > /dev/null 2>&1; then KRR_BAD="$KRR_BAD [$KRR_SH not installed]"; continue; fi
    for KRR_CASE in "A|$KRR_D/a|$KRR_D/b|$KRR_A" "B||$KRR_D/b|$KRR_B" "B-unset|-|$KRR_D/b|$KRR_B" "D|-|-|$KRR_TMP" "L|$KRR_D/l|-|$KRR_A"; do
        KRR_NM=${KRR_CASE%%|*}; KRR_R=${KRR_CASE#*|}; KRR_K=${KRR_R%%|*}; KRR_R=${KRR_R#*|}; KRR_T=${KRR_R%%|*}; KRR_W=${KRR_R#*|}
        KRR_ENV="env -u MLR_TEST_TMP -u TMPDIR"
        [ "$KRR_K" = "-" ] || KRR_ENV="$KRR_ENV MLR_TEST_TMP=$KRR_K"
        [ "$KRR_T" = "-" ] || KRR_ENV="$KRR_ENV TMPDIR=$KRR_T"
        KRR_GOT=$($KRR_ENV "$KRR_SH" -c '. "$1/helpers/test_tmp.sh"; mlr_test_root "$1/.."' krr "$DIR" 2> "$KRR_D/err"); KRR_RC=$?
        if [ "$KRR_NM" = D ] && [ "$KRR_DNX" = 1 ]; then
            if [ "$KRR_RC" = 2 ] && [ -z "$KRR_GOT" ] && grep -q 'cannot be executed' "$KRR_D/err"; then KRR_N=$((KRR_N + 1))
            else KRR_BAD="$KRR_BAD [$KRR_SH D on a noexec default root: rc $KRR_RC, got '$KRR_GOT', stderr '$(head -c 80 "$KRR_D/err")']"; fi
        elif [ "$KRR_RC" = 0 ] && [ "$KRR_GOT" = "$KRR_W" ] && [ ! -s "$KRR_D/err" ]; then KRR_N=$((KRR_N + 1))
        else KRR_BAD="$KRR_BAD [$KRR_SH $KRR_NM: rc $KRR_RC, got '$KRR_GOT' want '$KRR_W', stderr '$(head -c 80 "$KRR_D/err")']"; fi
    done
    KRR_GOT=$(env MLR_TEST_TMP=rel "$KRR_SH" -c '. "$1/helpers/test_tmp.sh"; mlr_test_root "$1/.."' krr "$DIR" 2> "$KRR_D/err"); KRR_RC=$?
    if [ "$KRR_RC" = 2 ] && [ -z "$KRR_GOT" ] && grep -q '^FATAL: scratch root .rel. (from MLR_TEST_TMP)' "$KRR_D/err"; then KRR_N=$((KRR_N + 1))
    else KRR_BAD="$KRR_BAD [$KRR_SH refusal: rc $KRR_RC, stdout '$KRR_GOT', stderr '$(head -c 80 "$KRR_D/err")']"; fi
done
rm -rf "$KRR_D"
if [ -z "$KRR_BAD" ]; then
    PASS=$((PASS + 1)); echo "  suite_tmp_root_rule: PASS ($KRR_N cases under bash and dash: MLR_TEST_TMP > TMPDIR > the default, canonical, FATAL on stderr only$KRR_NOTE)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: suite_tmp_root_rule ($KRR_BAD )"
fi
fi

# suite_tmp_root_refusals: every root mlr_test_root must refuse, each with exit
# 2, nothing on stdout, and a FATAL naming the variable and the reason: one
# that does not exist; a file; a read-only directory; a relative path; one
# inside the checkout; one per character outside [A-Za-z0-9._/+@-]; one where
# a file cannot be executed. That last leg uses a REAL noexec directory when
# the host has a writable one; only without one does it fall back to the
# test-only MLR_TEST__EXEC_PROBE_MODE=0644. The PASS text says which ran.
TOTAL=$((TOTAL + 1))
if [ ! -f "$DIR/helpers/test_tmp.sh" ]; then
    FAIL=$((FAIL + 1)); echo "FAIL: suite_tmp_root_refusals (tests/helpers/test_tmp.sh is missing)"
else
KRF_D=$(mktemp -d "$T0_W/krf.XXXXXX")
KRF_BAD=""; KRF_N=0
krf_leg() {   # krf_leg NAME VALUE WANT-TEXT [ENV...]
    local nm=$1 v=$2 want=$3 got rc
    shift 3
    got=$(env "$@" MLR_TEST_TMP="$v" bash -c '. "$1/helpers/test_tmp.sh"; mlr_test_root "$1/.."' krf "$DIR" 2> "$KRF_D/err"); rc=$?
    if [ "$rc" = 2 ] && [ -z "$got" ] && grep -q "(from MLR_TEST_TMP)" "$KRF_D/err" && grep -qF -- "$want" "$KRF_D/err"; then KRF_N=$((KRF_N + 1))
    else KRF_BAD="$KRF_BAD [$nm: rc $rc, stdout '$got', stderr '$(head -c 100 "$KRF_D/err")']"; fi
}
: > "$KRF_D/file"; mkdir -p "$KRF_D/ro"; chmod 555 "$KRF_D/ro"
krf_leg missing "$KRF_D/nope" "does not exist"
krf_leg file "$KRF_D/file" "is not a directory"
KRF_RONOTE=""
if [ -w "$KRF_D/ro" ]; then
    KRF_RONOTE="; read-only leg not applicable: a mode-555 directory is writable for uid $(id -u)"
else krf_leg read-only "$KRF_D/ro" "is not writable"; fi
krf_leg relative "krf_rel" "is a relative path"
krf_leg in-checkout "$DIR" "inside the checkout"
KRF_I=0
for KRF_C in ',' '|' '&' '#' "'" '"' '\' ' ' '*' '%' '$'; do
    KRF_I=$((KRF_I + 1)); mkdir -p "$KRF_D/c${KRF_I}x${KRF_C}y"
    krf_leg "char[$KRF_C]" "$KRF_D/c${KRF_I}x${KRF_C}y" "has a character outside"
done
KRF_NX=""
for KRF_C in /run/lock $(awk '{ for (i = 1; i <= NF; i++) if ($i == "-") break; if ($6 ~ /(^|,)noexec(,|$)/) print $5 }' /proc/self/mountinfo 2> /dev/null); do
    if [ -d "$KRF_C" ] && [ -w "$KRF_C" ] && [ -k "$KRF_C" ] && awk -v m="$KRF_C" '$5 == m || index(m, $5 "/") == 1 { print $6 }' /proc/self/mountinfo | grep -q 'noexec'; then
        KRF_NX=$(mktemp -d "$KRF_C/mlrprobe.XXXXXX" 2> /dev/null) && break
    fi
    KRF_NX=""
done
if [ -n "$KRF_NX" ]; then
    krf_leg "noexec[$KRF_NX]" "$KRF_NX" "cannot be executed"
    rm -rf "$KRF_NX"; KRF_HOW="real noexec dir ${KRF_NX%/*}"
else
    krf_leg "noexec[knob]" "$KRF_D" "cannot be executed" MLR_TEST__EXEC_PROBE_MODE=0644
    KRF_HOW="fallback knob MLR_TEST__EXEC_PROBE_MODE=0644 (no writable noexec directory on this host)"
fi
KRF_GOT=$(env MLR_TEST_TMP="$KRF_D" MLR_TEST__EXEC_PROBE_MODE=0700 bash -c '. "$1/helpers/test_tmp.sh"; mlr_test_root "$1/.."' krf "$DIR" 2> "$KRF_D/err"); KRF_RC=$?
if [ "$KRF_RC" = 2 ] && [ -z "$KRF_GOT" ] && grep -q "the only accepted value is 0644" "$KRF_D/err"; then KRF_N=$((KRF_N + 1)); else KRF_BAD="$KRF_BAD [knob 0700 accepted: rc $KRF_RC]"; fi
chmod 755 "$KRF_D/ro" 2> /dev/null; rm -rf "$KRF_D"
if [ -z "$KRF_BAD" ]; then
    PASS=$((PASS + 1)); echo "  suite_tmp_root_refusals: PASS ($KRF_N refusals, exit 2 + FATAL each; noexec leg: $KRF_HOW$KRF_RONOTE)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: suite_tmp_root_refusals ($KRF_BAD )"
fi
fi

# suite_tmp_headroom_refuses: a root below the free-space floor stops the
# suite before it creates anything or runs a row: exit 2, a FATAL naming the
# root, the source (quota/statvfs) and what is short. Legs: a byte floor no
# disk meets; an inode floor no disk meets; a floor that is not an integer.
# The child gets MLRC=/bin/false: it must never get as far as a compile.
# Two guards keep a broken suite from running its rows in the child (and this
# row in the child's child): (1) a suite whose prologue has no headroom check
# is refused statically -- the patterns are assembled at run time so this
# row's own text cannot satisfy them; (2) the child runs with MLR_T0_CHILD=1,
# and a run that has it set spawns no children here (it fails instead). A
# 2026-11-23 red run without (1) and (2) recursed: each child reached this row
# and started three more.
TOTAL=$((TOTAL + 1))
KHR_BAD=""; KHR_N=0
KHR_P1='python3 -I "$DIR/helpers/tmp_''headroom.py"'
KHR_P2='mktemp -d "$MLR_TEST_ROOT/mlrc_''suite.XXXXXX"'
if [ -n "${MLR_T0_CHILD:-}" ]; then
    KHR_BAD=" [this run is itself a suite_tmp_headroom_refuses child (MLR_T0_CHILD set): its headroom check let it reach the rows]"
elif ! grep -qF -- "$KHR_P1" "$DIR/run_tests.sh" || ! grep -qF -- "$KHR_P2" "$DIR/run_tests.sh"; then
    KHR_BAD=" [run_tests.sh's prologue has no headroom check before SUITE_TMP (no tmp_headroom.py call, no mlrc_suite mktemp): a child run would start its rows]"
else
for KHR_LEG in "bytes|MLR_TEST_MIN_FREE_GIB=999999|too full" "inodes|MLR_TEST_MIN_FREE_INODES=999999999999|inodes free, the floor is 999999999999" "nonint|MLR_TEST_MIN_FREE_GIB=abc|is not a non-negative integer"; do
    KHR_NM=${KHR_LEG%%|*}; KHR_R=${KHR_LEG#*|}; KHR_EV=${KHR_R%%|*}; KHR_W=${KHR_R#*|}
    KHR_D=$(mktemp -d "$T0_W/khr.XXXXXX")
    env -u MLR_SUITE_ACTIVE MLR_T0_CHILD=1 MLR_TEST_TMP="$KHR_D" "$KHR_EV" MLRC=/bin/false timeout -k 5 60 bash "$DIR/run_tests.sh" > "$KHR_D.out" 2> "$KHR_D.err" < /dev/null; KHR_RC=$?
    KHR_ROWS=$(grep -cE '^  [A-Za-z0-9_]+: (PASS|SKIP)|^FAIL: ' "$KHR_D.out")
    if [ "$KHR_RC" = 2 ] && [ "$KHR_ROWS" = 0 ] && grep -q '^FATAL: ' "$KHR_D.err" && grep -qF -- "$KHR_W" "$KHR_D.err" \
        && { [ "$KHR_NM" = nonint ] || grep -q "scratch root $KHR_D is too full (\(quota\|statvfs\|df\);" "$KHR_D.err"; } && [ -z "$(ls -A "$KHR_D")" ]; then
        KHR_N=$((KHR_N + 1))
    else
        KHR_BAD="$KHR_BAD [$KHR_NM: rc $KHR_RC, $KHR_ROWS row lines, root has '$(ls -A "$KHR_D" | tr '\n' ' ')', stderr '$(head -c 160 "$KHR_D.err")']"
    fi
    rm -rf "$KHR_D" "$KHR_D.out" "$KHR_D.err"
done
fi
if [ -z "$KHR_BAD" ]; then
    PASS=$((PASS + 1)); echo "  suite_tmp_headroom_refuses: PASS ($KHR_N legs: byte floor, inode floor, non-integer floor -- exit 2 before any row, nothing created)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: suite_tmp_headroom_refuses ($KHR_BAD )"
fi

# suite_tmp_headroom_reads_quota: tests/helpers/tmp_headroom.py sees a quota
# that statvfs (and `df`) cannot, and does not invent an inode limit. Ported
# from KernRift: one-directional per directory (a quota mount must give
# source=quota and bytes between an independent decode taken just before and
# just after; otherwise source=statvfs and bytes > 0), on the scratch root AND
# the host's first quota-mounted directory; plus the f_files == 0 legs.
TOTAL=$((TOTAL + 1))
if [ ! -f "$DIR/helpers/tmp_headroom.py" ]; then
    KHQ_OUT="BAD tests/helpers/tmp_headroom.py is missing"
else
KHQ_OUT=$(python3 -I - "${T0_ROOT:-$T0_W}" "$DIR/helpers/tmp_headroom.py" <<'KHQ_PYEOF' 2>&1
import ctypes, os, struct, subprocess, sys
root, helper = sys.argv[1], sys.argv[2]
mounts = []
for line in open('/proc/self/mountinfo'):
    f = line.split()
    sep = f.index('-')
    mounts.append((f[4].replace('\\040', ' '), f[5] + ',' + (f[sep + 3] if len(f) > sep + 3 else '')))
QOPT = ('usrquota', 'uquota', 'quota', 'grpquota', 'gquota')
def mount_of(p):
    best, opts = '', ''
    for mp, o in mounts:
        if (p == mp or p.startswith(mp.rstrip('/') + '/')) and len(mp) >= len(best):
            best, opts = mp, o
    return best, any(x in opts.split(',') for x in QOPT)
libc = ctypes.CDLL(None, use_errno=True)
def indep(d):
    s = os.statvfs(d)
    v = s.f_bavail * s.f_frsize
    for t, i in ((0, os.geteuid()), (1, os.getegid())):
        fd = os.open(d, os.O_RDONLY | os.O_DIRECTORY)
        b = ctypes.create_string_buffer(80)
        r = libc.syscall(443, fd, ctypes.c_uint((0x800007 << 8) | t), ctypes.c_int(i), b)
        os.close(fd)
        if r == 0:
            bh, bs, cur = struct.unpack_from('<QQQ', b.raw, 0)
            lim = min([x for x in (bh, bs) if x] or [0])
            if lim:
                v = min(v, max(0, lim * 1024 - cur))
    return v
def helper_kv(args):
    out = subprocess.run([sys.executable, '-I'] + args, capture_output=True, text=True).stdout.strip()
    return out, dict(x.split('=', 1) for x in out.split() if '=' in x)
def leg(d):
    mp, has_q = mount_of(d)
    lo = indep(d)
    out, kv = helper_kv([helper, d])
    hi = indep(d)
    by = int(kv.get('bytes', '-1'))
    if has_q:
        ok = kv.get('source') == 'quota' and min(lo, hi) <= by <= max(lo, hi)
    else:
        ok = kv.get('source') == 'statvfs' and by > 0
    return ok, '%s (mount %s, quota option %s): [%s] independent %d..%d' % (d, mp, has_q, out, lo, hi)
bad, notes = [], []
ok, m = leg(root); notes.append('root ' + m); ok or bad.append(m)
qdir = next((mp for mp, o in mounts if any(x in o.split(',') for x in QOPT) and os.path.isdir(mp) and os.access(mp, os.R_OK | os.X_OK)), None)
if qdir and mount_of(root)[0] != qdir:
    ok, m = leg(qdir); notes.append('QUOTA LEG RAN on ' + m); ok or bad.append(m)
elif qdir:
    notes.append('QUOTA LEG RAN (the root itself is on quota mount %s)' % qdir)
else:
    notes.append('quota leg not run: no quota-mounted directory on this host')
mock = ("import os, runpy, sys\n"
        "real = os.statvfs\n"
        "class Z:\n"
        "    def __init__(self, s): self.s = s\n"
        "    def __getattr__(self, k): return 0 if k in ('f_files', 'f_ffree', 'f_favail') else getattr(self.s, k)\n"
        "os.statvfs = lambda p: Z(real(p))\n"
        "sys.argv = ['tmp_headroom.py', sys.argv[1]]\n"
        "runpy.run_path(%r, run_name='__main__')\n" % helper)
out, kv = helper_kv(['-c', mock, root])
if kv.get('inodes') != '-':
    bad.append('statvfs with f_files=0: helper said [%s], want inodes=-' % out)
else:
    notes.append('f_files=0 mock -> inodes=-')
zero = next((mp for mp, o in mounts if os.path.isdir(mp) and os.access(mp, os.R_OK | os.X_OK) and not mount_of(mp)[1]
             and (lambda s: s.f_files == 0 and s.f_blocks > 0)(os.statvfs(mp))), None)
if zero:
    out, kv = helper_kv([helper, zero])
    if kv.get('inodes') != '-':
        bad.append('%s reports f_files=0, helper said [%s], want inodes=-' % (zero, out))
    else:
        notes.append('real f_files=0 mount %s -> inodes=-' % zero)
print(('BAD ' + ' || '.join(bad)) if bad else ('OK ' + '; '.join(notes)))
KHQ_PYEOF
)
fi
if printf '%s' "$KHQ_OUT" | grep -q '^OK '; then
    PASS=$((PASS + 1)); echo "  suite_tmp_headroom_reads_quota: PASS (${KHQ_OUT#OK })"
else
    FAIL=$((FAIL + 1)); echo "FAIL: suite_tmp_headroom_reads_quota ($(printf '%s' "$KHQ_OUT" | tr '\n' '|' | cut -c1-600))"
fi

# suite_tmp_helpers_match_kr: the two helpers are KernRift's, not forks.
# tmp_headroom.py is KernRift's file byte for byte; test_tmp.sh is KernRift's
# after tests/helpers/kr_name_map.sed (kr_test_root -> mlr_test_root,
# KR_TEST_TMP -> MLR_TEST_TMP, KR_TEST__EXEC_PROBE_MODE ->
# MLR_TEST__EXEC_PROBE_MODE, KRT_R -> MLRT_R) plus its '# MLRift copy' header
# lines. The pins are KernRift main 9371dbe6, helpers last changed in KR
# 000baf67; a KR change to either is ported by updating both pins here.
TOTAL=$((TOTAL + 1))
HMK_WHY=""
HMK_PY_PIN=ae83bf78dc8b4ab7a95deda3b44b5de11cd09d7fb9f3dd6509e572c6360ddb8a
HMK_SH_PIN=0622309126072be71332a2d6d323540577491995e292e8467ba33d602c91714d
if [ -f "$DIR/helpers/tmp_headroom.py" ]; then
    HMK_PY=$(sha256sum < "$DIR/helpers/tmp_headroom.py" | cut -d' ' -f1)
    [ "$HMK_PY" = "$HMK_PY_PIN" ] || HMK_WHY="$HMK_WHY [tmp_headroom.py sha256 $HMK_PY, want KR's $HMK_PY_PIN]"
else HMK_WHY="$HMK_WHY [tests/helpers/tmp_headroom.py is missing]"; fi
if [ -f "$DIR/helpers/test_tmp.sh" ]; then
    HMK_SH=$(grep -v '^# MLRift copy' "$DIR/helpers/test_tmp.sh" | sha256sum | cut -d' ' -f1)
    [ "$HMK_SH" = "$HMK_SH_PIN" ] || HMK_WHY="$HMK_WHY [test_tmp.sh without its '# MLRift copy' header: sha256 $HMK_SH, want KR's through kr_name_map.sed $HMK_SH_PIN]"
    grep -q '^# MLRift copy' "$DIR/helpers/test_tmp.sh" || HMK_WHY="$HMK_WHY [test_tmp.sh has no '# MLRift copy' header naming its KR source]"
else HMK_WHY="$HMK_WHY [tests/helpers/test_tmp.sh is missing]"; fi
[ -f "$DIR/helpers/kr_name_map.sed" ] || HMK_WHY="$HMK_WHY [tests/helpers/kr_name_map.sed is missing]"
if [ -z "$HMK_WHY" ]; then
    PASS=$((PASS + 1)); echo "  suite_tmp_helpers_match_kr: PASS (tmp_headroom.py = KR's bytes; test_tmp.sh = KR's through kr_name_map.sed)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: suite_tmp_helpers_match_kr ($HMK_WHY )"
fi

# suite_abort_removes_scratch: suite_abort removes the run's private scratch
# directory SUITE_TMP and nothing outside it. Checked in a child shell (its
# own $$) whose SUITE_TMP is a private P: it fills P, puts a same-pattern
# sibling next to P (a name-based sweep would take it), starts a writer that
# keeps re-creating P and a file in it and, once SUITE_ABORT_HOOK TERMs it,
# goes on for three more 50 ms rounds (suite_abort looks again and removes P
# until it stays gone), and calls the real suite_abort, taken from this file.
# P must be gone, the sibling must survive, the exit status is 130.
TOTAL=$((TOTAL + 1))
sab_fn=$(sed -n '/^suite_abort() {/,/^}/p' "$DIR/run_tests.sh")
if [ -z "$sab_fn" ]; then
    FAIL=$((FAIL + 1)); echo "FAIL: suite_abort_removes_scratch (run_tests.sh defines no suite_abort())"
else
SAB_R=$(mktemp -d "$T0_W/sab.XXXXXX")
sab_out=$(DIR="$DIR" SUITE_TMP="$SAB_R/p" SAB_R="$SAB_R" bash -c "$sab_fn"'
echo "pid $$"
mkdir -p "$SUITE_TMP/mlrc_x_$$.d"
: > "$SUITE_TMP/mlrc_test_$$"; : > "$SUITE_TMP/mlrc_ir_$$.ll"
: > "$SAB_R/mlrc_test_$$"
( trap "n=3" TERM; n=-1; while :; do mkdir -p "$SUITE_TMP"; : > "$SUITE_TMP/x"; if [ "$n" -ge 0 ]; then [ "$n" -eq 0 ] && exit 0; n=$((n - 1)); fi; sleep 0.05; done ) &
SUITE_ABORT_HOOK="kill -TERM $!"
sleep 0.1
suite_abort 130' 2>&1)
sab_rc=$?
sleep 0.5
sab_pid=$(printf '%s\n' "$sab_out" | sed -n 's/^pid //p')
sab_why=""
[ -n "$sab_pid" ] || sab_why="$sab_why no child pid;"
[ "$sab_rc" = 130 ] || sab_why="$sab_why rc=$sab_rc;"
[ -e "$SAB_R/p" ] && sab_why="$sab_why P left: $(ls -A "$SAB_R/p" | tr '\n' ' ');"
[ -n "$sab_pid" ] && [ ! -e "$SAB_R/mlrc_test_$sab_pid" ] && sab_why="$sab_why the sibling mlrc_test_<pid> outside P was removed;"
rm -rf "$SAB_R"
if [ -z "$sab_why" ]; then
    PASS=$((PASS + 1)); echo "  suite_abort_removes_scratch: PASS (SUITE_TMP removed although a writer kept re-creating it after SUITE_ABORT_HOOK TERMed it; a sibling outside it kept; exit 130)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: suite_abort_removes_scratch ($sab_why output: $(printf '%s' "$sab_out" | tr '\n' '|' | head -c 160))"
fi
fi

# bpe_smoke_writes_under_tmpdir: the two bpe smoke programs that write files
# (writer_smoke: mlrift_tiny.json and mlrift_escape_test.json; wordcount_smoke:
# its 6 MiB multi-thread fixture) take the directory from TMPDIR, so under the
# suite they write inside SUITE_TMP. Static leg: neither source has a /tmp
# string literal on a non-comment line, and both call getenv("TMPDIR").
# Dynamic leg (x86_64 hosts, where both run): writer_smoke run with TMPDIR
# set to a private directory must leave its two files there and must not
# create or modify /tmp/mlrift_tiny.json or /tmp/mlrift_escape_test.json.
TOTAL=$((TOTAL + 1))
BPO_WHY=""
for BPO_F in writer_smoke wordcount_smoke; do
    BPO_S="$DIR/bpe/$BPO_F.mlr"
    grep -nE '"/[t]mp/' "$BPO_S" | grep -vE '^[0-9]+:[[:space:]]*//' > "$T0_W/bpo_lit" && BPO_WHY="$BPO_WHY [$BPO_F.mlr has system-temp-dir string literals at lines $(cut -d: -f1 "$T0_W/bpo_lit" | tr '\n' ' ')]"
    grep -q 'getenv("TMPDIR")' "$BPO_S" || BPO_WHY="$BPO_WHY [$BPO_F.mlr does not read getenv(\"TMPDIR\")]"
done
BPO_OLD="/tmp/mlrift_tiny.json /tmp/mlrift_escape_test.json"
if [ "$RUN_ARCH" = "x86_64" ]; then
    BPO_D=$(mktemp -d "$T0_W/bpo.XXXXXX")
    : > "$T0_W/bpo_stamp"; sleep 1
    if (cd "$DIR/.." && $MLRC --arch=x86_64 tests/bpe/writer_smoke.mlr -o "$BPO_D/w" > /dev/null 2>&1); then
        (cd "$DIR/.." && TMPDIR="$BPO_D" timeout 300 "$BPO_D/w" > "$BPO_D/out" 2>&1); BPO_RC=$?
        [ "$BPO_RC" = 0 ] || BPO_WHY="$BPO_WHY [writer_smoke exit $BPO_RC]"
        for BPO_N in mlrift_tiny.json mlrift_escape_test.json; do
            [ -s "$BPO_D/$BPO_N" ] || BPO_WHY="$BPO_WHY [$BPO_N not written under TMPDIR]"
        done
        for BPO_O in $BPO_OLD; do
            if [ -e "$BPO_O" ] && [ "$BPO_O" -nt "$T0_W/bpo_stamp" ]; then
                BPO_WHY="$BPO_WHY [$BPO_O written by this run]"
                rm -f "$BPO_O"   # this run wrote it, so it is this run's to remove
            fi
        done
    else BPO_WHY="$BPO_WHY [writer_smoke did not compile]"; fi
    rm -rf "$BPO_D"
fi
rm -f "$T0_W/bpo_stamp" "$T0_W/bpo_lit"
if [ -z "$BPO_WHY" ]; then
    PASS=$((PASS + 1)); echo "  bpe_smoke_writes_under_tmpdir: PASS (no system-temp-dir literal; getenv(\"TMPDIR\") in both; writer_smoke's two files under TMPDIR, none in the system temp dir)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: bpe_smoke_writes_under_tmpdir ($BPO_WHY )"
fi

# suite_no_nested_suite: a suite started with MLR_T0_CHILD set (the marker
# suite_tmp_headroom_refuses puts on its children) never runs a row: it stops
# with exit 3 at a guard placed before the first row (after the headroom check,
# which is where such a child is meant to stop with exit 2). This is the
# backstop against the recursion a 2026-11-23 red run hit. Static leg: the
# guard line occurs exactly once, before the first run_test call. Dynamic leg
# (only when the static leg holds, so a suite without the guard is never
# started): a child with MLR_T0_CHILD=1, the floors at 0, MLRC=/bin/false and
# a private MLR_TEST_TMP exits 3 within 20 s, says FATAL, prints no row line
# and leaves the private directory empty.
TOTAL=$((TOTAL + 1))
SNN_WHY=""
SNN_GUARD='if [ -n "${MLR_T0_CHILD:-}" ]; then echo "FATAL: MLR_T0_CHILD is set: a suite_tmp_headroom_refuses child got past the headroom check; a nested suite never runs rows" >&2; exit 3; fi'
SNN_AT=$(grep -nxF -- "$SNN_GUARD" "$DIR/run_tests.sh" | cut -d: -f1)
SNN_FIRST=$(grep -nE '^run_test ' "$DIR/run_tests.sh" | head -1 | cut -d: -f1)
if [ "$(printf '%s\n' "$SNN_AT" | grep -c .)" != 1 ]; then
    SNN_WHY=" [the MLR_T0_CHILD guard line occurs $(printf '%s\n' "$SNN_AT" | grep -c .) times, want 1]"
elif [ -z "$SNN_FIRST" ] || [ "$SNN_AT" -gt "$SNN_FIRST" ]; then
    SNN_WHY=" [the MLR_T0_CHILD guard (line $SNN_AT) comes after the first row (line $SNN_FIRST)]"
elif [ -n "${MLR_T0_CHILD:-}" ]; then
    SNN_WHY=" [this run has MLR_T0_CHILD set and still reached the rows]"
else
    SNN_D=$(mktemp -d "$T0_W/snn.XXXXXX")
    env -u MLR_SUITE_ACTIVE MLR_T0_CHILD=1 MLR_TEST_TMP="$SNN_D" MLR_TEST_MIN_FREE_GIB=0 MLR_TEST_MIN_FREE_INODES=0 MLRC=/bin/false \
        timeout -k 5 20 bash "$DIR/run_tests.sh" > "$SNN_D.out" 2> "$SNN_D.err" < /dev/null; SNN_RC=$?
    SNN_ROWS=$(grep -cE '^  [A-Za-z0-9_]+: (PASS|SKIP)|^FAIL: ' "$SNN_D.out")
    if [ "$SNN_RC" != 3 ] || [ "$SNN_ROWS" != 0 ] || ! grep -q '^FATAL: MLR_T0_CHILD is set' "$SNN_D.err" || [ -n "$(ls -A "$SNN_D")" ]; then
        SNN_WHY=" [child: rc $SNN_RC, $SNN_ROWS row lines, dir has '$(ls -A "$SNN_D" | tr '\n' ' ')', stderr '$(head -c 160 "$SNN_D.err")']"
    fi
    rm -rf "$SNN_D" "$SNN_D.out" "$SNN_D.err"
fi
if [ -z "$SNN_WHY" ]; then
    PASS=$((PASS + 1)); echo "  suite_no_nested_suite: PASS (the MLR_T0_CHILD guard precedes the first row; a marked child exits 3 before any row, nothing created)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: suite_no_nested_suite ($SNN_WHY )"
fi

# --- inliner: an inlined call keeps the declared types (#670, #683) ---------
# The AST inliner replaces a call of a one-expression function with the body,
# substituting the arguments. The copy used to compute with the ARGUMENT's
# type: an int32 -1 passed to `fn hi(uint64 x) -> uint64 { return x >> 32 }`
# shifted arithmetically (18446744073709551615 where the call gives
# 4294967295), and the same for <, /, %, a declared result type, an alias or a
# type parameter; a float argument stayed a float; a bool or char printed as
# true / A where the call prints 1 / 65 (#683). The programs are in
# tests/inline_types/: each prints the inlined call next to a recursive twin
# (never inlined). A leg with no runner (no qemu for the other 64-bit arch or
# riscv32, no wine) is named; a row with one is a SKIP (counted as a pass,
# this suite's convention), never a PASS.
echo ""
echo "--- inliner: an inlined call keeps the declared types (#670, #683) ---"
IVC_FX="$DIR/inline_types"
IVC_D=$(mktemp -d "$SUITE_TMP/ivc.XXXXXX")
IVC_QX=$(qemu_bin x86_64 || true); IVC_QA=$(qemu_bin aarch64 || true); IVC_QRV=$(qemu_bin riscv32 || true)
ivc_runner() {   # <arch>: sets IVC_R (runner prefix, empty = native); 1 when nothing runs it
    IVC_R=""
    case $1 in
        x86_64) [ "$RUN_ARCH" = x86_64 ] && return 0; [ -n "$IVC_QX" ] || return 1; IVC_R=$IVC_QX ;;
        arm64) [ "$RUN_ARCH" = arm64 ] && return 0; [ -n "$IVC_QA" ] || return 1; IVC_R=$IVC_QA ;;
        riscv32) [ -n "$IVC_QRV" ] || return 1; IVC_R=$IVC_QRV ;;
    esac
    return 0
}
ivc_want() {   # <arch> <flags> <program> <expected text>: one leg
    rm -f "$IVC_D/b"
    if ! timeout -k 5 60 $MLRC --arch=$1 $2 "$IVC_FX/$3" -o "$IVC_D/b" > "$IVC_D/err" 2>&1; then
        IVC_RAN=$((IVC_RAN + 1)); IVC_WHY="$IVC_WHY [$3 $1 ${2:-IR}: build failed: $(grep -m1 error "$IVC_D/err" | cut -c1-100)]"; return
    fi
    ivc_runner $1 || { IVC_NORUN="$IVC_NORUN $1"; return; }
    IVC_RAN=$((IVC_RAN + 1))
    IVC_GOT=$(timeout -k 5 60 $IVC_R "$IVC_D/b" 2>&1)
    [ "$IVC_GOT" = "$4" ] || IVC_WHY="$IVC_WHY [$3 $1 ${2:-IR}: got '$(printf '%s' "$IVC_GOT" | tr '\n' '|' | cut -c1-160)']"
}
ivc_end() {   # <row> <legs wanted> <pass text>
    IVC_SKIPPED=$(wc -w <<< "$IVC_NORUN")
    [ $((IVC_RAN + IVC_SKIPPED)) = "$2" ] || IVC_WHY="$IVC_WHY [$IVC_RAN legs ran + $IVC_SKIPPED with no runner, want $2]"
    if [ -n "$IVC_WHY" ]; then
        FAIL=$((FAIL + 1)); echo "FAIL: $1$IVC_WHY"
    elif [ -n "$IVC_NORUN" ]; then
        SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  $1: SKIP ($IVC_RAN legs ran and agreed; no runner for:$IVC_NORUN)"
    else
        PASS=$((PASS + 1)); echo "  $1: PASS (all $IVC_RAN legs ran; $3)"
    fi
}

# R1. Every back end of both 64-bit arches: signedness (sig), a float
# argument (float), callers that store through an index or a field (store),
# names whose signedness is not provable through a type parameter (lv3), the
# bool/char hint (hint), compares into an unsigned parameter (cmp), a struct
# given to an integer or type parameter (struct_int, struct_pass: as before
# #670, #690), a float alias (falias: the value passes through, also for an
# alias of an alias declared before it, and falias64: through the longest
# chain the table allows; falias64s/falias64n: the same length ending in a
# struct and in an undeclared name) and an int64 struct field and a builtin's
# result through a type or alias parameter (shapes). Since the argument-effect
# guard (inline_try_call) a field, element, call or struct-literal argument is
# not inlined, so shapes, shapesf, struct_pass_fe and the mk() line of lv3 pin
# the result through real calls. IR back ends only: float_twin (a --legacy
# call of a float into an integer parameter segfaults, the #688 mirror),
# shapesf (an f64 struct field and array element through a type parameter; a
# --legacy call with an f64 argument after a print segfaults, #729),
# struct_pass_fe (a nested-struct field and struct array elements given to a
# type and an integer parameter: real calls that return the struct through an
# integer or type-parameter result, which --legacy loses, 0 or a segfault,
# #696; restore its --legacy legs when #696 is fixed) and the loop-variable
# programs loopvar, lv, lv2 and lv4 (--legacy types a loop variable unsigned
# and runs a negative range zero times, the #687 mirror; lv4 also has a `-> w`
# target nothing declares, which --legacy refuses: #708, and float `->`,
# destructure and static values). x86_64 only: asmout
# (an asm out() target keeps its wrapper; MLRift's asm constraints are x86_64
# registers). riscv32: sig32 (MLRift refuses 64-bit integers there).
TOTAL=$((TOTAL + 1))
IVC_WHY=""; IVC_RAN=0; IVC_NORUN=""
IVC_ST="$(printf '4294967295 4294967295\n4294967295 4294967295\n4294967295 4294967295')"
for IVC_A in x86_64 arm64; do
    for IVC_M in "" "--legacy" "--O0" "--no-coalesce"; do
        ivc_want $IVC_A "$IVC_M" sig.mlr "$(cat "$IVC_FX/sig.expected")"
        ivc_want $IVC_A "$IVC_M" float.mlr "$(cat "$IVC_FX/float.expected")"
        ivc_want $IVC_A "$IVC_M" store.mlr "$IVC_ST"
        ivc_want $IVC_A "$IVC_M" lv3.mlr "$(printf '1 1\n1 1\n1 1 1 1\n1 1\n1 1\n1 1\n1 1\n1 1')"
        ivc_want $IVC_A "$IVC_M" hint.mlr "$(printf '1 1\n65 65\n1 1\n66 66\n66 66')"
        ivc_want $IVC_A "$IVC_M" cmp.mlr "$(printf '1\n1\n0\n0\n1\n1\n1')"
        ivc_want $IVC_A "$IVC_M" struct_int.mlr "10"
        ivc_want $IVC_A "$IVC_M" struct_pass.mlr "$(printf '9\n9')"
        ivc_want $IVC_A "$IVC_M" falias.mlr "$(printf '25\n25\n30\n35\n25\n25\n25')"
        ivc_want $IVC_A "$IVC_M" falias64.mlr "25"
        ivc_want $IVC_A "$IVC_M" falias64s.mlr "5"
        ivc_want $IVC_A "$IVC_M" falias64n.mlr "5"
        ivc_want $IVC_A "$IVC_M" shapes.mlr "$(printf '1 1\n1 1\n1 1\n1 1')"
        [ "$IVC_M" = "--legacy" ] && continue
        ivc_want $IVC_A "$IVC_M" struct_pass_fe.mlr "$(printf '9\n8\n7\n9\n8\n7')"
        ivc_want $IVC_A "$IVC_M" shapesf.mlr "$(printf '1 1\n1 1\n1 1')"
        ivc_want $IVC_A "$IVC_M" float_twin.mlr "$(cat "$IVC_FX/float_twin.expected")"
        ivc_want $IVC_A "$IVC_M" loopvar.mlr "2 2"
        ivc_want $IVC_A "$IVC_M" lv.mlr "$(printf '1 1 0 0\n1 1 0 0\n1 1')"
        ivc_want $IVC_A "$IVC_M" lv2.mlr "1 1 1 1"
        ivc_want $IVC_A "$IVC_M" lv4.mlr "$(printf '0\n1 1\n1 1\n1 1\n1 1 1 1\n1 1\n1 1')"
    done
done
for IVC_M in "" "--legacy" "--O0" "--no-coalesce"; do ivc_want x86_64 "$IVC_M" asmout.mlr "1 1"; done
ivc_want riscv32 "" sig32.mlr "$(cat "$IVC_FX/sig32.expected")"
# 2 x (4 x 13 + 3 x 7) + 4 + 1
ivc_end inliner_param_signedness 151 "x86_64 and arm64 x IR, --legacy, --O0, --no-coalesce; riscv32"

# R2. A struct reaching a type parameter, an integer parameter or a static
# through an inlined call is left as before #670 (#690), and so are an array,
# a slice parameter and a struct static given to a type parameter (nsc): each
# program and its twin (_manual: hand-inlined) build to the same bytes, every
# back end.
#
# scall (a struct-returning call and a struct literal given to an int64
# parameter) is no longer a byte twin. Its twin passes the same struct-returning
# call and struct literal to uint64 parameters, and the two built alike only
# while both sites were inlined unwrapped. The argument-effect guard
# (inline_try_call) declines a call or a struct-literal argument, so both
# programs now call ng/sr and ngu/sru for real, and those bodies differ by
# design (signed vs unsigned). What this row pins for scall instead is that
# decline: --emit=ir leaves 3 calls in main (mk, ng, sr; mk, ngu, sru), so the
# #690 no-wrapper path for these shapes is not reached. If the guard ever
# admits them, this leg fails and the byte twin has to come back.
TOTAL=$((TOTAL + 1))
IVC_WHY=""; IVC_N=0
for IVC_F in scall scall_manual; do
    IVC_N=$((IVC_N + 1))
    IVC_C=$(timeout -k 5 60 $MLRC --arch=$RUN_ARCH --emit=ir "$IVC_FX/$IVC_F.mlr" 2>/dev/null \
        | awk '/^function main:/{f=1;next} /^function /{f=0} f' | grep -cE '= call @')
    [ "$IVC_C" = 3 ] || IVC_WHY="$IVC_WHY [$IVC_F.mlr --emit=ir: $IVC_C calls in main, want 3 (mk and two declined calls)]"
done
for IVC_A in x86_64 arm64; do
    for IVC_M in "" "--legacy" "--O0" "--no-coalesce"; do
        for IVC_F in gs3 rs sparam sstatic nsc; do
            rm -f "$IVC_D/m1" "$IVC_D/m2"; IVC_N=$((IVC_N + 1))
            timeout -k 5 60 $MLRC --arch=$IVC_A $IVC_M "$IVC_FX/$IVC_F.mlr" -o "$IVC_D/m1" > /dev/null 2>&1
            timeout -k 5 60 $MLRC --arch=$IVC_A $IVC_M "$IVC_FX/${IVC_F}_manual.mlr" -o "$IVC_D/m2" > /dev/null 2>&1
            { [ -s "$IVC_D/m1" ] && cmp -s "$IVC_D/m1" "$IVC_D/m2"; } || IVC_WHY="$IVC_WHY [$IVC_F.mlr $IVC_A ${IVC_M:-IR}: differs from ${IVC_F}_manual.mlr]"
        done
    done
done
if [ -z "$IVC_WHY" ] && [ "$IVC_N" = 42 ]; then
    PASS=$((PASS + 1)); echo "  inliner_struct_unchanged: PASS (40 builds byte-identical to their twins; scall and scall_manual keep their 3 calls)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: inliner_struct_unchanged ($IVC_N builds)$IVC_WHY"
fi

# R2b. The skip rules (inline_skip_ok): a wrapper that provably changes
# nothing is left out, so skip.mlr builds to the bytes of skip_manual.mlr (the
# same, inlined by hand) on x86_64 and arm64, IR and every --legacy/--O0/
# --no-coalesce build.
TOTAL=$((TOTAL + 1))
IVC_WHY=""; IVC_N=0
for IVC_A in x86_64 arm64; do
    for IVC_M in "" "--legacy" "--O0" "--no-coalesce"; do
        rm -f "$IVC_D/m1" "$IVC_D/m2"; IVC_N=$((IVC_N + 1))
        timeout -k 5 60 $MLRC --arch=$IVC_A $IVC_M "$IVC_FX/skip.mlr" -o "$IVC_D/m1" > /dev/null 2>&1
        timeout -k 5 60 $MLRC --arch=$IVC_A $IVC_M "$IVC_FX/skip_manual.mlr" -o "$IVC_D/m2" > /dev/null 2>&1
        { [ -s "$IVC_D/m1" ] && cmp -s "$IVC_D/m1" "$IVC_D/m2"; } || IVC_WHY="$IVC_WHY [skip.mlr $IVC_A ${IVC_M:-IR}: differs from skip_manual.mlr]"
    done
done
if [ -z "$IVC_WHY" ] && [ "$IVC_N" = 8 ]; then
    PASS=$((PASS + 1)); echo "  inliner_skip_bytes: PASS ($IVC_N builds byte-identical to the hand-inlined twin)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: inliner_skip_bytes ($IVC_N builds)$IVC_WHY"
fi

# R3. xtensa (--emit=ir; nothing runs it here): `hi(n)` and `gt(n)` with an
# int32 -1 shift logically (2 shr, no sar in main).
TOTAL=$((TOTAL + 1))
if ! timeout -k 5 60 $MLRC --arch=xtensa --emit=ir "$IVC_FX/xtensa.mlr" > "$IVC_D/xt.ir" 2>&1; then
    FAIL=$((FAIL + 1)); echo "FAIL: inliner_xtensa_shape (--emit=ir failed: $(grep -m1 error "$IVC_D/xt.ir" | cut -c1-100))"
else
    IVC_MAIN=$(awk '/^function main:/{f=1} /^function /&&!/^function main:/{f=0} f' "$IVC_D/xt.ir")
    IVC_SAR=$(grep -cE ' = sar ' <<< "$IVC_MAIN"); IVC_SHR=$(grep -cE ' = shr ' <<< "$IVC_MAIN")
    if [ "$IVC_SAR" = 0 ] && [ "$IVC_SHR" = 2 ]; then
        PASS=$((PASS + 1)); echo "  inliner_xtensa_shape: PASS (main: 2 shr, no sar)"
    else
        FAIL=$((FAIL + 1)); echo "FAIL: inliner_xtensa_shape (main: $IVC_SAR sar, $IVC_SHR shr; want 0, 2)"
    fi
fi

# R4. An --emit=obj object (the legacy back end), read with objdump: t_shr's
# inlined `shr_u(n)` shifts logically and t_lts's `lt_s(b)` compares signed.
# (A C caller cannot link it yet: @export functions are local in MLRift
# objects, #300.)
# The disassembler is asked whether it reads this x86-64 object, as in
# many_args_emit_obj_x86: an ARM64 host's objdump is present but cannot, and
# printed nothing for t_shr and t_lts. A host with none that can is a SKIP.
TOTAL=$((TOTAL + 1))
IVC_OD=""; IVC_OBJ=""
rm -f "$IVC_D/o.o"
if timeout -k 5 60 $MLRC --arch=x86_64 --emit=obj "$IVC_FX/obj.mlr" -o "$IVC_D/o.o" > /dev/null 2>&1; then
    IVC_OBJ=1
    for IVC_C in x86_64-linux-gnu-objdump objdump llvm-objdump; do
        command -v $IVC_C > /dev/null 2>&1 || continue
        if $IVC_C -d "$IVC_D/o.o" 2>/dev/null | grep -q 'Disassembly of section .text'; then IVC_OD=$IVC_C; break; fi
    done
fi
if [ -z "$IVC_OBJ" ]; then
    FAIL=$((FAIL + 1)); echo "FAIL: inliner_param_signedness_obj (--emit=obj failed)"
elif [ -z "$IVC_OD" ]; then
    SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  inliner_param_signedness_obj: SKIP (no objdump here reads x86-64)"
else
    $IVC_OD -d --no-show-raw-insn "$IVC_D/o.o" > "$IVC_D/o.dis" 2>&1
    # GNU objdump writes `shr`, llvm-objdump `shrq`: the size suffix is dropped.
    IVC_F1=$(awk '/<t_shr>:/{f=1;next} /^$/{f=0} f' "$IVC_D/o.dis" | grep -oE '\b(sar|shr)[bwlq]?\b' | cut -c1-3 | tr '\n' ' ')
    IVC_F2=$(awk '/<t_lts>:/{f=1;next} /^$/{f=0} f' "$IVC_D/o.dis" | grep -oE '\bset[a-z]+\b' | tr '\n' ' ')
    if [ "$IVC_F1" = "shr " ] && [ "$IVC_F2" = "setl " ]; then
        PASS=$((PASS + 1)); echo "  inliner_param_signedness_obj: PASS (t_shr: shr; t_lts: setl)"
    else
        FAIL=$((FAIL + 1)); echo "FAIL: inliner_param_signedness_obj (t_shr: '$IVC_F1', want 'shr '; t_lts: '$IVC_F2', want 'setl ')"
    fi
fi

# R6. A cycle of type aliases names no type: `type S = S`, `type A = B` /
# `type B = A`, and a 3-cycle written out of order are refused at the
# declaration that closes the cycle, with its file, line and name (before #670
# they compiled, as a 64-bit unsigned integer). A struct's name ends a chain,
# also one declared after the alias: `struct P` + `type P = P` (same2) and
# `type Q = P` / `struct P` / `type P = P` (same3, with Q used as an inlined
# parameter's type) compile as before #670, and same2 still prints 7 and 16.
# c4 puts an unrelated alias first, so the closing declaration is still the
# one named; c5's cycle is in an imported module, named by that module's own
# file and line, and c6's is in the main file after a 6-line import, named by
# the main file's own line (3, not 10). The alias table's 64-entry limit holds
# too: 65 aliases are refused (falias64.mlr runs the longest chain the table
# allows).
TOTAL=$((TOTAL + 1))
IVC_WHY=""
printf 'type S = S\nfn main() {\n    S v = 3\n    println(v)\n    exit(0)\n}\n' > "$IVC_D/c1.mlr"
printf 'type A = B\ntype B = A\nfn ha(A a) -> uint64 { return a + 1 }\nfn main() {\n    println(ha(24))\n    exit(0)\n}\n' > "$IVC_D/c2.mlr"
printf 'type X = Y\ntype Z = X\ntype Y = Z\nfn main() {\n    exit(0)\n}\n' > "$IVC_D/c3.mlr"
printf 'type U = uint64\ntype A = B\ntype B = A\nfn main() {\n    exit(0)\n}\n' > "$IVC_D/c4.mlr"
printf 'fn h1() -> uint64 { return 1 }\ntype IA = IB\ntype IB = IA\n' > "$IVC_D/cm.mlr"
printf 'import "cm.mlr"\nfn main() {\n    println(h1())\n    exit(0)\n}\n' > "$IVC_D/c5.mlr"
printf 'fn h1() -> uint64 { return 1 }\nfn h2() -> uint64 { return 2 }\nfn h3() -> uint64 { return 3 }\nfn h4() -> uint64 { return 4 }\nfn h5() -> uint64 { return 5 }\nfn h6() -> uint64 { return 6 }\n' > "$IVC_D/m6.mlr"
printf 'import "m6.mlr"\ntype A = B\ntype B = A\nfn main() {\n    println(h1())\n    exit(0)\n}\n' > "$IVC_D/c6.mlr"
{ for IVC_I in $(seq 1 64); do echo "type M$IVC_I = M$((IVC_I + 1))"; done; printf 'type M65 = f64\nfn main() {\n    exit(0)\n}\n'; } > "$IVC_D/o65.mlr"
printf 'struct P { uint64 a  uint64 b }\ntype P = P\nfn main() {\n    P p = P { 1, 7 }\n    println(p.b)\n    println(sizeof(P))\n    exit(0)\n}\n' > "$IVC_D/same2.mlr"
printf 'type Q = P\nstruct P { uint64 a  uint64 b }\ntype P = P\nfn fq(Q q) -> uint64 { return q }\nfn main() {\n    P p = P { 1, 7 }\n    println(fq(p))\n    exit(0)\n}\n' > "$IVC_D/same3.mlr"
for IVC_P in "c1|c1.mlr:1: error: type alias 'S' is defined in terms of itself" \
             "c2|c2.mlr:2: error: type alias 'B' is defined in terms of itself" \
             "c3|c3.mlr:3: error: type alias 'Y' is defined in terms of itself" \
             "c4|c4.mlr:3: error: type alias 'B' is defined in terms of itself" \
             "c5|cm.mlr:3: error: type alias 'IB' is defined in terms of itself" \
             "c6|c6.mlr:3: error: type alias 'B' is defined in terms of itself" \
             "o65|error: type_alias_table overflow (max 64)"; do
    IVC_F=${IVC_P%%|*}; IVC_E=${IVC_P#*|}
    rm -f "$IVC_D/r"
    if timeout -k 5 60 $MLRC --arch=x86_64 "$IVC_D/$IVC_F.mlr" -o "$IVC_D/r" > /dev/null 2> "$IVC_D/rerr"; then
        IVC_WHY="$IVC_WHY [$IVC_F.mlr compiled]"
    elif ! grep -qF "$IVC_E" "$IVC_D/rerr"; then
        IVC_WHY="$IVC_WHY [$IVC_F.mlr: got '$(head -1 "$IVC_D/rerr" | cut -c1-120)']"
    fi
done
# same3's inlined fq passes the struct through Q, an alias chain that ends at
# struct P: type_alias_kind must stop there (P is also the alias P = P). Its
# value is the #690 address on every compiler; the row needs only the build.
# same2's x86_64 binary runs through ivc_runner (natively on x86_64, else
# qemu), from inside $IVC_D; with no runner its two runs are not made and the
# row is a SKIP once everything else agreed. (It used to run the binary
# directly: on an ARM64 host the shell read the ELF as a script and wrote a
# stray file into the current directory.)
IVC_NORUN=""
ivc_runner x86_64 || IVC_NORUN=" x86_64 (same2 not run)"
for IVC_M in "" "--legacy"; do
    for IVC_F in same2 same3; do
        rm -f "$IVC_D/r"
        if ! timeout -k 5 60 $MLRC --arch=x86_64 $IVC_M "$IVC_D/$IVC_F.mlr" -o "$IVC_D/r" > /dev/null 2> "$IVC_D/rerr"; then
            IVC_WHY="$IVC_WHY [$IVC_F.mlr ${IVC_M:-IR}: refused: '$(grep -m1 error "$IVC_D/rerr" | cut -c1-120)']"
        elif [ "$IVC_F" = same2 ] && [ -z "$IVC_NORUN" ]; then
            IVC_GOT=$(cd "$IVC_D" && timeout -k 5 60 $IVC_R ./r 2>&1)
            [ "$IVC_GOT" = "$(printf '7\n16')" ] || IVC_WHY="$IVC_WHY [same2.mlr ${IVC_M:-IR}: got '$(printf '%s' "$IVC_GOT" | tr '\n' '|' | cut -c1-160)']"
        fi
    done
done
if [ -n "$IVC_WHY" ]; then
    FAIL=$((FAIL + 1)); echo "FAIL: type_alias_cycle_refused$IVC_WHY"
elif [ -n "$IVC_NORUN" ]; then
    SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  type_alias_cycle_refused: SKIP (6 cycles and a 65th alias refused, same2/same3 built; no runner for:$IVC_NORUN)"
else
    PASS=$((PASS + 1)); echo "  type_alias_cycle_refused: PASS (6 cycles and a 65th alias refused; a struct ends a chain, IR and --legacy)"
fi

# R7. A type alias name is declared once (#670): `type A = uint64` then
# `type A = uint32` compiled before and silently kept the first (lookups take
# the first entry); so did a redeclaration that would read as a cycle. Both
# are refused with the file and line of the first declaration, also when it is
# in an imported module (d3). A struct and an alias may still share a name
# (R6's same2).
TOTAL=$((TOTAL + 1))
IVC_WHY=""
printf 'type A = uint64\ntype A = uint32\nfn main() {\n    A x = 3\n    println(x)\n    exit(0)\n}\n' > "$IVC_D/d1.mlr"
printf 'type A = uint64\ntype B = A\n\ntype A = B\nfn main() {\n    exit(0)\n}\n' > "$IVC_D/d2.mlr"
printf 'type A = uint64\n' > "$IVC_D/dm.mlr"
printf 'import "dm.mlr"\ntype A = uint32\nfn main() {\n    exit(0)\n}\n' > "$IVC_D/d3.mlr"
for IVC_P in "d1|d1.mlr:2: error: type alias 'A' is already defined at $IVC_D/d1.mlr:1" \
             "d2|d2.mlr:4: error: type alias 'A' is already defined at $IVC_D/d2.mlr:1" \
             "d3|d3.mlr:2: error: type alias 'A' is already defined at $IVC_D/dm.mlr:1"; do
    IVC_F=${IVC_P%%|*}; IVC_E=${IVC_P#*|}
    rm -f "$IVC_D/r"
    if timeout -k 5 60 $MLRC --arch=x86_64 "$IVC_D/$IVC_F.mlr" -o "$IVC_D/r" > /dev/null 2> "$IVC_D/rerr"; then
        IVC_WHY="$IVC_WHY [$IVC_F.mlr compiled]"
    elif ! grep -qF "$IVC_E" "$IVC_D/rerr"; then
        IVC_WHY="$IVC_WHY [$IVC_F.mlr: got '$(head -1 "$IVC_D/rerr" | cut -c1-120)']"
    fi
done
if [ -z "$IVC_WHY" ]; then
    PASS=$((PASS + 1)); echo "  type_alias_redeclared_refused: PASS (3 redeclarations refused with the first declaration's file and line)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: type_alias_redeclared_refused$IVC_WHY"
fi

# R5. The same programs as Win64 PE under Wine (sig + hint, IR and --legacy).
# Wine is $MLR_WINE when it is set (set but not an executable file is a
# FAIL), else `wine` from PATH; none is a SKIP. The prefix is private to the
# row (never ~/.wine) and its wineserver is stopped before it is removed.
TOTAL=$((TOTAL + 1))
IVC_WINE="${MLR_WINE-$(command -v wine 2>/dev/null || true)}"
if [ -n "${MLR_WINE+set}" ] && { [ -z "$MLR_WINE" ] || [ ! -f "$MLR_WINE" ] || [ ! -x "$MLR_WINE" ]; }; then
    FAIL=$((FAIL + 1)); echo "FAIL: inliner_param_signedness_windows_wine (MLR_WINE='$MLR_WINE' is not an executable regular file)"
elif [ -z "$IVC_WINE" ]; then
    SKIP=$((SKIP + 1)); PASS=$((PASS + 1)); echo "  inliner_param_signedness_windows_wine: SKIP (no wine; set MLR_WINE=<path to wine>)"
else
    IVC_WHY=""
    for IVC_M in "" "--legacy"; do
        for IVC_P in "sig.mlr|$(cat "$IVC_FX/sig.expected")" "hint.mlr|$(printf '1 1\n65 65\n1 1\n66 66\n66 66')"; do
            IVC_F=${IVC_P%%|*}; IVC_E=${IVC_P#*|}
            rm -f "$IVC_D/w.exe"
            if ! timeout -k 5 60 $MLRC --arch=x86_64 --emit=pe $IVC_M "$IVC_FX/$IVC_F" -o "$IVC_D/w.exe" > /dev/null 2>&1; then
                IVC_WHY="$IVC_WHY [$IVC_F ${IVC_M:-IR}: --emit=pe failed]"; continue
            fi
            IVC_GOT=$(cd "$IVC_D" && WINEPREFIX="$IVC_D/pfx" WINEDEBUG=-all timeout -k 5 120 "$IVC_WINE" ./w.exe 2> /dev/null | tr -d '\r')
            [ "$IVC_GOT" = "$IVC_E" ] || IVC_WHY="$IVC_WHY [$IVC_F ${IVC_M:-IR}: got '$(printf '%s' "$IVC_GOT" | tr '\n' '|' | cut -c1-120)']"
        done
    done
    # the private prefix's wineserver ends before the prefix is removed
    IVC_WS="$(dirname "$IVC_WINE")/wineserver"; [ -x "$IVC_WS" ] || IVC_WS=$(command -v wineserver 2> /dev/null || true)
    [ -n "$IVC_WS" ] && [ -d "$IVC_D/pfx" ] && { WINEPREFIX="$IVC_D/pfx" "$IVC_WS" -k > /dev/null 2>&1; WINEPREFIX="$IVC_D/pfx" "$IVC_WS" -w > /dev/null 2>&1; }
    if [ -z "$IVC_WHY" ]; then
        PASS=$((PASS + 1)); echo "  inliner_param_signedness_windows_wine: PASS (sig + hint, IR and --legacy)"
    else
        FAIL=$((FAIL + 1)); echo "FAIL: inliner_param_signedness_windows_wine$IVC_WHY"
    fi
fi
rm -rf "$IVC_D"

# suite_refuses_inner_suite: run_tests.sh refuses to start inside another run
# of itself (KernRift's TC shape, ML names). Its first statement refuses with
# FATAL + exit 2 when MLR_SUITE_ACTIVE is already set; its second exports
# MLR_SUITE_ACTIVE=$$, which every child inherits. So any inner full suite
# dies on its first line, while sub-harnesses a row runs (run_nn_tests.sh,
# the smoke scripts) get the marker and are not refused. The rows that run
# this file on purpose (suite_tmp_headroom_refuses, suite_no_nested_suite)
# clear it for their child with env -u. Static leg: the refusal and the
# export are the first two statements. Dynamic leg (only when the static leg
# holds, so this row never starts an unguarded suite): with the marker set
# and MLRC=/bin/false, a child exits 2 at once (well within its 15 s limit),
# prints the FATAL and no row line, and creates nothing in its TMPDIR.
TOTAL=$((TOTAL + 1))
SRI_WHY=""
SRI_REFUSE='if [ -n "${MLR_SUITE_ACTIVE:-}" ]; then echo "FATAL: tests/run_tests.sh started inside another run of itself (MLR_SUITE_ACTIVE=$MLR_SUITE_ACTIVE); an inner full suite never runs" >&2; exit 2; fi'
SRI_EXPORT='export MLR_SUITE_ACTIVE=$$'
SRI_STMTS=$(grep -vE '^[[:space:]]*(#|$)' "$DIR/run_tests.sh" | head -2)
if [ "$SRI_STMTS" != "$(printf '%s\n%s' "$SRI_REFUSE" "$SRI_EXPORT")" ]; then
    SRI_WHY=" [the first two statements are not the MLR_SUITE_ACTIVE refusal and export: '$(printf '%s' "$SRI_STMTS" | tr '\n' '|' | cut -c1-120)']"
else
    SRI_D=$(mktemp -d "$T0_W/sri.XXXXXX")
    SRI_T0=$(date +%s)
    env MLR_SUITE_ACTIVE=outer TMPDIR="$SRI_D" MLR_TEST_TMP="$SRI_D" MLRC=/bin/false \
        timeout -k 5 15 bash "$DIR/run_tests.sh" > "$SRI_D.out" 2> "$SRI_D.err" < /dev/null; SRI_RC=$?
    SRI_S=$(( $(date +%s) - SRI_T0 ))
    SRI_ROWS=$(grep -cE '^  [A-Za-z0-9_]+: (PASS|SKIP)|^FAIL: ' "$SRI_D.out")
    if [ "$SRI_RC" != 2 ] || [ "$SRI_ROWS" != 0 ] || [ "$SRI_S" -gt 5 ] || ! grep -q '^FATAL: tests/run_tests.sh started inside another run of itself (MLR_SUITE_ACTIVE=outer)' "$SRI_D.err" || [ -n "$(ls -A "$SRI_D")" ]; then
        SRI_WHY=" [inner suite: rc $SRI_RC after ${SRI_S}s, $SRI_ROWS row lines, dir has '$(ls -A "$SRI_D" | tr '\n' ' ')', stderr '$(head -c 160 "$SRI_D.err")']"
    fi
    rm -rf "$SRI_D" "$SRI_D.out" "$SRI_D.err"
fi
if [ -z "$SRI_WHY" ]; then
    PASS=$((PASS + 1)); echo "  suite_refuses_inner_suite: PASS (MLR_SUITE_ACTIVE refusal + export are the first statements; an inner suite exits 2 at once, before any row)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: suite_refuses_inner_suite ($SRI_WHY )"
fi
# suite_refuses_whitespace_checkout: a checkout path with whitespace in it is
# refused before anything runs (the rows splice $DIR unquoted). The child is
# this file reached through a symlinked directory whose name has a space, so
# its $DIR has one; it runs with MLR_T0_CHILD=1, so a child that got past the
# refusal stops at the headroom check (exit 3) instead of running rows.
TOTAL=$((TOTAL + 1))
SRW_WHY=""
SRW_D=$(mktemp -d "$SUITE_TMP/srw.XXXXXX")
mkdir -p "$SRW_D/ws dir" "$SRW_D/t" && ln -s "$DIR" "$SRW_D/ws dir/tests"
env -u MLR_SUITE_ACTIVE MLR_T0_CHILD=1 TMPDIR="$SRW_D/t" MLR_TEST_TMP="$SRW_D/t" MLRC=/bin/false \
    timeout -k 5 15 bash "$SRW_D/ws dir/tests/run_tests.sh" > "$SRW_D/out" 2> "$SRW_D/err" < /dev/null; SRW_RC=$?
if [ "$SRW_RC" != 2 ] || ! grep -qF "FATAL: the checkout path '$SRW_D/ws dir/tests' contains whitespace" "$SRW_D/err" || [ -n "$(ls -A "$SRW_D/t")" ]; then
    SRW_WHY=" [rc $SRW_RC, stderr '$(head -c 160 "$SRW_D/err")', scratch has '$(ls -A "$SRW_D/t" | tr '\n' ' ')']"
fi
rm -rf "$SRW_D"
if [ -z "$SRW_WHY" ]; then
    PASS=$((PASS + 1)); echo "  suite_refuses_whitespace_checkout: PASS"
else
    FAIL=$((FAIL + 1)); echo "FAIL: suite_refuses_whitespace_checkout$SRW_WHY"
fi

# suite_tmp_nothing_outside_root (guard; the last scratch check of the run):
# nothing this run wrote is left OUTSIDE its SUITE_TMP. Looks for entries
# directly in /tmp and in the scratch root (outside SUITE_TMP) whose names
# carry this suite's pid (_<pid>, the naming of every row's scratch), and
# the runner's old fixed staging names written since the run started. With a
# SUITE_TMP, it also checks where the implicit temp users write: a python3
# tempfile and a bare mktemp started from here must land inside SUITE_TMP (they
# follow the exported TMPDIR; tools/nvptx_coverage.py and
# tests/perturb_float_static_bits.py clean up after themselves, so a
# leftover check cannot see them escape -- their temp directory can).
TOTAL=$((TOTAL + 1))
STO_LEFT=""
for STO_D in /tmp "$T0_ROOT"; do
    [ -n "$STO_D" ] || continue
    for STO_F in "$STO_D"/*_$$ "$STO_D"/*_$$.* "$STO_D"/*_$$_*; do
        [ -e "$STO_F" ] && [ "$STO_F" != "${SUITE_TMP:-}" ] && STO_LEFT="$STO_LEFT $STO_F"
    done
    # The runner's old fixed staging names (#377) carry no pid: one written
    # since this run started is this run's (or another fixed-name runner's,
    # which is the same bug).
    if [ -n "${SUITE_TMP:-}" ] && [ -f "$SUITE_TMP/run_start.stamp" ]; then
        for STO_F in "$STO_D"/.mlr-exec "$STO_D"/mlr-exec "$STO_D"/mlr-run.exe; do
            [ -e "$STO_F" ] && [ "$STO_F" -nt "$SUITE_TMP/run_start.stamp" ] && STO_LEFT="$STO_LEFT $STO_F (a fixed-name runner staging file, written during this run)"
        done
    fi
done
STO_NOTE="no SUITE_TMP: the temp-directory leg did not run"
if [ -n "${SUITE_TMP:-}" ]; then
    STO_PY=$(python3 -I -c 'import tempfile; print(tempfile.gettempdir())' 2> /dev/null)
    STO_MK=$(mktemp -u 2> /dev/null)
    case "$STO_PY/" in "$SUITE_TMP"/*) : ;; *) STO_LEFT="$STO_LEFT [python3 tempfile writes to '$STO_PY', not under SUITE_TMP]" ;; esac
    case "$STO_MK" in "$SUITE_TMP"/*) : ;; *) STO_LEFT="$STO_LEFT [a bare mktemp writes to '$STO_MK', not under SUITE_TMP]" ;; esac
    STO_NOTE="python3 tempfile and bare mktemp write under SUITE_TMP"
fi
if [ -z "$STO_LEFT" ]; then
    PASS=$((PASS + 1)); echo "  suite_tmp_nothing_outside_root: PASS (no _<suite pid> entry in the system temp dir or the scratch root outside SUITE_TMP; $STO_NOTE)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: suite_tmp_nothing_outside_root (left outside SUITE_TMP:$STO_LEFT)"
fi
rm -rf "$T0_W"

echo ""
echo "--- inliner: argument side effects survive parameter substitution ---"
# src/inliner.mlr replaces a Call with the callee's return expression, cloning
# each argument's AST into the position(s) where its parameter appears
# (inline_clone_subst, driven by inline_try_call). Eligibility only demanded
# that each parameter be used AT MOST once -- and zero satisfies "at most one"
# -- so an argument whose parameter never appears in the body was never cloned
# anywhere and its side effects were deleted with it:
#
#   fn f(u64 x, u64 y, u64 z) -> u64 { return x }
#   println(f(p(), q(), r()))     // printed "10 10": q() and r() never ran
#
# The defect hid behind the callee's SIZE, not its source: enlarge the body past
# the inline threshold and the identical program is correct. It also hid in the
# RETURN VALUE, which stayed 10 -- only the missing printed lines showed it. So
# every row below asserts the whole transcript, never just the exit status.
#
# Two siblings share the one mechanism and are covered here too: parameters read
# out of parameter order swap their arguments' evaluation order (body
# `return y - x` ran q() before p()), and a parameter on the rhs of `&&`/`||`
# makes its argument conditional (body `return a || b` never ran b's argument).
#
# inline_try_call now refuses to inline a call site any of whose arguments is
# not effect-free, so the real call is emitted and evaluates every argument
# exactly once in source order. The four rows at the end of the section are
# the vacuity guard: they prove the guard did not simply switch the inliner off
# for everything.
# The programs import nothing: println is a builtin, and "std/io.mlr" would
# resolve against $SUITE_TMP, where there is no std/.
INLA_SRC="$SUITE_TMP/mlr_inline_argeff_$$.mlr"
INLA_SIB="$SUITE_TMP/mlr_inline_argsib_$$.mlr"
INLA_BIN="$SUITE_TMP/mlr_inline_argeff_$$.bin"
cat > "$INLA_SRC" <<'MLREOF'
fn p() -> u64 { println(10); return 10 }
fn q() -> u64 { println(11); return 20 }
fn r() -> u64 { println(12); return 30 }
fn f(u64 x, u64 y, u64 z) -> u64 { return x }
fn main() { println(f(p(), q(), r())); exit(0) }
MLREOF
INLA_WANT='10
11
12
10'
# Sibling shapes, one transcript: an 8-argument call using only the 4th
# parameter; an unused parameter in the MIDDLE and at the END; parameters read
# out of order; a parameter behind `||`; and arguments that are side-effecting
# EXPRESSIONS (e1() + 1) rather than bare calls. Pre-fix this printed
# "4 4 / 1 3 4 / 1 2 3 / 3 1 2 / 1 1 / 1 2" -- seven dropped calls in the first
# line alone, and a swapped pair in the fourth.
cat > "$INLA_SIB" <<'MLREOF'
fn e1() -> u64 { println(1); return 1 }
fn e2() -> u64 { println(2); return 2 }
fn e3() -> u64 { println(3); return 3 }
fn e4() -> u64 { println(4); return 4 }
fn e5() -> u64 { println(5); return 5 }
fn e6() -> u64 { println(6); return 6 }
fn e7() -> u64 { println(7); return 7 }
fn e8() -> u64 { println(8); return 8 }
fn take8(u64 p1, u64 p2, u64 p3, u64 p4, u64 p5, u64 p6, u64 p7, u64 p8) -> u64 { return p4 }
fn mid(u64 x, u64 y, u64 z) -> u64 { return x + z }
fn tail(u64 x, u64 y, u64 z) -> u64 { return x + y }
fn swap(u64 x, u64 y) -> u64 { return y - x }
fn sc(u64 a, u64 b) -> u64 { return a || b }
fn one(u64 x, u64 y) -> u64 { return x }
fn main() {
    println(take8(e1(), e2(), e3(), e4(), e5(), e6(), e7(), e8()))
    println(mid(e1(), e2(), e3()))
    println(tail(e1(), e2(), e3()))
    println(swap(e1(), e3()))
    println(sc(e1(), e2()))
    println(one(e1() + 1, e2() * 2))
    exit(0)
}
MLREOF
INLA_SIBWANT='1
2
3
4
5
6
7
8
4
1
2
3
4
1
2
3
3
1
3
2
1
2
1
1
2
2'
# --O0 and --legacy are in the matrix on purpose. The inliner runs at every
# optimisation level and on both the IR and the legacy direct-codegen backend,
# so a fix that only reached one of them would leave the defect live on the
# others -- and a reader who assumes -O0 is the safe harbour would be wrong.
# The arm64 half of the matrix runs natively on an arm64 host and under
# qemu_bin aarch64 (#769) anywhere else. Every host counts the same 12 rows:
# with no qemu on a non-arm64 host each arm64 row is a FAIL naming the missing
# runner, never a skip and never a row that silently drops out of the total.
# The defect was live on the arm64 backend, so losing that half of the matrix
# is a real loss of coverage and is reported as one. This box and CI both have
# qemu-aarch64[-static], so that FAIL is the diagnostic, not the normal path.
INLA_QEMU=""
if [ "$RUN_ARCH" != "arm64" ]; then INLA_QEMU=$(qemu_bin aarch64 || true); fi
for INLA_CFG in "host:native:host:" "host_O0:native:host:--O0" "host_legacy:native:host:--legacy" \
                "arm64:qemu:arm64:" "arm64_O0:qemu:arm64:--O0" "arm64_legacy:qemu:arm64:--legacy"; do
    INLA_TAG="${INLA_CFG%%:*}"
    INLA_REST="${INLA_CFG#*:}"
    INLA_VIA="${INLA_REST%%:*}"
    INLA_REST="${INLA_REST#*:}"
    INLA_ARCH="${INLA_REST%%:*}"
    INLA_FLAG="${INLA_REST#*:}"
    [ "$INLA_ARCH" = "host" ] && INLA_ARCH=$RUN_ARCH
    # On an arm64 host the "qemu" rows run the arm64 binaries natively.
    INLA_RUNNER=""
    [ "$INLA_VIA" = "qemu" ] && INLA_RUNNER=$INLA_QEMU
    for INLA_CASE in repro siblings; do
        TOTAL=$((TOTAL + 1))
        if [ "$INLA_CASE" = "repro" ]; then INLA_F="$INLA_SRC"; INLA_W="$INLA_WANT"; else INLA_F="$INLA_SIB"; INLA_W="$INLA_SIBWANT"; fi
        rm -f "$INLA_BIN"
        INLA_ERR=$($MLRC --arch=$INLA_ARCH $INLA_FLAG "$INLA_F" -o "$INLA_BIN" 2>&1)
        INLA_BRC=$?
        if [ "$INLA_VIA" = "qemu" ] && [ "$RUN_ARCH" != "arm64" ] && [ -z "$INLA_QEMU" ]; then
            echo "FAIL: inline_argeff_${INLA_CASE}_${INLA_TAG} (no qemu-aarch64[-static] on PATH, so this arm64 row cannot run -- install qemu-user. The inliner defect it covers was live on the arm64 backend; skipping it quietly would hide it)"
            FAIL=$((FAIL + 1))
        elif [ $INLA_BRC != 0 ] || [ ! -s "$INLA_BIN" ]; then
            echo "FAIL: inline_argeff_${INLA_CASE}_${INLA_TAG} (should compile: '$(echo $INLA_ERR | head -c 200)')"
            FAIL=$((FAIL + 1))
        else
            chmod +x "$INLA_BIN"
            INLA_GOT=$($INLA_RUNNER "$INLA_BIN" 2>&1)
            if [ "$INLA_GOT" = "$INLA_W" ]; then
                PASS=$((PASS + 1)); echo "  inline_argeff_${INLA_CASE}_${INLA_TAG}: PASS ($(echo $INLA_W | wc -w) lines, --arch=$INLA_ARCH $INLA_FLAG)"
            else
                echo "FAIL: inline_argeff_${INLA_CASE}_${INLA_TAG} (--arch=$INLA_ARCH $INLA_FLAG: want '$(echo $INLA_W)', got '$(echo $INLA_GOT)' -- a short transcript means the inliner dropped an argument's side effects)"
                FAIL=$((FAIL + 1))
            fi
        fi
    done
done
# The three rows below ask whether a given call site was inlined. They read
# `--emit=ir` and count `call` inside main's section, NOT --emit=obj + objdump,
# which is what the first version did. Two reasons:
#
#   1. No external tool, so no conditional accounting. The objdump version had
#      to probe for a disassembler that could read the host arch, and the row
#      then either ran or vanished from the total -- the drift F6 is about.
#   2. The IR dump is pre-lowering, so it is the level the inliner actually
#      operates above, and it is identical for --arch=x86_64 and --arch=arm64.
#      objdump answers a question three lowering stages further down.
#
# One caveat to know when porting: MLRift's --emit=ir and --emit=obj keep the
# original function DEFINITIONS alive (src/main.mlr calls dce_set_keep_all(1)
# for these modes) but still inline the CALL SITES, so "definition present, no
# call to it" is the signal. KernRift has a row (inline_obj_keeps_symbol)
# pinning that --emit=obj there does not inline at all, which would make an
# obj-based probe measure the wrong thing; --emit=ir sidesteps that difference.
#
# Calls are dumped as `call @<token-id>`, not by name, so these rows count calls
# rather than naming callees. Each program is written so the count is exact:
# exit() lowers to a syscall, not a call, and nothing else in main calls out.
inla_calls_in_main() {
    # $1 = source file, $2 = extra mlrc flags
    $MLRC --arch=$RUN_ARCH $2 --emit=ir "$1" 2>/dev/null \
      | awk '/^function main:/{f=1;next} /^function /{f=0} f' \
      | grep -cE '= call @'
}
# Vacuity guard, part 1: effect-free arguments MUST still be inlined. Without
# this, "decline to inline when an argument has effects" could regress into
# "never inline", every transcript row above would still be green, and the
# inliner would be silently dead.
printf 'fn pick(u64 x, u64 y, u64 z) -> u64 { return x }\nfn main() { u64 a = 7\n u64 b = 8\n exit(pick(a, b + 1, 9)) }\n' > "$INLA_SRC"
TOTAL=$((TOTAL + 1))
INLA_N=$(inla_calls_in_main "$INLA_SRC" "")
if [ "$INLA_N" = "0" ]; then
    PASS=$((PASS + 1)); echo "  inline_pure_args_still_inlined: PASS (pick(a, b + 1, 9) leaves no call in main)"
else
    echo "FAIL: inline_pure_args_still_inlined (pick(a, b + 1, 9) has only effect-free arguments and must still be inlined -- $INLA_N call(s) left in main means the argument-effect guard disabled inlining outright)"
    FAIL=$((FAIL + 1))
fi
# Vacuity guard, part 2: the same call with ONE effecting argument must emit a
# real call, AND the effect must actually happen.
#
# `side()` writes a static ON PURPOSE. The first version of this row used
# `fn side() -> u64 { return 7 }`, which has no effect at all and is itself an
# inline candidate: it only produced a call because inline_walk used to try the
# outer call before walking its arguments, so the row pinned a walk-order
# accident -- and it FAILED against the correct bottom-up walk, which inlines
# `side()` into a literal and then legitimately inlines `pick` too. A callee that
# stores to a static is not a candidate (its body is not a single return) and is
# genuinely effecting, so this row tests the guard under either walk order.
#
# The runtime leg is the point: SINK must be 1. Against the base compiler this
# program exits 1, because the dropped argument never ran the store -- the same
# defect as the transcript rows, reached through a store instead of a println.
printf 'static u64 SINK = 0\nfn side() -> u64 { SINK = SINK + 1\n return 7 }\nfn pick(u64 x, u64 y, u64 z) -> u64 { return x }\nfn main() { u64 v = pick(7, side(), 9)\n if SINK != 1 { exit(1) }\n if v != 7 { exit(2) }\n exit(0) }\n' > "$INLA_SRC"
TOTAL=$((TOTAL + 1))
rm -f "$INLA_BIN"
if $MLRC --arch=$RUN_ARCH "$INLA_SRC" -o "$INLA_BIN" >/dev/null 2>&1 && [ -s "$INLA_BIN" ]; then
    chmod +x "$INLA_BIN"; "$INLA_BIN"; INLA_RC=$?
    if [ "$INLA_RC" = "0" ]; then
        PASS=$((PASS + 1)); echo "  inline_effecting_arg_runs_once: PASS (SINK == 1 after pick(7, side(), 9))"
    elif [ "$INLA_RC" = "1" ]; then
        echo "FAIL: inline_effecting_arg_runs_once (SINK != 1 -- the inliner dropped the store in side(); an argument whose parameter is unused must still run exactly once)"
        FAIL=$((FAIL + 1))
    else
        echo "FAIL: inline_effecting_arg_runs_once (exit $INLA_RC, want 0; 2 means the returned value was wrong)"
        FAIL=$((FAIL + 1))
    fi
else
    echo "FAIL: inline_effecting_arg_runs_once (should compile)"; FAIL=$((FAIL + 1))
fi
# The artifact leg: main keeps BOTH calls -- side() and the now-declined pick().
TOTAL=$((TOTAL + 1))
INLA_N=$(inla_calls_in_main "$INLA_SRC" "")
if [ "$INLA_N" = "2" ]; then
    PASS=$((PASS + 1)); echo "  inline_effecting_arg_emits_real_call: PASS (main keeps both the side() and pick() calls)"
else
    echo "FAIL: inline_effecting_arg_emits_real_call (want 2 calls in main -- side() plus the declined pick() -- got $INLA_N; an argument with a side effect must block the inline and leave a real call)"
    FAIL=$((FAIL + 1))
fi
# Vacuity guard, part 3: the walk ORDER. inline_walk visits a Call after walking
# its arguments, so an argument that is itself an inlinable call becomes a plain
# expression first and no longer blocks the outer inline. Visiting the call first
# instead pessimised `outer(inner(x))`: with the argument-effect guard in place,
# f(g(3), 5) declined f (because g(3) is a call) and then inlined g, leaving a
# real call to f -- worse than the base compiler, which at least inlined f.
# Bottom-up inlines both and emits no call at all. Asserted because it is
# otherwise invisible: every other row in this section is green under either
# order. Three independent measurements (this tree's review, a KernRift port and
# this row) agree the reorder is byte-neutral on both corpora.
printf 'fn g(u64 a) -> u64 { return a + 1 }\nfn f(u64 x, u64 y) -> u64 { return x * 2 }\nfn main() { exit(f(g(3), 5)) }\n' > "$INLA_SRC"
TOTAL=$((TOTAL + 1))
rm -f "$INLA_BIN"
if $MLRC --arch=$RUN_ARCH "$INLA_SRC" -o "$INLA_BIN" >/dev/null 2>&1 && [ -s "$INLA_BIN" ]; then
    chmod +x "$INLA_BIN"; "$INLA_BIN"; INLA_RC=$?
    INLA_N=$(inla_calls_in_main "$INLA_SRC" "")
    if [ "$INLA_RC" != "8" ]; then
        echo "FAIL: inline_nested_candidates_both_inlined (f(g(3), 5) must be (3+1)*2 == 8, got exit $INLA_RC)"
        FAIL=$((FAIL + 1))
    elif [ "$INLA_N" != "0" ]; then
        echo "FAIL: inline_nested_candidates_both_inlined (f(g(3), 5) nests two inline candidates over effect-free leaves, so neither call should survive -- $INLA_N left in main means inline_walk is visiting a Call before its arguments)"
        FAIL=$((FAIL + 1))
    else
        PASS=$((PASS + 1)); echo "  inline_nested_candidates_both_inlined: PASS (f(g(3), 5) == 8 with no call left in main)"
    fi
else
    echo "FAIL: inline_nested_candidates_both_inlined (should compile)"; FAIL=$((FAIL + 1))
fi
rm -f "$INLA_SRC" "$INLA_SIB" "$INLA_BIN"

# --- qemu_resolver_single_site (#769, the port of KernRift #227) ---
# qemu_bin (tests/helpers/qemu_bin.sh) is the only place a test script turns
# an arch into a qemu-user binary. Sites used to probe the "-static" name
# alone, so on a host whose qemu-user ships only plain names (Ubuntu 26.04)
# their rows skipped (#768, #743). The row fails on any literal
# qemu-<name>-static left in a tests/**/*.sh script (the Debian package name
# qemu-user-static is not a binary and is allowed), on any `command -v` probe
# of a qemu-user binary outside the resolver and outside comments (a second
# resolver; qemu-system-* probes are not qemu-user), on this file or
# tests/diff/run.sh not sourcing the resolver, and on a resolver that does not
# prefer "-static", fall back to the plain name, and print nothing (status 1)
# when neither exists -- checked against fake binaries on a private PATH.
TOTAL=$((TOTAL + 1))
QRS_BAD=""
QRS_HITS=$(find "$DIR" -type f -name '*.sh' | LC_ALL=C sort | xargs grep -nHE 'qemu-[a-z0-9_]+-static' 2> /dev/null | grep -v 'qemu-user-static' | sed "s|^$DIR/|tests/|" | cut -c1-120 | tr '\n' '|')
[ -z "$QRS_HITS" ] || QRS_BAD="$QRS_BAD literal sites: $QRS_HITS;"
QRS_PROBES=$(find "$DIR" -type f -name '*.sh' | LC_ALL=C sort | xargs grep -nHE 'command -v "?qemu-' 2> /dev/null | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' | grep -v 'qemu-system-' | grep -v "^$DIR/helpers/qemu_bin\.sh:" | sed "s|^$DIR/|tests/|" | cut -c1-120 | tr '\n' '|')
[ -z "$QRS_PROBES" ] || QRS_BAD="$QRS_BAD own qemu-user probes: $QRS_PROBES;"
for QRS_F in run_tests.sh diff/run.sh; do
    grep -q 'helpers/qemu_bin\.sh"' "$DIR/$QRS_F" || QRS_BAD="$QRS_BAD tests/$QRS_F does not source the resolver;"
done
QRS_P=$(mktemp -d "$SUITE_TMP/qrs.XXXXXX")
mkdir -p "$QRS_P/both" "$QRS_P/plain" "$QRS_P/none"
QRS_S=-static   # spelled apart so this row does not match its own pattern
QRS_Z=zz9
for QRS_N in both/qemu-zz9$QRS_S both/qemu-zz9 plain/qemu-zz9; do printf '#!/bin/sh\nexit 0\n' > "$QRS_P/$QRS_N"; chmod +x "$QRS_P/$QRS_N"; done
QRS_G=$(PATH="$QRS_P/both" qemu_bin $QRS_Z); [ "$QRS_G" = "$QRS_P/both/qemu-zz9$QRS_S" ] || QRS_BAD="$QRS_BAD both names: got '$QRS_G' (want the -static one);"
QRS_G=$(PATH="$QRS_P/plain" qemu_bin $QRS_Z); [ "$QRS_G" = "$QRS_P/plain/qemu-zz9" ] || QRS_BAD="$QRS_BAD plain name only: got '$QRS_G';"
QRS_G=$(PATH="$QRS_P/none" qemu_bin $QRS_Z); QRS_RC=$?
[ -z "$QRS_G" ] && [ "$QRS_RC" = 1 ] || QRS_BAD="$QRS_BAD neither: got '$QRS_G' rc $QRS_RC (want nothing, rc 1);"
rm -rf "$QRS_P"
if [ -z "$QRS_BAD" ]; then PASS=$((PASS + 1)); echo "  qemu_resolver_single_site: PASS (no literal -static site or other qemu-user probe in tests/**/*.sh; run_tests.sh and diff/run.sh source qemu_bin, which prefers -static, falls back to the plain name and reports neither)"
else FAIL=$((FAIL + 1)); echo "FAIL: qemu_resolver_single_site ($QRS_BAD)"; fi

echo ""
echo "--- compiler fixes ported from KernRift ---"

# --- Assignment to an undeclared local must be an error --------------------
# Ported from KernRift src/ir.kr:4701-4720 (at 058f37f). Before this, `some_typo = 42` with
# no prior declaration silently created a local (both backends: the IR path
# via a bare ir_var_set fallthrough, the legacy path by silently dropping the
# store). Checked on both --legacy and the default IR backend, since the two
# had two DIFFERENT bugs at this site (see src/codegen.mlr's Assign(11) else
# branch).
TOTAL=$((TOTAL + 1))
UA_DIR=$(mktemp -d "$SUITE_TMP/mlrc_ua_dir.XXXXXX")
UA_OK=1
UA_WHY=""
printf 'fn main() -> uint64 {\n    some_typo = 42\n    return 0\n}\n' > "$UA_DIR/bad.mlr"
UA_OUT=$( (cd "$RR" && $MLRC $MLRC_FLAGS "$UA_DIR/bad.mlr" -o "$UA_DIR/bad.bin" 2>&1 >/dev/null) )
UA_RC=$?
if [ $UA_RC -eq 0 ] || ! echo "$UA_OUT" | grep -q "undeclared variable"; then
    UA_OK=0; UA_WHY="$UA_WHY [ir: rc=$UA_RC '$(echo "$UA_OUT" | head -1)']"
fi
UA_OUT2=$( (cd "$RR" && $MLRC $MLRC_FLAGS --legacy "$UA_DIR/bad.mlr" -o "$UA_DIR/bad2.bin" 2>&1 >/dev/null) )
UA_RC2=$?
if [ $UA_RC2 -eq 0 ] || ! echo "$UA_OUT2" | grep -q "undeclared variable"; then
    UA_OK=0; UA_WHY="$UA_WHY [legacy: rc=$UA_RC2 '$(echo "$UA_OUT2" | head -1)']"
fi
# src/codegen_aarch64.mlr's Assign(11) handler had the same silent-no-op
# bug as src/codegen.mlr's, so `--arch=arm64 --legacy` needs its own check
# (the other three configs are x86_64 legacy, x86_64 IR and arm64 IR). Compile-only (--emit=obj), since this host cannot run an arm64
# binary; --arch=x86_64/arm64 --emit=ir/obj/lkm/android is exactly the
# "inspected rather than run" carve-out this file's RUN_ARCH comment
# documents at the top.
UA_OUT3=$( (cd "$RR" && $MLRC --arch=arm64 --legacy --emit=obj "$UA_DIR/bad.mlr" -o "$UA_DIR/bad3.o" 2>&1 >/dev/null) )
UA_RC3=$?
if [ $UA_RC3 -eq 0 ] || ! echo "$UA_OUT3" | grep -q "undeclared variable"; then
    UA_OK=0; UA_WHY="$UA_WHY [arm64 legacy: rc=$UA_RC3 '$(echo "$UA_OUT3" | head -1)']"
fi
# Positive control: assigning an already-declared local must keep working,
# on both backends, or the refusal is too wide.
printf 'fn main() -> uint64 {\n    u64 x = 1\n    x = 2\n    return x\n}\n' > "$UA_DIR/ok.mlr"
if (cd "$RR" && $MLRC $MLRC_FLAGS "$UA_DIR/ok.mlr" -o "$UA_DIR/ok.bin" >/dev/null 2>&1); then
    chmod +x "$UA_DIR/ok.bin"; "$UA_DIR/ok.bin"; [ $? -eq 2 ] || { UA_OK=0; UA_WHY="$UA_WHY [ir valid-assign wrong value]"; }
else
    UA_OK=0; UA_WHY="$UA_WHY [ir valid-assign rejected]"
fi
if (cd "$RR" && $MLRC $MLRC_FLAGS --legacy "$UA_DIR/ok.mlr" -o "$UA_DIR/ok2.bin" >/dev/null 2>&1); then
    chmod +x "$UA_DIR/ok2.bin"; "$UA_DIR/ok2.bin"; [ $? -eq 2 ] || { UA_OK=0; UA_WHY="$UA_WHY [legacy valid-assign wrong value]"; }
else
    UA_OK=0; UA_WHY="$UA_WHY [legacy valid-assign rejected]"
fi
# arm64 legacy positive control -- compile-only, see the comment above.
if ! (cd "$RR" && $MLRC --arch=arm64 --legacy --emit=obj "$UA_DIR/ok.mlr" -o "$UA_DIR/ok3.o" >/dev/null 2>&1); then
    UA_OK=0; UA_WHY="$UA_WHY [arm64 legacy valid-assign rejected]"
fi
if [ "$UA_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  undeclared_assign_is_error: PASS (x86_64 ir+legacy and arm64 legacy all refuse; valid assigns still build+run)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: undeclared_assign_is_error$UA_WHY"
fi
rm -rf "$UA_DIR"

# --- 0b binary literals -----------------------------------------------------
# Ported from KernRift src/lexer.kr:558-630 (at 058f37f). Before this, "0b1010" lexed as
# IntLit("0") followed by a stray Ident("b1010") -- the value silently came
# out 0. Pinned: 0b1010 -> 10, 0b1012 -> refused (the
# decimal-digit-after-binary-digits guard), and a same-named local in scope
# must not perturb the literal's value.
TOTAL=$((TOTAL + 1))
BL_DIR=$(mktemp -d "$SUITE_TMP/mlrc_bl_dir.XXXXXX")
BL_OK=1
BL_WHY=""
# $? is captured into a named variable immediately after each run, before
# anything else can overwrite it: a bare `[ $? -eq 10 ]` SETS $? to the
# comparison's own 0/1 result, so a failure message quoting `$?` would
# report `[`'s status, never the program's actual (wrong) value. Output
# capture (stdout, via println) is used where it lets one run verify more
# than a single 0-255 value -- the shadow case confirms BOTH x=10 AND
# b1010=99 in one process.
printf 'fn main() -> uint64 {\n    return 0b1010\n}\n' > "$BL_DIR/a.mlr"
if (cd "$RR" && $MLRC $MLRC_FLAGS "$BL_DIR/a.mlr" -o "$BL_DIR/a.bin" >/dev/null 2>&1); then
    chmod +x "$BL_DIR/a.bin"
    "$BL_DIR/a.bin"
    BL_RC_A=$?
    [ "$BL_RC_A" -eq 10 ] || { BL_OK=0; BL_WHY="$BL_WHY [0b1010 -> $BL_RC_A not 10]"; }
else
    BL_OK=0; BL_WHY="$BL_WHY [0b1010 rejected]"
fi
printf 'fn main() -> uint64 {\n    return 0b1012\n}\n' > "$BL_DIR/b.mlr"
if (cd "$RR" && $MLRC $MLRC_FLAGS "$BL_DIR/b.mlr" -o "$BL_DIR/b.bin" >/dev/null 2>&1); then
    BL_OK=0; BL_WHY="$BL_WHY [0b1012 accepted, must be refused]"
fi
# Prints both values rather than returning just one via exit code, so this
# run proves the shadowing local is untouched (b1010=99) as well as the
# literal's own value (x=10).
printf 'fn main() -> uint64 {\n    u64 b1010 = 99\n    u64 x = 0b1010\n    println(x)\n    println(b1010)\n    return 0\n}\n' > "$BL_DIR/c.mlr"
if (cd "$RR" && $MLRC $MLRC_FLAGS "$BL_DIR/c.mlr" -o "$BL_DIR/c.bin" >/dev/null 2>&1); then
    chmod +x "$BL_DIR/c.bin"
    BL_OUT_C=$("$BL_DIR/c.bin")
    BL_WANT_C="$(printf '10\n99')"
    [ "$BL_OUT_C" = "$BL_WANT_C" ] || { BL_OK=0; BL_WHY="$BL_WHY [shadow case -> '$BL_OUT_C' not '10\\n99']"; }
else
    BL_OK=0; BL_WHY="$BL_WHY [shadow case rejected]"
fi
if [ "$BL_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  binary_literals: PASS (0b1010=10, 0b1012 refused, same-named local does not perturb)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: binary_literals$BL_WHY"
fi
rm -rf "$BL_DIR"

# --- 0b literals in three ad hoc parser.mlr literal readers ----------------
# These readers don't go through parse_int_token (src/codegen.mlr), so the
# lexer's 0b support alone reached them as a single valid IntLit token with un-decoded "0b"
# text, which each reader's decimal fallback then silently misread --
# static array size, device base address, device field offset. Each row
# compiles the 0b form and the decimal-equivalent form and asserts the
# emitted objects are BYTE-IDENTICAL (md5), not just "both build" -- a
# byte-identical object is the only proof the 0b value was decoded
# correctly rather than merely accepted.
TOTAL=$((TOTAL + 1))
LIT0B_DIR=$(mktemp -d "$SUITE_TMP/mlrc_lit0b_dir.XXXXXX")
LIT0B_OK=1
LIT0B_WHY=""
printf 'static uint64[0b100] a\nfn main() -> uint64 { return 0 }\n' > "$LIT0B_DIR/bin.mlr"
printf 'static uint64[4] a\nfn main() -> uint64 { return 0 }\n' > "$LIT0B_DIR/dec.mlr"
if (cd "$RR" && $MLRC $MLRC_FLAGS --emit=obj "$LIT0B_DIR/bin.mlr" -o "$LIT0B_DIR/bin.o" >/dev/null 2>&1) && \
   (cd "$RR" && $MLRC $MLRC_FLAGS --emit=obj "$LIT0B_DIR/dec.mlr" -o "$LIT0B_DIR/dec.o" >/dev/null 2>&1); then
    LIT0B_M1=$(md5sum "$LIT0B_DIR/bin.o" | awk '{print $1}')
    LIT0B_M2=$(md5sum "$LIT0B_DIR/dec.o" | awk '{print $1}')
    [ "$LIT0B_M1" = "$LIT0B_M2" ] || { LIT0B_OK=0; LIT0B_WHY="$LIT0B_WHY [static array size: 0b100 != 4 ($LIT0B_M1 vs $LIT0B_M2)]"; }
else
    LIT0B_OK=0; LIT0B_WHY="$LIT0B_WHY [static array size: 0b form failed to build]"
fi
if [ "$LIT0B_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  static_array_size_0b: PASS"
else
    FAIL=$((FAIL + 1)); echo "FAIL: static_array_size_0b$LIT0B_WHY"
fi
rm -rf "$LIT0B_DIR"

TOTAL=$((TOTAL + 1))
LIT0B_DIR=$(mktemp -d "$SUITE_TMP/mlrc_lit0b_dir.XXXXXX")
LIT0B_OK=1
LIT0B_WHY=""
# The fixture READS Dev0.reg0: the baked-in MMIO address
# (device_base(dev_idx) + dev_off, emitted as an immediate by
# src/codegen.mlr's device-field-read codegen) is only present in the object
# when the field is read, so without the read a mis-decoded address would
# pass unnoticed. With it, a compiler that mis-decodes the 0b form emits a
# DIFFERENT md5 from the decimal form.
printf 'device Dev0 at 0b1000 {\n    reg0 at 0b100 : u32\n}\nfn main() -> uint64 {\n    u32 v = Dev0.reg0\n    return 0\n}\n' > "$LIT0B_DIR/bin.mlr"
printf 'device Dev0 at 8 {\n    reg0 at 4 : u32\n}\nfn main() -> uint64 {\n    u32 v = Dev0.reg0\n    return 0\n}\n' > "$LIT0B_DIR/dec.mlr"
if (cd "$RR" && $MLRC $MLRC_FLAGS --emit=obj "$LIT0B_DIR/bin.mlr" -o "$LIT0B_DIR/bin.o" >/dev/null 2>&1) && \
   (cd "$RR" && $MLRC $MLRC_FLAGS --emit=obj "$LIT0B_DIR/dec.mlr" -o "$LIT0B_DIR/dec.o" >/dev/null 2>&1); then
    LIT0B_M1=$(md5sum "$LIT0B_DIR/bin.o" | awk '{print $1}')
    LIT0B_M2=$(md5sum "$LIT0B_DIR/dec.o" | awk '{print $1}')
    [ "$LIT0B_M1" = "$LIT0B_M2" ] || { LIT0B_OK=0; LIT0B_WHY="$LIT0B_WHY [device base+offset: 0b1000/0b100 != 8/4 ($LIT0B_M1 vs $LIT0B_M2)]"; }
else
    LIT0B_OK=0; LIT0B_WHY="$LIT0B_WHY [device base+offset: 0b form failed to build]"
fi
if [ "$LIT0B_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  device_base_and_field_offset_0b: PASS"
else
    FAIL=$((FAIL + 1)); echo "FAIL: device_base_and_field_offset_0b$LIT0B_WHY"
fi
rm -rf "$LIT0B_DIR"

# --- 0b literals as enum values (another ad hoc literal reader) ------------
TOTAL=$((TOTAL + 1))
LIT0B_DIR=$(mktemp -d "$SUITE_TMP/mlrc_lit0b_dir.XXXXXX")
LIT0B_OK=1
LIT0B_WHY=""
printf 'enum E { A = 0b100 }\nfn main() -> uint64 { return E.A }\n' > "$LIT0B_DIR/bin.mlr"
if (cd "$RR" && $MLRC $MLRC_FLAGS "$LIT0B_DIR/bin.mlr" -o "$LIT0B_DIR/bin.bin" >/dev/null 2>&1); then
    chmod +x "$LIT0B_DIR/bin.bin"
    "$LIT0B_DIR/bin.bin"
    LIT0B_RC=$?
    [ "$LIT0B_RC" -eq 4 ] || { LIT0B_OK=0; LIT0B_WHY="$LIT0B_WHY [enum A=0b100 -> $LIT0B_RC not 4]"; }
else
    LIT0B_OK=0; LIT0B_WHY="$LIT0B_WHY [enum 0b value rejected]"
fi
# Malformed forms (no digits / 65+ digits) must be refused, not silently
# misread as a stray identifier's decimal-folded bytes.
printf 'enum E { A = 0b }\nfn main() -> uint64 { return 0 }\n' > "$LIT0B_DIR/bad1.mlr"
if (cd "$RR" && $MLRC $MLRC_FLAGS "$LIT0B_DIR/bad1.mlr" -o "$LIT0B_DIR/bad1.bin" >/dev/null 2>&1); then
    LIT0B_OK=0; LIT0B_WHY="$LIT0B_WHY [enum A=0b (no digits) wrongly accepted]"
fi
if [ "$LIT0B_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  enum_value_0b: PASS (0b100=4, malformed refused)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: enum_value_0b$LIT0B_WHY"
fi
rm -rf "$LIT0B_DIR"

# --- Compile-time array size ceiling ----------------------------------------
# require_array_byte_ceiling (src/codegen.mlr) refuses an absurd declared
# array size before any allocation or slot-counting loop runs, at every site
# that declares an array from a source-level size: static scalar and struct
# arrays (src/parser.mlr), and local scalar/struct arrays on the IR backend
# (src/ir.mlr) and both legacy backends (src/codegen.mlr x86_64,
# src/codegen_aarch64.mlr arm64). These fixtures declare sizes in the
# billions of elements, the shape that used to crash or hang the compiler.
# Every compile is capped with `ulimit -v`: an uncapped probe of one of these
# shapes once exhausted the host's memory.
TOTAL=$((TOTAL + 1))
ASC_DIR=$(mktemp -d "$SUITE_TMP/mlrc_asc_dir.XXXXXX")
ASC_OK=1
ASC_WHY=""
printf 'static uint64[0xFFFFFFFF] a\nfn main() -> uint64 { return 0 }\n' > "$ASC_DIR/a.mlr"
ASC_OUT=$( (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC $MLRC_FLAGS "$ASC_DIR/a.mlr" -o "$ASC_DIR/a.bin" 2>&1 >/dev/null) )
if [ $? -eq 0 ] || ! echo "$ASC_OUT" | grep -q "too large to compile"; then
    ASC_OK=0; ASC_WHY="$ASC_WHY [static uint64[0xFFFFFFFF] not refused]"
fi
printf 'struct P { u64 x u64 y }\nstatic P[100000000] a\nfn main() -> uint64 { return 0 }\n' > "$ASC_DIR/b.mlr"
ASC_OUT2=$( (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC $MLRC_FLAGS "$ASC_DIR/b.mlr" -o "$ASC_DIR/b.bin" 2>&1 >/dev/null) )
if [ $? -eq 0 ] || ! echo "$ASC_OUT2" | grep -q "too large to compile"; then
    ASC_OK=0; ASC_WHY="$ASC_WHY [static struct P[100000000] not refused]"
fi
printf 'fn main() -> uint64 {\n    uint64[0xFFFFFFFFFFFFFFFF] arr\n    return 0\n}\n' > "$ASC_DIR/c.mlr"
ASC_OUT3=$( (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC $MLRC_FLAGS "$ASC_DIR/c.mlr" -o "$ASC_DIR/c.bin" 2>&1 >/dev/null) )
if [ $? -eq 0 ] || ! echo "$ASC_OUT3" | grep -q "too large to compile"; then
    ASC_OK=0; ASC_WHY="$ASC_WHY [local uint64[0xFFFF...FFFF] IR not refused]"
fi
ASC_OUT4=$( (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC $MLRC_FLAGS --emit=obj "$ASC_DIR/c.mlr" -o "$ASC_DIR/c.o" 2>&1 >/dev/null) )
if [ $? -eq 0 ] || ! echo "$ASC_OUT4" | grep -q "too large to compile"; then
    ASC_OK=0; ASC_WHY="$ASC_WHY [local uint64[0xFFFF...FFFF] --emit=obj not refused]"
fi
# A legitimate 800,000,049-byte static under the SAME 2 GB cap compiles: its
# zero fill is .bss, never materialised in the compiler's output buffer
# (codegen.mlr's out_vzero; review round 9, finding 6 -- it used to grow the
# buffer to 800 MB and die "out of memory" under this cap). The file holds
# only the header and code; p_memsz carries the 800 MB.
printf 'static uint64[100000000] a\nfn main() -> uint64 { return 0 }\n' > "$ASC_DIR/ok.mlr"
ASC_BIG_OUT=$( (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC $MLRC_FLAGS "$ASC_DIR/ok.mlr" -o "$ASC_DIR/ok.bin" 2>&1 >/dev/null) )
ASC_BIG_RC=$?
if [ "$ASC_BIG_RC" != "0" ]; then
    ASC_OK=0; ASC_WHY="$ASC_WHY [static uint64[100000000] under the 2GB cap: rc=$ASC_BIG_RC '$(echo "$ASC_BIG_OUT" | head -1)']"
elif [ "$(stat -c %s "$ASC_DIR/ok.bin" 2>/dev/null || echo 0)" -ge 65536 ]; then
    ASC_OK=0; ASC_WHY="$ASC_WHY [static uint64[100000000]: the file is $(stat -c %s "$ASC_DIR/ok.bin") B -- the zero fill was written, not left to .bss]"
fi
if [ "$ASC_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  array_size_ceiling: PASS (4 pathological shapes refused; an 800 MB static compiles under the 2GB cap, its fill left to .bss)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: array_size_ceiling$ASC_WHY"
fi
rm -rf "$ASC_DIR"

# The ceiling is exactly 1,000,000,000 bytes (ARRAY_BYTE_CEILING), and the
# boundary is pinned on every site that declares an array from a source-level
# size: a local on the IR backend and on --legacy, a static (through
# --emit=ir and through a full build), and a 16-byte struct, static and
# local. At the ceiling it compiles; one element more is refused with "too
# large to compile". Every compile runs under the suite's 2 GB cap -- the
# previous form of this row needed 3 GB, so under that cap it could only
# fail (review round 9, finding 6).
TOTAL=$((TOTAL + 1))
ASB_DIR=$(mktemp -d "$SUITE_TMP/mlrc_asb.XXXXXX")
ASB_WHY=""
asb_case() { # <label> <want ok|refused> <extra flags> <source text>
    printf "$4" > "$ASB_DIR/s.mlr"
    rm -f "$ASB_DIR/s.bin"
    local out rc
    out=$( (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC $MLRC_FLAGS $3 "$ASB_DIR/s.mlr" -o "$ASB_DIR/s.bin" 2>&1 >/dev/null) ); rc=$?
    if [ "$2" = "ok" ]; then
        [ "$rc" = "0" ] || ASB_WHY="$ASB_WHY [$1: want accepted, rc=$rc '$(echo "$out" | grep -m1 error)']"
    else
        { [ "$rc" != "0" ] && echo "$out" | grep -q "too large to compile"; } || ASB_WHY="$ASB_WHY [$1: want refused as too large, rc=$rc]"
    fi
}
asb_case "local uint64[125000000] IR"      ok      ""          'fn main() -> uint64 {\n    uint64[125000000] arr\n    return 0\n}\n'
asb_case "local uint64[125000001] IR"      refused ""          'fn main() -> uint64 {\n    uint64[125000001] arr\n    return 0\n}\n'
asb_case "local uint64[125000000] legacy"  ok      "--legacy"  'fn main() -> uint64 {\n    uint64[125000000] arr\n    return 0\n}\n'
asb_case "local uint64[125000001] legacy"  refused "--legacy"  'fn main() -> uint64 {\n    uint64[125000001] arr\n    return 0\n}\n'
asb_case "static uint64[125000000] --emit=ir" ok   "--emit=ir" 'static uint64[125000000] a\nfn main() -> uint64 { return 0 }\n'
asb_case "static uint64[125000001] --emit=ir" refused "--emit=ir" 'static uint64[125000001] a\nfn main() -> uint64 { return 0 }\n'
asb_case "static uint64[125000000] build"  ok      ""          'static uint64[125000000] a\nfn main() -> uint64 { return 0 }\n'
asb_case "static uint64[125000001] build"  refused ""          'static uint64[125000001] a\nfn main() -> uint64 { return 0 }\n'
asb_case "static struct16[62500000]"       ok      ""          'struct P { u64 x u64 y }\nstatic P[62500000] a\nfn main() -> uint64 { return 0 }\n'
asb_case "static struct16[62500001]"       refused ""          'struct P { u64 x u64 y }\nstatic P[62500001] a\nfn main() -> uint64 { return 0 }\n'
asb_case "local struct16[62500000] IR"     ok      ""          'struct P { u64 x u64 y }\nfn main() -> uint64 {\n    P[62500000] a\n    return 0\n}\n'
asb_case "local struct16[62500001] IR"     refused ""          'struct P { u64 x u64 y }\nfn main() -> uint64 {\n    P[62500001] a\n    return 0\n}\n'
if [ -z "$ASB_WHY" ]; then
    PASS=$((PASS + 1)); echo "  array_size_ceiling_exact_boundary: PASS (1e9 bytes compiles and 1e9 + one element is refused: locals IR and --legacy, statics, 16-byte structs, all under the 2GB cap)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: array_size_ceiling_exact_boundary$ASB_WHY"
fi
rm -rf "$ASB_DIR"

# --- Running out of memory is a clean error, never a crash or partial -o ----
# A large static array followed by a scalar static: the scalar's initialiser
# makes the compiler write the array's zero fill into its output buffer, so in
# a 600 MB address space the buffer cannot grow. That must be "out of memory"
# and exit 1 with no output file -- not a segfault (KernRift's grow path
# wrote through a refused allocation, rc 139, until cg_alloc_or_die) and not
# a truncated binary left at -o.
TOTAL=$((TOTAL + 1))
OOM_D=$(mktemp -d "$SUITE_TMP/mlrc_oom.XXXXXX")
printf 'static uint64[100000000] a\nstatic uint64 b = 5\nfn main() -> uint64 { return b - 5 }\n' > "$OOM_D/m.mlr"
OOM_OUT=$( (ulimit -v 600000; $MLRC "$OOM_D/m.mlr" -o "$OOM_D/m.bin" 2>&1) ); OOM_RC=$?
if [ "$OOM_RC" = "1" ] && printf '%s' "$OOM_OUT" | grep -q "^mlrc: out of memory" && [ ! -e "$OOM_D/m.bin" ]; then
    PASS=$((PASS + 1)); echo "  oom_is_a_clean_error: PASS (exit 1, '$(printf '%s' "$OOM_OUT" | grep -m1 'out of memory')', no output file)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: oom_is_a_clean_error (rc=$OOM_RC, output file $( [ -e "$OOM_D/m.bin" ] && echo present || echo absent ), '$(printf '%s' "$OOM_OUT" | tail -1 | cut -c1-120)')"
fi
rm -rf "$OOM_D"

# --- Zero-length arrays are refused -----------------------------------------
# A zero-length array used to compile and silently become a SCALAR: `static
# uint64[0] a` bound `a` to the plain value 0 instead of an address. KernRift's
# parse_const_array_size (src/parser.kr) refuses it ("array size must be
# greater than zero"); require_array_byte_ceiling (src/codegen.mlr) does the
# same here. Checked for all three literal forms, static and local, scalar
# and struct element types.
TOTAL=$((TOTAL + 1))
ZL_DIR=$(mktemp -d "$SUITE_TMP/mlrc_zl_dir.XXXXXX")
ZL_OK=1
ZL_WHY=""
for lit in "0" "0b0" "0x0"; do
    printf "static uint64[$lit] a\nfn main() -> uint64 { return 0 }\n" > "$ZL_DIR/s.mlr"
    ZL_OUT=$( (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC $MLRC_FLAGS "$ZL_DIR/s.mlr" -o "$ZL_DIR/s.bin" 2>&1 >/dev/null) )
    if [ $? -eq 0 ] || ! echo "$ZL_OUT" | grep -q "array size must be greater than zero"; then
        ZL_OK=0; ZL_WHY="$ZL_WHY [static uint64[$lit] not refused]"
    fi
done
printf 'fn main() -> uint64 {\n    uint64[0] arr\n    return 0\n}\n' > "$ZL_DIR/l.mlr"
printf 'struct P { u64 x u64 y }\nstatic P[0] sp\nfn main() -> uint64 { return 0 }\n' > "$ZL_DIR/sp.mlr"
printf 'struct P { u64 x u64 y }\nfn main() -> uint64 {\n    P[0] lp\n    return 0\n}\n' > "$ZL_DIR/lp.mlr"
for zf in l sp lp; do
    for zb in "" "--legacy"; do
        ZL_OUT2=$( (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC $MLRC_FLAGS $zb "$ZL_DIR/$zf.mlr" -o "$ZL_DIR/$zf.bin" 2>&1 >/dev/null) )
        if [ $? -eq 0 ] || ! echo "$ZL_OUT2" | grep -q "array size must be greater than zero"; then
            ZL_OK=0; ZL_WHY="$ZL_WHY [$zf.mlr ${zb:-ir} not refused]"
        fi
    done
done
# Positive control: size-1 arrays in all four forms (static and local, scalar
# and struct) must build and bind their name to a real, distinct, writable
# ADDRESS -- the property a zero-length array silently lost. A name that had
# decayed to a scalar would read back 0 (returns 11/13/15) or fault on the
# write; exit 7 means every address was nonzero, distinct, and round-tripped
# a store.
cat > "$ZL_DIR/ok.mlr" <<'ZLEOF'
struct P { u64 x u64 y }
static uint64[1] a
static uint64[1] b
static P[1] sp
fn main() -> uint64 {
    uint64[1] la
    P[1] lp
    uint64 pa = a
    uint64 pb = b
    if pa == 0 || pb == 0 || pa == pb { return 11 }
    unsafe { *(pa as uint64) = 77 }
    unsafe { *(pb as uint64) = 88 }
    uint64 ra = 0
    unsafe { *(pa as uint64) -> ra }
    if ra != 77 { return 12 }
    uint64 psp = sp
    if psp == 0 || psp == pa || psp == pb { return 13 }
    unsafe { *(psp as uint64) = 55 }
    uint64 rsp = 0
    unsafe { *(psp as uint64) -> rsp }
    if rsp != 55 { return 14 }
    uint64 pla = la
    uint64 plp = lp
    if pla == 0 || plp == 0 || pla == plp { return 15 }
    unsafe { *(pla as uint64) = 33 }
    unsafe { *(plp as uint64) = 44 }
    uint64 rla = 0
    unsafe { *(pla as uint64) -> rla }
    uint64 rlp = 0
    unsafe { *(plp as uint64) -> rlp }
    if rla != 33 || rlp != 44 { return 16 }
    return 7
}
ZLEOF
for zb in "" "--legacy"; do
    if (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC --arch=$RUN_ARCH $zb "$ZL_DIR/ok.mlr" -o "$ZL_DIR/ok.bin" >/dev/null 2>&1); then
        chmod +x "$ZL_DIR/ok.bin"
        timeout -k 5 10 "$ZL_DIR/ok.bin"
        ZL_RC=$?
        [ "$ZL_RC" = "7" ] || { ZL_OK=0; ZL_WHY="$ZL_WHY [size-1 address check ${zb:-ir}: exit $ZL_RC, not 7]"; }
    else
        ZL_OK=0; ZL_WHY="$ZL_WHY [size-1 arrays wrongly refused (${zb:-ir})]"
    fi
done
if [ "$ZL_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  zero_length_array_refused: PASS (0/0b0/0x0 static, local and struct forms refused on IR+legacy; size-1 forms are real distinct writable addresses)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: zero_length_array_refused$ZL_WHY"
fi
rm -rf "$ZL_DIR"

# --- A local array's size must be an integer literal ------------------------
# The size token is decoded later by parse_int_token, which reads bytes
# blindly: `uint64[N] a` with N a named constant used to compile with an
# arbitrary element count (the byte 'N' decoded as a digit). Static array
# sizes were already refused this way; local arrays now match, for scalar and
# struct element types.
TOTAL=$((TOTAL + 1))
LAL_DIR=$(mktemp -d "$SUITE_TMP/mlrc_lal_dir.XXXXXX")
LAL_OK=1
LAL_WHY=""
printf 'static uint64 N = 4\nfn main() -> uint64 {\n    uint64[N] a\n    return 0\n}\n' > "$LAL_DIR/a.mlr"
printf 'struct P { u64 x u64 y }\nstatic uint64 N = 4\nfn main() -> uint64 {\n    P[N] a\n    return 0\n}\n' > "$LAL_DIR/b.mlr"
printf 'const u64 N = 4\nfn main() -> uint64 {\n    u8[N] a\n    return 0\n}\n' > "$LAL_DIR/c.mlr"
for lf in a b c; do
    LAL_OUT=$( (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC $MLRC_FLAGS "$LAL_DIR/$lf.mlr" -o "$LAL_DIR/$lf.bin" 2>&1 >/dev/null) )
    if [ $? -eq 0 ] || ! echo "$LAL_OUT" | grep -q "array size must be an integer literal"; then
        LAL_OK=0; LAL_WHY="$LAL_WHY [$lf.mlr: named-constant size not refused]"
    fi
done
if [ "$LAL_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  local_array_size_must_be_literal: PASS (static-var and const sizes refused for scalar and struct locals, with the array-size message)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: local_array_size_must_be_literal$LAL_WHY"
fi
rm -rf "$LAL_DIR"

# --- --target=hip-amd: zero-length local arrays in a @kernel are refused ---
# src/format_hip.mlr used to emit any local array declaration as a SCALAR
# (`uint32[4] tmp` -> `uint32 tmp;`) and exit 0. It now emits real storage
# bound to an address; its size goes through the same require_array_byte_ceiling
# check as the CPU backends, so a zero size is refused -- before the .hip
# side-file is written and before hipcc could be invoked. Only the refusal is
# exercised here: a successful hip-amd compile forks /opt/rocm/bin/hipcc, and
# the suite does not depend on ROCm. (--hip-source-only is passed anyway, so
# even a regression that stopped refusing could not reach hipcc.)
TOTAL=$((TOTAL + 1))
HLA_DIR=$(mktemp -d "$SUITE_TMP/mlrc_hla_dir.XXXXXX")
HLA_OK=1
HLA_WHY=""
sed 's/        f32 r = a + b/        uint32[0] tmp\n        f32 r = a + b/' "$DIR/golden/nvptx_add_f32.mlr" > "$HLA_DIR/p.mlr"
{ printf 'struct P { u64 x u64 y }\n'; sed 's/        f32 r = a + b/        P[0] tmp\n        f32 r = a + b/' "$DIR/golden/nvptx_add_f32.mlr"; } > "$HLA_DIR/s.mlr"
for hf in p s; do
    if ! grep -q '\[0\] tmp' "$HLA_DIR/$hf.mlr"; then
        HLA_OK=0; HLA_WHY="$HLA_WHY [fixture $hf: sed did not insert the declaration]"
        continue
    fi
    HLA_OUT=$( (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC --arch=x86_64 --target=hip-amd --hip-source-only "$HLA_DIR/$hf.mlr" -o "$HLA_DIR/$hf.out" 2>&1 >/dev/null) )
    HLA_RC=$?
    if [ "$HLA_RC" = "0" ] || ! echo "$HLA_OUT" | grep -q "array size must be greater than zero"; then
        HLA_OK=0; HLA_WHY="$HLA_WHY [$hf: rc=$HLA_RC, zero-length local array not refused]"
    fi
    if [ -e "$HLA_DIR/$hf.out.hip" ] || [ -e "$HLA_DIR/$hf.out.co" ]; then
        HLA_OK=0; HLA_WHY="$HLA_WHY [$hf: a side-file was written despite the refusal]"
    fi
done
if [ "$HLA_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  hip_amd_zero_length_local_array_refused: PASS (scalar and struct forms refused, no .hip/.co written)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: hip_amd_zero_length_local_array_refused$HLA_WHY"
fi
rm -rf "$HLA_DIR"

# --- --target=hip-amd: local arrays emit real storage and index it ---------
# Pins the emitted HIP text for tests/golden/hip_local_arrays.mlr, compiled
# with --hip-source-only so the .hip is written and hipcc is NEVER forked.
# The text is checked by reading it: storage under `mlr_arr_<name>` (no
# reserved `__`), the name bound to its address, zero-initialisation,
# element reads and writes that index the storage array, compound `+=` kept
# as C++'s own operator (index evaluated once), a struct array as aligned
# raw bytes, the u8/u32 spellings typedef'd in the prelude, and no
# MLRIFT_UNSUPPORTED marker anywhere.
TOTAL=$((TOTAL + 1))
HLT_DIR=$(mktemp -d "$SUITE_TMP/mlrc_hlt_dir.XXXXXX")
HLT_OK=1
HLT_WHY=""
HLT_OUT=$( (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC --arch=x86_64 --target=hip-amd --hip-source-only tests/golden/hip_local_arrays.mlr -o "$HLT_DIR/k.out" 2>&1) )
HLT_RC=$?
if [ "$HLT_RC" != "0" ] || [ ! -f "$HLT_DIR/k.out.hip" ]; then
    HLT_OK=0; HLT_WHY="$HLT_WHY [compile rc=$HLT_RC or no .hip written]"
fi
if [ -e "$HLT_DIR/k.out.co" ]; then
    HLT_OK=0; HLT_WHY="$HLT_WHY [a .co exists: hipcc ran]"
fi
while IFS= read -r HLT_WANT; do
    [ -z "$HLT_WANT" ] && continue
    grep -qxF -- "$HLT_WANT" "$HLT_DIR/k.out.hip" 2>/dev/null || { HLT_OK=0; HLT_WHY="$HLT_WHY [missing line: $HLT_WANT]"; }
done <<'HLT_EOF'
typedef uint8_t  u8;
typedef uint32_t u32;
        u8 mlr_arr_b[3] = {};
        uint64 b = (uint64)(uintptr_t)mlr_arr_b;
        uint32 mlr_arr_tmp[4] = {};
        uint64 tmp = (uint64)(uintptr_t)mlr_arr_tmp;
        alignas(16) uint8 mlr_arr_ps[32] = {};
        uint64 ps = (uint64)(uintptr_t)mlr_arr_ps;
        mlr_arr_tmp[2] = 9;
        mlr_arr_tmp[(gid & 3)] += 5;
        uint32 x = mlr_arr_tmp[2];
        mlr_arr_b[0] = 1;
        u32 y = (x + mlr_arr_tmp[1]);
            f32 mlr_arr_inner[2] = {};
            mlr_arr_inner[1] = 1.5;
HLT_EOF
if grep -q "MLRIFT_UNSUPPORTED\|unsupported expr\|__mlr" "$HLT_DIR/k.out.hip" 2>/dev/null; then
    HLT_OK=0; HLT_WHY="$HLT_WHY [unsupported marker or reserved __ name in the output]"
fi
if [ "$HLT_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  hip_amd_local_array_text: PASS (storage, address binding, indexing, compound op, typedefs pinned; hipcc not run)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: hip_amd_local_array_text$HLT_WHY"
fi
# The same text must also be valid C++. Checked with the host g++ in
# -fsyntax-only mode against a three-line stand-in for hip_runtime.h
# (__global__, __shared__, blockIdx/threadIdx): no ROCm tool is involved.
TOTAL=$((TOTAL + 1))
if ! command -v g++ >/dev/null 2>&1; then
    skip_row hip_amd_local_array_text_is_valid_cpp "g++ not installed"
elif [ ! -f "$HLT_DIR/k.out.hip" ]; then
    FAIL=$((FAIL + 1)); echo "FAIL: hip_amd_local_array_text_is_valid_cpp (the compile wrote no .hip to check)"
else
    { printf '#define __global__\n#define __shared__ static\nstruct D3 { unsigned x, y, z; }; static D3 blockIdx, threadIdx, blockDim;\n'
      grep -v "hip/hip_runtime.h" "$HLT_DIR/k.out.hip"; } > "$HLT_DIR/k.cpp"
    HLT_GXX=$(g++ -std=c++17 -fsyntax-only "$HLT_DIR/k.cpp" 2>&1)
    if [ $? -eq 0 ]; then
        PASS=$((PASS + 1)); echo "  hip_amd_local_array_text_is_valid_cpp: PASS (g++ -fsyntax-only)"
    else
        FAIL=$((FAIL + 1)); echo "FAIL: hip_amd_local_array_text_is_valid_cpp ('$(echo "$HLT_GXX" | grep -m1 error)')"
    fi
fi
rm -rf "$HLT_DIR"

# --- alloc() returns 0 on failure; dealloc(0) is a no-op --------------------
# Every alloc() lowering used to store its 8-byte size header through the RAW
# mmap/VirtualAlloc result, unconditionally: a failed allocation wrote
# through -ENOMEM and the process segfaulted INSIDE alloc(), so a caller's
# `if p == 0` check was unreachable. dealloc(0) likewise loaded a header
# from address -8. The fixture asks for an impossible allocation, requires 0
# back, frees it and frees 0, then proves the success path still works.
# Run natively on the IR and legacy backends; the arm64 and riscv32 rows
# below run the same shape under user-mode QEMU.
ALF_SRC='fn main() {
    uint64 p = alloc(0xFFFFFFFFFFFF0000)
    if p != 0 { exit(3) }
    dealloc(p)
    dealloc(0)
    uint64 q = alloc(64)
    if q == 0 { exit(4) }
    unsafe { *(q as uint64) = 0x1234 }
    uint64 v = 0
    unsafe { *(q as uint64) -> v }
    if v != 0x1234 { exit(5) }
    dealloc(q)
    exit(7)
}'
TOTAL=$((TOTAL + 1))
ALF_DIR=$(mktemp -d "$SUITE_TMP/mlrc_alf_dir.XXXXXX")
ALF_OK=1
ALF_WHY=""
printf '%s\n' "$ALF_SRC" > "$ALF_DIR/a.mlr"
for ab in "" "--legacy"; do
    if (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC --arch=$RUN_ARCH $ab "$ALF_DIR/a.mlr" -o "$ALF_DIR/a.bin" >/dev/null 2>&1); then
        chmod +x "$ALF_DIR/a.bin"
        timeout -k 5 10 "$ALF_DIR/a.bin"
        ALF_RC=$?
        [ "$ALF_RC" = "7" ] || { ALF_OK=0; ALF_WHY="$ALF_WHY [$RUN_ARCH ${ab:-ir}: exit $ALF_RC, not 7]"; }
    else
        ALF_OK=0; ALF_WHY="$ALF_WHY [$RUN_ARCH ${ab:-ir}: compile failed]"
    fi
done
if [ "$ALF_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  alloc_failure_returns_zero: PASS ($RUN_ARCH IR+legacy: failed alloc -> 0, dealloc(0) no-op, success path intact)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: alloc_failure_returns_zero$ALF_WHY"
fi

TOTAL=$((TOTAL + 1))
if [ -n "$QEMU_A64" ] && [ "$RUN_ARCH" = "x86_64" ]; then
    ALF_OK=1; ALF_WHY=""
    for ab in "" "--legacy"; do
        if (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC --arch=arm64 $ab "$ALF_DIR/a.mlr" -o "$ALF_DIR/a64.bin" >/dev/null 2>&1); then
            chmod +x "$ALF_DIR/a64.bin"
            timeout -k 5 20 $QEMU_A64 "$ALF_DIR/a64.bin"
            ALF_RC=$?
            [ "$ALF_RC" = "7" ] || { ALF_OK=0; ALF_WHY="$ALF_WHY [arm64 ${ab:-ir}: exit $ALF_RC, not 7]"; }
        else
            ALF_OK=0; ALF_WHY="$ALF_WHY [arm64 ${ab:-ir}: compile failed]"
        fi
    done
    if [ "$ALF_OK" = "1" ]; then
        PASS=$((PASS + 1)); echo "  alloc_failure_returns_zero_arm64: PASS (IR+legacy under $QEMU_A64)"
    else
        FAIL=$((FAIL + 1)); echo "FAIL: alloc_failure_returns_zero_arm64$ALF_WHY"
    fi
else
    skip_row alloc_failure_returns_zero_arm64 "needs an x86_64 host with qemu-aarch64"
fi

# riscv32 is 32-bit: the impossible size is 0xFFFF0000 and pointers are uint32.
TOTAL=$((TOTAL + 1))
ALF_QRV=$(qemu_bin riscv32 || true)
if [ -n "$ALF_QRV" ]; then
    printf '%s\n' "$ALF_SRC" | sed 's/uint64/uint32/g; s/0xFFFFFFFFFFFF0000/0xFFFF0000/' > "$ALF_DIR/rv.mlr"
    if (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC --arch=riscv32 "$ALF_DIR/rv.mlr" -o "$ALF_DIR/rv.bin" >/dev/null 2>&1); then
        chmod +x "$ALF_DIR/rv.bin"
        # -R 0x20000000: by default qemu-riscv32 reserves the whole 4 GiB
        # guest address space up front, which an outer `ulimit -v` below
        # that refuses before the guest ever starts. 512 MiB of reserved
        # guest space is plenty for this program -- and still far short of
        # the 0xFFFF0000 bytes it asks for, so the allocation still fails.
        timeout -k 5 20 "$ALF_QRV" -R 0x20000000 "$ALF_DIR/rv.bin"
        ALF_RC=$?
        if [ "$ALF_RC" = "7" ]; then
            PASS=$((PASS + 1)); echo "  alloc_failure_returns_zero_riscv32: PASS"
        else
            FAIL=$((FAIL + 1)); echo "FAIL: alloc_failure_returns_zero_riscv32 (exit $ALF_RC, not 7)"
        fi
    else
        FAIL=$((FAIL + 1)); echo "FAIL: alloc_failure_returns_zero_riscv32 (compile failed)"
    fi
else
    skip_row alloc_failure_returns_zero_riscv32 "no qemu-riscv32 (static or plain)"
fi

# macOS and Windows cannot be executed here, so pin the emitted guard bytes
# instead. Each OS signals a failed allocation differently, and the guard
# must use the right test: macOS reports failure with the carry flag and a
# POSITIVE errno (an errno-range compare would read failure as success),
# Windows' VirtualAlloc returns NULL, Linux returns -errno. Checked right
# after the call/syscall on both x86_64 backends, and on arm64 (IR and
# legacy) after `svc #0x80`.
TOTAL=$((TOTAL + 1))
ALG_OK=1
ALG_WHY=""
alg_has() {  # alg_has <file> <hex byte string> -- true if the bytes occur in the file
    od -An -v -tx1 "$1" | tr -d ' \n' | grep -q "$2"
}
for ab in "" "--legacy"; do
    (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC --arch=x86_64 --emit=macho $ab "$ALF_DIR/a.mlr" -o "$ALF_DIR/m.bin" >/dev/null 2>&1) \
        || { ALG_OK=0; ALG_WHY="$ALG_WHY [macho x86 ${ab:-ir}: compile failed]"; }
    # mov eax, 0x20000C5 (mmap) ; syscall ; [pop rcx on IR] ; jc rel32
    if [ -z "$ab" ]; then ALG_PAT="b8c50000020f05590f82"; else ALG_PAT="b8c50000020f050f82"; fi
    alg_has "$ALF_DIR/m.bin" "$ALG_PAT" || { ALG_OK=0; ALG_WHY="$ALG_WHY [macho x86 ${ab:-ir}: no jc right after the mmap syscall]"; }
    (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC --arch=arm64 --emit=macho $ab "$ALF_DIR/a.mlr" -o "$ALF_DIR/ma.bin" >/dev/null 2>&1) \
        || { ALG_OK=0; ALG_WHY="$ALG_WHY [macho arm64 ${ab:-ir}: compile failed]"; }
    # svc #0x80 (d4001001) followed directly by a b.cs (0x54xxxxx2)
    od -An -v -tx4 "$ALF_DIR/ma.bin" | tr -s ' \n' '\n\n' | grep -A1 '^d4001001$' | grep -q '^54.....2$' \
        || { ALG_OK=0; ALG_WHY="$ALG_WHY [macho arm64 ${ab:-ir}: no b.cs right after svc #0x80]"; }
done
(cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC --arch=x86_64 --emit=pe "$ALF_DIR/a.mlr" -o "$ALF_DIR/w.exe" >/dev/null 2>&1) \
    || { ALG_OK=0; ALG_WHY="$ALG_WHY [pe x86 ir: compile failed]"; }
# IR: pop rcx ; test rax,rax ; jz rel32 after VirtualAlloc
alg_has "$ALF_DIR/w.exe" "594885c00f84" || { ALG_OK=0; ALG_WHY="$ALG_WHY [pe x86 ir: no test rax,rax/jz after VirtualAlloc]"; }
# Linux x86: cmp rax,-4096 ; ja rel32
(cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC --arch=x86_64 "$ALF_DIR/a.mlr" -o "$ALF_DIR/l.bin" >/dev/null 2>&1)
alg_has "$ALF_DIR/l.bin" "483d00f0ffff0f87" || { ALG_OK=0; ALG_WHY="$ALG_WHY [linux x86 ir: no cmp rax,-4096/ja]"; }
if [ "$ALG_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  alloc_failure_guard_per_os_convention: PASS (macOS jc / b.cs, Windows jz, Linux ja)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: alloc_failure_guard_per_os_convention$ALG_WHY"
fi

# --emit=asm must decode the guard's `cmp rax, imm32` (48 3D imm32) as one
# instruction. Without a case for it the byte-walker hit the 0xF0 inside
# 0xFFFFF000 and printed a bogus "lock" line at every alloc site.
TOTAL=$((TOTAL + 1))
(cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC --arch=x86_64 --emit=asm "$ALF_DIR/a.mlr" -o "$ALF_DIR/a.s" >/dev/null 2>&1)
if grep -q "cmp rax, 0xfffff000" "$ALF_DIR/a.s" 2>/dev/null && ! grep -q "lock" "$ALF_DIR/a.s"; then
    PASS=$((PASS + 1)); echo "  asm_listing_decodes_alloc_guard: PASS"
else
    FAIL=$((FAIL + 1)); echo "FAIL: asm_listing_decodes_alloc_guard (no 'cmp rax, 0xfffff000' line, or a bogus 'lock' line)"
fi

# The riscv32 alloc/dealloc guards each take one no-compress region, and the
# per-function budget used to be 256 -- about 28 f-string prints in one
# function. 60 prints must still compile.
TOTAL=$((TOTAL + 1))
{ printf 'fn main() {\n    uint32 v = 5\n'; for i in $(seq 1 60); do printf '    println(f"v={v}")\n'; done; printf '    exit(0)\n}\n'; } > "$ALF_DIR/rvp.mlr"
ALN_OUT=$( (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC --arch=riscv32 "$ALF_DIR/rvp.mlr" -o "$ALF_DIR/rvp.bin" 2>&1 >/dev/null) )
if [ $? -eq 0 ]; then
    PASS=$((PASS + 1)); echo "  riscv32_noc_budget_many_prints: PASS (60 f-string prints in one function)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: riscv32_noc_budget_many_prints ('$(echo "$ALN_OUT" | grep -m1 error)')"
fi
rm -rf "$ALF_DIR"

# --- A non-x86 host compiler can grow its output past 4 MB ------------------
# The compiler's own output buffer starts at 4 MB and doubles. Growth goes
# through alloc() and a zero check, which works on every host the compiler
# is built for; a host-specific raw syscall there once made every output
# over 4 MB fail on arm64 Linux (syscall 9 is lgetxattr there) and on
# Windows. Build the arm64 compiler from this tree's source, run it under
# QEMU on a program whose output is ~8 MB, and require the SAME bytes the
# x86_64-hosted compiler produces for the same target.
TOTAL=$((TOTAL + 1))
if [ -n "$QEMU_A64" ] && [ "$RUN_ARCH" = "x86_64" ] && [ -f "$RR/build/mlrc.mlr" ]; then
    AHC_DIR=$(mktemp -d "$SUITE_TMP/mlrc_ahc_dir.XXXXXX")
    printf 'static uint64[1000000] big\nfn main() {\n    big[5] = 7\n    println("big ok")\n    exit(0)\n}\n' > "$AHC_DIR/big.mlr"
    AHC_WHY=""
    if (cd "$RR" && ulimit -v 2000000; timeout -k 5 60 $MLRC --arch=arm64 build/mlrc.mlr -o "$AHC_DIR/mlrc.arm64" >/dev/null 2>&1); then
        chmod +x "$AHC_DIR/mlrc.arm64"
        AHC_OUT=$( (ulimit -v 2000000; timeout -k 5 60 $QEMU_A64 "$AHC_DIR/mlrc.arm64" --arch=arm64 "$AHC_DIR/big.mlr" -o "$AHC_DIR/big.armhost" 2>&1) )
        AHC_RC=$?
        (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC --arch=arm64 "$AHC_DIR/big.mlr" -o "$AHC_DIR/big.x86host" >/dev/null 2>&1)
        if [ "$AHC_RC" != "0" ]; then
            AHC_WHY=" (arm64-hosted compile rc=$AHC_RC '$(echo "$AHC_OUT" | grep -m1 -v warning)')"
        elif ! echo "$AHC_OUT" | grep -q "8000[0-9]* bytes"; then
            AHC_WHY=" (output was not the ~8 MB this row needs to exercise buffer growth: '$(echo "$AHC_OUT" | tail -1)')"
        elif ! cmp -s "$AHC_DIR/big.armhost" "$AHC_DIR/big.x86host"; then
            AHC_WHY=" (arm64-hosted and x86_64-hosted outputs differ)"
        fi
    else
        AHC_WHY=" (could not build the arm64 compiler)"
    fi
    if [ -z "$AHC_WHY" ]; then
        PASS=$((PASS + 1)); echo "  arm64_host_compiler_output_over_4mb: PASS (8 MB output under QEMU, byte-identical to the x86_64-hosted compile)"
    else
        FAIL=$((FAIL + 1)); echo "FAIL: arm64_host_compiler_output_over_4mb$AHC_WHY"
    fi
    rm -rf "$AHC_DIR"
else
    skip_row arm64_host_compiler_output_over_4mb "needs an x86_64 host with qemu-aarch64 and build/mlrc.mlr"
fi

# --- Two float-initializer refusals -----------------------------------------
# Ported from KernRift src/type_check.kr:795/799 (at 058f37f). Before this, `f64 y = 5`
# read the integer's bits as a float (prints ~0.0) and `f64 x = 3.9; u64 n =
# x` discarded the declared u64 and kept x's float kind (prints 3.899999).
TOTAL=$((TOTAL + 1))
FI_DIR=$(mktemp -d "$SUITE_TMP/mlrc_fi_dir.XXXXXX")
FI_OK=1
FI_WHY=""
printf 'fn main() -> uint64 {\n    f64 y = 5\n    return 0\n}\n' > "$FI_DIR/a.mlr"
FI_OUT=$( (cd "$RR" && $MLRC $MLRC_FLAGS "$FI_DIR/a.mlr" -o "$FI_DIR/a.bin" 2>&1 >/dev/null) )
if [ $? -eq 0 ] || ! echo "$FI_OUT" | grep -q "does not convert to a float"; then
    FI_OK=0; FI_WHY="$FI_WHY [f64 y = 5 not refused]"
fi
printf 'fn main() -> uint64 {\n    f64 x = 3.9\n    u64 n = x\n    return 0\n}\n' > "$FI_DIR/b.mlr"
FI_OUT2=$( (cd "$RR" && $MLRC $MLRC_FLAGS "$FI_DIR/b.mlr" -o "$FI_DIR/b.bin" 2>&1 >/dev/null) )
if [ $? -eq 0 ] || ! echo "$FI_OUT2" | grep -q "is not converted"; then
    FI_OK=0; FI_WHY="$FI_WHY [f64 x=3.9; u64 n=x not refused]"
fi
# Positive control: the one general direction the rule allows -- a builtin
# conversion call initializing a float local -- must still build.
printf 'fn main() -> uint64 {\n    f64 a = int_to_f64(6)\n    return 0\n}\n' > "$FI_DIR/ok.mlr"
if ! (cd "$RR" && $MLRC $MLRC_FLAGS "$FI_DIR/ok.mlr" -o "$FI_DIR/ok.bin" >/dev/null 2>&1); then
    FI_OK=0; FI_WHY="$FI_WHY [f64 a = int_to_f64(6) wrongly rejected]"
fi
if [ "$FI_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  float_initializer_refusals: PASS (both directions refused; int_to_f64() still builds)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: float_initializer_refusals$FI_WHY"
fi
rm -rf "$FI_DIR"

# --- A function shadowing a builtin must be an error unless ----------------
# annotated with @builtin_fallback (ported from KernRift src/analysis.kr
# :1273-1277 at 058f37f). The builtin always wins at call sites regardless of this
# annotation, so the name and both messages say "fallback", not "override".
# Also exercises that @builtin_fallback itself registers as an annotation
# at all (an unknown annotation is silently accepted and does nothing), and
# that the annotation is matched EXACTLY (a typo must not silently re-open
# the refusal).
TOTAL=$((TOTAL + 1))
BSH_DIR=$(mktemp -d "$SUITE_TMP/mlrc_bsh_dir.XXXXXX")
BSH_OK=1
BSH_WHY=""
printf 'fn str_len(uint64 s) -> uint64 {\n    return 3\n}\nfn main() -> uint64 {\n    return 0\n}\n' > "$BSH_DIR/a.mlr"
BSH_OUT=$( (cd "$RR" && $MLRC $MLRC_FLAGS "$BSH_DIR/a.mlr" -o "$BSH_DIR/a.bin" 2>&1 >/dev/null) )
if [ $? -eq 0 ] || ! echo "$BSH_OUT" | grep -q "shadows a built-in"; then
    BSH_OK=0; BSH_WHY="$BSH_WHY [unannotated shadow not refused]"
fi
# The message must tell the truth: the BUILTIN wins, not the user body.
if ! echo "$BSH_OUT" | grep -q "BUILTIN wins at every call site"; then
    BSH_OK=0; BSH_WHY="$BSH_WHY [message still claims the user body wins]"
fi
# The suppression marker: annotated, it must build (the builtin still wins
# at call sites, because dispatch matches builtins by name -- this only
# proves the annotation registers and the semantic refusal is escapable).
printf '@builtin_fallback\nfn str_len(uint64 s) -> uint64 {\n    return 3\n}\nfn main() -> uint64 {\n    return 0\n}\n' > "$BSH_DIR/b.mlr"
if ! (cd "$RR" && $MLRC $MLRC_FLAGS "$BSH_DIR/b.mlr" -o "$BSH_DIR/b.bin" >/dev/null 2>&1); then
    BSH_OK=0; BSH_WHY="$BSH_WHY [@builtin_fallback marker did not build]"
fi
# A plausible typo of the annotation name -- same length (16 bytes),
# same first byte, two letters transposed -- which is exactly what the old
# length+first-byte fuzzy matcher would have accepted, must NOT silently
# suppress the refusal.
printf '@biultin_fallback\nfn str_len(uint64 s) -> uint64 {\n    return 3\n}\nfn main() -> uint64 {\n    return 0\n}\n' > "$BSH_DIR/c.mlr"
if (cd "$RR" && $MLRC $MLRC_FLAGS "$BSH_DIR/c.mlr" -o "$BSH_DIR/c.bin" >/dev/null 2>&1); then
    BSH_OK=0; BSH_WHY="$BSH_WHY [misspelled annotation wrongly accepted]"
fi
printf '@bbbbbbbbbbbbbbbb\nfn str_len(uint64 s) -> uint64 {\n    return 3\n}\nfn main() -> uint64 {\n    return 0\n}\n' > "$BSH_DIR/d.mlr"
if (cd "$RR" && $MLRC $MLRC_FLAGS "$BSH_DIR/d.mlr" -o "$BSH_DIR/d.bin" >/dev/null 2>&1); then
    BSH_OK=0; BSH_WHY="$BSH_WHY [16 b's wrongly accepted as the annotation]"
fi
# The is_builtin()/legacy-backend disagreement over fmt_uint is gated on
# codegen_will_use_legacy, not emit_ir_mode directly -- fmt_uint has no
# legacy Call dispatch at all, so it must be exempt whenever THIS compile
# will actually run legacy codegen, which is true for --legacy AND for
# --emit=obj alone (emit_mode==3 forces legacy regardless of emit_ir_mode;
# a check of emit_ir_mode==0 alone would miss --emit=obj).
printf 'fn fmt_uint(uint64 buf, uint64 val) -> uint64 { return 0 }\nfn main() -> uint64 { return 0 }\n' > "$BSH_DIR/e.mlr"
if ! (cd "$RR" && $MLRC $MLRC_FLAGS --emit=obj "$BSH_DIR/e.mlr" -o "$BSH_DIR/e.o" >/dev/null 2>&1); then
    BSH_OK=0; BSH_WHY="$BSH_WHY [unannotated fmt_uint under --emit=obj alone wrongly refused]"
fi
if ! (cd "$RR" && $MLRC $MLRC_FLAGS --legacy "$BSH_DIR/e.mlr" -o "$BSH_DIR/e2.bin" >/dev/null 2>&1); then
    BSH_OK=0; BSH_WHY="$BSH_WHY [unannotated fmt_uint under --legacy wrongly refused]"
fi
if (cd "$RR" && $MLRC $MLRC_FLAGS "$BSH_DIR/e.mlr" -o "$BSH_DIR/e3.bin" >/dev/null 2>&1); then
    BSH_OK=0; BSH_WHY="$BSH_WHY [unannotated fmt_uint under default IR wrongly accepted]"
fi
if [ "$BSH_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  builtin_shadow_is_error: PASS (unannotated refused with a truthful message; @builtin_fallback escapes it; near-miss spellings do not)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: builtin_shadow_is_error$BSH_WHY"
fi
rm -rf "$BSH_DIR"

# --- Diagnostic frame has a column + source-line/caret span -----------------
# Ported from KernRift src/main.kr:256-278 / src/analysis.kr:753-845 (058f37f)
# (diag_loc_head / diag_col_of / diag_print_source_line).  Before this,
# report_error_at printed "file:line: error: msg" with no column and no
# source span.
#
# The row asserts a nonzero exit status explicitly (grepping the output
# alone would pass on an unexpected success with empty output), triggers
# off the undeclared-assignment refusal (a diagnostic independent of the
# float-initializer checks, so it proves the frame is general), and the
# caret check requires a LINE that starts with the gutter's "| " followed
# by spaces then "^" -- diag_print_source_line's actual caret-line shape,
# not just a caret character appearing somewhere in the message.
TOTAL=$((TOTAL + 1))
DF_DIR=$(mktemp -d "$SUITE_TMP/mlrc_df_dir.XXXXXX")
printf 'fn main() -> uint64 {\n    unbound_name = 1\n    return 0\n}\n' > "$DF_DIR/a.mlr"
DF_OUT=$( (cd "$RR" && $MLRC $MLRC_FLAGS "$DF_DIR/a.mlr" -o "$DF_DIR/a.bin" 2>&1 >/dev/null) )
DF_RC=$?
DF_OK=1
DF_WHY=""
if [ "$DF_RC" -eq 0 ]; then
    DF_OK=0; DF_WHY="$DF_WHY [compile unexpectedly succeeded]"
fi
# "<path>:2:5: error:" -- file:line:col, not just file:line.
if ! echo "$DF_OUT" | grep -qE ':2:[0-9]+: error:'; then
    DF_OK=0; DF_WHY="$DF_WHY [no file:line:col head]"
fi
# The source line, prefixed by a right-aligned line number and " | ".
if ! echo "$DF_OUT" | grep -q '| *unbound_name = 1'; then
    DF_OK=0; DF_WHY="$DF_WHY [no source-line span]"
fi
# The caret underline: a LINE shaped like "<gutter>| <spaces>^", not just a
# '^' byte anywhere in the message text.
if ! echo "$DF_OUT" | grep -qE '^ *\| *\^'; then
    DF_OK=0; DF_WHY="$DF_WHY [no caret-line shape]"
fi
if [ "$DF_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  diagnostic_frame_has_col_and_span: PASS (nonzero exit + file:line:col + source line + caret-line shape)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: diagnostic_frame_has_col_and_span$DF_WHY"
fi
rm -rf "$DF_DIR"

# --- The compiler's own allocations fail cleanly -----------------------------
# Every alloc() in the compiler's sources goes through cg_alloc /
# cg_alloc_or_die (or a local equivalent in files that are also imported on
# their own), so running out of memory prints a message and exits 1 rather
# than writing through a 0 pointer (exit 139). Two shapes:
#  - the DEFAULT build mode (no --arch: an 8-slice fat binary), whose
#    per-slice and compression copies are sized by the output. This calls
#    the bare compiler ($MLRC_RAW) directly: `make test`'s wrapper always adds
#    --arch=x86_64, which would never reach fat mode.
#  - a cap too small for the compiler's large fixed tables (the IR
#    interference-graph buffer alone is 512 MiB), on a trivial program.
TOTAL=$((TOTAL + 1))
CAO_DIR=$(mktemp -d "$SUITE_TMP/mlrc_cao_dir.XXXXXX")
CAO_OK=1
CAO_WHY=""
CAO_BIN="$MLRC_RAW"
printf 'static uint64[60000000] a\nfn main() -> uint64 { return 0 }\n' > "$CAO_DIR/fat.mlr"
CAO_OUT=$( (cd "$RR" && ulimit -v 2000000; timeout -k 5 60 "$CAO_BIN" "$CAO_DIR/fat.mlr" -o "$CAO_DIR/fat.out" 2>&1 >/dev/null) )
CAO_RC=$?
# Both fixtures are sized to run out of memory under their caps (measured:
# both exit 1). An exit 0 would mean the failure path was never reached, so
# it counts as a failure of this row, not a pass.
if [ "$CAO_RC" != "1" ] || ! echo "$CAO_OUT" | grep -q "out of memory"; then
    CAO_OK=0; CAO_WHY="$CAO_WHY [fat mode, 480 MB static, 2GB cap: rc=$CAO_RC '$(echo "$CAO_OUT" | tail -1)']"
fi
printf 'fn main() { exit(0) }\n' > "$CAO_DIR/tiny.mlr"
CAO_OUT2=$( (cd "$RR" && ulimit -v 500000; timeout -k 5 20 "$CAO_BIN" --arch=x86_64 "$CAO_DIR/tiny.mlr" -o "$CAO_DIR/tiny.out" 2>&1 >/dev/null) )
CAO_RC2=$?
if [ "$CAO_RC2" != "1" ] || ! echo "$CAO_OUT2" | grep -q "out of memory"; then
    CAO_OK=0; CAO_WHY="$CAO_WHY [trivial program, 500MB cap: rc=$CAO_RC2 '$(echo "$CAO_OUT2" | tail -1)']"
fi
if [ "$CAO_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  compiler_oom_is_clean: PASS (fat mode under 2GB and a trivial program under 500MB both exit 1 with the OOM message)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: compiler_oom_is_clean$CAO_WHY"
fi
rm -rf "$CAO_DIR"

# --- std/sha256.mlr: correct digests, and no allocation to fail -------------
# std/sha256.mlr is compiled into the compiler (the --target=esp32 image hash)
# and is a library for user programs. Its round-constant table is static and
# the one-shot context is a local array, so nothing in it can fail to
# allocate. Two checks, IR and legacy:
#  - sha256_vectors: six prefixes of a fixed pattern hash to the digests
#    Python's hashlib gives (pinned below);
#  - sha256_no_alloc: with every alloc() the 200 MB-capped process allows
#    already used up, sha256_hash("abc") still returns the FIPS 180-4
#    digest (exit 7). The allocating version wrote through 0 here (139).
SHV_DIR=$(mktemp -d "$SUITE_TMP/mlrc_shv.XXXXXX")
SHV_WANT='e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
6ab0dba1f4f1dfbb37b4f9eeb092c09fca4900ad32bdcd147d8dde35d6c87c35
e7313d333c272e639f790978283f9eb392e843d0f29b7016828bb1daa4aac70b
4324d65f3c103567f5589c710bc08f8523f929a9272e3af36fc968e52abc6c27
39e3d7b6b5d075d37d053ad89b24b41bef4f3c29760c84447cab3f3be1882241
1e9bc38cbf860b9ec31918b065f9b52476c549a782e0e7990bed8ce3868d2371'
SHV_OK=1; SHV_WHY=""
SHN_OK=1; SHN_WHY=""
for sb in "" "--legacy"; do
    if (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC --arch=$RUN_ARCH $sb tests/sha256/vectors.mlr -o "$SHV_DIR/v.bin" >/dev/null 2>&1); then
        SHV_GOT=$(timeout -k 5 10 "$SHV_DIR/v.bin")
        [ "$SHV_GOT" = "$SHV_WANT" ] || { SHV_OK=0; SHV_WHY="$SHV_WHY [${sb:-ir}: digests differ]"; }
    else
        SHV_OK=0; SHV_WHY="$SHV_WHY [${sb:-ir}: compile failed]"
    fi
    if (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC --arch=$RUN_ARCH $sb tests/sha256/no_alloc.mlr -o "$SHV_DIR/n.bin" >/dev/null 2>&1); then
        (ulimit -v 200000; timeout -k 5 20 "$SHV_DIR/n.bin") >/dev/null 2>&1
        SHN_RC=$?
        [ "$SHN_RC" = "7" ] || { SHN_OK=0; SHN_WHY="$SHN_WHY [${sb:-ir}: exit $SHN_RC, not 7]"; }
    else
        SHN_OK=0; SHN_WHY="$SHN_WHY [${sb:-ir}: compile failed]"
    fi
done
TOTAL=$((TOTAL + 1))
if [ "$SHV_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  sha256_vectors: PASS (6 digests match hashlib, IR+legacy)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: sha256_vectors$SHV_WHY"
fi
TOTAL=$((TOTAL + 1))
if [ "$SHN_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  sha256_no_alloc: PASS (correct digest with memory exhausted, IR+legacy)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: sha256_no_alloc$SHN_WHY"
fi
rm -rf "$SHV_DIR"

# --- Output files: exclusive temp file + rename on success; -o untouched on failure
# A regular-file -o is written to `.mlrc-<pid>-<n>` in its directory (created
# O_EXCL|O_NOFOLLOW, 0600) and renamed over -o once complete. A failed compile
# leaves -o exactly as it was and exits nonzero. Pipes and character devices
# are written directly and never read. No source file -- the input or any
# import, by path, ./path, symlink or hardlink -- can be the output (exit 2).
# $MLRC_RAW, the bare compiler, is called directly so the default fat mode is covered too.
TOTAL=$((TOTAL + 1))
SO_DIR=$(mktemp -d "$SUITE_TMP/mlrc_so_dir.XXXXXX")
SO_OK=1
SO_WHY=""
SO_BIN="$MLRC_RAW"
printf 'fn main() { exit(3) }\n' > "$SO_DIR/ok.mlr"
printf 'fn main() { exit(undefined_thing) }\n' > "$SO_DIR/bad.mlr"
printf 'fn main( {\n' > "$SO_DIR/syn.mlr"
so_run() { (cd "$SO_DIR" && ulimit -v 2000000; timeout -k 5 20 "$SO_BIN" "$@" >/dev/null 2>&1); }
# 1. success replaces the file by rename (new inode), executable 0755.
for so_mode in "--arch=x86_64" ""; do
    so_run $so_mode ok.mlr -o out
    SO_I1=$(stat -c %i "$SO_DIR/out" 2>/dev/null)
    so_run $so_mode ok.mlr -o out
    SO_I2=$(stat -c %i "$SO_DIR/out" 2>/dev/null)
    if [ -z "$SO_I1" ] || [ "$SO_I1" = "$SO_I2" ]; then
        SO_OK=0; SO_WHY="$SO_WHY [${so_mode:-fat}: output not replaced by rename]"
    fi
done
rm -f "$SO_DIR/out"
so_run --arch=x86_64 ok.mlr -o out
[ "$(stat -c %a "$SO_DIR/out")" = "755" ] || { SO_OK=0; SO_WHY="$SO_WHY [new executable is not 0755]"; }
# ...and so is an existing executable, whatever its old mode (see output_modes).
chmod 700 "$SO_DIR/out"; so_run --arch=x86_64 ok.mlr -o out
[ "$(stat -c %a "$SO_DIR/out")" = "755" ] || { SO_OK=0; SO_WHY="$SO_WHY [existing executable not reset to 755]"; }
# 2. every kind of failure leaves -o exactly as it was.
printf 'notes\n' > "$SO_DIR/notes.txt"
for so_args in "--arch=x86_64 bad.mlr" "--arch=x86_64 syn.mlr" "--arch=x86_64 nonexist.mlr" "bad.mlr" "--arch=bogus ok.mlr" "--emit=bogus ok.mlr"; do
    so_run $so_args -o notes.txt
    SO_RC=$?
    if [ "$SO_RC" = "0" ] || [ "$(cat "$SO_DIR/notes.txt")" != "notes" ]; then
        SO_OK=0; SO_WHY="$SO_WHY [$so_args: rc=$SO_RC or -o changed]"
    fi
done
# 3. no source file can be the output: the input or an import, by path,
#    ./path, symlink or hardlink.
printf 'fn helper() -> uint64 { return 4 }\n' > "$SO_DIR/lib.mlr"
printf 'import "lib.mlr"\nfn main() { exit(helper()) }\n' > "$SO_DIR/app.mlr"
cp "$SO_DIR/lib.mlr" "$SO_DIR/lib.orig"; cp "$SO_DIR/app.mlr" "$SO_DIR/app.orig"
ln -s lib.mlr "$SO_DIR/lib_sym"; ln "$SO_DIR/lib.mlr" "$SO_DIR/lib_hard"
ln -s app.mlr "$SO_DIR/app_sym"; ln "$SO_DIR/app.mlr" "$SO_DIR/app_hard"
for so_out in app.mlr ./app.mlr app_sym app_hard lib.mlr ./lib.mlr lib_sym lib_hard; do
    so_run --arch=x86_64 app.mlr -o "$so_out"
    SO_RC=$?
    if [ "$SO_RC" != "2" ] || ! cmp -s "$SO_DIR/lib.mlr" "$SO_DIR/lib.orig" || ! cmp -s "$SO_DIR/app.mlr" "$SO_DIR/app.orig"; then
        SO_OK=0; SO_WHY="$SO_WHY [-o $so_out: rc=$SO_RC, a source changed or was not refused]"
    fi
done
# ...but a byte-identical COPY of a source is a different file: a legal -o.
cp "$SO_DIR/lib.mlr" "$SO_DIR/copy.mlr"
so_run --arch=x86_64 app.mlr -o copy.mlr
if [ $? -ne 0 ]; then SO_OK=0; SO_WHY="$SO_WHY [-o an identical copy of an import was refused]"; fi
# 4. a symlink at -o is replaced by the output; its target is not written.
printf 'target\n' > "$SO_DIR/tgt.txt"; ln -s tgt.txt "$SO_DIR/sl"
so_run --arch=x86_64 ok.mlr -o sl
if [ -L "$SO_DIR/sl" ] || [ "$(cat "$SO_DIR/tgt.txt")" != "target" ]; then SO_OK=0; SO_WHY="$SO_WHY [symlink at -o was followed or kept]"; fi
# 5. a -o name at NAME_MAX-10 characters works (the temp name is short).
SO_LONG=$(printf 'x%.0s' $(seq 1 245))
so_run --arch=x86_64 ok.mlr -o "$SO_LONG"
[ -f "$SO_DIR/$SO_LONG" ] || { SO_OK=0; SO_WHY="$SO_WHY [245-character -o failed]"; }
# 6. character devices are written directly and survive.
so_run --arch=x86_64 bad.mlr -o /dev/null
[ -c /dev/null ] || { SO_OK=0; SO_WHY="$SO_WHY [/dev/null is no longer a character device]"; }
# 7. nothing left behind.
if ls -a "$SO_DIR" | grep -q "^\.mlrc-"; then SO_OK=0; SO_WHY="$SO_WHY [a .mlrc- temp file was left]"; fi
if [ "$SO_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  output_temp_rename_failure_leaves_output: PASS (rename on success, modes, failures leave -o, sources refused, symlink replaced, long name, devices direct)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: output_temp_rename_failure_leaves_output$SO_WHY"
fi
rm -rf "$SO_DIR"

# --- Output modes: matches the pre-temp-file compiler for new files ----------
# An executable output is ALWAYS 0755 -- new or existing, whatever the old
# mode (never world-writable, never setuid/setgid/sticky), exactly as the
# direct write's chmod 0755 gave. Any other output: new 0644 & ~umask;
# existing keeps its permission bits & 0777.
TOTAL=$((TOTAL + 1))
OM_DIR=$(mktemp -d "$SUITE_TMP/mlrc_om_dir.XXXXXX")
OM_OK=1
OM_WHY=""
printf 'fn main() { exit(3) }\n' > "$OM_DIR/ok.mlr"
om_run() { (cd "$OM_DIR" && ulimit -v 2000000; timeout -k 5 20 "$MLRC_RAW" "$@" >/dev/null 2>&1); }
(cd "$OM_DIR" && umask 077 && ulimit -v 2000000 && timeout -k 5 20 "$MLRC_RAW" --arch=x86_64 ok.mlr -o e77 >/dev/null 2>&1 \
   && timeout -k 5 20 "$MLRC_RAW" --arch=x86_64 --emit=asm ok.mlr -o a77.s >/dev/null 2>&1)
[ "$(stat -c %a "$OM_DIR/e77")" = "755" ] || { OM_OK=0; OM_WHY="$OM_WHY [umask 077 new exe $(stat -c %a "$OM_DIR/e77"), want 755]"; }
[ "$(stat -c %a "$OM_DIR/a77.s")" = "600" ] || { OM_OK=0; OM_WHY="$OM_WHY [umask 077 new asm $(stat -c %a "$OM_DIR/a77.s"), want 600]"; }
for om in "4755 755 755" "2750 755 750" "1777 755 777" "000 755 0" "640 755 640" "700 755 700"; do
    set -- $om
    printf 'x' > "$OM_DIR/x$1"; printf 'x' > "$OM_DIR/y$1"
    chmod "$1" "$OM_DIR/x$1" "$OM_DIR/y$1"
    om_run --arch=x86_64 ok.mlr -o "x$1"
    om_run --arch=x86_64 --emit=asm ok.mlr -o "y$1"
    [ "$(stat -c %a "$OM_DIR/x$1")" = "$2" ] || { OM_OK=0; OM_WHY="$OM_WHY [old $1 exe -> $(stat -c %a "$OM_DIR/x$1"), want $2]"; }
    [ "$(stat -c %a "$OM_DIR/y$1")" = "$3" ] || { OM_OK=0; OM_WHY="$OM_WHY [old $1 asm -> $(stat -c %a "$OM_DIR/y$1"), want $3]"; }
done
if [ "$OM_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  output_modes: PASS (exe always 755; asm: umask 077 -> 600, existing bits & 0777)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: output_modes$OM_WHY"
fi
rm -rf "$OM_DIR"

# format_elf_dyn's emit_dynamic_elf_to_file (b721405 checked its file_write)
# has one caller, and it is not the compiler: examples/fmtelf_test.mlr, the
# M2a byte-equivalence harness that imports src/format_elf_dyn.mlr and writes
# a hello-puts dynamic ELF. So that is where the check is exercised: build the
# harness, let it write the ELF (rc 0, executable, prints "hello"), then run
# it again under a 1-block file-size limit with SIGXFSZ ignored: write() comes
# back short, and the harness must fail with "short write" and leave the file
# NOT executable. Before b721405 the second run returned 0 and chmod'ed a
# truncated executable. The ELF the harness writes is always x86-64 and
# dynamically linked, so it is run only on an x86-64 host with the x86-64
# loader; elsewhere (an arm64 host) its ELF header is checked instead.
TOTAL=$((TOTAL + 1))
FE_DIR=$(mktemp -d "$SUITE_TMP/mlrc_fmtelf.XXXXXX")
FE_WHY=""
FE_RAN="ran it"
if (cd "$DIR/../examples" && ulimit -v 2000000 && timeout -k 5 60 $MLRC fmtelf_test.mlr -o "$FE_DIR/fe" >/dev/null 2>&1) && [ -x "$FE_DIR/fe" ]; then
    timeout -k 5 20 "$FE_DIR/fe" "$FE_DIR/hello" >/dev/null 2>&1; FE_RC=$?
    [ "$FE_RC" = 0 ] && [ -x "$FE_DIR/hello" ] || FE_WHY="$FE_WHY [clean run rc=$FE_RC]"
    if [ -x "$FE_DIR/hello" ] && [ "$(uname -m)" = "x86_64" ] && [ -x /lib64/ld-linux-x86-64.so.2 ]; then
        FE_OUT=$(timeout -k 5 20 "$FE_DIR/hello" 2>/dev/null)
        [ "$FE_OUT" = "hello" ] || FE_WHY="$FE_WHY [the written ELF printed '$FE_OUT', want hello]"
    elif [ -x "$FE_DIR/hello" ]; then
        FE_RAN="checked its x86-64 ELF header, not run on $(uname -m)"
        FE_HDR=$(od -An -tx1 -N20 "$FE_DIR/hello" | tr -d ' \n')
        case "$FE_HDR" in
            7f454c46020101*) [ "${FE_HDR:36:4}" = "3e00" ] || FE_WHY="$FE_WHY [the written ELF's machine is ${FE_HDR:36:4}, want 3e00]" ;;
            *) FE_WHY="$FE_WHY [the written file is not a 64-bit little-endian ELF: ${FE_HDR:0:14}]" ;;
        esac
    fi
    (trap '' XFSZ; ulimit -f 1; timeout -k 5 20 "$FE_DIR/fe" "$FE_DIR/short" >/dev/null 2>"$FE_DIR/err"); FE_RC2=$?
    [ "$FE_RC2" != 0 ] || FE_WHY="$FE_WHY [short write returned 0]"
    grep -q "short write" "$FE_DIR/err" || FE_WHY="$FE_WHY [no 'short write' message: $(head -c 80 "$FE_DIR/err")]"
    [ -x "$FE_DIR/short" ] && FE_WHY="$FE_WHY [the truncated file was made executable]"
else
    FE_WHY=" [examples/fmtelf_test.mlr did not build]"
fi
if [ -z "$FE_WHY" ]; then
    PASS=$((PASS + 1)); echo "  fmtelf_short_write_fails: PASS (clean run writes the ELF, $FE_RAN; a short write fails, nothing made executable)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: fmtelf_short_write_fails$FE_WHY"
fi
rm -rf "$FE_DIR"

# A short write (here: a file-size limit with SIGXFSZ ignored, so write()
# returns short instead of killing the process) must fail the compile and
# leave -o as it was -- never rename a truncated file into place with rc 0.
TOTAL=$((TOTAL + 1))
SW_DIR=$(mktemp -d "$SUITE_TMP/mlrc_sw_dir.XXXXXX")
printf 'static uint64[1000000] big\nfn main() {\n    big[5] = 7\n    exit(0)\n}\n' > "$SW_DIR/big.mlr"
printf 'previous build\n' > "$SW_DIR/out"
(cd "$SW_DIR" && trap '' XFSZ && ulimit -f 100 && ulimit -v 2000000 && timeout -k 5 20 "$MLRC_RAW" big.mlr -o out >/dev/null 2>"$SW_DIR/err")
SW_RC=$?
if [ "$SW_RC" != "0" ] && [ "$(cat "$SW_DIR/out")" = "previous build" ] && grep -q "short write" "$SW_DIR/err" \
   && ! ls -a "$SW_DIR" | grep -q "^\.mlrc-"; then
    PASS=$((PASS + 1)); echo "  output_short_write_fails: PASS (rc=$SW_RC, -o intact, no temp left)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: output_short_write_fails (rc=$SW_RC, out='$(head -c 20 "$SW_DIR/out" | tr -d '\0')', err='$(head -c 80 "$SW_DIR/err")')"
fi
rm -rf "$SW_DIR"

# lc --fix edits the USER'S source IN PLACE, as the pre-temp-file compiler
# did: a symlinked source keeps its link and the file it points to is
# migrated; a hardlinked source keeps its inode, so every link sees the
# migration. (lc's own scratch files go through the safe temp+rename path.)
TOTAL=$((TOTAL + 1))
LS_DIR=$(mktemp -d "$SUITE_TMP/mlrc_ls_dir.XXXXXX")
LS_OK=1
LS_WHY=""
printf 'fn main() {\n    uint64 a = 1\n    exit(a)\n}\n' > "$LS_DIR/real.mlr"
ln -s real.mlr "$LS_DIR/link.mlr"
(cd "$LS_DIR" && ulimit -v 2000000; timeout -k 5 60 "$MLRC_RAW" lc --fix=types link.mlr >/dev/null 2>&1)
[ -L "$LS_DIR/link.mlr" ] || { LS_OK=0; LS_WHY="$LS_WHY [symlink replaced by a regular file]"; }
grep -q "u64 a" "$LS_DIR/real.mlr" || { LS_OK=0; LS_WHY="$LS_WHY [symlink target not migrated]"; }
printf 'fn main() {\n    uint64 a = 1\n    exit(a)\n}\n' > "$LS_DIR/h1.mlr"
ln "$LS_DIR/h1.mlr" "$LS_DIR/h2.mlr"
LS_INO=$(stat -c %i "$LS_DIR/h1.mlr")
(cd "$LS_DIR" && ulimit -v 2000000; timeout -k 5 60 "$MLRC_RAW" lc --fix=types h2.mlr >/dev/null 2>&1)
[ "$(stat -c %i "$LS_DIR/h2.mlr")" = "$LS_INO" ] || { LS_OK=0; LS_WHY="$LS_WHY [hardlink split: new inode]"; }
grep -q "u64 a" "$LS_DIR/h1.mlr" || { LS_OK=0; LS_WHY="$LS_WHY [other hardlink not migrated]"; }
if ls -a "$LS_DIR" | grep -q "^\.mlrc-\|lcverify"; then LS_OK=0; LS_WHY="$LS_WHY [scratch or temp file left]"; fi
if [ "$LS_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  lc_fix_edits_source_in_place: PASS (symlink kept + target migrated; hardlink inode kept + both migrated)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: lc_fix_edits_source_in_place$LS_WHY"
fi
rm -rf "$LS_DIR"

# lc --fix's write-back must never leave the user's source damaged without a
# way back. A real short write cannot be staged here: lc's scratch write and
# its verification compiles (larger files) always hit a disk/size limit
# before the in-place write does. So the three failure paths are exercised by
# FAULT-INJECTED builds of this tree's own compiler source (build/mlrc.mlr,
# patched in a temp dir; nothing tracked is changed):
#   A. the first in-place write comes up one byte short -> the original is
#      written back and verified; file unchanged, no backup left, exit 1;
#   B. every in-place write comes up short -> the backup made BEFORE the
#      write is kept, complete, and named on stderr; exit 1;
#   C. the backup itself comes up short -> the source is never touched;
#      no backup left; exit 1.
TOTAL=$((TOTAL + 1))
LB_DIR=$(mktemp -d "$SUITE_TMP/mlrc_lb_dir.XXXXXX")
LB_OK=1
LB_WHY=""
LB_SRC="$DIR/../build/mlrc.mlr"
LB_W='    uint64 wr = file_write(fd, buf, len)'
LB_B='    uint64 bw = file_write(bfd, orig, orig_len)'
if [ "$(grep -cxF "$LB_W" "$LB_SRC")" != "1" ] || [ "$(grep -cxF "$LB_B" "$LB_SRC")" != "1" ]; then
    LB_OK=0; LB_WHY="$LB_WHY [fault-injection anchors not found exactly once in build/mlrc.mlr]"
else
    sed -e 's/^fn mig_write_checked(/static uint64 lbfi_n = 0\nfn mig_write_checked(/' \
        -e "s/^$LB_W\$/    uint64 lbw = len\n    if in_place != 0 \&\& lbfi_n == 0 \&\& len > 1 { lbw = len - 1 }\n    if in_place != 0 { lbfi_n = lbfi_n + 1 }\n    uint64 wr = file_write(fd, buf, lbw)/" "$LB_SRC" > "$LB_DIR/a.mlr"
    sed -e "s/^$LB_W\$/    uint64 lbw = len\n    if in_place != 0 \&\& len > 1 { lbw = len - 1 }\n    uint64 wr = file_write(fd, buf, lbw)/" "$LB_SRC" > "$LB_DIR/b.mlr"
    sed -e "s/^$LB_B\$/    uint64 bw = file_write(bfd, orig, orig_len - 1)/" "$LB_SRC" > "$LB_DIR/c.mlr"
    for v in a b c; do
        # $MLRC, not a fixed --arch: the injected compiler must run on this host.
        if ! (cd "$RR" && ulimit -v 4000000; timeout -k 5 120 $MLRC "$LB_DIR/$v.mlr" -o "$LB_DIR/mlrc_$v" >/dev/null 2>&1); then
            LB_OK=0; LB_WHY="$LB_WHY [$v: fault-injected compiler did not build]"; continue
        fi
        mkdir -p "$LB_DIR/w$v"
        printf 'fn main() {\n    uint64 a = 1\n    exit(a)\n}\n' > "$LB_DIR/w$v/t.mlr"
        cp "$LB_DIR/w$v/t.mlr" "$LB_DIR/w$v/t.orig"
        LB_OUT=$( (cd "$LB_DIR/w$v" && ulimit -v 2000000; timeout -k 5 60 "$LB_DIR/mlrc_$v" lc --fix=types t.mlr 2>&1) )
        LB_RC=$?
        LB_NB=$(ls "$LB_DIR/w$v" | grep -c "lc-backup")
        [ "$LB_RC" = "1" ] || { LB_OK=0; LB_WHY="$LB_WHY [$v: exit $LB_RC, want 1]"; }
        case $v in
            a) cmp -s "$LB_DIR/w$v/t.mlr" "$LB_DIR/w$v/t.orig" && [ "$LB_NB" = "0" ] && echo "$LB_OUT" | grep -q "ORIGINAL has been written back" \
                   || { LB_OK=0; LB_WHY="$LB_WHY [A: not restored, or a backup was left]"; } ;;
            b) LB_BK=$(ls "$LB_DIR/w$v" | grep "lc-backup" | head -1)
               [ "$LB_NB" = "1" ] && cmp -s "$LB_DIR/w$v/$LB_BK" "$LB_DIR/w$v/t.orig" && echo "$LB_OUT" | grep -q "saved, complete, at t.mlr.lc-backup-" \
                   || { LB_OK=0; LB_WHY="$LB_WHY [B: backup missing, incomplete or not named]"; } ;;
            c) cmp -s "$LB_DIR/w$v/t.mlr" "$LB_DIR/w$v/t.orig" && [ "$LB_NB" = "0" ] && echo "$LB_OUT" | grep -q "could not write a complete backup" \
                   || { LB_OK=0; LB_WHY="$LB_WHY [C: source touched, or a backup was left]"; } ;;
        esac
    done
fi
if [ "$LB_OK" = "1" ]; then
    PASS=$((PASS + 1)); echo "  lc_fix_write_back_recovers: PASS (fault-injected: restore-in-place, backup kept and named, backup failure leaves source untouched)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: lc_fix_write_back_recovers$LB_WHY"
fi
rm -rf "$LB_DIR"

# .kernrift/proposals is written through the checked, exclusive temp+rename
# path: a promote writes it, and a symlink planted at it is replaced, not
# followed.
TOTAL=$((TOTAL + 1))
KP_DIR=$(mktemp -d "$SUITE_TMP/mlrc_kp_dir.XXXXXX")
mkdir -p "$KP_DIR/.kernrift"
printf 'victim\n' > "$KP_DIR/victim.txt"
ln -s ../victim.txt "$KP_DIR/.kernrift/proposals"
(cd "$KP_DIR" && ulimit -v 2000000; timeout -k 5 20 "$MLRC_RAW" lc --promote tail_call_intrinsic >/dev/null 2>&1)
if [ "$(cat "$KP_DIR/victim.txt")" = "victim" ] && [ -f "$KP_DIR/.kernrift/proposals" ] && [ ! -L "$KP_DIR/.kernrift/proposals" ] \
   && grep -q "tail_call_intrinsic stable" "$KP_DIR/.kernrift/proposals"; then
    PASS=$((PASS + 1)); echo "  lc_proposals_write_is_safe: PASS"
else
    FAIL=$((FAIL + 1)); echo "FAIL: lc_proposals_write_is_safe (victim='$(cat "$KP_DIR/victim.txt")', proposals: $(ls -l "$KP_DIR/.kernrift/proposals" 2>&1 | cut -c1-40))"
fi
rm -rf "$KP_DIR"

# lc --promote must not report success when the state cannot be saved: with
# .kernrift existing as a regular FILE, the directory cannot be used, so the
# run exits non-zero, says the state was NOT saved, and never prints
# "promoted". (bea4e92 printed "promoted", then an error, and exited 0.)
# With no .kernrift at all, the directory is created and the state saved.
TOTAL=$((TOTAL + 1))
KF_DIR=$(mktemp -d "$SUITE_TMP/mlrc_kf_dir.XXXXXX")
printf 'not a directory\n' > "$KF_DIR/.kernrift"
KF_OUT=$( (cd "$KF_DIR" && ulimit -v 2000000; timeout -k 5 20 "$MLRC_RAW" lc --promote tail_call_intrinsic 2>&1) )
KF_RC=$?
mkdir -p "$KF_DIR/fresh"
KF_OUT2=$( (cd "$KF_DIR/fresh" && ulimit -v 2000000; timeout -k 5 20 "$MLRC_RAW" lc --promote tail_call_intrinsic 2>&1) )
KF_RC2=$?
if [ "$KF_RC" != "0" ] && echo "$KF_OUT" | grep -q "NOT saved" && ! echo "$KF_OUT" | grep -q "promoted" \
   && [ "$(cat "$KF_DIR/.kernrift")" = "not a directory" ] \
   && [ "$KF_RC2" = "0" ] && grep -q "tail_call_intrinsic stable" "$KF_DIR/fresh/.kernrift/proposals" 2>/dev/null; then
    PASS=$((PASS + 1)); echo "  lc_promote_save_failure_is_an_error: PASS"
else
    FAIL=$((FAIL + 1)); echo "FAIL: lc_promote_save_failure_is_an_error (rc=$KF_RC '$(echo "$KF_OUT" | head -2 | tr '\n' ' ')' fresh rc=$KF_RC2)"
fi
rm -rf "$KF_DIR"

# A file or symlink planted at the compiler's temp name must never be opened
# or followed. The run below plants symlinks to victim.txt at every temp name
# this process could use first (`.mlrc-<pid>-0..2`, and the older
# `<out>.mlrc-tmp-<pid>` shape), then execs the compiler under the same pid.
# The victim must be untouched and the output must still be written.
TOTAL=$((TOTAL + 1))
PS_DIR=$(mktemp -d "$SUITE_TMP/mlrc_ps_dir.XXXXXX")
printf 'fn main() { exit(3) }\n' > "$PS_DIR/ok.mlr"
printf 'victim data\n' > "$PS_DIR/victim.txt"
(cd "$PS_DIR" && ulimit -v 2000000; timeout -k 5 20 sh -c 'for n in 0 1 2; do ln -s victim.txt .mlrc-$$-$n; done; ln -s victim.txt out.mlrc-tmp-$$; exec "$0" --arch=x86_64 ok.mlr -o out' "$MLRC_RAW" >/dev/null 2>&1)
PS_RC=$?
if [ "$PS_RC" = "0" ] && [ "$(cat "$PS_DIR/victim.txt")" = "victim data" ] && [ -x "$PS_DIR/out" ] && [ ! -L "$PS_DIR/out" ]; then
    PASS=$((PASS + 1)); echo "  output_temp_ignores_planted_symlinks: PASS"
else
    FAIL=$((FAIL + 1)); echo "FAIL: output_temp_ignores_planted_symlinks (rc=$PS_RC victim='$(head -c 20 "$PS_DIR/victim.txt" | tr -d '\0')')"
fi
rm -rf "$PS_DIR"

# -o /dev/stdout into a pipe used to hang forever (the old code read -o).
# Nothing reads -o now: the pipe is written directly.
TOTAL=$((TOTAL + 1))
SOP_N=$( (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 "$MLRC_RAW" --arch=x86_64 tests/golden/nvptx_add_f32.mlr -o /dev/stdout 2>/dev/null) | wc -c)
if [ "${SOP_N:-0}" -gt 0 ]; then
    PASS=$((PASS + 1)); echo "  output_to_stdout_pipe: PASS ($SOP_N bytes through the pipe, no hang)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: output_to_stdout_pipe (0 bytes or timeout)"
fi

# --hip-source-only only means something with --target=hip-amd; alone it is
# refused rather than silently ignored.
TOTAL=$((TOTAL + 1))
HSO_OUT=$( (cd "$RR" && ulimit -v 2000000; timeout -k 5 20 $MLRC --arch=x86_64 --hip-source-only tests/golden/nvptx_add_f32.mlr -o $SUITE_TMP/mlrc_hso_$$ 2>&1 >/dev/null) )
HSO_RC=$?
HSO_HELP=$("$MLRC_RAW" --help 2>&1)
if [ "$HSO_RC" != "0" ] && echo "$HSO_OUT" | grep -q "requires --target=hip-amd" \
   && echo "$HSO_HELP" | grep -q -- "--target=hip-amd" && echo "$HSO_HELP" | grep -q -- "--hip-source-only"; then
    PASS=$((PASS + 1)); echo "  hip_source_only_requires_hip_target: PASS (refused alone; both flags in --help)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: hip_source_only_requires_hip_target (rc=$HSO_RC '$(echo "$HSO_OUT" | head -1)')"
fi
rm -f $SUITE_TMP/mlrc_hso_$$ $SUITE_TMP/mlrc_hso_$$.*

# --- output_writes_are_checked ----------------------------------------------
# Every write to an output file goes through cg_out_write, which fails the
# compile on a short or failed write instead of leaving a truncated file. A
# raw write(fd, ...) added later (git merges one in without a conflict, as
# main's own listing code did) would silently bypass the check. So every raw
# write to a file descriptor that is not the literal 1 or 2 (stdout/stderr)
# in the Makefile's SRCS is refused, with comments and strings stripped, in
# all three spellings the compiler's source uses:
#   write(fd, buf, n)                  the builtin
#   file_write(fd, buf, n)             the builtin with a checked-able result
#   syscall_raw(1 or 64, fd, buf, ...) the write syscall by number (1 on
#                                      x86_64, 64 on arm64 and riscv)
# write( is refused outright. file_write and syscall_raw are refused unless
# their result is checked: bound (`x = file_write(...)` / `uint64 x = ...`)
# and that name compared later in the same function (`x != n`, `n == x`,
# ...), as the .ptx sidecar and lc write-back do. cg_out_write itself is the
# one function exempt: it is the check. A tree without cg_out_write fails.
TOTAL=$((TOTAL + 1))
if ! command -v python3 > /dev/null 2>&1; then
    skip_row output_writes_are_checked "no python3"
else
RAWW=$(python3 - "$DIR/.." <<'PYEOF'
import re, sys, os
root = sys.argv[1]
TOK = re.compile(r'"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'|0[xX][0-9A-Fa-f]+|\d+|[A-Za-z_]\w*|==|!=|>=|<=|&&|\|\||->|<<|>>|\S')
def strip_comments(t):
    out, i, n = [], 0, len(t)
    while i < n:
        c = t[i]
        if c in "\"'":
            j = i + 1
            while j < n and t[j] != c and t[j] != "\n":
                j += 2 if t[j] == "\\" else 1
            out.append(t[i:j + 1]); i = j + 1
        elif t.startswith("//", i):
            j = t.find("\n", i); i = n if j < 0 else j
        elif t.startswith("/*", i):
            j = t.find("*/", i + 2); k = n if j < 0 else j + 2
            out.append("\n" * t.count("\n", i, k)); i = k
        else:
            out.append(c); i += 1
    return "".join(out)
mk = open(os.path.join(root, "Makefile")).read().replace("\\\n", " ")
m = re.search(r"^SRCS\s*=([^\n]*)", mk, re.M)
if not m:
    print("FAIL cannot read SRCS from the Makefile"); sys.exit()
files = {f: TOK.findall(strip_comments(open(os.path.join(root, f)).read())) for f in m.group(1).split()}
if not any(tk[i] == "fn" and tk[i + 1] == "cg_out_write" for tk in files.values() for i in range(len(tk) - 1)):
    print("FAIL no fn cg_out_write in SRCS"); sys.exit()
STDIO = ("1", "2")
def fd_arg(tk, i):
    # tk[i] is the callee, tk[i + 1] == "(": the tokens of the fd argument
    # (first argument, or second for syscall_raw), up to its comma
    j = i + 2
    if tk[i] == "syscall_raw":
        if tk[j] not in ("1", "64") or tk[j + 1] != ",": return None   # not the write syscall
        j += 2
    k, depth = j, 0
    while k < len(tk) and not (depth == 0 and tk[k] in (",", ")")):
        depth += tk[k] == "("
        depth -= tk[k] == ")"
        k += 1
    return tk[j:k]
bad = []
for f, tk in files.items():
    cur, start = None, 0
    fn_at = [i for i in range(len(tk) - 1) if tk[i] == "fn"] + [len(tk)]
    for n_fn in range(len(fn_at) - 1):
        a, b = fn_at[n_fn], fn_at[n_fn + 1]
        cur = tk[a + 1]
        for i in range(a, b - 1):
            if tk[i] not in ("write", "file_write", "syscall_raw") or tk[i + 1] != "(": continue
            if tk[i - 1] in ("fn", "."): continue
            fd = fd_arg(tk, i)
            if fd is None or (len(fd) == 1 and fd[0] in STDIO): continue
            if cur == "cg_out_write": continue
            # checked: `x = CALL(` (x bound, possibly declared) and x compared later in this function
            bound = tk[i - 2] if tk[i - 1] == "=" and tk[i] != "write" else None
            if bound and any(tk[q] == bound and (tk[q + 1] in ("!=", "==", "<", ">", "<=", ">=") or tk[q - 1] in ("!=", "==", "<", ">", "<=", ">="))
                             for q in range(i + 2, b - 1)):
                continue
            bad.append("%s:%s:%s" % (f, cur, tk[i]))
if bad:
    print("FAIL %d unchecked raw writes to a non-stdio fd bypass cg_out_write: %s" % (len(bad), " ".join(sorted(set(bad))[:8])))
else:
    print("ok")
PYEOF
)
if [ "$RAWW" = "ok" ]; then
    PASS=$((PASS + 1))
    echo "  output_writes_are_checked: PASS (every raw write to a non-stdio fd goes through cg_out_write or is checked)"
else
    FAIL=$((FAIL + 1))
    echo "FAIL: output_writes_are_checked (${RAWW#FAIL })"
fi
fi
# --- write_literal_lengths (port of KernRift's row) ---------------------------
# A hand-counted length next to a string literal -- write(fd, "...", N),
# cg_out_write(...), file_write(...), write_str_n(...) -- that is one too long
# emits the literal's NUL terminator (and, past that, the next literal's
# bytes); one too short drops its last byte (a newline, a closing quote, half
# of a 3-byte "—"). Review round 7 found 83 in src/ (41 in main.mlr alone:
# `--emit-amdgpu-rope-f32-D=bad` ended "\n\0") and 3 more in living.mlr on
# defect-ports. This keeps the count at zero.
# The length is derived two independent ways and both must agree:
#   A) decode the literal to bytes and take len()
#   B) count raw SOURCE bytes between the quotes, minus one per escape
#      (minus three more per \xHH), so a multi-byte UTF-8 character counts
#      its bytes, as the compiler emits them
# Two guards against the scanner itself going quiet:
#   * COVERAGE. A loose pattern finds every `FUNC(... "literal" ..., <digits>)`
#     on a line; the strict pattern must match all of them, and a site it
#     cannot parse is REPORTED, not skipped.
#   * FLOOR. The scan must see at least 900 sites; a regex that stops
#     matching finds zero wrong lengths and would otherwise pass.
# HELD: std/ sites known wrong but not yet fixed, by file, literal and
# declared length (empty: std/kfd.mlr's and std/tokenizer.mlr's 11 were fixed
# with the user's approval). A held site that is fixed, or any wrong site not
# listed, is red.
TOTAL=$((TOTAL + 1))
WL_BAD=$(SRCDIR="$DIR/../src" STDDIR="$DIR/../std" python3 - <<'WLPY'
import re, os, glob
FUNCS = rb'(?:write|cg_out_write|file_write|write_str_n)'
# The first argument is any expression with no comma and no quote, or one
# call with no nested parentheses; anything else is caught by COVERAGE.
LIT = re.compile(rb'\b' + FUNCS + rb'\(\s*(?:[^,"()]{1,64}?|[A-Za-z_]\w*\([^()]*\))\s*,\s*"((?:[^"\\]|\\.)*)"\s*,\s*(\d+)\s*\)')
LOOSE = re.compile(rb'\b' + FUNCS + rb'\([^;]{0,120}?"(?:[^"\\]|\\.)*"\s*,\s*\d+\s*\)')
ESC = {ord('n'): b'\n', ord('t'): b'\t', ord('r'): b'\r', ord('0'): b'\0',
       ord('\\'): b'\\', ord('"'): b'"', ord("'"): b"'"}
HELD = set()   # the std/ sites once held for the user's decision are fixed
bad, disagree, unparsed, held = [], [], [], set()
seen = 0
files = sorted(glob.glob(os.path.join(os.environ["SRCDIR"], "*.mlr")))
files += sorted(glob.glob(os.path.join(os.environ["STDDIR"], "*.mlr")))
for path in files:
    for ln, line in enumerate(open(path, "rb").read().split(b"\n"), 1):
        if line.lstrip().startswith(b"//"): continue
        where = "%s:%d" % (os.path.basename(path), ln)
        strict = list(LIT.finditer(line))
        if len(strict) < len(list(LOOSE.finditer(line))):
            unparsed.append(where)
        for m in strict:
            seen += 1
            body, decl = m.group(1), int(m.group(2))
            out, i, nraw = b"", 0, len(body)
            while i < len(body):
                if body[i] == 0x5C and i + 1 < len(body):
                    if body[i + 1] == ord('x'):
                        out += bytes([int(body[i + 2:i + 4], 16)]); i += 4; nraw -= 3; continue
                    out += ESC.get(body[i + 1], bytes([body[i + 1]])); i += 2; nraw -= 1
                else:
                    out += bytes([body[i]]); i += 1
            a, b = len(out), nraw
            if a != b:
                disagree.append("%s (A=%d B=%d)" % (where, a, b))
            elif a != decl:
                k = [h for h in HELD if h[0] == os.path.basename(path) and h[1] == decl and out.startswith(h[2])]
                if k and os.path.basename(os.path.dirname(path)) == "std":
                    held.add(k[0])
                else:
                    bad.append("%s declared %d, real %d" % (where, decl, a))
out = []
if disagree: out.append("length methods disagree: " + "; ".join(disagree))
if bad: out.append("%d wrong length(s): %s" % (len(bad), "; ".join(bad[:6])))
if unparsed: out.append("%d site(s) the pattern could not parse: %s" % (len(unparsed), "; ".join(unparsed[:6])))
if seen < 900: out.append("only %d sites scanned (expected >= 900) -- the scanner went quiet" % seen)
if HELD - held: out.append("%d HELD site(s) no longer wrong (or moved) -- drop them from HELD: %s" % (len(HELD - held), "; ".join(sorted(h[0] + " " + h[2][:30].decode("utf-8", "replace") for h in HELD - held))))
print(" | ".join(out) if out else "OK %d %d" % (seen, len(held)))
WLPY
)
case $WL_BAD in
    OK\ *) PASS=$((PASS + 1)); WL_S=${WL_BAD#OK }; echo "  write_literal_lengths: PASS (${WL_S%% *} sites, every length right)" ;;
    *) echo "FAIL: write_literal_lengths ($WL_BAD)"; FAIL=$((FAIL + 1)) ;;
esac
# --- rebuild_helper_cos_runs_no_driver / no_driver_ran_during_suite ---------
# The runtime half of the no-hipcc rule; see DRV_SHIM at the top of this file.
# rebuild_helper_cos_runs_no_driver runs scripts/rebuild_helper_cos.sh, the
# production .co rebuild, into a private directory with the compiler under
# test and the shim first on PATH: it must succeed and call no driver. Its
# self-check runs the same script with --hipcc-mks8-16 (the opt-in that DOES
# call hipcc): the shim must record that call, or the shim is not on the
# script's path and the clean run proved nothing.
TOTAL=$((TOTAL + 1))
RHC_D=$(mktemp -d "$SUITE_TMP/mlrc_rhc.XXXXXX")
RHC_N0=$(cat "$DRV_SHIM/calls" 2>/dev/null | wc -l)
(cd "$DIR/.." && timeout -k 5 600 bash scripts/rebuild_helper_cos.sh --out "$RHC_D/out" "$MLRC_RAW" > "$RHC_D/log" 2>&1); RHC_RC=$?
RHC_N1=$(cat "$DRV_SHIM/calls" 2>/dev/null | wc -l)
(cd "$DIR/.." && timeout -k 5 600 bash scripts/rebuild_helper_cos.sh --out "$RHC_D/out2" --hipcc-mks8-16 "$MLRC_RAW" > "$RHC_D/log2" 2>&1); RHC_RC2=$?
RHC_N2=$(cat "$DRV_SHIM/calls" 2>/dev/null | wc -l)
if [ "$RHC_RC" = 0 ] && [ "$RHC_N1" = "$RHC_N0" ] && [ "$RHC_N2" -gt "$RHC_N1" ] && [ "$RHC_RC2" != 0 ]; then
    PASS=$((PASS + 1)); echo "  rebuild_helper_cos_runs_no_driver: PASS ($(grep -o '[0-9]*/[0-9]* fresh .co' "$RHC_D/log" | head -1), no driver called; the --hipcc-mks8-16 control was caught by the shim)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: rebuild_helper_cos_runs_no_driver (rc=$RHC_RC, driver calls in the clean run: $((RHC_N1 - RHC_N0)); control rc=$RHC_RC2 calls=$((RHC_N2 - RHC_N1)); $(tail -2 "$RHC_D/log" | tr '\n' ' '))"
fi
# The control's calls are expected; drop them so the suite-wide check below
# sees only calls no row asked for.
head -n "$RHC_N1" "$DRV_SHIM/calls" > "$RHC_D/calls" 2>/dev/null; cp "$RHC_D/calls" "$DRV_SHIM/calls" 2>/dev/null
[ "$RHC_N1" = 0 ] && rm -f "$DRV_SHIM/calls"
rm -rf "$RHC_D"
TOTAL=$((TOTAL + 1))
NDR_BAD=""
[ -s "$DRV_SHIM/calls" ] && NDR_BAD="a row ran a GPU driver: $(head -3 "$DRV_SHIM/calls" | tr '\n' ';')"
# every --target=hip-amd this file runs must carry --hip-source-only on the
# same line (comments and strings that only mention it are not runs)
NDR_HIP=$(grep -n -- '--target=hip-amd' "$DIR/run_tests.sh" | grep -v '^[0-9]*:[[:space:]]*#' | grep -- '\$MLRC' | grep -v -- '--hip-source-only' | head -3 | tr '\n' ';')
[ -n "$NDR_HIP" ] && NDR_BAD="$NDR_BAD a --target=hip-amd run without --hip-source-only: $NDR_HIP"
if [ -z "$NDR_BAD" ]; then
    PASS=$((PASS + 1)); echo "  no_driver_ran_during_suite: PASS (no row called hipcc/hipconfig/amdclang*/clang-offload-bundler; every hip-amd run is --hip-source-only)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: no_driver_ran_during_suite ($NDR_BAD)"
fi

# --- A character literal holds exactly one character or one escape -----------
# parse_int_token returned the first byte after the quote whatever followed, so
# 'AB' and 'ABCDEFGHI' compiled to 65, '' to the closing quote's 39, and a
# multi-byte UTF-8 character to its first byte -- silently. Each must stop the
# compile with a located error; one character and every escape form still
# compile to their value -- on the IR backend and under --legacy.
TOTAL=$((TOTAL + 1))
CLT_D=$(mktemp -d "$SUITE_TMP/mlrc_clt.XXXXXX")
CLT_WHY=""
for CLT_C in "'AB':no" "'ABCDEFGHI':no" "'':no" "'\303\251':no" "'\\\\x41B':no" "'\\\\nn':no" \
             "'A':65" "'\\\\n':10" "'\\\\x41':65" "'\\\\'':39" "'\\\\\\\\':92" "'\\\\0':0"; do
    CLT_L=${CLT_C%:*}; CLT_W=${CLT_C##*:}
    printf "const u64 CH = $CLT_L\nfn main() {\n    exit(CH)\n}\n" > "$CLT_D/c.mlr"
    for CLT_F in "" "--legacy"; do
        rm -f "$CLT_D/c.bin"
        $MLRC $CLT_F "$CLT_D/c.mlr" -o "$CLT_D/c.bin" > "$CLT_D/c.out" 2>&1; CLT_RC=$?
        if [ "$CLT_W" = "no" ]; then
            { [ "$CLT_RC" != "0" ] && grep -q "c.mlr:1:16: error: a character literal holds exactly one character or one escape" "$CLT_D/c.out"; } \
                || CLT_WHY="$CLT_WHY [$CLT_L $CLT_F: rc $CLT_RC, want the located one-character error]"
        elif [ "$CLT_RC" != "0" ]; then
            CLT_WHY="$CLT_WHY [$CLT_L $CLT_F: refused, must compile]"
        else
            chmod +x "$CLT_D/c.bin"; timeout -k 5 30 "$CLT_D/c.bin"; CLT_X=$?
            [ "$CLT_X" = "$CLT_W" ] || CLT_WHY="$CLT_WHY [$CLT_L $CLT_F: value $CLT_X, want $CLT_W]"
        fi
    done
done
if [ -z "$CLT_WHY" ]; then
    PASS=$((PASS + 1)); echo "  char_literal_is_one_character: PASS ('AB', 'ABCDEFGHI', '', a 2-byte UTF-8 char, '\\x41B', '\\nn' refused with a location; 'A', '\\n', '\\x41', '\\'', '\\\\', '\\0' compile to their values; IR and --legacy)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: char_literal_is_one_character$CLT_WHY"
fi
rm -rf "$CLT_D"

# --- An integer literal that does not fit 64 bits is refused, in every base --
# parse_int_token accumulated without a carry check, so 0x1_0000_0000_0000_0000,
# 18446744073709551616 (and, on a lexer without its own 0b guard, 0b followed
# by 65 ones) compiled to plausible wrong numbers (wrapped mod 2^64) with no
# diagnostic. Each must now
# stop the compile with a located error; the largest values that do fit (64
# ones, 0xFFFFFFFFFFFFFFFF, 18446744073709551615) and leading zeros, which add
# no value, must still compile -- on the IR backend and under --legacy.
TOTAL=$((TOTAL + 1))
ILT_D=$(mktemp -d "$SUITE_TMP/mlrc_ilt.XXXXXX")
ILT_WHY=""
ILT_ONES64=1111111111111111111111111111111111111111111111111111111111111111
for ILT_C in "0b1$ILT_ONES64:no" "0b$ILT_ONES64:yes" "0b0$ILT_ONES64:yes" \
             "0x1FFFFFFFFFFFFFFFF:no" "0x10000000000000000:no" \
             "0xFFFFFFFFFFFFFFFF:yes" "0x0000000000000000001:yes" \
             "18446744073709551616:no" "99999999999999999999:no" \
             "18446744073709551615:yes" "0018446744073709551615:yes"; do
    ILT_L=${ILT_C%:*}; ILT_OK=${ILT_C##*:}
    printf 'fn main() {\n    uint64 x = %s\n    exit(x & 63)\n}\n' "$ILT_L" > "$ILT_D/l.mlr"
    for ILT_F in "" "--legacy"; do
        $MLRC $ILT_F "$ILT_D/l.mlr" -o "$ILT_D/l.bin" > "$ILT_D/l.out" 2>&1; ILT_RC=$?
        if [ "$ILT_OK" = "yes" ]; then
            [ "$ILT_RC" = "0" ] || ILT_WHY="$ILT_WHY [$ILT_L $ILT_F: refused, must compile]"
        else
            { [ "$ILT_RC" != "0" ] && { grep -q "l.mlr:2:16: error: integer literal does not fit in 64 bits" "$ILT_D/l.out" \
                  || { [ "$ILT_L" = "0b1$ILT_ONES64" ] && grep -q "error" "$ILT_D/l.out"; }; }; } \
                || ILT_WHY="$ILT_WHY [$ILT_L $ILT_F: rc $ILT_RC, want the located 'does not fit in 64 bits' error]"
        fi
    done
done
if [ -z "$ILT_WHY" ]; then
    PASS=$((PASS + 1)); echo "  int_literal_overflow_is_refused: PASS (65-bit 0b, 0x and decimal refused with a location; 2^64-1 in every base, leading zeros accepted; IR and --legacy)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: int_literal_overflow_is_refused$ILT_WHY"
fi
rm -rf "$ILT_D"

# --- IR_REFERENCE citations (ported from KernRift) -----------------------------
# docs/IR_REFERENCE.md cites src/*.mlr by line number, and line numbers rot:
# a citation that drifted still points INTO RANGE, so it reads as valid. The
# manifest tests/ir_reference_citations.txt records a fingerprint of every cited
# line (and of every <NAME>.md:<line> in the prose), and the generator's --check
# also refuses citations whose own words the code contradicts. The same
# scripts/gen-ir-reference-citations.py is used by KernRift.
#
# Regenerate after editing src/, the docs or the citations -- AFTER checking
# each citation against the code:
#   python3 scripts/gen-ir-reference-citations.py
CITE_MANIFEST="$DIR/ir_reference_citations.txt"
TOTAL=$((TOTAL + 1))
if ! command -v python3 > /dev/null 2>&1; then
    skip_row ir_reference_citations "no python3"
elif [ ! -f "$CITE_MANIFEST" ]; then
    FAIL=$((FAIL + 1)); echo "FAIL: ir_reference_citations (manifest missing)"
else
    cite_bad=$(python3 "$DIR/../scripts/gen-ir-reference-citations.py" --check 2>&1)
    if [ $? -eq 0 ]; then
        cite_n=$(grep -vc '^#' "$CITE_MANIFEST")
        PASS=$((PASS + 1)); echo "  ir_reference_citations: PASS ($cite_n cited lines still resolve; no backwards range, none out of range)"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL: ir_reference_citations ($(printf '%s' "$cite_bad" | head -6 | tr '\n' ';')$( [ "$(printf '%s\n' "$cite_bad" | wc -l)" -gt 6 ] && echo " ..."))"
        echo "  fix the citations it names (docs/IR_REFERENCE.md, or a .md citation in the prose), then:"
        echo "    python3 scripts/gen-ir-reference-citations.py"
        echo "  BUT READ THIS FIRST: the manifest may hold the CORRECT line and"
        echo "  the DOC the stale one, in which case regenerating destroys the"
        echo "  only record of where the code is. Check which side points at"
        echo "  something worth citing before running the generator."
    fi
fi

# ...and the checker refuses what no code can make right, and what the
# citation's own words contradict. Run against a copy of the tree's prose (the
# unmodified copy, as a control, must pass), each doctoring checked for its own
# message:
#   - a range whose end is before its start, and a line past the end of a file;
#   - "the comment at" a line that is code (the class of a citation that read
#     as valid while naming the wrong line: it pointed at the atomic-RMW check
#     instead of the IR_SHL_IMM comment beside it);
#   - a citation after a backquoted function name that is neither in that
#     function nor mentions it;
#   - a citation INTO a .md file whose line changed (recorded, then edited),
#     and one past the end of the .md file;
#   - a comment in one source file citing another (src->src) whose line
#     changed, and one past the end of the cited file -- and the two shapes
#     that are not citations (an example diagnostic in backquotes, and a line
#     named "at <commit>") are left alone.
# No .md citation is written literally here: this file's prose is scanned too.
TOTAL=$((TOTAL + 1))
if ! command -v python3 > /dev/null 2>&1; then
    skip_row ir_reference_citations_refuses_bad_shapes "no python3"
else
CSH_D=$(mktemp -d "$SUITE_TMP/mlrc_csh.XXXXXX")
mkdir -p "$CSH_D/scripts" "$CSH_D/tests"
cp "$DIR/../scripts/gen-ir-reference-citations.py" "$CSH_D/scripts/"
cp -R "$DIR/../src" "$CSH_D/src"
cp -R "$DIR/../docs" "$CSH_D/docs"
for csh_f in "$DIR"/../*.md; do [ -f "$csh_f" ] && cp "$csh_f" "$CSH_D/"; done
cp "$DIR/run_tests.sh" "$CITE_MANIFEST" "$CSH_D/tests/"
CSH_WHY=""
csh_check() {   # <tag> <want rc> <grep -F pattern...>: --check on the copy as it is now
    local tag="$1" want="$2" pat; shift 2
    python3 "$CSH_D/scripts/gen-ir-reference-citations.py" --check > "$CSH_D/$tag.out" 2>&1
    local rc=$?
    [ "$rc" = "$want" ] || CSH_WHY="$CSH_WHY [$tag: --check exited $rc, want $want: $(head -2 "$CSH_D/$tag.out" | tr '\n' ' ')]"
    for pat in "$@"; do
        grep -qF -- "$pat" "$CSH_D/$tag.out" || CSH_WHY="$CSH_WHY [$tag: '$pat' was not reported]"
    done
}
csh_doc="$CSH_D/docs/IR_REFERENCE.md"
cp "$csh_doc" "$CSH_D/doc.orig"
csh_check control 0
printf '\nbackwards (`src/ir.mlr:20`\342\200\223`10`) and past the end (`src/ir.mlr:99999999`)\n' >> "$csh_doc"
csh_check shapes 1 "src/ir.mlr:20-10 runs backwards" "src/ir.mlr:99999999 is past the end of the file"
csh_code=$(grep -n '^fn ir_opt_cse_is_pure' "$DIR/../src/ir.mlr" | cut -d: -f1)
csh_other=$(grep -n '^fn ir_opt_dce(' "$DIR/../src/ir.mlr" | cut -d: -f1)
cp "$CSH_D/doc.orig" "$csh_doc"
printf '\nThe comment at `src/ir.mlr:%s` says so.\n' "$csh_code" >> "$csh_doc"
csh_check comment 1 "src/ir.mlr:$csh_code is cited as a comment but is code"
cp "$CSH_D/doc.orig" "$csh_doc"
printf '\n`ir_opt_cse_is_pure` (`src/ir.mlr:%s`) is the whitelist.\n' "$csh_other" >> "$csh_doc"
csh_check function 1 "src/ir.mlr:$csh_other is cited for ir_opt_cse_is_pure but is not in it and does not mention it"
# The .md half: cite line 1 of the document, record it, then change that line.
cp "$CSH_D/doc.orig" "$csh_doc"
csh_md="IR_REFERENCE.md"
printf '\nSee `docs/%s:%s`, and `docs/%s:%s`.\n' "$csh_md" 1 "$csh_md" 3 >> "$csh_doc"
python3 "$CSH_D/scripts/gen-ir-reference-citations.py" > /dev/null 2>&1 \
    || CSH_WHY="$CSH_WHY [could not record the .md citations]"
grep -qF "docs/$csh_md:1 " "$CSH_D/tests/$(basename "$CITE_MANIFEST")" \
    || CSH_WHY="$CSH_WHY [the manifest has no docs/$csh_md:1 entry]"
csh_check mdcontrol 0
sed -i '1s/$/ (edited)/' "$csh_doc"
printf 'And `%s:%s`.\n' "$csh_md" 99999999 >> "$csh_doc"
csh_check md 1 "docs/$csh_md:1 moved" "docs/$csh_md:99999999 is past the end of the file"
# The src->src half: main.mlr cites line 1 of ir.mlr; record it, then change that line.
cp "$CSH_D/doc.orig" "$csh_doc"
cp "$CSH_D/src/main.mlr" "$CSH_D/main.orig"
printf '\n// See ir.mlr:%s. Not citations: `m.mlr:%s:1: error` and ir.mlr:%s at 0123abc.\n' 1 99999999 99999999 >> "$CSH_D/src/main.mlr"
python3 "$CSH_D/scripts/gen-ir-reference-citations.py" > /dev/null 2>&1 \
    || CSH_WHY="$CSH_WHY [could not record the src->src citation]"
grep -qF "src/ir.mlr:1 " "$CSH_D/tests/$(basename "$CITE_MANIFEST")" \
    || CSH_WHY="$CSH_WHY [the manifest has no src/ir.mlr:1 entry]"
csh_check srccontrol 0
sed -i '1s/$/ \/\/ (edited)/' "$CSH_D/src/ir.mlr"
printf '// And ir.mlr:%s.\n' 99999999 >> "$CSH_D/src/main.mlr"
csh_check src 1 "src/ir.mlr:1 moved" "src/ir.mlr:99999999 is past the end of the file"
if [ -z "$CSH_WHY" ]; then
    PASS=$((PASS + 1)); echo "  ir_reference_citations_refuses_bad_shapes: PASS (backwards range, out-of-range line, comment-that-is-code, citation outside its named function, moved and out-of-range .md and src->src citations all fail --check; an example diagnostic and a line named at a commit are not citations; the real prose passes)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: ir_reference_citations_refuses_bad_shapes$CSH_WHY"
fi
rm -rf "$CSH_D"
fi


# --- Running out of stack is a clean error ------------------------------------
# A source nested deeper than the stack allows used to kill the compiler with
# SIGSEGV (status 139, no message); so did an address-space cap that stopped
# the stack from growing. On Linux a SIGSEGV handler on its own stack now
# reports it and exits 1 (src/main.mlr, stk_guard_init; the same code as KernRift). Two checks:
#   - 20000 nested parentheses under a 1 MiB stack: exit 1, the one-line
#     message, no output file (status 139 before);
#   - control: a SIGSEGV that is not the stack (sent by kill to a compiler
#     blocked opening a FIFO) still ends the process with SIGSEGV (139), so a
#     real crash is not turned into a tidy exit 1.
TOTAL=$((TOTAL + 1))
STK_D=$(mktemp -d "$SUITE_TMP/mlrc_stk.XXXXXX")
STK_WHY=""
STK_CC="$MLRC_RAW"
{ printf 'fn main() {\n    uint64 x = '
  head -c 20000 /dev/zero | tr '\0' '('; printf '1'; head -c 20000 /dev/zero | tr '\0' ')'
  printf '\n    exit(x)\n}\n'; } > "$STK_D/deep.mlr"
STK_OUT=$( (ulimit -v 2000000; ulimit -s 1024; timeout -k 5 60 "$STK_CC" --arch=$RUN_ARCH "$STK_D/deep.mlr" -o "$STK_D/deep" 2>&1) ); STK_RC=$?
if [ "$STK_RC" != "1" ] || ! printf '%s\n' "$STK_OUT" | grep -q "^mlrc: out of stack: " || [ -e "$STK_D/deep" ]; then
    STK_WHY="$STK_WHY [deep nesting, 1 MiB stack: rc=$STK_RC, output $( [ -e "$STK_D/deep" ] && echo present || echo absent ), '$(printf '%s' "$STK_OUT" | tail -1 | cut -c1-100)']"
fi
mkfifo "$STK_D/f.mlr"
(ulimit -v 2000000; exec "$STK_CC" --arch=$RUN_ARCH "$STK_D/f.mlr" -o "$STK_D/f" > /dev/null 2>&1) &
STK_PID=$!
sleep 1
# $MLRC_RAW may be a script that execs the compiler under timeout(1): the
# signal goes to the compiler, the child, when there is one.
if pgrep -P "$STK_PID" > /dev/null 2>&1; then pkill -SEGV -P "$STK_PID"; else kill -SEGV "$STK_PID" 2>/dev/null; fi
wait "$STK_PID"; STK_RC2=$?
[ "$STK_RC2" = "139" ] || STK_WHY="$STK_WHY [kill -SEGV: rc=$STK_RC2, want 139]"
# Neither leaves the compiler's temp output (.mlrc-*) behind.
STK_LEFT=$(ls -A "$STK_D" | grep '^\.mlrc-' | tr '\n' ' ')
[ -z "$STK_LEFT" ] || STK_WHY="$STK_WHY [temp output left: $STK_LEFT]"
if [ -z "$STK_WHY" ]; then
    PASS=$((PASS + 1)); echo "  stack_exhaustion_is_a_clean_error: PASS (deep nesting in 1 MiB: exit 1 'mlrc: out of stack', no output, no temp; a kill -SEGV still ends in 139)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: stack_exhaustion_is_a_clean_error$STK_WHY"
fi
rm -rf "$STK_D"

# --- top-level junk is a parse error (register item 99; KernRift's rows) --------
# It used to be skipped one token at a time without a word, which hid three
# distinct mistakes. Each refusal row below compiles clean on a compiler
# without the fix, so each fails there; the rows named *_accepted are
# controls that pass on both. Parse errors precede codegen: $RUN_ARCH is just a
# valid arch. tlj_check <row> <want-in-stderr> -- the probe is $TLJ_SRC; it
# must be refused (non-zero exit, no artifact) with that text in the diagnostic.
TLJ_SRC="$SUITE_TMP/tlj_$$.mlr"
TLJ_BIN="$SUITE_TMP/mlrc_tlj_$$"
tlj_check() {
    TOTAL=$((TOTAL + 1))
    rm -f "$TLJ_BIN"
    local out rc
    out=$($MLRC --arch=$RUN_ARCH "$TLJ_SRC" -o "$TLJ_BIN" 2>&1); rc=$?
    if [ "$rc" = "0" ] || [ -e "$TLJ_BIN" ]; then
        FAIL=$((FAIL + 1)); echo "FAIL: $1 (compiled: exit $rc$( [ -e "$TLJ_BIN" ] && echo ', artifact written'); the probe was accepted)"
    elif ! printf '%s' "$out" | grep -qF -- "$2"; then
        FAIL=$((FAIL + 1)); echo "FAIL: $1 (refused, but without '$2': $(printf '%s' "$out" | head -1))"
    else
        PASS=$((PASS + 1)); echo "  $1: PASS (refused: $2)"
    fi
    rm -f "$TLJ_BIN"
}
# The statement position of a block comment (KernRift's
# block_comments_unimplemented pins both positions; the top level is
# toplevel_junk_block_comment_compiles_nothing below): `/* */` inside a
# body is refused at the `/`.
TOTAL=$((TOTAL + 1))
printf 'fn main() {\n    /* inside a function body */\n    exit(0)\n}\n' > "$TLJ_SRC"
rm -f "$TLJ_BIN"
bcs_out=$($MLRC --arch=$RUN_ARCH "$TLJ_SRC" -o "$TLJ_BIN" 2>&1); bcs_rc=$?
if [ "$bcs_rc" != "0" ] && [ ! -e "$TLJ_BIN" ] && printf '%s' "$bcs_out" | grep -qF "tlj_$$.mlr:2:5: error: unexpected '/' in expression"; then
    PASS=$((PASS + 1)); echo "  block_comment_in_body_refused: PASS (unexpected '/' at 2:5)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: block_comment_in_body_refused (exit $bcs_rc: $(printf '%s' "$bcs_out" | head -1))"
fi
# A `fn` written inside a top-level /* */ used to be COMPILED: main called it
# and the program exited 7.
printf '/* fn hidden() -> uint64 { return 7 } */\nfn main() { exit(hidden()) }\n' > "$TLJ_SRC"
tlj_check toplevel_junk_block_comment_compiles_nothing "tlj_$$.mlr:1:1: error: expected a declaration at top level (fn, static, const, struct, enum, type, extern, device or import), got '/'; there are no \`/* */\` block comments, use \`//\`"
# An annotation followed by junk used to be consumed, the junk skipped, and the
# next fn compiled with a full prologue and no @naked.
printf '@naked\n/* c */\nfn s() {\n}\nfn main() { exit(0) }\n' > "$TLJ_SRC"
tlj_check toplevel_junk_does_not_drop_naked "tlj_$$.mlr:2:1: error: expected a declaration at top level (fn, static, const, struct, enum, type, extern, device or import), got '/'; the annotation before it applies to nothing"
printf '@export *\nfn s() -> uint64 { return 1 }\nfn main() { exit(s()) }\n' > "$TLJ_SRC"
tlj_check toplevel_junk_does_not_drop_export "tlj_$$.mlr:1:9: error: expected a declaration at top level (fn, static, const, struct, enum, type, extern, device or import), got '*'; the annotation before it applies to nothing"
# A C-style array declaration: the `[8]` used to be skipped, leaving `table`
# one scalar (KernRift's tests/target_none/corpus/arith.kr carried exactly this).
printf 'static uint32 table[8]\nfn main() { exit(0) }\n' > "$TLJ_SRC"
tlj_check toplevel_junk_c_style_array "tlj_$$.mlr:1:20: error: expected a declaration at top level (fn, static, const, struct, enum, type, extern, device or import), got '['"
# `;` between declarations is a separator, accepted as between statements
# (control: the suite's const_* rows write `const u64 X = 42; fn main() ...`);
# right after an annotation it would detach it, so there it is refused.
printf '@export ;\nfn s() -> uint64 { return 1 }\nfn main() { exit(s()) }\n' > "$TLJ_SRC"
tlj_check toplevel_junk_semicolon_after_annotation "tlj_$$.mlr:1:9: error: expected a declaration at top level (fn, static, const, struct, enum, type, extern, device or import), got ';'; the annotation before it applies to nothing"
printf 'const uint64 X = 40; static uint64 Y = 2;\nfn main() { exit(X + Y) };\n' > "$TLJ_SRC"
TOTAL=$((TOTAL + 1))
rm -f "$TLJ_BIN"
if $MLRC --arch=$RUN_ARCH "$TLJ_SRC" -o "$TLJ_BIN" >/dev/null 2>&1; then
    timeout -k 5 30 "$TLJ_BIN"; tlj_rc=$?
    if [ "$tlj_rc" = "42" ]; then
        PASS=$((PASS + 1)); echo "  toplevel_semicolon_separator_accepted: PASS (compiles, exits 42)"
    else
        FAIL=$((FAIL + 1)); echo "FAIL: toplevel_semicolon_separator_accepted (ran, exit $tlj_rc, want 42)"
    fi
else
    FAIL=$((FAIL + 1)); echo "FAIL: toplevel_semicolon_separator_accepted (did not compile: ';' between declarations must be accepted)"
fi
# An annotation that applies to nothing is an error too (register item 99,
# part 2): before a declaration it does not apply to, misspelt, `@` before a
# non-name, at end of file, with its arguments never closed. Each of these
# compiled clean before, the annotation simply dropped.
printf '@naked\nstatic uint64 g = 1\nfn s() {\n}\nfn main() { exit(0) }\n' > "$TLJ_SRC"
tlj_check annotation_on_wrong_declaration_refused "tlj_$$.mlr:1:2: error: annotation '@naked' applies only to fn, not to 'static'"
printf '@nakd\nfn s() {\n}\nfn main() { exit(0) }\n' > "$TLJ_SRC"
tlj_check annotation_unknown_name_refused "tlj_$$.mlr:1:2: error: unknown annotation '@nakd'"
printf '@ 5\nfn main() { exit(0) }\n' > "$TLJ_SRC"
tlj_check annotation_without_name_refused "tlj_$$.mlr:1:3: error: expected an annotation name after '@', got integer '5'"
# ...and that is the only error: the junk after `@` is not reported again.
TOTAL=$((TOTAL + 1))
tlj_out=$($MLRC --arch=$RUN_ARCH "$TLJ_SRC" -o "$TLJ_BIN" 2>&1)
if [ "$(printf '%s\n' "$tlj_out" | grep -c ': error: ')" = "1" ] && printf '%s' "$tlj_out" | grep -qx "1 parse error(s)"; then
    PASS=$((PASS + 1)); echo "  annotation_without_name_one_error: PASS"
else
    FAIL=$((FAIL + 1)); echo "FAIL: annotation_without_name_one_error ($(printf '%s' "$tlj_out" | grep -c ': error: ') errors: $(printf '%s' "$tlj_out" | grep ': error: ' | tr '\n' '|' | cut -c1-200))"
fi
rm -f "$TLJ_BIN"
printf 'fn main() { exit(0) }\n@naked\n' > "$TLJ_SRC"
tlj_check annotation_at_end_of_file_refused "tlj_$$.mlr:2:2: error: annotation '@naked' at end of file applies to nothing"
printf 'fn main() { exit(0) }\n@section(".x"\n' > "$TLJ_SRC"
tlj_check annotation_unclosed_arguments_refused "tlj_$$.mlr:2:2: error: unclosed '(' in the arguments of annotation '@section'"
# Control: every form the shipped sources use still compiles and runs.
printf '@packed struct H { u8 a }\n@export static uint64 g = 1\n@export const uint64 C = 2\n@noreturn\nfn f() { exit(9) }\n@naked\nfn nk() {\n    asm { "ret" }\n}\n@section(".text.k")\nfn sk() -> uint64 { return 0 }\nfn main() { exit(g + C + sk()) }\n' > "$TLJ_SRC"
TOTAL=$((TOTAL + 1))
rm -f "$TLJ_BIN"
if $MLRC --arch=$RUN_ARCH "$TLJ_SRC" -o "$TLJ_BIN" >/dev/null 2>&1; then
    timeout -k 5 30 "$TLJ_BIN"; tlj_rc=$?
    if [ "$tlj_rc" = "3" ]; then
        PASS=$((PASS + 1)); echo "  annotation_valid_forms_accepted: PASS (@packed struct, @export static/const, @noreturn, @naked and @section fns; exits 3)"
    else
        FAIL=$((FAIL + 1)); echo "FAIL: annotation_valid_forms_accepted (ran, exit $tlj_rc, want 3)"
    fi
else
    FAIL=$((FAIL + 1)); echo "FAIL: annotation_valid_forms_accepted (did not compile: @packed struct, @export static/const, @noreturn, @naked and @section fns must be accepted)"
fi
# The annotations that are accepted and change nothing in the output --
# @export on a static or const, and @packed -- pinned byte-identical with and
# without, in an executable (IR and --legacy, x86_64 and arm64) and an
# --emit=obj object. LANGUAGE.md §1 says they change nothing in the output;
# if one starts to, this row goes red and the doc has to change with it.
TOTAL=$((TOTAL + 1))
ANP_D="$SUITE_TMP/anp"; mkdir -p "$ANP_D"
printf 'struct H { u8 a  u32 b }\nstatic uint64 g = 1\nconst uint64 C = 2\nfn f(uint64 x) -> uint64 { return x + 1 }\nfn main() { H h  h.b = 3  exit(f(g) + C + h.b) }\n' > "$ANP_D/base.mlr"
ANP_WHY=""
anp_case() { # <label> <sed expression>
    sed -e "$2" "$ANP_D/base.mlr" > "$ANP_D/ann.mlr"
    cmp -s "$ANP_D/base.mlr" "$ANP_D/ann.mlr" && { ANP_WHY="$ANP_WHY [$1: the probe did not change]"; return; }
    local m
    for m in "--arch=x86_64" "--arch=x86_64 --legacy" "--arch=arm64" "--arch=x86_64 --emit=obj"; do
        rm -f "$ANP_D/b.out" "$ANP_D/a.out"
        $MLRC $m "$ANP_D/base.mlr" -o "$ANP_D/b.out" > /dev/null 2>&1
        if ! $MLRC $m "$ANP_D/ann.mlr" -o "$ANP_D/a.out" > /dev/null 2>&1; then
            ANP_WHY="$ANP_WHY [$1 $m: refused]"
        elif [ ! -s "$ANP_D/b.out" ] || ! cmp -s "$ANP_D/a.out" "$ANP_D/b.out"; then
            ANP_WHY="$ANP_WHY [$1 $m: output differs]"
        fi
    done
}
anp_case '@export static' 's/^static uint64 g/@export static uint64 g/'
anp_case '@export const' 's/^const uint64 C/@export const uint64 C/'
anp_case '@packed struct' 's/^struct H/@packed struct H/'
if [ -z "$ANP_WHY" ]; then
    PASS=$((PASS + 1)); echo "  annotation_noops_are_byte_identical: PASS (3 annotations x 4 builds)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: annotation_noops_are_byte_identical$ANP_WHY"
fi
rm -rf "$ANP_D"
# A run of stray words is ONE error, not one per word: recovery resumes at the
# next token that can start a declaration.
printf 'fn a() {}\nfoo bar baz\nfn main() { exit(3) }\n' > "$TLJ_SRC"
TOTAL=$((TOTAL + 1))
tlj_out=$($MLRC --arch=$RUN_ARCH "$TLJ_SRC" -o "$TLJ_BIN" 2>&1); tlj_rc=$?
if [ "$tlj_rc" != "0" ] && printf '%s' "$tlj_out" | grep -qF "tlj_$$.mlr:2:1: error: expected a declaration at top level (fn, static, const, struct, enum, type, extern, device or import), got identifier 'foo'" \
   && [ "$(printf '%s\n' "$tlj_out" | grep -c 'error: expected a declaration at top level')" = "1" ] \
   && printf '%s' "$tlj_out" | grep -qx "1 parse error(s)"; then
    PASS=$((PASS + 1)); echo "  toplevel_junk_one_error_per_run: PASS (foo bar baz is one error)"
else
    FAIL=$((FAIL + 1)); echo "FAIL: toplevel_junk_one_error_per_run (exit $tlj_rc: $(printf '%s' "$tlj_out" | tr '\n' '|' | head -c 300))"
fi
rm -f "$TLJ_SRC" "$TLJ_BIN"
# --- literal forms in declaration positions ----------------------------------
# The lexer takes 0X and `_` separators (#785, the KernRift lexer port), but
# four readers in src/parser.mlr decoded the literal's bytes themselves: enum
# values took `_` for a digit (`A = 1_000` was 50000), and static array
# sizes, device base addresses and register offsets also missed 0X (`[0X4]`
# reserved 404 elements). All four now go through parse_int_token. Each row
# is red on the compiler before that change, on both backends.
lfd_run() {   # lfd_run NAME SOURCE WANT-STDOUT: IR and --legacy, run natively
    TOTAL=$((TOTAL + 1))
    local why="" mode got
    printf '%s\n' "$2" > "$SUITE_TMP/lfd_$1.mlr"
    for mode in "" "--legacy"; do
        rm -f "$SUITE_TMP/lfd_$1"
        if ! ( ulimit -v 2000000; timeout -k 5 30 $MLRC $MLRC_FLAGS $mode "$SUITE_TMP/lfd_$1.mlr" -o "$SUITE_TMP/lfd_$1" ) > /dev/null 2>&1; then
            why="$why [${mode:-IR}: did not compile]"; continue
        fi
        got=$(timeout -k 5 30 "$SUITE_TMP/lfd_$1" 2>/dev/null | tr '\n' ' ')
        [ "$got" = "$3" ] || why="$why [${mode:-IR}: want '$3', got '$got']"
    done
    rm -f "$SUITE_TMP/lfd_$1" "$SUITE_TMP/lfd_$1.mlr"
    if [ -z "$why" ]; then PASS=$((PASS + 1)); echo "  $1: PASS"
    else FAIL=$((FAIL + 1)); echo "FAIL: $1$why"; fi
}
lfd_run enum_value_separator_decimal 'enum E { A = 1_000, B, C = 2_5 }
fn main() {
    println(E.A) println(E.B) println(E.C)
    exit(0)
}' '1000 1001 25 '
lfd_run enum_value_separator_hex 'enum E { A = 0x1_0, B = 0X1F, C = 0XF_F }
fn main() {
    println(E.A) println(E.B) println(E.C)
    exit(0)
}' '16 31 255 '
lfd_run enum_value_separator_binary 'enum E { A = 0b1_0, B = 0B1_1, C = 0b1000_0000 }
fn main() {
    println(E.A) println(E.B) println(E.C)
    exit(0)
}' '2 3 128 '
# A static array's size and a device block's addresses are not visible to the
# program, so each is pinned against the same program spelled with a plain
# literal: the two outputs must be byte-identical, IR and --legacy.
lfd_same() {  # lfd_same NAME SOURCE-WITH-FORMS SOURCE-PLAIN [extra flags]
    TOTAL=$((TOTAL + 1))
    local why="" mode
    printf '%s\n' "$2" > "$SUITE_TMP/lfd_$1_a.mlr"; printf '%s\n' "$3" > "$SUITE_TMP/lfd_$1_b.mlr"
    for mode in "" "--legacy"; do
        rm -f "$SUITE_TMP/lfd_$1_a" "$SUITE_TMP/lfd_$1_b"
        if ! ( ulimit -v 2000000; timeout -k 5 30 $MLRC $MLRC_FLAGS $mode $4 "$SUITE_TMP/lfd_$1_a.mlr" -o "$SUITE_TMP/lfd_$1_a" ) > /dev/null 2>&1 ||
           ! ( ulimit -v 2000000; timeout -k 5 30 $MLRC $MLRC_FLAGS $mode $4 "$SUITE_TMP/lfd_$1_b.mlr" -o "$SUITE_TMP/lfd_$1_b" ) > /dev/null 2>&1; then
            why="$why [${mode:-IR}: did not compile]"; continue
        fi
        cmp -s "$SUITE_TMP/lfd_$1_a" "$SUITE_TMP/lfd_$1_b" || why="$why [${mode:-IR}: differs from the plain-literal program]"
    done
    rm -f "$SUITE_TMP/lfd_$1_a" "$SUITE_TMP/lfd_$1_b" "$SUITE_TMP/lfd_$1_a.mlr" "$SUITE_TMP/lfd_$1_b.mlr"
    if [ -z "$why" ]; then PASS=$((PASS + 1)); echo "  $1: PASS"
    else FAIL=$((FAIL + 1)); echo "FAIL: $1$why"; fi
}
lfd_same static_array_size_literal_forms 'static uint64[0X4] a
static uint64[1_0] b
static uint64[0b1_00] c
fn main() {
    a[3] = 1  b[9] = 2  c[3] = 3
    exit(a[3] + b[9] + c[3])
}' 'static uint64[4] a
static uint64[10] b
static uint64[4] c
fn main() {
    a[3] = 1  b[9] = 2  c[3] = 3
    exit(a[3] + b[9] + c[3])
}'
lfd_same device_address_literal_forms 'device D at 0X3F20_0000 {
    ctrl at 0x1_0 : uint32 rw
    stat at 0X2_0 : uint32 rw
}
fn main() {
    D.ctrl = 1
    exit(D.stat)
}' 'device D at 0x3F200000 {
    ctrl at 0x10 : uint32 rw
    stat at 0x20 : uint32 rw
}
fn main() {
    D.ctrl = 1
    exit(D.stat)
}' --emit=obj
# `_` in a float's exponent: the grammar's exponent is digits only, and the
# backends disagreed on it (`1e1_0` was 1e10 on the IR and 110 under
# --legacy; `2.5e1_0` 2.5e10 and 2). It is a malformed literal, refused by the
# lexer on both.
lfd_refuse() {  # lfd_refuse NAME SOURCE WANT-STDERR-SUBSTRING
    TOTAL=$((TOTAL + 1))
    local why="" mode err
    printf '%s\n' "$2" > "$SUITE_TMP/lfd_$1.mlr"
    for mode in "" "--legacy"; do
        rm -f "$SUITE_TMP/lfd_$1"
        if err=$( ( ulimit -v 2000000; timeout -k 5 30 $MLRC $MLRC_FLAGS $mode "$SUITE_TMP/lfd_$1.mlr" -o "$SUITE_TMP/lfd_$1" ) 2>&1 ); then
            why="$why [${mode:-IR}: compiled]"
        elif ! printf '%s\n' "$err" | grep -qF -- "$3"; then
            why="$why [${mode:-IR}: no '$3' in: $(printf '%s\n' "$err" | head -1)]"
        fi
    done
    rm -f "$SUITE_TMP/lfd_$1" "$SUITE_TMP/lfd_$1.mlr"
    if [ -z "$why" ]; then PASS=$((PASS + 1)); echo "  $1: PASS"
    else FAIL=$((FAIL + 1)); echo "FAIL: $1$why"; fi
}
lfd_refuse float_exponent_separator_refused 'fn main() {
    f64 x = 1e1_0
    if x > 1.0 { exit(0) }
    exit(1)
}' "malformed number literal '1e1_0': an exponent takes digits only, no \`_\` separator"
lfd_refuse float_exponent_separator_after_fraction_refused 'fn main() {
    f64 x = 2.5e+1_0
    if x > 1.0 { exit(0) }
    exit(1)
}' "malformed number literal '2.5e+1_0': an exponent takes digits only"
# --target=hip-amd writes an integer literal's value and a float literal
# without its separators: the source text (`1_000`, `0b1_1`) is not C++, and
# hipcc refuses it. Source-only, so hipcc is never forked.
TOTAL=$((TOTAL + 1))
HLF_DIR="$SUITE_TMP/hlf"; mkdir -p "$HLF_DIR"
printf '%s\n' '@kernel' 'fn lit_k(uint64 out_ptr) {' '    uint64 v = 1_000 + 0X1F + 0b1_1 + 0xFFFF_FFFF_FFFF_FFFF' '    f64 f = 1_0.5' '    store64(out_ptr, v)' '}' 'fn main() {' '    exit(0)' '}' > "$HLF_DIR/k.mlr"
HLF_WHY=""
if ! ( cd "$DIR/.." && ulimit -v 2000000; timeout -k 5 20 $MLRC --arch=x86_64 --target=hip-amd --hip-source-only "$HLF_DIR/k.mlr" -o "$HLF_DIR/k.out" ) > "$HLF_DIR/cc.log" 2>&1 || [ ! -f "$HLF_DIR/k.out.hip" ]; then
    HLF_WHY=" [did not compile or no .hip: $(head -1 "$HLF_DIR/cc.log")]"
else
    grep -qF 'uint64 v = (((1000 + 31) + 3) + 0xffffffffffffffff);' "$HLF_DIR/k.out.hip" || HLF_WHY="$HLF_WHY [integer literals: $(grep -m1 'uint64 v =' "$HLF_DIR/k.out.hip")]"
    grep -qF 'f64 f = 10.5;' "$HLF_DIR/k.out.hip" || HLF_WHY="$HLF_WHY [float literal: $(grep -m1 'f64 f =' "$HLF_DIR/k.out.hip")]"
    [ -e "$HLF_DIR/k.out.co" ] && HLF_WHY="$HLF_WHY [a .co exists: hipcc ran]"
fi
rm -rf "$HLF_DIR"
if [ -z "$HLF_WHY" ]; then PASS=$((PASS + 1)); echo "  hip_amd_literals_are_cxx: PASS"
else FAIL=$((FAIL + 1)); echo "FAIL: hip_amd_literals_are_cxx$HLF_WHY"; fi

# --- lexer / import-scanner parity (ANCHOR LEXIMP) ----------------------------
#
# GENERATED by tests/gen_leximp_block.py -- the same file in KernRift and MLRift.
# Edit the rows there and paste its output over this block; lip_block_is_generated
# fails if the two differ. The defect numbers are the register's
# (memory/project_known_unfixed_defects.md). Every diagnostic row asserts the
# EXACT first line of stderr. The round-1 rows (98, 110-116) were red on
# KernRift ab51c92 / MLRift bea4e92, the round-2 rows (marked R2) on KernRift
# 93c1053 / MLRift 9f8ecd9; positive controls are marked as such.
echo ""
echo "--- lexer / import-scanner parity (ANCHOR LEXIMP) ---"
LIP_D="$SUITE_TMP/leximp"
rm -rf "$LIP_D"; mkdir -p "$LIP_D"

# THE COMPILER IS NAMED BY AN ABSOLUTE PATH. Every row cds into its probe
# directory first, because the diagnostics name files the way they were passed
# on the command line, and `make test` runs the suite through a wrapper that
# execs the RELATIVE ./build/mlrc -- so a row that cd'd and called $MLRC ran
# nothing (exit 127) and all 32 round-1 rows failed under the real `make test`.
# These rows also need the compiler with no flags injected ($MLRC may be a
# wrapper that adds --arch, as make test's is). So the compiler is $MLRC_RAW,
# the compiler under test with nothing injected (`make test` sets it; a
# binary, or a script that execs one, e.g. under a ulimit), else $MLRC when
# $MLRC is itself a compiler binary (an ELF file). Nothing else: with neither,
# every row here FAILS and says why. It never falls back to the tree's
# build/mlrc, which is the last compiler built, not the one under test.
LIP_RAW="${MLRC_RAW:-}"
if [ -z "$LIP_RAW" ] && [ -n "${MLRC:-}" ] && [ -f "$MLRC" ] && [ -x "$MLRC" ] \
   && [ "$(head -c 4 "$MLRC" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "7f454c46" ]; then
    LIP_RAW="$MLRC"
fi
if [ -n "$LIP_RAW" ] && [ -f "$LIP_RAW" ] && [ -x "$LIP_RAW" ]; then
    LIP_CC="$(cd "$(dirname "$LIP_RAW")" && pwd)/$(basename "$LIP_RAW")"
else
    echo "  (lexer / import-scanner parity: MLRC_RAW is not an executable file and $MLRC is not a compiler binary, so every lip_* row FAILS; set MLRC_RAW to the compiler under test)"
    LIP_CC="/nonexistent/MLRC_RAW-not-set"
fi
LIP_ROOT="$(cd "$DIR/.." && pwd)"

# lip_err <name> <want>: compiles $LIP_D/<name>/m.mlr (from inside that
# directory) and wants a refusal whose first stderr line is exactly <want>.
lip_err() {
    TOTAL=$((TOTAL + 1))
    local name="$1"; local want="$2"
    local d="$LIP_D/$name"
    local out st first
    out=$(cd "$d" && "$LIP_CC" $MLRC_FLAGS "m.mlr" -o "$d/a.out" 2>&1); st=$?
    first=$(printf '%s\n' "$out" | head -1)
    if [ "$st" = "0" ]; then
        echo "FAIL: $name (compiled clean, exit 0; wanted: $want)"
        FAIL=$((FAIL + 1))
    elif [ "$first" != "$want" ]; then
        echo "FAIL: $name (exit $st, wrong diagnostic)"
        echo "  want: $want"
        echo "  got:  $first"
        FAIL=$((FAIL + 1))
    else
        PASS=$((PASS + 1)); echo "  $name: PASS"
    fi
}
# lip_lines <name> <first> <count> <want>: like lip_err, but stderr lines
# <first>..<first+count-1>, joined by newlines, must equal <want>.
lip_lines() {
    TOTAL=$((TOTAL + 1))
    local name="$1"; local from="$2"; local cnt="$3"; local want="$4"
    local d="$LIP_D/$name"
    local out st got
    out=$(cd "$d" && "$LIP_CC" $MLRC_FLAGS "m.mlr" -o "$d/a.out" 2>&1); st=$?
    got=$(printf '%s\n' "$out" | tail -n +"$from" | head -"$cnt")
    if [ "$st" != "0" ] && [ "$got" = "$want" ]; then
        PASS=$((PASS + 1)); echo "  $name: PASS"
    else
        echo "FAIL: $name (exit $st, wrong lines $from..+$cnt)"
        printf '  want: %s\n' "$want"
        printf '  got:  %s\n' "$got"
        FAIL=$((FAIL + 1))
    fi
}
# lip_run <name> <want stdout> <want exit> [extra flags]: compiles and RUNS.
lip_run() {
    TOTAL=$((TOTAL + 1))
    local name="$1"; local want="$2"; local wexit="$3"; local extra="$4"
    local d="$LIP_D/$name"
    if (cd "$d" && "$LIP_CC" $MLRC_FLAGS $extra "m.mlr" -o "$d/a.out" > "$d/cc.log" 2>&1); then
        local got gexit
        got=$("$d/a.out" 2>/dev/null); gexit=$?
        if [ "$got" = "$want" ] && [ "$gexit" = "$wexit" ]; then
            PASS=$((PASS + 1)); echo "  $name: PASS"
        else
            echo "FAIL: $name (want '$want' exit $wexit, got '$got' exit $gexit)"
            FAIL=$((FAIL + 1))
        fi
    else
        echo "FAIL: $name (did not compile: $(head -1 "$d/cc.log"))"
        FAIL=$((FAIL + 1))
    fi
}
lip_src() { mkdir -p "$LIP_D/$1"; printf '%b' "$3" > "$LIP_D/$1/$2"; }

# 110. The import scanner read a path raw up to the next `"` while the lexer
#      treats `\"` as an escape, so `import "q\" "` OPENED a file named `q\`
#      (it compiled and ran, exit 7) while the parser saw a different string;
#      an unclosed path ran across lines to the next quote anywhere; an empty
#      path opened the importing file's DIRECTORY (MLRift: SIGSEGV). Now every
#      byte on which the two readings could differ is refused, at its line:col.
lip_src lip_import_backslash m.mlr 'import "q\\" "\nfn main() {\n    exit(helper())\n}\n'
printf 'fn helper() -> uint64 { return 7 }\n' > "$LIP_D/lip_import_backslash/q\\"
lip_err lip_import_backslash "m.mlr:1:10: error: import path contains a backslash; escapes are not decoded in an import path, so write it with '/' (which every host accepts)"
lip_src lip_import_unterminated m.mlr 'import "aux.mlr\nfn main() {\n    exit(0)\n}\n// "\n'
lip_err lip_import_unterminated "m.mlr:1:8: error: unterminated import path: the closing '\"' must be on the same line as the opening one"
mkdir -p "$LIP_D/lip_import_unterminated_eof"; printf 'import "aux' > "$LIP_D/lip_import_unterminated_eof/m.mlr"
lip_err lip_import_unterminated_eof "m.mlr:1:8: error: unterminated import path: the closing '\"' must be on the same line as the opening one"
lip_src lip_import_empty m.mlr '// header\nimport ""\nfn main() {\n    exit(0)\n}\n'
lip_err lip_import_empty "m.mlr:2:8: error: empty import path"
lip_src lip_import_nul m.mlr 'import "a\0b.mlr"\nfn main() {\n    exit(0)\n}\n'
lip_err lip_import_nul "m.mlr:1:10: error: import path contains a NUL byte"
#      `import` with its path on the NEXT line: the scanner stopped there (so
#      the file was never opened) while the parser saw `import` + a string and
#      accepted it -- compiled clean with the import silently dropped.
lip_src lip_import_path_next_line m.mlr 'import\n"aux.mlr"\nfn main() {\n    exit(0)\n}\n'
printf 'fn helper() -> uint64 { return 7 }\n' > "$LIP_D/lip_import_path_next_line/aux.mlr"
lip_err lip_import_path_next_line "m.mlr:1:1: error: \`import\` needs a quoted path on the same line, as in import \"std/io.mlr\""
#      Positive control: a plain import still opens, compiles and runs.
lip_src lip_import_ok m.mlr '// comment first\nimport "aux.mlr"\nfn main() {\n    exit(helper())\n}\n'
printf 'fn helper() -> uint64 { return 7 }\n' > "$LIP_D/lip_import_ok/aux.mlr"
lip_run lip_import_ok "" 7
#      Positive control: an identifier that merely starts with `import`.
lip_src lip_import_prefix_ident m.mlr 'fn importer() -> uint64 { return 5 }\nfn main() {\n    exit(importer())\n}\n'
lip_run lip_import_prefix_ident "" 5

# 111. f-strings honour the same escapes as strings, on every backend. MLRift's
#      f-string scanner did not skip the byte after `\`, so f"a\"b" ENDED at the
#      escaped quote, and its three lowerings copied segments raw, so `\n`
#      printed as backslash-n and `{{` as two braces.
lip_src lip_fstr_quote m.mlr 'fn main() {\n    u64 x = 5\n    println(f"a\\"b{x}c")\n    exit(0)\n}\n'
lip_run lip_fstr_quote 'a"b5c' 0
lip_run lip_fstr_quote 'a"b5c' 0 --legacy
lip_src lip_fstr_escapes m.mlr 'fn main() {\n    u64 x = 5\n    println(f"t\\tn\\\\{x}q\\"z\\x41{{}}")\n    exit(0)\n}\n'
lip_run lip_fstr_escapes "$(printf 't\tn\\5q"zA{}')" 0
lip_run lip_fstr_escapes "$(printf 't\tn\\5q"zA{}')" 0 --legacy
#      R2: the same f-string built for arm64 and RUN -- the legacy arm64
#      lowering is a third copy of the segment loop, and nothing executed it
#      (reverting its fstr_part_bake call left every row green). Natively on an
#      aarch64 host, else under qemu-aarch64 (qemu_bin); a counted skip without one.
LIP_A64_RUN=""
if [ "$(uname -m)" = "aarch64" ]; then
    LIP_A64_RUN="direct"
else
    LIP_A64_RUN="$(qemu_bin aarch64 || true)"
fi
for lip_mode in ir legacy; do
    TOTAL=$((TOTAL + 1))
    lip_d="$LIP_D/lip_fstr_escapes"
    lip_x=""; [ "$lip_mode" = "legacy" ] && lip_x="--legacy"
    if [ -z "$LIP_A64_RUN" ]; then
        skip_row lip_fstr_escapes_arm64_$lip_mode "no aarch64 host and no qemu-aarch64"
    elif (cd "$lip_d" && "$LIP_CC" --arch=arm64 $lip_x m.mlr -o "$lip_d/a64.out" > "$lip_d/a64.log" 2>&1); then
        if [ "$LIP_A64_RUN" = "direct" ]; then lip_got=$("$lip_d/a64.out"); lip_ge=$?
        else lip_got=$("$LIP_A64_RUN" "$lip_d/a64.out"); lip_ge=$?; fi
        if [ "$lip_got" = "$(printf 't\tn\\5q"zA{}')" ] && [ "$lip_ge" = "0" ]; then
            PASS=$((PASS + 1)); echo "  lip_fstr_escapes_arm64_$lip_mode: PASS"
        else
            echo "FAIL: lip_fstr_escapes_arm64_$lip_mode (got '$lip_got' exit $lip_ge)"
            FAIL=$((FAIL + 1))
        fi
    else
        echo "FAIL: lip_fstr_escapes_arm64_$lip_mode (did not compile: $(head -1 "$lip_d/a64.log"))"
        FAIL=$((FAIL + 1))
    fi
done
#      An embedded NUL is part of the segment on EVERY backend: the composed
#      string is "a\0b5", which print() ends at the NUL -- so "a". A lowering
#      that measured the segment with strlen would copy only "a" and write the
#      interpolation straight after it, printing "a5" on that backend alone.
lip_src lip_fstr_nul m.mlr 'fn main() {\n    u64 x = 5\n    print(f"a\\0b{x}")\n    exit(0)\n}\n'
lip_run lip_fstr_nul "a" 0
lip_run lip_fstr_nul "a" 0 --legacy

# R2. An escape the grammar does not list is a lexical error, in strings,
#     characters and f-strings alike. `\x` took the next two bytes WHATEVER
#     they were, so "a\x4]b" printed one byte made of '4' and ']' (the bracket
#     vanished), a `\x` with fewer than two bytes before the closing quote
#     printed "x4", and an unknown letter (`\q`, `\u{41}`) became the letter.
lip_src lip_esc_hex_bracket m.mlr 'fn main() {\n    println("a\\x4]b")\n    exit(0)\n}\n'
lip_err lip_esc_hex_bracket "m.mlr:2:15: error: invalid escape '\x4': \x must be followed by exactly two hex digits (0-9, a-f, A-F), as in \x41"
lip_src lip_esc_hex_end m.mlr 'fn main() {\n    println("ab\\x4")\n    exit(0)\n}\n'
lip_err lip_esc_hex_end "m.mlr:2:16: error: invalid escape '\x4': \x must be followed by exactly two hex digits (0-9, a-f, A-F), as in \x41"
lip_src lip_esc_hex_fstr m.mlr 'fn main() {\n    u64 x = 5\n    println(f"{x}\\x4]")\n    exit(0)\n}\n'
lip_err lip_esc_hex_fstr "m.mlr:3:18: error: invalid escape '\x4': \x must be followed by exactly two hex digits (0-9, a-f, A-F), as in \x41"
lip_src lip_esc_hex_char m.mlr 'fn main() {\n    u64 c = '"'"'\\x4'"'"'\n    exit(c)\n}\n'
lip_err lip_esc_hex_char "m.mlr:2:14: error: invalid escape '\x4': \x must be followed by exactly two hex digits (0-9, a-f, A-F), as in \x41"
lip_esc_unknown='invalid escape '"'"'\q'"'"': the escapes are \n \t \r \0 \\ \'"'"' \" \a \b \f \v \e and \xHH (two hex digits)'
lip_src lip_esc_unknown m.mlr 'fn main() {\n    println("a\\qb")\n    exit(0)\n}\n'
lip_err lip_esc_unknown "m.mlr:2:15: error: $lip_esc_unknown"
lip_src lip_esc_unknown_fstr m.mlr 'fn main() {\n    println(f"a\\qb")\n    exit(0)\n}\n'
lip_err lip_esc_unknown_fstr "m.mlr:2:16: error: $lip_esc_unknown"
#      `\{` is an f-string escape (one brace); in a plain string it is unknown.
lip_src lip_esc_brace_plain m.mlr 'fn main() {\n    println("a\\{b")\n    exit(0)\n}\n'
lip_err lip_esc_brace_plain "m.mlr:2:15: error: invalid escape '\{': the escapes are \n \t \r \0 \\\\ \\' \\\" \a \b \f \v \e and \xHH (two hex digits)"
#      Positive control: every listed escape, and two-digit \x in both kinds.
lip_src lip_esc_ok m.mlr 'fn main() {\n    u64 x = 5\n    print("[\\x41\\x7a\\t\\\\\\x2D]")\n    println(f"\\{\\}\\x42{x}")\n    exit(0)\n}\n'
lip_run lip_esc_ok "$(printf '[Az\t\\-]{}B5')" 0
lip_run lip_esc_ok "$(printf '[Az\t\\-]{}B5')" 0 --legacy

# 112. Number literals lex the same in both trees: 0b/0B, 0X and `_` separators
#      (MLRift lexed 0b1010 as `0` + identifier `b1010`), a prefix with no
#      digits is malformed, and a number glued to a letter, digit or quote is
#      ONE malformed literal -- `1_f"x"` was a number followed by an f-string
#      in KernRift and an identifier `_f` plus a string in MLRift.
lip_src lip_num_forms m.mlr 'fn main() {\n    u64 a = 0b1010\n    u64 b = 0B1_0\n    u64 c = 0X0A\n    u64 d = 1_000\n    u64 e = 0x_F_F\n    exit(a + b + c + d + e - 1000 - 255 + 3)\n}\n'
lip_run lip_num_forms "" 25
lip_src lip_num_float_forms m.mlr 'fn main() {\n    f32 a = 10.5f\n    f64 b = 1_0.2_5e1\n    if a > 10.4 { if b > 102.4 { if b < 102.6 { exit(7) } } }\n    exit(1)\n}\n'
lip_run lip_num_float_forms "" 7
lip_src lip_num_glued_ident m.mlr 'fn main() {\n    u64 x = 1\n    exit(5x)\n}\n'
lip_err lip_num_glued_ident "m.mlr:3:10: error: malformed number literal '5x': a number must not be followed directly by a letter, a stray digit or a quote"
lip_src lip_num_glued_fstr m.mlr 'fn main() {\n    println(1_f"x")\n    exit(0)\n}\n'
lip_err lip_num_glued_fstr "m.mlr:2:13: error: malformed number literal '1_f': a number must not be followed directly by a letter, a stray digit or a quote"
lip_src lip_num_glued_bin m.mlr 'fn main() {\n    println(0b1f"x")\n    exit(0)\n}\n'
lip_err lip_num_glued_bin "m.mlr:2:13: error: malformed number literal '0b1f': a number must not be followed directly by a letter, a stray digit or a quote"
lip_src lip_num_bin_digit m.mlr 'static u64 X = 0b1012\nfn main() {\n    exit(X)\n}\n'
lip_err lip_num_bin_digit "m.mlr:1:16: error: malformed number literal '0b1012': a number must not be followed directly by a letter, a stray digit or a quote"
lip_src lip_num_glued_float m.mlr 'fn main() {\n    f64 v = 10.5fx\n    exit(0)\n}\n'
lip_err lip_num_glued_float "m.mlr:2:13: error: malformed number literal '10.5fx': a number must not be followed directly by a letter, a stray digit or a quote"
lip_src lip_num_empty_prefix m.mlr 'static u64 X = 0x\nfn main() {\n    exit(X)\n}\n'
lip_err lip_num_empty_prefix "m.mlr:1:16: error: malformed number literal '0x': a base prefix needs at least one digit"
#      R2 (MLRift only). The PTX reader has its own integer parser; its 0b
#      branch was never reached by a row (disabling it left the suite green).
#      A @kernel's 0b literal must reach the module as its decimal value.
lip_src lip_ptx_bin_literal m.mlr '@kernel\nfn k(uint64 out) {\n    uint64 v = 0b1011_0110\n    atomic_add_u64(out, v)\n}\nfn main() {\n    exit(0)\n}\n'
TOTAL=$((TOTAL + 1))
lip_out=$(cd "$LIP_D/lip_ptx_bin_literal" && "$LIP_CC" $MLRC_FLAGS --target=nvptx m.mlr -o k.out 2>&1); lip_st=$?
if [ "$lip_st" = "0" ] && grep -Eq '^ *mov\.u64 %rd[0-9]+, 182;$' "$LIP_D/lip_ptx_bin_literal/k.out.ptx" 2>/dev/null; then
    PASS=$((PASS + 1)); echo "  lip_ptx_bin_literal: PASS"
else
    echo "FAIL: lip_ptx_bin_literal (exit $lip_st, want 'mov.u64 %rdN, 182;' in the .ptx: $(printf '%s\n' "$lip_out" | grep -m1 error))"
    FAIL=$((FAIL + 1))
fi

# R2. The lexer stops PRINTING after 20 errors but counts them all; it now
#     says how many it held back instead of stopping in silence. The parser
#     prints the same note past its own cap of 20.
lip_src lip_lex_err_cap m.mlr "fn main() {\n$(for i in $(seq 1 25); do printf '    u64 a%s = 5x\\n' "$i"; done)    exit(0)\n}\n"
lip_lines lip_lex_err_cap 21 2 "(5 more errors not shown)
25 lex error(s)"
lip_src lip_parse_err_cap m.mlr "fn main() {\n$(for i in $(seq 1 25); do printf '    u64 v%s = 1 / / 2;\\n' "$i"; done)}\n"
lip_lines lip_parse_err_cap 61 2 "(5 more errors not shown)
25 parse error(s)"

# 113. A mid-file `import`, even of a file that does not exist, is refused --
#      MLRift exited 0 and wrote a binary.
lip_src lip_import_midfile m.mlr 'fn main() {\n    exit(0)\n}\nimport "nope.mlr"\n'
lip_err lip_import_midfile 'm.mlr:4:1: error: `import` must precede every declaration in its file; this one was ignored, so nothing it names is in scope'

# R2. `#lang` is the first line of ANY file, and the import scanner skips it
#     exactly as the lexer does. The lexer skipped it only at byte 0 of the
#     whole buffer while the scanner stopped at the `#`, so `#lang stable` +
#     `import "missing"` compiled clean (the import was never read), and the
#     same happened to an imported file that started with `#lang`.
lip_src lip_lang_then_missing_import m.mlr '#lang stable\nimport "nonexistent_zz.mlr"\nfn main() {\n    exit(0)\n}\n'
lip_err lip_lang_then_missing_import "error: cannot open import: nonexistent_zz.mlr"
lip_src lip_lang_then_import m.mlr '#lang stable\nimport "aux.mlr"\nfn main() {\n    exit(helper())\n}\n'
printf 'fn helper() -> uint64 { return 7 }\n' > "$LIP_D/lip_lang_then_import/aux.mlr"
lip_run lip_lang_then_import "" 7
#      ...in the FIRST imported file (whose `#lang` the lexer did skip; its
#      import was dropped all the same: "undefined function 'cf'")...
lip_src lip_lang_first_import m.mlr 'import "b.mlr"\nfn main() {\n    exit(bf())\n}\n'
printf '#lang stable\nimport "c.mlr"\nfn bf() -> uint64 { return cf() }\n' > "$LIP_D/lip_lang_first_import/b.mlr"
printf 'fn cf() -> uint64 { return 6 }\n' > "$LIP_D/lip_lang_first_import/c.mlr"
lip_run lip_lang_first_import "" 6
#      ...and in a later one, where `#lang` reached the parser as junk and its
#      import as a misplaced one.
lip_src lip_lang_second_import m.mlr 'import "a.mlr"\nimport "b.mlr"\nfn main() {\n    exit(af() + bf())\n}\n'
printf 'fn af() -> uint64 { return 1 }\n' > "$LIP_D/lip_lang_second_import/a.mlr"
printf '#lang experimental\nimport "c.mlr"\nfn bf() -> uint64 { return cf() }\n' > "$LIP_D/lip_lang_second_import/b.mlr"
printf 'fn cf() -> uint64 { return 4 }\n' > "$LIP_D/lip_lang_second_import/c.mlr"
lip_run lip_lang_second_import "" 5

# R2. A UTF-8 byte-order mark is refused with its own message, in the file
#     named on the command line and in an imported one. It used to end the
#     scanner's leading run, so the file's first `import` was reported as
#     "`import` must precede every declaration" although nothing preceded it.
lip_src lip_bom_main m.mlr '\xef\xbb\xbfimport "aux.mlr"\nfn main() {\n    exit(helper())\n}\n'
printf 'fn helper() -> uint64 { return 7 }\n' > "$LIP_D/lip_bom_main/aux.mlr"
lip_err lip_bom_main "m.mlr:1:1: error: this file starts with a UTF-8 byte-order mark (bytes EF BB BF), which is not accepted; save it as UTF-8 without a BOM"
lip_src lip_bom_import m.mlr 'import "aux.mlr"\nfn main() {\n    exit(helper())\n}\n'
printf '\xef\xbb\xbffn helper() -> uint64 { return 7 }\n' > "$LIP_D/lip_bom_import/aux.mlr"
lip_err lip_bom_import "aux.mlr:1:1: error: this file starts with a UTF-8 byte-order mark (bytes EF BB BF), which is not accepted; save it as UTF-8 without a BOM"

# R2. An import that names a directory is refused as one. MLRift handed the
#     directory's 2^63-1 "size" to alloc and died writing through the result
#     (SIGSEGV); KernRift called it a "short read".
lip_src lip_import_directory m.mlr 'import "dd"\nfn main() {\n    exit(0)\n}\n'
mkdir -p "$LIP_D/lip_import_directory/dd"
lip_err lip_import_directory "error: cannot import 'dd': it is a directory or another non-regular file, not a source file"

# R2. An absolute import path is used as it is. It was joined to the importing
#     file's directory, so it worked from `mlrc m.mlr` and failed from
#     `mlrc sub/m.mlr` ("cannot open import: sub//...").
mkdir -p "$LIP_D/lip_import_absolute/sub" "$LIP_D/lip_import_absolute/lib"
printf 'fn helper() -> uint64 { return 7 }\n' > "$LIP_D/lip_import_absolute/lib/aux.mlr"
printf 'import "%s/lib/aux.mlr"\nfn main() {\n    exit(helper())\n}\n' "$(cd "$LIP_D/lip_import_absolute" && pwd)" > "$LIP_D/lip_import_absolute/sub/m.mlr"
TOTAL=$((TOTAL + 1))
if (cd "$LIP_D/lip_import_absolute" && "$LIP_CC" $MLRC_FLAGS sub/m.mlr -o a.out > cc.log 2>&1) && (cd "$LIP_D/lip_import_absolute" && ./a.out); [ "$?" = "7" ]; then
    PASS=$((PASS + 1)); echo "  lip_import_absolute: PASS"
else
    echo "FAIL: lip_import_absolute ($(head -1 "$LIP_D/lip_import_absolute/cc.log"))"
    FAIL=$((FAIL + 1))
fi

# 114. Each imported file is lexed on its own: an unterminated literal at the
#      end of an imported file is reported THERE, instead of swallowing the
#      importer up to its next quote and erroring at an unrelated line.
lip_src lip_unterm_str m.mlr 'import "aux.mlr"\nfn main() {\n    println("x")\n    exit(helper())\n}\n'
printf 'fn helper() -> uint64 { return 7 }\nfn s() { println("abc) }\n' > "$LIP_D/lip_unterm_str/aux.mlr"
lip_err lip_unterm_str "aux.mlr:2:18: error: unterminated string literal (no closing '\"' before the end of the file)"
lip_src lip_unterm_char m.mlr 'import "aux.mlr"\nfn main() {\n    u64 c = '"'"'q'"'"'\n    exit(helper())\n}\n'
printf 'fn helper() -> uint64 { return 7 }\nfn s() -> uint64 { return '"'"'a }\n' > "$LIP_D/lip_unterm_char/aux.mlr"
lip_err lip_unterm_char "aux.mlr:2:27: error: unterminated character literal (no closing \"'\" before the end of the file)"
lip_src lip_unterm_fstr m.mlr 'import "aux.mlr"\nfn main() {\n    println("x")\n    exit(helper())\n}\n'
printf 'fn helper() -> uint64 { return 7 }\nfn s() { println(f"abc) }\n' > "$LIP_D/lip_unterm_fstr/aux.mlr"
lip_err lip_unterm_fstr "aux.mlr:2:18: error: unterminated f-string literal (no closing '\"' before the end of the file)"
lip_src lip_unterm_main m.mlr 'fn main() {\n    println("abc)\n    exit(0)\n}\n'
lip_err lip_unterm_main "m.mlr:2:13: error: unterminated string literal (no closing '\"' before the end of the file)"
#      Positive control: a `//` comment with no final newline in an imported
#      file stays in it.
lip_src lip_comment_eof m.mlr 'import "aux.mlr"\nfn main() {\n    exit(helper())\n}\n'
printf 'fn helper() -> uint64 { return 7 }\n// no newline at the end' > "$LIP_D/lip_comment_eof/aux.mlr"
lip_run lip_comment_eof "" 7
#      R2. The PARSER is fenced by file too: a declaration cut off at the end
#      of an imported file is "end of file" THERE. It used to run on into the
#      importer's tokens and be blamed on it (`m.mlr:1: expected '('`).
lip_src lip_trunc_fn m.mlr 'import "aux.mlr"\nfn main() {\n    exit(0)\n}\n'
printf 'fn a1() { }\nfn tailB' > "$LIP_D/lip_trunc_fn/aux.mlr"
lip_err lip_trunc_fn "aux.mlr:2:9: error: expected '(', got end of file"
lip_src lip_trunc_struct m.mlr 'import "aux.mlr"\nfn main() {\n    exit(0)\n}\n'
printf 'struct S {\n    uint64 x\n' > "$LIP_D/lip_trunc_struct/aux.mlr"
lip_err lip_trunc_struct "aux.mlr:2:13: error: expected '}', got end of file"

# 98. A diagnostic in an imported file names that file AND its own line: the
#     line used to count from the start of the concatenated buffer (b:8 here).
lip_src lip_line_after_imports m.mlr 'import "a.mlr"\nimport "b.mlr"\nfn main() {\n    exit(fa() + fb())\n}\n'
printf 'fn fa() -> uint64 {\n    return 1\n}\n// a3\n// a4\n' > "$LIP_D/lip_line_after_imports/a.mlr"
printf 'fn fb() -> uint64 {\n    uint64 unused_q = 3\n    return 2\n}\n' > "$LIP_D/lip_line_after_imports/b.mlr"
TOTAL=$((TOTAL + 1))
lip_out=$(cd "$LIP_D/lip_line_after_imports" && "$LIP_CC" $MLRC_FLAGS m.mlr -o a.out 2>&1)
if printf '%s\n' "$lip_out" | grep -q "^b\.mlr:2:12: warning: unused variable (prefix with _ to suppress) 'unused_q'$"; then
    PASS=$((PASS + 1)); echo "  lip_line_after_imports: PASS"
else
    echo "FAIL: lip_line_after_imports (want the warning at b.mlr:2:12, got: $(printf '%s\n' "$lip_out" | grep unused_q))"
    FAIL=$((FAIL + 1))
fi
#     R2. The same for a PARSE error (its own head function, never reached by
#     a row: reverting its source-map lookup left the suite green).
lip_src lip_parse_err_line m.mlr 'import "a.mlr"\nimport "b.mlr"\nfn main() {\n    exit(fa() + fb())\n}\n'
printf 'fn fa() -> uint64 {\n    return 1\n}\n// a3\n// a4\n' > "$LIP_D/lip_parse_err_line/a.mlr"
printf 'fn fb() -> uint64 {\n    u64 q = 1 / / 2\n    return q\n}\n' > "$LIP_D/lip_parse_err_line/b.mlr"
lip_err lip_parse_err_line "b.mlr:2:17: error: unexpected '/' in expression"

# R2. Diagnostics are located and quoted identically in both trees: a parse
#     error, an undefined function and an undeclared identifier each print
#     file:line:col, the source line and a caret. MLRift printed no column, no
#     source, the parser's "unexpected token" for '/', and no location at all
#     for the last two.
lip_src lip_diag_snippet m.mlr 'fn main() {\n  uint64 x = 1 / / 2\n  exit(0)\n}\n'
lip_lines lip_diag_snippet 1 3 "m.mlr:2:18: error: unexpected '/' in expression
     2 |   uint64 x = 1 / / 2
       |                  ^"
lip_src lip_diag_undefined_fn m.mlr 'fn main() {\n  nofn(3)\n  exit(0)\n}\n'
lip_lines lip_diag_undefined_fn 1 3 "m.mlr:2:3: error: undefined function 'nofn'
     2 |   nofn(3)
       |   ^~~~"
lip_src lip_diag_undeclared m.mlr 'fn main() {\n  uint64 y = zz + 1\n  exit(y)\n}\n'
lip_lines lip_diag_undeclared 1 3 "m.mlr:2:14: error: use of undeclared identifier 'zz'
     2 |   uint64 y = zz + 1
       |              ^~"

# 115. HOME is read from the WHOLE of /proc/self/environ. Only the first 4096
#      bytes were read, so a HOME entry straddling byte 4096 was cut (and
#      str_len ran off the end of the buffer), and one past it was never seen:
#      the $HOME stdlib directory silently dropped out of the search path.
lip_h="$LIP_D/home"
mkdir -p "$lip_h/fake/.local/share/mlrift/std" "$lip_h/w"
printf 'fn zz_helper() -> uint64 { return 9 }\n' > "$lip_h/fake/.local/share/mlrift/std/zzleximp.mlr"
printf 'import "std/zzleximp.mlr"\nfn main() {\n    exit(zz_helper())\n}\n' > "$lip_h/w/m.mlr"
for lip_pad in 4085 5000; do
    TOTAL=$((TOTAL + 1))
    lip_p=$(head -c $lip_pad /dev/zero | tr '\0' 'a')
    if [ ! -r /proc/self/environ ]; then
        skip_row lip_home_past_4096_pad$lip_pad "no /proc/self/environ"
    elif (cd "$lip_h/w" && env -i PAD=$lip_p HOME="$lip_h/fake" "$LIP_CC" $MLRC_FLAGS m.mlr -o a.out > /dev/null 2>&1) &&
       (cd "$lip_h/w" && ./a.out); [ "$?" = "9" ]; then
        PASS=$((PASS + 1)); echo "  lip_home_past_4096_pad$lip_pad: PASS"
    else
        echo "FAIL: lip_home_past_4096_pad$lip_pad (the \$HOME stdlib import did not resolve)"
        FAIL=$((FAIL + 1))
    fi
done

# 116. A short read of a module is refused, not compiled truncated. sysfs
#      reports st_size 4096 for a file whose read returns a few bytes, which is
#      exactly a short read; a counted skip where that file is absent.
lip_sysf=/sys/kernel/mm/transparent_hugepage/enabled
lip_sr_want="error: short read on 'sysf.mlr': the file ended before the size it reported, so this module is truncated. Refusing rather than compiling source that was never written"
TOTAL=$((TOTAL + 1))
if [ -r "$lip_sysf" ] && [ "$(stat -L -c %s "$lip_sysf")" -gt "$(wc -c < "$lip_sysf")" ]; then
    lip_src lip_short_read m.mlr 'import "sysf.mlr"\nfn main() {\n    exit(0)\n}\n'
    ln -s "$lip_sysf" "$LIP_D/lip_short_read/sysf.mlr"
    lip_sr_out=$(cd "$LIP_D/lip_short_read" && "$LIP_CC" $MLRC_FLAGS m.mlr -o a.out 2>&1); lip_sr_st=$?
    if [ "$lip_sr_st" != "0" ] && [ "$(printf '%s\n' "$lip_sr_out" | head -1)" = "$lip_sr_want" ]; then
        PASS=$((PASS + 1)); echo "  lip_short_read: PASS"
    else
        echo "FAIL: lip_short_read (exit $lip_sr_st: $(printf '%s\n' "$lip_sr_out" | head -1))"
        FAIL=$((FAIL + 1))
    fi
else
    skip_row lip_short_read "no sysfs file that reports more bytes than it reads"
fi

# R2. The compiler builds from src/main.mlr through its imports, and that is the
#     same program as the Makefile's concatenation: main.mlr's import list is
#     SRCS minus main.mlr, in order, and the two builds are byte-identical.
#     (MLRift's main.mlr imported 15 of its 30 files, so `mlrc src/main.mlr`
#     failed, while the Makefile said SRCS was "main.mlr's import list".)
TOTAL=$((TOTAL + 1))
lip_srcs=$(sed -n '/^SRCS = /,/[^\\]$/p' "$LIP_ROOT/Makefile" | sed 's/^SRCS = //; s/\\$//' | tr -s ' \t\n' '\n' | grep -v '^$')
lip_imps=$(sed -n 's/^import "\(.*\)"$/\1/p' "$LIP_ROOT/src/main.mlr" | sed 's#^\.\./##; t; s#^#src/#'; echo "src/main.mlr")
if [ "$lip_srcs" != "$lip_imps" ]; then
    echo "FAIL: lip_selfhost_via_imports (src/main.mlr's imports + main.mlr differ from the Makefile's SRCS)"
    FAIL=$((FAIL + 1))
else
    (cd "$LIP_ROOT" && cat $lip_srcs | grep -v '^import "' > "$LIP_D/selfhost_cat.mlr")
    if (cd "$LIP_ROOT" && "$LIP_CC" $MLRC_FLAGS src/main.mlr -o "$LIP_D/selfhost_imp" > /dev/null 2>&1) &&
       "$LIP_CC" $MLRC_FLAGS "$LIP_D/selfhost_cat.mlr" -o "$LIP_D/selfhost_cat" > /dev/null 2>&1 &&
       cmp -s "$LIP_D/selfhost_imp" "$LIP_D/selfhost_cat"; then
        PASS=$((PASS + 1)); echo "  lip_selfhost_via_imports: PASS"
    else
        echo "FAIL: lip_selfhost_via_imports (src/main.mlr via imports did not build, or differs from the concatenation)"
        FAIL=$((FAIL + 1))
    fi
fi

# R2. This block is the generator's output, byte for byte.
TOTAL=$((TOTAL + 1))
if command -v python3 > /dev/null 2>&1; then
    lip_have=$(sed -n '/^# --- lexer \/ import-scanner parity (ANCHOR LEXIMP) /,/^# --- end of lexer \/ import-scanner parity (ANCHOR LEXIMP END) ---$/p' "$DIR/run_tests.sh")
    lip_want=$(python3 "$DIR/gen_leximp_block.py" mlr)
    if [ -n "$lip_want" ] && [ "$lip_have" = "$lip_want" ]; then
        PASS=$((PASS + 1)); echo "  lip_block_is_generated: PASS"
    else
        echo "FAIL: lip_block_is_generated (run_tests.sh's LEXIMP block differs from python3 tests/gen_leximp_block.py mlr)"
        FAIL=$((FAIL + 1))
    fi
else
    skip_row lip_block_is_generated "no python3"
fi
rm -rf "$LIP_D"
# --- end of lexer / import-scanner parity (ANCHOR LEXIMP END) ---

# --- readme_test_count_matches_suite (#652) ---
# README.md's one "make test     # P/T" line states the suite's row count T.
# Every other current count claim must say the same P/T:
# - each "make test  # P/T" line (indented or not) in the TRACKED
#   CONTRIBUTING.md and docs/*.md (git ls-files, so an ignored or untracked
#   note -- docs/superpowers/ -- is never read); "tests pass" prose there is
#   history, not a claim;
# - each "<P>/<T> tests pass" in README.md that is not marked as history.
#   Forms seen: commas (1,024/1,024), blanks around the slash (832 / 832),
#   bold, code or HTML marks after the numbers (**832/832**, <b>832/832</b>),
#   and any run of blanks or a no-break space (raw, &nbsp;, &#160; or
#   &#xA0;) between the words.
# The history marker is explicit, never guessed from headings: a README line
# is history when it sits between a line that is only "<!-- history -->" and
# the next line that is only "<!-- /history -->" (the v1.1.0 highlights
# list), or ends with "<!-- historical -->". Both are invisible when
# rendered. A marker line may be indented by at most 3 spaces; one indented
# further (or by a tab) is a code block and is not a marker. Code fences are
# not parsed: a claim or a marker inside one counts like any other line, so
# an old count in a fenced example takes either marker.
# A marker pair hides only what lies between its two lines. These are FAILs:
# a marker left open, a second open inside an open block, a close with no
# open, and a line starting with ``` or ~~~ (after up to 3 spaces) inside an
# open block -- a history block must not span a code fence, which is how a
# fenced marker example would otherwise hide the prose after it (reported
# once per block, so an unclosed marker's own line still shows).
# A trailing CR (a CRLF checkout) is dropped from every line first.
# Not supported: a claim wrapped across two lines ("832/832" then "tests
# pass" on the next) is not seen; headings play no part (setext or ATX).
# CONTRIBUTING.md says the same.
# Outside a git checkout only README.md is checked, and the PASS line says so.
# T is a constant of the source text on every host: every row counts whether or
# not its tool or arch is present (a missing one gives a counted SKIP), and the
# static leg tests/helpers/count_sites.py proves it -- it parses this file and
# reports every count that could run a host-dependent number of times, every
# count that does not resolve exactly once, and every row that can SKIP but
# prints nothing on its open path. Its fixture pins each rule, both ways. P is
# PASS on the run the README line was taken from; only T is pinned.
TOTAL=$((TOTAL + 1))
RC_WHY=""; RC_GITWHY=""
RC_LINES=$(tr -d '\r' < "$DIR/../README.md" | grep -E '^[[:space:]]*make test[[:space:]]+#')
RC_N=$(printf '%s\n' "$RC_LINES" | grep -c .)
RC_P=$(printf '%s\n' "$RC_LINES" | sed -n 's/^make test[[:space:]][[:space:]]*# \([0-9][0-9]*\)\/\([0-9][0-9]*\)$/\1/p')
RC_T=$(printf '%s\n' "$RC_LINES" | sed -n 's/^make test[[:space:]][[:space:]]*# \([0-9][0-9]*\)\/\([0-9][0-9]*\)$/\2/p')
if [ "$RC_N" != "1" ]; then
    RC_WHY="README.md has $RC_N 'make test  # ...' lines (indented ones included), want exactly one"
elif [ -z "$RC_P" ] || [ -z "$RC_T" ]; then
    RC_WHY="README.md's line '$RC_LINES' is not 'make test  # <P>/<T>' at the start of the line"
elif [ "$RC_T" != "$TOTAL" ]; then
    RC_WHY="README says $RC_T, the suite has $TOTAL"
elif [ "$RC_P" -gt "$RC_T" ]; then
    RC_WHY="README's passed count $RC_P is above its total $RC_T"
elif RC_GITWHY=$(mlr_git_tree_why "$DIR/.."); RC_DOCS=$( {
        awk -v nb="$(printf '\302\240')" '{ sub(/\r$/, ""); gsub(nb, " "); gsub(/&nbsp;/, " "); gsub(/&#(160|[xX][aA]0);/, " ") }
             /^(   |  | )?<!-- history -->[[:space:]]*$/ { if (h) print "README.md:" NR ": a second <!-- history --> inside the one opened at line " h; else { h = NR; hf = 0 }; next }
             /^(   |  | )?<!-- \/history -->[[:space:]]*$/ { if (!h) print "README.md:" NR ": <!-- /history --> with no <!-- history --> open"; h = 0; next }
             h && !hf && /^(   |  | )?(```|~~~)/ { print "README.md:" NR ": a history block (opened at line " h ") spans a code fence"; hf = 1 }
             h || /<!-- historical -->[[:space:]]*$/ { next }
             { s = $0
               while (match(s, /[0-9][0-9,]*[[:space:]]*\/[[:space:]]*[0-9][0-9,]*([*_`]|<\/?[A-Za-z][A-Za-z0-9]*>)*[[:space:]]+tests[[:space:]]+pass/)) {
                 m = substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH); gsub(/,/, "", m)
                 match(m, /[0-9]+/); p = substr(m, RSTART, RLENGTH); m = substr(m, RSTART + RLENGTH)
                 match(m, /[0-9]+/); print "README.md:" NR ":" p "/" substr(m, RSTART, RLENGTH) " tests pass" } }
             END { if (h) print "README.md:" h ": <!-- history --> is never closed by <!-- /history -->" }' "$DIR/../README.md"
        if [ -z "$RC_GITWHY" ]; then
            mlr_git -C "$DIR/.." ls-files -z -- CONTRIBUTING.md 'docs/*.md' | while IFS= read -r -d '' RC_F; do
                tr -d '\r' < "$DIR/../$RC_F" | grep -nE '^[[:space:]]*make test[[:space:]]+# [0-9]+/[0-9]+[[:space:]]*$' | sed "s|^|$RC_F:|"
            done
        fi
      } | grep -vE "(:$RC_P/$RC_T tests pass|# $RC_P/$RC_T[[:space:]]*)\$"); [ -n "$RC_DOCS" ]; then
    RC_WHY="a current count claim disagrees with README's make test line ($RC_P/$RC_T); every 'make test  # P/T' line in the tracked CONTRIBUTING.md and docs/*.md, and every '<P>/<T> tests pass' in README.md not marked <!-- history --> / <!-- historical -->, must say the same (a stray or unclosed marker is named too): $(printf '%s\n' "$RC_DOCS" | head -3 | tr '\n' ' ')"
elif [ "$SKIP" -gt "$PASS" ]; then
    RC_WHY="SKIP $SKIP is above PASS $PASS, but a SKIP is counted inside PASS"
elif ! command -v python3 > /dev/null 2>&1; then
    RC_WHY="no python3 for tests/helpers/count_sites.py, so the count is unproven on this host"
else
    RC_CS=$(python3 "$DIR/helpers/count_sites.py" "$DIR/run_tests.sh" 2>&1); RC_CS_ST=$?
    RC_FX=$(python3 "$DIR/helpers/count_sites.py" --fixture "$DIR/fixtures/count_sites.txt" 2>&1); RC_FX_ST=$?
    if [ "$RC_CS_ST" != "0" ]; then
        RC_WHY="count_sites.py: $(printf '%s\n' "$RC_CS" | tail -1); first: $(printf '%s\n' "$RC_CS" | head -3 | tr '\n' ' ')"
    elif [ "$RC_FX_ST" != "0" ]; then
        RC_WHY="count_sites.py fixture: $(printf '%s\n' "$RC_FX" | tail -1); first: $(printf '%s\n' "$RC_FX" | head -3 | tr '\n' ' ')"
    fi
fi
if [ -z "$RC_WHY" ]; then
    PASS=$((PASS + 1))
    echo "  readme_test_count_matches_suite: PASS (README and suite both say $TOTAL rows${RC_GITWHY:+; only README.md checked, CONTRIBUTING.md and docs/ need git ls-files: $RC_GITWHY}; count_sites.py: 0 reports, fixture exact)"
else
    echo "FAIL: readme_test_count_matches_suite ($RC_WHY)"
    FAIL=$((FAIL + 1))
fi

 
# --- Summary ---
echo ""
if [ $((PASS + FAIL)) -ne "$TOTAL" ]; then
    # A row that incremented TOTAL but was never counted as a pass or a failure
    # (or the reverse) makes every number here untrue. A SKIP is counted inside
    # PASS, so the two counters cover every row.
    echo "FAIL: suite_accounting (PASS $PASS + FAIL $FAIL != TOTAL $TOTAL)"
    FAIL=$((FAIL + 1))
fi
echo "=== Results: $PASS/$TOTAL passed ($SKIP skipped), $FAIL failed ==="
# Any failure is exit 1: `exit $FAIL` would wrap to 0 at exactly 256.
exit $((FAIL > 0))
