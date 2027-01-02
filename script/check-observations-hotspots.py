#!/usr/bin/env python3
"""Promote recurring team observations and scan weekly structural hot spots (#2775).

Two modes (choose one):

1. ``--promote-observations``
   Reads ``--tsv <path>`` (default ``~/agent-state/team-observations.tsv``) and
   selects rows with ``status == "open"``, ``count >= 2``, and
   ``fix_ticket in ("", "-")``.
   - ``--dry-run`` (default): prints planned ``/correct`` issue payloads without
     calling ``gh`` or modifying the TSV or state file.
   - ``--apply``: creates deduplicated ``ready-for-agent`` issues via ``--gh-bin``
     under the shared auto-file gates (max 2/24h, max 5/7d, exact-key dedup,
     24h post-close cooldown, 2-strike circuit breaker in 14d), caps each run
     with ``--max-per-run`` (default 2), and atomically writes ``#<number>`` back
     into column 5 (``fix_ticket``) of the TSV.

2. ``--scan-hotspots --repo-root <path>``
   Scans tracked source/script files for giant files (> 600 lines, excluding
   generated, vendor, binary, and lockfiles) and optional ``--test-timings``
   JSON for test runtime outliers (> 90s). Returns at most 2 highest-impact
   ``digest_only`` findings sorted deterministically by severity and ratio.
   Never calls ``gh`` or auto-files issues.

Exit codes:
  0  completed (including dry-run, skips, and digest-only hotspot findings)
  1  one or more ``gh`` failures occurred during ``--apply``
  2  usage, missing file, or invalid JSON/timestamp error
"""
from __future__ import annotations

import argparse
import dataclasses
import datetime as dt
import json
import math
import os
import pathlib
import re
import subprocess
import sys
import tempfile
from typing import Any

DEFAULT_TSV = "~/agent-state/team-observations.tsv"
DEFAULT_STATE_FILE = "~/.claude/state/team-audit-auto-file.json"
DEFAULT_REPO = "mingster/dotfiles"
DEFAULT_GH_BIN = "gh"
DEFAULT_MAX_PER_RUN = 2

MAX_PER_24H = 2
MAX_PER_7D = 5
COOLDOWN_SECONDS = 24 * 3600
STRIKE_WINDOW_SECONDS = 14 * 86400
CIRCUIT_BREAKER_STRIKE = 3

DEFAULT_GIANT_FILE_LINES = 600
DEFAULT_TEST_OUTLIER_S = 90.0
HOTSPOT_WEEKLY_CAP = 2

DEFAULT_LABELS = ("P1", "ready-for-agent", "role:ops", "size:S")
ESCALATION_LABELS = ("owner", "P1", "role:ops", "size:S")

SLUG_RE = re.compile(r"[^a-z0-9._-]+")
ISSUE_NUM_RE = re.compile(r"/issues/(\d+)\b")
BARE_NUM_RE = re.compile(r"^#?(\d+)$")

EXCLUDED_DIRS = frozenset((
    ".git", "node_modules", "vendor", "dist", "build", "coverage", ".next",
    ".nuxt", ".venv", "venv", "__pycache__", "target", "Pods", "DerivedData",
    "generated", "gen", "_outdated", ".cache", "tmp",
))
EXCLUDED_FILENAMES = frozenset((
    "package-lock.json", "yarn.lock", "pnpm-lock.yaml", "bun.lockb", "bun.lock",
    "Cargo.lock", "Gemfile.lock", "composer.lock", "poetry.lock", "uv.lock",
    "Pipfile.lock", "Podfile.lock", "go.sum", "flake.lock", "mix.lock",
    "packages.lock.json",
))
EXCLUDED_SUFFIXES = (
    ".lock", ".min.js", ".min.css", ".min.mjs", ".map", ".generated.ts",
    ".generated.js", ".generated.py", ".g.dart", ".pb.go", ".pb.py", "_pb2.py",
    ".d.ts", ".snap", ".svg", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".pdf",
    ".ico", ".woff", ".woff2", ".ttf", ".otf", ".zip", ".tar", ".gz", ".bz2",
    ".xz", ".sqlite", ".db", ".bin", ".pyc", ".pyo", ".so", ".dylib", ".a",
    ".class", ".jar",
)
SOURCE_EXTENSIONS = frozenset((
    ".py", ".sh", ".bash", ".zsh", ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs",
    ".mts", ".cts", ".go", ".rs", ".rb", ".php", ".java", ".kt", ".kts",
    ".swift", ".c", ".cc", ".cpp", ".h", ".hpp", ".cs", ".lua", ".pl", ".sql",
    ".scala", ".ex", ".exs", ".dart",
))
SEVERITY_RANK = {"P0": 0, "P1": 1, "P2": 2}


class CliError(Exception):
    """Error mapped to exit code 2."""


@dataclasses.dataclass
class ObservationRow:
    """Single line from team-observations.tsv with lossless round-trip metadata."""

    line_no: int
    raw_content: str
    ending: str
    kind: str  # "blank", "header", "malformed", "data"
    parts: list[str]
    reason: str = ""

    def render(self) -> str:
        return ("\t".join(self.parts) if self.kind == "data" else self.raw_content) + self.ending


def parse_ts(val: Any) -> dt.datetime | None:
    if not val or not isinstance(val, str):
        return None
    text = val.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        parsed = dt.datetime.fromisoformat(text)
    except ValueError:
        return None
    return (parsed if parsed.tzinfo else parsed.replace(tzinfo=dt.timezone.utc)).astimezone(dt.timezone.utc)


def fmt_ts(val: dt.datetime) -> str:
    return val.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def slugify(text: str, limit: int = 48) -> str:
    return SLUG_RE.sub("-", text.lower()).strip("-._")[:limit].rstrip("-._") or "item"


def split_line_ending(raw: str) -> tuple[str, str]:
    for ending in ("\r\n", "\n", "\r"):
        if raw.endswith(ending):
            return raw[: -len(ending)], ending
    return raw, ""


def atomic_write_text(path: pathlib.Path, content: str, prefix: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    mode = (path.stat().st_mode & 0o777) if path.exists() else None
    fd, tmp_name = tempfile.mkstemp(dir=str(path.parent), prefix=prefix)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as fh:
            fh.write(content)
            fh.flush()
            os.fsync(fh.fileno())
        if mode is not None:
            os.chmod(tmp_name, mode)
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def load_observations(path: pathlib.Path) -> list[ObservationRow]:
    if not path.is_file():
        raise CliError(f"observations TSV not found: {path}")
    try:
        with path.open("r", encoding="utf-8", newline="") as fh:
            raw_lines = fh.readlines()
    except OSError as exc:
        raise CliError(f"cannot read observations TSV {path}: {exc}") from exc

    rows: list[ObservationRow] = []
    for idx, raw in enumerate(raw_lines, start=1):
        content, ending = split_line_ending(raw)
        if not content.strip():
            rows.append(ObservationRow(idx, content, ending, "blank", []))
            continue
        parts = content.split("\t")
        if len(parts) >= 2 and parts[0].strip().lower() == "date" and parts[1].strip().lower() == "finding":
            rows.append(ObservationRow(idx, content, ending, "header", parts))
        elif len(parts) < 4:
            rows.append(ObservationRow(idx, content, ending, "malformed", parts, f"expected >= 4 columns, got {len(parts)}"))
        elif not parts[1].strip():
            rows.append(ObservationRow(idx, content, ending, "malformed", parts, "empty finding"))
        elif not parts[3].strip().isdigit():
            rows.append(ObservationRow(idx, content, ending, "malformed", parts, f"invalid count {parts[3].strip()!r}"))
        else:
            rows.append(ObservationRow(idx, content, ending, "data", parts))
    return rows


def save_observations_atomic(path: pathlib.Path, rows: list[ObservationRow]) -> None:
    atomic_write_text(path, "".join(row.render() for row in rows), prefix=".team-observations-")


def load_state(path: pathlib.Path) -> dict[str, Any]:
    if not path.exists():
        return {"filed_events": [], "fingerprints": {}}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise CliError(f"cannot read auto-file state {path}: {exc}") from exc
    if not isinstance(data, dict):
        raise CliError(f"invalid auto-file state {path}: expected JSON object")
    filed_events, fingerprints = data.get("filed_events", []), data.get("fingerprints", {})
    if not isinstance(filed_events, list) or not isinstance(fingerprints, dict):
        raise CliError(f"invalid auto-file state {path}: filed_events must be list and fingerprints must be object")
    data["filed_events"], data["fingerprints"] = filed_events, fingerprints
    return data


def save_state_atomic(path: pathlib.Path, state: dict[str, Any]) -> None:
    atomic_write_text(path, json.dumps(state, indent=2, sort_keys=True) + "\n", prefix=".team-audit-af-")


def observation_fingerprint(finding: str) -> tuple[str, str]:
    short_key = slugify(finding)
    return f"observation:{short_key}", short_key


def build_correct_body(
    *, fp: str, short_key: str, date_s: str, finding: str, evidence: str,
    count: int, checked_at: str, strike_num: int, escalation: bool = False,
) -> str:
    if escalation:
        intro = (
            f"Circuit breaker tripped for `{fp}` (breach {strike_num} in 14 days as of {checked_at}). "
            f"Automated `ready-for-agent` filing is stopped for this fingerprint; owner and Elon review required."
        )
    else:
        intro = (
            f"Recurring observation `{fp}` reached count {count} (strike {strike_num}/2 in 14d, "
            f"checked {checked_at}). Promote into a `/correct` fix so this mistake class does not repeat."
        )
    detail = f"{finding} (logged {date_s}, count {count}, evidence {evidence})"
    return (
        f"{intro}\n\n"
        f"Cause: incident\n"
        f"Evidence: recurring observation {fp} (count {count}, logged {date_s})\n"
        f"Role: ops\nType: build\nTests: script/tests/team-audit.test.sh\n"
        f"Domain: `observation`\nFingerprint: `{fp}`\nSize: S\n\n"
        f"## Evidence\n\n```text\n{detail}\n```\n\n"
        f"## Proposed /correct action\n"
        f"Update the owning rule, check, or team template (per `templates/agent-team/docs/agents/team.md`) "
        f"and add a regression test covering `{short_key}`.\n\n"
        f"## Acceptance\n"
        f"- [ ] Root cause for `{short_key}` is fixed with a deterministic check or rule update\n"
        f"- [ ] Negative-path test verifies the repeated failure mode is rejected or flagged cleanly\n\n"
        f"## Out of scope\n"
        f"Unrelated pipeline, role, or policy changes outside `{fp}`.\n\n"
        f"## Verify\nbash script/checks-local.sh\nbash script/team-audit.sh --check\n\n"
        f"## Allowed files\n- script/team-audit.sh\n\n"
        f"Grill approved: Owner approved Self-Regression Proposal 1-4 (2026-12-20, Decisions 1 and 4).\n\n"
        f"<!-- team-audit-fp: {fp} -->\n"
    )


def _run_gh(gh_bin: str, args: list[str], timeout: int = 30) -> tuple[subprocess.CompletedProcess[str] | None, str]:
    try:
        return subprocess.run([gh_bin, *args], capture_output=True, text=True, timeout=timeout, check=False), ""
    except (OSError, subprocess.SubprocessError) as exc:
        return None, str(exc)


def _last_err(proc: subprocess.CompletedProcess[str]) -> str:
    lines = (proc.stderr or proc.stdout or "").strip().splitlines()
    return lines[-1] if lines else f"exit {proc.returncode}"


def _gh_json(gh_bin: str, args: list[str]) -> tuple[Any, str]:
    proc, err = _run_gh(gh_bin, args)
    if err or proc is None:
        return None, err or "gh failed"
    if proc.returncode != 0:
        return None, _last_err(proc)
    try:
        return json.loads(proc.stdout or "null"), ""
    except ValueError as exc:
        return None, f"invalid JSON: {exc}"


def _view_issue(gh_bin: str, repo: str, num: int) -> tuple[dict[str, Any] | None, str]:
    data, err = _gh_json(gh_bin, ["issue", "view", str(num), "--repo", repo, "--json", "number,state,closedAt"])
    return (data, "") if not err and isinstance(data, dict) else (None, err)


def _find_issue_by_title(gh_bin: str, repo: str, title: str, state: str) -> tuple[dict[str, Any] | None, str]:
    rows, err = _gh_json(
        gh_bin,
        ["issue", "list", "--repo", repo, "--state", state, "--limit", "50",
         "--search", f'"{title}" in:title', "--json", "number,title,closedAt"],
    )
    if err or not isinstance(rows, list):
        return None, err
    matches = [r for r in rows if isinstance(r, dict) and str(r.get("title") or "").strip() == title]
    if not matches:
        return None, ""
    if state == "closed":
        matches.sort(key=lambda r: r.get("closedAt") or "", reverse=True)
    return matches[0], ""


def _create_issue(
    gh_bin: str, repo: str, title: str, labels: tuple[str, ...], body: str,
) -> tuple[int | None, str, str]:
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", suffix=".md", delete=False) as tf:
        tf.write(body)
        body_path = tf.name
    try:
        cmd = ["issue", "create", "--repo", repo, "--title", title]
        for label in labels:
            cmd.extend(["--label", label])
        cmd.extend(["--body-file", body_path])
        proc, err = _run_gh(gh_bin, cmd)
        if err or proc is None:
            return None, "", err or "gh issue create failed"
        if proc.returncode != 0:
            return None, "", _last_err(proc)
        lines = (proc.stdout or "").strip().splitlines()
        url_line = lines[-1].strip() if lines else ""
        match = ISSUE_NUM_RE.search(url_line) or BARE_NUM_RE.match(url_line)
        if not match:
            return None, url_line, f"could not parse issue number from gh output: {url_line!r}"
        return int(match.group(1)), url_line, ""
    finally:
        try:
            os.unlink(body_path)
        except OSError:
            pass


def _count_recent_events(filed_events: list[Any], now: dt.datetime) -> tuple[int, int]:
    r24 = r7d = 0
    for ev in filed_events:
        ets = parse_ts(ev.get("ts") if isinstance(ev, dict) else None)
        if ets is None:
            continue
        age_s = (now - ets).total_seconds()
        if 0 <= age_s <= 86400:
            r24 += 1
        if 0 <= age_s <= 7 * 86400:
            r7d += 1
    return r24, r7d


def _check_dedup_and_cooldown(
    gh_bin: str, repo: str, dry_run: bool, fp_state: dict[str, Any], title: str, esc_title: str,
) -> tuple[str | None, str | None, bool]:
    """Return (skip_reason, error_msg, state_dirty)."""
    dirty = False
    prev_num = fp_state.get("open_issue")
    if prev_num:
        if dry_run:
            return f"dedup_open=#{prev_num}", None, dirty
        info, err = _view_issue(gh_bin, repo, int(prev_num))
        if err:
            return None, f"issue view #{prev_num}: {err}", dirty
        if info and str(info.get("state") or "").upper() == "OPEN":
            return f"dedup_open=#{prev_num}", None, dirty
        if info and str(info.get("state") or "").upper() == "CLOSED":
            fp_state["open_issue"] = None
            if info.get("closedAt"):
                fp_state["closed_at"] = info["closedAt"]
            dirty = True

    if dry_run:
        return None, None, dirty

    open_match, err = _find_issue_by_title(gh_bin, repo, title, "open")
    if err:
        return None, f"open lookup: {err}", dirty
    if open_match:
        fp_state["open_issue"] = open_match.get("number")
        return f"dedup_open=#{open_match.get('number')}", None, True

    closed_at_dt = parse_ts(fp_state.get("closed_at"))
    esc_prev = fp_state.get("escalation_issue")
    if esc_prev:
        einfo, eerr = _view_issue(gh_bin, repo, int(esc_prev))
        if not eerr and einfo and str(einfo.get("state") or "").upper() == "CLOSED":
            fp_state["escalation_issue"] = None
            esc_closed = parse_ts(einfo.get("closedAt"))
            if esc_closed is not None and (closed_at_dt is None or esc_closed > closed_at_dt):
                closed_at_dt = esc_closed
                fp_state["closed_at"] = fmt_ts(esc_closed)
            dirty = True
    for cand_title in (title, esc_title):
        closed_match, err = _find_issue_by_title(gh_bin, repo, cand_title, "closed")
        if err:
            return None, f"closed lookup: {err}", dirty
        if closed_match:
            remote_closed = parse_ts(closed_match.get("closedAt"))
            if remote_closed is not None and (closed_at_dt is None or remote_closed > closed_at_dt):
                closed_at_dt = remote_closed
                fp_state["closed_at"] = fmt_ts(remote_closed)
                dirty = True
    return None, None, dirty


def promote_observations(
    *, tsv_path: pathlib.Path, state_path: pathlib.Path, repo: str, gh_bin: str,
    dry_run: bool, max_per_run: int, now: dt.datetime,
) -> dict[str, Any]:
    if max_per_run < 0:
        raise CliError(f"--max-per-run must be >= 0, got {max_per_run}")

    rows = load_observations(tsv_path)
    state = load_state(state_path)
    now_str = fmt_ts(now)
    # Work on local copies in dry-run so nothing is ever mutated.
    filed_events: list[Any] = list(state["filed_events"]) if dry_run else state["filed_events"]
    fp_map: dict[str, Any] = json.loads(json.dumps(state["fingerprints"])) if dry_run else state["fingerprints"]

    malformed: list[dict[str, Any]] = []
    skipped: list[dict[str, Any]] = []
    eligible: list[tuple[int, str, str, int, ObservationRow]] = []
    for row in rows:
        if row.kind in ("blank", "header"):
            continue
        if row.kind == "malformed":
            malformed.append({"line": row.line_no, "reason": row.reason})
            continue
        finding_s = row.parts[1].strip()
        count = int(row.parts[3].strip())
        fix_ticket = row.parts[4].strip() if len(row.parts) > 4 else ""
        status = row.parts[5].strip().lower() if len(row.parts) > 5 else ""
        if status != "open":
            skipped.append({"line": row.line_no, "finding": finding_s, "reason": f"status={status or 'missing'}"})
        elif fix_ticket not in ("", "-"):
            skipped.append({"line": row.line_no, "finding": finding_s, "reason": f"already_linked={fix_ticket}"})
        elif count < 2:
            skipped.append({"line": row.line_no, "finding": finding_s, "reason": f"count={count}<2"})
        else:
            eligible.append((-count, finding_s, row.parts[0].strip(), row.line_no, row))

    # Promote highest recurrence first for deterministic cap selection.
    eligible.sort(key=lambda item: (item[0], item[1], item[2], item[3]))
    promoted: list[dict[str, Any]] = []
    escalated: list[dict[str, Any]] = []
    errors: list[dict[str, Any]] = []
    seen_fp: set[str] = set()
    filed_this_run = 0
    state_dirty = False

    for neg_count, finding_s, date_s, line_no, row in eligible:
        count = -neg_count
        evidence_s = row.parts[2].strip()
        fp, short_key = observation_fingerprint(finding_s)
        if fp in seen_fp:
            skipped.append({"line": line_no, "finding": finding_s, "fp": fp, "reason": "duplicate_in_tsv"})
            continue
        seen_fp.add(fp)

        title = f"team-audit: observation {short_key}"[:120]
        esc_title = f"team-audit escalate: observation {short_key}"[:120]
        fp_state = fp_map.setdefault(fp, {
            "open_issue": None, "closed_at": None, "strikes": [],
            "circuit_broken": False, "escalation_issue": None, "last_title": title,
        })

        skip_reason, err_msg, dirty = _check_dedup_and_cooldown(gh_bin, repo, dry_run, fp_state, title, esc_title)
        state_dirty = state_dirty or dirty
        if err_msg:
            errors.append({"line": line_no, "finding": finding_s, "fp": fp, "error": err_msg})
            continue
        if skip_reason:
            skipped.append({"line": line_no, "finding": finding_s, "fp": fp, "reason": skip_reason})
            continue

        closed_at_dt = parse_ts(fp_state.get("closed_at"))
        if closed_at_dt is not None and (now - closed_at_dt).total_seconds() < COOLDOWN_SECONDS:
            skipped.append({"line": line_no, "finding": finding_s, "fp": fp,
                            "reason": f"cooldown_until_24h_after={fmt_ts(closed_at_dt)}"})
            continue

        active_strikes = [
            fmt_ts(sdt) for raw_s in (fp_state.get("strikes") or [])
            if (sdt := parse_ts(raw_s)) is not None and 0 <= (now - sdt).total_seconds() <= STRIKE_WINDOW_SECONDS
        ]
        if active_strikes != (fp_state.get("strikes") or []):
            fp_state["strikes"] = active_strikes
            state_dirty = True

        next_strike = len(active_strikes) + 1
        if fp_state.get("circuit_broken") and next_strike < CIRCUIT_BREAKER_STRIKE:
            fp_state["circuit_broken"] = False
            state_dirty = True

        if fp_state.get("circuit_broken") or next_strike >= CIRCUIT_BREAKER_STRIKE:
            fp_state["circuit_broken"] = True
            state_dirty = True
            esc_body = build_correct_body(
                fp=fp, short_key=short_key, date_s=date_s, finding=finding_s,
                evidence=evidence_s, count=count, checked_at=now_str, strike_num=next_strike, escalation=True,
            )
            if dry_run:
                escalated.append({"line": line_no, "finding": finding_s, "fp": fp, "count": count,
                                  "title": esc_title, "labels": list(ESCALATION_LABELS), "body": esc_body,
                                  "action": "would_escalate", "issue_number": None, "url": None})
                continue
            esc_num = fp_state.get("escalation_issue")
            if esc_num:
                einfo, eerr = _view_issue(gh_bin, repo, int(esc_num))
                if not eerr and einfo and str(einfo.get("state") or "").upper() == "OPEN":
                    skipped.append({"line": line_no, "finding": finding_s, "fp": fp, "reason": f"circuit_breaker_open=#{esc_num}"})
                    continue
            esc_match, eerr = _find_issue_by_title(gh_bin, repo, esc_title, "open")
            if eerr:
                errors.append({"line": line_no, "finding": finding_s, "fp": fp, "error": f"escalation lookup: {eerr}"})
                continue
            if esc_match:
                fp_state["escalation_issue"] = esc_match.get("number")
                state_dirty = True
                skipped.append({"line": line_no, "finding": finding_s, "fp": fp,
                                "reason": f"circuit_breaker_open=#{esc_match.get('number')}"})
                continue
            enum, eurl, cerr = _create_issue(gh_bin, repo, esc_title, ESCALATION_LABELS, esc_body)
            if cerr:
                errors.append({"line": line_no, "finding": finding_s, "fp": fp, "error": f"escalation create: {cerr}"})
                continue
            fp_state["escalation_issue"] = enum
            active_strikes.append(now_str)
            fp_state["strikes"] = active_strikes
            save_state_atomic(state_path, state)
            state_dirty = False
            escalated.append({"line": line_no, "finding": finding_s, "fp": fp, "count": count,
                              "title": esc_title, "labels": list(ESCALATION_LABELS), "body": esc_body,
                              "action": "escalated", "issue_number": enum, "url": eurl})
            continue

        if filed_this_run >= max_per_run:
            skipped.append({"line": line_no, "finding": finding_s, "fp": fp, "reason": f"max_per_run={max_per_run}"})
            continue
        r24, r7d = _count_recent_events(filed_events, now)
        if r24 >= MAX_PER_24H:
            skipped.append({"line": line_no, "finding": finding_s, "fp": fp, "reason": f"rate_cap_24h={r24}/{MAX_PER_24H}"})
            continue
        if r7d >= MAX_PER_7D:
            skipped.append({"line": line_no, "finding": finding_s, "fp": fp, "reason": f"rate_cap_7d={r7d}/{MAX_PER_7D}"})
            continue

        body = build_correct_body(
            fp=fp, short_key=short_key, date_s=date_s, finding=finding_s,
            evidence=evidence_s, count=count, checked_at=now_str, strike_num=next_strike,
        )
        if dry_run:
            filed_events.append({"ts": now_str, "fp": fp, "issue": None, "title": title})
            filed_this_run += 1
            promoted.append({"line": line_no, "date": date_s, "finding": finding_s, "evidence": evidence_s,
                             "count": count, "fp": fp, "title": title, "labels": list(DEFAULT_LABELS),
                             "body": body, "action": "would_file", "issue_number": None, "url": None, "fix_ticket": None})
            continue

        issue_num, url, cerr = _create_issue(gh_bin, repo, title, DEFAULT_LABELS, body)
        if cerr or issue_num is None:
            errors.append({"line": line_no, "finding": finding_s, "fp": fp, "error": f"issue create: {cerr}"})
            continue

        ticket_ref = f"#{issue_num}"
        row.parts[4] = ticket_ref
        filed_events.append({"ts": now_str, "fp": fp, "issue": issue_num, "title": title})
        fp_state.update({"open_issue": issue_num, "last_title": title})
        active_strikes.append(now_str)
        fp_state["strikes"] = active_strikes
        filed_this_run += 1
        # Persist after each created issue so a later failure cannot drop a ticket link.
        save_observations_atomic(tsv_path, rows)
        save_state_atomic(state_path, state)
        state_dirty = False
        promoted.append({"line": line_no, "date": date_s, "finding": finding_s, "evidence": evidence_s,
                         "count": count, "fp": fp, "title": title, "labels": list(DEFAULT_LABELS),
                         "body": body, "action": "filed", "issue_number": issue_num, "url": url, "fix_ticket": ticket_ref})

    if not dry_run and state_dirty:
        save_state_atomic(state_path, state)
    return {
        "mode": "promote-observations", "dry_run": dry_run, "tsv": str(tsv_path),
        "state_file": str(state_path), "repo": repo, "now": now_str, "max_per_run": max_per_run,
        "eligible_count": len(eligible), "promoted": promoted, "escalated": escalated,
        "skipped": skipped, "malformed": malformed, "errors": errors,
    }


def _is_source_or_script(path: pathlib.Path, rel_path: pathlib.PurePosixPath) -> bool:
    if any(part in EXCLUDED_DIRS for part in rel_path.parts[:-1]):
        return False
    name = rel_path.name
    if name in EXCLUDED_FILENAMES or any(name.lower().endswith(s) for s in EXCLUDED_SUFFIXES):
        return False
    if path.suffix.lower() in SOURCE_EXTENSIONS:
        return True
    if path.suffix:
        return False
    try:
        with path.open("rb") as fh:
            return fh.read(2) == b"#!"
    except OSError:
        return False


def _count_text_lines(path: pathlib.Path) -> int | None:
    try:
        data = path.read_bytes()
    except OSError:
        return None
    if b"\x00" in data[:8192]:
        return None
    return 0 if not data else data.count(b"\n") + (0 if data.endswith(b"\n") else 1)


def _list_repo_files(repo_root: pathlib.Path) -> tuple[list[str], str]:
    proc = subprocess.run(["git", "-C", str(repo_root), "ls-files", "-z"], capture_output=True, check=False)
    if proc.returncode == 0:
        return [p.decode("utf-8", errors="surrogateescape") for p in proc.stdout.split(b"\x00") if p], "git_ls_files"
    collected: list[str] = []
    for cur_root, dirs, files in os.walk(repo_root):
        dirs[:] = sorted(d for d in dirs if d not in EXCLUDED_DIRS)
        cur_path = pathlib.Path(cur_root)
        collected.extend((cur_path / f).relative_to(repo_root).as_posix() for f in sorted(files))
    return collected, "walk"


def _parse_test_timings(path: pathlib.Path) -> tuple[list[tuple[str, float]], list[str]]:
    if not path.is_file():
        raise CliError(f"test timings file not found: {path}")
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise CliError(f"cannot read test timings JSON {path}: {exc}") from exc

    if isinstance(payload, dict):
        for key in ("tests", "timings", "results"):
            if isinstance(payload.get(key), list):
                raw_items: list[Any] = payload[key]
                break
        else:
            raw_items = [{"name": k, "duration_s": v} for k, v in payload.items()]
    elif isinstance(payload, list):
        raw_items = payload
    else:
        raise CliError(f"invalid test timings JSON {path}: expected object or array")

    entries: list[tuple[str, float]] = []
    warnings: list[str] = []
    for idx, item in enumerate(raw_items):
        if not isinstance(item, dict):
            warnings.append(f"timings[{idx}]: expected object, skipped")
            continue
        name = next((item[k].strip() for k in ("name", "test", "file", "path")
                     if isinstance(item.get(k), str) and item[k].strip()), None)
        dur = next((float(item[k]) for k in ("duration_s", "duration", "seconds", "elapsed_s", "time_s")
                    if isinstance(item.get(k), (int, float)) and not isinstance(item.get(k), bool)
                    and math.isfinite(item[k]) and item[k] >= 0), None)
        if name is None or dur is None:
            warnings.append(f"timings[{idx}]: missing name or non-negative finite duration, skipped")
            continue
        entries.append((name, dur))
    return entries, warnings


def scan_hotspots(
    *, repo_root: pathlib.Path, test_timings_path: pathlib.Path | None,
    max_lines: int = DEFAULT_GIANT_FILE_LINES, test_outlier_s: float = DEFAULT_TEST_OUTLIER_S,
) -> dict[str, Any]:
    if not repo_root.is_dir():
        raise CliError(f"--repo-root is not a directory: {repo_root}")
    if max_lines <= 0:
        raise CliError(f"--max-lines must be > 0, got {max_lines}")
    if test_outlier_s <= 0:
        raise CliError(f"--test-outlier-s must be > 0, got {test_outlier_s}")

    rel_files, scan_source = _list_repo_files(repo_root)
    candidates: list[dict[str, Any]] = []
    warnings: list[str] = []
    for rel in rel_files:
        rel_posix, full = pathlib.PurePosixPath(rel), repo_root / rel
        if full.is_symlink() or not full.is_file() or not _is_source_or_script(full, rel_posix):
            continue
        lines = _count_text_lines(full)
        if lines is None or lines <= max_lines:
            continue
        candidates.append({
            "kind": "giant_file", "severity": "P1" if lines >= max_lines * 2 else "P2",
            "disposition": "digest_only", "digest_only": True, "auto_file": False,
            "target": rel_posix.as_posix(), "metric": lines, "threshold": max_lines,
            "ratio": round(lines / max_lines, 4),
            "summary": f"{rel_posix.as_posix()}: {lines} lines (threshold > {max_lines})",
        })

    if test_timings_path is not None:
        timings, timing_warnings = _parse_test_timings(test_timings_path)
        warnings.extend(timing_warnings)
        for name, duration_s in timings:
            if duration_s <= test_outlier_s:
                continue
            rounded = round(duration_s, 2)
            candidates.append({
                "kind": "test_outlier", "severity": "P1" if duration_s >= test_outlier_s * 2 else "P2",
                "disposition": "digest_only", "digest_only": True, "auto_file": False,
                "target": name, "metric": rounded, "threshold": test_outlier_s,
                "ratio": round(duration_s / test_outlier_s, 4),
                "summary": f"{name}: {rounded:.2f}s (threshold > {test_outlier_s:.2f}s)",
            })

    candidates.sort(key=lambda item: (SEVERITY_RANK.get(item["severity"], 99), -item["ratio"], item["kind"], item["target"]))
    return {
        "mode": "scan-hotspots", "repo_root": str(repo_root), "disposition": "digest_only",
        "max_items": HOTSPOT_WEEKLY_CAP, "total_candidates": len(candidates),
        "giant_file_threshold": max_lines, "test_outlier_threshold_s": test_outlier_s,
        "scan_source": scan_source, "warnings": warnings, "findings": candidates[:HOTSPOT_WEEKLY_CAP],
    }


def _print_promote_text(result: dict[str, Any]) -> None:
    print(f"## Observation promotion ({result['now']}, repo={result['repo']}, dry_run={'yes' if result['dry_run'] else 'no'})")
    for item in result["malformed"]:
        print(f"WARN observations: line {item['line']} malformed ({item['reason']})")
    for item in result["promoted"]:
        labels_csv = ",".join(item["labels"])
        if result["dry_run"]:
            print(f"AUTO-FILE DRY-RUN FILE {item['fp']}: would file \"{item['title']}\" labels={labels_csv} line={item['line']} count={item['count']}")
        else:
            print(f"AUTO-FILE FILED {item['fp']}: {item['url']} fix_ticket={item['fix_ticket']} line={item['line']} labels={labels_csv}")
    for item in result["escalated"]:
        labels_csv = ",".join(item["labels"])
        prefix = f"AUTO-FILE DRY-RUN ESCALATE {item['fp']}: would file \"{item['title']}\"" if result["dry_run"] else f"AUTO-FILE ESCALATE {item['fp']}: {item['url']}"
        print(f"{prefix} labels={labels_csv} line={item['line']}")
    for item in result["skipped"]:
        reason, fp = item["reason"], item.get("fp", item["finding"])
        if reason.startswith("dedup_open="):
            print(f"AUTO-FILE DEDUP {fp}: {reason}")
        elif reason.startswith("cooldown_"):
            print(f"AUTO-FILE COOLDOWN {fp}: {reason}")
        elif reason.startswith(("rate_cap_", "max_per_run=")):
            print(f"AUTO-FILE RATE-CAP {fp}: {reason}")
        elif reason.startswith("circuit_breaker_"):
            print(f"AUTO-FILE CIRCUIT-BREAKER {fp}: {reason}")
    for err in result["errors"]:
        print(f"WARN observations: line {err['line']} {err['fp']}: {err['error']}")
    if not result["promoted"] and not result["escalated"] and not result["errors"]:
        print("AUTO-FILE CLEAN: no observations promoted")


def _print_hotspots_text(result: dict[str, Any]) -> None:
    print(f"## Structural hot-spot scan (repo_root={result['repo_root']}, disposition=digest_only, cap={result['max_items']})")
    for warning in result["warnings"]:
        print(f"WARN hotspots: {warning}")
    if not result["findings"]:
        print("HOTSPOTS CLEAN: no structural hot spots found")
        return
    for item in result["findings"]:
        print(f"AUTO-FILE DIGEST-ONLY {item['kind']} ({item['severity']}): {item['summary']} [digest_only]")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Promote recurring team observations and scan weekly structural hot spots.")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--promote-observations", action="store_true", help="Promote recurring open observations (count >= 2, fix_ticket empty or '-').")
    mode.add_argument("--scan-hotspots", action="store_true", help="Scan tracked source/script files and optional test timings (digest_only).")
    parser.add_argument("--tsv", default=DEFAULT_TSV, help=f"Observations TSV path (default: {DEFAULT_TSV}).")
    parser.add_argument("--state-file", default=DEFAULT_STATE_FILE, help=f"Shared auto-file state JSON path (default: {DEFAULT_STATE_FILE}).")
    parser.add_argument("--repo", default=DEFAULT_REPO, help=f"Target GitHub repo owner/name (default: {DEFAULT_REPO}).")
    parser.add_argument("--gh-bin", default=DEFAULT_GH_BIN, help=f"Path to gh binary (default: {DEFAULT_GH_BIN}).")
    parser.add_argument("--max-per-run", type=int, default=DEFAULT_MAX_PER_RUN, help=f"Maximum new /correct issues per run (default: {DEFAULT_MAX_PER_RUN}).")
    parser.add_argument("--now", default="", help="Override current UTC timestamp (ISO-8601).")
    exec_mode = parser.add_mutually_exclusive_group()
    exec_mode.add_argument("--dry-run", action="store_true", help="Preview planned payloads without writing (default).")
    exec_mode.add_argument("--apply", action="store_true", help="Create issues via gh and update TSV fix_ticket.")
    parser.add_argument("--repo-root", default="", help="Repository root to scan for --scan-hotspots.")
    parser.add_argument("--test-timings", default="", help="Optional JSON file with test runtime timings.")
    parser.add_argument("--max-lines", type=int, default=DEFAULT_GIANT_FILE_LINES, help=f"Giant-file line threshold (default: {DEFAULT_GIANT_FILE_LINES}).")
    parser.add_argument("--test-outlier-s", type=float, default=DEFAULT_TEST_OUTLIER_S, help=f"Test outlier threshold in seconds (default: {DEFAULT_TEST_OUTLIER_S}).")
    parser.add_argument("--json", action="store_true", help="Emit JSON output.")
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        if args.promote_observations:
            now = parse_ts(args.now) if args.now else dt.datetime.now(dt.timezone.utc)
            if now is None:
                raise CliError(f"invalid --now timestamp: {args.now}")
            result = promote_observations(
                tsv_path=pathlib.Path(os.path.expanduser(args.tsv)),
                state_path=pathlib.Path(os.path.expanduser(args.state_file)),
                repo=args.repo, gh_bin=args.gh_bin, dry_run=not args.apply,
                max_per_run=args.max_per_run, now=now,
            )
            print(json.dumps(result, indent=2)) if args.json else _print_promote_text(result)
            return 1 if result["errors"] else 0

        if not args.repo_root:
            raise CliError("--scan-hotspots requires --repo-root <path>")
        result = scan_hotspots(
            repo_root=pathlib.Path(os.path.expanduser(args.repo_root)),
            test_timings_path=pathlib.Path(os.path.expanduser(args.test_timings)) if args.test_timings else None,
            max_lines=args.max_lines, test_outlier_s=args.test_outlier_s,
        )
        print(json.dumps(result, indent=2)) if args.json else _print_hotspots_text(result)
        return 0
    except CliError as exc:
        print(f"check-observations-hotspots: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
