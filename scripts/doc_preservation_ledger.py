#!/usr/bin/env python3
"""Preservation gate for docs/LANGUAGE.md.

docs/LANGUAGE.md started as a fork of a sibling project's ("KernRift")
language reference. Large parts of it have since been corrected or extended
with MLRift-only text that exists nowhere in that upstream copy. Anyone
re-basing a section against the upstream doc risks silently deleting that
MLRift-only text. This script makes that risk mechanical instead of a matter
of memory:

  --emit-inventory <mlrift-doc> <kernrift-doc>
      Normalizes the project-name/extension difference between the two docs
      (KernRift->MLRift, krc->mlrc, krbo->mlrbo, .kr->.mlr, KRBO->MLRBO) on
      BOTH sides purely to align the cross-repo comparison, splits both on
      `^## ` section headers, and for each section title the MLRift doc
      shares with the KernRift doc, prints every MLRift line (RAW,
      unnormalized text -- the point is to compare against the real file,
      not the aligned one) that has no exact match anywhere in the
      corresponding KernRift section. This is how
      tests/golden/language_md_preservation.tsv (below) was originally
      populated; re-run it against both docs to regenerate that seed, or to
      audit it against a newer upstream copy.

  --emit-ledger-seed <mlrift-doc> <kernrift-doc>
      Same comparison, but writes the tracked ledger format directly (see
      below) with every found line marked `verbatim`. Used once to produce
      tests/golden/language_md_preservation.tsv; a later re-run is a way to
      check the seed is still reproducible, not something CI runs.

  --check <mlrift-doc> [--ledger <path>]
      Reads the tracked ledger (default
      tests/golden/language_md_preservation.tsv) and, for each of its
      entries, verifies the claimed state against the CURRENT raw MLRift
      doc:
        verbatim  -- the original line must be present, unchanged
        modified  -- the ledger's replacement text must be present, AND a
                      non-empty reason must be recorded
        declined  -- a non-empty reason must be recorded (no presence
                      check: the line is meant to be gone)
      Exits 1 if verbatim+modified+declined != the ledger's own row count,
      if any entry is missing a required field, or if any entry's claimed
      state does not hold against the current doc -- printing every
      offending line by number. This is the row a test runner should call;
      it depends only on tracked files (the ledger and docs/LANGUAGE.md),
      never on the KernRift comparison above.

Ledger file format (tests/golden/language_md_preservation.tsv): `#`-prefixed
comment lines, then one header line, then one row per tracked line, all
tab-separated:

    line_no  section  state  original  replacement  reason

`original`, `replacement` and `reason` are backslash-escaped (`\\` -> `\\\\`,
tab -> `\\t`, newline -> `\\n`) so a single physical line always holds one
logical row; `escape_cell`/`unescape_cell` below are the only place that
matters. A `git diff` of the file shows exactly which line's state or text
changed, which is the point of keeping it as data rather than prose.
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_LEDGER = REPO_ROOT / "tests/golden/language_md_preservation.tsv"

RENAME_PAIRS = [
    ("KernRift", "MLRift"),
    ("krc", "mlrc"),
    # "krbo" (bare, no leading dot) as its own pair, applied before ".kr":
    # the upstream doc's Python fence reads `def parse_krbo(path):` vs
    # `def parse_mlrbo(path):` here, with no dot in front, so a
    # dot-bounded ".kr"->".mlr" rule alone misses it. A plain, unbounded
    # "kr"->"mlr" substring was tried and rejected instead: it also
    # silently renames the upstream runner binary's bare name (`kr`) to
    # `mlr`, which then wrongly matches MLRift's own real `mlr` runner
    # text and drops genuinely MLRift-only lines from the inventory.
    ("krbo", "mlrbo"),
    (".kr", ".mlr"),
    ("KRBO", "MLRBO"),
]

SECTION_RE = re.compile(r"^## (.+)$")

# Structural markup that never counts as preservable content: a bare fence
# delimiter (with or without a language tag: ```mlr, ```text, ```, ...) and
# this doc's own `<!-- fence: label -->` annotations. Without this filter, a
# fence retagged from ```kr to ```mlr (or an untagged fence given a `text`
# tag, or a fence gaining a label comment) looks like brand-new MLRift-only
# content on every re-run, even though nothing about the fence's actual
# content changed -- inflating the inventory with formatting noise instead
# of the prose this tool exists to protect.
FENCE_DELIM_RE = re.compile(r"^```[A-Za-z0-9_-]*$")
FENCE_LABEL_RE = re.compile(r"^<!-- fence: [A-Za-z0-9_-]+ -->$")


def _is_structural_markup(line: str) -> bool:
    return bool(FENCE_DELIM_RE.match(line) or FENCE_LABEL_RE.match(line))


def normalize(text: str) -> str:
    for old, new in RENAME_PAIRS:
        text = text.replace(old, new)
    return text


def escape_cell(s: str) -> str:
    return s.replace("\\", "\\\\").replace("\t", "\\t").replace("\n", "\\n")


_UNESCAPE_RE = re.compile(r"\\(.)")


def unescape_cell(s: str) -> str:
    def repl(m):
        c = m.group(1)
        return {"\\": "\\", "t": "\t", "n": "\n"}.get(c, "\\" + c)

    return _UNESCAPE_RE.sub(repl, s)


def split_sections(lines):
    """Return an ordered dict: title -> list of (line_no_1based, raw_line)."""
    sections = {}
    title = None
    body = []

    def flush():
        if title is not None:
            sections.setdefault(title, [])
            sections[title].extend(body)

    for i, line in enumerate(lines, start=1):
        m = SECTION_RE.match(line)
        if m:
            flush()
            title = m.group(1)
            body = []
        else:
            body.append((i, line))
    flush()
    return sections


def _preserved_lines_by_section(mlrift_doc: Path, kernrift_doc: Path):
    """Shared core of --emit-inventory / --emit-ledger-seed: for each
    section title MLRift shares with the given KernRift doc, the list of
    (line_no, raw_text) lines present in MLRift's doc and absent from the
    normalized KernRift section. Returns (ordered {title: [...]}, skipped
    section titles with no KernRift counterpart at all)."""
    mlrift_raw_lines = mlrift_doc.read_text().split("\n")
    kernrift_raw_lines = kernrift_doc.read_text().split("\n")
    mlrift_norm_lines = [normalize(l) for l in mlrift_raw_lines]
    kernrift_norm_lines = [normalize(l) for l in kernrift_raw_lines]

    mlrift_sections_raw = split_sections(mlrift_raw_lines)
    mlrift_sections_norm = split_sections(mlrift_norm_lines)
    kernrift_sections_norm = split_sections(kernrift_norm_lines)

    result = {}
    skipped = []
    for title in mlrift_sections_raw:  # doc order
        if title not in kernrift_sections_norm:
            skipped.append(title)
            continue
        upstream_lines = {norm_line for (_, norm_line) in kernrift_sections_norm[title]}
        raw_block = mlrift_sections_raw[title]
        norm_block = mlrift_sections_norm[title]
        only_lines = []
        for (lineno, raw), (_, norm) in zip(raw_block, norm_block):
            if not norm.strip():
                continue  # blank lines carry no content to preserve
            if _is_structural_markup(raw):
                continue  # fence delimiters/labels, not content -- see FENCE_DELIM_RE
            if norm not in upstream_lines:
                only_lines.append((lineno, raw))
        if only_lines:
            result[title] = only_lines
    return result, skipped


def emit_inventory(mlrift_doc: Path, kernrift_doc: Path, out):
    by_section, skipped = _preserved_lines_by_section(mlrift_doc, kernrift_doc)

    print(
        "# Preservation inventory -- MLRift-only lines in docs/LANGUAGE.md\n\n"
        "Generated by scripts/doc_preservation_ledger.py --emit-inventory from a "
        "rename-normalized\ncomparison of MLRift's docs/LANGUAGE.md against the given "
        "KernRift-lineage doc.\nEvery line below exists in MLRift's copy and in **no** "
        "corresponding KernRift section.\nLine numbers are MLRift's (current file).\n",
        file=out,
    )

    total = 0
    for title, only_lines in by_section.items():
        total += len(only_lines)
        print(f"## {title}  -- {len(only_lines)} line(s)\n", file=out)
        print("```", file=out)
        for lineno, raw in only_lines:
            print(f"{lineno}: {raw}", file=out)
        print("```\n", file=out)

    if skipped:
        print(
            f"(sections with no KernRift counterpart, skipped -- entirely MLRift-only, "
            f"not an import-collision risk: {skipped})\n",
            file=out,
        )

    print(f"**Total MLRift-only lines: {total}.**", file=out)
    return total


LEDGER_HEADER = [
    "# Preservation ledger -- MLRift-only lines in docs/LANGUAGE.md.",
    "#",
    "# Regenerate the seed (every row starts `verbatim`) with:",
    "#   scripts/doc_preservation_ledger.py --emit-ledger-seed docs/LANGUAGE.md <kernrift-docs-LANGUAGE.md>",
    "# against a checkout of the sibling project this doc forked from. Checked with:",
    "#   scripts/doc_preservation_ledger.py --check docs/LANGUAGE.md",
    "#",
    "# Six tab-separated columns per row: line_no, section, state, original, replacement, reason.",
    "# `original`, `replacement`, `reason` are backslash-escaped (\\\\ \\t \\n) so each row is one",
    "# physical line -- see escape_cell/unescape_cell in this script. State is exactly one of:",
    "#   verbatim  -- `original` must be present unchanged in the current doc",
    "#   modified  -- `replacement` must be present, and `reason` explains the edit",
    "#   declined  -- `reason` explains why the line was deliberately dropped (no presence check)",
    "# A git diff of this file shows exactly which line's state or text changed.",
    "line_no\tsection\tstate\toriginal\treplacement\treason",
]


def emit_ledger_seed(mlrift_doc: Path, kernrift_doc: Path, out):
    """Build the initial ledger: every inventory line starts `verbatim`,
    which is the correct state exactly when nothing has edited the section
    it came from yet."""
    by_section, _skipped = _preserved_lines_by_section(mlrift_doc, kernrift_doc)

    for line in LEDGER_HEADER:
        print(line, file=out)

    total = 0
    for title, only_lines in by_section.items():
        for lineno, raw in only_lines:
            print(f"{lineno}\t{escape_cell(title)}\tverbatim\t{escape_cell(raw)}\t\t", file=out)
            total += 1
    return total


def parse_ledger(path: Path):
    rows = []
    with open(path) as f:
        for lineno, raw in enumerate(f, start=1):
            line = raw.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            if line == "line_no\tsection\tstate\toriginal\treplacement\treason":
                continue
            cols = line.split("\t")
            if len(cols) != 6:
                raise SystemExit(f"{path}:{lineno}: expected 6 tab-separated columns, got {len(cols)}: {line!r}")
            line_no, section, state, original, replacement, reason = cols
            rows.append(
                {
                    "ledger_lineno": lineno,
                    "line_no": line_no,
                    "section": unescape_cell(section),
                    "state": state,
                    "original": unescape_cell(original),
                    "replacement": unescape_cell(replacement),
                    "reason": unescape_cell(reason),
                }
            )
    return rows


def check(mlrift_doc: Path, ledger_path: Path):
    doc_lines = set(mlrift_doc.read_text().split("\n"))
    rows = parse_ledger(ledger_path)
    expected_total = len(rows)

    counts = {"verbatim": 0, "modified": 0, "declined": 0}
    problems = []

    for row in rows:
        state = row["state"]
        if state not in counts:
            problems.append(f"L{row['line_no']} ({row['section']}): unrecognized state {state!r}")
            continue
        counts[state] += 1
        if state == "verbatim":
            if row["original"] not in doc_lines:
                problems.append(
                    f"L{row['line_no']} ({row['section']}): declared verbatim but not found in current doc: "
                    f"{row['original']!r}"
                )
        elif state == "modified":
            if not row["replacement"].strip():
                problems.append(f"L{row['line_no']} ({row['section']}): modified but 'replacement' is empty")
            elif row["replacement"] not in doc_lines:
                problems.append(
                    f"L{row['line_no']} ({row['section']}): declared modified but replacement text not found: "
                    f"{row['replacement']!r}"
                )
            if not row["reason"].strip():
                problems.append(f"L{row['line_no']} ({row['section']}): modified but 'reason' is empty")
        elif state == "declined":
            if not row["reason"].strip():
                problems.append(f"L{row['line_no']} ({row['section']}): declined but 'reason' is empty")

    total = sum(counts.values())
    print(f"verbatim={counts['verbatim']} modified={counts['modified']} declined={counts['declined']} total={total}")
    ok = True
    if total != expected_total:
        print(f"FAIL: verbatim + modified + declined = {total}, expected {expected_total} (ledger row count)", file=sys.stderr)
        ok = False
    if problems:
        for p in problems:
            print(f"FAIL: {p}", file=sys.stderr)
        ok = False
    if ok:
        print("preservation check: PASS")
    else:
        print("preservation check: FAIL", file=sys.stderr)
    return 0 if ok else 1


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--emit-inventory", nargs=2, metavar=("MLRIFT_DOC", "KERNRIFT_DOC"))
    ap.add_argument("--emit-ledger-seed", nargs=2, metavar=("MLRIFT_DOC", "KERNRIFT_DOC"))
    ap.add_argument("--check", metavar="MLRIFT_DOC")
    ap.add_argument("--ledger", default=str(DEFAULT_LEDGER))
    args = ap.parse_args()

    if args.emit_inventory:
        mlrift_doc, kernrift_doc = (Path(p) for p in args.emit_inventory)
        emit_inventory(mlrift_doc, kernrift_doc, sys.stdout)
        return 0
    if args.emit_ledger_seed:
        mlrift_doc, kernrift_doc = (Path(p) for p in args.emit_ledger_seed)
        emit_ledger_seed(mlrift_doc, kernrift_doc, sys.stdout)
        return 0
    if args.check:
        return check(Path(args.check), Path(args.ledger))

    ap.error("one of --emit-inventory, --emit-ledger-seed, --check is required")


if __name__ == "__main__":
    sys.exit(main())
