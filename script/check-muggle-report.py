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

# Finding headings: singular "Finding" or "F1."/"F2." anywhere, never plural "## Findings".
FINDING_NAMED_RE = re.compile(
    r"^(#{1,6})\s+(?:Finding(?:\b|[\s:#0-9])|F-?\d+(?:[\s:.\-\u2014]|$))",
    re.I,
)
FINDING_NUMBERED_RE = re.compile(
    r"^(#{1,6})\s+\d+(?:[.):\-\u2014]|\s|$)",
)
FINDINGS_SECTION_RE = re.compile(r"\b(?:Findings|Defects|Issues)\b", re.I)
NO_FINDINGS_RE = re.compile(r"\b(?:no|zero|0)\s+(?:findings|defects|issues)\b", re.I)
ANY_HEADING_RE = re.compile(r"^(#{1,6})\s+(.*)$")
HR_RE = re.compile(r"^[-*_]{3,}\s*$")

FIELD_SPECS: list[tuple[str, str]] = [
    ("Screen", r"Screen"),
    ("Exact taps", r"Exact\s+taps"),
    ("Before/after PNG", r"Before\s*(?:/|and)\s*after\s+PNGs?"),
    ("Exact words", r"Exact\s+words(?:\s+on\s+screen)?"),
    ("sha", r"sha"),
    ("Device", r"Device(?:\s*(?:/|and)\s*Viewport)?"),
    ("Persona", r"Persona"),
]
ANCHOR_FIELDS = frozenset({"Screen", "Exact taps", "Before/after PNG", "Exact words"})
_LABEL_ALT = "|".join(f"(?:{pat})" for _, pat in FIELD_SPECS)

PIPE_SPLIT_RE = re.compile(
    r" \| (?=(?:\*\*|__)?\s*(?:" + _LABEL_ALT + r")\s*(?:\*\*|__)?\s*:)",
    re.I,
)

REQUIRED_FIELDS: list[tuple[str, re.Pattern[str]]] = [
    (
        name,
        re.compile(
            r"^(?:[-*+]\s+|\d+[.)]\s+)?(?:\*\*|__)?\s*" + pat + r"\s*(?:\*\*|__)?\s*:(.*)$",
            re.I,
        ),
    )
    for name, pat in FIELD_SPECS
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


class _Section:
    def __init__(self, title: str, level: int) -> None:
        self.title = title
        self.level = level
        self.has_finding = False
        self.lines: list[str] = []


class _Block:
    def __init__(
        self,
        label: str | None,
        start_line: int,
        heading_level: int | None,
        named: bool,
        in_section: bool,
    ) -> None:
        self.label = label
        self.start_line = start_line
        self.heading_level = heading_level
        self.named = named
        self.in_section = in_section
        self.present: dict[str, bool] = {}
        self.active_field: str | None = None


def match_field_segment(segment: str) -> tuple[str, str] | None:
    stripped = segment.strip()
    for field_name, pat in REQUIRED_FIELDS:
        m = pat.match(stripped)
        if m:
            return field_name, strip_md_inline(m.group(1))
    return None


def parse_field_entries(line: str) -> list[tuple[str, str]]:
    stripped = line.strip()
    if not stripped:
        return []
    parts = PIPE_SPLIT_RE.split(stripped)
    first = match_field_segment(parts[0])
    if first is None:
        return []
    entries = [first]
    for part in parts[1:]:
        matched = match_field_segment(part)
        if matched is not None:
            entries.append(matched)
        else:
            prev_name, prev_val = entries[-1]
            joined = f"{prev_val} | {part}" if prev_val else part
            entries[-1] = (prev_name, strip_md_inline(joined))
    return entries


def is_finding(block: _Block) -> bool:
    if block.named:
        return True
    if not (ANCHOR_FIELDS & block.present.keys()):
        return False
    if block.in_section:
        return True
    return len(block.present) >= 2


def validate_report(report_path: str) -> tuple[list[str], int]:
    errors: list[str] = []
    try:
        with open(report_path, encoding="utf-8", errors="replace") as fh:
            text = fh.read()
    except OSError as exc:
        return [f"cannot read report {report_path}: {exc}"], 0

    sections: list[_Section] = []
    block: _Block | None = None
    pending_heading: tuple[str, int] | None = None
    checked = 0

    def flush_block() -> None:
        nonlocal block, checked
        if block is None:
            return
        if is_finding(block):
            checked += 1
            for sec in sections:
                sec.has_finding = True
            missing = [name for name, _ in REQUIRED_FIELDS if not block.present.get(name, False)]
            if missing:
                where = f"'{block.label}'" if block.label is not None else f"at line {block.start_line}"
                errors.append(
                    f"Finding {where} is missing required field(s): {', '.join(missing)}"
                )
        block = None

    def close_section(sec: _Section) -> None:
        if not sec.has_finding and not NO_FINDINGS_RE.search("\n".join(sec.lines)):
            errors.append(
                f"Findings section '{sec.title}' has no findings and does not state no findings/defects/issues"
            )

    for line_no, raw in enumerate(text.replace("\r", "").splitlines(), start=1):
        stripped = raw.strip()
        hm = ANY_HEADING_RE.match(stripped)
        if hm:
            level = len(hm.group(1))
            heading_text = hm.group(2)
            is_named = bool(FINDING_NAMED_RE.match(stripped))
            is_numbered = bool(FINDING_NUMBERED_RE.match(stripped))
            is_section_head = bool(FINDINGS_SECTION_RE.search(heading_text))

            if (
                block is not None
                and block.heading_level is not None
                and level > block.heading_level
                and not is_named
            ):
                block.active_field = None
                for sec in sections:
                    sec.lines.append(raw)
                continue

            flush_block()
            pending_heading = None
            while sections and level <= sections[-1].level:
                close_section(sections.pop())
            if is_section_head:
                sections.append(_Section(stripped, level))
                continue

            in_sec = bool(sections)
            if is_named or (in_sec and is_numbered):
                block = _Block(stripped, line_no, level, named=True, in_section=in_sec)
            else:
                pending_heading = (stripped, level)
            continue

        if HR_RE.match(stripped):
            flush_block()
            pending_heading = None
            continue

        for sec in sections:
            sec.lines.append(raw)

        entries = parse_field_entries(raw)
        if entries:
            for fname, val in entries:
                if block is not None and fname in block.present:
                    flush_block()
                    pending_heading = None
                if block is None:
                    if pending_heading is not None:
                        label, hlevel = pending_heading
                        pending_heading = None
                    else:
                        label, hlevel = None, None
                    block = _Block(label, line_no, hlevel, named=False, in_section=bool(sections))
                block.active_field = fname
                block.present[fname] = bool(val)
            continue

        if block is not None and block.active_field is not None and not block.present.get(block.active_field, False):
            if strip_md_inline(raw):
                block.present[block.active_field] = True

    flush_block()
    while sections:
        close_section(sections.pop())
    return errors, checked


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
    checked = 0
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
            rep_errors, checked = validate_report(report_path)
            errors.extend(rep_errors)

    if errors:
        for err in errors:
            print(f"check-muggle-report: FAIL: {err}", file=sys.stderr)
        return 1

    print(f"check-muggle-report: ok ({checked} findings checked)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
