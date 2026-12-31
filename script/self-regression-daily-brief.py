#!/usr/bin/env python3
"""Compile the owner's daily self-regression brief and hand it to the coordinator (#2850).

Reads the output of ``team-audit.sh --check --auto-file`` on stdin, asks ``gh`` for the last 24 hours in
every configured repo, and writes the same Markdown brief to:
  ~/.local/state/agent-team/self-regression-daily.md
  ~/.local/state/agent-team/self-regression-briefs/YYYY-MM-DD.md
Then it sends a short status message to the coordinator run named in the fleet-watch config.

A failing ``gh``, no active run or an audit that did not finish is written into the brief as a degraded
note. It never reads as a clean day, and the exit code stays 0.
stdout is one line for the automation summary: ``brief=<path> notice=<sent|skipped|failed>``.
"""
from __future__ import annotations

import argparse
import datetime as dt
import importlib.util
import json
import math
import os
import pathlib
import re
import shlex
import subprocess
import sys
import time
from collections import Counter
from dataclasses import dataclass, field

HERE = pathlib.Path(__file__).resolve().parent
HOME_REPO = "mingster/dotfiles"  # team-audit.sh always audits it and files its issues there
WINDOW = dt.timedelta(hours=24)
CALL_TIMEOUT = 20  # seconds per gh or orca call
GH_BUDGET = 90  # seconds for all gh calls: Orca kills the whole precheck at 600
LIST_LIMIT = 500
TOP_BACKLOG = 5
STAGE_SAMPLE_LIMIT = 20
WORKER_STARTUP_SLOW_S = 90
WORKER_STARTUP_MIN_SAMPLES = 5
MERGE_TAIL_SLOW_MINUTES = 5.0
MERGE_TAIL_MIN_SAMPLES = 3
VERDICT_BOUNCE_RATE = 0.30
AWAITING_CLOSE_MINUTES = 10.0
P0_CYCLE_TIME_LIMIT_MINUTES = 30.0
P0_REVIEW_REWORK_LIMIT = 1
DUPLICATE_CHECKS_PASS_MIN = 2
P0_STARVATION_WAIT_MINUTES = 20.0
BOTTLENECK_ALERT_COOLDOWN_MINUTES = 120
BOTTLENECK_ALERT_RETENTION_DAYS = 7
BOTTLENECK_GH_BUDGET = 12.0
BOTTLENECK_STAGE_SAMPLE_LIMIT = 10
BOTTLENECK_TOP_N = 3
BOTTLENECK_MAX_LINES = 15

DURATION_RE = re.compile(r"\bduration_s=(\d+)\b")
HEAD_RE = re.compile(r"\bhead=([0-9a-f]{7,40})\b", re.I)
REVIEW_PASS_RE = re.compile(r"^Review:\s*PASS\b")
REVIEW_FAIL_RE = re.compile(r"^Review:\s*FAIL\b")
CHECKS_PASS_RE = re.compile(r"^Checks:\s*PASS\b")
CHECKS_FAIL_RE = re.compile(r"^Checks:\s*FAIL\b")
VERDICT_PASS_NOTES_RE = re.compile(r"^Verdict:\s*PASS\+NOTES\b")
VERDICT_PASS_RE = re.compile(r"^Verdict:\s*PASS(?:\+NOTES)?\b")
VERDICT_FAIL_RE = re.compile(r"^Verdict:\s*FAIL\b")
SHIP_REFUSED_RE = re.compile(r"\bSHIP REFUSED\b")

# 2026-11-28 owner waiver (#2061): role files, model-routing.md, and docs/agents/ merge on passing Verdict.
# Owner-only/protected paths are never waived.
WAIVED_RECEIPT_PATHS_RE = re.compile(
    r"(?:^|[\s'\"`:/])(?:templates/agent-team/)?(?:\.claude/agents(?:/|$|\b)|docs/agents(?:/|$|\b)|\.claude/model-routing\.md\b)"
)
OWNER_ONLY_RECEIPT_PATHS_RE = re.compile(
    r"(?:\.claude/hooks(?:/|\b)|\.claude/settings\.json\b|bin/owner-approve\.sh\b|"
    r"script/lib/protected-paths\.sh\b|script/agent-hooks/guard\.sh\b|docs/intent(?:/|\b)|\.rules\b)",
    re.I,
)
ALLOWED_FILES_BOUNCE_RE = re.compile(
    r"(?:\b(?:outside|not\s+in|not\s+covered\s+by|missing\s+from|exceeds?|violat(?:es?|ed)|omitted\s+from)\b.{0,40}\ballowed\s+files\b|"
    r"\ballowed\s+files\b.{0,40}\b(?:bounce[sd]?|reject(?:ed|s)?|refuse[sd]?|block(?:ed|s)?|out\s+of\s+scope|missing|omits?|lacks?)\b)",
    re.I | re.S,
)
TEST_SEED_PATH_RE = re.compile(
    r"(?:^|[\s/`'\"(])(?:tests?|specs?|seeds?|fixtures?)(?:/|\b)|\.test\.|\.spec\.|_test\.|\btest_[A-Za-z0-9_]+",
    re.I,
)
REDESIGN_DUE_PATTERN = r"^Redesign due:"
NEEDS_REDESIGN_SIGNAL_PATTERN = (
    r"(?:^(?:labels?|state|status)\s*[:=][^\n]*(?<![A-Za-z0-9_-])needs-redesign(?![A-Za-z0-9_-])|"
    r"^[`'\"]?needs-redesign[`'\"]?\s*$|"
    r"\b(?:added|applied|tagged|marked(?:\s+as)?|escalat(?:ed|ing)\s+to|moved\s+to|set\s+to)\s+"
    r"(?:the\s+)?(?:label\s+)?[`'\"]?needs-redesign(?![A-Za-z0-9_-]))"
)
MECHANICAL_REDESIGN_KILL_RE = re.compile(
    rf"(?:{REDESIGN_DUE_PATTERN}|"
    rf"{NEEDS_REDESIGN_SIGNAL_PATTERN}|"
    r"\bkill(?:ed|s)?\b.{0,40}\bredesign\b|"
    r"\bmechanical\b.{0,40}\bredesign\b.{0,40}\b(?:kill(?:ed|s)?|stop(?:ped|s)?|refus(?:ed|es)?|clos(?:ed|es)?)\b|"
    r"\b(?:kill(?:ed|s)?|stop(?:ped|s)?|abort(?:ed|s)?)\b.{0,40}\b(?:mechanical|class:\s*mechanical)\b)",
    re.I | re.S | re.M,
)
KILL_COMMENT_SIGNAL_RE = re.compile(
    rf"(?:{REDESIGN_DUE_PATTERN}|{NEEDS_REDESIGN_SIGNAL_PATTERN}|\b(?:kill(?:ed)?|clos(?:ed|ing)|stop(?:ped)?)\b)",
    re.I | re.M,
)
_BLOCKED_BY_FALLBACK_RE = re.compile(r"^\s*(?:[-*]\s+)?blocked\s+by\b:?(?!\s+(?:red\s+gate|deploy)\b)(.*)$", re.I)
_BLOCKED_BY_HEADING_FALLBACK_RE = re.compile(r"^#{1,6}\s*blocked\s+by\b:?(.*)$", re.I)
_ISSUE_REF_FALLBACK_RE = re.compile(r"(?:([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+))?#(\d+)\b")
_ALLOWED_START_FALLBACK_RE = re.compile(r"^(?:#{1,6}\s*allowed\s+files\b:?|\*\*allowed\s+files:?\*\*|allowed\s+files:)(.*)$", re.I)
_ALLOWED_STOP_FALLBACK_RE = re.compile(r"^(?:#{1,6}\s|\*\*[^*]+:?\*\*|[A-Za-z][A-Za-z ]+:)")
_SHARED_OVERLAP_BASENAMES = frozenset(("changelog.md",))
_SHARED_OVERLAP_PREFIXES = ("changelog.d/",)

AUTO_FILE_RE = re.compile(r"^AUTO-FILE ([A-Z][A-Z-]*)[ :]+(.*)$")
SEVERITY_RE = re.compile(r"\((P[0-3])\)")
FILED_ACTIONS = ("FILED", "ESCALATE")
# Every audit outcome that opened no issue, so none of them hides silently.
SUPPRESSED = {
    "RATE-CAP": "rate_cap",
    "COOLDOWN": "cooldown",
    "DIGEST-ONLY": "digest_only",
    "DEDUP": "dedup",
    "CIRCUIT-BREAKER": "circuit_breaker",
    "REFUSED": "refused",
}

TITLE_PREFIX_RE = re.compile(r"^([\w-]+)(?:\(([^)]*)\))?!?:")
FILED_TITLE_RE = re.compile(r"^(?:team-audit(?: escalate)?|pipeline-sla):", re.I)
# In a type or scope these words name the work. In free text "guard" and "audit" are ordinary words.
SCOPE_RE = re.compile(r"\b(?:audit(?![-_ ]?(?:logs?|trail)\b)|guards?|ratchets?|sla|slo|self-regression)\b", re.I)
PHRASE_RE = re.compile(r"\b(?:self-regression|team-audit|ratchets?|(?:regression|perf) guards?)\b", re.I)

# Standing full-capacity target (owner 2026-12-25, #2938; sized by load since #3273).
CAPACITY_TARGET = ("fill every free fleet slot whenever ready work allows, sized to each host's real workload "
                   "(`target_workers: \"auto\"`, `max_workers: \"auto\"`): builders up to each host's CPU and memory "
                   "headroom, warm cross-family verifiers on the coordinator, and one release or walk lane.")
READY_FLOOR = 12
_LEGACY_FLOOR_WARNED = set()


def resolve_ready_floor(config=None):
    """Read work_order.ready_floor (default 12, 0 disables), warning once and ignoring legacy keys (#3340)."""
    if not isinstance(config, dict):
        return READY_FLOOR
    wo = config.get("work_order")
    if isinstance(wo, dict) and "backlog_floor" in wo:
        msg = "self-regression-daily-brief: warning: work_order.backlog_floor is removed; use work_order.ready_floor instead (ignoring old value)"
        if msg not in _LEGACY_FLOOR_WARNED:
            _LEGACY_FLOOR_WARNED.add(msg)
            print(msg, file=sys.stderr)
    scan = config.get("issue_scan")
    if isinstance(scan, dict) and "backlog_refill_target" in scan:
        msg = "self-regression-daily-brief: warning: issue_scan.backlog_refill_target is removed; refill target is ready_floor + min_active (ignoring old value)"
        if msg not in _LEGACY_FLOOR_WARNED:
            _LEGACY_FLOOR_WARNED.add(msg)
            print(msg, file=sys.stderr)
    if "work_order" in config and (wo is None or wo is False):
        return 0
    if isinstance(wo, dict) and "ready_floor" in wo:
        raw = wo.get("ready_floor")
        if isinstance(raw, int) and not isinstance(raw, bool) and raw >= 0:
            return raw
    return READY_FLOOR
READY_LABEL = "ready-for-agent"
CLAIM_LABEL = "status:\u9032\u884c\u4e2d"
WORKFLOW_STATE_LABELS = frozenset((
    READY_LABEL,
    "needs-triage",
    "ready-for-human",
    CLAIM_LABEL,
    "blocked",
    "tracking",
    "owner",
    "deferred",
    "needs-elon",
    "needs-redesign",
    "status:\u7b49\u4f60\u6c7a\u5b9a",
))
STARVATION_HOLD_LABELS = frozenset((
    "blocked",
    "owner",
    "needs-triage",
    "ready-for-human",
    "deferred",
    "needs-elon",
    "needs-redesign",
    "tracking",
    "status:\u7b49\u4f60\u6c7a\u5b9a",
))
_FW_CACHE = {}


def _load_fleet_watch():
    if "mod" not in _FW_CACHE:
        path = HERE / "fleet-watch.py"
        mod = None
        if path.is_file():
            try:
                spec = importlib.util.spec_from_file_location("_brief_fleet_watch", path)
                if spec is not None and spec.loader is not None:
                    mod = importlib.util.module_from_spec(spec)
                    sys.modules[spec.name] = mod
                    spec.loader.exec_module(mod)
            except Exception:
                mod = None
        _FW_CACHE["mod"] = mod
    return _FW_CACHE["mod"]
# Audit findings and warnings that hold the fleet under capacity, each with the fix to dispatch.
BOTTLENECKS = (
    (re.compile(r"pr_cycle_time", re.I), "pr_cycle_time",
     "find the slowest PR stage and dispatch a fix for it (rebase, split the PR, or speed up the stuck check)"),
    (re.compile(r"body_gate|parked", re.I), "body_gate_and_parked",
     "fix PR bodies that fail check-pr-body.sh and restart parked rework"),
    (re.compile(r"backlog_floor", re.I), "backlog_floor",
     "architect-pm grooms and briefs approved issues per the Backlog supply floor rule (team.md, Rule table)"),
    (re.compile(r"single_test_file_outlier", re.I), "single_test_file_outlier",
     "split the slow test file so one shard stops gating every PR"),
    (re.compile(r"pr[-_ ]review.*time[ -]?out|time[ -]?out.*pr[-_ ]review|cold_review", re.I), "pr_review_slow",
     "check the pr-review.sh budget and the reviewer provider, then rerun the cold review"),
    (re.compile(r"\bdisk\b|LOW_DISK|headroom", re.I), "disk_headroom",
     "run fleet-disk-audit and free space on the named host before it refuses workers"),
)


@dataclass
class Audit:
    exit_code: int
    finished: bool = False
    findings: list = field(default_factory=list)  # (check, severity, detail)
    waived_receipts: list = field(default_factory=list)  # receipt lines waived by 2026-11-28 owner rule
    warnings: list = field(default_factory=list)
    filed: list = field(default_factory=list)
    suppressed: list = field(default_factory=list)  # (reason, text)
    other: list = field(default_factory=list)


@dataclass
class WorkerStartup:
    durations: list = field(default_factory=list)
    status: str = "ok"  # ok, missing, unreadable, empty
    error: str = ""


@dataclass
class GitHub:
    filed: list = field(default_factory=list)
    merged: list = field(default_factory=list)
    backlog: list = field(default_factory=list)
    read: int = 0
    notes: list = field(default_factory=list)
    ready: int = 0  # disjoint startable open ready-for-agent issues in the repos read
    unlabeled_issues: list = field(default_factory=list)  # open issues with no workflow state label
    conflicts: list = field(default_factory=list)  # open PRs GitHub marks CONFLICTING
    conflicts_read: int = 0
    open_prs_over_60m: list = field(default_factory=list)  # open non-draft PRs older than 60 minutes
    pr_close_minutes: list = field(default_factory=list)  # close time in minutes for PRs merged in the 24h window
    stage_sampled: int = 0
    stage_skipped: int = 0
    stage_error: str = ""
    stage_open_to_review: list = field(default_factory=list)
    stage_open_to_checks: list = field(default_factory=list)
    stage_open_to_verdict: list = field(default_factory=list)
    stage_last_gate_to_merge: list = field(default_factory=list)
    checks_fail_prs: int = 0
    verdict_prs: int = 0
    verdict_bounce_prs: int = 0
    open_prs_awaiting_close: list = field(default_factory=list)
    awaiting_close_checked: int = 0
    awaiting_close_skipped: int = 0
    p0_cycle_breaches: list = field(default_factory=list)
    allowed_files_test_bounces: list = field(default_factory=list)
    mechanical_redesign_kills: list = field(default_factory=list)
    duplicate_head_checks: list = field(default_factory=list)
    p0_overlap_starvation: list = field(default_factory=list)


def is_waived_receipt_finding(check, detail):
    """Honor the 2026-11-28 owner waiver for role/agent-guide files without waiving owner-only paths."""
    if check.strip().lower() != "receipt":
        return False
    if OWNER_ONLY_RECEIPT_PATHS_RE.search(detail):
        return False
    return bool(WAIVED_RECEIPT_PATHS_RE.search(detail))


def parse_audit(text, exit_code):
    audit = Audit(exit_code)
    for line in text.splitlines():
        if line.startswith("## Auto-file summary"):
            audit.finished = exit_code == 0
        elif line.startswith("FINDING "):
            check, _, detail = line[len("FINDING "):].partition(":")
            check_name = check.strip()
            detail_text = detail.strip()
            if is_waived_receipt_finding(check_name, detail_text):
                audit.waived_receipts.append(detail_text)
                continue
            severity = SEVERITY_RE.search(detail_text)
            # team-audit.sh pick_severity: a finding that names no severity is P1.
            audit.findings.append((check_name, severity.group(1) if severity else "P1", detail_text))
        elif line.startswith("WARN "):
            audit.warnings.append(line[len("WARN "):])
        else:
            match = AUTO_FILE_RE.match(line)
            if not match or match.group(1) == "CLEAN":
                continue
            action, rest = match.groups()
            if action in FILED_ACTIONS:
                audit.filed.append(rest)
            elif action in SUPPRESSED:
                audit.suppressed.append((SUPPRESSED[action], rest))
            else:
                audit.other.append(f"{action} {rest}")
    return audit


def is_self_regression(title):
    if FILED_TITLE_RE.match(title) or PHRASE_RE.search(title):
        return True
    prefix = TITLE_PREFIX_RE.match(title)
    return bool(prefix and SCOPE_RE.search(" ".join(filter(None, prefix.groups()))))


def load_config(notes):
    """Return (config, repos), with the same repo discovery as check-pipeline-sla.py."""
    try:
        spec = importlib.util.spec_from_file_location("check_pipeline_sla", HERE / "check-pipeline-sla.py")
        sla = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = sla
        spec.loader.exec_module(sla)
        path = sla.default_config_path()
        config = sla.load_json_object(path, required=bool(path))
        repos, _ = sla.discover_repos(config, cli_repos=[HOME_REPO])
    except (OSError, ValueError, ImportError, AttributeError) as exc:
        notes.append(f"config: {exc}. Only {HOME_REPO} was read.")
        return {}, [HOME_REPO]
    if not path:
        notes.append(f"config: no fleet-watch config on this host. Only {HOME_REPO} was read.")
    return config, repos


class _BudgetExhausted(RuntimeError):
    pass


def _gh_budget():
    raw = os.environ.get("SELF_REGRESSION_GH_BUDGET", "").strip()
    if raw:
        try:
            value = float(raw)
            if value >= 0:
                return value
        except ValueError:
            pass
    return GH_BUDGET


def gh_list(args, deadline, budget=GH_BUDGET, limit=LIST_LIMIT):
    timeout = min(CALL_TIMEOUT, deadline - time.monotonic())
    if timeout <= 0:
        raise RuntimeError(f"skipped, the {budget:g}s limit for gh was used up")
    try:
        proc = subprocess.run(["gh", *args, "--limit", str(limit)], capture_output=True, text=True,
                              timeout=timeout, check=False)
        if proc.returncode != 0:
            raise RuntimeError(((proc.stderr or proc.stdout).strip().splitlines() or [f"exit {proc.returncode}"])[-1])
        rows = json.loads(proc.stdout)
    except (OSError, subprocess.SubprocessError, ValueError) as exc:
        raise RuntimeError(str(exc)) from exc
    if not isinstance(rows, list):
        raise RuntimeError("gh did not return a list")
    return rows


def gh_api_comments(repo, number, deadline, budget=GH_BUDGET):
    timeout = min(CALL_TIMEOUT, deadline - time.monotonic())
    if timeout <= 0:
        raise _BudgetExhausted(f"skipped, the {budget:g}s limit for gh was used up")
    try:
        proc = subprocess.run(
            ["gh", "api", f"repos/{repo}/issues/{number}/comments?per_page=100"],
            capture_output=True, text=True, timeout=timeout, check=False,
        )
        if proc.returncode != 0:
            raise RuntimeError(((proc.stderr or proc.stdout).strip().splitlines() or [f"exit {proc.returncode}"])[-1])
        rows = json.loads(proc.stdout)
    except subprocess.TimeoutExpired as exc:
        if deadline - time.monotonic() <= 0:
            raise _BudgetExhausted(f"skipped, the {budget:g}s limit for gh was used up") from exc
        raise RuntimeError(str(exc)) from exc
    except (OSError, subprocess.SubprocessError, ValueError) as exc:
        raise RuntimeError(str(exc)) from exc
    if not isinstance(rows, list):
        raise RuntimeError("gh api did not return a list")
    return rows


def parse_time(value):
    try:
        parsed = dt.datetime.fromisoformat((value or "").replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.tzinfo is None:
        return parsed.replace(tzinfo=dt.timezone.utc)
    return parsed


def read_worker_startup(now):
    override = os.environ.get("WORKER_STARTUP_DURATIONS_LOG", "").strip()
    path = pathlib.Path(override) if override else pathlib.Path.home() / ".local/state/worker-startup/durations.log"
    if not path.exists():
        return WorkerStartup(status="missing")
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        return WorkerStartup(status="unreadable", error=str(exc))
    since = now - WINDOW
    durations = []
    for line in text.splitlines():
        parts = line.split(None, 1)
        if len(parts) < 2:
            continue
        ts = parse_time(parts[0])
        if ts is None or ts < since:
            continue
        match = DURATION_RE.search(parts[1])
        if match:
            durations.append(int(match.group(1)))
    if not durations:
        return WorkerStartup(status="empty")
    return WorkerStartup(durations=durations, status="ok")


def _sorted_comments(comments):
    parsed = []
    epoch_min = dt.datetime.min.replace(tzinfo=dt.timezone.utc)
    for item in comments or []:
        if not isinstance(item, dict):
            continue
        ts = parse_time(item.get("created_at") or item.get("createdAt"))
        body = item.get("body") or ""
        first_line = (body.splitlines() or [""])[0].strip()
        head_match = HEAD_RE.search(first_line)
        parsed.append((ts, first_line, body, head_match.group(1) if head_match else ""))
    parsed.sort(key=lambda row: (row[0] is None, row[0] or epoch_min))
    return parsed


def _analyze_merged_pr_comments(pr, comments):
    created = parse_time(pr.get("createdAt"))
    merged_at = parse_time(pr.get("mergedAt"))
    review_ts = None
    checks_ts = None
    verdict_ts = None
    had_checks_fail = False
    had_verdict = False
    had_verdict_bounce = False
    for ts, first_line, body, _head in _sorted_comments(comments):
        if CHECKS_FAIL_RE.match(first_line):
            had_checks_fail = True
        if VERDICT_PASS_NOTES_RE.match(first_line):
            had_verdict = True
            had_verdict_bounce = True
        elif VERDICT_PASS_RE.match(first_line) or VERDICT_FAIL_RE.match(first_line):
            had_verdict = True
        if SHIP_REFUSED_RE.search(body):
            had_verdict_bounce = True
        if ts is None:
            continue
        if merged_at is not None and ts > merged_at:
            continue
        if REVIEW_PASS_RE.match(first_line) and not re.search(r"\bmodel=none\b", first_line):
            review_ts = ts
        elif CHECKS_PASS_RE.match(first_line):
            checks_ts = ts
        elif VERDICT_PASS_RE.match(first_line):
            verdict_ts = ts
    stages = {}
    if created is not None:
        if review_ts is not None and review_ts >= created:
            stages["open_to_review"] = (review_ts - created).total_seconds() / 60.0
        if checks_ts is not None and checks_ts >= created:
            stages["open_to_checks"] = (checks_ts - created).total_seconds() / 60.0
        if verdict_ts is not None and verdict_ts >= created:
            stages["open_to_verdict"] = (verdict_ts - created).total_seconds() / 60.0
    gate_times = [t for t in (review_ts, checks_ts, verdict_ts) if t is not None]
    if gate_times and merged_at is not None:
        last_gate = max(gate_times)
        if merged_at >= last_gate:
            stages["last_gate_to_merge"] = (merged_at - last_gate).total_seconds() / 60.0
    return stages, had_checks_fail, (had_verdict or had_verdict_bounce), had_verdict_bounce


def _open_pr_awaiting_close(pr, comments, now):
    pr_head = (pr.get("headRefOid") or "").strip()
    review_state, review_ts = None, None
    checks_state, checks_ts = None, None
    verdict_state, verdict_ts = None, None
    for ts, first_line, _body, comment_head in _sorted_comments(comments):
        if pr_head and comment_head and comment_head != pr_head:
            continue
        if REVIEW_PASS_RE.match(first_line) and not re.search(r"\bmodel=none\b", first_line):
            review_state, review_ts = "PASS", ts
        elif REVIEW_FAIL_RE.match(first_line):
            review_state, review_ts = "FAIL", ts
        elif CHECKS_PASS_RE.match(first_line):
            checks_state, checks_ts = "PASS", ts
        elif CHECKS_FAIL_RE.match(first_line):
            checks_state, checks_ts = "FAIL", ts
        elif VERDICT_PASS_RE.match(first_line):
            verdict_state, verdict_ts = ("PASS+NOTES" if VERDICT_PASS_NOTES_RE.match(first_line) else "PASS"), ts
        elif VERDICT_FAIL_RE.match(first_line):
            verdict_state, verdict_ts = "FAIL", ts
    if "FAIL" in (review_state, checks_state, verdict_state):
        return None
    passed_verdict = verdict_state in ("PASS", "PASS+NOTES") and verdict_ts is not None
    passed_review_and_checks = (
        review_state == "PASS" and review_ts is not None
        and checks_state == "PASS" and checks_ts is not None
    )
    if not (passed_verdict or passed_review_and_checks):
        return None
    gate_times = [t for s, t in ((review_state, review_ts), (checks_state, checks_ts), (verdict_state, verdict_ts))
                  if s in ("PASS", "PASS+NOTES") and t is not None]
    last_gate = max(gate_times)
    idle_minutes = (now - last_gate).total_seconds() / 60.0
    if idle_minutes <= AWAITING_CLOSE_MINUTES:
        return None
    created = parse_time(pr.get("createdAt"))
    if created is not None and (now - created).total_seconds() / 60.0 <= AWAITING_CLOSE_MINUTES:
        return None
    return idle_minutes


def priority(row):
    names = [label.get("name", "") for label in row.get("labels") or []]
    return min((name for name in names if re.fullmatch(r"P[0-3]", name)), default="no priority")


def _analyze_pr_comments_detectors(comments, cutoff=None):
    """Return (review_fail_count, duplicate_checks, allowed_files_bounce_reason, mechanical_kill_reason)."""
    review_fail_count = 0
    checks_pass_counts = Counter()
    allowed_bounce = ""
    mechanical_kill = ""
    for ts, first_line, body, head_sha in _sorted_comments(comments):
        if cutoff is not None and ts is not None and ts > cutoff:
            continue
        is_fail_or_refuse = bool(
            REVIEW_FAIL_RE.match(first_line)
            or VERDICT_FAIL_RE.match(first_line)
            or SHIP_REFUSED_RE.search(body)
        )
        if REVIEW_FAIL_RE.match(first_line):
            review_fail_count += 1
        if CHECKS_PASS_RE.match(first_line) and head_sha:
            norm_line = re.sub(r"\s+", " ", first_line.strip())
            checks_pass_counts[(head_sha.lower(), norm_line)] += 1
        is_pass_only = bool(re.match(r"^(?:Review|Checks|Verdict):\s*PASS\b", first_line) and not SHIP_REFUSED_RE.search(body))
        if not allowed_bounce and TEST_SEED_PATH_RE.search(body) and not is_pass_only:
            if ALLOWED_FILES_BOUNCE_RE.search(body):
                allowed_bounce = first_line[:140] or "allowed-files test/seed bounce"
        if not mechanical_kill and not is_pass_only:
            is_kill_comment = is_fail_or_refuse or bool(KILL_COMMENT_SIGNAL_RE.search(body))
            if is_kill_comment and MECHANICAL_REDESIGN_KILL_RE.search(body):
                mechanical_kill = first_line[:140] or "mechanical redesign kill"
    dup_by_sha = {}
    for (sha, _line), count in checks_pass_counts.items():
        if count >= DUPLICATE_CHECKS_PASS_MIN:
            if sha not in dup_by_sha or count > dup_by_sha[sha]:
                dup_by_sha[sha] = count
    duplicates = sorted(dup_by_sha.items(), key=lambda item: (-item[1], item[0]))
    return review_fail_count, duplicates, allowed_bounce, mechanical_kill


def _has_label(row, label_name):
    target = label_name.lower()
    return any(
        isinstance(lbl, dict) and str(lbl.get("name") or "").lower() == target
        for lbl in (row.get("labels") or [])
    )


def _is_p0_pr(row, issue_labels_by_url=None):
    if _has_label(row, "P0"):
        return True
    if issue_labels_by_url:
        for ref in row.get("closingIssuesReferences") or []:
            if not isinstance(ref, dict):
                continue
            labels = issue_labels_by_url.get(ref.get("url") or "")
            if labels and "p0" in labels:
                return True
    return False


def _fallback_blocker_refs(issue, repo):
    body = issue.get("body") or ""
    own_num = int(issue.get("number") or 0)
    refs = []
    in_section = False
    for line in body.splitlines():
        m_head = _BLOCKED_BY_HEADING_FALLBACK_RE.match(line)
        if m_head:
            in_section = True
            text = m_head.group(1)
        else:
            if in_section and re.match(r"^#{1,6}\s", line):
                in_section = False
            m_line = _BLOCKED_BY_FALLBACK_RE.match(line)
            if m_line:
                text = m_line.group(1)
            elif in_section and re.match(r"^\s*[-*]\s+", line):
                text = line
            else:
                continue
        for match in _ISSUE_REF_FALLBACK_RE.finditer(text):
            ref = (match.group(1) or repo, int(match.group(2)))
            if ref != (repo, own_num) and ref not in refs:
                refs.append(ref)
    return refs


def _fallback_allowed_paths(issue):
    body = issue.get("body") or ""
    paths = []
    inside = False
    cleaned = re.sub(r"^```.*?^```", "", body, flags=re.M | re.S)
    for line in cleaned.splitlines():
        start = _ALLOWED_START_FALLBACK_RE.match(line)
        if start:
            inside = True
            line = start.group(1) or ""
        elif _ALLOWED_STOP_FALLBACK_RE.match(line):
            inside = False
        if not inside:
            continue
        for token in re.split(r"[\s,]+", line):
            raw = token.lstrip("-*([`\"'").rstrip(".,;:)]`\"'")
            if not raw or raw == "N/A":
                continue
            if re.search(r"/|\.[A-Za-z0-9]+$", raw):
                paths.append(raw)
    return list(dict.fromkeys(paths))


def _norm_overlap_path(path):
    p = str(path or "").strip().lstrip("./")
    return p


def _fallback_paths_overlap(mine, theirs):
    def is_shared(p):
        norm = _norm_overlap_path(p).lower()
        return norm in _SHARED_OVERLAP_BASENAMES or any(norm.startswith(pfx) for pfx in _SHARED_OVERLAP_PREFIXES)

    def meet(a, b):
        na = _norm_overlap_path(a)
        nb = _norm_overlap_path(b)
        if not na or not nb:
            return False
        if na == nb:
            return True
        if na.endswith("/") and nb.startswith(na):
            return True
        if nb.endswith("/") and na.startswith(nb):
            return True
        return False

    for a in mine or ():
        if not a or "<issue>" in a or is_shared(a):
            continue
        for b in theirs or ():
            if not b or "<issue>" in b or is_shared(b):
                continue
            if meet(a, b):
                return True
    return False


def detect_p0_overlap_starvation(open_issues_by_repo, open_prs_by_repo, now, fw=None, config=None):
    """Find open P0 issues with >=1 open Blocked by: dependent waiting >20m behind an overlapping runner with fewer dependents."""
    get_blockers = getattr(fw, "issue_blocker_refs", None) if fw is not None else None
    get_allowed = getattr(fw, "issue_scan_allowed_paths", None) if fw is not None else None
    paths_overlap = getattr(fw, "_paths_overlap_ignoring_shared", None) if fw is not None else None

    def blockers_of(issue, repo):
        if callable(get_blockers):
            return get_blockers(issue, repo)
        return _fallback_blocker_refs(issue, repo)

    def allowed_of(issue):
        if callable(get_allowed):
            return get_allowed(issue)
        return _fallback_allowed_paths(issue)

    def overlap(paths_a, paths_b):
        if callable(paths_overlap):
            return paths_overlap(paths_a, paths_b, config)
        return _fallback_paths_overlap(paths_a, paths_b)

    dependents = {}  # (repo, num) -> set((dep_repo, dep_num))
    allowed_cache = {}
    issues_by_key = {}
    for repo, issues in open_issues_by_repo.items():
        for issue in issues:
            num = int(issue.get("number") or 0)
            if not num:
                continue
            key = (repo, num)
            issues_by_key[key] = issue
            allowed_cache[key] = allowed_of(issue)
            for ref in blockers_of(issue, repo):
                dependents.setdefault(ref, set()).add(key)

    runners = []
    for key, issue in issues_by_key.items():
        if _has_label(issue, CLAIM_LABEL):
            runners.append({
                "kind": "issue",
                "repo": key[0],
                "number": key[1],
                "url": issue.get("url") or "",
                "created": parse_time(issue.get("createdAt")),
                "paths": allowed_cache.get(key) or [],
                "dependents": len(dependents.get(key) or ()),
                "issue_urls": {issue.get("url") or ""},
            })
    for repo, prs in open_prs_by_repo.items():
        for pr in prs:
            if pr.get("isDraft"):
                continue
            pr_num = int(pr.get("number") or 0)
            pr_paths = [
                f["path"] for f in (pr.get("files") or [])
                if isinstance(f, dict) and f.get("path")
            ]
            if not pr_paths:
                pr_paths = allowed_of(pr)
            if not pr_paths:
                continue
            closing_urls = {
                ref.get("url") or ""
                for ref in (pr.get("closingIssuesReferences") or [])
                if isinstance(ref, dict) and ref.get("url")
            }
            pr_deps = 0
            for url in closing_urls:
                for key, issue in issues_by_key.items():
                    if (issue.get("url") or "") == url:
                        pr_deps = max(pr_deps, len(dependents.get(key) or ()))
            runners.append({
                "kind": "pr",
                "repo": repo,
                "number": pr_num,
                "url": pr.get("url") or "",
                "created": parse_time(pr.get("createdAt")),
                "paths": pr_paths,
                "dependents": pr_deps,
                "issue_urls": closing_urls,
            })

    breaches = []
    for key, issue in issues_by_key.items():
        if (
            not _has_label(issue, "P0")
            or not _has_label(issue, READY_LABEL)
            or _has_label(issue, CLAIM_LABEL)
            or any(_has_label(issue, lbl) for lbl in STARVATION_HOLD_LABELS)
        ):
            continue
        p0_deps = len(dependents.get(key) or ())
        if p0_deps < 1:
            continue
        p0_paths = allowed_cache.get(key) or []
        if not p0_paths:
            continue
        p0_created = parse_time(issue.get("createdAt"))
        if p0_created is None:
            continue
        p0_age = (now - p0_created).total_seconds() / 60.0
        p0_url = issue.get("url") or ""
        worst = None
        for runner in runners:
            if runner["repo"] != key[0]:
                continue
            if runner["kind"] == "issue" and runner["number"] == key[1]:
                continue
            if p0_url and p0_url in runner["issue_urls"]:
                continue
            if runner["dependents"] >= p0_deps:
                continue
            if runner["created"] is None:
                continue
            runner_age = (now - runner["created"]).total_seconds() / 60.0
            waited = min(p0_age, runner_age)
            if waited <= P0_STARVATION_WAIT_MINUTES:
                continue
            if not overlap(p0_paths, runner["paths"]):
                continue
            if worst is None or waited > worst["waited_minutes"]:
                worst = {
                    "repo": key[0],
                    "number": key[1],
                    "title": issue.get("title") or "",
                    "url": p0_url,
                    "dependents": p0_deps,
                    "runner_kind": runner["kind"],
                    "runner_repo": runner["repo"],
                    "runner_number": runner["number"],
                    "runner_dependents": runner["dependents"],
                    "waited_minutes": waited,
                }
        if worst is not None:
            breaches.append(worst)
    breaches.sort(key=lambda row: (-row["waited_minutes"], -row["dependents"], row["repo"], row["number"]))
    return breaches


def read_github(repos, now, config=None, gh_budget=None, fast_bottleneck=False):
    result = GitHub()
    since = now - WINDOW
    stamp = since.strftime("%Y-%m-%dT%H:%M:%SZ")
    budget = _gh_budget() if gh_budget is None else gh_budget
    deadline = time.monotonic() + budget
    issue_fields = "number,title,url,createdAt,labels,body,assignees"
    issues, pulls = {}, []
    open_candidates = []
    merged_by_repo = {}
    open_issues_by_repo = {}
    open_prs_by_repo = {}
    issue_labels_by_url = {}
    sample_limit = BOTTLENECK_STAGE_SAMPLE_LIMIT if fast_bottleneck else STAGE_SAMPLE_LIMIT
    fw = _load_fleet_watch()
    state_labels = getattr(fw, "WORKFLOW_STATE_LABELS", WORKFLOW_STATE_LABELS) if fw is not None else WORKFLOW_STATE_LABELS
    for repo in repos:
        try:
            opened = gh_list(["issue", "list", "--repo", repo, "--state", "open", "--json", issue_fields], deadline, budget)
            if fast_bottleneck:
                try:
                    closed = gh_list(
                        ["issue", "list", "--repo", repo, "--state", "closed", "--label", "P0",
                         "--search", f"closed:>={stamp}", "--json", "number,title,url,labels"],
                        deadline, budget, limit=50,
                    )
                except RuntimeError as exc:
                    result.notes.append(f"gh: closed P0 issues in {repo} were not read ({exc}).")
                    closed = []
            else:
                closed = gh_list(
                    ["issue", "list", "--repo", repo, "--state", "closed", "--search", f"closed:>={stamp}",
                     "--json", issue_fields], deadline, budget)
            merged = gh_list(["pr", "list", "--repo", repo, "--state", "merged", "--search", f"merged:>={stamp}",
                              "--json", "number,title,url,createdAt,mergedAt,labels,closingIssuesReferences"], deadline, budget)
        except RuntimeError as exc:
            result.notes.append(f"gh: {repo} was not read ({exc}).")
            continue
        result.read += 1
        open_issues_by_repo[repo] = opened
        for row in opened + closed:
            url = row.get("url") or ""
            if url:
                issue_labels_by_url[url] = {
                    str(lbl.get("name") or "").lower()
                    for lbl in (row.get("labels") or [])
                    if isinstance(lbl, dict) and lbl.get("name")
                }
        repo_prs = []
        try:
            prs = gh_list(["pr", "list", "--repo", repo, "--state", "open", "--json",
                           "number,title,url,headRefName,headRefOid,mergeable,createdAt,isDraft,labels,body,files,closingIssuesReferences"], deadline, budget)
        except RuntimeError as exc:
            result.notes.append(f"gh: open PRs in {repo} were not read for conflicts or overlap-adjusted supply ({exc}).")
        else:
            repo_prs = prs
            open_prs_by_repo[repo] = prs
            result.conflicts_read += 1
            result.conflicts += [{**row, "repo": repo} for row in prs if row.get("mergeable") == "CONFLICTING"]
            for row in prs:
                if row.get("isDraft"):
                    continue
                created = parse_time(row.get("createdAt"))
                age_minutes = (now - created).total_seconds() / 60.0 if created is not None else None
                if age_minutes is not None and age_minutes > 60.0:
                    result.open_prs_over_60m.append({**row, "repo": repo, "age_minutes": age_minutes})

        ready_rows = []
        claimed_rows = []
        for row in opened:
            labels = {label.get("name") for label in row.get("labels") or [] if isinstance(label, dict) and label.get("name")}
            if not (labels & state_labels):
                result.unlabeled_issues.append({**row, "repo": repo})
            if CLAIM_LABEL in labels:
                claimed_rows.append(row)
            if READY_LABEL in labels and not row.get("assignees"):
                ready_rows.append(row)
        if fw is not None and hasattr(fw, "ready_supply"):
            result.ready += fw.ready_supply(
                [(repo, row) for row in ready_rows],
                lambda _r, _i: False,
                claimed_by_repo={repo: claimed_rows},
                prs_by_repo={repo: repo_prs},
                config=config,
            )
        else:
            result.ready += len(ready_rows)
        if LIST_LIMIT in (len(opened), len(closed), len(merged)):
            result.notes.append(f"gh: {repo} hit the {LIST_LIMIT} row limit, so its counts may be low.")
        for row in opened + closed:
            if is_self_regression(row.get("title") or ""):
                issues[row["url"]] = {**row, "repo": repo}
        result.backlog += [issues[row["url"]] for row in opened if row["url"] in issues]
        repo_merged = [{**row, "repo": repo} for row in merged]
        pulls += repo_merged
        merged_by_repo[repo] = repo_merged

    for repo, prs in open_prs_by_repo.items():
        for row in prs:
            if row.get("isDraft"):
                continue
            created = parse_time(row.get("createdAt"))
            age_minutes = (now - created).total_seconds() / 60.0 if created is not None else None
            is_p0 = _is_p0_pr(row, issue_labels_by_url)
            if row.get("mergeable") == "CONFLICTING":
                if is_p0:
                    open_candidates.append({**row, "repo": repo, "_age_minutes": age_minutes})
            elif age_minutes is not None and age_minutes <= AWAITING_CLOSE_MINUTES and not is_p0:
                result.awaiting_close_checked += 1
            else:
                open_candidates.append({**row, "repo": repo, "_age_minutes": age_minutes})

    result.p0_overlap_starvation = detect_p0_overlap_starvation(
        open_issues_by_repo, open_prs_by_repo, now, fw=fw, config=config,
    )

    def in_window(value):
        moment = parse_time(value)
        return moment is not None and moment >= since

    for row in pulls:
        if not in_window(row.get("mergedAt")):
            continue
        created = parse_time(row.get("createdAt"))
        merged_at = parse_time(row.get("mergedAt"))
        if created is not None and merged_at is not None and merged_at >= created:
            result.pr_close_minutes.append((merged_at - created).total_seconds() / 60.0)
    result.open_prs_over_60m.sort(key=lambda row: -row["age_minutes"])
    result.unlabeled_issues.sort(key=lambda row: (priority(row) == "no priority", priority(row), row.get("number") or 0))

    # Second pass: read PR comments via REST within the remaining GH_BUDGET deadline.
    epoch_min = dt.datetime.min.replace(tzinfo=dt.timezone.utc)
    per_repo_samples = []
    for repo in repos:
        in_win = [row for row in merged_by_repo.get(repo, []) if in_window(row.get("mergedAt"))]
        in_win.sort(key=lambda row: parse_time(row.get("mergedAt")) or epoch_min, reverse=True)
        if in_win:
            per_repo_samples.append(in_win[:sample_limit])
    merged_candidates = []
    for idx in range(sample_limit):
        for bucket in per_repo_samples:
            if idx < len(bucket):
                merged_candidates.append(bucket[idx])
    open_candidates.sort(key=lambda row: (
        not _is_p0_pr(row, issue_labels_by_url),
        -(row["_age_minutes"] if row["_age_minutes"] is not None else -1.0),
    ))

    comment_error = ""
    budget_hit = False

    def _scan_merged():
        nonlocal comment_error, budget_hit
        for idx, row in enumerate(merged_candidates):
            if budget_hit:
                result.stage_skipped += len(merged_candidates) - idx
                break
            try:
                comments = gh_api_comments(row["repo"], row["number"], deadline, budget)
            except _BudgetExhausted as exc:
                comment_error = str(exc)
                budget_hit = True
                result.stage_skipped += len(merged_candidates) - idx
                break
            except RuntimeError as exc:
                comment_error = str(exc)
                result.stage_skipped += 1
                continue
            result.stage_sampled += 1
            stages, had_checks_fail, had_verdict, had_verdict_bounce = _analyze_merged_pr_comments(row, comments)
            if "open_to_review" in stages:
                result.stage_open_to_review.append(stages["open_to_review"])
            if "open_to_checks" in stages:
                result.stage_open_to_checks.append(stages["open_to_checks"])
            if "open_to_verdict" in stages:
                result.stage_open_to_verdict.append(stages["open_to_verdict"])
            if "last_gate_to_merge" in stages:
                result.stage_last_gate_to_merge.append(stages["last_gate_to_merge"])
            if had_checks_fail:
                result.checks_fail_prs += 1
            if had_verdict:
                result.verdict_prs += 1
            if had_verdict_bounce:
                result.verdict_bounce_prs += 1

            merged_at = parse_time(row.get("mergedAt"))
            created_at = parse_time(row.get("createdAt"))
            review_fails, dup_checks, allowed_bounce, mech_kill = _analyze_pr_comments_detectors(comments, cutoff=merged_at)
            cycle_min = (merged_at - created_at).total_seconds() / 60.0 if (created_at is not None and merged_at is not None and merged_at >= created_at) else None
            if _is_p0_pr(row, issue_labels_by_url):
                if (cycle_min is not None and cycle_min > P0_CYCLE_TIME_LIMIT_MINUTES) or review_fails > P0_REVIEW_REWORK_LIMIT:
                    result.p0_cycle_breaches.append({
                        **row,
                        "state": "merged",
                        "cycle_minutes": cycle_min,
                        "review_fails": review_fails,
                    })
            if dup_checks:
                sha, count = dup_checks[0]
                result.duplicate_head_checks.append({**row, "head_sha": sha, "count": count})
            if allowed_bounce:
                result.allowed_files_test_bounces.append({**row, "reason": allowed_bounce})
            if mech_kill:
                result.mechanical_redesign_kills.append({**row, "reason": mech_kill})

    def _scan_open():
        nonlocal comment_error, budget_hit
        for idx, row in enumerate(open_candidates):
            if budget_hit:
                result.awaiting_close_skipped += len(open_candidates) - idx
                break
            try:
                comments = gh_api_comments(row["repo"], row["number"], deadline, budget)
            except _BudgetExhausted as exc:
                comment_error = str(exc)
                budget_hit = True
                result.awaiting_close_skipped += len(open_candidates) - idx
                break
            except RuntimeError as exc:
                comment_error = str(exc)
                result.awaiting_close_skipped += 1
                continue
            result.awaiting_close_checked += 1
            if row.get("mergeable") != "CONFLICTING":
                idle_minutes = _open_pr_awaiting_close(row, comments, now)
                if idle_minutes is not None:
                    result.open_prs_awaiting_close.append({**row, "idle_minutes": idle_minutes})

            review_fails, dup_checks, allowed_bounce, mech_kill = _analyze_pr_comments_detectors(comments)
            age_min = row.get("_age_minutes")
            if _is_p0_pr(row, issue_labels_by_url):
                if (age_min is not None and age_min > P0_CYCLE_TIME_LIMIT_MINUTES) or review_fails > P0_REVIEW_REWORK_LIMIT:
                    result.p0_cycle_breaches.append({
                        **row,
                        "state": "open",
                        "cycle_minutes": age_min,
                        "review_fails": review_fails,
                    })
            if dup_checks:
                sha, count = dup_checks[0]
                result.duplicate_head_checks.append({**row, "head_sha": sha, "count": count})
            if allowed_bounce:
                result.allowed_files_test_bounces.append({**row, "reason": allowed_bounce})
            if mech_kill:
                result.mechanical_redesign_kills.append({**row, "reason": mech_kill})

    # Inspect live open PRs before merged PRs under the tight bottleneck budget.
    for scan in ((_scan_open, _scan_merged) if fast_bottleneck else (_scan_merged, _scan_open)):
        scan()

    result.open_prs_awaiting_close.sort(key=lambda row: -row["idle_minutes"])
    total_comment_skipped = result.stage_skipped + result.awaiting_close_skipped
    if total_comment_skipped:
        result.stage_error = comment_error
        result.notes.append(f"gh: PR comments were not read for {total_comment_skipped} PR(s) ({comment_error}).")

    result.filed = [row for row in issues.values()
                    if FILED_TITLE_RE.match(row["title"]) and in_window(row.get("createdAt"))]
    result.merged = [
        row for row in pulls if in_window(row.get("mergedAt")) and (
            is_self_regression(row["title"])
            or any(ref.get("url") in issues for ref in row.get("closingIssuesReferences") or []))
    ]
    result.backlog.sort(key=lambda row: (priority(row) == "no priority", priority(row), row.get("createdAt") or ""))
    return result


def bullets(lines, empty):
    return [f"- {line}" for line in lines] or [empty]


def link(row):
    return f"[{row['repo']}#{row['number']}]({row['url']}) {row['title']}"


def filed_lines(audit, github):
    """Issues this audit run filed, then any other issue the audit opened in the window."""
    known = "\n".join(audit.filed) + "\n"
    return audit.filed + [link(row) for row in github.filed if not re.search(re.escape(row["url"]) + r"\b", known)]


def finding_count(audit):
    return f"{len(audit.findings)} findings" if audit.finished else f"{len(audit.findings)} findings, audit incomplete"


def github_count(rows, github, repos):
    if github.read == 0:
        return "unknown"
    return str(len(rows)) if github.read == len(repos) else f"at least {len(rows)}"


def filed_count(filed, github, repos):
    """The audit's own filings are known even when gh was not read."""
    return f"at least {len(filed)}" if filed and github.read == 0 else github_count(filed, github, repos)


def bottlenecks(audit, github, repos, worker_startup=None, ready_floor=None):
    """(name, evidence, remedy) for each bottleneck seen today, in BOTTLENECKS order."""
    floor = READY_FLOOR if ready_floor is None else ready_floor
    texts = [f"{check}: {detail}" for check, _, detail in audit.findings] + audit.warnings
    found = []
    for pattern, name, remedy in BOTTLENECKS:
        hits = [text for text in texts if pattern.search(text)]
        if hits:
            found.append((name, "; ".join(hits)[:300], remedy))
    # A partial read is only a lower bound, so it never proves the floor was missed.
    if floor > 0 and github.read and github.read == len(repos) and github.ready < floor \
            and not any(name == "backlog_floor" for name, _, _ in found):
        remedy = next(remedy for _, name, remedy in BOTTLENECKS if name == "backlog_floor")
        found.append(("backlog_floor", f"{github.ready} open {READY_LABEL} issues, floor {floor}", remedy))
    if github.unlabeled_issues:
        shown = ", ".join(link(row) for row in github.unlabeled_issues[:TOP_BACKLOG])
        more = f" (+{len(github.unlabeled_issues) - TOP_BACKLOG} more)" if len(github.unlabeled_issues) > TOP_BACKLOG else ""
        found.append((
            "unlabeled_issues",
            f"{len(github.unlabeled_issues)} open issue(s) with no workflow state label: {shown}{more}",
            "run issue-label-gate.sh --apply on the affected repo(s) and triage them",
        ))
    for row in github.conflicts:
        found.append(("conflicting_pr", f"{link(row)} on `{row.get('headRefName') or '?'}`",
                      "tell its builder to merge origin/main now; CI does not run on a conflicting PR"))
    if (worker_startup is not None and len(worker_startup.durations) >= WORKER_STARTUP_MIN_SAMPLES
            and percentile(worker_startup.durations, 90) >= WORKER_STARTUP_SLOW_S):
        ds = worker_startup.durations
        slow = sum(1 for value in ds if value >= WORKER_STARTUP_SLOW_S)
        found.append((
            "worker_startup_slow",
            f"median {round(percentile(ds, 50))}s, P90 {round(percentile(ds, 90))}s, >=90s: {slow}/{len(ds)} in last 24h",
            "inspect ~/.local/state/worker-startup/durations.log and worker-startup.sh slow phases to eliminate >=90s launches",
        ))
    tail_reasons = []
    if (len(github.stage_last_gate_to_merge) >= MERGE_TAIL_MIN_SAMPLES
            and percentile(github.stage_last_gate_to_merge, 50) > MERGE_TAIL_SLOW_MINUTES):
        tail_med = round(percentile(github.stage_last_gate_to_merge, 50))
        tail_p90 = round(percentile(github.stage_last_gate_to_merge, 90))
        tail_reasons.append(f"LastGate->Merge median {tail_med}m, P90 {tail_p90}m (n={len(github.stage_last_gate_to_merge)})")
    if github.verdict_prs > 0 and (github.verdict_bounce_prs / github.verdict_prs) >= VERDICT_BOUNCE_RATE:
        pct = round(100 * github.verdict_bounce_prs / github.verdict_prs)
        tail_reasons.append(
            f"PASS+NOTES/SHIP REFUSED bounces on {github.verdict_bounce_prs}/{github.verdict_prs} Verdict PRs ({pct}%)"
        )
    if tail_reasons:
        found.append((
            "pr_merge_tail_slow",
            "; ".join(tail_reasons),
            "inspect fleet-watch ship queue, post-verdict.sh --ship refusals, and PASS+NOTES follow-up loops so green PRs merge within 5m",
        ))
    if github.open_prs_awaiting_close:
        shown = ", ".join(
            f"{link(row)} ({int(row['idle_minutes'])}m)" for row in github.open_prs_awaiting_close[:TOP_BACKLOG]
        )
        more = (f" (+{len(github.open_prs_awaiting_close) - TOP_BACKLOG} more)"
                if len(github.open_prs_awaiting_close) > TOP_BACKLOG else "")
        found.append((
            "prs_awaiting_close",
            f"{len(github.open_prs_awaiting_close)} open PR(s) passed gates and idle >10m: {shown}{more}",
            "inspect fleet-watch merge/verdict dispatch and run ship.sh or post-verdict.sh on the ready PRs",
        ))
    if github.p0_cycle_breaches:
        shown = ", ".join(
            f"{link(row)} ({int(row['cycle_minutes']) if row.get('cycle_minutes') is not None else '?'}m, {row['review_fails']} review FAIL)"
            for row in github.p0_cycle_breaches[:TOP_BACKLOG]
        )
        found.append((
            "p0_cycle_time",
            f"{len(github.p0_cycle_breaches)} P0 PR(s) >30m or >1 review rework round: {shown}",
            "express-lane P0 PRs, stop non-essential rework, and split oversized diffs",
        ))
    if github.allowed_files_test_bounces:
        shown = ", ".join(f"{link(row)}" for row in github.allowed_files_test_bounces[:TOP_BACKLOG])
        found.append((
            "allowed_files_test_bounces",
            f"{len(github.allowed_files_test_bounces)} PR(s) bounced on test/seed Allowed files: {shown}",
            "include affected test/seed files in Allowed files briefs or pre-validate brief scope",
        ))
    if github.mechanical_redesign_kills:
        shown = ", ".join(f"{link(row)}" for row in github.mechanical_redesign_kills[:TOP_BACKLOG])
        found.append((
            "mechanical_redesign_kills",
            f"{len(github.mechanical_redesign_kills)} PR(s) hit mechanical/redesign kills: {shown}",
            "review kill reason and tighten mechanical fix vs redesign boundaries",
        ))
    if github.duplicate_head_checks:
        shown = ", ".join(
            f"{link(row)} ({row['count']}x on {row['head_sha'][:12]})"
            for row in github.duplicate_head_checks[:TOP_BACKLOG]
        )
        found.append((
            "duplicate_head_checks_per_sha",
            f"{len(github.duplicate_head_checks)} PR(s) posted duplicate Checks: PASS receipts: {shown}",
            "dedupe head-checks receipt posting per (PR, head_sha) before commenting",
        ))
    if github.p0_overlap_starvation:
        shown = ", ".join(
            f"{link(row)} ({int(row['waited_minutes'])}m, {row['dependents']} dep(s) behind "
            f"{row['runner_repo']}#{row['runner_number']} with {row['runner_dependents']} dep(s))"
            for row in github.p0_overlap_starvation[:TOP_BACKLOG]
        )
        found.append((
            "p0_overlap_downstream_starvation",
            f"{len(github.p0_overlap_starvation)} unblocker P0 issue(s) waiting >20m behind fewer-dependent overlap: {shown}",
            "prioritize the unblocker P0 in the dispatch queue ahead of leaf overlapping work",
        ))
    return found


def pr_p0_detector_lines(github):
    if github.read == 0:
        return ["P0 bottleneck detectors (24h): unknown, gh could not be read."]
    return [
        "P0 bottleneck detectors (24h): "
        f"p0_cycle_time={len(github.p0_cycle_breaches)}, "
        f"allowed_files_test_bounces={len(github.allowed_files_test_bounces)}, "
        f"mechanical_redesign_kills={len(github.mechanical_redesign_kills)}, "
        f"duplicate_head_checks_per_sha={len(github.duplicate_head_checks)}, "
        f"p0_overlap_downstream_starvation={len(github.p0_overlap_starvation)}."
    ]


def collect_actionable_bottlenecks(audit, github):
    """Return prioritized (rank, fingerprint, name, evidence, remedy) for proactive escalation."""
    items = []
    for check, severity, detail in audit.findings:
        if check.strip().lower() == "receipt":
            fp_slug = re.sub(r"[^a-z0-9._-]+", "-", detail.lower()).strip("-")[:48] or "protected"
            items.append((
                0,
                f"receipt:{fp_slug}",
                f"receipt ({severity})",
                detail[:160],
                "require Owner-approved: receipt for hook/protected-path change",
            ))
    for row in github.p0_overlap_starvation:
        items.append((
            1,
            f"p0_overlap_downstream_starvation:{row['repo']}#{row['number']}:behind:{row['runner_kind']}{row['runner_number']}",
            "p0_overlap_downstream_starvation",
            (f"{row['repo']}#{row['number']} ({int(row['waited_minutes'])}m, {row['dependents']} deps) "
             f"behind {row['runner_kind']} {row['runner_repo']}#{row['runner_number']} ({row['runner_dependents']} deps)"),
            "preempt or prioritize the unblocker P0 ahead of the overlapping leaf task",
        ))
    for row in github.p0_cycle_breaches:
        dur = f"{int(row['cycle_minutes'])}m" if row.get("cycle_minutes") is not None else "?m"
        items.append((
            2,
            f"p0_cycle_time:{row['repo']}#{row['number']}",
            "p0_cycle_time",
            f"{row['repo']}#{row['number']} ({row.get('state', 'pr')}, {dur}, {row['review_fails']} review FAIL)",
            "express-lane the P0 PR and cut unnecessary rework rounds",
        ))
    for row in github.mechanical_redesign_kills:
        items.append((
            3,
            f"mechanical_redesign_kills:{row['repo']}#{row['number']}",
            "mechanical_redesign_kills",
            f"{row['repo']}#{row['number']}: {row['reason'][:120]}",
            "inspect redesign kill and clarify mechanical fix vs redesign policy",
        ))
    for row in github.allowed_files_test_bounces:
        items.append((
            4,
            f"allowed_files_test_bounces:{row['repo']}#{row['number']}",
            "allowed_files_test_bounces",
            f"{row['repo']}#{row['number']}: {row['reason'][:120]}",
            "include required test/seed files in Allowed files briefs",
        ))
    for row in github.duplicate_head_checks:
        items.append((
            5,
            f"duplicate_head_checks_per_sha:{row['repo']}#{row['number']}@{row['head_sha'][:12]}",
            "duplicate_head_checks_per_sha",
            f"{row['repo']}#{row['number']} posted {row['count']}x Checks: PASS on {row['head_sha'][:12]}",
            "dedupe head-checks receipt posting per (PR, head_sha)",
        ))
    items.sort(key=lambda item: (item[0], item[1]))
    return items


def default_alert_state_path():
    override = os.environ.get("BOTTLENECK_ALERTS_STATE", "").strip()
    if override:
        return pathlib.Path(override)
    return pathlib.Path.home() / ".local/state/agent-team/bottleneck-alerts.json"


def load_alert_state(path):
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {"alerts": {}}
    except (OSError, ValueError) as exc:
        print(f"self-regression-daily-brief: ignoring unreadable alert state {path}: {exc}", file=sys.stderr)
        return {"alerts": {}}
    if not isinstance(raw, dict) or not isinstance(raw.get("alerts"), dict):
        return {"alerts": {}}
    return raw


def save_alert_state(path, state, now):
    cutoff = now - dt.timedelta(days=BOTTLENECK_ALERT_RETENTION_DAYS)
    kept = {}
    for fp, ts_raw in (state.get("alerts") or {}).items():
        ts = parse_time(ts_raw) if isinstance(ts_raw, str) else None
        if ts is not None and ts >= cutoff:
            kept[str(fp)] = ts.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    payload = json.dumps({"alerts": kept}, indent=2, sort_keys=True) + "\n"
    save(payload, [path])


def filter_deduped_bottlenecks(items, state, now, cooldown_minutes=BOTTLENECK_ALERT_COOLDOWN_MINUTES):
    alerts = state.get("alerts") or {}
    fresh = []
    cooldown = dt.timedelta(minutes=cooldown_minutes)
    for item in items:
        fp = item[1]
        last_ts = parse_time(alerts.get(fp)) if isinstance(alerts.get(fp), str) else None
        if last_ts is not None and (now - last_ts) < cooldown:
            continue
        fresh.append(item)
    return fresh


def format_bottleneck_escalation(fresh_items, total_active):
    """Compact <=15-line Top-3 Real Bottlenecks escalation message."""
    top = fresh_items[:BOTTLENECK_TOP_N]
    lines = [
        f"Self-regression Top-3 Real Bottlenecks ({total_active} active, {len(fresh_items)} new):",
    ]
    for idx, (_rank, _fp, name, evidence, remedy) in enumerate(top, start=1):
        lines.append(f"{idx}. `{name}`: {evidence[:150]}")
        lines.append(f"   Action: {remedy}")
    lines.append("Route unresolved systemic bottlenecks to the owner on the next brief.")
    return "\n".join(lines[:BOTTLENECK_MAX_LINES])


def worker_startup_lines(worker_startup):
    if worker_startup is None or worker_startup.status == "missing":
        return ["Worker startup (24h): unknown, durations.log not found."]
    if worker_startup.status == "unreadable":
        return [f"Worker startup (24h): unknown, could not read durations.log ({worker_startup.error})."]
    if not worker_startup.durations:
        return ["Worker startup (24h): no entries in the last 24 hours."]
    ds = worker_startup.durations
    median_s = round(percentile(ds, 50))
    p90_s = round(percentile(ds, 90))
    slow_90s = sum(1 for value in ds if value >= WORKER_STARTUP_SLOW_S)
    return [f"Worker startup (24h): median {median_s}s, P90 {p90_s}s, >=90s: {slow_90s}/{len(ds)}."]


def pr_stage_lines(github):
    out = []
    if github.read == 0:
        out.append("PR stage latency (24h): unknown, gh could not be read.")
    elif not github.pr_close_minutes and github.stage_sampled == 0 and github.stage_skipped == 0:
        out.append("PR stage latency (24h): no merged PRs in the last 24 hours.")
    elif github.stage_sampled == 0:
        detail = f" ({github.stage_error})" if github.stage_error else ""
        out.append(f"PR stage latency (24h): unknown, PR comments could not be read{detail}.")
    else:
        fmt_med = lambda values: f"{round(percentile(values, 50))}m" if values else "n/a"
        open_review = fmt_med(github.stage_open_to_review)
        open_checks = fmt_med(github.stage_open_to_checks)
        open_verdict = fmt_med(github.stage_open_to_verdict)
        if github.stage_last_gate_to_merge:
            tail_med = round(percentile(github.stage_last_gate_to_merge, 50))
            tail_p90 = round(percentile(github.stage_last_gate_to_merge, 90))
            tail = f"median {tail_med}m / P90 {tail_p90}m (n={len(github.stage_last_gate_to_merge)})"
        else:
            tail = "n/a"
        partial = f", partial: {github.stage_skipped} unread" if github.stage_skipped else ""
        out.append(
            f"PR stage latency (24h, n={github.stage_sampled}{partial}): "
            f"Open->Review {open_review}, Open->Checks {open_checks}, Open->Verdict {open_verdict}, "
            f"LastGate->Merge {tail}."
        )
        out.append(
            f"PR bounces (24h): Checks: FAIL {github.checks_fail_prs}/{github.stage_sampled} PRs, "
            f"PASS+NOTES/SHIP REFUSED {github.verdict_bounce_prs}/{github.verdict_prs} Verdict PRs."
        )
    if github.conflicts_read == 0:
        out.append("Open PRs awaiting close (>10m): unknown, open PRs could not be read.")
    elif github.awaiting_close_checked == 0 and github.awaiting_close_skipped > 0:
        out.append(
            f"Open PRs awaiting close (>10m): unknown, PR comments could not be read "
            f"({github.awaiting_close_skipped} open PRs unread)."
        )
    elif github.awaiting_close_skipped > 0:
        out.append(
            f"Open PRs awaiting close (>10m): at least {len(github.open_prs_awaiting_close)} "
            f"(partial, {github.awaiting_close_skipped} open PRs unread)."
        )
        for row in github.open_prs_awaiting_close[:TOP_BACKLOG]:
            out.append(f"- {link(row)} ({int(row['idle_minutes'])}m since last gate)")
    elif not github.open_prs_awaiting_close:
        out.append("Open PRs awaiting close (>10m): 0.")
    else:
        out.append(f"Open PRs awaiting close (>10m): {len(github.open_prs_awaiting_close)}.")
        for row in github.open_prs_awaiting_close[:TOP_BACKLOG]:
            out.append(f"- {link(row)} ({int(row['idle_minutes'])}m since last gate)")
    return out


def percentile(values, pct):
    """Nearest-rank / linear percentile on a non-empty list of numbers."""
    ordered = sorted(values)
    if len(ordered) == 1:
        return ordered[0]
    if pct == 50:
        mid = len(ordered) // 2
        if len(ordered) % 2 == 1:
            return ordered[mid]
        return (ordered[mid - 1] + ordered[mid]) / 2.0
    rank = max(0, min(len(ordered) - 1, math.ceil((pct / 100.0) * len(ordered)) - 1))
    return ordered[rank]


def pr_close_time_lines(github):
    out = []
    if github.read == 0:
        out.append("PR time-to-close (24h): unknown, gh could not be read.")
    elif not github.pr_close_minutes:
        out.append("PR time-to-close (24h): no merged PRs with timestamps in the last 24 hours.")
    else:
        median_m = round(percentile(github.pr_close_minutes, 50))
        p90_m = round(percentile(github.pr_close_minutes, 90))
        out.append(f"PR time-to-close (24h): median {median_m}m, P90 {p90_m}m (n={len(github.pr_close_minutes)}).")
    if github.conflicts_read == 0:
        out.append("Open PRs > 60m: unknown, open PRs could not be read.")
    elif not github.open_prs_over_60m:
        out.append("Open PRs > 60m: 0.")
    else:
        out.append(f"Open PRs > 60m: {len(github.open_prs_over_60m)}.")
        for row in github.open_prs_over_60m[:TOP_BACKLOG]:
            out.append(f"- {link(row)} ({int(row['age_minutes'])}m open)")
    return out


def capacity_lines(audit, github, repos, worker_startup=None, ready_floor=None):
    floor = READY_FLOOR if ready_floor is None else ready_floor
    out = [f"Target: {CAPACITY_TARGET} Full capacity needs {READY_LABEL} at {floor} or more.", ""]
    if github.read == 0:
        out.append("Ready work: unknown, gh could not be read.")
    else:
        if github.ready >= floor:
            prefix = "" if github.read == len(repos) else "at least "
            out.append(f"Ready work: {prefix}{github.ready} open {READY_LABEL} issues, which meets the floor.")
        elif github.read == len(repos):
            out.append(f"Ready work: {github.ready} open {READY_LABEL} issues, which is under the floor.")
        else:
            out.append(f"Ready work: at least {github.ready} open {READY_LABEL} issues. The floor cannot be checked "
                       f"until every repo is read ({github.read} of {len(repos)} read).")
    if github.conflicts_read == 0:
        out.append("Conflicting PRs: unknown, open PRs could not be read.")
    if github.read == 0:
        out.append("Unlabeled open issues: unknown, gh could not be read.")
    elif github.read < len(repos):
        out.append(f"Unlabeled open issues: at least {len(github.unlabeled_issues)} ({github.read} of {len(repos)} repos read).")
        for row in github.unlabeled_issues[:TOP_BACKLOG]:
            out.append(f"- {priority(row)}: {link(row)}")
    elif not github.unlabeled_issues:
        out.append("Unlabeled open issues: 0.")
    else:
        out.append(f"Unlabeled open issues: {len(github.unlabeled_issues)}.")
        for row in github.unlabeled_issues[:TOP_BACKLOG]:
            out.append(f"- {priority(row)}: {link(row)}")
    out += worker_startup_lines(worker_startup)
    out += pr_close_time_lines(github)
    out += pr_stage_lines(github)
    out += pr_p0_detector_lines(github)
    found = bottlenecks(audit, github, repos, worker_startup=worker_startup, ready_floor=floor)
    out += ["", f"Bottlenecks: {len(found)}", ""]
    out += bullets([f"`{name}` {evidence}. Fix: {remedy}." for name, evidence, remedy in found],
                   "None seen." if audit.finished else "None seen, but the audit did not finish.")
    out += ["", "The coordinator dispatches a fix for each bottleneck above every cycle (team.md, Fleet capacity)."]
    return out


def render(audit, github, repos, notes, delivery, now, worker_startup=None, ready_floor=None):
    filed = filed_lines(audit, github)
    unread = "Unknown, gh could not be read." if github.read == 0 else None
    out = [f"# Self-regression brief {now.astimezone():%Y-%m-%d}", "",
           f"Last 24 hours up to {now.astimezone():%Y-%m-%d %H:%M %z}. Repos: {', '.join(repos)}.", ""]
    if notes:
        out += ["## Degraded mode", "", *bullets(notes, ""), ""]

    out += [f"## Findings today: {finding_count(audit)}", ""]
    groups = Counter((severity, check) for check, severity, _ in audit.findings)
    for severity, check in sorted(groups):
        out += [f"### {check} ({severity}): {groups[severity, check]}", ""]
        out += [f"- {detail}" for name, level, detail in audit.findings if (level, name) == (severity, check)] + [""]
    if not audit.findings:
        out += ["0 findings." if audit.finished else "The audit did not finish, so this is not a clean result.", ""]
    if audit.waived_receipts:
        out += [f"Waived per 2026-11-28 owner rule (role/agent-guide files): {len(audit.waived_receipts)}.", ""]
    if audit.warnings:
        out += [f"### Checks with warnings: {len(audit.warnings)}", "", *bullets(audit.warnings, ""), ""]

    out += [f"## Issues auto-filed today: {filed_count(filed, github, repos)}", "", *bullets(filed, unread or "None."), ""]
    out += [f"## Self-regression PRs merged: {github_count(github.merged, github, repos)}", "",
            *bullets([link(row) for row in github.merged], unread or "None."), ""]

    out += [f"## Suppressed, no issue filed: {len(audit.suppressed)}", ""]
    out += bullets([f"`{reason}` {text}" for reason, text in audit.suppressed], "None.") + [""]
    if audit.other:
        out += ["## Other audit actions", "", *bullets(audit.other, ""), ""]

    out += [f"## Open self-regression backlog: {github_count(github.backlog, github, repos)}", ""]
    out += bullets([f"{priority(row)}: {link(row)}" for row in github.backlog[:TOP_BACKLOG]], unread or "None.")
    out += ["", "## Fleet capacity and bottlenecks", "", *capacity_lines(audit, github, repos, worker_startup=worker_startup, ready_floor=ready_floor)]
    out += ["", f"Coordinator notice: {delivery}", ""]
    return "\n".join(out)


def notice(audit, github, repos, notes, path, worker_startup=None, ready_floor=None):
    reasons = Counter(reason for reason, _ in audit.suppressed)
    held = ", ".join(f"{reason} {count}" for reason, count in reasons.items()) or "none"
    lines = [
        "Brief the owner on today's self-regression work.",
        f"Findings: {finding_count(audit)}.",
        f"Issues auto-filed: {filed_count(filed_lines(audit, github), github, repos)}. "
        f"PRs merged: {github_count(github.merged, github, repos)}.",
        f"Suppressed: {held}.",
        f"Open backlog: {github_count(github.backlog, github, repos)}.",
        f"Fleet bottlenecks: {len(bottlenecks(audit, github, repos, worker_startup=worker_startup, ready_floor=ready_floor))}.",
    ]
    if notes:
        lines.append(f"Degraded: {len(notes)} notes, see the brief.")
    return "\n".join([*lines, f"Full brief: {path}"])


def send_notice(config, body, subject="Daily self-regression brief"):
    """Return (status, sentence). A status message, because a sender with no dispatch may not escalate (#2297)."""
    runs = config.get("runs")
    run = runs[0] if isinstance(runs, list) and runs and isinstance(runs[0], dict) else {}
    run_id = str(run.get("id") or "").strip()
    if run_id.startswith("run:"):
        run_id = run_id[len("run:"):]
    if not run_id:
        return "skipped", "not sent, no active coordinator run is configured."
    command = shlex.split(os.environ.get("ORCA_CLI_COMMAND") or "orca") + [
        "orchestration", "send", "--to", f"run:{run_id}", "--run", run_id]
    if run.get("terminal"):  # a scheduled job has no Orca terminal of its own
        command += ["--from", str(run["terminal"])]
    command += ["--type", "status", "--subject", subject, "--body", body, "--json"]
    try:
        proc = subprocess.run(command, capture_output=True, text=True, timeout=CALL_TIMEOUT, check=False)
    except (OSError, subprocess.SubprocessError) as exc:
        return "failed", f"not sent, {type(exc).__name__} from orca."
    if proc.returncode != 0:
        reason = " ".join((proc.stderr or proc.stdout).split())[:200]
        return "failed", f"not sent, orca exit {proc.returncode}: {reason}"
    return "sent", f"sent to run:{run_id}."


def save(text, paths):
    for path in paths:
        path.parent.mkdir(parents=True, exist_ok=True)
        partial = path.with_name(path.name + ".tmp")
        partial.write_text(text, encoding="utf-8")
        partial.replace(path)


def run_bottleneck_check(args, now):
    audit_text = ""
    if not sys.stdin.isatty():
        audit_text = sys.stdin.read()
    audit = parse_audit(audit_text, args.audit_exit) if audit_text.strip() else Audit(exit_code=0, finished=True)
    notes = []
    config, repos = load_config(notes)
    budget = args.gh_budget if args.gh_budget is not None else BOTTLENECK_GH_BUDGET
    github = read_github(repos, now, config=config, gh_budget=budget, fast_bottleneck=True)
    items = collect_actionable_bottlenecks(audit, github)
    if not items:
        if github.read == 0 and github.notes:
            print("bottlenecks=unknown escalation=none")
            for note in github.notes:
                print(f"self-regression-daily-brief: {note}", file=sys.stderr)
            return 0
        print("bottlenecks=0 escalation=none")
        return 0
    state_path = pathlib.Path(args.state_file) if args.state_file else default_alert_state_path()
    state = load_alert_state(state_path)
    fresh = filter_deduped_bottlenecks(items, state, now, cooldown_minutes=args.cooldown_minutes)
    if not fresh:
        print(f"bottlenecks={len(items)} escalation=deduped")
        return 0
    body = format_bottleneck_escalation(fresh, len(items))
    status, _delivery = send_notice(config, body, subject="Self-regression P0 bottlenecks")
    if status == "sent":
        stamp = now.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        alerts = state.setdefault("alerts", {})
        for item in fresh[:BOTTLENECK_TOP_N]:
            alerts[item[1]] = stamp
        try:
            save_alert_state(state_path, state, now)
        except OSError as exc:
            print(f"self-regression-daily-brief: cannot save alert state: {exc}", file=sys.stderr)
    print(f"bottlenecks={len(items)} new={len(fresh)} escalation={status}")
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description="Write the daily self-regression brief from team-audit output on stdin.")
    parser.add_argument("--audit-exit", type=int, default=0, help="exit code of the team-audit.sh run")
    parser.add_argument("--bottleneck-check", action="store_true",
                        help="run lightweight P0 bottleneck scan and send deduped Top-3 alert to Elon")
    parser.add_argument("--state-file", default="", help="dedup state file for --bottleneck-check")
    parser.add_argument("--cooldown-minutes", type=int, default=BOTTLENECK_ALERT_COOLDOWN_MINUTES,
                        help="dedup cooldown window in minutes for --bottleneck-check")
    parser.add_argument("--gh-budget", type=float, default=None, help="override GitHub API budget in seconds")
    parser.add_argument("--now", default="", help="override current UTC timestamp (ISO-8601, for tests)")
    args = parser.parse_args(argv)
    now = parse_time(args.now) if args.now else None
    if now is None:
        if args.now:
            print(f"self-regression-daily-brief: invalid --now timestamp: {args.now}", file=sys.stderr)
            return 2
        now = dt.datetime.now(dt.timezone.utc)
    if args.bottleneck_check:
        return run_bottleneck_check(args, now)
    state = pathlib.Path.home() / ".local/state/agent-team"
    latest = state / "self-regression-daily.md"
    paths = [state / "self-regression-briefs" / f"{now.astimezone():%Y-%m-%d}.md", latest]

    audit = parse_audit(sys.stdin.read(), args.audit_exit)
    notes = []
    if not audit.finished:
        notes.append(f"audit: team-audit.sh did not finish (exit {args.audit_exit}), so findings may be missing.")
    config, repos = load_config(notes)
    worker_startup = read_worker_startup(now)
    if worker_startup.status == "unreadable":
        notes.append(f"worker-startup: could not read durations.log ({worker_startup.error}).")
    github = read_github(repos, now, config=config)
    notes += github.notes
    floor = resolve_ready_floor(config)

    try:
        # Saved before sending, so the path in the notice is always readable.
        save(render(audit, github, repos, notes, "pending.", now, worker_startup=worker_startup, ready_floor=floor), paths)
        status, delivery = send_notice(config, notice(audit, github, repos, notes, latest, worker_startup=worker_startup, ready_floor=floor))
        if status != "sent":
            notes.append(f"orca: {delivery}")
        save(render(audit, github, repos, notes, delivery, now, worker_startup=worker_startup, ready_floor=floor), paths)
    except OSError as exc:
        print(f"self-regression-daily-brief: cannot save the brief: {exc}", file=sys.stderr)
        print("brief=unsaved")
        return 0
    print(f"brief={latest} notice={status}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
