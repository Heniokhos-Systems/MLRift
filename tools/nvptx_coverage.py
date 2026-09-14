#!/usr/bin/env python3
"""Per-kernel NVPTX coverage from the REAL emitter.

For every @kernel in examples/*.mlr and examples/llm/*.mlr, compile once with
--target=nvptx --nvptx-kernel=<name> and record whether that kernel emits PTX
or the first refusal. Kernel names come from the source (a line that is exactly
`@kernel`, then the next `fn NAME(`); the compiler decides the status.
"""
import argparse, glob, os, re, subprocess, sys, tempfile

def kernels_in(path):
    names, want = [], False
    with open(path, encoding="utf-8") as f:
        for line in f:
            s = line.strip()
            if s.startswith("//"):
                continue
            if s == "@kernel":
                want = True
                continue
            if want:
                m = re.match(r"fn\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(", s)
                if m:
                    names.append(m.group(1))
                want = False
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
            st, why = classify(a.compiler, path, k)
            rows.append((path, k, st, why, classes.get((path, k), "unknown")))
    if not rows:
        print("nvptx_coverage: found no kernels -- refusing to write an empty table", file=sys.stderr)
        sys.exit(2)
    with open(a.out, "w", encoding="utf-8") as f:
        f.write("file\tkernel\tstatus\tfirst_blocker\tclass\n")
        for r in rows:
            f.write("\t".join(r) + "\n")

if __name__ == "__main__":
    main()
