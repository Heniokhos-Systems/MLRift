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
        declined  -- a non-empty reason must be recorded, the original
                      must be absent, AND, if `replacement` is non-empty,
                      that text must ALSO be absent. A ledger row's
                      `replacement` cell is not required to be empty on
                      `declined` (a row moving modified -> declined keeps
                      whatever text was there unless a later edit clears
                      it), but if it is left populated, `--check` treats it
                      exactly like `modified`'s presence requirement, only
                      inverted: the reworded substance must be gone too,
                      not just the original wording. This is what catches
                      a row flipped from `modified` to `declined` while
                      its recorded replacement text is still sitting in
                      the doc -- previously invisible to this check
                      because `declined` never looked at `replacement` at
                      all. (It cannot catch the narrower case of someone
                      simultaneously blanking `replacement` to hide this;
                      that edit is visible in `git diff` on the ledger
                      file itself and is a review matter, not a gate one.)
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


DECLARED_TOTAL_RE = re.compile(r"^#\s*declared_total:\s*(\d+)\s*$")


def ledger_header(declared_total: int):
    return [
        "# Preservation ledger -- MLRift-only lines in docs/LANGUAGE.md.",
        "#",
        "# Regenerate the seed (every row starts `verbatim`) with:",
        "#   scripts/doc_preservation_ledger.py --emit-ledger-seed docs/LANGUAGE.md <kernrift-docs-LANGUAGE.md>",
        "# against a checkout of the sibling project this doc forked from. Checked with:",
        "#   scripts/doc_preservation_ledger.py --check docs/LANGUAGE.md",
        "#",
        f"# declared_total: {declared_total}",
        "# The line above is the invariant, not a comment: it is a measured fact about a",
        "# specific upstream comparison (this many MLRift-only lines existed the day this file",
        "# was generated), asserted against this file's own row count on every --check run so",
        "# that deleting a row (with or without also deleting the doc line it tracks) fails",
        "# loudly instead of the total silently following the row count down. A full",
        "# --emit-ledger-seed regeneration sets it to match its own fresh measurement; a hand",
        "# edit that adds or declines one row (without regenerating) must bump it by hand too,",
        "# in its own reviewable diff line -- that is what makes a dropped row visible.",
        "#",
        "# Six tab-separated columns per row: line_no, section, state, original, replacement, reason.",
        "# `original`, `replacement`, `reason` are backslash-escaped (\\\\ \\t \\n) so each row is one",
        "# physical line -- see escape_cell/unescape_cell in this script. State is exactly one of:",
        "#   verbatim  -- `original` must be present, UNCHANGED, in its OWN SECTION of the current",
        "#                doc (presence is scoped to `section`, not the whole file: several tracked",
        "#                lines are short fragments like `failure.` or `comparisons:` that later",
        "#                prose could easily recreate by accident elsewhere in the document)",
        "#   modified  -- `original` must be ABSENT from its own section (the old text is really",
        "#                gone, not just supplemented), `replacement` must be PRESENT in that same",
        "#                section, and `reason` explains the edit",
        "#   declined  -- `original` must be ABSENT from its own section (the line was actually",
        "#                removed, not merely still sitting in the doc under a passing label), and",
        "#                `reason` explains why",
        "# A git diff of this file shows exactly which line's state or text changed.",
        "line_no\tsection\tstate\toriginal\treplacement\treason",
    ]


def emit_ledger_seed(mlrift_doc: Path, kernrift_doc: Path, out):
    """Build the initial ledger: every inventory line starts `verbatim`,
    which is the correct state exactly when nothing has edited the section
    it came from yet. Two passes: first measure the total so it can be
    declared in the header, then emit the header followed by the rows."""
    by_section, _skipped = _preserved_lines_by_section(mlrift_doc, kernrift_doc)
    total = sum(len(only_lines) for only_lines in by_section.values())

    for line in ledger_header(total):
        print(line, file=out)

    for title, only_lines in by_section.items():
        for lineno, raw in only_lines:
            print(f"{lineno}\t{escape_cell(title)}\tverbatim\t{escape_cell(raw)}\t\t", file=out)
    return total


def parse_ledger(path: Path):
    rows = []
    declared_total = None
    with open(path) as f:
        for lineno, raw in enumerate(f, start=1):
            line = raw.rstrip("\n")
            if not line:
                continue
            if line.startswith("#"):
                m = DECLARED_TOTAL_RE.match(line)
                if m:
                    declared_total = int(m.group(1))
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
    if declared_total is None:
        raise SystemExit(f"{path}: missing '# declared_total: N' header line")
    return rows, declared_total


def check(mlrift_doc: Path, ledger_path: Path):
    """Directional, section-scoped: `verbatim` requires the original line
    present in its OWN section; `modified` requires the original ABSENT
    from that section and the replacement PRESENT in it; `declined`
    requires the original ABSENT from that section. Presence is scoped to
    the row's recorded `section` (not the whole file) so a short fragment
    like `failure.` or `comparisons:` that unrelated later prose happens to
    recreate elsewhere in the document does not count."""
    doc_sections = split_sections(mlrift_doc.read_text().split("\n"))
    section_line_sets = {title: {raw for (_, raw) in lines} for title, lines in doc_sections.items()}

    rows, declared_total = parse_ledger(ledger_path)

    counts = {"verbatim": 0, "modified": 0, "declined": 0}
    problems = []

    for row in rows:
        state = row["state"]
        section = row["section"]
        if state not in counts:
            problems.append(f"L{row['line_no']} ({section}): unrecognized state {state!r}")
            continue
        counts[state] += 1

        if section not in section_line_sets:
            problems.append(
                f"L{row['line_no']}: recorded section {section!r} does not exist in the current "
                f"doc (renamed or removed?) -- this row needs to be re-pointed, not silently passed"
            )
            continue
        section_lines = section_line_sets[section]

        if state == "verbatim":
            if row["original"] not in section_lines:
                problems.append(
                    f"L{row['line_no']} ({section}): declared verbatim but not found in that section "
                    f"of the current doc: {row['original']!r}"
                )
        elif state == "modified":
            if not row["reason"].strip():
                problems.append(f"L{row['line_no']} ({section}): modified but 'reason' is empty")
            if not row["replacement"].strip():
                problems.append(f"L{row['line_no']} ({section}): modified but 'replacement' is empty")
            else:
                if row["original"] in section_lines:
                    problems.append(
                        f"L{row['line_no']} ({section}): declared modified but the ORIGINAL text is "
                        f"still present in that section: {row['original']!r} (modified means replaced, "
                        f"not supplemented)"
                    )
                if row["replacement"] not in section_lines:
                    problems.append(
                        f"L{row['line_no']} ({section}): declared modified but replacement text not "
                        f"found in that section: {row['replacement']!r}"
                    )
        elif state == "declined":
            if not row["reason"].strip():
                problems.append(f"L{row['line_no']} ({section}): declined but 'reason' is empty")
            if row["original"] in section_lines:
                problems.append(
                    f"L{row['line_no']} ({section}): declared declined but the line is still present "
                    f"in that section: {row['original']!r} (declined means the line was actually "
                    f"removed, not just marked)"
                )
            # A row that moved modified -> declined without clearing its
            # `replacement` cell still names reworded text that is supposed
            # to be gone too -- if that text is still sitting in the doc,
            # this is not a genuine decline, it's a mis-filed `modified`
            # row (or worse, one edited to dodge the presence check
            # `modified` would have applied). Only checked when the cell
            # is non-empty: an empty `replacement` on a `declined` row is
            # the normal, expected case and asserts nothing here.
            if row["replacement"].strip() and row["replacement"] in section_lines:
                problems.append(
                    f"L{row['line_no']} ({section}): declared declined but its recorded replacement "
                    f"text is still present in that section: {row['replacement']!r} -- a declined row "
                    f"means nothing describing the same claim survives, reworded or not; either this "
                    f"is really a 'modified' row or the replacement text needs to be removed from the "
                    f"doc too"
                )

    total = sum(counts.values())
    print(f"verbatim={counts['verbatim']} modified={counts['modified']} declined={counts['declined']} total={total}")
    ok = True
    if len(rows) != declared_total:
        print(
            f"FAIL: ledger has {len(rows)} row(s) but declares total={declared_total} in its header "
            f"-- a row was added or removed without updating declared_total",
            file=sys.stderr,
        )
        ok = False
    if total != declared_total:
        print(f"FAIL: verbatim + modified + declined = {total}, expected declared_total={declared_total}", file=sys.stderr)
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
