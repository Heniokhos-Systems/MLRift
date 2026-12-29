#!/usr/bin/env python3
"""Fence checker for docs/LANGUAGE.md: every code sample in the language
reference either actually compiles (and, where the doc claims output, runs
and matches it byte-for-byte), or is recorded as exempt with a written,
mechanically-enforced reason. This is what stops the reference from rotting
silently the way it had before: a doc claim is worth nothing if nothing
ever tries to run it.

Every fenced code block in docs/LANGUAGE.md is preceded by an HTML comment
naming it: `<!-- fence: some-label -->`. This script cross-checks that
naming against a manifest (tests/golden/language_md_fences.tsv, keyed by
that label, never by index or line number -- a positional key breaks
silently the moment an edit shifts the file, exempting whatever fence
happens to land on the old index instead of failing loudly). Every fence's
own code-fence tag must be one of the recognized set (```mlr, ```sh,
```text) or an explicitly-approved one-off (```python, only for the one
fence documented below); anything else is a hard error, so a fence that
gets retagged back to the old ```kr spelling -- or to anything bogus -- is
caught instead of silently passing.

Every fence either RUNS (one of ten execution modes below) or is recorded
as one of six EXEMPT classes with a required, written reason that this
script also mechanically checks against the fence's own content -- an
exempt row is not just "has a non-empty note", each class asserts something
concrete:

  elided       -- the fence's own text must contain a literal `...`
                  placeholder (budget 5)
  extern-link  -- the fence must contain an `extern fn` declaration (needs
                  an external link step; a separate `sh` fence shows the
                  real recipe) (budget 2)
  not-mlrift   -- the fence's own code-fence tag must not be `mlr` (example
                  CLI/program output, a byte-layout table, third-party glue
                  code in another language) (budget 5)
  placeholder  -- the fence must contain the literal token `TYPE` (an
                  ALL-CAPS grammar-template placeholder) or the literal
                  string `import "utils.mlr"` (an import naming a
                  known-nonexistent placeholder file) -- illustrative text
                  that was never meant to compile verbatim, each instance
                  confirmed by trying to compile it as written (budget 3)
  amd-only     -- the fence must reference the AMD-only target (contain
                  `amdgpu-native` or `hip-amd`); needs `--target=amdgpu-
                  native`, which this checker never invokes -- no real
                  hardware dispatch from a doc-verification script
                  (budget 0 -- no GPU/@kernel section exists in the doc
                  yet for an amd-only fence to belong to; raise this
                  once one is added)
  import-companion -- the fence must contain a real `import "..."`
                  statement, and must genuinely fail to compile on its own
                  (proven the same way `elided`'s exemption is proven: by
                  actually trying, in an empty directory with no companion
                  file present) -- it names a real file (e.g. `help.mlr`)
                  staged by the one `sh-executed` row registered for it in
                  IMPORT_COMPANION_STAGING, which must exist, be
                  `sh-executed`, have a fence, and (checked at the command
                  level, after comment-stripping and shell tokenization,
                  not by a raw substring search over its text) contain a
                  real `mlrc <filename> ...` compile of it -- that row is
                  where the fence is actually compiled and run for real
                  (budget 1)

A class's budget (BUDGETS below) can only be exceeded via an explicit,
on-disk override in tests/golden/language_md_fence_budget_overrides.tsv
that states why -- never silently, and never by just editing the number
here.

Execution modes (manifest columns: label, mode, arch, preamble_ref,
expect_stdout, transform, sh_required_lines, note):

  whole-program     -- the fence has its own `fn main`; compiled and run as-is.
  fragment-wrapped  -- a statement-level snippet; wrapped in `fn main() {
                       ... exit(0) }`, with the preamble block named by
                       `preamble_ref` (see tests/golden/language_md_preambles.mlr)
                       hoisted in: its imports first, then its top-level
                       declarations, then its `@local` values, in that
                       fixed order -- an import placed after a declaration
                       is silently dropped by the real compiler (see
                       `check_import_order_refusal` below, which asserts
                       this is still true on every run), so getting this
                       order right is exactly the point of a dedicated
                       wrapper instead of ad hoc string concatenation.
  top-level-decl    -- a struct/static/device/enum/fn declaration with no
                       `fn main`; a trivial `fn main() { exit(0) }` is
                       appended. Never produces stdout (the appended main
                       never calls anything), so `expect_stdout` is refused
                       here.
  arch-asm          -- like whole-program, but the `arch` column may name
                       more than one architecture (comma-separated); each
                       is compiled and run and must independently pass.
  compile-only      -- like fragment-wrapped, but the artifact is only
                       compiled, never executed (for source that is legal
                       MLRift and does compile, but whose *execution* this
                       checker cannot safely observe -- e.g. a ring-0-
                       privileged instruction that SIGSEGVs a normal
                       process). `expect_stdout` is refused here for the
                       same reason as top-level-decl.
  freestanding      -- compiled with `--freestanding`, never executed (a
                       freestanding image is not a process this checker can
                       safely run). `expect_stdout` refused.
  gpu-static        -- compiled with `--target=nvptx`, never executed (no
                       GPU hardware dispatch from this script).
                       `expect_stdout` refused. This is the *only* mode
                       that inspects a `@kernel` body's contents at all --
                       see the `synthetic-gpu-*` demo fences below for the
                       measured contrast against plain `--arch`.
  sh-executed       -- every real command line in the fence is run for
                       real (with generic placeholder filenames like
                       `<file.mlr>` substituted for a real fixture),
                       except lines an explicit, hard-coded SH_SKIP_RULES
                       entry names as destructive/unrunnable with a reason.
                       Only exit code 0 is required of a *present* line, so
                       a row whose behavioural claim lives in specific
                       lines (an assertion, not just "this ran clean") must
                       list its ENTIRE line sequence in its
                       `sh_required_lines` manifest cell (own column, `\n`-
                       joined like `expect_stdout`, cross-checked against
                       `declared_sh_required` in the manifest header the
                       same way `declared_pins` covers `expect_stdout`) --
                       otherwise deleting the assertion line(s) entirely
                       leaves every remaining line still exiting 0 and
                       nothing else notices. For a row named in
                       `declared_sh_required`, the lines that actually run
                       (after the same comment/blank stripping `sh_lines`
                       always applies) must equal `sh_required_lines`
                       EXACTLY -- same lines, same order, nothing extra.
                       An ordered-subsequence match is not enough: it lets
                       a line be INSERTED between two pinned lines (e.g.
                       overwriting the very artifact a later pinned `test`
                       line reads, right after the pinned line that built
                       it correctly) without disturbing either pinned
                       line's own text or relative order. A row with no
                       entry in `declared_sh_required` is unconstrained
                       here, exactly as before -- pinning is opt-in per
                       row, not per line within a pinned row.
  legacy-fragment-wrapped -- exactly like fragment-wrapped, except every
                       arch is compiled with `--legacy` added to the
                       compiler invocation. Exists so a doc claim about
                       what `--legacy` does with a given source -- whether
                       that differs from the default backend's own result
                       on the identical source (defect 47: an
                       uninitialized local leaks real stack garbage under
                       `--legacy` but reads 0 on the default backend) or
                       the two backends happen to agree (defect 41's
                       comparison-operator case: both backends read the
                       same real operator at token 35 and agree on its
                       value; only the *non*-comparison case, pinned by
                       the `whole-program`-shaped
                       loop-non-comparison-token-ir/-legacy pair, is where
                       they split) -- is a real, gated fence with its own
                       pinned `expect_stdout`, not prose the checker never
                       touches, so a row fails loudly the day its pinned
                       (possibly defect-driven) output stops matching. No
                       source transform support
                       (no row has needed one yet); add it the same way
                       fragment-wrapped's is wired if one ever does. A
                       fence whose own content already starts a line with
                       `fn main(` is a complete program, not a bare
                       fragment -- it is compiled verbatim (no wrapping,
                       no preamble) with `--legacy` added, the same shape
                       distinction `refused` makes below.
  refused           -- for a doc claim that a form is *refused* (a compile-time
                       error), not merely that it prints something. Wraps the
                       fence like fragment-wrapped, requires the compile to
                       FAIL (non-zero rc), and requires `expect_stdout`
                       (repurposed -- there is no stdout when compilation
                       fails) to be a substring the real stderr must contain.
                       Each entry in `arch` may carry a `-legacy` suffix
                       (`x86_64-legacy`) to compile that architecture with
                       `--legacy` added; a bare arch name uses the default
                       backend. No source transform support. A fence whose
                       own content already starts a line with `fn main(`
                       is a complete program, not a bare fragment -- it is
                       compiled verbatim, exactly like `whole-program`,
                       instead of being wrapped in a second `fn main`.

`arch` may be a comma-separated list (e.g. `x86_64,arm64`); every named
arch is tried independently for the modes that take one, and all must pass.

`transform` is normally empty. Some manifest rows opt into a named source
transform when the fence's own text, though real, cannot be compiled by
naive concatenation -- currently only `uniquify-redeclarations` (see
`build_fragment_source_uniquified`'s docstring for exactly which fence
needs it and why: it is a real, filed finding about the doc, not a
transform applied silently or automatically to whatever needs it).
Transform usage is always printed in the default census output, never only
in a report.

`expect_stdout` is honoured by every mode that actually runs a produced
binary, or asserts a specific outcome from one (whole-program,
fragment-wrapped, arch-asm, legacy-fragment-wrapped, and refused -- the
last as a required stderr substring, not stdout, since there is no
successful run to compare there) and refused (hard failure, not silent
skip) by every mode that cannot compare it (top-level-decl,
compile-only, freestanding, gpu-static). Syntax: either
literal expected stdout (implies exit code 0), or `rc=<N>` /
`rc=<N>;<literal stdout>` when the block's documented behaviour is a
specific non-zero exit code (e.g. `exit(max_t(3,42))` legitimately exits
42 -- that is the block's point, not a failure). `N` may be negative:
Python's `subprocess` reports a process killed by signal `S` as
returncode `-S` (confirmed identical for a native x86_64 crash and an
arm64 one under the binfmt_misc-registered `qemu-aarch64-static`, e.g.
`rc=-11` for a real, reproducible SIGSEGV this checker's own
`compile_and_run` observes directly -- not the shell's `128+S`
convention a human running the binary by hand would see).

Besides the fence-by-fence checks, this script also runs one standing,
content-independent self-test on every invocation:
`check_import_order_refusal` proves, empirically, that an import placed
after a declaration really is silently dropped by the compiler this
checker calls -- the load-bearing fact `fragment-wrapped`'s fixed emit
order depends on. If that assumption ever stops being true, this fails
loudly instead of the wrapper's ordering quietly becoming unnecessary
without anyone noticing.

Invariant: executed + exempt == total fences. Exit non-zero if that fails,
if any executed block fails, if an exempt class exceeds its budget without
an override, if a tool the `sh-executed` rows need (objdump, llvm-objdump, qemu-aarch64-static -- found under
that name, or as the plain `qemu-aarch64` that tests/helpers/qemu_bin.sh resolves, which the checker
then links into a private PATH directory under the suffixed name -- and
the arm64 binfmt handler, needed only by rows that run an arm64 executable directly) is missing -- named, with the number of fences that depend on it -- if a zero-count pin (`grep -c ... | grep -qx 0`) or an `! grep` without a positive control on the same file appears in an sh row -- if the fence set and the manifest disagree (a fence with no
manifest row, or a manifest row with no matching fence), if a fence's own
tag is not recognized, or if the import-order self-test fails, or if the absence-pin lint's own self-test fails to refuse a known bypass.

Usage:
    scripts/doc_fence_check.py [--doc PATH] [--manifest PATH] [--preambles PATH]
                                [--sh-fixtures DIR] [--mlrc PATH] [--mlr PATH]
                                [--keep-workdir] [-v]

To add a fence: put a `<!-- fence: your-label -->` comment immediately
above it and a matching manifest row (this script has no auto-generation
mode by design -- classifying a fence's execution mode is a judgment call a
human should make once, not something to re-derive every run).
"""
from __future__ import annotations

import argparse
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent

LABEL_COMMENT_RE = re.compile(r"^<!--\s*fence:\s*([A-Za-z0-9_-]+)\s*-->\s*$")

# Recognized fence tags. `python` is not general-purpose -- it is approved
# for exactly the one fence named here (third-party glue code demonstrating
# the .mlrbo format from outside MLRift; kept in its native language on
# purpose, see mlrbo-python-parser's manifest note), and nothing else may
# use it without extending this set explicitly.
ALLOWED_TAGS = {"mlr", "sh", "text"}
PYTHON_TAG_ALLOWED_LABELS = {"mlrbo-python-parser"}

EXEMPT_CLASSES = {"elided", "extern-link", "not-mlrift", "placeholder", "amd-only", "import-companion"}
EXEC_MODES = {
    "whole-program",
    "fragment-wrapped",
    "top-level-decl",
    "arch-asm",
    "compile-only",
    "freestanding",
    "gpu-static",
    "sh-executed",
    "legacy-fragment-wrapped",
    "refused",
}
KNOWN_TRANSFORMS = {"uniquify-redeclarations"}

BUDGETS = {"elided": 5, "extern-link": 2, "not-mlrift": 5, "placeholder": 3, "amd-only": 0, "import-companion": 1}

# Single source of truth for every `sh-executed` row that stages a companion fence's own current
# content into a real file before running its own shown commands, keyed by the CONSUMER's label,
# each entry mapping the staged filename to the fence label whose content is written there.
# `check_sh` stages directly from this table (never a hardcoded per-label file list), and
# `check_exempt_row`'s `import-companion` class searches it, by companion label, for the one
# consumer that claims to stage that companion -- then requires that consumer to actually exist,
# be `sh-executed`, have a real fence, AND that the consumer's own shown commands reference the
# staged filename as text.
#
# That last check is the one that matters: an entry can be retargeted at any other real,
# already-passing `sh-executed` row (one that has nothing to do with this companion at all) and
# every check up to that point still finds a row that exists, is the right mode, and has a fence --
# the table would be internally "consistent" by construction. What such a row's own commands don't
# do is mention the staged filename, because they were never written to use it, so requiring that
# reference is what catches a retargeted entry instead of trusting the table's own say-so.
IMPORT_COMPANION_STAGING = {
    "loop-import-split": {
        "help.mlr": "loop-import-split-help",
        "help2.mlr": "loop-import-split-help2",
        "main.mlr": "loop-import-split-main",
    },
}


def _consumer_compiles_staged_file(consumer_fence, filename):
    """True iff at least one of the consumer's own shown `sh` lines -- after the same comment
    stripping `check_sh` applies (`sh_lines`) and the same tokenization it runs commands with
    (`shlex.split`) -- is a real compiler invocation (`argv[0] == "mlrc"`) that takes `filename` as
    a standalone argument. A raw substring match over the fence's whole text is not enough: it
    passes for a comment that merely mentions the filename, an `echo`/`cat` of the filename, or a
    longer filename that happens to contain this one as a substring (e.g. `x_main.mlr.bin` contains
    `main.mlr`) -- none of which actually compile anything. Checking `argv[0]` and exact-token
    membership in the parsed argument list rules out all four."""
    for line in sh_lines(consumer_fence["content"]):
        subst_line = line
        for placeholder, real in SH_FILE_SUBST.items():
            subst_line = subst_line.replace(placeholder, real)
        try:
            argv = shlex.split(subst_line)
        except ValueError:
            continue
        if not argv:
            continue
        if argv[0] != "mlrc":
            continue
        if filename in argv[1:]:
            return True
    return False


def _find_staging_entry(companion_label):
    """Search IMPORT_COMPANION_STAGING for the one (consumer_label, filename) pair whose staged
    file is `companion_label`'s own fence content. Returns (None, None) if no entry names it."""
    for consumer_label, files in IMPORT_COMPANION_STAGING.items():
        for filename, label in files.items():
            if label == companion_label:
                return consumer_label, filename
    return None, None

# Budgeted like the exempt classes above, and for the same reason: a mode
# that compiles-but-never-runs is the same kind of hole on the execution
# side that an unbudgeted exempt class is on the exempt side -- a printing
# block quietly rerouted through compile-only or freestanding drops both
# its execution AND its stdout pin with nothing else to catch it. Checked
# against mode_counts, not
# exempt_counts, but through the same override file/mechanism
# (parse_budget_overrides) and the same "budget failure" reporting.
MODE_BUDGETS = {"compile-only": 3, "freestanding": 1}

MANIFEST_COLUMNS = ["label", "mode", "arch", "preamble_ref", "expect_stdout", "transform", "sh_required_lines", "note"]

RC_PREFIX_RE = re.compile(r"^rc=(-?\d+)(?:;(.*))?$", re.DOTALL)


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


def parse_sh_required_lines(cell):
    """`sh_required_lines` holds the literal command lines a `sh-executed` row's fence must
    actually run -- joined by literal `\\n`, the same escape convention `expect_stdout` already
    uses for multi-line values. Returns an ordered list of exact-match strings; for a row named in
    `declared_sh_required`, `check_sh` requires this list to equal `sh_lines(fence["content"])`
    EXACTLY (the same comment-stripped, blank-stripped line list it itself runs from) -- same
    lines, same order, nothing extra. Not a subsequence match: a line inserted anywhere, even
    between two lines whose own text and relative order are both still correct, fails too (an
    inserted line can overwrite what an earlier pinned line built before a later pinned line reads
    it, without touching either pinned line itself)."""
    if not cell:
        return []
    return [s.replace("\\t", "\t") for s in cell.split("\\n") if s]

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
# in this fence". Matched against the line AFTER file substitution. Kept
# deliberately short: `check_sh` runs in a scratch tmpdir (cwd=tmpdir), so a
# command that only writes state into its own working directory is safe to
# run for real and does not belong here -- see lc-promote-deprecate-reject's
# manifest note for the one row this used to (wrongly) skip.
SH_SKIP_RULES = [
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
    """Return an ordered list of {label, tag, content(list[str]), start, end}.
    Fences may be indented (e.g. inside a bullet list item); the fence
    delimiter and its label comment are matched after stripping leading
    whitespace, so an indented fence is never silently invisible to the
    manifest cross-check."""
    lines = path.read_text().split("\n")
    fences = []
    i = 0
    n = len(lines)
    while i < n:
        stripped = lines[i].lstrip()
        if stripped.startswith("```"):
            tag = stripped[3:].strip()
            start = i
            j = i + 1
            content = []
            while j < n and not lines[j].lstrip().startswith("```"):
                content.append(lines[j])
                j += 1
            if j >= n:
                raise SystemExit(f"{path}:{start+1}: unterminated fence")
            end = j
            label_line = lines[start - 1].strip() if start > 0 else ""
            if start == 0 or not LABEL_COMMENT_RE.match(label_line):
                raise SystemExit(
                    f"{path}:{start+1}: fence (tag={tag!r}) has no "
                    f"'<!-- fence: LABEL -->' comment immediately above it"
                )
            label = LABEL_COMMENT_RE.match(label_line).group(1)
            fences.append(
                {"label": label, "tag": tag, "content": content, "start": start + 1, "end": end + 1}
            )
            i = j + 1
            continue
        i += 1
    return fences


def check_fence_tags(fences):
    """Enforce ALLOWED_TAGS (plus the one documented `python` exception).
    Returns a list of error strings (empty if all tags are fine)."""
    errors = []
    for f in fences:
        tag, label = f["tag"], f["label"]
        if tag in ALLOWED_TAGS:
            continue
        if tag == "python" and label in PYTHON_TAG_ALLOWED_LABELS:
            continue
        if tag == "python":
            errors.append(
                f"fence {label!r}: tag 'python' is only approved for "
                f"{sorted(PYTHON_TAG_ALLOWED_LABELS)}, not here"
            )
            continue
        errors.append(
            f"fence {label!r}: unrecognized tag {tag!r} (allowed: {sorted(ALLOWED_TAGS)} "
            f"plus 'python' for {sorted(PYTHON_TAG_ALLOWED_LABELS)}) -- if this is the "
            f"upstream ```kr spelling reappearing, that is exactly what this check exists to catch"
        )
    return errors


DECLARED_CENSUS_MODE_RE = re.compile(r"^#\s*declared_census:\s*mode\s+(.+)$")
DECLARED_CENSUS_EXEMPT_RE = re.compile(r"^#\s*declared_census:\s*exempt\s+(.+)$")
DECLARED_PINS_RE = re.compile(r"^#\s*declared_pins:\s*(.*)$")
DECLARED_UNPINNABLE_RE = re.compile(r"^#\s*declared_unpinnable:\s*(.*)$")
DECLARED_SH_REQUIRED_RE = re.compile(r"^#\s*declared_sh_required:\s*(.*)$")


def _parse_kv_counts(s):
    out = {}
    for part in s.strip().split():
        k, _, v = part.partition("=")
        out[k] = int(v)
    return out


def parse_manifest(path: Path):
    """Parses the manifest's declared census (`# declared_census: mode
    ...` / `exempt ...`, `# declared_pins: ...`, `# declared_unpinnable:
    ...`) plus the ordinary tab-separated rows. The declared census is this
    file's counterpart to the preservation ledger's `declared_total`: an
    assertion, tracked in this file's own header, checked against this
    file's own actual contents on every run -- so a mode drifting, an
    exempt class drifting, or a required stdout pin quietly going empty all
    fail loudly instead of the gate staying green through it."""
    rows = {}
    order = []
    declared = {"mode": None, "exempt": None, "pins": None, "unpinnable": None, "sh_required": None}
    with open(path) as f:
        lines = f.read().split("\n")
    idx = 0
    while idx < len(lines) and (not lines[idx] or lines[idx].startswith("#")):
        line = lines[idx]
        m = DECLARED_CENSUS_MODE_RE.match(line)
        if m:
            declared["mode"] = _parse_kv_counts(m.group(1))
        m = DECLARED_CENSUS_EXEMPT_RE.match(line)
        if m:
            declared["exempt"] = _parse_kv_counts(m.group(1))
        m = DECLARED_PINS_RE.match(line)
        if m:
            declared["pins"] = [s.strip() for s in m.group(1).split(",") if s.strip()]
        m = DECLARED_UNPINNABLE_RE.match(line)
        if m:
            # Semicolon-separated entries (not comma: a reason may legitimately
            # contain a comma, e.g. "..., nondeterministic by construction").
            declared["unpinnable"] = [s.split("=", 1)[0].strip() for s in m.group(1).split(";") if s.strip()]
        m = DECLARED_SH_REQUIRED_RE.match(line)
        if m:
            declared["sh_required"] = [s.strip() for s in m.group(1).split(",") if s.strip()]
        idx += 1
    required_header_lines = {
        "mode": "# declared_census: mode ...",
        "exempt": "# declared_census: exempt ...",
        "pins": "# declared_pins: ...",
        "unpinnable": "# declared_unpinnable: ...",
        "sh_required": "# declared_sh_required: ...",
    }
    for key, example in required_header_lines.items():
        if declared[key] is None:
            raise SystemExit(f"{path}: missing a {example!r}-style header line")

    if idx >= len(lines):
        raise SystemExit(f"{path}: no column header row found after the declared-census comments")
    header = lines[idx].split("\t")
    if header != MANIFEST_COLUMNS:
        raise SystemExit(f"{path}: header {header!r} != expected {MANIFEST_COLUMNS!r}")

    for lineno, line in enumerate(lines[idx + 1:], start=idx + 2):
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
        if row["transform"] and row["transform"] not in KNOWN_TRANSFORMS:
            raise SystemExit(
                f"{path}:{lineno}: unknown transform {row['transform']!r}, "
                f"expected one of {sorted(KNOWN_TRANSFORMS)} or empty"
            )
        rows[label] = row
        order.append(label)
    return rows, order, declared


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
    """`uniquify-redeclarations` transform -- opt-in per manifest row only
    (currently just `atomic-ops`, see its manifest `note`): the fence
    declares `u64 old = ...` six times in a row, one per builtin, each
    value illustrative and never read again. MLRift has flat scoping (no
    per-block scope -- confirmed separately: a bare `{ }` does not open a
    new scope, and a same-level redeclaration like this is rejected even
    though a redeclaration nested inside an `if`/`while` body is accepted),
    so naively concatenating the six lines is a genuine 'redefinition of
    variable in same scope' error: a reader who copies this exact block
    into one file and compiles it hits that error too. That is a real
    finding about the doc (filed, not silently worked around -- see the
    manifest note); doc prose is out of scope for this transform, so it
    instead lets the block's six *individual* builtin calls still be verified
    end-to-end: give every *repeat* declaration of the same name a numbered
    suffix (`old` -> `old__2`, `old__3`, ...) so the generated program still
    runs as one flat `fn main`, in the original order, with every other
    identifier (e.g. a value declared once and read by a later line)
    untouched.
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

# run_cmd's own failure sentinels, returned instead of a real process returncode when the
# process never produced one at all (it timed out, or the executable didn't exist). A real
# subprocess returncode is always in [-64, 255] roughly (0..255 on a normal exit, -N for a
# process killed by signal N, and no real signal number reaches 1000) -- these two sentinels
# are chosen far outside that range, and distinct from EACH OTHER, so that a manifest row
# pinning a real crash (e.g. `rc=-11` for a real SIGSEGV, or in principle `rc=-1` for a real
# SIGHUP) can never be confused with "the checker itself couldn't even run this" or with each
# other. Before this, both cases returned the same -1, indistinguishable from a genuine
# SIGHUP-killed process's real returncode.
RUN_CMD_TIMEOUT_SENTINEL = -9001
RUN_CMD_NOT_FOUND_SENTINEL = -9002


def run_cmd(argv, cwd=None, timeout=30):
    try:
        p = subprocess.run(argv, cwd=cwd, capture_output=True, timeout=timeout, text=True)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return RUN_CMD_TIMEOUT_SENTINEL, "", f"TIMEOUT after {timeout}s: {' '.join(argv)}"
    except FileNotFoundError as e:
        return RUN_CMD_NOT_FOUND_SENTINEL, "", f"executable not found: {e}"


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


def _subst_mlrc_in_sh_c(line, mlrc_path):
    """Only for lines that start `sh -c`: replace the standalone word `mlrc` with the real
    compiler path (shell-quoted, so a path containing spaces survives). Every other line is returned unchanged."""
    if not line.startswith("sh -c"):
        return line
    return re.sub(r"(?<![\w./-])mlrc(?![\w.-])", lambda m: shlex.quote(mlrc_path), line)


def check_sh(label, fence, row, args, tmpdir, fences_by_label):
    lines = sh_lines(fence["content"])

    # A behavioural claim (a line that checks a specific value, not just "this command exits 0")
    # can be silently dropped, replaced, reordered, or have an extra line inserted around it
    # without any other check noticing -- every *other* line still exits 0 on its own, so
    # `sh-executed`'s ordinary per-line exit-code check has nothing to catch. A row named in
    # `declared_sh_required` lists its ENTIRE line sequence in `sh_required_lines` (after the same
    # comment/blank stripping `sh_lines` already applies, matching literal text -- not merely
    # present as a substring somewhere in the fence, e.g. in a comment), and the lines that
    # actually run must equal it EXACTLY: same lines, same order, nothing extra. Neither an
    # unordered membership check nor an ordered-subsequence check is enough on its own: both let a
    # line be INSERTED between two pinned lines -- e.g. a `cp`/`rm`+recompile right after the
    # pinned line that builds an artifact correctly and right before the pinned line that checks
    # it -- silently overwriting what the later pinned line reads, without touching either pinned
    # line's own text or their relative order. Exact-length, exact-position equality closes that:
    # there is no room left for anything uninspected to happen between two pinned lines. A pinned
    # line matched only by a line this row's own SH_SKIP_RULES would skip does not count, since a
    # skipped line never actually executes -- it is simply excluded from "the lines that actually
    # run" before the comparison, the same as it always was.
    required = parse_sh_required_lines(row.get("sh_required_lines", ""))
    if required:
        # Mirrors the skip predicate the real run loop below applies, on the post-substitution
        # line (a required line could in principle contain one of the substituted placeholders).
        lines_that_will_run = []
        for ln in lines:
            subst_ln = ln
            for placeholder, real in SH_FILE_SUBST.items():
                subst_ln = subst_ln.replace(placeholder, real)
            subst_ln = _subst_mlrc_in_sh_c(subst_ln, args.mlrc)
            skipped_here = any(
                rlabel == label and (substr is None or substr in subst_ln)
                for (rlabel, substr, reason) in SH_SKIP_RULES
            )
            if not skipped_here:
                lines_that_will_run.append(ln)
        if lines_that_will_run != required:
            n = min(len(lines_that_will_run), len(required))
            diff_at = next((i for i in range(n) if lines_that_will_run[i] != required[i]), n)
            got = lines_that_will_run[diff_at] if diff_at < len(lines_that_will_run) else "<nothing -- fewer lines than required>"
            want = required[diff_at] if diff_at < len(required) else "<nothing -- more lines than required>"
            raise Fail(
                label, "sh-executed",
                f"sh_required_lines requires the lines this fence actually runs to match EXACTLY "
                f"(same lines, same order, nothing extra) for a row in declared_sh_required -- "
                f"first divergence at position {diff_at}: got {got!r}, want {want!r}. Full actual "
                f"sequence: {lines_that_will_run!r}",
            )

    fixtures = args.sh_fixtures
    shutil.copy(fixtures / "stub.mlr", tmpdir / "f.mlr")
    if label == "extern-libc-link-recipes":
        # Generated live from the extern-libc-exit-puts fence's own current
        # content -- never a separately-maintained fixture file that could
        # drift out of sync with the doc.
        src_fence = fences_by_label.get("extern-libc-exit-puts")
        if src_fence is None:
            raise Fail(label, "sh-executed", "extern-libc-exit-puts fence not found to source extern_libc.mlr from")
        (tmpdir / "extern_libc.mlr").write_text("\n".join(src_fence["content"]) + "\n")

    if label in IMPORT_COMPANION_STAGING:
        # Same staging-from-a-named-fence pattern as extern-libc-link-recipes above, generalized:
        # every (filename, companion label) pair this row owns in IMPORT_COMPANION_STAGING is
        # written live from that companion fence's own current content, never from a
        # separately-maintained fixture file, so the files a reader sees in the doc are
        # byte-identical to what this row actually compiles and runs. This is the ONLY place that
        # does the staging -- `check_exempt_row`'s `import-companion` class reads the identical
        # table (via `_find_staging_entry`) rather than a second, independently-maintained mapping,
        # so the two can't drift apart the way a duplicated table could.
        #
        # For loop-import-split specifically: two helpers, not one, are staged. Swapping help.mlr
        # for almost anything (including a helper with nothing to do with this shape) still gives
        # 3/0, so that alone would be exactly as vacuous as the un-pinned prose claim this row
        # replaces. help2.mlr is calibrated (one fewer padding token than help.mlr) to move the `<`
        # itself onto token 35, and is swapped in for help.mlr with main.mlr held fixed -- the only
        # way the default backend's own result can flip from 3 to 0 there is if importing really
        # does prepend the helper's tokens ahead of main.mlr's own.
        for filename, companion_label in IMPORT_COMPANION_STAGING[label].items():
            companion_fence = fences_by_label.get(companion_label)
            if companion_fence is None:
                raise Fail(
                    label, "sh-executed",
                    f"{companion_label!r} fence not found to source {filename!r} from "
                    f"(IMPORT_COMPANION_STAGING[{label!r}])",
                )
            (tmpdir / filename).write_text("\n".join(companion_fence["content"]) + "\n")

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
        # A line that invokes mlrc from INSIDE a nested `sh -c "..."` string
        # (needed when a row's claim is about mlrc's own process EXIT CODE,
        # e.g. a signal-killed crash: sh-executed's per-line "must exit 0"
        # rule can only express that by wrapping the invocation in a shell
        # `test`). The bare-`mlrc`-as-argv[0] rewrite below only touches
        # argv[0] after shlex.split, so it never reaches text inside that
        # quoted string; resolve the word here, on the raw line text.
        subst_line = _subst_mlrc_in_sh_c(subst_line, args.mlrc)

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

def _archs(row):
    raw = (row.get("arch") or "x86_64").strip()
    return [a.strip() for a in raw.split(",") if a.strip()]


def _require_note(row, mode):
    if not (row.get("note") or "").strip():
        raise Fail(
            row["label"], mode,
            f"'{mode}' compiles but never executes a produced binary -- exactly like an "
            f"exempt class, it needs a written, non-empty reason, not just a mode name",
        )


def _probe_confirms_unrunnable(mlrc, src_path, arch, workdir, label, mode, extra_flags=None, timeout=5):
    """Empirically proves a 'compiled, not run' row is not simply hiding a
    perfectly runnable (and thus wrongly-exempted) block: compiles, then
    actually RUNS the artifact and requires it NOT exit cleanly at 0 --
    a crash (killed by signal, non-zero exit) or a hang (timeout) all count
    as evidence the block genuinely cannot be safely run by this checker;
    a clean exit 0 means the row has no business skipping execution and
    fails loudly instead of silently keeping whatever pin/exemption it
    claims. This is the compile-only/freestanding mirror of `elided`'s
    'no ... AND it actually fails to compile' probe.
    """
    out_path = Path(tempfile.mkdtemp(prefix=f"{label}-{arch}-probe-", dir=workdir)) / "probe_out"
    rc, _out, err = run_cmd([mlrc, str(src_path), f"--arch={arch}"] + (extra_flags or []) + ["-o", str(out_path)], timeout=timeout)
    if rc != 0:
        raise Fail(label, mode, f"[{arch}] probe compile unexpectedly failed rc={rc}\nstderr:\n{err}")
    run_rc, run_out, run_err = run_cmd([str(out_path)], timeout=timeout)
    if run_rc == 0:
        raise Fail(
            label, mode,
            f"[{arch}] probe: the artifact actually RAN CLEAN (exit 0, stdout={run_out!r}) -- "
            f"this block has no reason to be compiled-only/freestanding instead of executed "
            f"and pinned",
        )
    return run_rc, run_out, run_err


def _require_no_expect_stdout(row, mode):
    if row.get("expect_stdout"):
        raise Fail(
            row["label"], mode,
            f"'{mode}' never runs a produced binary, so it cannot honour expect_stdout "
            f"(got {row['expect_stdout']!r}) -- this is a manifest error, not a silent skip",
        )


def check_exec_row(row, fence, args, workdir, preambles, fences_by_label):
    label = row["label"]
    mode = row["mode"]
    archs = _archs(row)
    transform = row.get("transform") or ""

    if mode == "whole-program":
        expect_rc, want_stdout = parse_expect_stdout(row.get("expect_stdout", ""))
        for arch in archs:
            tmpdir = Path(tempfile.mkdtemp(prefix=f"{label}-{arch}-", dir=workdir))
            src_path = tmpdir / f"{label}.mlr"
            out_path = tmpdir / "out"
            src_path.write_text(build_verbatim_source(fence["content"]))
            res = compile_and_run(args.mlrc, src_path, arch, out_path, expect_rc=expect_rc)
            if not res["ok"]:
                raise Fail(
                    label, mode,
                    f"[{arch}] {res['stage']} failed rc={res.get('rc')} (wanted {expect_rc})\n"
                    f"stderr:\n{res.get('stderr','')}",
                )
            if want_stdout is not None and res["stdout"] != want_stdout:
                raise Fail(label, mode, f"[{arch}] stdout mismatch: got {res['stdout']!r} want {want_stdout!r}")
        return {"detail": f"compiled+ran under --arch={'+'.join(archs)} (expect_rc={expect_rc})"}

    if mode == "arch-asm":
        expect_rc, want_stdout = parse_expect_stdout(row.get("expect_stdout", ""))
        for arch in archs:
            tmpdir = Path(tempfile.mkdtemp(prefix=f"{label}-{arch}-", dir=workdir))
            src_path = tmpdir / f"{label}.mlr"
            out_path = tmpdir / "out"
            src_path.write_text(build_verbatim_source(fence["content"]))
            res = compile_and_run(args.mlrc, src_path, arch, out_path, expect_rc=expect_rc)
            if not res["ok"]:
                raise Fail(label, mode, f"[{arch}] {res['stage']} failed rc={res.get('rc')}\nstderr:\n{res.get('stderr','')}")
            if want_stdout is not None and res["stdout"] != want_stdout:
                raise Fail(label, mode, f"[{arch}] stdout mismatch: got {res['stdout']!r} want {want_stdout!r}")
        return {"detail": f"compiled+ran under --arch={'+'.join(archs)}"}

    if mode == "fragment-wrapped":
        expect_rc, want_stdout = parse_expect_stdout(row.get("expect_stdout", ""))
        preamble_ref = row.get("preamble_ref") or None
        pblock = preambles.get(preamble_ref) if preamble_ref else None
        if preamble_ref and pblock is None:
            raise Fail(label, mode, f"preamble_ref {preamble_ref!r} not found in preambles file")
        used_transform = None
        for arch in archs:
            tmpdir = Path(tempfile.mkdtemp(prefix=f"{label}-{arch}-", dir=workdir))
            src_path = tmpdir / f"{label}.mlr"
            out_path = tmpdir / "out"
            if transform == "uniquify-redeclarations":
                src = build_fragment_source_uniquified(fence["content"], pblock)
                used_transform = transform
            else:
                src = build_fragment_source(fence["content"], pblock)
            src_path.write_text(src)
            res = compile_and_run(args.mlrc, src_path, arch, out_path, expect_rc=expect_rc)
            if not res["ok"]:
                raise Fail(
                    label, mode,
                    f"[{arch}] {res['stage']} failed rc={res.get('rc')} (wanted {expect_rc})\n"
                    f"stderr:\n{res.get('stderr','')}\n--- generated source ---\n{src}",
                )
            if want_stdout is not None and res["stdout"] != want_stdout:
                raise Fail(label, mode, f"[{arch}] stdout mismatch: got {res['stdout']!r} want {want_stdout!r}")
        detail = f"wrapped+compiled+ran under --arch={'+'.join(archs)}"
        if used_transform:
            detail += f" (transform={used_transform})"
        return {"detail": detail, "transform": used_transform}

    if mode == "legacy-fragment-wrapped":
        if transform:
            raise Fail(
                label, mode,
                f"'legacy-fragment-wrapped' has no transform support (transform={transform!r}) -- "
                f"its docstring says so; a non-empty value here is a manifest error, not a silent "
                f"no-op, the same way an unsupported column is refused elsewhere in this checker",
            )
        expect_rc, want_stdout = parse_expect_stdout(row.get("expect_stdout", ""))
        preamble_ref = row.get("preamble_ref") or None
        pblock = preambles.get(preamble_ref) if preamble_ref else None
        if preamble_ref and pblock is None:
            raise Fail(label, mode, f"preamble_ref {preamble_ref!r} not found in preambles file")
        # A fence may already be a complete program (its own `fn main(`) instead of a bare
        # statement fragment -- detected the same way `refused` detects it, from the fence's own
        # content, not a manifest column, so a doc snippet that needs to show a helper function
        # alongside `main` (not just a hoisted preamble) can still be pinned under --legacy: it is
        # compiled verbatim, exactly like `whole-program`, just with `--legacy` added. Wrapping an
        # already-whole-program fence in a second `fn main` would fail for the wrong reason (a
        # duplicate `fn main`), not the one being pinned.
        is_whole_program = any(l.strip().startswith("fn main(") for l in fence["content"])
        if is_whole_program and preamble_ref:
            raise Fail(
                label, mode,
                "fence already has its own fn main (whole-program shape) but a preamble_ref was "
                "also given -- a preamble only applies to the wrapped-fragment shape",
            )
        for arch in archs:
            tmpdir = Path(tempfile.mkdtemp(prefix=f"{label}-{arch}-legacy-", dir=workdir))
            src_path = tmpdir / f"{label}.mlr"
            out_path = tmpdir / "out"
            if is_whole_program:
                src = build_verbatim_source(fence["content"])
            else:
                src = build_fragment_source(fence["content"], pblock)
            src_path.write_text(src)
            res = compile_and_run(
                args.mlrc, src_path, arch, out_path, extra_flags=["--legacy"], expect_rc=expect_rc
            )
            if not res["ok"]:
                raise Fail(
                    label, mode,
                    f"[{arch} --legacy] {res['stage']} failed rc={res.get('rc')} (wanted {expect_rc})\n"
                    f"stderr:\n{res.get('stderr','')}\n--- generated source ---\n{src}",
                )
            if want_stdout is not None and res["stdout"] != want_stdout:
                raise Fail(
                    label, mode,
                    f"[{arch} --legacy] stdout mismatch: got {res['stdout']!r} want {want_stdout!r}",
                )
        return {"detail": f"wrapped+compiled+ran under --legacy --arch={'+'.join(archs)}"}

    if mode == "refused":
        # A compile-failure claim ("X is refused") was previously prose the checker never
        # touched -- every other mode requires rc==0. This mode requires the OPPOSITE and pins
        # the reason: compiles, asserts a non-zero exit, and asserts the pinned substring
        # (expect_stdout, repurposed -- there is no real stdout to pin when compilation itself
        # fails) appears in stderr. An `arch` entry may carry a `-legacy` suffix
        # (e.g. `x86_64-legacy`) to compile that one architecture with `--legacy` added; an entry
        # with no suffix compiles under the default backend. This mixes default- and
        # `--legacy`-backend refusals in one row without a second mode, and is deliberately the
        # smallest step toward a per-row outcome design -- extending this to a real "outcome"
        # column (same / different-pinned-stdout / refused:<substring>) for every mode is future
        # work, not done here.
        #
        # A row's fence may be either shape a doc snippet already comes in: a bare statement
        # fragment (wrapped in fn main(), like fragment-wrapped) or a complete program with its
        # own fn main (compiled verbatim, like whole-program) -- e.g. defer-refused-on-legacy's
        # fence already has `fn work() { ... } fn main() { ... }`, and wrapping that AGAIN in a
        # second fn main would fail for the wrong reason (a duplicate fn main), not the one being
        # pinned. Detected the same way `elided`/`extern-link` already detect their own shape,
        # from the fence's own content, not a manifest column: a line whose stripped text starts
        # with `fn main(` means "already whole-program".
        if transform:
            raise Fail(label, mode, f"'refused' has no transform support (transform={transform!r})")
        want_substr = row.get("expect_stdout", "")
        if not want_substr:
            raise Fail(
                label, mode,
                "'refused' requires expect_stdout to hold the required stderr substring -- there "
                "is no successful run to pin, so an empty value here is a manifest error, not 'no "
                "claim to check'",
            )
        preamble_ref = row.get("preamble_ref") or None
        pblock = preambles.get(preamble_ref) if preamble_ref else None
        if preamble_ref and pblock is None:
            raise Fail(label, mode, f"preamble_ref {preamble_ref!r} not found in preambles file")
        is_whole_program = any(l.strip().startswith("fn main(") for l in fence["content"])
        if is_whole_program and (preamble_ref or transform):
            raise Fail(
                label, mode,
                "fence already has its own fn main (whole-program shape) but a preamble_ref/"
                "transform was also given -- those only apply to the wrapped-fragment shape",
            )
        for arch_tok in archs:
            is_legacy = arch_tok.endswith("-legacy")
            arch = arch_tok[: -len("-legacy")] if is_legacy else arch_tok
            tmpdir = Path(tempfile.mkdtemp(prefix=f"{label}-{arch_tok}-refused-", dir=workdir))
            src_path = tmpdir / f"{label}.mlr"
            out_path = tmpdir / "out"
            if is_whole_program:
                src = build_verbatim_source(fence["content"])
            else:
                src = build_fragment_source(fence["content"], pblock)
            src_path.write_text(src)
            extra_flags = ["--legacy"] if is_legacy else None
            rc, out, err = run_cmd(
                [args.mlrc, str(src_path), f"--arch={arch}"] + (extra_flags or []) + ["-o", str(out_path)]
            )
            if rc == 0:
                raise Fail(
                    label, mode,
                    f"[{arch_tok}] expected a compile failure but rc=0 -- this block has no "
                    f"business being marked 'refused' any more",
                )
            if want_substr not in err:
                raise Fail(
                    label, mode,
                    f"[{arch_tok}] stderr did not contain {want_substr!r}: {err!r}\n--- generated source ---\n{src}",
                )
        return {"detail": f"confirmed refused (stderr contains {want_substr!r}) under {'+'.join(archs)}"}

    if mode == "top-level-decl":
        _require_no_expect_stdout(row, mode)
        for arch in archs:
            tmpdir = Path(tempfile.mkdtemp(prefix=f"{label}-{arch}-", dir=workdir))
            src_path = tmpdir / f"{label}.mlr"
            out_path = tmpdir / "out"
            src = build_topleveldecl_source(fence["content"])
            src_path.write_text(src)
            res = compile_and_run(args.mlrc, src_path, arch, out_path)
            if not res["ok"]:
                raise Fail(label, mode, f"[{arch}] {res['stage']} failed rc={res['rc']}\nstderr:\n{res.get('stderr','')}")
        return {"detail": f"declared+trivial-main compiled+ran under --arch={'+'.join(archs)}"}

    if mode == "compile-only":
        _require_no_expect_stdout(row, mode)
        _require_note(row, mode)
        preamble_ref = row.get("preamble_ref") or None
        pblock = preambles.get(preamble_ref) if preamble_ref else None
        probes = []
        for arch in archs:
            tmpdir = Path(tempfile.mkdtemp(prefix=f"{label}-{arch}-", dir=workdir))
            src_path = tmpdir / f"{label}.mlr"
            out_path = tmpdir / "out"
            src = build_fragment_source(fence["content"], pblock)
            src_path.write_text(src)
            res = compile_and_run(args.mlrc, src_path, arch, out_path, run=False)
            if not res["ok"]:
                raise Fail(label, mode, f"[{arch}] compile failed rc={res['rc']}\nstderr:\n{res.get('stderr','')}")
            run_rc, _run_out, run_err = _probe_confirms_unrunnable(args.mlrc, src_path, arch, workdir, label, mode)
            probes.append(f"{arch}: run_rc={run_rc} stderr={run_err.strip()!r}")
        return {"detail": f"compiled (not run) under --arch={'+'.join(archs)}; probe: " + "; ".join(probes)}

    if mode == "freestanding":
        _require_no_expect_stdout(row, mode)
        _require_note(row, mode)
        arch = archs[0]
        tmpdir = Path(tempfile.mkdtemp(prefix=f"{label}-{arch}-", dir=workdir))
        src_path = tmpdir / f"{label}.mlr"
        out_path = tmpdir / "out"
        src_path.write_text(build_verbatim_source(fence["content"]))
        res = compile_and_run(args.mlrc, src_path, arch, out_path, extra_flags=["--freestanding"], run=False)
        if not res["ok"]:
            raise Fail(label, mode, f"compile failed rc={res['rc']}\nstderr:\n{res.get('stderr','')}")
        run_rc, _run_out, run_err = _probe_confirms_unrunnable(
            args.mlrc, src_path, arch, workdir, label, mode, extra_flags=["--freestanding"]
        )
        return {"detail": f"compiled (not run) under --freestanding --arch={arch}; probe: run_rc={run_rc} stderr={run_err.strip()!r}"}

    if mode == "gpu-static":
        _require_no_expect_stdout(row, mode)
        arch = archs[0]
        tmpdir = Path(tempfile.mkdtemp(prefix=f"{label}-{arch}-", dir=workdir))
        src_path = tmpdir / f"{label}.mlr"
        out_path = tmpdir / "out"
        src_path.write_text(build_verbatim_source(fence["content"]))
        res = compile_and_run(args.mlrc, src_path, arch, out_path, extra_flags=["--target=nvptx"], run=False)
        if not res["ok"]:
            raise Fail(label, mode, f"compile failed rc={res['rc']}\nstderr:\n{res.get('stderr','')}")
        return {"detail": f"emitted (not run) under --arch={arch} --target=nvptx"}

    if mode == "sh-executed":
        _require_no_expect_stdout(row, mode)
        tmpdir = Path(tempfile.mkdtemp(prefix=f"{label}-", dir=workdir))
        return check_sh(label, fence, row, args, tmpdir, fences_by_label)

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
            all_budgeted = {**BUDGETS, **MODE_BUDGETS}
            if cls not in all_budgeted:
                raise SystemExit(f"{path}:{lineno}: {cls!r} is not a budgeted class {sorted(all_budgeted)}")
            if not reason.strip():
                raise SystemExit(f"{path}:{lineno}: override for {cls!r} has an empty reason")
            overrides[cls] = (int(allowed), reason)
    return overrides


def check_exempt_row(row, fence, args, workdir, manifest_rows, fences_by_label):
    label = row["label"]
    cls = row["mode"]
    note = row.get("note", "")
    if not note.strip():
        raise Fail(label, cls, "exempt row is missing a required 'note' reason")
    text = "\n".join(fence["content"])

    if cls == "elided":
        if "..." not in text:
            # No literal placeholder -- the only other legitimate reason a
            # fence is unelidable is that it genuinely does not compile
            # (e.g. a filed parser defect). Prove that empirically instead
            # of trusting the note: a fence that actually compiles fine has
            # no business being exempt from execution.
            tmpdir = Path(tempfile.mkdtemp(prefix=f"{label}-elidedcheck-", dir=workdir))
            src_path = tmpdir / f"{label}.mlr"
            out_path = tmpdir / "out"
            src_path.write_text(build_topleveldecl_source(fence["content"]))
            rc, _out, _err = run_cmd([args.mlrc, str(src_path), "--arch=x86_64", "-o", str(out_path)])
            if rc == 0:
                raise Fail(
                    label, cls,
                    "marked elided but the fence contains no literal '...' AND compiles "
                    "clean (rc=0) when wrapped as a top-level declaration -- it has no "
                    "reason to be exempt from execution",
                )
    elif cls == "extern-link":
        if "extern fn" not in text:
            raise Fail(label, cls, "marked extern-link but the fence has no 'extern fn' declaration")
        # Exempt from a full run (needs an external linker), but NOT from being
        # compiled at all: --emit=obj proves the fence's own content is real,
        # syntactically valid MLRift, which nothing previously verified.
        tmpdir = Path(tempfile.mkdtemp(prefix=f"{label}-objcheck-", dir=workdir))
        src_path = tmpdir / f"{label}.mlr"
        obj_path = tmpdir / "out.o"
        src_path.write_text(build_verbatim_source(fence["content"]))
        rc, out, err = run_cmd([args.mlrc, str(src_path), "--emit=obj", "-o", str(obj_path)])
        if rc != 0:
            raise Fail(label, cls, f"marked extern-link but '--emit=obj' failed rc={rc}\nstderr:\n{err}")
    elif cls == "not-mlrift":
        if fence["tag"] == "mlr":
            raise Fail(label, cls, "marked not-mlrift but the fence's own tag is 'mlr' (real MLRift source)")
    elif cls == "placeholder":
        if "TYPE" not in text and 'import "utils.mlr"' not in text:
            raise Fail(
                label, cls,
                "marked placeholder but the fence contains neither the ALL-CAPS TYPE "
                "placeholder nor the literal import \"utils.mlr\"",
            )
    elif cls == "amd-only":
        if "amdgpu-native" not in text and "hip-amd" not in text:
            raise Fail(label, cls, "marked amd-only but the fence does not reference amdgpu-native or hip-amd")
    elif cls == "import-companion":
        if 'import "' not in text:
            raise Fail(label, cls, "marked import-companion but the fence has no import \"...\" statement")
        # Prove the exemption is genuine, the same way `elided` proves its own: compiling this
        # fence completely alone, with no companion file present, must fail on the import --
        # a fence that happens to compile clean standalone has no business being exempt.
        tmpdir = Path(tempfile.mkdtemp(prefix=f"{label}-importcheck-", dir=workdir))
        src_path = tmpdir / f"{label}.mlr"
        out_path = tmpdir / "out"
        src_path.write_text(build_verbatim_source(fence["content"]))
        rc, _out, err = run_cmd([args.mlrc, str(src_path), "--arch=x86_64", "-o", str(out_path)])
        if rc == 0:
            raise Fail(
                label, cls,
                "marked import-companion but compiles clean (rc=0) with no companion file "
                "present -- it has no reason to be exempt from direct execution",
            )
        if "cannot open import" not in err:
            raise Fail(
                label, cls,
                f"marked import-companion and fails to compile alone (rc={rc}), but not on the "
                f"import as expected -- stderr:\n{err}",
            )
        # Compiling alone (just proven above) is not the same as being compiled for real: nothing
        # so far stops the one row that actually stages and runs this fence from being deleted, or
        # IMPORT_COMPANION_STAGING from being retargeted at some other, unrelated but genuinely
        # real sh-executed row, while this fence stays "exempt". Require the registered consumer
        # to exist, be sh-executed, and have a fence -- AND require that consumer's own shown
        # commands to actually reference the filename this companion is supposed to be staged as.
        # That last check is what a retargeted entry fails: an unrelated row that happens to exist
        # and happens to be sh-executed was never written to mention this filename, so pointing the
        # table at it (without also rewriting that row's own commands) is caught here, instead of
        # every check up to this point finding a row that "looks" fine.
        consumer_label, filename = _find_staging_entry(label)
        if consumer_label is None:
            raise Fail(
                label, cls,
                "marked import-companion but is not staged by any entry in "
                "IMPORT_COMPANION_STAGING -- add one naming the sh-executed row and filename that "
                "stages and compiles it for real",
            )
        consumer_row = manifest_rows.get(consumer_label)
        if consumer_row is None:
            raise Fail(
                label, cls,
                f"staging consumer {consumer_label!r} has no manifest row -- nothing actually "
                f"compiles this companion for real any more",
            )
        if consumer_row["mode"] != "sh-executed":
            raise Fail(
                label, cls,
                f"staging consumer {consumer_label!r} exists but its mode is "
                f"{consumer_row['mode']!r}, not sh-executed -- it can no longer be the row that "
                f"stages and compiles this companion for real",
            )
        consumer_fence = fences_by_label.get(consumer_label)
        if consumer_fence is None:
            raise Fail(
                label, cls,
                f"staging consumer {consumer_label!r} has a manifest row but no fence in the doc "
                f"-- nothing actually compiles this companion for real any more",
            )
        if not _consumer_compiles_staged_file(consumer_fence, filename):
            raise Fail(
                label, cls,
                f"staging consumer {consumer_label!r} is registered (in IMPORT_COMPANION_STAGING) "
                f"to stage this companion as {filename!r}, but none of the consumer's own shown "
                f"lines is a real `mlrc {filename} ...`-shaped compile of it (checked after "
                f"comment-stripping and shell tokenization, requiring {filename!r} as a standalone "
                f"argument -- a comment, an echo/cat, or a longer filename that merely contains "
                f"{filename!r} as a substring does not count) -- the table entry does not match "
                f"what the consumer fence actually does, which is exactly what a retargeted (or "
                f"gutted) entry looks like",
            )

    return {"detail": f"exempt: {cls}"}


# ---------------------------------------------------------------------------
# Standing self-test: proves the fragment-wrapped emit order is load-bearing

def check_import_order_refusal(mlrc, workdir):
    """Empirically proves, on every run, that a real std import used by name
    (str_len is a compiler *builtin* on both backends and would give a false
    pass here -- str_cat is a genuine std/string.mlr-only function, per
    langaudit-core.md's own re-tested probe) is refused when placed after a
    declaration (the compiler names the misplaced import and ignores it),
    and resolved fine when placed first. This is the exact fact
    `build_fragment_source`'s fixed emit order depends on; if a future
    compiler change ever makes import placement stop mattering, this fails
    loudly rather than the wrapper's ordering silently becoming unnecessary
    and nobody noticing.
    """
    tmpdir = Path(tempfile.mkdtemp(prefix="import-order-selftest-", dir=workdir))
    good_src = tmpdir / "import_first.mlr"
    good_src.write_text(
        'import "std/string.mlr"\n\n'
        "struct S { u64 x }\n\n"
        'fn main() {\n    u64 r = str_cat("a", "b")\n    println_str(r)\n    exit(0)\n}\n'
    )
    bad_src = tmpdir / "import_after.mlr"
    bad_src.write_text(
        "struct S { u64 x }\n\n"
        'import "std/string.mlr"\n\n'
        'fn main() {\n    u64 r = str_cat("a", "b")\n    println_str(r)\n    exit(0)\n}\n'
    )

    good_out = tmpdir / "good"
    res_good = compile_and_run(mlrc, good_src, "x86_64", good_out)
    if not res_good["ok"] or res_good["stdout"] != "ab\n":
        return False, (
            f"import-first control case failed to compile+run+print 'ab' as expected: "
            f"{res_good}"
        )

    bad_out = tmpdir / "bad"
    rc, out, err = run_cmd([mlrc, str(bad_src), "--arch=x86_64", "-o", str(bad_out)])
    if rc == 0:
        return False, (
            "import-after-declaration was expected to FAIL to compile (the misplaced "
            f"import refused), but it compiled clean (rc=0). Either the compiler no longer has "
            f"this footgun (good news, but the doc's warning about it and this wrapper's "
            f"fixed emit order both need revisiting), or something else changed."
        )
    want = "`import` must precede every declaration in its file"
    if want not in err:
        return False, f"import-after-declaration failed as expected, but not with {want!r}: {err!r}"
    return True, f"control: 'ab' printed; import-after-declaration: rc={rc}, stderr={err.strip()!r}"


# ---------------------------------------------------------------------------
# Main


# External tools the `sh-executed` rows shell out to. A missing tool is otherwise invisible: the
# failing stage's status is masked by the last stage of the pipeline (`rc=1` instead of 127), and
# every zero-count pin (`... | grep -c X | grep -qx 0`) passes vacuously when the producer is absent.
# So the tools are probed up front -- present AND runnable (`--version` exits 0, which a not-found
# stub does not) -- and a missing one is a FAIL that names the tool and the fences that need it.
SH_REQUIRED_TOOLS = ("objdump", "llvm-objdump", "qemu-aarch64-static")


def install_qemu_shim():
    """The sh rows name `qemu-aarch64-static`, but Ubuntu 26.04's qemu-user ships only the plain
    `qemu-aarch64`. Resolve the binary through the suite's one resolver (tests/helpers/qemu_bin.sh,
    #769) and, when it is not already reachable under the suffixed name, put a private directory
    holding a `qemu-aarch64-static` link to it at the front of PATH for every row this run executes.
    The directory is removed at exit. Resolving nothing leaves PATH alone, so preflight_tools still
    names the missing tool."""
    import atexit
    import os
    helper = REPO_ROOT / "tests" / "helpers" / "qemu_bin.sh"
    try:
        p = subprocess.run(["bash", "-c", '. "$1"; qemu_bin aarch64', "_", str(helper)],
                           capture_output=True, text=True, timeout=20)
    except (OSError, subprocess.TimeoutExpired):
        return
    real = p.stdout.strip()
    if p.returncode != 0 or not real or Path(real).name == "qemu-aarch64-static":
        return
    shim = Path(tempfile.mkdtemp(prefix="doc_fence_qemu-"))
    (shim / "qemu-aarch64-static").symlink_to(real)
    atexit.register(shutil.rmtree, shim, True)
    os.environ["PATH"] = f"{shim}{os.pathsep}{os.environ.get('PATH', '')}"


def preflight_tools(fences, manifest_rows):
    """Returns a list of FAIL strings (empty when every tool the sh rows use is usable)."""
    users = {tool: [] for tool in SH_REQUIRED_TOOLS}
    for f in fences:
        row = manifest_rows.get(f["label"])
        if not row or row.get("mode") != "sh-executed":
            continue
        text = "\n".join(sh_lines(f["content"]))
        for tool in SH_REQUIRED_TOOLS:
            if re.search(r"(?<![\w-])" + re.escape(tool) + r"(?![\w-])", text):
                users[tool].append(f["label"])
    errors = []
    for tool, labels in users.items():
        if not labels:
            continue
        ok = False
        if shutil.which(tool):
            try:
                ok = subprocess.run([tool, "--version"], capture_output=True, timeout=20).returncode == 0
            except (OSError, subprocess.TimeoutExpired):
                ok = False
        if not ok:
            errors.append(
                f"FAIL missing tool {tool!r}: {len(labels)} sh-executed fence(s) need it and would "
                f"fail with a masked status or pass vacuously ({', '.join(labels[:4])}"
                f"{', ...' if len(labels) > 4 else ''}); install it or fix PATH"
            )
    # arm64 binfmt: needed by the rows that run an arm64 executable directly (compile_and_run ->
    # run_cmd([out_path])): whole-program / fragment-wrapped / arch-asm / legacy-fragment-wrapped rows
    # whose arch list names arm64. The sh rows call qemu-aarch64-static explicitly and do not need it.
    direct = []
    for f in fences:
        row = manifest_rows.get(f["label"])
        if not row or row.get("mode") not in ("whole-program", "fragment-wrapped", "arch-asm", "legacy-fragment-wrapped"):
            continue
        if any(a.startswith("arm64") for a in (row.get("arch") or "").split(",")):
            direct.append(f["label"])
    if direct:
        bm = Path("/proc/sys/fs/binfmt_misc")
        switch = bm / "status"
        switch_on = switch.is_file() and switch.read_text().strip() == "enabled"
        handler_on = any(n.is_file() and "enabled" in n.read_text() for n in bm.glob("*aarch64*")) if bm.is_dir() else False
        if not (switch_on and handler_on):
            errors.append(
                f"FAIL arm64 binfmt_misc is not usable (global switch enabled: {switch_on}, aarch64 handler enabled: "
                f"{handler_on}): {len(direct)} row(s) run an arm64 executable directly ({', '.join(direct[:4])}"
                f"{', ...' if len(direct) > 4 else ''})"
            )
    return errors

# --- lint and runtime check for absence pins in `sh-executed` rows -------------------------------
# Absence ("the compiled code has no X", "these two binaries differ") is easy to write so that it also
# passes when the producer printed nothing or an operand is missing: a count piped into `grep -qx 0`,
# `test ... -eq 0`, `grep -c ... | grep -qxv 1`, `wc -l`, a negation after a pipe, an `||` / `;` chain that
# lets a failed step fall through, `cmp` (which exits 2 on a missing file, so `! cmp -s` succeeds).
# Two layers, because a syntactic list can never be complete:
#  1. `lint_sh_line`, a fast filter. The one spelling of absence it accepts is
#         PRODUCER > F && grep -q "CONTROL" F && ! grep -q[E] PATTERN F
#     (every `!` starts a `&&` segment of that form, behind a positive control on the same FILE, with no
#     `||` or `;` on the line) and, for inequality of two binaries,
#         ... && test -s A && test -s B && ! cmp -s A B       (a loop may end `|| exit 1`, which can only
#     turn a failure into an abort, never mask one). Zero comparisons on counts are refused outright.
#  2. `starved_producer_check`, the backstop that does not care how a pin is spelled: every sh line naming
#     a tool is re-run with the tools stubbed to exit 0 and print nothing and MUST fail; every `cmp` line is
#     re-run with each operand's compile redirected to another name (the operand deleted) and MUST fail.
_NEG_GREP = re.compile(r"^! grep -a?q\w* (?:\"[^\"]*\"|\S+) (\S+)$")
_NEG_CMP = re.compile(r"^! cmp -s (\S+) (\S+)(?: \|\| exit 1)?(?:;.*)?$")
_ZERO_TESTS = [
    (re.compile(r"grep -qx\s+(?:0|\"0\"|'0')(?![\w.])"), "`grep -qx 0` (a zero count or a bare zero) -- vacuous when the producer prints nothing"),
    (re.compile(r"grep -(?:\w*x\w*v|\w*v\w*x)\w*"), "`grep -qxv` -- an inverted count test"),
    (re.compile(r"grep -a?c\w*.*(?:-eq|==|=) *\"?0\"?(?![\w.])"), "a count compared with 0"),
    (re.compile(r"\bwc -l\b"), "`wc -l` in a pin -- a line count of nothing is 0"),
]


def lint_sh_line(line):
    """Returns the list of problems with one sh line (empty = fine). Pure; also driven by the self-test."""
    problems = []
    for rx, why in _ZERO_TESTS:
        if rx.search(line):
            problems.append(why)
    segs = [s.strip() for s in line.split("&&")]
    segs[-1] = segs[-1].rstrip("'\" ")
    bangs = len(re.findall(r"(?<![\w$=])!(?=\s)", line))
    matched = 0
    has_neg_grep = False
    for i, s in enumerate(segs):
        m = _NEG_GREP.match(s)
        if m:
            matched += 1
            has_neg_grep = True
            fname = m.group(1)
            if not any(re.match(r"^grep -a?q\w* (?:\"[^\"]*\"|\S+) " + re.escape(fname) + r"$", o) for o in segs[:i]):
                problems.append(f"`! grep` on {fname} has no earlier positive `grep -q CONTROL {fname}` segment")
        elif _NEG_CMP.match(s):
            matched += 1
            ca, cb = _NEG_CMP.match(s).groups()
            for operand in (ca, cb):
                if f"test -s {operand}" not in segs[:i]:
                    problems.append(f"`! cmp -s {ca} {cb}` without an earlier `test -s {operand}` segment "
                                    f"(cmp exits 2 on a missing file, so the negation would succeed)")
    if bangs != matched:
        problems.append(f"{bangs - matched} `!` that does not start a `&&` segment of the form `! grep -q... PATTERN FILE` "
                        f"(a negation after a pipe, before a producer, or in a `;`/`||` chain)")
    if has_neg_grep:
        unquoted = re.sub(r'"[^"]*"', '""', line)
        if "||" in unquoted or ";" in unquoted:
            problems.append("`||` or `;` on a line that holds an `! grep` pin: a failed step can fall through to a later success")
    return problems


NEG_PIN_SELFTEST = [
    # (name, line, must_be_refused)
    ("doc form, llvm-objdump", "sh -c 'mlrc a.mlr --arch=arm64 -o k3 && llvm-objdump -D --triple=aarch64 k3 > k3.d && grep -q \"svc\" k3.d && ! grep -qE \"ldar|stlr\" k3.d'", False),
    ("doc form, --emit=asm listing", "sh -c 'mlrc a.mlr --arch=x86_64 --emit=asm -o k1.s && grep -aq \"syscall\" k1.s && ! grep -aq \"mfence\" k1.s'", False),
    ("doc form, binary inequality", "sh -c 'mlrc a.mlr --arch=x86_64 -o p1 && mlrc b.mlr --arch=x86_64 -o p2 && test -s p1 && test -s p2 && ! cmp -s p1 p2'", False),
    ("old idiom: count into grep -qx 0", "sh -c 'mlrc a.mlr --arch=arm64 -o k3 && llvm-objdump -D --triple=aarch64 k3 | grep -cE \"dsb|dmb\" | grep -qx 0'", True),
    ("A: grep -c on a file into grep -qx 0", "sh -c 'mlrc a.mlr --arch=x86_64 --emit=asm -o k1.s && grep -ac mfence k1.s | grep -qx 0'", True),
    ("B: quoted zero", "sh -c 'llvm-objdump k3 | grep -cE p | grep -qx \"0\"'", True),
    ("C: negation after a pipe", "sh -c 'llvm-objdump k3 | ! grep -qE p'", True),
    ("D: negated producer", "sh -c '! llvm-objdump k3 | grep -qE p'", True),
    ("E: test on a count", "sh -c 'test $(llvm-objdump k3 | grep -c p) -eq 0'", True),
    ("F: inverted count test", "sh -c 'llvm-objdump k3 | grep -c p | grep -qxv 1'", True),
    ("G: ; chain with 2>&1", "sh -c 'llvm-objdump k3 > k3.d 2>&1; ! grep -qE p k3.d'", True),
    ("H: ; and || fall-through", "sh -c 'llvm-objdump k3 > k3.d; ! grep -qE p k3.d || grep -q svc k3.d'", True),
    ("I: wc -l into grep -qx 0", "sh -c 'llvm-objdump k3 | grep p | wc -l | grep -qx 0'", True),
    ("doc form, loop with guarded cmp", "sh -c 'for r in a b; do mlrc m.mlr -o m1 && test -s r1 && test -s m1 && ! cmp -s r1 m1 || exit 1; done'", False),
    ("! cmp -s, operand B unguarded", "sh -c 'mlrc a.mlr -o p1 && mlrc b.mlr -o p2 && test -s p1 && ! cmp -s p1 p2'", True),
    ("! cmp -s, no guards (missing operand passes)", "sh -c 'mlrc a.mlr -o p1 && mlrc b.mlr -o p2 && ! cmp -s p1 p2'", True),
    ("negation with no control", "sh -c 'llvm-objdump k3 > k3.d && ! grep -qE p k3.d'", True),
    ("control on a different file", "sh -c 'llvm-objdump k3 > k3.d && grep -q svc other.d && ! grep -qE p k3.d'", True),
    ("|| after a pin", "sh -c 'llvm-objdump k3 > k3.d && grep -q svc k3.d && ! grep -qE p k3.d || true'", True),
]


def check_negative_pins_selftest():
    """Standing self-test of the lint, like the import-order self-test: returns (ok, message)."""
    wrong = []
    for name, line, refused in NEG_PIN_SELFTEST:
        got = bool(lint_sh_line(line))
        if got != refused:
            wrong.append(f"{name}: expected {'refused' if refused else 'accepted'}, lint said {'refused' if got else 'accepted'}")
    n_bad = sum(1 for c in NEG_PIN_SELFTEST if c[2])
    if wrong:
        return False, "; ".join(wrong)
    return True, f"{len(NEG_PIN_SELFTEST) - n_bad} accepted forms accepted, {n_bad} bypass spellings refused"


def check_negative_pins(fences, manifest_rows):
    errors = []
    for f in fences:
        row = manifest_rows.get(f["label"])
        if not row or row.get("mode") != "sh-executed":
            continue
        for line in sh_lines(f["content"]):
            for why in lint_sh_line(line):
                errors.append(f"FAIL {f['label']!r}: unsafe absence pin: {why} ({line[:80]}...)")
    return errors


_TOOL_RES = {tool: re.compile(r"(?<![\w-])" + re.escape(tool) + r"(?![\w-])") for tool in SH_REQUIRED_TOOLS}
_CMP_OPERANDS = re.compile(r"cmp -s (\S+) (\S+?)(?=\s|;|&|\||'|\"|$)")


def _exec_sh_line(line, args, cwd, env):
    subst = line
    for placeholder, real in SH_FILE_SUBST.items():
        subst = subst.replace(placeholder, real)
    subst = _subst_mlrc_in_sh_c(subst, args.mlrc)
    argv = shlex.split(subst)
    if argv and argv[0] == "mlrc":
        argv[0] = args.mlrc
    try:
        return subprocess.run(argv, cwd=cwd, capture_output=True, timeout=60, text=True, env=env).returncode
    except subprocess.TimeoutExpired:
        return RUN_CMD_TIMEOUT_SENTINEL


def starved_producer_check(fences, manifest_rows, args):
    """Runtime backstop for absence pins (see the block comment above). Returns a list of FAIL strings."""
    errors = []
    import os
    # One root for every scratch dir this check creates, removed in the `finally` below even if a
    # re-run raises, so no run leaves anything behind.
    root = Path(tempfile.mkdtemp(prefix="doc_fence_starved-"))
    stubdir = root / "stubs"
    stubdir.mkdir()
    for tool in SH_REQUIRED_TOOLS:
        stub = stubdir / tool
        stub.write_text("#!/bin/sh\nexit 0\n")
        stub.chmod(0o755)
    stub_env = dict(os.environ, PATH=f"{stubdir}{os.pathsep}{os.environ.get('PATH', '')}")
    real_env = dict(os.environ)
    n_runs = 0
    try:
        for f in fences:
            row = manifest_rows.get(f["label"])
            if not row or row.get("mode") != "sh-executed":
                continue
            label = f["label"]
            lines = sh_lines(f["content"])
            tool_idx = [i for i, l in enumerate(lines) if any(rx.search(l) for rx in _TOOL_RES.values())]
            cmp_idx = [i for i, l in enumerate(lines) if _CMP_OPERANDS.search(l)]
            if not tool_idx and not cmp_idx:
                continue
            if tool_idx:
                d = Path(tempfile.mkdtemp(prefix="tool-", dir=root))
                shutil.copy(args.sh_fixtures / "stub.mlr", d / "f.mlr")
                n_runs += 1
                for i, line in enumerate(lines):
                    rc = _exec_sh_line(line, args, d, stub_env)
                    if i in tool_idx and rc == 0:
                        errors.append(f"FAIL {label!r}: this line still PASSES with objdump/llvm-objdump/qemu-aarch64-static "
                                      f"replaced by stubs that print nothing (a vacuous pin): {line[:140]}")
                shutil.rmtree(d, ignore_errors=True)
            if cmp_idx:
                d = Path(tempfile.mkdtemp(prefix="cmp-", dir=root))
                shutil.copy(args.sh_fixtures / "stub.mlr", d / "f.mlr")
                n_runs += 1
                for line in lines:
                    _exec_sh_line(line, args, d, real_env)  # real run: creates every source file
                for i in cmp_idx:
                    line = lines[i]
                    for m in _CMP_OPERANDS.finditer(line):
                        for operand in m.groups():
                            for other in m.groups():
                                (d / other).unlink(missing_ok=True)
                            mutated, k = re.subn(r"-o " + re.escape(operand) + r"(?=[\s;&|'\"]|$)", "-o " + operand + ".starved", line)
                            if k == 0:
                                errors.append(f"FAIL {label!r}: cannot starve cmp operand {operand!r} (no `-o {operand}` in the line): {line[:120]}")
                                continue
                            if _exec_sh_line(mutated, args, d, real_env) == 0:
                                errors.append(f"FAIL {label!r}: this cmp line still PASSES with operand {operand!r} missing "
                                              f"(cmp exits 2, so a negation succeeds): {line[:140]}")
        return errors, n_runs
    finally:
        shutil.rmtree(root, ignore_errors=True)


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
    ap.add_argument("--skip-selftest", action="store_true", help=argparse.SUPPRESS)
    ap.add_argument("--keep-workdir", action="store_true")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args()

    args.mlrc = str(Path(args.mlrc).resolve())
    args.mlr = str(Path(args.mlr).resolve())
    args.sh_fixtures = Path(args.sh_fixtures).resolve()
    install_qemu_shim()

    doc_path = Path(args.doc)
    manifest_path = Path(args.manifest)
    preambles_path = Path(args.preambles)

    fences = parse_doc(doc_path)
    manifest_rows, manifest_order, declared_census = parse_manifest(manifest_path)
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

    hard_errors.extend(f"FAIL tag: {e}" for e in check_fence_tags(fences))

    for lbl in declared_census["pins"] + declared_census["unpinnable"]:
        if lbl not in manifest_label_set:
            hard_errors.append(f"FAIL declared_pins/declared_unpinnable names {lbl!r}, which is not in the manifest")
    overlap = set(declared_census["pins"]) & set(declared_census["unpinnable"])
    if overlap:
        hard_errors.append(f"FAIL declared_pins and declared_unpinnable overlap: {sorted(overlap)}")

    # declared_sh_required is the sh-executed counterpart of declared_pins: every label in it
    # must be a real sh-executed row with a non-empty sh_required_lines cell, and every row that
    # actually carries required lines must be named here -- so blanking a row's required lines (or
    # quietly dropping the whole column's content) is visible in this declared list instead of the
    # gate just staying green through it, the same defense declared_pins gives expect_stdout.
    declared_sh_required_set = set(declared_census["sh_required"])
    for lbl in declared_census["sh_required"]:
        if lbl not in manifest_label_set:
            hard_errors.append(f"FAIL declared_sh_required names {lbl!r}, which is not in the manifest")
            continue
        row = manifest_rows[lbl]
        if row["mode"] != "sh-executed":
            hard_errors.append(f"FAIL declared_sh_required names {lbl!r}, whose mode is {row['mode']!r}, not sh-executed")
        elif not row.get("sh_required_lines", "").strip():
            hard_errors.append(f"FAIL declared_sh_required names {lbl!r}, but its sh_required_lines cell is empty")
    for lbl, row in manifest_rows.items():
        if row["mode"] == "sh-executed" and row.get("sh_required_lines", "").strip() and lbl not in declared_sh_required_set:
            hard_errors.append(f"FAIL {lbl!r} has a non-empty sh_required_lines cell but is not named in declared_sh_required")

    hard_errors.extend(preflight_tools(fences, manifest_rows))
    hard_errors.extend(check_negative_pins(fences, manifest_rows))
    starved_runs = 0
    if not hard_errors:
        starved_errors, starved_runs = starved_producer_check(fences, manifest_rows, args)
        hard_errors.extend(starved_errors)
        if not starved_errors:
            print(f"PASS  starved-producer check: {starved_runs} fence re-runs with tools stubbed / cmp operands removed, every tool line and cmp line failed")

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
    transforms_used = []
    sh_transcripts = {}

    for label in fence_labels:  # doc order
        row = manifest_rows[label]
        mode = row["mode"]
        fence = fences_by_label[label]
        if mode in EXEC_MODES:
            mode_counts[mode] = mode_counts.get(mode, 0) + 1
            try:
                info = check_exec_row(row, fence, args, workdir, preambles, fences_by_label)
                passes.append((label, mode, info.get("detail", "")))
                if info.get("transform"):
                    transforms_used.append((label, info["transform"]))
                if mode == "sh-executed" and "transcript" in info:
                    sh_transcripts[label] = info
                if args.verbose:
                    print(f"PASS  {label:40s} [{mode}] {info.get('detail','')}")
            except Fail as e:
                failures.append(e)
                print(f"FAIL  {label:40s} [{mode}] {e.detail}", file=sys.stderr)
        elif mode in EXEMPT_CLASSES:
            exempt_counts[mode] = exempt_counts.get(mode, 0) + 1
            try:
                info = check_exempt_row(row, fence, args, workdir, manifest_rows, fences_by_label)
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

    census_failures = []
    for m, want in declared_census["mode"].items():
        got = mode_counts.get(m, 0)
        if got != want:
            census_failures.append(f"declared_census: mode {m!r} declared {want}, actual {got}")
    for m in mode_counts:
        if m not in declared_census["mode"]:
            census_failures.append(f"declared_census: mode {m!r} has {mode_counts[m]} row(s) but no declared count at all")
    for c, want in declared_census["exempt"].items():
        got = exempt_counts.get(c, 0)
        if got != want:
            census_failures.append(f"declared_census: exempt {c!r} declared {want}, actual {got}")
    for c in exempt_counts:
        if c not in declared_census["exempt"]:
            census_failures.append(f"declared_census: exempt {c!r} has {exempt_counts[c]} row(s) but no declared count at all")
    for lbl in declared_census["pins"]:
        if not (manifest_rows[lbl].get("expect_stdout") or "").strip():
            census_failures.append(f"declared_pins names {lbl!r}, but its expect_stdout is empty -- a required pin was dropped")
    for e in census_failures:
        print(f"FAIL  {e}", file=sys.stderr)

    overrides = parse_budget_overrides(Path(args.budget_overrides))
    budget_failures = []
    for cls, base_budget in BUDGETS.items():
        n = exempt_counts.get(cls, 0)
        effective_budget = base_budget
        if cls in overrides:
            effective_budget, reason = overrides[cls]
            print(f"NOTE  budget override: {cls!r} allowed={effective_budget} (base {base_budget}): {reason}")
        if cls in overrides and n != effective_budget:
            budget_failures.append(
                f"budget override for {cls!r} allows {effective_budget} but the doc has {n} -- an "
                f"override is an EXACT count, never a ceiling (unused slack would let rows be added "
                f"silently); set it to {n} or delete it"
            )
            print(f"FAIL  budget: {budget_failures[-1]}", file=sys.stderr)
        elif n > effective_budget:
            budget_failures.append(
                f"exempt class {cls!r} has {n} row(s), budget is {effective_budget} "
                f"(base {base_budget}{', overridden' if cls in overrides else ''}) -- "
                f"needs an override with a reason in tests/golden/language_md_fence_budget_overrides.tsv"
            )
            print(f"FAIL  budget: {budget_failures[-1]}", file=sys.stderr)

    for cls, base_budget in MODE_BUDGETS.items():
        n = mode_counts.get(cls, 0)
        effective_budget = base_budget
        if cls in overrides:
            effective_budget, reason = overrides[cls]
            print(f"NOTE  budget override: {cls!r} allowed={effective_budget} (base {base_budget}): {reason}")
        if cls in overrides and n != effective_budget:
            budget_failures.append(
                f"budget override for {cls!r} allows {effective_budget} but the doc has {n} -- an "
                f"override is an EXACT count, never a ceiling (unused slack would let rows be added "
                f"silently); set it to {n} or delete it"
            )
            print(f"FAIL  budget: {budget_failures[-1]}", file=sys.stderr)
        elif n > effective_budget:
            budget_failures.append(
                f"execution mode {cls!r} has {n} row(s), budget is {effective_budget} "
                f"(base {base_budget}{', overridden' if cls in overrides else ''}) -- "
                f"needs an override with a reason in tests/golden/language_md_fence_budget_overrides.tsv"
            )
            print(f"FAIL  budget: {budget_failures[-1]}", file=sys.stderr)

    selftest_ok = True
    if not args.skip_selftest:
        selftest_ok, selftest_detail = check_import_order_refusal(args.mlrc, workdir)
        status = "PASS" if selftest_ok else "FAIL"
        stream = sys.stdout if selftest_ok else sys.stderr
        print(f"{status}  import-order self-test: {selftest_detail}", file=stream)
        lint_ok, lint_detail = check_negative_pins_selftest()
        selftest_ok = selftest_ok and lint_ok
        print(f"{'PASS' if lint_ok else 'FAIL'}  absence-pin lint self-test: {lint_detail}",
              file=sys.stdout if lint_ok else sys.stderr)

    print()
    print("=== census ===")
    print(f"total fences:   {total}")
    print("executed by mode:")
    for m in sorted(EXEC_MODES):
        budget = MODE_BUDGETS.get(m)
        budget_str = f" (budget {budget})" if budget is not None else ""
        print(f"  {m:20s} {mode_counts.get(m, 0)}{budget_str}")
    print(f"  {'(executed total)':20s} {total_executed}")
    print("exempt by class:")
    for c in sorted(EXEMPT_CLASSES):
        budget = BUDGETS.get(c)
        budget_str = f" (budget {budget})" if budget is not None else ""
        print(f"  {c:20s} {exempt_counts.get(c, 0)}{budget_str}")
    print(f"  {'(exempt total)':20s} {total_exempt}")
    print(f"executed + exempt = {total_executed} + {total_exempt} = {total_executed + total_exempt} "
          f"(total fences = {total})")

    print(f"declared pins: {len(declared_census['pins'])} required, all present" if not census_failures
          else f"declared pins: {len(declared_census['pins'])} required (see FAIL lines above)")
    print(f"declared unpinnable: {len(declared_census['unpinnable'])} ({', '.join(declared_census['unpinnable'])})")

    print("opt-in transforms used:", len(transforms_used))
    for lbl, tr in transforms_used:
        print(f"  {lbl}: {tr}")

    print("sh-executed lines: RUN / SKIP per row:")
    for lbl, info in sh_transcripts.items():
        print(f"  {lbl}: {info['executed']} run, {info['skipped']} skipped")
        for line in info["transcript"]:
            print(f"    {line}")

    ok = True
    if total_executed + total_exempt != total:
        print("FAIL  invariant violated: executed + exempt != total fences", file=sys.stderr)
        ok = False
    if failures:
        print(f"\n{len(failures)} row failure(s) (see FAIL lines above).", file=sys.stderr)
        ok = False
    if budget_failures:
        ok = False
    if census_failures:
        ok = False
    if not selftest_ok:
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
