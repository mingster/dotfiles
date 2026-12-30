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
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass, field

HERE = pathlib.Path(__file__).resolve().parent
HOME_REPO = "mingster/dotfiles"  # team-audit.sh always audits it and files its issues there
WINDOW = dt.timedelta(hours=24)
BOTTLENECK_WINDOW_HOURS = 2
BOTTLENECK_COOLDOWN_SECONDS = 2 * 3600
BOTTLENECK_GH_BUDGET = 12  # seconds for lightweight 2h scan (strictly under 15s Perf target)
BOTTLENECK_LIST_LIMIT = 50
BOTTLENECK_CLOSED_P0_LIMIT = 30
BOTTLENECK_SAMPLE_LIMIT = 10
URGENT_SUBJECT_PREFIX = "[URGENT self-regression]"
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
P0_REWORK_LIMIT = 1
P0_STARVATION_WAIT_MINUTES = 20.0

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
MECHANICAL_CLASS_RE = re.compile(r"^Class:\s*mechanical\b", re.M)
REDESIGN_DUE_RE = re.compile(r"(?:^|\n)Redesign due:")
ALLOWED_FILES_BOUNCE_RE = re.compile(
    r"\b(?:allowed files|outside allowed|not in allowed|out of allowed|scope violation|allowlist)\b",
    re.I,
)
TEST_OR_SEED_FILE_RE = re.compile(
    r"(?:\btests?/|\b__tests__\b|\bfixtures?/|\bseed(?:er|s|ing)?\b|"
    r"[\w.-]+\.(?:test|spec)\.[a-z0-9]+|\btest_[\w.-]+\.py\b|[\w.-]+_test\.[a-z0-9]+)",
    re.I,
)
BOUNCE_CONTEXT_RE = re.compile(r"(?:^(?:Review|Verdict|Checks):\s*FAIL\b|\bSHIP REFUSED\b|\bbrief-lint\b)", re.M)
OWNER_ONLY_RECEIPT_RE = re.compile(
    r"(?:\.claude/hooks(?:/|\b)|\.claude/settings\.json\b|bin/owner-approve\.sh\b|"
    r"script/lib/protected-paths\.sh\b|script/agent-hooks/guard\.sh\b|"
    r"docs/intent(?:/|\b)|\.rules\b)",
    re.I,
)
WAIVED_ROLE_RECEIPT_RE = re.compile(
    r"\btouches\s+(?:templates/agent-team/)?(?:\.claude/agents(?:/[^\s]*)?|\.claude/model-routing\.md|"
    r"docs/agents(?:/[^\s]*)?)\s+without\b",
    re.I,
)
BLOCKED_BY_LINE_RE = re.compile(r"^\s*(?:[-*]\s+)?blocked by\b:?(?!\s+red gate\b)(.*)$", re.I)
BLOCKED_BY_HEADING_RE = re.compile(r"^#{1,6}\s*blocked by\b:?(.*)$", re.I)
ANY_HEADING_RE = re.compile(r"^#{1,6}\s")
ISSUE_REF_RE = re.compile(r"(?:([\w.-]+/[\w.-]+))?#(\d+)\b")
ALLOWED_START_RE = re.compile(r"^(?:## Allowed files\b|(?:\*\*Allowed files:\*\*|Allowed files:)(.*))", re.I)
ALLOWED_STOP_RE = re.compile(r"^(?:#|(?:- )?\*\*[^*]+:\*\*|[A-Z][A-Za-z -]*: )")
CI_LATENCY_BREACH_RE = re.compile(r"\b(?:checks_latency|pr_cycle_time|ci_churn)\b", re.I)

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
READY_FLOOR = 15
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
    (re.compile(r"checks_latency", re.I), "checks_latency",
     "cut slow head-checks/CI shards so p95 checks latency returns under 12m"),
    (re.compile(r"ci_churn", re.I), "ci_churn",
     "stop post-PASS push churn and repeated CI reruns so average runs/PR stays <=2.0"),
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
    warnings: list = field(default_factory=list)
    filed: list = field(default_factory=list)
    suppressed: list = field(default_factory=list)  # (reason, text)
    other: list = field(default_factory=list)
    waived_receipts: int = 0
    open_dedup_fps: set = field(default_factory=set)
    cooldown_suppressed_fps: set = field(default_factory=set)
    rate_capped_fps: set = field(default_factory=set)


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
    closed_comment_skipped: int = 0
    p0_cycle_time_breaches: list = field(default_factory=list)
    allowed_files_test_bounces: list = field(default_factory=list)
    mechanical_redesign_kills: list = field(default_factory=list)
    duplicate_head_checks: list = field(default_factory=list)
    p0_overlap_starvations: list = field(default_factory=list)


def is_waived_role_receipt(detail):
    """True when a receipt finding is for a role/agent-guide path waived by the 2026-11-28 owner decision.

    Never waives genuine owner-only/protected paths (.claude/hooks, .claude/settings.json,
    bin/owner-approve.sh, script/lib/protected-paths.sh, docs/intent, *.rules).
    """
    if OWNER_ONLY_RECEIPT_RE.search(detail or ""):
        return False
    return bool(WAIVED_ROLE_RECEIPT_RE.search(detail or ""))


def _extract_auto_file_fp(rest):
    parts = (rest or "").strip().split()
    return parts[0].rstrip(":").lower() if parts else ""


def parse_audit(text, exit_code):
    audit = Audit(exit_code)
    for line in text.splitlines():
        if line.startswith("## Auto-file summary"):
            audit.finished = exit_code == 0
        elif line.startswith("FINDING "):
            check, _, detail = line[len("FINDING "):].partition(":")
            check_s, detail_s = check.strip(), detail.strip()
            if check_s.lower() == "receipt" and is_waived_role_receipt(detail_s):
                audit.waived_receipts += 1
                continue
            severity = SEVERITY_RE.search(detail_s)
            # team-audit.sh pick_severity: a finding that names no severity is P1.
            audit.findings.append((check_s, severity.group(1) if severity else "P1", detail_s))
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
                reason = SUPPRESSED[action]
                if reason == "digest_only" and rest.lower().startswith("receipt ") and is_waived_role_receipt(rest):
                    continue
                fp = _extract_auto_file_fp(rest)
                if reason == "dedup" and fp:
                    audit.open_dedup_fps.add(fp)
                elif reason == "cooldown" and fp:
                    audit.cooldown_suppressed_fps.add(fp)
                elif reason == "rate_cap" and fp:
                    audit.rate_capped_fps.add(fp)
                audit.suppressed.append((reason, rest))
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


def gh_list(args, deadline, budget=GH_BUDGET, limit=LIST_LIMIT, call_timeout=CALL_TIMEOUT):
    timeout = min(call_timeout, deadline - time.monotonic())
    if timeout <= 0:
        raise RuntimeError(f"skipped, the {budget:g}s limit for gh was used up")
    try:
        proc = subprocess.run(["gh", *args, "--limit", str(limit)], capture_output=True, text=True,
                              timeout=timeout, check=False)
        if proc.returncode != 0:
            raise RuntimeError(((proc.stderr or proc.stdout).strip().splitlines() or [f"exit {proc.returncode}"])[-1])
        rows = json.loads(proc.stdout)
    except subprocess.TimeoutExpired as exc:
        if deadline - time.monotonic() <= 0:
            raise RuntimeError(f"skipped, the {budget:g}s limit for gh was used up") from exc
        raise RuntimeError(str(exc)) from exc
    except (OSError, subprocess.SubprocessError, ValueError) as exc:
        raise RuntimeError(str(exc)) from exc
    if not isinstance(rows, list):
        raise RuntimeError("gh did not return a list")
    return rows


def gh_api_comments(repo, number, deadline, budget=GH_BUDGET, call_timeout=CALL_TIMEOUT):
    timeout = min(call_timeout, deadline - time.monotonic())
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


def _label_names(row):
    out = []
    for label in row.get("labels") or []:
        if isinstance(label, dict) and label.get("name"):
            out.append(str(label["name"]))
        elif isinstance(label, str) and label:
            out.append(label)
    return out


def _is_p0_labels(labels):
    return any(str(name).lower() == "p0" for name in (labels or ()))


def _is_p0_pr(pr, p0_issue_urls=None, p0_issue_nums=None):
    if _is_p0_labels(_label_names(pr)):
        return True
    for ref in pr.get("closingIssuesReferences") or []:
        if not isinstance(ref, dict):
            continue
        if _is_p0_labels(_label_names(ref)):
            return True
        if p0_issue_urls and ref.get("url") in p0_issue_urls:
            return True
        if p0_issue_nums and ref.get("number") in p0_issue_nums:
            return True
    return False


def _analyze_pr_p0_comments(comments):
    """Analyze one PR's comments for P0 rework, allowed-files test bounces, mechanical redesign kills, and dup Checks: PASS."""
    review_fails = 0
    mechanical_fails = 0
    allowed_files_test_bounce = False
    has_redesign_due = False
    redesign_on_mechanical = False
    checks_pass_by_sha = Counter()
    for item in comments or []:
        if not isinstance(item, dict) or item.get("isMinimized"):
            continue
        body = item.get("body") or ""
        first_line = (body.splitlines() or [""])[0].strip()
        is_review_fail = bool(REVIEW_FAIL_RE.match(first_line))
        is_mechanical = bool(MECHANICAL_CLASS_RE.search(body))
        if is_review_fail:
            review_fails += 1
            if is_mechanical:
                mechanical_fails += 1
        if REDESIGN_DUE_RE.search(body):
            has_redesign_due = True
            if is_mechanical:
                redesign_on_mechanical = True
        if (BOUNCE_CONTEXT_RE.search(body)
                and ALLOWED_FILES_BOUNCE_RE.search(body)
                and TEST_OR_SEED_FILE_RE.search(body)):
            allowed_files_test_bounce = True
        if CHECKS_PASS_RE.match(first_line):
            head_match = HEAD_RE.search(first_line)
            if head_match:
                checks_pass_by_sha[head_match.group(1).lower()] += 1
    dup_shas = sorted((sha, count) for sha, count in checks_pass_by_sha.items() if count >= 2)
    mechanical_redesign_kill = bool(
        has_redesign_due and (redesign_on_mechanical or (review_fails > 0 and mechanical_fails == review_fails))
    )
    return {
        "review_fails": review_fails,
        "allowed_files_test_bounce": allowed_files_test_bounce,
        "mechanical_redesign_kill": mechanical_redesign_kill,
        "dup_checks_shas": dup_shas,
    }


def _parse_blocked_by_numbers(issue, repo, fw=None):
    if fw is not None and hasattr(fw, "issue_blocker_refs"):
        return [num for ref_repo, num in fw.issue_blocker_refs(issue, repo) if ref_repo == repo]
    refs = []
    self_num = int(issue.get("number") or 0)
    in_section = False
    for line in (issue.get("body") or "").splitlines():
        stripped = line.strip()
        text = None
        if ANY_HEADING_RE.match(stripped):
            hm = BLOCKED_BY_HEADING_RE.match(stripped)
            in_section = hm is not None
            if hm:
                text = hm.group(1)
        else:
            lm = BLOCKED_BY_LINE_RE.match(line)
            if lm:
                text = lm.group(1)
            elif in_section:
                text = line
        if not text or not text.strip():
            continue
        for match in ISSUE_REF_RE.finditer(text):
            ref_repo = match.group(1) or repo
            num = int(match.group(2))
            if ref_repo == repo and num != self_num and num not in refs:
                refs.append(num)
    return refs


def _expand_braces(path, limit=64):
    if "{" not in path:
        return [path]
    out = [path]
    while True:
        nxt, changed = [], False
        for item in out:
            m = re.search(r"\{([^{},]+(?:,[^{},]+)+)\}", item)
            if not m:
                nxt.append(item)
                continue
            changed = True
            pre, suf = item[:m.start()], item[m.end():]
            for opt in m.group(1).split(","):
                nxt.append(pre + opt.strip() + suf)
                if len(nxt) > limit:
                    return [path]
        out = nxt
        if not changed:
            return out


def _parse_allowed_paths(issue, fw=None):
    if fw is not None and hasattr(fw, "issue_scan_allowed_paths"):
        return fw.issue_scan_allowed_paths(issue)
    stripped = re.sub(r"^```.*?^```", "", issue.get("body") or "", flags=re.M | re.S)
    paths, inside = [], False
    for line in stripped.splitlines():
        start = ALLOWED_START_RE.match(line)
        if start:
            inside, line = True, start.group(1) or ""
        elif ALLOWED_STOP_RE.match(line):
            inside = False
        if not inside:
            continue
        cleaned = re.sub(r"\(\s*via\b[^)]*\)", "", line, flags=re.I)
        for tok in cleaned.split():
            raw = tok.lstrip("-*([`\"'").rstrip(".,;:)]`\"'")
            if not raw or raw == "N/A":
                continue
            for expanded in _expand_braces(raw):
                if expanded != "N/A" and re.search(r"/|\.[A-Za-z0-9]+$", expanded) and expanded not in paths:
                    paths.append(expanded)
    return paths


def _is_shared_overlap_path(path):
    norm = path.lstrip("./")
    return norm == "changelog.d" or norm.startswith("changelog.d/") or norm.startswith("locales/") or "/locales/" in norm


def _paths_overlap(paths_a, paths_b, fw=None, config=None):
    if fw is not None and hasattr(fw, "_paths_overlap_ignoring_shared"):
        return bool(fw._paths_overlap_ignoring_shared(paths_a, paths_b, config))
    def norm(p):
        n = p.lstrip("./")
        return re.sub(r"/\*+$", "/", n) if re.search(r"/\*+$", n) else n
    clean_a = [norm(p) for p in paths_a if p and not _is_shared_overlap_path(p)]
    clean_b = [norm(p) for p in paths_b if p and not _is_shared_overlap_path(p)]
    for pa in clean_a:
        for pb in clean_b:
            if pa == pb or (pa.endswith("/") and pb.startswith(pa)) or (pb.endswith("/") and pa.startswith(pb)):
                return True
    return False


def _detect_repo_p0_starvation(repo, opened_issues, open_prs, now, fw=None, config=None):
    dependents = {}
    for row in opened_issues:
        num = row.get("number")
        if not isinstance(num, int):
            continue
        for ref in _parse_blocked_by_numbers(row, repo, fw=fw):
            dependents.setdefault(ref, set()).add(num)

    claimed = [row for row in opened_issues if CLAIM_LABEL in _label_names(row)]
    hits = []
    for row in opened_issues:
        labels = _label_names(row)
        if not _is_p0_labels(labels) or CLAIM_LABEL in labels:
            continue
        num = row.get("number")
        if not isinstance(num, int):
            continue
        dep_count = len(dependents.get(num, ()))
        if dep_count < 1:
            continue
        wait_ts = parse_time(row.get("readyAt") or row.get("createdAt"))
        if wait_ts is None:
            continue
        wait_minutes = (now - wait_ts).total_seconds() / 60.0
        if wait_minutes <= P0_STARVATION_WAIT_MINUTES:
            continue
        mine = _parse_allowed_paths(row, fw=fw)
        if not mine:
            continue

        blocker = None
        for other in claimed:
            other_num = other.get("number")
            if other_num == num:
                continue
            other_deps = len(dependents.get(other_num, ()))
            if other_deps >= dep_count:
                continue
            if _paths_overlap(mine, _parse_allowed_paths(other, fw=fw), fw=fw, config=config):
                blocker = {"label": f"#{other_num}", "dependents": other_deps}
                break
        if blocker is None:
            for pr in open_prs:
                closing_nums = [
                    ref.get("number") for ref in pr.get("closingIssuesReferences") or []
                    if isinstance(ref, dict) and isinstance(ref.get("number"), int)
                ]
                if num in closing_nums:
                    continue
                pr_deps = max((len(dependents.get(n, ())) for n in closing_nums), default=0)
                if pr_deps >= dep_count:
                    continue
                pr_files = [
                    f.get("path") if isinstance(f, dict) else f
                    for f in pr.get("files") or []
                    if (isinstance(f, dict) and f.get("path")) or isinstance(f, str)
                ]
                if _paths_overlap(mine, pr_files, fw=fw, config=config):
                    blocker = {"label": f"PR #{pr.get('number')}", "dependents": pr_deps}
                    break
        if blocker is not None:
            hits.append({
                "repo": repo,
                "number": num,
                "title": row.get("title") or "",
                "url": row.get("url") or "",
                "wait_minutes": round(wait_minutes, 1),
                "dependents": dep_count,
                "blocker": blocker["label"],
                "blocker_dependents": blocker["dependents"],
            })
    return hits


def priority(row):
    names = [label.get("name", "") for label in row.get("labels") or []]
    return min((name for name in names if re.fullmatch(r"P[0-3]", name)), default="no priority")


def read_github(repos, now, config=None, gh_budget=None, window=None, lightweight=False):
    result = GitHub()
    win = WINDOW if window is None else window
    since = now - win
    stamp = since.strftime("%Y-%m-%dT%H:%M:%SZ")
    budget = _gh_budget() if gh_budget is None else gh_budget
    deadline = time.monotonic() + budget
    list_limit = BOTTLENECK_LIST_LIMIT if lightweight else LIST_LIMIT
    sample_limit = BOTTLENECK_SAMPLE_LIMIT if lightweight else STAGE_SAMPLE_LIMIT
    call_timeout = min(6, CALL_TIMEOUT) if lightweight else CALL_TIMEOUT
    issue_fields = "number,title,url,createdAt,labels,body,assignees"
    issues, pulls = {}, []
    open_candidates = []
    closed_unmerged_candidates = []
    merged_by_repo = {}
    p0_issue_urls_by_repo = {}
    p0_issue_nums_by_repo = {}
    fw = None if lightweight else _load_fleet_watch()
    state_labels = getattr(fw, "WORKFLOW_STATE_LABELS", WORKFLOW_STATE_LABELS) if fw is not None else WORKFLOW_STATE_LABELS

    def fetch_repo_lists(repo):
        if lightweight:
            def run_list(args, lim):
                return gh_list(args, deadline, budget, limit=lim, call_timeout=call_timeout)
            with ThreadPoolExecutor(max_workers=5) as pool:
                f_open_iss = pool.submit(
                    run_list, ["issue", "list", "--repo", repo, "--state", "open", "--json", issue_fields], list_limit,
                )
                f_closed_p0 = pool.submit(
                    run_list,
                    ["issue", "list", "--repo", repo, "--state", "closed", "--label", "P0",
                     "--json", "number,title,url,createdAt,labels"],
                    BOTTLENECK_CLOSED_P0_LIMIT,
                )
                f_merged = pool.submit(
                    run_list,
                    ["pr", "list", "--repo", repo, "--state", "merged", "--search", f"merged:>={stamp}",
                     "--json", "number,title,url,createdAt,mergedAt,labels,closingIssuesReferences"],
                    list_limit,
                )
                f_open_pr = pool.submit(
                    run_list,
                    ["pr", "list", "--repo", repo, "--state", "open", "--json",
                     "number,title,url,headRefName,headRefOid,mergeable,createdAt,isDraft,body,files,labels,closingIssuesReferences"],
                    list_limit,
                )
                f_closed_pr = pool.submit(
                    run_list,
                    ["pr", "list", "--repo", repo, "--state", "closed", "--search", f"is:unmerged closed:>={stamp}",
                     "--json", "number,title,url,createdAt,closedAt,mergedAt,labels,closingIssuesReferences"],
                    min(list_limit, 50),
                )
                opened = f_open_iss.result()
                merged = f_merged.result()
                try:
                    closed = f_closed_p0.result()
                    closed_p0_err = None
                except RuntimeError as exc:
                    closed = []
                    closed_p0_err = exc
                try:
                    prs = f_open_pr.result()
                    prs_err = None
                except RuntimeError as exc:
                    prs = None
                    prs_err = exc
                try:
                    closed_prs = f_closed_pr.result()
                    closed_prs_err = None
                except RuntimeError as exc:
                    closed_prs = []
                    closed_prs_err = exc
            return repo, opened, closed, closed_p0_err, merged, prs, prs_err, closed_prs, closed_prs_err

        opened = gh_list(
            ["issue", "list", "--repo", repo, "--state", "open", "--json", issue_fields],
            deadline, budget, limit=list_limit, call_timeout=call_timeout,
        )
        closed = gh_list(
            ["issue", "list", "--repo", repo, "--state", "closed", "--search", f"closed:>={stamp}",
             "--json", issue_fields],
            deadline, budget, limit=list_limit, call_timeout=call_timeout,
        )
        merged = gh_list(
            ["pr", "list", "--repo", repo, "--state", "merged", "--search", f"merged:>={stamp}",
             "--json", "number,title,url,createdAt,mergedAt,labels,closingIssuesReferences"],
            deadline, budget, limit=list_limit, call_timeout=call_timeout,
        )
        try:
            prs = gh_list(
                ["pr", "list", "--repo", repo, "--state", "open", "--json",
                 "number,title,url,headRefName,headRefOid,mergeable,createdAt,isDraft,body,files,labels,closingIssuesReferences"],
                deadline, budget, limit=list_limit, call_timeout=call_timeout,
            )
            prs_err = None
        except RuntimeError as exc:
            prs = None
            prs_err = exc
        try:
            closed_prs = gh_list(
                ["pr", "list", "--repo", repo, "--state", "closed", "--search", f"is:unmerged closed:>={stamp}",
                 "--json", "number,title,url,createdAt,closedAt,mergedAt,labels,closingIssuesReferences"],
                deadline, budget, limit=min(list_limit, 50), call_timeout=call_timeout,
            )
            closed_prs_err = None
        except RuntimeError as exc:
            closed_prs = []
            closed_prs_err = exc
        return repo, opened, closed, None, merged, prs, prs_err, closed_prs, closed_prs_err

    repo_payloads = []
    if lightweight and len(repos) > 1:
        with ThreadPoolExecutor(max_workers=min(4, len(repos))) as pool:
            futs = [pool.submit(fetch_repo_lists, repo) for repo in repos]
            for repo, fut in zip(repos, futs):
                try:
                    repo_payloads.append(fut.result())
                except RuntimeError as exc:
                    result.notes.append(f"gh: {repo} was not read ({exc}).")
    else:
        for repo in repos:
            try:
                repo_payloads.append(fetch_repo_lists(repo))
            except RuntimeError as exc:
                result.notes.append(f"gh: {repo} was not read ({exc}).")

    for repo, opened, closed, closed_p0_err, merged, prs, prs_err, closed_prs, closed_prs_err in repo_payloads:
        result.read += 1
        if closed_p0_err is not None:
            result.notes.append(f"gh: closed P0 issues in {repo} were not read ({closed_p0_err}).")
        if closed_prs_err is not None:
            result.notes.append(f"gh: closed unmerged PRs in {repo} were not read ({closed_prs_err}).")
        p0_urls = {row["url"] for row in opened + closed if row.get("url") and _is_p0_labels(_label_names(row))}
        p0_nums = {row["number"] for row in opened + closed if isinstance(row.get("number"), int) and _is_p0_labels(_label_names(row))}
        p0_issue_urls_by_repo[repo] = p0_urls
        p0_issue_nums_by_repo[repo] = p0_nums

        repo_prs = []
        if prs_err is not None or prs is None:
            result.notes.append(f"gh: open PRs in {repo} were not read for conflicts or overlap-adjusted supply ({prs_err}).")
        else:
            repo_prs = prs
            result.conflicts_read += 1
            result.conflicts += [{**row, "repo": repo} for row in prs if row.get("mergeable") == "CONFLICTING"]
            for row in prs:
                if row.get("isDraft"):
                    continue
                created = parse_time(row.get("createdAt"))
                age_minutes = (now - created).total_seconds() / 60.0 if created is not None else None
                is_p0 = _is_p0_pr(row, p0_urls, p0_nums)
                if age_minutes is not None and age_minutes > 60.0:
                    result.open_prs_over_60m.append({**row, "repo": repo, "age_minutes": age_minutes})
                if lightweight or is_p0:
                    open_candidates.append({**row, "repo": repo, "_age_minutes": age_minutes, "_is_p0": is_p0})
                elif row.get("mergeable") != "CONFLICTING":
                    if age_minutes is not None and age_minutes <= AWAITING_CLOSE_MINUTES:
                        result.awaiting_close_checked += 1
                    else:
                        open_candidates.append({**row, "repo": repo, "_age_minutes": age_minutes, "_is_p0": False})

        for row in closed_prs:
            if row.get("mergedAt"):
                continue
            closed_at = parse_time(row.get("closedAt"))
            if closed_at is not None and closed_at < since:
                continue
            is_p0 = _is_p0_pr(row, p0_urls, p0_nums)
            closed_unmerged_candidates.append({**row, "repo": repo, "_is_p0": is_p0})

        result.p0_overlap_starvations.extend(
            _detect_repo_p0_starvation(repo, opened, repo_prs, now, fw=fw, config=config)
        )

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
        if not lightweight and LIST_LIMIT in (len(opened), len(closed), len(merged)):
            result.notes.append(f"gh: {repo} hit the {LIST_LIMIT} row limit, so its counts may be low.")
        for row in opened + closed:
            if is_self_regression(row["title"]):
                issues[row["url"]] = {**row, "repo": repo}
        result.backlog += [issues[row["url"]] for row in opened if row["url"] in issues]
        repo_merged = [{**row, "repo": repo} for row in merged]
        pulls += repo_merged
        merged_by_repo[repo] = repo_merged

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
    # Keep all P0 PRs ahead of any sample_limit cap so P0 PRs are never dropped.
    epoch_min = dt.datetime.min.replace(tzinfo=dt.timezone.utc)
    per_repo_samples = []
    for repo in repos:
        in_win = [row for row in merged_by_repo.get(repo, []) if in_window(row.get("mergedAt"))]
        in_win.sort(key=lambda row: parse_time(row.get("mergedAt")) or epoch_min, reverse=True)
        if in_win:
            p0_urls = p0_issue_urls_by_repo.get(repo)
            p0_nums = p0_issue_nums_by_repo.get(repo)
            p0_merged = [row for row in in_win if _is_p0_pr(row, p0_urls, p0_nums)]
            non_p0_merged = [row for row in in_win if not _is_p0_pr(row, p0_urls, p0_nums)]
            per_repo_samples.append(p0_merged + non_p0_merged[:max(0, sample_limit - len(p0_merged))])
    merged_candidates = []
    max_bucket = max((len(bucket) for bucket in per_repo_samples), default=0)
    for idx in range(max_bucket):
        for bucket in per_repo_samples:
            if idx < len(bucket):
                merged_candidates.append(bucket[idx])
    open_candidates.sort(
        key=lambda row: (
            not row.get("_is_p0", False),
            -(row["_age_minutes"] if row["_age_minutes"] is not None else -1.0),
        )
    )
    if lightweight:
        p0_open = [row for row in open_candidates if row.get("_is_p0")]
        non_p0_open = [row for row in open_candidates if not row.get("_is_p0")]
        open_candidates = p0_open + non_p0_open[:max(0, sample_limit - len(p0_open))]
        p0_closed = [row for row in closed_unmerged_candidates if row.get("_is_p0")]
        non_p0_closed = [row for row in closed_unmerged_candidates if not row.get("_is_p0")]
        closed_unmerged_candidates = p0_closed + non_p0_closed[:max(0, sample_limit - len(p0_closed))]

    def record_p0_comment_findings(row, comments, is_merged=False, is_open=False):
        stats = _analyze_pr_p0_comments(comments)
        repo_name = row["repo"]
        is_p0 = row.get("_is_p0") if "_is_p0" in row else _is_p0_pr(
            row, p0_issue_urls_by_repo.get(repo_name), p0_issue_nums_by_repo.get(repo_name),
        )
        if is_p0:
            created = parse_time(row.get("createdAt"))
            end_ts = parse_time(row.get("mergedAt")) if is_merged else (now if is_open else None)
            elapsed_m = ((end_ts - created).total_seconds() / 60.0) if (created and end_ts and end_ts >= created) else None
            if (elapsed_m is not None and elapsed_m > P0_CYCLE_TIME_LIMIT_MINUTES) or stats["review_fails"] > P0_REWORK_LIMIT:
                result.p0_cycle_time_breaches.append({
                    **row,
                    "elapsed_minutes": round(elapsed_m, 1) if elapsed_m is not None else None,
                    "review_fails": stats["review_fails"],
                    "state": "merged" if is_merged else "open",
                })
        if stats["allowed_files_test_bounce"]:
            result.allowed_files_test_bounces.append(row)
        if stats["mechanical_redesign_kill"]:
            result.mechanical_redesign_kills.append(row)
        for sha, count in stats["dup_checks_shas"]:
            result.duplicate_head_checks.append({**row, "sha": sha[:12], "count": count})

    comment_error = ""
    budget_hit = False
    if lightweight:
        all_comment_jobs = (
            [("merged", row) for row in merged_candidates]
            + [("open", row) for row in open_candidates]
            + [("closed", row) for row in closed_unmerged_candidates]
        )
        if all_comment_jobs:
            def fetch_one_comment(kind, row):
                return kind, row, gh_api_comments(row["repo"], row["number"], deadline, budget, call_timeout=call_timeout)
            with ThreadPoolExecutor(max_workers=6) as pool:
                fut_map = {pool.submit(fetch_one_comment, kind, row): (kind, row) for kind, row in all_comment_jobs}
                for fut in as_completed(fut_map):
                    kind, row = fut_map[fut]
                    try:
                        _k, _r, comments = fut.result()
                    except (_BudgetExhausted, RuntimeError) as exc:
                        comment_error = str(exc)
                        if kind == "merged":
                            result.stage_skipped += 1
                        elif kind == "open":
                            result.awaiting_close_skipped += 1
                        else:
                            result.closed_comment_skipped += 1
                        continue
                    if kind == "merged":
                        result.stage_sampled += 1
                        record_p0_comment_findings(row, comments, is_merged=True)
                    elif kind == "open":
                        result.awaiting_close_checked += 1
                        record_p0_comment_findings(row, comments, is_open=True)
                    else:
                        record_p0_comment_findings(row, comments)
    else:
        for idx, row in enumerate(merged_candidates):
            if budget_hit:
                result.stage_skipped += len(merged_candidates) - idx
                break
            try:
                comments = gh_api_comments(row["repo"], row["number"], deadline, budget, call_timeout=call_timeout)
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
            record_p0_comment_findings(row, comments, is_merged=True)

        for idx, row in enumerate(open_candidates):
            if budget_hit:
                result.awaiting_close_skipped += len(open_candidates) - idx
                break
            try:
                comments = gh_api_comments(row["repo"], row["number"], deadline, budget, call_timeout=call_timeout)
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
            record_p0_comment_findings(row, comments, is_open=True)

        for idx, row in enumerate(closed_unmerged_candidates):
            if budget_hit:
                result.closed_comment_skipped += len(closed_unmerged_candidates) - idx
                break
            try:
                comments = gh_api_comments(row["repo"], row["number"], deadline, budget, call_timeout=call_timeout)
            except _BudgetExhausted as exc:
                comment_error = str(exc)
                budget_hit = True
                result.closed_comment_skipped += len(closed_unmerged_candidates) - idx
                break
            except RuntimeError as exc:
                comment_error = str(exc)
                result.closed_comment_skipped += 1
                continue
            record_p0_comment_findings(row, comments)

    result.open_prs_awaiting_close.sort(key=lambda row: -row["idle_minutes"])
    result.p0_cycle_time_breaches.sort(
        key=lambda row: (-(row.get("elapsed_minutes") if row.get("elapsed_minutes") is not None else -1.0), row["repo"], row["number"])
    )
    result.allowed_files_test_bounces.sort(key=lambda row: (row["repo"], row["number"]))
    result.mechanical_redesign_kills.sort(key=lambda row: (row["repo"], row["number"]))
    result.duplicate_head_checks.sort(key=lambda row: (-row["count"], row["repo"], row["number"], row["sha"]))
    total_comment_skipped = result.stage_skipped + result.awaiting_close_skipped + result.closed_comment_skipped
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


def _has_active_ci_latency_breach(audit):
    for check, severity, detail in audit.findings:
        if severity in ("P0", "P1") and (
            (check == "pipeline-sla" and CI_LATENCY_BREACH_RE.search(detail))
            or check == "ci-perf"
        ):
            return True
    return False


def _audit_finding_fp(check, detail):
    low_c = check.strip().lower()
    if low_c == "pipeline-sla":
        m = re.match(r"([a-z0-9_]+)\s*\(", detail.strip())
        if m:
            return f"pipeline-sla:{m.group(1)}"
    elif low_c == "ci-perf":
        m = re.match(r"([a-z0-9_]+)\s+breach\b", detail.strip())
        if m:
            return f"ci-perf:{m.group(1)}"
    elif low_c == "fleet-health":
        return "fleet-health:report" if re.match(r"report (missing|malformed|stale) ", detail.strip()) else "fleet-health:hosts"
    return f"{low_c}:{detail.strip().split(':', 1)[0].split()[0].lower()}" if detail.strip() else low_c


def _p0_detector_bottlenecks(github):
    """Structured (priority_rank, severity, name, evidence, remedy, fp) for the 4 P0/pipeline detectors (#3352)."""
    items = []
    if github.p0_cycle_time_breaches:
        parts = []
        keys = []
        for row in github.p0_cycle_time_breaches[:TOP_BACKLOG]:
            mins = f"{int(round(row['elapsed_minutes']))}m" if row.get("elapsed_minutes") is not None else "n/a"
            parts.append(f"{link(row)} ({mins}, {row['review_fails']} review FAILs)")
            keys.append(f"{row['repo']}#{row['number']}")
        more = (f" (+{len(github.p0_cycle_time_breaches) - TOP_BACKLOG} more)"
                if len(github.p0_cycle_time_breaches) > TOP_BACKLOG else "")
        items.append((
            0, "P0", "p0_cycle_time",
            f"{len(github.p0_cycle_time_breaches)} P0 PR(s) exceeded 30m or >1 review rework: {', '.join(parts)}{more}",
            "fast-track P0 review/checks and cut rework loops so P0 PRs merge <=30m with <=1 FAIL",
            "p0_cycle_time:" + ",".join(sorted(f"{r['repo']}#{r['number']}" for r in github.p0_cycle_time_breaches)),
        ))
    if github.p0_overlap_starvations:
        parts = []
        keys = []
        for row in github.p0_overlap_starvations[:TOP_BACKLOG]:
            parts.append(
                f"{link(row)} ({int(round(row['wait_minutes']))}m wait, {row['dependents']} dep(s), "
                f"behind {row['blocker']} with {row['blocker_dependents']} dep(s))"
            )
            keys.append(f"{row['repo']}#{row['number']}:{row['blocker']}")
        more = (f" (+{len(github.p0_overlap_starvations) - TOP_BACKLOG} more)"
                if len(github.p0_overlap_starvations) > TOP_BACKLOG else "")
        items.append((
            1, "P0", "p0_overlap_downstream_starvation",
            f"{len(github.p0_overlap_starvations)} P0 unblocker(s) waiting >20m behind lower-fanout overlap: {', '.join(parts)}{more}",
            "prioritize high-fanout P0 unblockers ahead of overlapping leaf issues in fleet-watch dispatch",
            "p0_overlap_downstream_starvation:" + ",".join(sorted(
                f"{r['repo']}#{r['number']}:{r['blocker']}" for r in github.p0_overlap_starvations
            )),
        ))
    if github.duplicate_head_checks:
        parts = [f"{link(row)} ({row['count']}x on sha {row['sha']})" for row in github.duplicate_head_checks[:TOP_BACKLOG]]
        more = (f" (+{len(github.duplicate_head_checks) - TOP_BACKLOG} more)"
                if len(github.duplicate_head_checks) > TOP_BACKLOG else "")
        items.append((
            2, "P0", "duplicate_head_checks_per_sha",
            f"{len(github.duplicate_head_checks)} (PR, head_sha) posted >=2 Checks: PASS receipts: {', '.join(parts)}{more}",
            "dedupe head-checks.sh posting per (PR, head_sha) so CI never posts duplicate Checks: PASS comments",
            "duplicate_head_checks_per_sha:" + ",".join(sorted(
                f"{r['repo']}#{r['number']}@{r['sha']}" for r in github.duplicate_head_checks
            )),
        ))
    if github.mechanical_redesign_kills:
        shown = ", ".join(link(row) for row in github.mechanical_redesign_kills[:TOP_BACKLOG])
        more = (f" (+{len(github.mechanical_redesign_kills) - TOP_BACKLOG} more)"
                if len(github.mechanical_redesign_kills) > TOP_BACKLOG else "")
        items.append((
            3, "P0", "mechanical_redesign_kills",
            f"{len(github.mechanical_redesign_kills)} PR(s) killed by mechanical Redesign due: {shown}{more}",
            "fix mechanical review bounce causes instead of burning Redesign due kills on lint/test-file fixes",
            "mechanical_redesign_kills:" + ",".join(sorted(
                f"{r['repo']}#{r['number']}" for r in github.mechanical_redesign_kills
            )),
        ))
    if github.allowed_files_test_bounces:
        shown = ", ".join(link(row) for row in github.allowed_files_test_bounces[:TOP_BACKLOG])
        more = (f" (+{len(github.allowed_files_test_bounces) - TOP_BACKLOG} more)"
                if len(github.allowed_files_test_bounces) > TOP_BACKLOG else "")
        items.append((
            4, "P0", "allowed_files_test_bounces",
            f"{len(github.allowed_files_test_bounces)} PR(s) bounced over test/seed files outside Allowed files: {shown}{more}",
            "include required test and seed files in issue Allowed files briefs before dispatch",
            "allowed_files_test_bounces:" + ",".join(sorted(
                f"{r['repo']}#{r['number']}" for r in github.allowed_files_test_bounces
            )),
        ))
    return items


def bottlenecks(audit, github, repos, worker_startup=None):
    """(name, evidence, remedy) for each bottleneck seen today, in BOTTLENECKS order."""
    texts = [f"{check}: {detail}" for check, _, detail in audit.findings] + audit.warnings
    ci_latency_breaching = _has_active_ci_latency_breach(audit)
    found = []
    for pattern, name, remedy in BOTTLENECKS:
        hits = [text for text in texts if pattern.search(text)]
        if hits:
            evidence = "; ".join(hits)[:300]
            if name == "single_test_file_outlier" and ci_latency_breaching and "ci-perf:single_test_file_outlier" in audit.rate_capped_fps:
                evidence += " (surfaced past rate-cap: CI latency breaching)"
            elif f"pipeline-sla:{name}" in audit.cooldown_suppressed_fps and f"pipeline-sla:{name}" not in audit.open_dedup_fps:
                evidence += " (active breach past 24h cooldown)"
            found.append((name, evidence, remedy))
    for _rank, _sev, name, evidence, remedy, _fp in _p0_detector_bottlenecks(github):
        found.append((name, evidence, remedy))
    # A partial read is only a lower bound, so it never proves the floor was missed.
    if github.read and github.read == len(repos) and github.ready < READY_FLOOR \
            and not any(name == "backlog_floor" for name, _, _ in found):
        remedy = next(remedy for _, name, remedy in BOTTLENECKS if name == "backlog_floor")
        found.append(("backlog_floor", f"{github.ready} open {READY_LABEL} issues, floor {READY_FLOOR}", remedy))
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
    return found


def collect_escalation_bottlenecks(audit, github):
    """Ranked list of actionable P0/pipeline bottlenecks for proactive 2h escalation to Elon.

    Suppresses an audit breach ONLY when an issue is still open (dedup) or the live metric recovered
    (no FINDING). Never suppresses live breaches because a prior SLA issue closed <24h ago (cooldown),
    and surfaces single_test_file_outlier when P0/P1 CI latency is breaching.
    """
    items = list(_p0_detector_bottlenecks(github))
    ci_latency_breaching = _has_active_ci_latency_breach(audit)

    for check, severity, detail in audit.findings:
        fp = _audit_finding_fp(check, detail)
        if fp in audit.open_dedup_fps:
            continue
        if check == "receipt":
            items.append((
                5, "P0", "protected_path_receipt",
                detail[:180],
                "verify owner approval for protected hook/settings/guard path change immediately",
                f"receipt:{detail[:80]}",
            ))
            continue
        for pattern, name, remedy in BOTTLENECKS:
            if name == "backlog_floor":
                continue
            if not pattern.search(f"{check}: {detail}"):
                continue
            eff_sev = severity
            rank = 6 if severity == "P0" else 7
            note = ""
            if name == "single_test_file_outlier":
                if not ci_latency_breaching:
                    break
                eff_sev = "P1"
                rank = 8
                if fp in audit.rate_capped_fps:
                    note = " [past rate-cap]"
            elif fp in audit.cooldown_suppressed_fps:
                note = " [active past cooldown]"
            items.append((rank, eff_sev, name, f"{detail[:160]}{note}", remedy, f"audit:{fp}"))
            break

    dedup_by_fp = {}
    for item in sorted(items, key=lambda row: (row[0], row[2])):
        dedup_by_fp.setdefault(item[5], item)
    return list(dedup_by_fp.values())


def load_alert_state(path):
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
        sent = raw.get("sent") if isinstance(raw, dict) else {}
        return {"sent": sent if isinstance(sent, dict) else {}}
    except (OSError, ValueError):
        return {"sent": {}}


def save_alert_state(path, state, now):
    cutoff = now - dt.timedelta(hours=24)
    pruned = {}
    for fp, ts_raw in (state.get("sent") or {}).items():
        ts = parse_time(ts_raw)
        if ts is not None and ts >= cutoff:
            pruned[fp] = ts_raw
    save(json.dumps({"sent": pruned}, indent=2, sort_keys=True) + "\n", [path])


def format_bottleneck_escalation(items, now, window_hours=BOTTLENECK_WINDOW_HOURS, degraded_notes=None):
    """Compact <=15-line Top-3 Real Bottlenecks alert body for Elon."""
    top = items[:3]
    lines = [f"Top-{len(top)} Real Bottlenecks ({window_hours}h scan, {now.astimezone(dt.timezone.utc):%Y-%m-%d %H:%M} UTC):"]
    for idx, (_rank, sev, name, evidence, remedy, _fp) in enumerate(top, 1):
        clean_ev = " ".join(evidence.replace("\n", " ").split())[:150]
        clean_fix = " ".join(remedy.replace("\n", " ").split())[:110]
        lines.append(f"{idx}. [{sev}] {name}: {clean_ev} | Fix: {clean_fix}")
    if degraded_notes:
        lines.append(f"Degraded: {len(degraded_notes)} gh read issue(s); first: {degraded_notes[0][:120]}")
    lines.append("Action: triage on this turn and escalate owner-action items now.")
    return "\n".join(lines[:15])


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


def capacity_lines(audit, github, repos, worker_startup=None):
    out = [f"Target: {CAPACITY_TARGET} Full capacity needs {READY_LABEL} at {READY_FLOOR} or more.", ""]
    if github.read == 0:
        out.append("Ready work: unknown, gh could not be read.")
    else:
        if github.ready >= READY_FLOOR:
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
    found = bottlenecks(audit, github, repos, worker_startup=worker_startup)
    out += ["", f"Bottlenecks: {len(found)}", ""]
    out += bullets([f"`{name}` {evidence}. Fix: {remedy}." for name, evidence, remedy in found],
                   "None seen." if audit.finished else "None seen, but the audit did not finish.")
    out += ["", "The coordinator dispatches a fix for each bottleneck above every cycle (team.md, Fleet capacity)."]
    return out


def render(audit, github, repos, notes, delivery, now, worker_startup=None):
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
    out += ["", "## Fleet capacity and bottlenecks", "", *capacity_lines(audit, github, repos, worker_startup=worker_startup)]
    out += ["", f"Coordinator notice: {delivery}", ""]
    return "\n".join(out)


def notice(audit, github, repos, notes, path, worker_startup=None):
    reasons = Counter(reason for reason, _ in audit.suppressed)
    held = ", ".join(f"{reason} {count}" for reason, count in reasons.items()) or "none"
    lines = [
        "Brief the owner on today's self-regression work.",
        f"Findings: {finding_count(audit)}.",
        f"Issues auto-filed: {filed_count(filed_lines(audit, github), github, repos)}. "
        f"PRs merged: {github_count(github.merged, github, repos)}.",
        f"Suppressed: {held}.",
        f"Open backlog: {github_count(github.backlog, github, repos)}.",
        f"Fleet bottlenecks: {len(bottlenecks(audit, github, repos, worker_startup=worker_startup))}.",
    ]
    if notes:
        lines.append(f"Degraded: {len(notes)} notes, see the brief.")
    return "\n".join([*lines, f"Full brief: {path}"])


def send_notice(config, body, msg_type="status", subject="Daily self-regression brief", dispatch_id=None):
    """Return (status, sentence). A status message when no dispatch is present, because Orca refuses escalation without a dispatch (#2297)."""
    runs = config.get("runs")
    run = runs[0] if isinstance(runs, list) and runs and isinstance(runs[0], dict) else {}
    run_id = str(run.get("id") or "").strip()
    if run_id.startswith("run:"):
        run_id = run_id[len("run:"):]
    if not run_id:
        return "skipped", "not sent, no active coordinator run is configured."
    effective_type = msg_type
    effective_subject = subject
    if effective_type == "escalation" and not dispatch_id:
        effective_type = "status"
        if not effective_subject.startswith(URGENT_SUBJECT_PREFIX):
            effective_subject = f"{URGENT_SUBJECT_PREFIX} {effective_subject}"
    command = shlex.split(os.environ.get("ORCA_CLI_COMMAND") or "orca") + [
        "orchestration", "send", "--to", f"run:{run_id}", "--run", run_id]
    if run.get("terminal"):  # a scheduled job has no Orca terminal of its own
        command += ["--from", str(run["terminal"])]
    if dispatch_id:
        command += ["--dispatch-id", str(dispatch_id)]
    command += ["--type", effective_type, "--subject", effective_subject, "--body", body, "--json"]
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
    """Lightweight 2h bottleneck scan: reads local state + recent PR metadata (<15s) and sends <=15-line escalation."""
    state_dir = pathlib.Path.home() / ".local/state/agent-team"
    alert_state_path = pathlib.Path(
        args.state_file or os.environ.get("BOTTLENECK_ALERTS_STATE_FILE") or (state_dir / "bottleneck-alerts-state.json")
    )
    cooldown_s = args.cooldown_seconds
    if cooldown_s is None:
        raw_cd = os.environ.get("BOTTLENECK_ALERT_COOLDOWN_S", "").strip()
        cooldown_s = int(raw_cd) if raw_cd.isdigit() else BOTTLENECK_COOLDOWN_SECONDS
    gh_budget = args.gh_budget
    if gh_budget is None:
        raw_b = os.environ.get("SELF_REGRESSION_GH_BUDGET", "").strip()
        try:
            gh_budget = float(raw_b) if raw_b else BOTTLENECK_GH_BUDGET
        except ValueError:
            gh_budget = BOTTLENECK_GH_BUDGET

    audit_text = ""
    if args.audit_file:
        try:
            audit_text = pathlib.Path(args.audit_file).read_text(encoding="utf-8", errors="replace")
        except OSError:
            audit_text = ""
    elif args.read_stdin:
        audit_text = sys.stdin.read()
    audit = parse_audit(audit_text, args.audit_exit)

    notes = []
    config, repos = load_config(notes)
    github = read_github(
        repos,
        now,
        config=config,
        gh_budget=gh_budget,
        window=dt.timedelta(hours=args.window_hours),
        lightweight=True,
    )
    gh_degraded = (github.read < len(repos)) or bool(github.notes)
    if gh_degraded:
        degraded_msgs = github.notes or [f"gh: read {github.read} of {len(repos)} repos."]
        for note in degraded_msgs:
            print(f"self-regression-daily-brief: degraded: {note}", file=sys.stderr)
    items = collect_escalation_bottlenecks(audit, github)
    if not items:
        notice_state = "degraded" if gh_degraded else "clean"
        print(f"mode=bottleneck-check breaches=0 escalated=0 deduped=0 notice={notice_state}")
        return 0

    alert_state = load_alert_state(alert_state_path)
    sent_map = alert_state["sent"]
    fresh = []
    deduped = 0
    for item in items:
        fp = item[5]
        prev_ts = parse_time(sent_map.get(fp)) if fp in sent_map else None
        if prev_ts is not None and 0 <= (now - prev_ts).total_seconds() < cooldown_s:
            deduped += 1
            continue
        fresh.append(item)

    if not fresh:
        notice_state = "degraded" if gh_degraded else "deduped"
        print(f"mode=bottleneck-check breaches={len(items)} escalated=0 deduped={deduped} notice={notice_state}")
        return 0

    top = fresh[:3]
    body = format_bottleneck_escalation(
        top,
        now,
        window_hours=args.window_hours,
        degraded_notes=github.notes if gh_degraded else None,
    )
    status, delivery = send_notice(
        config,
        body,
        msg_type="status",
        subject=f"{URGENT_SUBJECT_PREFIX} Top-3 P0 bottlenecks",
    )
    if status == "failed":
        print(f"self-regression-daily-brief: {delivery}", file=sys.stderr)
    if status == "sent":
        stamp = now.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        for item in top:
            sent_map[item[5]] = stamp
        try:
            save_alert_state(alert_state_path, alert_state, now)
        except OSError as exc:
            print(f"self-regression-daily-brief: cannot save alert state: {exc}", file=sys.stderr)
    print(f"mode=bottleneck-check breaches={len(items)} escalated={len(top) if status == 'sent' else 0} deduped={deduped} notice={status}")
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description="Write the daily self-regression brief from team-audit output on stdin.")
    parser.add_argument("--audit-exit", type=int, default=0, help="exit code of the team-audit.sh run")
    parser.add_argument("--bottleneck-check", action="store_true",
                        help="lightweight 2h P0 bottleneck scan pushing <=15-line Top-3 escalation to Elon")
    parser.add_argument("--window-hours", type=int, default=BOTTLENECK_WINDOW_HOURS,
                        help="lookback hours for --bottleneck-check (default 2)")
    parser.add_argument("--cooldown-seconds", type=int, default=None,
                        help="dedup cooldown window in seconds for --bottleneck-check (default 7200)")
    parser.add_argument("--gh-budget", type=float, default=None,
                        help="GitHub call budget in seconds for --bottleneck-check (default 12)")
    parser.add_argument("--state-file", default=None,
                        help="fingerprint dedup state JSON path for --bottleneck-check")
    parser.add_argument("--audit-file", default=None,
                        help="optional local team-audit output file to inspect during --bottleneck-check")
    parser.add_argument("--read-stdin", action="store_true",
                        help="read team-audit output from stdin during --bottleneck-check")
    args = parser.parse_args(argv)
    now_override = os.environ.get("SELF_REGRESSION_NOW", "").strip()
    now = parse_time(now_override) if now_override else None
    if now is None:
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

    try:
        # Saved before sending, so the path in the notice is always readable.
        save(render(audit, github, repos, notes, "pending.", now, worker_startup=worker_startup), paths)
        status, delivery = send_notice(config, notice(audit, github, repos, notes, latest, worker_startup=worker_startup))
        if status != "sent":
            notes.append(f"orca: {delivery}")
        save(render(audit, github, repos, notes, delivery, now, worker_startup=worker_startup), paths)
    except OSError as exc:
        print(f"self-regression-daily-brief: cannot save the brief: {exc}", file=sys.stderr)
        print("brief=unsaved")
        return 0
    print(f"brief={latest} notice={status}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
