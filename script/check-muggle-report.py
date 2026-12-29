#!/usr/bin/env python3
"""R23: Validate a muggle walk folder (screenshots/ filenames and report.md Finding blocks).

Usage:
  check-muggle-report.py [--screenshots-dir <dir>] [--report <file>] [<walk-dir>]

Checks:
  1. Every screenshot in screenshots/ matches <seq>-<unit>-<screen>.png with zero
     verdict words (pass, fail, bug, broken, hold, etc.), and is a regular .png file.
  2. Every Finding block in report.md includes all 7 required fields from the
     muggle Finding contract with non-empty values:
     Screen, Exact taps, Before/after PNG, Exact words, sha, Device, Persona.

Fails closed (exit 1) on any violation.
"""
from __future__ import annotations

import argparse
import os
import re
import stat
import sys

NAME_RE = re.compile(
    r"^([0-9]+)-([A-Za-z0-9][A-Za-z0-9_]*)-([A-Za-z0-9](?:[A-Za-z0-9_-]*[A-Za-z0-9])?)\.png$"
)

VERDICT_WORDS = frozenset({
    "pass", "passed", "passing",
    "fail", "failed", "failing", "failure",
    "hold", "held", "verdict",
    "ok", "okay", "good", "bad", "great", "poor", "worse", "worst",
    "clean", "approved", "approve", "rejected", "reject",
    "blocker", "blocking", "blocked",
    "stuck", "lost", "annoyed", "annoying",
    "confused", "confusing", "confusion",
    "frustrated", "frustrating", "overwhelming", "overwhelmed",
    "cluttered", "ugly", "jargon", "unclear",
    "misleading", "lying", "unusable",
    "friction", "finding", "findings",
    "suspect", "suspicious", "weird", "terrible", "awful", "horrible",
    "bug", "buggy", "defect", "defects",
    "broken", "wrong", "deadend", "trap", "bluff",
    "p0", "p1", "p2", "p3", "sev0", "sev1", "sev2", "sev3",
    "warn", "warning", "issue", "problem", "flaw",
    "fix", "fixme", "todo", "hack", "slop",
})

VERDICT_PHRASES = frozenset({
    ("dead", "end"),
    ("not", "run"),
    ("looks", "good"),
    ("too", "hard"),
    ("too", "busy"),
    ("no", "bug"),
    ("no", "issue"),
    ("no", "problem"),
    ("must", "fix"),
    ("needs", "fix"),
})

# Finding block start: singular "Finding" or "F1."/"F2." heading or inline header, never plural "## Findings".
FINDING_HEADING_RE = re.compile(
    r"^(#{1,6})\s+(?:Finding(?:\b|[\s:#0-9])|F-?\d+(?:[\s:.\-\u2014]|$))",
    re.I,
)
FINDING_INLINE_RE = re.compile(
    r"^(?:[-*+]\s+)?(?:\*\*|__)?(?:Finding(?:\s+#?\d+)?|F-?\d+)(?:\s*[:.\-\u2014]|\s*\*\*|\s*__)",
    re.I,
)
ANY_HEADING_RE = re.compile(r"^(#{1,6})\s+(.*)$")
HR_RE = re.compile(r"^[-*_]{3,}\s*$")

REQUIRED_FIELDS: list[tuple[str, re.Pattern[str]]] = [
    ("Screen", re.compile(r"^(?:[-*+]\s+|\d+[.)]\s+)?(?:\*\*|__)?\s*Screen\s*(?:\*\*|__)?\s*:(.*)$", re.I)),
    ("Exact taps", re.compile(r"^(?:[-*+]\s+|\d+[.)]\s+)?(?:\*\*|__)?\s*Exact\s+taps\s*(?:\*\*|__)?\s*:(.*)$", re.I)),
    ("Before/after PNG", re.compile(r"^(?:[-*+]\s+|\d+[.)]\s+)?(?:\*\*|__)?\s*Before\s*(?:/|and)\s*after\s+PNGs?\s*(?:\*\*|__)?\s*:(.*)$", re.I)),
    ("Exact words", re.compile(r"^(?:[-*+]\s+|\d+[.)]\s+)?(?:\*\*|__)?\s*Exact\s+words\s*(?:\*\*|__)?\s*:(.*)$", re.I)),
    ("sha", re.compile(r"^(?:[-*+]\s+|\d+[.)]\s+)?(?:\*\*|__)?\s*sha\s*(?:\*\*|__)?\s*:(.*)$", re.I)),
    ("Device", re.compile(r"^(?:[-*+]\s+|\d+[.)]\s+)?(?:\*\*|__)?\s*Device(?:\s*(?:/|and)\s*Viewport)?\s*(?:\*\*|__)?\s*:(.*)$", re.I)),
    ("Persona", re.compile(r"^(?:[-*+]\s+|\d+[.)]\s+)?(?:\*\*|__)?\s*Persona\s*(?:\*\*|__)?\s*:(.*)$", re.I)),
]


def split_tokens(segment: str) -> list[str]:
    split = re.sub(r"([a-z0-9])([A-Z])", r"\1-\2", segment)
    split = re.sub(r"([A-Z]+)([A-Z][a-z])", r"\1-\2", split)
    return [tok for tok in re.split(r"[-_]+", split.lower()) if tok]


def validate_screenshots(shots_dir: str) -> list[str]:
    errors: list[str] = []
    if not os.path.exists(shots_dir):
        return errors
    if os.path.islink(shots_dir) or not os.path.isdir(shots_dir):
        return [f"screenshots path is not a real directory: {shots_dir}"]
    for name in sorted(os.listdir(shots_dir)):
        full = os.path.join(shots_dir, name)
        if os.path.islink(full):
            errors.append(f"symlink not allowed in screenshots/: {name}")
            continue
        st = os.lstat(full)
        if not stat.S_ISREG(st.st_mode):
            errors.append(f"non-file entry not allowed in screenshots/: {name}")
            continue
        if not name.endswith(".png"):
            errors.append(f"non-PNG file in screenshots/: {name}")
            continue
        m = NAME_RE.match(name)
        if not m:
            errors.append(f"filename does not match <seq>-<unit>-<screen>.png: {name}")
            continue
        _, unit, screen = m.group(1), m.group(2), m.group(3)
        toks = split_tokens(unit) + split_tokens(screen)
        bad_word = next((t for t in toks if t in VERDICT_WORDS), None)
        if bad_word:
            errors.append(f"filename contains verdict word '{bad_word}': {name}")
            continue
        bad_phrase = next(((a, b) for a, b in zip(toks, toks[1:]) if (a, b) in VERDICT_PHRASES), None)
        if bad_phrase:
            errors.append(f"filename contains verdict phrase '{bad_phrase[0]}-{bad_phrase[1]}': {name}")
    return errors


def strip_md_inline(value: str) -> str:
    s = value.strip()
    s = re.sub(r"^(\*\*|__)+", "", s)
    s = re.sub(r"(\*\*|__)+$", "", s)
    return s.strip()


def extract_finding_blocks(text: str) -> list[tuple[str, list[str]]]:
    blocks: list[tuple[str, list[str]]] = []
    current_title: str | None = None
    current_level: int | None = None
    current_lines: list[str] = []

    def flush() -> None:
        nonlocal current_title, current_level, current_lines
        if current_title is not None:
            blocks.append((current_title, current_lines))
        current_title = None
        current_level = None
        current_lines = []

    for raw in text.replace("\r", "").splitlines():
        stripped = raw.strip()
        hm = ANY_HEADING_RE.match(stripped)
        if hm:
            level = len(hm.group(1))
            if FINDING_HEADING_RE.match(stripped):
                flush()
                current_title = stripped
                current_level = level
                continue
            if current_title is not None and (current_level is None or level <= current_level):
                flush()
            continue
        if FINDING_INLINE_RE.match(stripped):
            flush()
            current_title = stripped
            current_level = None
            continue
        if HR_RE.match(stripped) and current_title is not None:
            flush()
            continue
        if current_title is not None:
            current_lines.append(raw)

    flush()
    return blocks


def match_field_line(line: str) -> tuple[str, str] | None:
    stripped = line.strip()
    for field_name, pat in REQUIRED_FIELDS:
        m = pat.match(stripped)
        if m:
            return field_name, strip_md_inline(m.group(1))
    return None


def validate_report(report_path: str) -> list[str]:
    errors: list[str] = []
    try:
        with open(report_path, encoding="utf-8", errors="replace") as fh:
            text = fh.read()
    except OSError as exc:
        return [f"cannot read report {report_path}: {exc}"]

    blocks = extract_finding_blocks(text)
    for title, lines in blocks:
        present: dict[str, bool] = {}
        active_field: str | None = None
        for line in lines:
            matched = match_field_line(line)
            if matched is not None:
                fname, val = matched
                active_field = fname
                if val:
                    present[fname] = True
                else:
                    present.setdefault(fname, False)
                continue
            if active_field is not None and not present.get(active_field, False):
                if strip_md_inline(line):
                    present[active_field] = True
        missing = [name for name, _ in REQUIRED_FIELDS if not present.get(name, False)]
        if missing:
            errors.append(
                f"Finding '{title}' is missing required field(s): {', '.join(missing)}"
            )
    return errors


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        prog="check-muggle-report.py",
        description="Validate muggle walk screenshot filenames and 7-field Finding blocks.",
    )
    parser.add_argument("walk_dir", nargs="?", help="Walk folder containing screenshots/ and report.md")
    parser.add_argument("--screenshots-dir", dest="screenshots_dir", help="Explicit screenshots directory")
    parser.add_argument("--report", dest="report", help="Explicit report markdown file")
    args = parser.parse_args(argv)

    if not args.walk_dir and not args.screenshots_dir and not args.report:
        parser.error("provide <walk-dir>, --screenshots-dir, or --report")

    errors: list[str] = []
    shots_dir = args.screenshots_dir
    report_path = args.report

    if args.walk_dir:
        if os.path.islink(args.walk_dir) or not os.path.isdir(args.walk_dir):
            print(f"check-muggle-report: walk directory does not exist: {args.walk_dir}", file=sys.stderr)
            return 1
        if shots_dir is None:
            shots_dir = os.path.join(args.walk_dir, "screenshots")
        if report_path is None:
            candidate = os.path.join(args.walk_dir, "report.md")
            if os.path.exists(candidate):
                report_path = candidate

    if shots_dir is not None:
        if args.screenshots_dir and not os.path.exists(shots_dir):
            errors.append(f"screenshots directory does not exist: {shots_dir}")
        else:
            errors.extend(validate_screenshots(shots_dir))

    if report_path is not None:
        if not os.path.isfile(report_path):
            errors.append(f"report file does not exist: {report_path}")
        else:
            errors.extend(validate_report(report_path))

    if errors:
        for err in errors:
            print(f"check-muggle-report: FAIL: {err}", file=sys.stderr)
        return 1

    print("check-muggle-report: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
