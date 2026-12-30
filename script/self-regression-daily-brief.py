#!/usr/bin/env python3
"""Compile the owner's daily self-regression brief and 2h P0 bottleneck alerts (#2850, #3352).

Daily mode reads the output of ``team-audit.sh --check --auto-file`` on stdin, asks ``gh`` for the last
24 hours in every configured repo, filters waived ``.claude/agents`` role receipts per the 2026-11-28
owner waiver while keeping owner-only hook/protected-path receipts active, and writes the Markdown brief to:
  ~/.local/state/agent-team/self-regression-daily.md
  ~/.local/state/agent-team/self-regression-briefs/YYYY-MM-DD.md
Then it sends a short status notice to the coordinator run named in the fleet-watch config.

Lightweight 2h mode (``--bottleneck-check``) scans configured repos for P0/pipeline bottlenecks in under
15 seconds and sends a compact <=15-line Top-3 urgent status alert directly to Elon's active run
(deduped per finding fingerprint with cooldown; clean runs send nothing; GitHub errors or list
truncation surface ``notice=degraded`` instead of ``notice=clean``).

A failing ``gh``, no active run or an audit that did not finish is written into the brief as a degraded
note. It never reads as a clean day, and the exit code stays 0.
stdout is one line for the automation summary: ``brief=<path> notice=<sent|skipped|failed>`` (or
``breaches=<n> fresh=<n> notice=<sent|clean|deduped|degraded|skipped|failed|dry-run>`` in 2h mode).
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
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
import tempfile
import time
from collections import Counter
from dataclasses import dataclass, field

HERE = pathlib.Path(__file__).resolve().parent
HOME_REPO = "mingster/dotfiles"  # team-audit.sh always audits it and files its issues there
WINDOW = dt.timedelta(hours=24)
CALL_TIMEOUT = 20  # seconds per gh or orca call
GH_BUDGET = 90  # seconds for all gh calls: Orca kills the whole precheck at 600
BOTTLENECK_GH_BUDGET = 12  # seconds for lightweight 2h scan (<15s perf bar)
LIST_LIMIT = 500
OPEN_P0_LIMIT = 200
CLOSED_P0_LIMIT = 100
OPEN_PR_LIMIT = 200
MERGED_PR_LIMIT = 100
CLOSED_PR_LIMIT = 50
TOP_BACKLOG = 5
STAGE_SAMPLE_LIMIT = 20
BOTTLENECK_NON_P0_SAMPLE_LIMIT = 20
BOTTLENECK_CLOSED_NON_P0_LIMIT = 10
BOTTLENECK_ALERT_MAX_LINES = 15
BOTTLENECK_TOP_N = 3
BOTTLENECK_COOLDOWN_SECONDS = 4 * 3600  # 4h cooldown > 2h cadence to prevent tick-by-tick repeats
BOTTLENECK_STATE_RETENTION_SECONDS = 7 * 86400
WORKER_STARTUP_SLOW_S = 90
WORKER_STARTUP_MIN_SAMPLES = 5
MERGE_TAIL_SLOW_MINUTES = 5.0
MERGE_TAIL_MIN_SAMPLES = 3
VERDICT_BOUNCE_RATE = 0.30
AWAITING_CLOSE_MINUTES = 10.0
P0_CYCLE_TIME_MAX_MINUTES = 30.0
P0_REWORK_MAX_ROUNDS = 1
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

ALLOWED_FILES_BOUNCE_RE = re.compile(r"\ballowed[\s_-]+files\b|\boutside\s+allowed\b|\bnot\s+in\s+allowed\b", re.I)
TEST_SEED_FILE_RE = re.compile(r"\b(?:tests?|specs?|seeds?|seeders?|fixtures?)\b|\.test\.|\btest_[a-z0-9_]+|\b__tests__\b", re.I)
PASS_HEADER_RE = re.compile(r"^(?:Review|Verdict|Checks|PR body gate):\s*PASS(?:\+NOTES)?\b", re.I)
FAILURE_BOUNCE_RE = re.compile(
    r"^(?:Review|Verdict|Checks|PR body gate):\s*FAIL\b|\b(?:SHIP REFUSED|outside\s+allowed\s+files|not\s+in\s+allowed\s+files|bounced?)\b",
    re.I,
)
REDESIGN_DUE_RE = re.compile(r"^Redesign due:", re.M)
MECHANICAL_RE = re.compile(r"\bclass:\s*mechanical\b|\bmechanical\b", re.I)
NON_MECHANICAL_CLASS_RE = re.compile(r"\bclass:\s*(?:design|lazy-test|repeat)\b", re.I)

BLOCKED_BY_LINE_RE = re.compile(r"^\s*(?:[-*]\s+)?blocked by\b(?![:\s]+red gate\b):?(.*)$", re.I)
BLOCKED_BY_HEADING_RE = re.compile(r"^#{1,6}\s*blocked by\b:?(.*)$", re.I)
ALLOWED_FILES_HEADING_RE = re.compile(r"^#{1,6}\s*allowed\s+files\b", re.I)
ANY_HEADING_RE = re.compile(r"^#{1,6}\s")
ISSUE_REF_RE = re.compile(r"(?:([\w.-]+/[\w.-]+))?#(\d+)\b")
CLOSING_ISSUE_REF_RE = re.compile(r"\b(?:closes?|fix(?:es|ed)?|resolves?)\s+(?:([\w.-]+/[\w.-]+))?#(\d+)\b", re.I)
RECEIPT_COMMIT_RE = re.compile(r"(?:^|:\s*)(?P<repo>/[^\s:]+):\s+(?P<sha>[0-9a-f]{7,40})\s+touches\b", re.I)

# 2026-11-28 owner waiver: role files, model-routing.md and docs/agents/ merge on passing Verdict;
# genuine owner-only paths (hooks, settings, owner-approve, protected-paths, guard.sh, *.rules, intents)
# MUST NEVER be waived.
OWNER_ONLY_RECEIPT_PATH_RE = re.compile(
    r"(?:^|[/\s`\"'(])(?:"
    r"(?:templates/agent-team/)?\.claude/hooks(?:/|\b)|"
    r"(?:templates/agent-team/)?\.claude/settings\.json\b|"
    r"bin/owner-approve\.sh\b|"
    r"script/lib/protected-paths\.sh\b|"
    r"script/agent-hooks/guard\.sh\b|"
    r"docs/intent(?:/|\b)|"
    r"[^\s`\"'()]+\.rules\b"
    r")"
)
WAIVED_ROLE_RECEIPT_PATH_RE = re.compile(
    r"(?:^|[/\s`\"'(])(?:templates/agent-team/)?(?:"
    r"\.claude/agents(?:/|\b)|"
    r"docs/agents(?:/|\b)|"
    r"\.claude/model-routing\.md\b"
    r")"
)
CI_LATENCY_BREACH_RE = re.compile(r"\b(?:checks_latency|ci_churn|shellcheck|ci_latency)\b", re.I)
HOLD_LABELS = frozenset((
    "blocked",
    "owner",
    "deferred",
    "tracking",
    "needs-triage",
    "needs-elon",
    "needs-redesign",
    "ready-for-human",
    "status:\u7b49\u4f60\u6c7a\u5b9a",
))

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


@dataclass
class WorkerStartup:
    durations: list = field(default_factory=list)
    status: str = "ok"  # ok, missing, unreadable, empty
    error: str = ""


@dataclass
class BottleneckAlert:
    name: str
    fingerprint: str
    priority: int
    summary: str
    fix: str
    rank_key: tuple = ()
    cooldown_override: int | None = None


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
    truncated: bool = False
    truncation_reasons: list = field(default_factory=list)
    p0_cycle_breaches: list = field(default_factory=list)
    allowed_files_test_bounces: list = field(default_factory=list)
    mechanical_redesign_kills: list = field(default_factory=list)
    duplicate_head_checks: list = field(default_factory=list)
    p0_starvation: list = field(default_factory=list)


def _commit_touched_files(repo_path, sha):
    """Return list of paths changed by <sha> in local git repo <repo_path>, or None on git error."""
    try:
        proc = subprocess.run(
            ["git", "-C", repo_path, "diff-tree", "--no-commit-id", "--name-only", "-r", "--root", sha],
            capture_output=True, text=True, timeout=5, check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    return [line.strip() for line in proc.stdout.splitlines() if line.strip()]


def _receipt_waiver_decision(check, detail):
    """Return (waived: bool, owner_only_paths: list[str]).

    For real local repos, inspects git diff-tree so a commit touching BOTH .claude/agents and an
    owner-only path (hooks, settings, owner-approve, protected-paths, guard.sh, *.rules, intents)
    is NEVER waived even though team-audit.sh only names the role path. Fails closed on git errors.
    """
    if (check or "").strip().lower() != "receipt":
        return False, []
    text = detail or ""
    if OWNER_ONLY_RECEIPT_PATH_RE.search(text):
        return False, []
    if not WAIVED_ROLE_RECEIPT_PATH_RE.search(text):
        return False, []
    match = RECEIPT_COMMIT_RE.search(text)
    if match:
        repo_path, sha = match.group("repo"), match.group("sha")
        if os.path.isdir(repo_path):
            touched = _commit_touched_files(repo_path, sha)
            if touched is None:
                return False, []
            owner_hits = [p for p in touched if OWNER_ONLY_RECEIPT_PATH_RE.search(p)]
            if owner_hits:
                return False, owner_hits
    return True, []


def is_waived_role_receipt(check, detail):
    """True when a receipt finding names only waived role/agent-guide paths (owner decision 2026-11-28)."""
    waived, _owner_hits = _receipt_waiver_decision(check, detail)
    return waived


def parse_audit(text, exit_code):
    audit = Audit(exit_code)
    for line in text.splitlines():
        if line.startswith("## Auto-file summary"):
            audit.finished = exit_code == 0
        elif line.startswith("FINDING "):
            check, _, detail = line[len("FINDING "):].partition(":")
            chk, det = check.strip(), detail.strip()
            waived, owner_hits = _receipt_waiver_decision(chk, det)
            if waived:
                audit.waived_receipts += 1
                continue
            if owner_hits:
                det = f"{det} [owner-only: {', '.join(owner_hits[:3])}]"
            severity = SEVERITY_RE.search(det)
            # team-audit.sh pick_severity: a finding that names no severity is P1.
            audit.findings.append((chk, severity.group(1) if severity else "P1", det))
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
                if reason == "digest_only" and rest.lower().startswith("receipt ") and is_waived_role_receipt("receipt", rest):
                    continue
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


def _gh_budget(default=GH_BUDGET):
    raw = os.environ.get("SELF_REGRESSION_GH_BUDGET", "").strip()
    if raw:
        try:
            value = float(raw)
            if value >= 0:
                return value
        except ValueError:
            pass
    return default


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


def gh_api_issue_events(repo, number, deadline, budget=GH_BUDGET):
    timeout = min(CALL_TIMEOUT, deadline - time.monotonic())
    if timeout <= 0:
        raise _BudgetExhausted(f"skipped, the {budget:g}s limit for gh was used up")
    try:
        proc = subprocess.run(
            ["gh", "api", f"repos/{repo}/issues/{number}/events?per_page=100"],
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


def _ready_at_from_events(events):
    """Return the newest timestamp when `ready-for-agent` was applied in issue events, or None."""
    ready_times = []
    for ev in events or []:
        if not isinstance(ev, dict) or ev.get("event") != "labeled":
            continue
        lbl = ev.get("label")
        name = lbl.get("name") if isinstance(lbl, dict) else ""
        if name == READY_LABEL:
            ts = parse_time(ev.get("created_at") or ev.get("createdAt"))
            if ts is not None:
                ready_times.append(ts)
    return max(ready_times) if ready_times else None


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


def has_p0_label(row):
    for label in row.get("labels") or []:
        name = label.get("name", "") if isinstance(label, dict) else str(label)
        if name.strip().lower() == "p0":
            return True
    return False


def extract_blocked_by_numbers(body, self_number=None, repo=None):
    """Issue numbers this issue body declares itself blocked by (ignoring `Blocked by red gate #n` and other repos)."""
    if not body:
        return []
    found = []
    seen = set()
    in_section = False
    for raw in body.splitlines():
        trimmed = raw.strip()
        text = ""
        if ANY_HEADING_RE.match(trimmed):
            m = BLOCKED_BY_HEADING_RE.match(trimmed)
            in_section = m is not None
            if m:
                text = m.group(1) or ""
        else:
            m = BLOCKED_BY_LINE_RE.match(raw)
            if m:
                text = m.group(1) or ""
            elif in_section:
                text = raw
        if not text.strip():
            continue
        for match in ISSUE_REF_RE.finditer(text):
            ref_repo = match.group(1)
            if ref_repo and (not repo or ref_repo.lower() != repo.lower()):
                continue
            num = int(match.group(2))
            if num > 0 and num != self_number and num not in seen:
                seen.add(num)
                found.append(num)
    return found


def extract_closing_issue_numbers(row, repo=None):
    """Issue numbers in `repo` closed/fixed/resolved by a PR, from closingIssuesReferences and PR body."""
    found = []
    seen = set()
    for ref in row.get("closingIssuesReferences") or []:
        if not isinstance(ref, dict):
            continue
        url = str(ref.get("url") or "")
        if url and repo:
            m_repo = re.search(r"github\.com/([^/]+/[^/]+)/issues/(\d+)\b", url)
            if m_repo and m_repo.group(1).lower() != repo.lower():
                continue
        num = ref.get("number")
        if num is None and url:
            m = re.search(r"/issues/(\d+)\b", url)
            if m:
                num = int(m.group(1))
        if isinstance(num, int) and num > 0 and num not in seen:
            seen.add(num)
            found.append(num)
    for match in CLOSING_ISSUE_REF_RE.finditer(row.get("body") or ""):
        ref_repo = match.group(1)
        if ref_repo and (not repo or ref_repo.lower() != repo.lower()):
            continue
        num = int(match.group(2))
        if num > 0 and num not in seen:
            seen.add(num)
            found.append(num)
    return found


def extract_allowed_files(body):
    """Normalized non-exempt paths under `## Allowed files`."""
    if not body:
        return []
    paths = []
    in_section = False
    for raw in body.splitlines():
        trimmed = raw.strip()
        if ANY_HEADING_RE.match(trimmed):
            in_section = bool(ALLOWED_FILES_HEADING_RE.match(trimmed))
            continue
        if not in_section:
            continue
        m = re.match(r"^[-*]\s+(.+)$", trimmed)
        if not m:
            continue
        token = m.group(1).split(" (", 1)[0].strip().strip("`").lstrip("./")
        if not token or token.startswith("changelog.d/") or token in ("changelog.d", "CHANGELOG.md"):
            continue
        paths.append(token)
    return paths


def paths_overlap(paths_a, paths_b):
    """True when two non-empty normalized path lists share a file or directory prefix."""
    if not paths_a or not paths_b:
        return False
    for raw_a in paths_a:
        na = raw_a.rstrip("/")
        if not na:
            continue
        for raw_b in paths_b:
            nb = raw_b.rstrip("/")
            if not nb:
                continue
            if na == nb or na.startswith(nb + "/") or nb.startswith(na + "/"):
                return True
    return False


def _analyze_pr_bottleneck_comments(comments):
    """Extract rework rounds, allowed-files test bounces, mechanical redesign kills, and duplicate Checks: PASS."""
    review_fail_rounds = 0
    allowed_files_bounce_detail = ""
    saw_redesign_due = False
    saw_mechanical_or_bounce = False
    redesign_detail = ""
    checks_pass_by_sha = Counter()
    for _ts, first_line, body, comment_head in _sorted_comments(comments):
        if REVIEW_FAIL_RE.match(first_line):
            review_fail_rounds += 1
        if CHECKS_PASS_RE.match(first_line) and comment_head:
            checks_pass_by_sha[comment_head.lower()] += 1
        if (not PASS_HEADER_RE.match(first_line)
                and FAILURE_BOUNCE_RE.search(body)
                and ALLOWED_FILES_BOUNCE_RE.search(body)
                and TEST_SEED_FILE_RE.search(body)):
            saw_mechanical_or_bounce = True
            if not allowed_files_bounce_detail:
                allowed_files_bounce_detail = first_line[:120] or "bounced over Allowed files on test/seed file"
        if MECHANICAL_RE.search(body):
            saw_mechanical_or_bounce = True
        if REDESIGN_DUE_RE.search(body) and (
            MECHANICAL_RE.search(body) or (not NON_MECHANICAL_CLASS_RE.search(body) and saw_mechanical_or_bounce)
        ):
            saw_redesign_due = True
            if not redesign_detail:
                redesign_detail = first_line[:120] or "Redesign due"
    duplicates = sorted(
        ((sha, count) for sha, count in checks_pass_by_sha.items() if count >= 2),
        key=lambda item: (-item[1], item[0]),
    )
    return {
        "review_fail_rounds": review_fail_rounds,
        "allowed_files_bounce": allowed_files_bounce_detail,
        "mechanical_redesign_kill": (redesign_detail if saw_redesign_due else ""),
        "duplicate_checks": duplicates,
    }


def _detect_p0_overlap_starvation(repo, open_issues, open_prs, now, ready_at_lookup=None, notes=None):
    """Detect open ready P0 unblockers (>=1 open Blocked by: dependent) waiting >20m behind overlapping active work."""
    dependents = {}
    issues_by_num = {}
    for row in open_issues:
        num = row.get("number")
        if isinstance(num, int):
            issues_by_num[num] = row
        for blocker_num in extract_blocked_by_numbers(row.get("body") or "", self_number=num, repo=repo):
            dependents.setdefault(blocker_num, set()).add(num)

    def dep_count(num):
        return len(dependents.get(num, ()))

    open_pr_closed_issues = set()
    active_blockers = []
    for pr in open_prs:
        if pr.get("isDraft"):
            continue
        linked = extract_closing_issue_numbers(pr, repo=repo)
        open_pr_closed_issues.update(linked)
        pr_files = []
        for entry in pr.get("files") or []:
            path = entry.get("path", "") if isinstance(entry, dict) else str(entry)
            path = path.strip().lstrip("./")
            if path and not path.startswith("changelog.d/") and path != "CHANGELOG.md":
                pr_files.append(path)
        if not pr_files:
            for iss_num in linked:
                iss = issues_by_num.get(iss_num)
                if iss:
                    pr_files.extend(extract_allowed_files(iss.get("body") or ""))
        if not pr_files:
            continue
        pr_deps = max((dep_count(n) for n in linked), default=0)
        label = f"PR #{pr.get('number')}"
        active_blockers.append((pr_files, pr_deps, set(linked), label))

    for row in open_issues:
        num = row.get("number")
        labels = {lbl.get("name") for lbl in row.get("labels") or [] if isinstance(lbl, dict) and lbl.get("name")}
        is_claimed = CLAIM_LABEL in labels or bool(row.get("assignees"))
        if not is_claimed:
            continue
        files = extract_allowed_files(row.get("body") or "")
        if not files:
            continue
        active_blockers.append((files, dep_count(num), {num}, f"#{num}"))

    starved = []
    for row in open_issues:
        num = row.get("number")
        if not isinstance(num, int) or not has_p0_label(row):
            continue
        labels = {lbl.get("name") for lbl in row.get("labels") or [] if isinstance(lbl, dict) and lbl.get("name")}
        if READY_LABEL not in labels:
            continue
        if CLAIM_LABEL in labels or row.get("assignees") or (labels & HOLD_LABELS):
            continue
        if num in open_pr_closed_issues:
            continue
        deps = sorted(d for d in dependents.get(num, ()) if isinstance(d, int))
        if not deps:
            continue
        created_ts = parse_time(row.get("createdAt"))
        if created_ts is not None and (now - created_ts).total_seconds() / 60.0 <= P0_STARVATION_WAIT_MINUTES:
            continue
        p0_files = extract_allowed_files(row.get("body") or "")
        if not p0_files:
            continue
        blocking_labels = []
        for b_files, b_deps, b_nums, b_label in active_blockers:
            if num in b_nums:
                continue
            if b_deps < len(deps) and paths_overlap(p0_files, b_files):
                blocking_labels.append(f"{b_label} ({b_deps} deps)")
        if not blocking_labels:
            continue
        wait_since = parse_time(row.get("readyAt"))
        if wait_since is None and ready_at_lookup is not None:
            try:
                wait_since = ready_at_lookup(repo, num)
            except (_BudgetExhausted, RuntimeError) as exc:
                if notes is not None:
                    notes.append(f"gh: issue events for {repo}#{num} were not read ({exc}).")
                wait_since = parse_time(row.get("updatedAt")) or created_ts
        if wait_since is None:
            wait_since = created_ts
        if wait_since is None:
            continue
        wait_minutes = (now - wait_since).total_seconds() / 60.0
        if wait_minutes <= P0_STARVATION_WAIT_MINUTES:
            continue
        starved.append({
            "repo": repo,
            "number": num,
            "title": row.get("title") or "",
            "url": row.get("url") or f"https://github.com/{repo}/issues/{num}",
            "wait_minutes": wait_minutes,
            "dependents": deps,
            "blocked_by_work": ", ".join(blocking_labels[:3]),
        })
    starved.sort(key=lambda item: (-len(item["dependents"]), -item["wait_minutes"], item["number"]))
    return starved


def _is_p0_pr(row, p0_issue_numbers, repo=None):
    if has_p0_label(row):
        return True
    for num in extract_closing_issue_numbers(row, repo=repo):
        if num in p0_issue_numbers:
            return True
    return False


def read_github(repos, now, config=None, gh_budget=None, lightweight=False):
    result = GitHub()
    since = now - WINDOW
    stamp = since.strftime("%Y-%m-%dT%H:%M:%SZ")
    default_budget = BOTTLENECK_GH_BUDGET if lightweight else GH_BUDGET
    budget = _gh_budget(default_budget) if gh_budget is None else gh_budget
    deadline = time.monotonic() + budget
    issue_fields = "number,title,url,createdAt,labels,body,assignees"
    open_pr_fields = "number,title,url,headRefName,headRefOid,mergeable,createdAt,isDraft,body,labels,files,closingIssuesReferences"
    merged_pr_fields = "number,title,url,createdAt,mergedAt,body,labels,closingIssuesReferences"
    closed_pr_fields = "number,title,url,createdAt,closedAt,body,labels,closingIssuesReferences"
    issues, pulls = {}, []
    open_candidates = []
    merged_by_repo = {}
    closed_unmerged_by_repo = {}
    p0_pr_records = {}  # (repo, number) -> dict

    def record_truncation(rows, limit, label):
        if len(rows) >= limit:
            result.truncated = True
            msg = f"gh: {label} hit the {limit} row limit, so results may be incomplete."
            result.truncation_reasons.append(msg)
            result.notes.append(msg)

    def in_window(value):
        moment = parse_time(value)
        return moment is not None and moment >= since

    def lookup_ready_at(repo, number):
        return _ready_at_from_events(gh_api_issue_events(repo, number, deadline, budget))

    fw = _load_fleet_watch()
    state_labels = getattr(fw, "WORKFLOW_STATE_LABELS", WORKFLOW_STATE_LABELS) if fw is not None else WORKFLOW_STATE_LABELS

    if lightweight:
        # Parallel list queries across repos for <15s perf bar while querying open & closed P0 issues directly (#3352).
        query_specs = []
        for repo in repos:
            query_specs.append((repo, "open_p0", ["issue", "list", "--repo", repo, "--label", "P0", "--state", "open", "--json", issue_fields], OPEN_P0_LIMIT))
            query_specs.append((repo, "closed_p0", ["issue", "list", "--repo", repo, "--label", "P0", "--state", "closed", "--search", f"closed:>={stamp}", "--json", issue_fields], CLOSED_P0_LIMIT))
            query_specs.append((repo, "opened", ["issue", "list", "--repo", repo, "--state", "open", "--json", issue_fields], LIST_LIMIT))
            query_specs.append((repo, "prs_open", ["pr", "list", "--repo", repo, "--state", "open", "--json", open_pr_fields], OPEN_PR_LIMIT))
            query_specs.append((repo, "prs_merged", ["pr", "list", "--repo", repo, "--state", "merged", "--search", f"merged:>={stamp}", "--json", merged_pr_fields], MERGED_PR_LIMIT))
            query_specs.append((repo, "prs_closed", ["pr", "list", "--repo", repo, "--state", "closed", "--search", f"closed:>={stamp} is:unmerged", "--json", closed_pr_fields], CLOSED_PR_LIMIT))
        fetched = {repo: {} for repo in repos}
        errors = {repo: {} for repo in repos}
        with ThreadPoolExecutor(max_workers=min(6, max(1, len(query_specs)))) as pool:
            futs = {
                pool.submit(gh_list, args, deadline, budget, limit): (repo, kind, limit)
                for repo, kind, args, limit in query_specs
            }
            for fut in as_completed(futs):
                repo, kind, limit = futs[fut]
                try:
                    rows = fut.result()
                except RuntimeError as exc:
                    errors[repo][kind] = str(exc)
                else:
                    fetched[repo][kind] = (rows, limit)

        for repo in repos:
            repo_errs = errors[repo]
            if repo_errs:
                for kind, msg in sorted(repo_errs.items()):
                    result.notes.append(f"gh: {repo} {kind} was not read ({msg}).")
            if all(k in repo_errs for k in ("open_p0", "opened", "prs_open", "prs_merged")):
                continue
            if not repo_errs:
                result.read += 1

            open_p0, open_p0_lim = fetched[repo].get("open_p0", ([], OPEN_P0_LIMIT))
            closed_p0, closed_p0_lim = fetched[repo].get("closed_p0", ([], CLOSED_P0_LIMIT))
            opened_raw, opened_lim = fetched[repo].get("opened", ([], LIST_LIMIT))
            prs_open, prs_open_lim = fetched[repo].get("prs_open", ([], OPEN_PR_LIMIT))
            prs_merged, prs_merged_lim = fetched[repo].get("prs_merged", ([], MERGED_PR_LIMIT))
            prs_closed, prs_closed_lim = fetched[repo].get("prs_closed", ([], CLOSED_PR_LIMIT))

            if "open_p0" in fetched[repo]:
                record_truncation(open_p0, open_p0_lim, f"{repo} open P0 issues")
            if "closed_p0" in fetched[repo]:
                record_truncation(closed_p0, closed_p0_lim, f"{repo} closed P0 issues")
            if "opened" in fetched[repo]:
                record_truncation(opened_raw, opened_lim, f"{repo} open issues")
            if "prs_open" in fetched[repo]:
                record_truncation(prs_open, prs_open_lim, f"{repo} open PRs")
            if "prs_merged" in fetched[repo]:
                record_truncation(prs_merged, prs_merged_lim, f"{repo} merged PRs")
            if "prs_closed" in fetched[repo]:
                record_truncation(prs_closed, prs_closed_lim, f"{repo} closed PRs")

            # Merge open_p0 into opened (deduped by number) so non-P0 issues never crowd out P0s.
            opened_by_num = {}
            for row in opened_raw:
                if isinstance(row, dict) and row.get("number") is not None:
                    opened_by_num[row["number"]] = row
            for row in open_p0:
                if isinstance(row, dict) and row.get("number") is not None:
                    opened_by_num[row["number"]] = row
            opened = list(opened_by_num.values())

            p0_nums = set()
            for row in open_p0 + closed_p0 + opened:
                if isinstance(row, dict) and row.get("number") is not None and has_p0_label(row):
                    p0_nums.add(row["number"])
            for row in open_p0 + closed_p0:
                if isinstance(row, dict) and row.get("number") is not None:
                    p0_nums.add(row["number"])

            if "prs_open" in fetched[repo]:
                result.conflicts_read += 1
                result.conflicts += [{**row, "repo": repo} for row in prs_open if row.get("mergeable") == "CONFLICTING"]
                for row in prs_open:
                    if row.get("isDraft"):
                        continue
                    created = parse_time(row.get("createdAt"))
                    age_minutes = (now - created).total_seconds() / 60.0 if created is not None else None
                    is_p0 = _is_p0_pr(row, p0_nums, repo=repo)
                    if is_p0:
                        p0_pr_records[(repo, row["number"])] = {
                            "repo": repo,
                            "number": row["number"],
                            "title": row.get("title") or "",
                            "url": row.get("url") or f"https://github.com/{repo}/pull/{row['number']}",
                            "state": "open",
                            "minutes": age_minutes,
                            "review_fail_rounds": 0,
                        }
                    if age_minutes is not None and age_minutes > 60.0:
                        result.open_prs_over_60m.append({**row, "repo": repo, "age_minutes": age_minutes})
                    open_candidates.append({**row, "repo": repo, "_age_minutes": age_minutes, "_is_p0": is_p0})

            repo_merged = []
            for row in prs_merged:
                if not in_window(row.get("mergedAt")):
                    continue
                is_p0 = _is_p0_pr(row, p0_nums, repo=repo)
                enriched = {**row, "repo": repo, "_is_p0": is_p0}
                repo_merged.append(enriched)
                if is_p0:
                    created = parse_time(row.get("createdAt"))
                    merged_at = parse_time(row.get("mergedAt"))
                    cycle = (merged_at - created).total_seconds() / 60.0 if (created and merged_at and merged_at >= created) else None
                    p0_pr_records[(repo, row["number"])] = {
                        "repo": repo,
                        "number": row["number"],
                        "title": row.get("title") or "",
                        "url": row.get("url") or f"https://github.com/{repo}/pull/{row['number']}",
                        "state": "merged",
                        "minutes": cycle,
                        "review_fail_rounds": 0,
                    }
            pulls += repo_merged
            merged_by_repo[repo] = repo_merged

            repo_closed = []
            for row in prs_closed:
                if row.get("mergedAt"):
                    continue
                if row.get("closedAt") and not in_window(row.get("closedAt")):
                    continue
                repo_closed.append({**row, "repo": repo, "_is_p0": _is_p0_pr(row, p0_nums, repo=repo)})
            closed_unmerged_by_repo[repo] = repo_closed

            result.p0_starvation.extend(
                _detect_p0_overlap_starvation(repo, opened, prs_open, now, ready_at_lookup=lookup_ready_at, notes=result.notes)
            )
    else:
        for repo in repos:
            try:
                opened = gh_list(["issue", "list", "--repo", repo, "--state", "open", "--json", issue_fields], deadline, budget, LIST_LIMIT)
                closed = gh_list(["issue", "list", "--repo", repo, "--state", "closed", "--search", f"closed:>={stamp}",
                                  "--json", issue_fields], deadline, budget, LIST_LIMIT)
                merged = gh_list(["pr", "list", "--repo", repo, "--state", "merged", "--search", f"merged:>={stamp}",
                                  "--json", merged_pr_fields], deadline, budget, LIST_LIMIT)
            except RuntimeError as exc:
                result.notes.append(f"gh: {repo} was not read ({exc}).")
                continue
            result.read += 1
            record_truncation(opened, LIST_LIMIT, f"{repo} open issues")
            record_truncation(closed, LIST_LIMIT, f"{repo} closed issues")
            record_truncation(merged, LIST_LIMIT, f"{repo} merged PRs")

            p0_nums = {
                row["number"]
                for row in opened + closed
                if isinstance(row, dict) and row.get("number") is not None and has_p0_label(row)
            }

            repo_prs = []
            try:
                prs = gh_list(["pr", "list", "--repo", repo, "--state", "open", "--json", open_pr_fields], deadline, budget, LIST_LIMIT)
            except RuntimeError as exc:
                result.notes.append(f"gh: open PRs in {repo} were not read for conflicts or overlap-adjusted supply ({exc}).")
            else:
                record_truncation(prs, LIST_LIMIT, f"{repo} open PRs")
                repo_prs = prs
                result.conflicts_read += 1
                result.conflicts += [{**row, "repo": repo} for row in prs if row.get("mergeable") == "CONFLICTING"]
                for row in prs:
                    if row.get("isDraft"):
                        continue
                    created = parse_time(row.get("createdAt"))
                    age_minutes = (now - created).total_seconds() / 60.0 if created is not None else None
                    is_p0 = _is_p0_pr(row, p0_nums, repo=repo)
                    if is_p0:
                        p0_pr_records[(repo, row["number"])] = {
                            "repo": repo,
                            "number": row["number"],
                            "title": row.get("title") or "",
                            "url": row.get("url") or f"https://github.com/{repo}/pull/{row['number']}",
                            "state": "open",
                            "minutes": age_minutes,
                            "review_fail_rounds": 0,
                        }
                    if age_minutes is not None and age_minutes > 60.0:
                        result.open_prs_over_60m.append({**row, "repo": repo, "age_minutes": age_minutes})
                    if row.get("mergeable") != "CONFLICTING":
                        if age_minutes is not None and age_minutes <= AWAITING_CLOSE_MINUTES and not is_p0:
                            result.awaiting_close_checked += 1
                        else:
                            open_candidates.append({**row, "repo": repo, "_age_minutes": age_minutes, "_is_p0": is_p0})
                    elif is_p0:
                        open_candidates.append({**row, "repo": repo, "_age_minutes": age_minutes, "_is_p0": True, "_skip_awaiting": True})

            try:
                prs_closed = gh_list(
                    ["pr", "list", "--repo", repo, "--state", "closed", "--search", f"closed:>={stamp} is:unmerged", "--json", closed_pr_fields],
                    deadline, budget, CLOSED_PR_LIMIT,
                )
            except RuntimeError as exc:
                result.notes.append(f"gh: closed PRs in {repo} were not read ({exc}).")
                prs_closed = []
            else:
                record_truncation(prs_closed, CLOSED_PR_LIMIT, f"{repo} closed PRs")
            closed_unmerged_by_repo[repo] = [
                {**row, "repo": repo, "_is_p0": _is_p0_pr(row, p0_nums, repo=repo)}
                for row in prs_closed
                if not row.get("mergedAt") and (not row.get("closedAt") or in_window(row.get("closedAt")))
            ]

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
            result.p0_starvation.extend(
                _detect_p0_overlap_starvation(repo, opened, repo_prs, now, ready_at_lookup=lookup_ready_at, notes=result.notes)
            )
            for row in opened + closed:
                if is_self_regression(row["title"]):
                    issues[row["url"]] = {**row, "repo": repo}
            result.backlog += [issues[row["url"]] for row in opened if row["url"] in issues]
            repo_merged = []
            for row in merged:
                is_p0 = _is_p0_pr(row, p0_nums, repo=repo)
                enriched = {**row, "repo": repo, "_is_p0": is_p0}
                repo_merged.append(enriched)
                if is_p0 and in_window(row.get("mergedAt")):
                    created = parse_time(row.get("createdAt"))
                    merged_at = parse_time(row.get("mergedAt"))
                    cycle = (merged_at - created).total_seconds() / 60.0 if (created and merged_at and merged_at >= created) else None
                    p0_pr_records[(repo, row["number"])] = {
                        "repo": repo,
                        "number": row["number"],
                        "title": row.get("title") or "",
                        "url": row.get("url") or f"https://github.com/{repo}/pull/{row['number']}",
                        "state": "merged",
                        "minutes": cycle,
                        "review_fail_rounds": 0,
                    }
            pulls += repo_merged
            merged_by_repo[repo] = repo_merged

    for row in pulls:
        if not in_window(row.get("mergedAt")):
            continue
        created = parse_time(row.get("createdAt"))
        merged_at = parse_time(row.get("mergedAt"))
        if created is not None and merged_at is not None and merged_at >= created:
            result.pr_close_minutes.append((merged_at - created).total_seconds() / 60.0)
    result.open_prs_over_60m.sort(key=lambda row: -row["age_minutes"])
    result.unlabeled_issues.sort(key=lambda row: (priority(row) == "no priority", priority(row), row.get("number") or 0))

    # Second pass: read PR comments via REST within the remaining budget.
    # P0 PRs ALWAYS go first and are NEVER dropped by the sample cap (#3352).
    epoch_min = dt.datetime.min.replace(tzinfo=dt.timezone.utc)
    non_p0_cap = BOTTLENECK_NON_P0_SAMPLE_LIMIT if lightweight else STAGE_SAMPLE_LIMIT
    p0_merged = []
    per_repo_other_merged = []
    for repo in repos:
        in_win = [row for row in merged_by_repo.get(repo, []) if in_window(row.get("mergedAt"))]
        in_win.sort(key=lambda row: parse_time(row.get("mergedAt")) or epoch_min, reverse=True)
        p0_bucket = [row for row in in_win if row.get("_is_p0")]
        other_bucket = [row for row in in_win if not row.get("_is_p0")]
        p0_merged.extend(p0_bucket)
        remaining_slots = max(0, non_p0_cap - len(p0_bucket)) if not lightweight else non_p0_cap
        if other_bucket and remaining_slots > 0:
            per_repo_other_merged.append(other_bucket[:remaining_slots])
    merged_candidates = list(p0_merged)
    for idx in range(non_p0_cap):
        for bucket in per_repo_other_merged:
            if idx < len(bucket):
                merged_candidates.append(bucket[idx])

    p0_open = [row for row in open_candidates if row.get("_is_p0")]
    other_open = [row for row in open_candidates if not row.get("_is_p0")]
    p0_open.sort(key=lambda row: -(row["_age_minutes"] if row["_age_minutes"] is not None else -1.0))
    other_open.sort(key=lambda row: -(row["_age_minutes"] if row["_age_minutes"] is not None else -1.0))
    if lightweight:
        other_open = other_open[:non_p0_cap]
    ordered_open = p0_open + other_open

    p0_closed = []
    other_closed = []
    for repo in repos:
        for row in closed_unmerged_by_repo.get(repo, []):
            if row.get("_is_p0"):
                p0_closed.append(row)
            else:
                other_closed.append(row)
    ordered_closed = p0_closed + other_closed[:BOTTLENECK_CLOSED_NON_P0_LIMIT]

    def process_pr_bottleneck_comments(row, comments):
        info = _analyze_pr_bottleneck_comments(comments)
        key = (row["repo"], row["number"])
        if key in p0_pr_records:
            p0_pr_records[key]["review_fail_rounds"] = info["review_fail_rounds"]
        if info["allowed_files_bounce"]:
            result.allowed_files_test_bounces.append({
                "repo": row["repo"],
                "number": row["number"],
                "title": row.get("title") or "",
                "url": row.get("url") or f"https://github.com/{row['repo']}/pull/{row['number']}",
                "detail": info["allowed_files_bounce"],
            })
        if info["mechanical_redesign_kill"]:
            result.mechanical_redesign_kills.append({
                "repo": row["repo"],
                "number": row["number"],
                "title": row.get("title") or "",
                "url": row.get("url") or f"https://github.com/{row['repo']}/pull/{row['number']}",
                "detail": info["mechanical_redesign_kill"],
            })
        for sha, count in info["duplicate_checks"]:
            result.duplicate_head_checks.append({
                "repo": row["repo"],
                "number": row["number"],
                "title": row.get("title") or "",
                "url": row.get("url") or f"https://github.com/{row['repo']}/pull/{row['number']}",
                "head_sha": sha,
                "count": count,
            })

    comment_error = ""
    if lightweight:
        # Submit P0 PRs first, then non-P0 PRs, concurrently within budget.
        tasks = (
            [("open", r) for r in p0_open]
            + [("merged", r) for r in p0_merged]
            + [("closed", r) for r in p0_closed]
            + [("merged", r) for r in merged_candidates if not r.get("_is_p0")]
            + [("open", r) for r in other_open]
            + [("closed", r) for r in other_closed[:BOTTLENECK_CLOSED_NON_P0_LIMIT]]
        )
        if tasks:
            with ThreadPoolExecutor(max_workers=min(6, len(tasks))) as pool:
                futs = {
                    pool.submit(gh_api_comments, row["repo"], row["number"], deadline, budget): (kind, row)
                    for kind, row in tasks
                }
                for fut in as_completed(futs):
                    kind, row = futs[fut]
                    try:
                        comments = fut.result()
                    except (_BudgetExhausted, RuntimeError) as exc:
                        comment_error = str(exc)
                        if kind == "open":
                            result.awaiting_close_skipped += 1
                        else:
                            result.stage_skipped += 1
                        continue
                    process_pr_bottleneck_comments(row, comments)
                    if kind == "merged":
                        result.stage_sampled += 1
                    elif kind == "open":
                        result.awaiting_close_checked += 1
                        if row.get("mergeable") != "CONFLICTING" and not row.get("_skip_awaiting"):
                            idle_minutes = _open_pr_awaiting_close(row, comments, now)
                            if idle_minutes is not None:
                                result.open_prs_awaiting_close.append({**row, "idle_minutes": idle_minutes})
    else:
        budget_hit = False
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
            process_pr_bottleneck_comments(row, comments)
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

        for idx, row in enumerate(ordered_open):
            if budget_hit:
                result.awaiting_close_skipped += len(ordered_open) - idx
                break
            try:
                comments = gh_api_comments(row["repo"], row["number"], deadline, budget)
            except _BudgetExhausted as exc:
                comment_error = str(exc)
                budget_hit = True
                result.awaiting_close_skipped += len(ordered_open) - idx
                break
            except RuntimeError as exc:
                comment_error = str(exc)
                result.awaiting_close_skipped += 1
                continue
            process_pr_bottleneck_comments(row, comments)
            if not row.get("_skip_awaiting"):
                result.awaiting_close_checked += 1
                idle_minutes = _open_pr_awaiting_close(row, comments, now)
                if idle_minutes is not None:
                    result.open_prs_awaiting_close.append({**row, "idle_minutes": idle_minutes})

        for idx, row in enumerate(ordered_closed):
            if budget_hit:
                result.stage_skipped += len(ordered_closed) - idx
                break
            try:
                comments = gh_api_comments(row["repo"], row["number"], deadline, budget)
            except _BudgetExhausted as exc:
                comment_error = str(exc)
                budget_hit = True
                result.stage_skipped += len(ordered_closed) - idx
                break
            except RuntimeError as exc:
                comment_error = str(exc)
                result.stage_skipped += 1
                continue
            process_pr_bottleneck_comments(row, comments)

    # Finalize P0 cycle-time breaches (metadata age/cycle >30m is evaluated even when comments failed to load).
    for rec in p0_pr_records.values():
        reasons = []
        mins = rec.get("minutes")
        if mins is not None and mins > P0_CYCLE_TIME_MAX_MINUTES:
            reasons.append(f"{int(round(mins))}m {rec['state']} (>30m)")
        rework = rec.get("review_fail_rounds") or 0
        if rework > P0_REWORK_MAX_ROUNDS:
            reasons.append(f"{rework} review rework rounds (>1)")
        if reasons:
            result.p0_cycle_breaches.append({**rec, "reasons": reasons})
    result.p0_cycle_breaches.sort(key=lambda item: (-(item.get("minutes") or 0.0), item["number"]))
    result.duplicate_head_checks.sort(key=lambda item: (-item["count"], item["number"]))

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


def _active_cooldown_breaches(audit):
    """Suppressed COOLDOWN items whose exact domain+key is STILL breaching in live audit.findings."""
    out = []
    for reason, rest in audit.suppressed:
        if reason != "cooldown":
            continue
        fp = rest.split(":", 2)
        if len(fp) < 2:
            continue
        domain, key = fp[0].strip().lower(), fp[1].strip()
        if not domain or not key:
            continue
        key_re = re.compile(rf"(?:^|\b){re.escape(key)}(?:\b|$)", re.I)
        for check, sev, detail in audit.findings:
            if check.strip().lower() == domain and key_re.search(detail):
                out.append((f"{domain}:{key}", sev, detail))
                break
    return out


def _has_ci_latency_p0_p1_breach(audit):
    for check, sev, detail in audit.findings:
        if sev in ("P0", "P1") and (check.strip().lower() == "ci-perf" or CI_LATENCY_BREACH_RE.search(detail)):
            return True
    return False


def bottlenecks(audit, github, repos, worker_startup=None):
    """(name, evidence, remedy) for each bottleneck seen today, in BOTTLENECKS order."""
    texts = [f"{check}: {detail}" for check, _, detail in audit.findings] + audit.warnings
    found = []
    ci_latency_breach = _has_ci_latency_p0_p1_breach(audit)
    rate_capped_outlier = any(
        reason == "rate_cap" and "single_test_file_outlier" in rest
        for reason, rest in audit.suppressed
    )
    for pattern, name, remedy in BOTTLENECKS:
        hits = [text for text in texts if pattern.search(text)]
        if hits:
            evidence = "; ".join(hits)[:300]
            if name == "single_test_file_outlier" and ci_latency_breach and rate_capped_outlier:
                evidence = f"{evidence} (surfaced past 24h rate-cap during CI latency breach)"
            found.append((name, evidence, remedy))
    if rate_capped_outlier and ci_latency_breach and not any(name == "single_test_file_outlier" for name, _, _ in found):
        remedy = next(remedy for _, name, remedy in BOTTLENECKS if name == "single_test_file_outlier")
        found.append((
            "single_test_file_outlier",
            "ci-perf:single_test_file_outlier rate-capped while P0/P1 CI latency is breaching",
            remedy,
        ))
    cooldown_breaches = _active_cooldown_breaches(audit)
    if cooldown_breaches:
        shown = "; ".join(f"{fp} ({sev}): {detail}" for fp, sev, detail in cooldown_breaches[:TOP_BACKLOG])[:300]
        found.append((
            "active_breach_in_cooldown",
            f"live breach still firing despite 24h post-close cooldown: {shown}",
            "reopen or dispatch a fix now instead of waiting out cooldown on an unrecovered SLA breach",
        ))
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
    if github.p0_cycle_breaches:
        shown = ", ".join(
            f"{link(row)} ({'; '.join(row['reasons'])})" for row in github.p0_cycle_breaches[:TOP_BACKLOG]
        )
        more = f" (+{len(github.p0_cycle_breaches) - TOP_BACKLOG} more)" if len(github.p0_cycle_breaches) > TOP_BACKLOG else ""
        found.append((
            "p0_cycle_time",
            f"{len(github.p0_cycle_breaches)} P0 PR(s) breached >30m or >1 review rework round: {shown}{more}",
            "unblock the slow P0 PR now (express review/checks/ship) and cut review rework rounds",
        ))
    if github.allowed_files_test_bounces:
        shown = ", ".join(link(row) for row in github.allowed_files_test_bounces[:TOP_BACKLOG])
        more = (f" (+{len(github.allowed_files_test_bounces) - TOP_BACKLOG} more)"
                if len(github.allowed_files_test_bounces) > TOP_BACKLOG else "")
        found.append((
            "allowed_files_test_bounces",
            f"{len(github.allowed_files_test_bounces)} PR(s) bounced over Allowed files on test/seed paths: {shown}{more}",
            "include companion test and seed files in issue Allowed files at brief time so builders do not bounce",
        ))
    if github.mechanical_redesign_kills:
        shown = ", ".join(link(row) for row in github.mechanical_redesign_kills[:TOP_BACKLOG])
        more = (f" (+{len(github.mechanical_redesign_kills) - TOP_BACKLOG} more)"
                if len(github.mechanical_redesign_kills) > TOP_BACKLOG else "")
        found.append((
            "mechanical_redesign_kills",
            f"{len(github.mechanical_redesign_kills)} PR(s) hit Redesign due on mechanical/test-scope failures: {shown}{more}",
            "keep mechanical fixes on-branch instead of closing PRs into redesign loops",
        ))
    if github.duplicate_head_checks:
        shown = ", ".join(
            f"{link(row)} head={row['head_sha'][:10]} ({row['count']}x)" for row in github.duplicate_head_checks[:TOP_BACKLOG]
        )
        more = (f" (+{len(github.duplicate_head_checks) - TOP_BACKLOG} more)"
                if len(github.duplicate_head_checks) > TOP_BACKLOG else "")
        found.append((
            "duplicate_head_checks_per_sha",
            f"{len(github.duplicate_head_checks)} (PR, SHA) pair(s) posted >=2 identical Checks: PASS receipts: {shown}{more}",
            "dedup head-checks dispatch per (PR, head_sha) so runners do not waste cycles repeating passing checks",
        ))
    if github.p0_starvation:
        shown = ", ".join(
            f"{link(row)} ({int(row['wait_minutes'])}m wait, unblocks {len(row['dependents'])} issue(s), behind {row['blocked_by_work']})"
            for row in github.p0_starvation[:TOP_BACKLOG]
        )
        more = f" (+{len(github.p0_starvation) - TOP_BACKLOG} more)" if len(github.p0_starvation) > TOP_BACKLOG else ""
        found.append((
            "p0_overlap_downstream_starvation",
            f"{len(github.p0_starvation)} P0 unblocker(s) waiting >20m behind overlapping lower-impact work: {shown}{more}",
            "prioritize the P0 unblocker ahead of overlapping leaf issues with fewer Blocked by: dependents",
        ))
    return found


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
    if audit.waived_receipts:
        out += [f"Waived role/agent-guide receipts (2026-11-28 owner waiver): {audit.waived_receipts}.", ""]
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


def send_notice(config, body, subject="Daily self-regression brief"):
    """Return (status, sentence). Always uses --type status, because a sender with no dispatch may not escalate (#2297)."""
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


def _bottleneck_cooldown_seconds(cli_value=None):
    if cli_value is not None:
        return max(0, int(cli_value))
    raw = os.environ.get("SELF_REGRESSION_ALERT_COOLDOWN_S", "").strip()
    if raw:
        try:
            value = int(raw)
            if value >= 0:
                return value
        except ValueError:
            pass
    return BOTTLENECK_COOLDOWN_SECONDS


def load_dedup_state(path):
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {"alerts": {}}
    if not isinstance(data, dict) or not isinstance(data.get("alerts"), dict):
        return {"alerts": {}}
    return {"alerts": dict(data["alerts"])}


def save_dedup_state_atomic(path, state, now):
    pruned = {}
    for fp, raw_ts in (state.get("alerts") or {}).items():
        ts = parse_time(raw_ts) if isinstance(raw_ts, str) else None
        if ts is not None and (now - ts).total_seconds() <= BOTTLENECK_STATE_RETENTION_SECONDS:
            pruned[fp] = ts.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(dir=str(path.parent), prefix=".self-reg-dedup-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump({"alerts": pruned}, fh, indent=2, sort_keys=True)
            fh.write("\n")
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def collect_bottleneck_alerts(github):
    """Build severity-ordered per-entity BottleneckAlert list for the 2h proactive check.

    Active live blockers (open stuck P0 PRs, active P0 downstream starvation) always rank ahead of
    already-merged historical P0 PRs, and items within each category rank by worst severity first.
    """
    alerts = []
    merged_cooldown = int(WINDOW.total_seconds())
    for row in github.p0_cycle_breaches:
        reasons = "; ".join(row["reasons"])
        mins = float(row.get("minutes") or 0.0)
        rework = int(row.get("review_fail_rounds") or 0)
        is_open = row.get("state") == "open"
        alerts.append(BottleneckAlert(
            name="p0_cycle_time",
            fingerprint=f"p0_cycle_time:{row['repo']}#{row['number']}",
            priority=0 if is_open else 5,
            summary=f"{row['repo']}#{row['number']} ({reasons}) {row['title'][:60]}",
            fix=(
                "express review/checks/ship this open P0 PR now and cut rework rounds"
                if is_open
                else "audit why this merged P0 exceeded 30m or 1 review rework round to fix the root cause"
            ),
            rank_key=(-mins, -rework),
            cooldown_override=(None if is_open else merged_cooldown),
        ))
    for row in github.p0_starvation:
        deps = ",".join(f"#{n}" for n in row["dependents"][:3])
        alerts.append(BottleneckAlert(
            name="p0_overlap_downstream_starvation",
            fingerprint=f"p0_overlap_downstream_starvation:{row['repo']}#{row['number']}",
            priority=1,
            summary=(
                f"{row['repo']}#{row['number']} waiting {int(row['wait_minutes'])}m "
                f"(unblocks {deps}, behind {row['blocked_by_work']})"
            ),
            fix="prioritize this P0 unblocker ahead of overlapping lower-dependent work",
            rank_key=(-len(row["dependents"]), -float(row.get("wait_minutes") or 0.0)),
        ))
    for row in github.mechanical_redesign_kills:
        alerts.append(BottleneckAlert(
            name="mechanical_redesign_kills",
            fingerprint=f"mechanical_redesign_kills:{row['repo']}#{row['number']}",
            priority=2,
            summary=f"{row['repo']}#{row['number']} killed into redesign ({row['detail'][:60]})",
            fix="fix mechanical/test-scope issues on-branch instead of triggering redesign kills",
            rank_key=(0,),
        ))
    for row in github.allowed_files_test_bounces:
        alerts.append(BottleneckAlert(
            name="allowed_files_test_bounces",
            fingerprint=f"allowed_files_test_bounces:{row['repo']}#{row['number']}",
            priority=3,
            summary=f"{row['repo']}#{row['number']} bounced on test/seed Allowed files ({row['detail'][:60]})",
            fix="include companion test/seed files in Allowed files at brief time",
            rank_key=(0,),
        ))
    for row in github.duplicate_head_checks:
        short_sha = row["head_sha"][:10]
        alerts.append(BottleneckAlert(
            name="duplicate_head_checks_per_sha",
            fingerprint=f"duplicate_head_checks_per_sha:{row['repo']}#{row['number']}:{short_sha}",
            priority=4,
            summary=f"{row['repo']}#{row['number']} head={short_sha} posted {row['count']}x Checks: PASS",
            fix="dedup head-checks per (PR, head_sha) to stop redundant CI runs",
            rank_key=(-int(row.get("count") or 0),),
        ))
    alerts.sort(key=lambda item: (item.priority, item.rank_key, item.fingerprint))
    return alerts


def format_bottleneck_alert(fresh_alerts, now, degraded_notes=()):
    """Render a compact <=15-line Top-3 urgent status alert for Elon's active run."""
    top = fresh_alerts[:BOTTLENECK_TOP_N]
    lines = [
        f"[URGENT self-regression] Top {len(top)}/{len(fresh_alerts)} P0/pipeline bottlenecks ({now.astimezone():%Y-%m-%d %H:%M %z}):"
    ]
    for idx, alert in enumerate(top, 1):
        lines.append(f"{idx}. `{alert.name}` {alert.summary}")
        lines.append(f"   Fix: {alert.fix}")
    if degraded_notes:
        summary = "; ".join(degraded_notes[:2])[:180]
        lines.append(f"Degraded: {summary}")
    lines.append("Action: triage now and escalate owner-action items on this turn.")
    return "\n".join(lines[:BOTTLENECK_ALERT_MAX_LINES])


def run_bottleneck_check(now, state_path, cooldown_seconds, dry_run=False):
    notes = []
    config, repos = load_config(notes)
    github = read_github(repos, now, config=config, lightweight=True)
    notes += github.notes
    degraded = bool(
        notes
        or github.truncated
        or github.read < len(repos)
        or github.stage_skipped > 0
        or github.awaiting_close_skipped > 0
    )

    alerts = collect_bottleneck_alerts(github)
    state = load_dedup_state(state_path)
    seen = state["alerts"]
    fresh = []
    for alert in alerts:
        prev_ts = parse_time(seen.get(alert.fingerprint))
        effective_cooldown = 0 if cooldown_seconds == 0 else max(cooldown_seconds, alert.cooldown_override or 0)
        if prev_ts is not None and (now - prev_ts).total_seconds() < effective_cooldown:
            continue
        fresh.append(alert)

    if not fresh:
        if degraded:
            for item in notes:
                print(f"self-regression-bottleneck: degraded: {item}", file=sys.stderr)
            print(f"breaches={len(alerts)} fresh=0 notice=degraded")
            return 0
        if alerts:
            print(f"breaches={len(alerts)} fresh=0 notice=deduped")
            return 0
        print("breaches=0 fresh=0 notice=clean")
        return 0

    body = format_bottleneck_alert(fresh, now, degraded_notes=notes if degraded else ())
    if dry_run:
        print(body, file=sys.stderr)
        suffix = " degraded=1" if degraded else ""
        print(f"breaches={len(alerts)} fresh={len(fresh)} notice=dry-run{suffix}")
        return 0

    status, delivery = send_notice(
        config,
        body,
        subject="[URGENT self-regression] Top P0/pipeline bottlenecks",
    )
    if status == "sent":
        stamp = now.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        for alert in fresh[:BOTTLENECK_TOP_N]:
            seen[alert.fingerprint] = stamp
        try:
            save_dedup_state_atomic(state_path, state, now)
        except OSError as exc:
            print(f"self-regression-bottleneck: cannot save dedup state: {exc}", file=sys.stderr)
    else:
        print(f"self-regression-bottleneck: {delivery}", file=sys.stderr)
    suffix = " degraded=1" if degraded else ""
    print(f"breaches={len(alerts)} fresh={len(fresh)} notice={status}{suffix}")
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(
        description=(
            "Write the daily self-regression brief from team-audit output on stdin, "
            "or run a lightweight 2h P0 bottleneck check (--bottleneck-check) that sends a compact "
            "Top-3 urgent status alert to Elon's active run."
        )
    )
    parser.add_argument("--audit-exit", type=int, default=0, help="exit code of the team-audit.sh run")
    parser.add_argument("--bottleneck-check", action="store_true",
                        help="run lightweight 2h P0/pipeline bottleneck scan and push compact Top-3 urgent status alert")
    parser.add_argument("--dry-run", action="store_true",
                        help="with --bottleneck-check, print the alert to stderr without sending to Orca or updating dedup state")
    parser.add_argument("--state-file", default="",
                        help="dedup state JSON path for --bottleneck-check")
    parser.add_argument("--cooldown-seconds", type=int, default=None,
                        help="dedup cooldown window in seconds for --bottleneck-check (default 14400)")
    args = parser.parse_args(argv)
    now = dt.datetime.now(dt.timezone.utc)
    state = pathlib.Path.home() / ".local/state/agent-team"

    if args.bottleneck_check:
        override = args.state_file or os.environ.get("SELF_REGRESSION_BOTTLENECK_STATE", "").strip()
        state_path = pathlib.Path(override) if override else state / "self-regression-bottleneck-state.json"
        return run_bottleneck_check(
            now,
            state_path=state_path,
            cooldown_seconds=_bottleneck_cooldown_seconds(args.cooldown_seconds),
            dry_run=args.dry_run,
        )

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
