#!/usr/bin/env python3
"""Falsification sweep for tests/float_static_bits.mlr.

A gate you have not seen FAIL is not known to work. This script perturbs
EVERY expected value in the bit-pattern gate, one at a time, across all four
backend configurations, and requires each perturbation to turn the gate red.
A row whose perturbation changes nothing is INERT: it is passing for a reason
other than the one it claims, and the sweep exits non-zero naming it.

WHY THIS FILE IS IN THE TREE. It was originally run from a session scratch
directory and reported in a review as "196 perturbations, zero inert". That
claim was true but unreproducible -- the tool lived only in a session that had
ended, so the next reader would have had to rewrite it to check the gate.
A falsification tool that is not committed is a claim, not a check.

WHY EACH PERTURBATION ASSERTS THREE THINGS. An earlier hand-written sweep used
`sed` with quoting that silently matched nothing, so the "perturbed" build was
byte-identical to the clean one and the sweep reported PASS -- a vacuous
FALSIFICATION, which is worse than a vacuous gate because it makes a real gate
look proven. Every perturbation here therefore requires:
    1. a non-zero exit code,
    2. the FLOAT_STATIC_BITS FAIL marker on stdout, and
    3. the perturbed row's own id in the failure output.
(3) is what catches a perturbation that did not land: if the edit had no
effect, some OTHER row would have to fail for (1) and (2) to hold, and the id
check rejects that.

It also asserts up front that the UNPERTURBED file passes in all four configs,
so a later FAIL is attributable to the perturbation rather than to a baseline
that was already broken.

Usage:  python3 tests/perturb_float_static_bits.py [path-to-mlrc]
Default mlrc is ./build/mlrc relative to the repository root.

Requires qemu-aarch64-static or qemu-aarch64 for the two arm64
configurations; if neither is present, those two are skipped and the script
says so rather than quietly halving its own coverage.
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
GATE = os.path.join(HERE, "float_static_bits.mlr")
MARKER_OK = b"FLOAT_STATIC_BITS OK"
MARKER_FAIL = b"FLOAT_STATIC_BITS FAIL"


def configs():
    out = [("x86_64 ir", ["--arch=x86_64"], []),
           ("x86_64 legacy", ["--arch=x86_64", "--legacy"], [])]
    qemu = shutil.which("qemu-aarch64-static") or shutil.which("qemu-aarch64")
    if qemu:
        out += [("arm64 ir", ["--arch=arm64"], [qemu]),
                ("arm64 legacy", ["--arch=arm64", "--legacy"], [qemu])]
    else:
        print("WARNING: neither qemu-aarch64-static nor qemu-aarch64 found "
              "-- the two arm64 configurations are NOT covered by this run.",
              file=sys.stderr)
    return out


def build_and_run(mlrc, flags, runner, src, workdir):
    binp = os.path.join(workdir, "p.bin")
    if os.path.exists(binp):
        os.unlink(binp)
    c = subprocess.run([mlrc] + flags + [src, "-o", binp],
                       capture_output=True)
    if c.returncode != 0:
        return None, c.stderr
    os.chmod(binp, 0o755)
    r = subprocess.run(runner + [binp], capture_output=True)
    return r, None


def main():
    mlrc = sys.argv[1] if len(sys.argv) > 1 else os.path.join(REPO, "build", "mlrc")
    if not os.access(mlrc, os.X_OK):
        print(f"perturb: compiler not found or not executable: {mlrc}", file=sys.stderr)
        return 2
    lines = open(GATE).read().split("\n")
    rows = [i for i, l in enumerate(lines) if re.match(r"\s*check\(\d+,", l)]
    if not rows:
        print("perturb: no check() rows found -- the gate has changed shape "
              "and this sweep would be vacuous", file=sys.stderr)
        return 2
    cfgs = configs()
    work = tempfile.mkdtemp(prefix="mlr_perturb_")
    try:
        # Baseline: the unperturbed gate must PASS everywhere, or a later FAIL
        # proves nothing about the perturbation.
        for name, flags, runner in cfgs:
            r, err = build_and_run(mlrc, flags, runner, GATE, work)
            if r is None:
                print(f"perturb: baseline does not COMPILE under {name}\n"
                      f"{err.decode(errors='replace')[-400:]}", file=sys.stderr)
                return 2
            if r.returncode != 0 or MARKER_OK not in r.stdout:
                print(f"perturb: baseline does not PASS under {name} "
                      f"(rc={r.returncode}) -- fix the gate before trusting "
                      f"this sweep", file=sys.stderr)
                return 2
        print(f"baseline: {GATE} passes in all {len(cfgs)} configurations")

        inert = []
        total = 0
        src = os.path.join(work, "p.mlr")
        for i in rows:
            m = re.match(r"(\s*check\((\d+),.*,\s*)(\d+)(\).*)$", lines[i])
            if not m:
                print(f"perturb: unparsable check row: {lines[i].strip()}", file=sys.stderr)
                return 2
            rowid = m.group(2)
            want = int(m.group(3))
            # Stay inside u64: perturb downward unless the value is 0.
            bad = 1 if want == 0 else want - 1
            pert = list(lines)
            pert[i] = m.group(1) + str(bad) + m.group(4)
            open(src, "w").write("\n".join(pert))
            for name, flags, runner in cfgs:
                r, err = build_and_run(mlrc, flags, runner, src, work)
                total += 1
                if r is None:
                    inert.append((rowid, name, "perturbed file did not compile"))
                    continue
                named = (f"  row {rowid} ".encode() in r.stdout)
                if not (r.returncode != 0 and MARKER_FAIL in r.stdout and named):
                    inert.append((rowid, name,
                                  f"rc={r.returncode} marker={MARKER_FAIL in r.stdout} "
                                  f"row-named={named}"))
        print(f"perturbations: {total} ({len(rows)} rows x {len(cfgs)} configs)")
        if inert:
            print(f"INERT ROWS: {len(inert)} -- these do not fail when their "
                  f"expected value is changed:")
            for row, cfg, why in inert:
                print(f"  row {row} [{cfg}]: {why}")
            print("PERTURB: FAIL")
            return 1
        print("INERT ROWS: 0")
        print("PERTURB: PASS")
        return 0
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
