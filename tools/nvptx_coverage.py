#!/usr/bin/env python3
"""Per-kernel NVPTX coverage from the REAL emitter.

For every @kernel in examples/*.mlr and examples/llm/*.mlr, compile once with
--target=nvptx --nvptx-kernel=<name> and record whether that kernel emits PTX
or the first refusal. Kernel names come from the source (an `@kernel`
annotation, possibly stacked with others or separated by blank lines, then the
next `fn NAME(`); the compiler decides the status. Run from any directory:
paths are resolved against the repo root.
"""
import argparse, glob, os, re, subprocess, sys, tempfile

ANNOT = re.compile(r"@([A-Za-z_][A-Za-z0-9_]*)(\([^)]*\))?\s*")
KERNEL_ANNOT = re.compile(r"@kernel\b")

def kernels_in(path):
    """Mirror the parser (parser.mlr parse_module, `while kind == 21`):
    annotations stack, and newlines between them and `fn` are insignificant.
    So `@kernel` stays pending across blank lines and other `@...` lines, and
    annotations on the `fn` line itself (`@kernel fn NAME(`,
    `@export @kernel fn NAME(`) count too."""
    names, want = [], False
    with open(path, encoding="utf-8") as f:
        for line in f:
            s = line.split("//", 1)[0].strip()
            while True:
                m = ANNOT.match(s)
                if not m:
                    break
                if m.group(1) == "kernel":
                    want = True
                s = s[m.end():]
            if not s:
                continue
            if want:
                m = re.match(r"fn\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(", s)
                if m:
                    names.append(m.group(1))
            want = False
    # Independent count: every `@kernel` in the comment-stripped text of each
    # line, wherever it sits (`@export @kernel fn x(` included).
    with open(path, encoding="utf-8") as f:
        expected = sum(len(KERNEL_ANNOT.findall(l.split("//", 1)[0])) for l in f)
    if expected != len(names):
        print(f"nvptx_coverage: {path}: {expected} @kernel annotation(s) but "
              f"{len(names)} kernel name(s) were enumerated -- refusing to drop kernels "
              f"from the table", file=sys.stderr)
        sys.exit(2)
    return names

def classify(compiler, path, kernel):
    with tempfile.TemporaryDirectory() as td:
        out = os.path.join(td, "k")
        p = subprocess.run([compiler, "--arch=x86_64", "--emit=pe", "--target=nvptx",
                            f"--nvptx-kernel={kernel}", path, "-o", out],
                           capture_output=True, text=True)
        ptx = out + ".ptx"
        # "compiles" requires the kernel's own entry in the sidecar, so a
        # header-only sidecar can never count as success.
        if p.returncode == 0 and os.path.exists(ptx):
            with open(ptx, encoding="utf-8", errors="replace") as fh:
                if re.search(r"^\.visible \.entry " + re.escape(kernel) + r"\(", fh.read(), re.M):
                    return "compiles", "-"
            return "refused", "no .visible .entry for this kernel in the sidecar"
        if p.returncode == 0:
            # Not a refusal: a refusal exits non-zero. rc 0 with no sidecar
            # is a compiler bug and must not be filed as a blocker.
            return "refused", "compiler exited 0 but wrote no sidecar"
        m = re.search(r"unsupported construct in @kernel '[^']*': (.*)", p.stderr)
        if m:
            return "refused", m.group(1).strip().replace("\t", " ")
        first = (p.stderr.strip().splitlines() or ["(no stderr)"])[0]
        return "refused", "host: " + first.replace("\t", " ")

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--compiler", required=True)
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    compiler = os.path.abspath(a.compiler)
    out_path = os.path.abspath(a.out)
    # Everything below is relative to the repo root, so the tool works from
    # any cwd and the `file` column keeps its `examples/...` spelling.
    os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
    classes = {}
    with open("tests/nvptx/faithful.tsv", encoding="utf-8") as f:
        next(f)
        for line in f:
            fpath, k, v = line.rstrip("\n").split("\t")
            classes[(fpath, k)] = v
    files = sorted(glob.glob("examples/*.mlr") + glob.glob("examples/llm/*.mlr"))
    rows = []
    for path in files:
        for k in kernels_in(path):
            st, why = classify(compiler, path, k)
            rows.append((path, k, st, why, classes.get((path, k), "unknown")))
    if not rows:
        print("nvptx_coverage: found no kernels -- refusing to write an empty table", file=sys.stderr)
        sys.exit(2)
    # A typo in faithful.tsv would otherwise silently demote a kernel to unknown.
    enumerated = set((r[0], r[1]) for r in rows)
    stray = sorted(key for key in classes if key not in enumerated)
    if stray:
        for fpath, k in stray:
            print(f"nvptx_coverage: tests/nvptx/faithful.tsv key {fpath}\t{k} matches no enumerated @kernel",
                  file=sys.stderr)
        sys.exit(2)
    with open(out_path, "w", encoding="utf-8") as f:
        f.write("file\tkernel\tstatus\tfirst_blocker\tclass\n")
        for r in rows:
            f.write("\t".join(r) + "\n")

if __name__ == "__main__":
    main()
