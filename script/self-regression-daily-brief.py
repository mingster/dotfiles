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


def parse_audit(text, exit_code):
    audit = Audit(exit_code)
    for line in text.splitlines():
        if line.startswith("## Auto-file summary"):
            audit.finished = exit_code == 0
        elif line.startswith("FINDING "):
            check, _, detail = line[len("FINDING "):].partition(":")
            severity = SEVERITY_RE.search(detail)
            # team-audit.sh pick_severity: a finding that names no severity is P1.
            audit.findings.append((check.strip(), severity.group(1) if severity else "P1", detail.strip()))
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


def gh_list(args, deadline):
    timeout = min(CALL_TIMEOUT, deadline - time.monotonic())
    if timeout <= 0:
        raise RuntimeError(f"skipped, the {GH_BUDGET}s limit for gh was used up")
    try:
        proc = subprocess.run(["gh", *args, "--limit", str(LIST_LIMIT)], capture_output=True, text=True,
                              timeout=timeout, check=False)
        if proc.returncode != 0:
            raise RuntimeError(((proc.stderr or proc.stdout).strip().splitlines() or [f"exit {proc.returncode}"])[-1])
        rows = json.loads(proc.stdout)
    except (OSError, subprocess.SubprocessError, ValueError) as exc:
        raise RuntimeError(str(exc)) from exc
    if not isinstance(rows, list):
        raise RuntimeError("gh did not return a list")
    return rows


def parse_time(value):
    try:
        return dt.datetime.fromisoformat((value or "").replace("Z", "+00:00"))
    except ValueError:
        return None


def priority(row):
    names = [label.get("name", "") for label in row.get("labels") or []]
    return min((name for name in names if re.fullmatch(r"P[0-3]", name)), default="no priority")


def read_github(repos, now, config=None):
    result = GitHub()
    since = now - WINDOW
    stamp = since.strftime("%Y-%m-%dT%H:%M:%SZ")
    deadline = time.monotonic() + GH_BUDGET
    issue_fields = "number,title,url,createdAt,labels,body,assignees"
    issues, pulls = {}, []
    fw = _load_fleet_watch()
    state_labels = getattr(fw, "WORKFLOW_STATE_LABELS", WORKFLOW_STATE_LABELS) if fw is not None else WORKFLOW_STATE_LABELS
    for repo in repos:
        try:
            opened = gh_list(["issue", "list", "--repo", repo, "--state", "open", "--json", issue_fields], deadline)
            closed = gh_list(["issue", "list", "--repo", repo, "--state", "closed", "--search", f"closed:>={stamp}",
                              "--json", issue_fields], deadline)
            merged = gh_list(["pr", "list", "--repo", repo, "--state", "merged", "--search", f"merged:>={stamp}",
                              "--json", "number,title,url,createdAt,mergedAt,closingIssuesReferences"], deadline)
        except RuntimeError as exc:
            result.notes.append(f"gh: {repo} was not read ({exc}).")
            continue
        result.read += 1
        repo_prs = []
        try:
            prs = gh_list(["pr", "list", "--repo", repo, "--state", "open", "--json",
                           "number,title,url,headRefName,mergeable,createdAt,isDraft,body,files"], deadline)
        except RuntimeError as exc:
            result.notes.append(f"gh: open PRs in {repo} were not read for conflicts or overlap-adjusted supply ({exc}).")
        else:
            repo_prs = prs
            result.conflicts_read += 1
            result.conflicts += [{**row, "repo": repo} for row in prs if row.get("mergeable") == "CONFLICTING"]
            for row in prs:
                if row.get("isDraft"):
                    continue
                created = parse_time(row.get("createdAt"))
                if created is None:
                    continue
                age_minutes = (now - created).total_seconds() / 60.0
                if age_minutes > 60.0:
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
            if is_self_regression(row["title"]):
                issues[row["url"]] = {**row, "repo": repo}
        result.backlog += [issues[row["url"]] for row in opened if row["url"] in issues]
        pulls += [{**row, "repo": repo} for row in merged]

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


def bottlenecks(audit, github, repos):
    """(name, evidence, remedy) for each bottleneck seen today, in BOTTLENECKS order."""
    texts = [f"{check}: {detail}" for check, _, detail in audit.findings] + audit.warnings
    found = []
    for pattern, name, remedy in BOTTLENECKS:
        hits = [text for text in texts if pattern.search(text)]
        if hits:
            found.append((name, "; ".join(hits)[:300], remedy))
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
    return found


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


def capacity_lines(audit, github, repos):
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
    out += pr_close_time_lines(github)
    found = bottlenecks(audit, github, repos)
    out += ["", f"Bottlenecks: {len(found)}", ""]
    out += bullets([f"`{name}` {evidence}. Fix: {remedy}." for name, evidence, remedy in found],
                   "None seen." if audit.finished else "None seen, but the audit did not finish.")
    out += ["", "The coordinator dispatches a fix for each bottleneck above every cycle (team.md, Fleet capacity)."]
    return out


def render(audit, github, repos, notes, delivery, now):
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
    out += ["", "## Fleet capacity and bottlenecks", "", *capacity_lines(audit, github, repos)]
    out += ["", f"Coordinator notice: {delivery}", ""]
    return "\n".join(out)


def notice(audit, github, repos, notes, path):
    reasons = Counter(reason for reason, _ in audit.suppressed)
    held = ", ".join(f"{reason} {count}" for reason, count in reasons.items()) or "none"
    lines = [
        "Brief the owner on today's self-regression work.",
        f"Findings: {finding_count(audit)}.",
        f"Issues auto-filed: {filed_count(filed_lines(audit, github), github, repos)}. "
        f"PRs merged: {github_count(github.merged, github, repos)}.",
        f"Suppressed: {held}.",
        f"Open backlog: {github_count(github.backlog, github, repos)}.",
        f"Fleet bottlenecks: {len(bottlenecks(audit, github, repos))}.",
    ]
    if notes:
        lines.append(f"Degraded: {len(notes)} notes, see the brief.")
    return "\n".join([*lines, f"Full brief: {path}"])


def send_notice(config, body):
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
    command += ["--type", "status", "--subject", "Daily self-regression brief", "--body", body, "--json"]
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


def main(argv=None):
    parser = argparse.ArgumentParser(description="Write the daily self-regression brief from team-audit output on stdin.")
    parser.add_argument("--audit-exit", type=int, default=0, help="exit code of the team-audit.sh run")
    args = parser.parse_args(argv)
    now = dt.datetime.now(dt.timezone.utc)
    state = pathlib.Path.home() / ".local/state/agent-team"
    latest = state / "self-regression-daily.md"
    paths = [state / "self-regression-briefs" / f"{now.astimezone():%Y-%m-%d}.md", latest]

    audit = parse_audit(sys.stdin.read(), args.audit_exit)
    notes = []
    if not audit.finished:
        notes.append(f"audit: team-audit.sh did not finish (exit {args.audit_exit}), so findings may be missing.")
    config, repos = load_config(notes)
    github = read_github(repos, now, config=config)
    notes += github.notes

    try:
        # Saved before sending, so the path in the notice is always readable.
        save(render(audit, github, repos, notes, "pending.", now), paths)
        status, delivery = send_notice(config, notice(audit, github, repos, notes, latest))
        if status != "sent":
            notes.append(f"orca: {delivery}")
        save(render(audit, github, repos, notes, delivery, now), paths)
    except OSError as exc:
        print(f"self-regression-daily-brief: cannot save the brief: {exc}", file=sys.stderr)
        print("brief=unsaved")
        return 0
    print(f"brief={latest} notice={status}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
