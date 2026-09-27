#!/usr/bin/env python3
"""Fence checker for docs/LANGUAGE.md: every code sample in the language
reference either actually compiles (and, where the doc claims output, runs
and matches it), or is recorded as exempt with a written reason. This is the
thing that stops the reference from rotting silently the way it had before:
a doc claim is worth nothing if nothing ever tries to run it.

Every fenced code block in docs/LANGUAGE.md is preceded by an HTML comment
naming it: `<!-- fence: some-label -->`. This script cross-checks that
naming against a manifest (tests/golden/language_md_fences.tsv, keyed by
that label, never by index or line number -- a positional key breaks
silently the moment an edit shifts the file, exempting whatever fence
happens to land on the old index instead of failing loudly). Every fence
either RUNS (one of seven execution modes below) or is recorded as one of
five EXEMPT classes with a required, written reason:

  elided       -- the fence's own text contains a literal `...` placeholder
                  and cannot be compiled as written (budget 5)
  extern-link  -- needs an external link step (a separate `sh` fence shows
                  the real recipe); not runnable via a plain single-file
                  compile (budget 2)
  not-mlrift   -- the fence's content is not source code at all: example
                  CLI/program output, a byte-layout table, third-party glue
                  code in another language
  placeholder  -- the fence is illustrative pseudocode/grammar-template
                  text (ALL-CAPS type-position placeholders like TYPE /
                  RETURN_TYPE with no real declaration, or an import naming
                  a file presented as "your own project file" that does not
                  exist in this repo) that was never meant to compile
                  verbatim, confirmed by trying to compile it as written
                  (budget 3)
  amd-only     -- needs `--target=amdgpu-native`, which this checker never
                  invokes (no real hardware dispatch from a doc-verification
                  script)

A class with a numeric budget (see BUDGETS below) can only exceed it via an
explicit, on-disk override in tests/golden/language_md_fence_budget_overrides.tsv
that states why -- never silently, and never by just editing the number here.

Invariant: executed + exempt == total fences. Exit non-zero if that fails,
if any executed block fails, if an exempt class exceeds its budget without
an override, or if the fence set and the manifest disagree (a fence with no
manifest row, or a manifest row with no matching fence).

Usage:
    scripts/doc_fence_check.py [--doc PATH] [--manifest PATH] [--preambles PATH]
                                [--sh-fixtures DIR] [--mlrc PATH] [--mlr PATH]
                                [--keep-workdir] [-v]

To regenerate the manifest after adding/removing a fence: add a
`<!-- fence: your-label -->` comment above the new fence and a matching row
to tests/golden/language_md_fences.tsv (columns: label, mode, arch,
preamble_ref, expect_stdout, note); this script has no auto-generation mode
by design, since classifying a fence's execution mode is a judgment call a
human should make once, not something to re-derive every run.
"""
from __future__ import annotations

import argparse
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent

LABEL_COMMENT_RE = re.compile(r"^<!--\s*fence:\s*([A-Za-z0-9_-]+)\s*-->\s*$")

EXEMPT_CLASSES = {"elided", "extern-link", "not-mlrift", "placeholder", "amd-only"}
EXEC_MODES = {
    "whole-program",
    "fragment-wrapped",
    "top-level-decl",
    "arch-asm",
    "freestanding",
    "gpu-static",
    "sh-executed",
}
BUDGETS = {"elided": 5, "extern-link": 2, "placeholder": 3}

MANIFEST_COLUMNS = ["label", "mode", "arch", "preamble_ref", "expect_stdout", "note"]

# expect_stdout syntax: either literal expected stdout (implies exit code 0),
# or "rc=<N>" / "rc=<N>;<literal expected stdout>" when a block's documented
# behaviour is to exit with a specific non-zero code (e.g. `exit(max_t(3,42))`
# in generic-max-t legitimately exits 42 -- that is the block's point, not a
# failure).
RC_PREFIX_RE = re.compile(r"^rc=(\d+)(?:;(.*))?$", re.DOTALL)


def parse_expect_stdout(expect_stdout):
    """Return (expected_rc, expected_stdout_or_None)."""
    if not expect_stdout:
        return 0, None
    m = RC_PREFIX_RE.match(expect_stdout)
    if m:
        rc = int(m.group(1))
        stdout = m.group(2)
        if stdout is not None:
            stdout = stdout.replace("\\n", "\n").replace("\\t", "\t")
        return rc, stdout
    return 0, expect_stdout.replace("\\n", "\n").replace("\\t", "\t")

# ---------------------------------------------------------------------------
# sh-executed mode: fixed substitution/skip tables. These are testing
# infrastructure (how to make a *placeholder* filename in a shown command
# line into something runnable), not content facts about the document, so
# they live in the script rather than the manifest.

SH_FILE_SUBST = {
    "<file.mlr>": "f.mlr",
    "kernel.mlr": "f.mlr",
    "prog.mlr": "f.mlr",
    "file.mlr": "f.mlr",  # must come after the angle-bracket form above
}

# (label, substring-or-None, reason). substring None means "skip every line
# in this fence". Matched against the line AFTER file substitution.
SH_SKIP_RULES = [
    (
        "lc-promote-deprecate-reject",
        None,
        "mutates the living-compiler proposal registry (.kernrift/proposals) in the "
        "invoking directory; with the literal placeholder <name> the command exits 0 "
        "and writes real governance state (measured), so it is recorded as "
        "destructive and not run for real, same as an unrunnable sh line",
    ),
    (
        "extern-libc-link-recipes",
        "clang extern_libc",
        "no macOS SDK / Mach-O linker on this Linux host; the mlrc --target=macos "
        "--emit=obj line above IS executed and produces a real Mach-O object",
    ),
    (
        "extern-libc-link-recipes",
        "link extern_libc.obj",
        "MSVC link.exe is not present on this host; /usr/bin/link here is GNU "
        "coreutils' hardlink tool, not a linker; the mlrc --target=windows --emit=obj "
        "line above IS executed and produces a real COFF object",
    ),
]


class Fail(Exception):
    def __init__(self, label: str, mode: str, detail: str):
        self.label = label
        self.mode = mode
        self.detail = detail
        super().__init__(f"{label} [{mode}]: {detail}")


# ---------------------------------------------------------------------------
# Parsing

def parse_doc(path: Path):
    """Return an ordered list of {label, tag, content(list[str]), start, end}."""
    lines = path.read_text().split("\n")
    fences = []
    i = 0
    n = len(lines)
    while i < n:
        if lines[i].startswith("```"):
            tag = lines[i][3:].strip()
            start = i
            j = i + 1
            content = []
            while j < n and not lines[j].startswith("```"):
                content.append(lines[j])
                j += 1
            if j >= n:
                raise SystemExit(f"{path}:{start+1}: unterminated fence")
            end = j
            if start == 0 or not LABEL_COMMENT_RE.match(lines[start - 1]):
                raise SystemExit(
                    f"{path}:{start+1}: fence (tag={tag!r}) has no "
                    f"'<!-- fence: LABEL -->' comment immediately above it"
                )
            label = LABEL_COMMENT_RE.match(lines[start - 1]).group(1)
            fences.append(
                {"label": label, "tag": tag, "content": content, "start": start + 1, "end": end + 1}
            )
            i = j + 1
            continue
        i += 1
    return fences


def parse_manifest(path: Path):
    rows = {}
    order = []
    with open(path) as f:
        header_line = f.readline().rstrip("\n")
        header = header_line.split("\t")
        if header != MANIFEST_COLUMNS:
            raise SystemExit(f"{path}: header {header!r} != expected {MANIFEST_COLUMNS!r}")
        for lineno, raw in enumerate(f, start=2):
            line = raw.rstrip("\n")
            if not line:
                continue
            parts = line.split("\t")
            if len(parts) != len(header):
                raise SystemExit(
                    f"{path}:{lineno}: expected {len(header)} tab-separated columns, "
                    f"got {len(parts)}: {line!r}"
                )
            row = dict(zip(header, parts))
            label = row["label"]
            if label in rows:
                raise SystemExit(f"{path}:{lineno}: duplicate label {label!r}")
            rows[label] = row
            order.append(label)
    return rows, order


PREAMBLE_START_RE = re.compile(r"^//\s*===\s*preamble:\s*([A-Za-z0-9_-]+)\s*===\s*$")
PREAMBLE_END_RE = re.compile(r"^//\s*===\s*end\s*===\s*$")
SECTION_MARKERS = {"// @import": "import", "// @top": "top", "// @local": "local"}


def parse_preambles(path: Path):
    blocks = {}
    if not path.exists():
        return blocks
    lines = path.read_text().split("\n")
    i = 0
    n = len(lines)
    while i < n:
        m = PREAMBLE_START_RE.match(lines[i])
        if m:
            name = m.group(1)
            i += 1
            sec = "local"
            block = {"import": [], "top": [], "local": []}
            while i < n and not PREAMBLE_END_RE.match(lines[i]):
                stripped = lines[i].strip()
                if stripped in SECTION_MARKERS:
                    sec = SECTION_MARKERS[stripped]
                else:
                    block[sec].append(lines[i])
                i += 1
            if i >= n:
                raise SystemExit(f"{path}: unterminated preamble block {name!r}")
            if name in blocks:
                raise SystemExit(f"{path}: duplicate preamble block {name!r}")
            blocks[name] = block
            i += 1
            continue
        i += 1
    return blocks


# ---------------------------------------------------------------------------
# Source builders

def split_imports(lines):
    imports = [l for l in lines if l.strip().startswith('import "')]
    rest = [l for l in lines if not l.strip().startswith('import "')]
    return imports, rest


def build_fragment_source(fragment_lines, preamble_block):
    pre_imports = preamble_block["import"] if preamble_block else []
    pre_top = preamble_block["top"] if preamble_block else []
    pre_local = preamble_block["local"] if preamble_block else []
    frag_imports, frag_rest = split_imports(fragment_lines)

    out = []
    out += pre_imports
    out += frag_imports
    if pre_imports or frag_imports:
        out.append("")
    out += pre_top
    if pre_top:
        out.append("")
    out.append("fn main() {")
    out += pre_local
    out += frag_rest
    out.append("    exit(0)")
    out.append("}")
    return "\n".join(out) + "\n"


DECL_LHS_RE = re.compile(r"^(?P<type>[A-Za-z_][\w\[\]]*)\s+(?P<name>[A-Za-z_]\w*)\s*=")


def build_fragment_source_uniquified(fragment_lines, preamble_block):
    """Fallback for fragments whose lines are independent one-liner examples
    that happen to reuse the same result-variable name for brevity (e.g.
    `u64 old = atomic_cas(...)`, then `u64 old = atomic_add(...)`, six times
    in a row -- each value is illustrative and never read again). MLRift has
    flat scoping (no per-block scope: confirmed separately -- a bare `{ }`
    does not open a new scope), so naively concatenating them is a genuine
    'redefinition of variable in same scope' error, not a doc bug and not
    fixable by nesting. Fix: give every *repeat* declaration of the same
    name a numbered suffix (`old` -> `old__2`, `old__3`, ...) so the
    generated program still runs as one flat `fn main`, in the original
    order, with every other identifier (e.g. a value declared once and read
    by a later line, like `v` here) untouched.
    """
    seen_counts = {}

    def uniquify(line):
        m = DECL_LHS_RE.match(line.strip())
        if not m:
            return line
        name = m.group("name")
        seen_counts[name] = seen_counts.get(name, 0) + 1
        if seen_counts[name] == 1:
            return line
        new_name = f"{name}__{seen_counts[name]}"
        # Replace only the declaration site (first occurrence of the bare
        # name after the type keyword) -- the value is illustrative and not
        # referenced again by a later line in any of this document's
        # fragments, which is what makes this transform safe here.
        return line.replace(f"{m.group('type')} {name} =", f"{m.group('type')} {new_name} =", 1)

    frag_imports, frag_rest = split_imports(fragment_lines)
    uniquified_rest = [uniquify(l) for l in frag_rest]
    return build_fragment_source(frag_imports + uniquified_rest, preamble_block)


def build_topleveldecl_source(fragment_lines):
    return "\n".join(fragment_lines) + "\n\nfn main() {\n    exit(0)\n}\n"


def build_verbatim_source(fragment_lines):
    return "\n".join(fragment_lines) + "\n"


# ---------------------------------------------------------------------------
# Process helpers

def run_cmd(argv, cwd=None, timeout=30):
    try:
        p = subprocess.run(argv, cwd=cwd, capture_output=True, timeout=timeout, text=True)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return -1, "", f"TIMEOUT after {timeout}s: {' '.join(argv)}"
    except FileNotFoundError as e:
        return -1, "", f"executable not found: {e}"


def compile_and_run(mlrc, src_path, arch, out_path, extra_flags=None, run=True, timeout=30, expect_rc=0):
    cmd = [mlrc, str(src_path), f"--arch={arch}"] + (extra_flags or []) + ["-o", str(out_path)]
    rc, out, err = run_cmd(cmd, timeout=timeout)
    if rc != 0:
        return {"ok": False, "stage": "compile", "rc": rc, "stdout": out, "stderr": err, "cmd": cmd}
    if not run:
        return {"ok": True, "stage": "compile-only", "cmd": cmd}
    rc2, out2, err2 = run_cmd([str(out_path)], timeout=timeout)
    if rc2 != expect_rc:
        return {"ok": False, "stage": "run", "rc": rc2, "stdout": out2, "stderr": err2, "cmd": cmd}
    return {"ok": True, "stage": "run", "stdout": out2, "stderr": err2, "cmd": cmd}


def sh_lines(content):
    out = []
    for l in content:
        s = l.strip()
        if not s or s.startswith("#"):
            continue
        if "#" in s:
            s = s.split("#", 1)[0].strip()
        if not s:
            continue
        out.append(s)
    return out


def check_sh(label, fence, row, args, tmpdir):
    lines = sh_lines(fence["content"])
    fixtures = args.sh_fixtures
    shutil.copy(fixtures / "stub.mlr", tmpdir / "f.mlr")
    extern_fixture = fixtures / "extern_libc_stub.mlr"
    if extern_fixture.exists():
        shutil.copy(extern_fixture, tmpdir / "extern_libc.mlr")

    if label == "cli-mlr-runner":
        rc, out, err = run_cmd([args.mlrc, "f.mlr", "-o", "program.mlrbo"], cwd=tmpdir)
        if rc != 0:
            raise Fail(label, "sh-executed", f"setup (build program.mlrbo) failed rc={rc}: {err}")

    executed = 0
    skipped = 0
    transcript = []
    for line in lines:
        subst_line = line
        for placeholder, real in SH_FILE_SUBST.items():
            subst_line = subst_line.replace(placeholder, real)

        skip_reason = None
        for (rlabel, substr, reason) in SH_SKIP_RULES:
            if rlabel == label and (substr is None or substr in subst_line):
                skip_reason = reason
                break
        if skip_reason:
            skipped += 1
            transcript.append(f"SKIP  {line}\n      reason: {skip_reason}")
            continue

        argv = shlex.split(subst_line)
        if not argv:
            continue
        if argv[0] == "mlrc":
            argv[0] = args.mlrc
        elif argv[0] == "mlr":
            argv[0] = args.mlr
        rc, out, err = run_cmd(argv, cwd=tmpdir)
        transcript.append(f"RUN   {line}\n      -> exit={rc}")
        if rc != 0:
            raise Fail(
                label,
                "sh-executed",
                f"line failed (rc={rc}): {line}\ncmd={argv}\nstdout={out}\nstderr={err}\n\n"
                + "\n".join(transcript),
            )
        executed += 1

    if skipped and not row.get("note"):
        raise Fail(label, "sh-executed", "lines were skipped but manifest 'note' is empty")
    return {"executed": executed, "skipped": skipped, "transcript": transcript}


# ---------------------------------------------------------------------------
# Row checking

def check_exec_row(row, fence, args, workdir, preambles):
    label = row["label"]
    mode = row["mode"]
    arch = row.get("arch") or "x86_64"
    tmpdir = Path(tempfile.mkdtemp(prefix=f"{label}-", dir=workdir))
    src_path = tmpdir / f"{label}.mlr"
    out_path = tmpdir / "out"

    if mode == "whole-program":
        expect_rc, want_stdout = parse_expect_stdout(row.get("expect_stdout", ""))
        src_path.write_text(build_verbatim_source(fence["content"]))
        res = compile_and_run(args.mlrc, src_path, arch, out_path, expect_rc=expect_rc)
        if not res["ok"]:
            raise Fail(
                label, mode,
                f"{res['stage']} failed rc={res.get('rc')} (wanted {expect_rc})\nstderr:\n{res.get('stderr','')}",
            )
        if want_stdout is not None and res["stdout"] != want_stdout:
            raise Fail(label, mode, f"stdout mismatch: got {res['stdout']!r} want {want_stdout!r}")
        return {"detail": f"compiled+ran under --arch={arch} (expect_rc={expect_rc})"}

    if mode == "fragment-wrapped":
        preamble_ref = row.get("preamble_ref") or None
        pblock = preambles.get(preamble_ref) if preamble_ref else None
        if preamble_ref and pblock is None:
            raise Fail(label, mode, f"preamble_ref {preamble_ref!r} not found in preambles file")
        src = build_fragment_source(fence["content"], pblock)
        src_path.write_text(src)
        res = compile_and_run(args.mlrc, src_path, arch, out_path)
        if not res["ok"] and res["stage"] == "compile" and "redefinition of variable in same scope" in res.get("stderr", ""):
            # Auto-recovery: independent one-liner examples that happen to
            # reuse the same result-variable name. See
            # build_fragment_source_uniquified's docstring.
            src = build_fragment_source_uniquified(fence["content"], pblock)
            src_path.write_text(src)
            res = compile_and_run(args.mlrc, src_path, arch, out_path)
            if not res["ok"]:
                raise Fail(
                    label, mode,
                    f"{res['stage']} failed rc={res.get('rc')} even after redeclaration-uniquifying "
                    f"fallback\nstderr:\n{res.get('stderr','')}\n--- generated source ---\n{src}",
                )
            return {"detail": f"wrapped(uniquified redeclarations)+compiled+ran under --arch={arch}"}
        if not res["ok"]:
            raise Fail(
                label, mode,
                f"{res['stage']} failed rc={res.get('rc')}\nstderr:\n{res.get('stderr','')}\n"
                f"--- generated source ---\n{src}",
            )
        return {"detail": f"wrapped+compiled+ran under --arch={arch}"}

    if mode == "top-level-decl":
        src = build_topleveldecl_source(fence["content"])
        src_path.write_text(src)
        res = compile_and_run(args.mlrc, src_path, arch, out_path)
        if not res["ok"]:
            raise Fail(label, mode, f"{res['stage']} failed rc={res['rc']}\nstderr:\n{res.get('stderr','')}")
        return {"detail": f"declared+trivial-main compiled+ran under --arch={arch}"}

    if mode == "arch-asm":
        src_path.write_text(build_verbatim_source(fence["content"]))
        res = compile_and_run(args.mlrc, src_path, arch, out_path)
        if not res["ok"]:
            raise Fail(label, mode, f"{res['stage']} failed rc={res['rc']}\nstderr:\n{res.get('stderr','')}")
        return {"detail": f"compiled+ran under --arch={arch}"}

    if mode == "freestanding":
        src_path.write_text(build_verbatim_source(fence["content"]))
        res = compile_and_run(args.mlrc, src_path, arch, out_path, extra_flags=["--freestanding"], run=False)
        if not res["ok"]:
            raise Fail(label, mode, f"compile failed rc={res['rc']}\nstderr:\n{res.get('stderr','')}")
        return {"detail": f"compiled (not run) under --freestanding --arch={arch}"}

    if mode == "gpu-static":
        src_path.write_text(build_verbatim_source(fence["content"]))
        res = compile_and_run(args.mlrc, src_path, arch, out_path, extra_flags=["--target=nvptx"], run=False)
        if not res["ok"]:
            raise Fail(label, mode, f"compile failed rc={res['rc']}\nstderr:\n{res.get('stderr','')}")
        return {"detail": f"emitted (not run) under --arch={arch} --target=nvptx"}

    if mode == "sh-executed":
        return check_sh(label, fence, row, args, tmpdir)

    raise Fail(label, mode, f"unknown execution mode {mode!r}")


def parse_budget_overrides(path: Path):
    """Optional file: class<TAB>allowed<TAB>reason. Lets an exempt class
    exceed its numeric budget only with a written, on-disk reason -- never
    silently by editing BUDGETS above. See
    tests/golden/language_md_fence_budget_overrides.tsv itself for the
    current overrides and why each one is needed."""
    overrides = {}
    if not path.exists():
        return overrides
    with open(path) as f:
        header = f.readline().rstrip("\n").split("\t")
        if header != ["class", "allowed", "reason"]:
            raise SystemExit(f"{path}: header {header!r} != ['class','allowed','reason']")
        for lineno, raw in enumerate(f, start=2):
            line = raw.rstrip("\n")
            if not line:
                continue
            parts = line.split("\t", 2)
            if len(parts) != 3:
                raise SystemExit(f"{path}:{lineno}: expected 3 tab-separated columns: {line!r}")
            cls, allowed, reason = parts
            if cls not in BUDGETS:
                raise SystemExit(f"{path}:{lineno}: {cls!r} is not a budgeted class {sorted(BUDGETS)}")
            if not reason.strip():
                raise SystemExit(f"{path}:{lineno}: override for {cls!r} has an empty reason")
            overrides[cls] = (int(allowed), reason)
    return overrides


def check_exempt_row(row, fence):
    label = row["label"]
    cls = row["mode"]
    note = row.get("note", "")
    if not note:
        raise Fail(label, cls, "exempt row is missing a required 'note' reason")
    return {"detail": f"exempt: {cls}"}


# ---------------------------------------------------------------------------
# Main

def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--doc", default=str(REPO_ROOT / "docs/LANGUAGE.md"))
    ap.add_argument("--manifest", default=str(REPO_ROOT / "tests/golden/language_md_fences.tsv"))
    ap.add_argument("--preambles", default=str(REPO_ROOT / "tests/golden/language_md_preambles.mlr"))
    ap.add_argument("--sh-fixtures", default=str(REPO_ROOT / "tests/golden/language_md_sh_fixtures"))
    ap.add_argument(
        "--budget-overrides",
        default=str(REPO_ROOT / "tests/golden/language_md_fence_budget_overrides.tsv"),
    )
    ap.add_argument("--mlrc", default=str(REPO_ROOT / "build/mlrc"))
    ap.add_argument("--mlr", default=str(REPO_ROOT / "build/mlr"))
    ap.add_argument("--keep-workdir", action="store_true")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args()

    args.mlrc = str(Path(args.mlrc).resolve())
    args.mlr = str(Path(args.mlr).resolve())
    args.sh_fixtures = Path(args.sh_fixtures).resolve()

    doc_path = Path(args.doc)
    manifest_path = Path(args.manifest)
    preambles_path = Path(args.preambles)

    fences = parse_doc(doc_path)
    manifest_rows, manifest_order = parse_manifest(manifest_path)
    preambles = parse_preambles(preambles_path)

    fence_labels = [f["label"] for f in fences]
    fence_label_set = set(fence_labels)
    manifest_label_set = set(manifest_rows)

    hard_errors = []

    dup = [l for l in fence_labels if fence_labels.count(l) > 1]
    if dup:
        hard_errors.append(f"duplicate fence label(s) in {doc_path}: {sorted(set(dup))}")

    no_manifest = fence_label_set - manifest_label_set
    for lbl in sorted(no_manifest):
        hard_errors.append(f"FAIL fence with no manifest row: {lbl!r}")

    no_fence = manifest_label_set - fence_label_set
    for lbl in sorted(no_fence):
        hard_errors.append(f"FAIL manifest row with no matching fence: {lbl!r}")

    if hard_errors:
        for e in hard_errors:
            print(e, file=sys.stderr)
        print(f"\n{len(hard_errors)} structural error(s); no rows were run.", file=sys.stderr)
        return 1

    workdir = Path(tempfile.mkdtemp(prefix="doc_fence_check-"))
    fences_by_label = {f["label"]: f for f in fences}

    mode_counts = {}
    exempt_counts = {}
    failures = []
    passes = []

    for label in fence_labels:  # doc order
        row = manifest_rows[label]
        mode = row["mode"]
        fence = fences_by_label[label]
        if mode in EXEC_MODES:
            mode_counts[mode] = mode_counts.get(mode, 0) + 1
            try:
                info = check_exec_row(row, fence, args, workdir, preambles)
                passes.append((label, mode, info.get("detail", "")))
                if args.verbose:
                    print(f"PASS  {label:40s} [{mode}] {info.get('detail','')}")
            except Fail as e:
                failures.append(e)
                print(f"FAIL  {label:40s} [{mode}] {e.detail}", file=sys.stderr)
        elif mode in EXEMPT_CLASSES:
            exempt_counts[mode] = exempt_counts.get(mode, 0) + 1
            try:
                info = check_exempt_row(row, fence)
                passes.append((label, mode, info.get("detail", "")))
                if args.verbose:
                    print(f"EXEMPT {label:39s} [{mode}]")
            except Fail as e:
                failures.append(e)
                print(f"FAIL  {label:40s} [{mode}] {e.detail}", file=sys.stderr)
        else:
            e = Fail(label, mode, f"unrecognized mode {mode!r} (not an execution mode or exempt class)")
            failures.append(e)
            print(f"FAIL  {label:40s} {e.detail}", file=sys.stderr)

    total_executed = sum(mode_counts.values())
    total_exempt = sum(exempt_counts.values())
    total = len(fence_labels)

    overrides = parse_budget_overrides(Path(args.budget_overrides))
    budget_failures = []
    for cls, base_budget in BUDGETS.items():
        n = exempt_counts.get(cls, 0)
        effective_budget = base_budget
        if cls in overrides:
            effective_budget, reason = overrides[cls]
            if n <= base_budget:
                # override present but not needed -- still fine, just noted.
                pass
            print(f"NOTE  budget override: {cls!r} allowed={effective_budget} (base {base_budget}): {reason}")
        if n > effective_budget:
            budget_failures.append(
                f"exempt class {cls!r} has {n} row(s), budget is {effective_budget} "
                f"(base {base_budget}{', overridden' if cls in overrides else ''}) -- "
                f"needs a written reason in the task report"
            )
            print(f"FAIL  budget: {budget_failures[-1]}", file=sys.stderr)

    print()
    print("=== census ===")
    print(f"total fences:   {total}")
    print("executed by mode:")
    for m in sorted(EXEC_MODES):
        print(f"  {m:20s} {mode_counts.get(m, 0)}")
    print(f"  {'(executed total)':20s} {total_executed}")
    print("exempt by class:")
    for c in sorted(EXEMPT_CLASSES):
        budget = BUDGETS.get(c)
        budget_str = f" (budget {budget})" if budget is not None else ""
        print(f"  {c:20s} {exempt_counts.get(c, 0)}{budget_str}")
    print(f"  {'(exempt total)':20s} {total_exempt}")
    print(f"executed + exempt = {total_executed} + {total_exempt} = {total_executed + total_exempt} "
          f"(total fences = {total})")

    ok = True
    if total_executed + total_exempt != total:
        print("FAIL  invariant violated: executed + exempt != total fences", file=sys.stderr)
        ok = False
    if failures:
        print(f"\n{len(failures)} row failure(s) (see FAIL lines above).", file=sys.stderr)
        ok = False
    if budget_failures:
        ok = False

    if args.keep_workdir:
        print(f"\nworkdir kept at: {workdir}")
    else:
        shutil.rmtree(workdir, ignore_errors=True)

    if ok:
        print("\nfence check: PASS")
        return 0
    else:
        print("\nfence check: FAIL", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
