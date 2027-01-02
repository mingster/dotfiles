#!/usr/bin/env python3
"""Live pipeline SLA watchdog and weekly velocity reporter (#2751).

Reads open and merged PRs, comments, and fleet worker state across configured
repos (via repo_roots in fleet-watch config) and enforces seven hard SLOs:
  1. PR cycle time (size:S > 25m, size:M > 45m without progress)
  2. Cold review duration and duplicate same-family review detection
  3. Body-gate bounce rate (target 0%) and parked rework count (target 0)
  4. Backlog supply floor (unassigned ready-for-agent < work_order.ready_floor, default 12, when merged tickets.md exist)
  5. size:S review trigger (> 20% of checked size:S PRs over 30m, min 5 samples) (#3012, #3548)
  6. Checks latency (push to Checks: PASS, median > 6m or p95 > 12m) (#3012)
  7. CI churn (runs per merged PR, pushes after a full PASS > 2% of merged PRs, cancelled runs) (#3012, #3549)

Supports --check (human + JSON report, exit non-zero on breach), --weekly
(7-day rolling median report), and --file-regressions (idempotently files a
deduplicated P0/P1 regression issue when an SLO breaches repeatedly).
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
import statistics
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from fractions import Fraction

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
CLAIM_LABEL = "status:\u9032\u884c\u4e2d"
OWNER_LABEL = "owner"
HOLD_LABELS = frozenset((
    "blocked", OWNER_LABEL, "deferred", "tracking",
    "needs-triage", "needs-elon", "needs-redesign",
))
GITHUB_URL_PREFIXES = (
    "git@github.com:",
    "ssh://git@github.com/",
    "git://github.com/",
    "https://github.com/",
    "http://github.com/",
)
TICKETS_PATH_RE = re.compile(r"^docs/intent/[^/]+/tickets\.md$")
BUILDER_LINE_RE = re.compile(r"^Builder:\s*agent=([A-Za-z0-9._-]+)\s+model=([A-Za-z0-9._:-]+)\s*$", re.M)
MODEL_TAG_RE = re.compile(r"(?:^|\s)model=(\S+)")
BODY_GATE_FAIL_RE = re.compile(r"^PR body gate:\s*FAIL\b", re.I)
RECEIPT_HEAD_RE = re.compile(
    r"^(?P<label>Checks|Review|Verdict):\s*(?P<status>\S+)\s+head=(?P<head>[0-9a-f]{40})(?:\s|$)"
)
CLOSING_CLAUSE_RE = re.compile(
    r"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?|refs?)\b:?\s+"
    r"((?:[\w.-]+/[\w.-]+)?#\d+(?:\s*(?:,|and)\s*(?:[\w.-]+/[\w.-]+)?#\d+)*)",
    re.I,
)
ISSUE_REF_RE = re.compile(r"(?:([\w.-]+/[\w.-]+))?#(\d+)(?!\d)")
BRANCH_ISSUE_RE = re.compile(r"(?:^|/)issue-(\d+)(?:$|-)|(?<!\d)(\d+)(?!\d)", re.I)
SAME_FAMILY_FALLBACK_RE = re.compile(r"same-family-(?:different-model|fallback)", re.I)

DEFAULT_ISSUE_REPO = "mingster/dotfiles"
DEFAULT_SIZE_S_MINUTES = 25.0
DEFAULT_SIZE_M_MINUTES = 45.0
DEFAULT_REVIEW_SLA_MINUTES = 10.0
DEFAULT_FLOOR = 12
DEFAULT_REPEAT_THRESHOLD = 2
GH_LIMIT = 200
FETCH_WORKERS = 8  # gh calls in flight at once

SIZE_S_REVIEW_MINUTES = 30.0
MAX_SIZE_S_OVER_LIMIT_SHARE = 0.2
CHECKS_MEDIAN_LIMIT_MINUTES = 6.0
CHECKS_P95_LIMIT_MINUTES = 12.0
MAX_CHECKS_RUNS_PER_PR = 2.0
MAX_CANCELLED_SHARE = 0.25
MAX_PUSH_AFTER_PASS_SHARE = 0.02
RECENT_HOURS = 24  # how far back merged PRs, passes and runs count as recent
MIN_RATE_SAMPLES = 5  # below this a median, average or share is reported but never alerts
CHECKS_WORKFLOW = "checks.yml"
REVIEW_CHECKLIST = {
    "performance": "Which stage took the time (build, checks, review, rework), and what makes it faster?",
    "guide_tune_up": "Which guide, brief or role file was missing, wrong or too long for this task?",
    "error_check": "Which failed checks, failed reviews or repeated errors happened, and what stops them next time?",
}
OTHER_REPO = "(another repository)"
PR_COMMITS_QUERY = (
    "query($owner:String!,$name:String!){repository(owner:$owner,name:$name){"
    "pullRequests(first:100,states:[OPEN,MERGED],orderBy:{field:UPDATED_AT,direction:DESC}){"
    "nodes{number commits(last:50){totalCount nodes{commit{oid committedDate}}}}}}}"
)

SLO_SEVERITY = {
    "pr_cycle_time": "P0",
    "cold_review": "P0",
    "body_gate_and_parked": "P0",
    "backlog_floor": "P1",
    "size_s_review": "P1",
    "checks_latency": "P1",
    "ci_churn": "P1",
}
SLO_TITLES = {
    "pr_cycle_time": "pipeline-sla: pr_cycle_time breach",
    "cold_review": "pipeline-sla: cold_review breach",
    "body_gate_and_parked": "pipeline-sla: body_gate_and_parked breach",
    "backlog_floor": "pipeline-sla: backlog_floor breach",
    "size_s_review": "pipeline-sla: size_s_review breach",
    "checks_latency": "pipeline-sla: checks_latency breach",
    "ci_churn": "pipeline-sla: ci_churn breach",
}
SLO_ALLOWED_FILES = {
    "pr_cycle_time": "script/fleet-watch.py",
    "cold_review": "script/pr-review.sh",
    "body_gate_and_parked": "script/pr-body-gate.py",
    "backlog_floor": "script/check-backlog-floor.sh",
    "size_s_review": "docs/agents/ci-performance.md",
    "checks_latency": ".github/workflows/checks.yml",
    "ci_churn": "script/fleet-watch.py",
}
DEFAULT_SLO_ALLOWED_FILE = "script/fleet-watch.py"

_MODULE_CACHE: dict[str, object | None] = {}


def _load_sibling(name: str, filename: str):
    if name in _MODULE_CACHE:
        return _MODULE_CACHE[name]
    path = SCRIPT_DIR / filename
    if not path.is_file():
        _MODULE_CACHE[name] = None
        return None
    spec = importlib.util.spec_from_file_location(name, str(path))
    if spec is None or spec.loader is None:
        _MODULE_CACHE[name] = None
        return None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    _MODULE_CACHE[name] = mod
    return mod


def _parse_ts(value: str | None) -> dt.datetime | None:
    if not value or not isinstance(value, str):
        return None
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        parsed = dt.datetime.fromisoformat(text)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.astimezone(dt.timezone.utc)


def _format_ts(value: dt.datetime) -> str:
    return value.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _model_family(agent: str | None, model: str | None) -> str | None:
    ug = _load_sibling("_sla_usage_gate", "usage-gate.py")
    if ug is not None:
        if agent and model and hasattr(ug, "model_family"):
            return ug.model_family(agent, model)
        if model and hasattr(ug, "family"):
            return ug.family({"provider": agent or "", "model": model})
    low_m = (model or "").lower()
    low_a = (agent or "").lower()
    if "gemini" in low_m or low_a in ("antigravity", "agy"):
        return "gemini"
    if "grok" in low_m or low_a == "grok":
        return "grok"
    if low_m.startswith("claude") or low_a == "claude":
        return "claude"
    return None


def _counted_comments(comments: list[dict] | None) -> list[dict]:
    rs = _load_sibling("_sla_receipt_state", "receipt-state.py")
    if rs is not None and hasattr(rs, "counted_receipt_comments"):
        return rs.counted_receipt_comments(comments or [])
    return [c for c in (comments or []) if isinstance(c, dict)]


def _first_line(body: str | None) -> str:
    return (body or "").split("\n", 1)[0]


def _label_names(obj: dict) -> set[str]:
    out = set()
    for item in obj.get("labels") or []:
        if isinstance(item, dict) and item.get("name"):
            out.add(str(item["name"]))
        elif isinstance(item, str) and item:
            out.add(item)
    return out


def _unique_keep_order(items: list[str]) -> list[str]:
    seen: set[str] = set()
    out: list[str] = []
    for item in items:
        if not isinstance(item, str):
            continue
        item = item.strip()
        if item and item not in seen:
            seen.add(item)
            out.append(item)
    return out


def github_repo_from_url(url: str) -> str | None:
    text = (url or "").strip().rstrip("/")
    rest = None
    for prefix in GITHUB_URL_PREFIXES:
        if text.startswith(prefix):
            rest = text[len(prefix):]
            break
    if rest is None:
        return None
    if rest.endswith(".git"):
        rest = rest[:-4]
    owner, sep, name = rest.partition("/")
    if not sep or not owner or not name or "/" in name:
        return None
    return f"{owner}/{name}"


def github_repo_from_origin(path: str) -> str | None:
    if not path or not os.path.isdir(path):
        return None
    try:
        proc = subprocess.run(
            ["git", "-C", path, "config", "--get", "remote.origin.url"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    return github_repo_from_url(proc.stdout)


def iter_repo_root_entries(value):
    """Yield (explicit_repo_or_none, expanded_path) from dict, list, or string repo_roots."""
    if isinstance(value, str) and value.strip():
        yield None, os.path.expanduser(value.strip())
    elif isinstance(value, list):
        for item in value:
            yield from iter_repo_root_entries(item)
    elif isinstance(value, dict):
        for key, item in value.items():
            key_repo = key.strip() if isinstance(key, str) and "/" in key else None
            if isinstance(item, str) and item.strip():
                yield key_repo, os.path.expanduser(item.strip())
            else:
                yield from iter_repo_root_entries(item)


def discover_repos(
    config: dict,
    cli_repos: list[str] | None = None,
    cli_roots: list[str] | None = None,
) -> tuple[list[str], dict[str, str]]:
    """Return (repo_list, repo_to_path) matching fleet-watch.py and check-backlog-floor.sh."""
    repos: list[str] = []
    mapping: dict[str, str] = {}

    def add_root_value(val):
        for key_repo, path in iter_repo_root_entries(val):
            repo = key_repo or github_repo_from_origin(path)
            if not repo:
                continue
            if repo not in mapping:
                mapping[repo] = path
                repos.append(repo)

    for item in (cli_roots or []):
        repo_part, sep, path_part = item.partition("=")
        if sep and repo_part.strip() and path_part.strip():
            r = repo_part.strip()
            p = os.path.expanduser(path_part.strip())
            mapping[r] = p
            repos.append(r)

    if isinstance(config, dict):
        add_root_value(config.get("repo_roots"))
        for section in ("issue_scan", "babysit"):
            block = config.get(section)
            if isinstance(block, dict):
                add_root_value(block.get("repo_roots"))
        for section in ("issue_scan", "pr_watch"):
            block = config.get(section)
            if isinstance(block, dict) and isinstance(block.get("repos"), list):
                repos.extend(r for r in block["repos"] if isinstance(r, str))

    if cli_repos:
        repos.extend(cli_repos)

    return _unique_keep_order(repos), mapping


def default_config_path() -> str:
    env_cfg = os.environ.get("FLEET_WATCH_CONFIG", "")
    if env_cfg:
        return os.path.expanduser(env_cfg)
    for candidate in (
        "~/.claude/state/fleet-watch-elon.json",
        "~/.config/fleet-watch/config.json",
    ):
        path = os.path.expanduser(candidate)
        if os.path.isfile(path) and os.access(path, os.R_OK):
            return path
    return ""


def default_fleet_state_path() -> str:
    env_state = os.environ.get("FLEET_WATCH_STATE", "")
    if env_state:
        return os.path.expanduser(env_state)
    for candidate in (
        "~/.local/state/agent-team/fleet-watch.state.json",
        "~/.claude/state/fleet-watch-elon.state.json",
        "~/.local/state/fleet-watch/state.json",
    ):
        path = os.path.expanduser(candidate)
        if os.path.isfile(path) and os.access(path, os.R_OK):
            return path
    return ""


def load_json_object(path: str, *, required: bool = False) -> dict:
    if not path:
        if required:
            raise ValueError("missing required JSON file path")
        return {}
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError) as exc:
        if required:
            raise ValueError(f"cannot read JSON {path}: {exc}") from exc
        return {}
    if not isinstance(data, dict):
        if required:
            raise ValueError(f"JSON {path} must be an object")
        return {}
    return data


def _merged_tickets_files(path: str) -> list[str]:
    if not path or not os.path.isdir(path):
        return []
    try:
        proc = subprocess.run(
            ["git", "-C", path, "ls-tree", "-r", "--name-only", "origin/main", "docs/intent"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return []
    if proc.returncode != 0:
        return []
    return sorted(line.strip() for line in proc.stdout.splitlines() if TICKETS_PATH_RE.match(line.strip()))


def _run_gh_json_list(args: list[str], run=subprocess.run) -> list[dict]:
    proc = run(args, capture_output=True, text=True, timeout=60, check=False)
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip()
        raise RuntimeError(f"gh failed ({' '.join(args[:4])}): {err}")
    data = json.loads(proc.stdout or "[]")
    if not isinstance(data, list):
        raise RuntimeError(f"expected JSON list from {' '.join(args[:4])}")
    return [row for row in data if isinstance(row, dict)]


def extract_parked_rework(state: dict, now: dt.datetime) -> list[dict]:
    """Return active parked rework entries from fleet-watch state JSON."""
    parked = state.get("parked") if isinstance(state, dict) else None
    if not isinstance(parked, dict):
        return []
    active: list[dict] = []
    for key, entry in parked.items():
        if not isinstance(entry, dict):
            continue
        reason = str(entry.get("reason") or "")
        if "rework" not in str(key).lower() and "rework" not in reason.lower():
            continue
        until = _parse_ts(entry.get("until"))
        if until is not None and until <= now:
            continue
        active.append({
            "key": str(key),
            "reason": reason,
            "parked_at": entry.get("parked_at"),
        })
    return active


def _drop_closed_pr_entries(state: dict, open_by_repo: dict[str, set[int]]) -> dict:
    """Copy of the fleet state without parked entries whose PR is no longer open (#2891).

    An entry that names no PR, or a repo missing from open_by_repo, cannot be proved closed and stays.
    """
    parked = state.get("parked")
    if not isinstance(parked, dict):
        return state

    def is_closed(entry) -> bool:
        if not isinstance(entry, dict) or not isinstance(entry.get("pr"), int):
            return False
        open_numbers = open_by_repo.get(str(entry.get("repo") or ""))
        return open_numbers is not None and entry["pr"] not in open_numbers

    return {**state, "parked": {key: entry for key, entry in parked.items() if not is_closed(entry)}}


def _closing_issue_numbers(pr: dict, *, include_branch: bool = True) -> set[int]:
    """Extract issue numbers referenced by a PR body, title, and optionally branch name."""
    nums: set[int] = set()
    repo = str(pr.get("repo") or "").lower()
    for text in (str(pr.get("body") or ""), str(pr.get("title") or "")):
        for clause in CLOSING_CLAUSE_RE.findall(text):
            for ref_repo, num_str in ISSUE_REF_RE.findall(clause):
                if ref_repo and repo and ref_repo.lower() != repo:
                    continue
                nums.add(int(num_str))
    if include_branch:
        branch = str(pr.get("headRefName") or "")
        match = BRANCH_ISSUE_RE.search(branch)
        if match:
            raw = match.group(1) or match.group(2)
            if raw:
                nums.add(int(raw))
    return nums


def _fetch_all(fetch, items: list) -> list:
    """Run fetch over items on at most FETCH_WORKERS threads. Results keep the order of items.

    The first failure in that order is raised, and fetches that have not started are cancelled.
    """
    with ThreadPoolExecutor(max_workers=FETCH_WORKERS) as pool:
        return list(pool.map(fetch, items))


def _fetch_issue_labels(repo: str, number: int, run=subprocess.run) -> list[str] | None:
    try:
        proc = run(
            ["gh", "issue", "view", str(number), "--repo", repo, "--json", "labels"],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    try:
        data = json.loads(proc.stdout or "{}")
    except ValueError:
        return None
    if not isinstance(data, dict):
        return None
    return sorted(_label_names(data))


def _fetch_checks_runs(repo: str, run=subprocess.run) -> list[dict]:
    """Recent pull request runs of the Checks workflow. Empty when the repo has none or gh fails."""
    try:
        rows = _run_gh_json_list(
            [
                "gh", "run", "list", "--repo", repo, "--workflow", CHECKS_WORKFLOW,
                "--event", "pull_request", "--limit", str(GH_LIMIT),
                "--json", "headSha,headBranch,status,conclusion,createdAt,updatedAt,attempt",
            ],
            run=run,
        )
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError):
        return []
    return [{**row, "repo": repo} for row in rows if row.get("headSha") and _parse_ts(row.get("createdAt"))]


def _fetch_pr_commits(repo: str, run=subprocess.run) -> dict[int, dict]:
    """Commit count and dates by PR number. Empty when gh fails.

    `gh pr list --json commits` cannot be used: it goes over the GraphQL node limit at 60 PRs.
    """
    owner, _, name = repo.partition("/")
    try:
        proc = run(
            ["gh", "api", "graphql", "-f", f"query={PR_COMMITS_QUERY}", "-f", f"owner={owner}", "-f", f"name={name}"],
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        if proc.returncode != 0:
            return {}
        nodes = json.loads(proc.stdout or "{}")["data"]["repository"]["pullRequests"]["nodes"]
        return {
            node["number"]: {
                "commit_count": node["commits"]["totalCount"],
                "commits": [entry["commit"] for entry in node["commits"]["nodes"] if entry["commit"]],
            }
            for node in nodes
        }
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        return {}


def _runs_of_pr(pr: dict, runs: list[dict]) -> list[dict]:
    """The runs of this PR, or none when a full list may have cut off its first runs."""
    created = _parse_ts(pr.get("createdAt"))
    branch = pr.get("headRefName")
    if created is None or not branch or not runs:
        return []
    if len(runs) >= GH_LIMIT and created < min(_parse_ts(r["createdAt"]) for r in runs):
        return []
    merged = _parse_ts(pr.get("mergedAt"))
    return [
        r for r in runs
        if r.get("headBranch") == branch
        and _parse_ts(r["createdAt"]) >= created
        and (merged is None or _parse_ts(r["createdAt"]) <= merged)
    ]


def _run_orca_json(args: list[str], *, run=subprocess.run) -> dict:
    """Run one Orca CLI JSON command and return its result object, raising on any failure."""
    cmd = shlex.split(os.environ.get("ORCA_CLI_COMMAND") or "orca") + list(args) + ["--json"]
    proc = run(cmd, capture_output=True, text=True, timeout=15, check=False)
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip()
        raise RuntimeError(f"orca failed ({' '.join(args[:2])}): {err}")
    data = json.loads(proc.stdout or "{}")
    if not isinstance(data, dict) or data.get("ok") is False or not isinstance(data.get("result"), dict):
        raise RuntimeError(f"malformed orca reply ({' '.join(args[:2])})")
    return data["result"]


def _orca_pages(args: list[str], list_key: str, *, run=subprocess.run) -> list[dict]:
    """Collect every page of a paginated Orca list command; raise on missing list, truncation, or bad cursor."""
    rows: list[dict] = []
    cursor: str | None = None
    seen: set[str] = set()
    while True:
        page_args = [*args, "--cursor", cursor] if cursor else list(args)
        result = _run_orca_json(page_args, run=run)
        items = result.get(list_key)
        if not isinstance(items, list):
            raise RuntimeError(f"orca reply missing {list_key} list")
        rows.extend(item for item in items if isinstance(item, dict))
        if "page" in result:
            page = result["page"]
            if not isinstance(page, dict) or page.get("hasMore") not in (True, False):
                raise RuntimeError("malformed orca page object")
            cursor = page.get("nextCursor") if page["hasMore"] else None
            if page["hasMore"] and (not isinstance(cursor, str) or not cursor):
                raise RuntimeError("missing nextCursor with hasMore=true")
        else:
            cursor = result.get("nextCursor")
        if cursor is None:
            if result.get("truncated"):
                raise RuntimeError(f"truncated orca {list_key} list")
            return rows
        if not isinstance(cursor, str) or not cursor or cursor in seen:
            raise RuntimeError("invalid or repeated orca pagination cursor")
        seen.add(cursor)


def _worker_repo(worker: dict, roots_cfg: dict, fw) -> str | None:
    if hasattr(fw, "repo_for_worker"):
        repo_name = fw.repo_for_worker(worker, roots_cfg)
        if repo_name:
            return repo_name
    spec = str(worker.get("_task_spec") or "")
    for clause in CLOSING_CLAUSE_RE.findall(spec):
        for ref_repo, _num in ISSUE_REF_RE.findall(clause):
            if ref_repo:
                return ref_repo
    return None


def _fetch_live_workers(
    config: dict | None,
    roots: dict[str, str],
    fw,
    *,
    run=subprocess.run,
) -> tuple[list[dict] | None, bool]:
    """Read Orca worker rows joined with task metadata for ready_supply (#3606).

    Returns (workers, True) on a complete read, or (None, False) on any Orca error so
    fleet-watch.ready_supply fails closed and counts every status:進行中 claim.
    """
    try:
        runs_cfg = config.get("runs") if isinstance(config, dict) else None
        run_ids = (
            [str(r["id"]).strip() for r in runs_cfg if isinstance(r, dict) and isinstance(r.get("id"), str) and r["id"].strip()]
            if isinstance(runs_cfg, list)
            else []
        )
        if not run_ids:
            runs = _orca_pages(["orchestration", "run-list"], "runs", run=run)
            run_ids = [str(r["id"]).strip() for r in runs if isinstance(r, dict) and isinstance(r.get("id"), str) and r["id"].strip()]
        run_ids = _unique_keep_order(run_ids)

        merged_roots = dict(roots or {})
        if isinstance(config, dict):
            for section in ("issue_scan", "babysit"):
                block = config.get(section)
                if isinstance(block, dict) and isinstance(block.get("repo_roots"), dict):
                    for repo_key, path in block["repo_roots"].items():
                        if isinstance(repo_key, str) and isinstance(path, str):
                            merged_roots.setdefault(repo_key, os.path.expanduser(path))
        roots_cfg = {"babysit": {"repo_roots": merged_roots}}

        workers: list[dict] = []
        for run_id in run_ids:
            raw_tasks = _orca_pages(["orchestration", "task-list", "--run", run_id, "--full"], "tasks", run=run)
            tasks = {t["id"]: t for t in raw_tasks if t.get("id")}
            rows = _orca_pages(
                ["orchestration", "worker-list", "--run", run_id, "--include-remote", "--full"],
                "workers",
                run=run,
            )
            for raw in rows:
                row = dict(raw)
                task_id = fw.worker_task_id(row) if hasattr(fw, "worker_task_id") else (row.get("taskId") or row.get("task_id") or "")
                task = tasks.get(task_id) if task_id else None
                title = (
                    (task.get("title") or task.get("task_title") or task.get("display_name"))
                    if isinstance(task, dict)
                    else None
                ) or row.get("title")
                if title and not row.get("_task_title"):
                    row["_task_title"] = title
                if isinstance(task, dict) and isinstance(task.get("spec"), str) and not row.get("_task_spec"):
                    row["_task_spec"] = task["spec"]
                if not row.get("_repo"):
                    repo_name = _worker_repo(row, roots_cfg, fw)
                    if repo_name:
                        row["_repo"] = repo_name
                workers.append(row)

        if hasattr(fw, "deduplicate_workers"):
            workers = fw.deduplicate_workers(workers)
        return workers, True
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError):
        return None, False


def collect_snapshot(
    repos: list[str],
    roots: dict[str, str],
    *,
    floor: int = DEFAULT_FLOOR,
    state_file: str = "",
    now: dt.datetime | None = None,
    run=subprocess.run,
    config: dict | None = None,
) -> dict:
    """Gather live PRs, comments, parked rework count, and disjoint startable backlog supply across repos."""
    now_dt = now or dt.datetime.now(dt.timezone.utc)
    open_prs: list[dict] = []
    merged_prs: list[dict] = []
    merged_tickets: list[str] = []
    issue_label_cache: dict[tuple[str, int], list[str] | None] = {}
    open_by_repo: dict[str, set[int]] = {}
    total_ready = 0

    pr_fields = "number,title,state,isDraft,headRefOid,headRefName,labels,body,createdAt,updatedAt,mergedAt,comments"
    open_pr_fields = pr_fields + ",files"
    fetches: list[tuple] = []
    for repo in repos:
        fetches += [
            (_run_gh_json_list, ["gh", "pr", "list", "--repo", repo, "--state", "open", "--limit", str(GH_LIMIT), "--json", open_pr_fields]),
            (_run_gh_json_list, ["gh", "pr", "list", "--repo", repo, "--state", "merged", "--limit", "100", "--json", pr_fields]),
            (_run_gh_json_list, [
                "gh", "issue", "list", "--repo", repo, "--state", "open",
                "--label", "ready-for-agent", "--limit", str(GH_LIMIT),
                "--json", "number,title,body,labels,assignees",
            ]),
            (_run_gh_json_list, [
                "gh", "issue", "list", "--repo", repo, "--state", "open",
                "--label", CLAIM_LABEL, "--limit", str(GH_LIMIT),
                "--json", "number,title,body,labels",
            ]),
            (_fetch_checks_runs, repo),
            (_fetch_pr_commits, repo),
        ]
    fetched = _fetch_all(lambda item: item[0](item[1], run=run), fetches)
    lists_by_repo = list(zip(repos, fetched[0::6], fetched[1::6], fetched[2::6], fetched[3::6]))
    checks_runs = [row for rows in fetched[4::6] for row in rows]

    for (repo, repo_open, repo_merged, issues, _claimed), repo_runs, commits in zip(lists_by_repo, fetched[4::6], fetched[5::6]):
        for pr in repo_open + repo_merged:
            pr.setdefault("repo", repo)
            pr["checks_runs"] = _runs_of_pr(pr, repo_runs)
            pr.update(commits.get(pr.get("number"), {}))
        for issue in issues:
            num = issue.get("number")
            if isinstance(num, int):
                issue_label_cache[(repo, num)] = sorted(_label_names(issue))
    # A dict, not a set, so each issue is read once and in a stable order.
    missing = list(dict.fromkeys(
        (repo, num)
        for repo, repo_open, repo_merged, _, _ in lists_by_repo
        for pr in repo_open + repo_merged
        for num in sorted(_closing_issue_numbers(pr, include_branch=False))
        if (repo, num) not in issue_label_cache
    ))
    issue_label_cache.update(zip(missing, _fetch_all(lambda key: _fetch_issue_labels(*key, run=run), missing)))

    fw = _load_sibling("_sla_fleet_watch", "fleet-watch.py")
    repo_work: list[tuple[str, list[dict], list[dict], list[dict]]] = []

    for repo, repo_open, repo_merged, issues, claimed_raw in lists_by_repo:
        open_prs.extend(repo_open)
        merged_prs.extend(repo_merged)
        # A list cut off at the limit does not prove that a missing PR is closed.
        if len(repo_open) < GH_LIMIT:
            open_by_repo[repo] = {pr["number"] for pr in repo_open if isinstance(pr.get("number"), int)}

        # Populate closing issue labels so _pr_size matches fleet-watch.py pr_budget_size.
        for pr in repo_open + repo_merged:
            closing_nums = _closing_issue_numbers(pr, include_branch=False)
            if not closing_nums:
                continue
            closing_map: dict[str, list[str]] = {}
            for num in sorted(closing_nums):
                lbls = issue_label_cache[(repo, num)]
                if lbls is not None:
                    closing_map[str(num)] = lbls
            if closing_map:
                pr["closing_issue_labels"] = closing_map

        pr_nums: set[int] = set()
        for pr in repo_open:
            pr_nums.update(_closing_issue_numbers(pr, include_branch=True))

        claimed = [row for row in claimed_raw if CLAIM_LABEL in _label_names(row)]
        eligible: list[dict] = []
        for issue in issues:
            labels = _label_names(issue)
            if "ready-for-agent" not in labels or CLAIM_LABEL in labels or (labels & HOLD_LABELS):
                continue
            if issue.get("assignees"):
                continue
            num = issue.get("number")
            if isinstance(num, int) and num in pr_nums:
                continue
            eligible.append(issue)

        repo_work.append((repo, repo_open, eligible, claimed))

        for path in _merged_tickets_files(roots.get(repo, "")):
            merged_tickets.append(f"{repo}: {path}")

    has_ready_supply = fw is not None and hasattr(fw, "ready_supply")
    workers: list[dict] | None = None
    inventory_ok = False
    if has_ready_supply and any(eligible and claimed for _r, _p, eligible, claimed in repo_work):
        workers, inventory_ok = _fetch_live_workers(config, roots, fw, run=run)

    for repo, repo_open, eligible, claimed in repo_work:
        if has_ready_supply:
            total_ready += fw.ready_supply(
                [(repo, row) for row in eligible],
                lambda _r, _i: False,
                claimed_by_repo={repo: claimed},
                prs_by_repo={repo: repo_open},
                config=config,
                workers=workers,
                inventory_ok=inventory_ok,
            )
        else:
            total_ready += len(eligible)

    fleet_state = load_json_object(state_file, required=False)
    parked_rework = extract_parked_rework(_drop_closed_pr_entries(fleet_state, open_by_repo), now_dt)

    return {
        "repos": repos,
        "open_prs": open_prs,
        "merged_prs": merged_prs,
        "checks_runs": checks_runs,
        "parked_rework": parked_rework,
        "backlog": {
            "supply": total_ready,
            "floor": floor,
            "merged_tickets": merged_tickets,
        },
    }


_SIZE_RANK = {"S": 0, "M": 1, "L": 2}


def _size_from_labels(labels: set[str]) -> str:
    if "size:L" in labels:
        return "L"
    if "size:S" in labels:
        return "S"
    return "M"


def _pr_size(pr: dict) -> str:
    """Resolve PR size (S/M/L) from closing issues first (largest wins), else PR labels, defaulting to M."""
    closing_map = pr.get("closing_issue_labels")
    if isinstance(closing_map, dict) and closing_map:
        sizes: list[str] = []
        for raw_labels in closing_map.values():
            if isinstance(raw_labels, (list, set, tuple)):
                sizes.append(_size_from_labels({str(x) for x in raw_labels}))
        if sizes:
            return max(sizes, key=lambda s: _SIZE_RANK[s])

    issue_labels = pr.get("issue_labels")
    if isinstance(issue_labels, list) and issue_labels:
        sizes = []
        for entry in issue_labels:
            if isinstance(entry, (list, set, tuple)):
                sizes.append(_size_from_labels({str(x) for x in entry}))
        if sizes:
            return max(sizes, key=lambda s: _SIZE_RANK[s])

    pr_labels = _label_names(pr)
    if pr_labels & {"size:L", "size:M", "size:S"}:
        return _size_from_labels(pr_labels)
    return "M"


def _latest_progress_at(pr: dict) -> dt.datetime | None:
    candidates: list[dt.datetime] = []
    for key in ("createdAt", "updatedAt"):
        parsed = _parse_ts(pr.get(key))
        if parsed is not None:
            candidates.append(parsed)
    for comment in pr.get("comments") or []:
        if not isinstance(comment, dict):
            continue
        first = _first_line(comment.get("body"))
        if RECEIPT_HEAD_RE.match(first):
            parsed = _parse_ts(comment.get("createdAt"))
            if parsed is not None:
                candidates.append(parsed)
    return max(candidates) if candidates else None


def _receipt_events(pr: dict, head: str) -> tuple[list[tuple[dt.datetime, dict]], list[tuple[dt.datetime, dict, str | None]]]:
    checks_pass: list[tuple[dt.datetime, dict]] = []
    reviews: list[tuple[dt.datetime, dict, str | None]] = []
    for comment in _counted_comments(pr.get("comments")):
        first = _first_line(comment.get("body"))
        match = RECEIPT_HEAD_RE.match(first)
        if not match or match.group("head") != head:
            continue
        ts = _parse_ts(comment.get("createdAt"))
        if ts is None:
            continue
        label = match.group("label")
        status = match.group("status")
        if label == "Checks" and status == "PASS":
            checks_pass.append((ts, comment))
        elif label == "Review" and status in ("PASS", "FAIL"):
            model_match = MODEL_TAG_RE.search(first)
            model = model_match.group(1) if model_match else None
            if model and model != "none":
                reviews.append((ts, comment, model))
    checks_pass.sort(key=lambda pair: pair[0])
    reviews.sort(key=lambda pair: pair[0])
    return checks_pass, reviews


def _builder_family(pr: dict) -> str | None:
    builders = BUILDER_LINE_RE.findall(str(pr.get("body") or ""))
    if not builders:
        return None
    agent, model = builders[-1]
    return _model_family(agent, model)


def _awaiting_owner_merge(pr: dict) -> bool:
    """True when only the owner's merge is left (#2890).

    Either Checks, cold Review and Verdict all pass at the current head, or the PR carries the
    `owner` label. A FAIL as the newest receipt of any kind at the head always means more work.
    """
    rs = _load_sibling("_sla_receipt_state", "receipt-state.py")
    head = str(pr.get("headRefOid") or "")
    if rs is None or not head:
        return False
    comments = rs.counted_receipt_comments(pr.get("comments"))
    kinds = [rs.newest_receipt_kind(comments, label, head) for label in ("Checks", "Review", "Verdict")]
    if "FAIL" in kinds:
        return False
    if OWNER_LABEL in _label_names(pr):
        return True
    return kinds == ["PASS"] * 3 and rs.cold_review_passed(comments, head)


def _evaluate_cycle_time(
    open_prs: list[dict],
    now: dt.datetime,
    size_s_minutes: float,
    size_m_minutes: float,
) -> dict:
    breaches: list[dict] = []
    awaiting_owner = 0
    for pr in open_prs:
        if pr.get("state", "OPEN") != "OPEN" or pr.get("isDraft"):
            continue
        if _awaiting_owner_merge(pr):
            awaiting_owner += 1
            continue
        size = _pr_size(pr)
        if size == "S":
            limit = size_s_minutes
        elif size == "M":
            limit = size_m_minutes
        else:
            continue
        last_progress = _latest_progress_at(pr)
        if last_progress is None:
            continue
        idle_minutes = (now - last_progress).total_seconds() / 60.0
        if idle_minutes > limit:
            breaches.append({
                "repo": pr.get("repo", ""),
                "pr": pr.get("number"),
                "size": size,
                "idle_minutes": round(idle_minutes, 1),
                "limit_minutes": limit,
            })
    return {
        "id": "pr_cycle_time",
        "name": "PR cycle time",
        "status": "BREACH" if breaches else "PASS",
        "severity": SLO_SEVERITY["pr_cycle_time"],
        "metrics": {
            "open_prs_checked": len([p for p in open_prs if p.get("state", "OPEN") == "OPEN" and not p.get("isDraft")]),
            "awaiting_owner_merge": awaiting_owner,
            "size_s_limit_minutes": size_s_minutes,
            "size_m_limit_minutes": size_m_minutes,
            "breach_count": len(breaches),
        },
        "breaches": breaches,
    }


def _evaluate_cold_review(
    open_prs: list[dict],
    now: dt.datetime,
    review_sla_minutes: float,
) -> dict:
    breaches: list[dict] = []
    durations: list[float] = []
    for pr in open_prs:
        if pr.get("state", "OPEN") != "OPEN" or pr.get("isDraft"):
            continue
        head = str(pr.get("headRefOid") or "")
        if not head:
            continue
        checks_pass, reviews = _receipt_events(pr, head)
        if checks_pass:
            # Measure against the first Checks: PASS at this head so a rerun after a cold review
            # never triggers a false waiting_for_review breach.
            checks_ts = checks_pass[0][0]
            if reviews:
                first_review_ts = reviews[0][0]
                duration = max(0.0, (first_review_ts - checks_ts).total_seconds() / 60.0)
                durations.append(duration)
                if duration > review_sla_minutes:
                    breaches.append({
                        "kind": "slow_review",
                        "repo": pr.get("repo", ""),
                        "pr": pr.get("number"),
                        "head": head[:12],
                        "duration_minutes": round(duration, 1),
                        "limit_minutes": review_sla_minutes,
                    })
            else:
                waited = (now - checks_ts).total_seconds() / 60.0
                durations.append(waited)
                if waited > review_sla_minutes:
                    breaches.append({
                        "kind": "waiting_for_review",
                        "repo": pr.get("repo", ""),
                        "pr": pr.get("number"),
                        "head": head[:12],
                        "duration_minutes": round(waited, 1),
                        "limit_minutes": review_sla_minutes,
                    })

        # Duplicate same-family review detection on this head.
        fam_counts: dict[str, int] = {}
        builder_fam = _builder_family(pr)
        for _ts, comment, model in reviews:
            rev_fam = _model_family(None, model)
            if not rev_fam:
                continue
            fam_counts[rev_fam] = fam_counts.get(rev_fam, 0) + 1
            body_text = str(comment.get("body") or "")
            if builder_fam and rev_fam == builder_fam and not SAME_FAMILY_FALLBACK_RE.search(body_text):
                breaches.append({
                    "kind": "same_family_as_builder",
                    "repo": pr.get("repo", ""),
                    "pr": pr.get("number"),
                    "head": head[:12],
                    "family": rev_fam,
                    "model": model,
                })
        for fam, count in fam_counts.items():
            if count >= 2:
                breaches.append({
                    "kind": "duplicate_same_family",
                    "repo": pr.get("repo", ""),
                    "pr": pr.get("number"),
                    "head": head[:12],
                    "family": fam,
                    "count": count,
                })

    return {
        "id": "cold_review",
        "name": "Cold review duration and cross-family dedup",
        "status": "BREACH" if breaches else "PASS",
        "severity": SLO_SEVERITY["cold_review"],
        "metrics": {
            "max_duration_minutes": round(max(durations), 1) if durations else 0.0,
            "review_sla_minutes": review_sla_minutes,
            "breach_count": len(breaches),
        },
        "breaches": breaches,
    }


def _has_active_body_gate_bounce(pr: dict) -> bool:
    """True when an open PR has a body-gate failure not cleared by a newer counted Review at head (#3267)."""
    comments = [c for c in (pr.get("comments") or []) if isinstance(c, dict)]
    fails = [c for c in comments if BODY_GATE_FAIL_RE.match(_first_line(c.get("body")))]
    if not fails:
        return False
    fail_times = [_parse_ts(c.get("createdAt")) for c in fails]
    if any(ts is None for ts in fail_times):
        return True
    latest_fail = max(fail_times)
    head = str(pr.get("headRefOid") or "")
    if not head:
        return True
    _checks, reviews = _receipt_events(pr, head)
    return not any(ts > latest_fail for ts, _comment, _model in reviews)


def _evaluate_body_gate_and_parked(open_prs: list[dict], parked_rework: list[dict]) -> dict:
    checked = 0
    bounced_prs: list[dict] = []
    for pr in open_prs:
        if pr.get("state", "OPEN") != "OPEN" or pr.get("isDraft"):
            continue
        checked += 1
        if _has_active_body_gate_bounce(pr):
            bounced_prs.append({"repo": pr.get("repo", ""), "pr": pr.get("number")})

    bounce_rate = (len(bounced_prs) / checked) if checked else 0.0
    breaches: list[dict] = []
    if bounced_prs:
        breaches.append({
            "kind": "body_gate_bounce",
            "count": len(bounced_prs),
            "prs": bounced_prs,
        })
    if parked_rework:
        breaches.append({
            "kind": "parked_rework",
            "count": len(parked_rework),
            "items": parked_rework,
        })

    return {
        "id": "body_gate_and_parked",
        "name": "Body-gate bounce rate and parked rework",
        "status": "BREACH" if breaches else "PASS",
        "severity": SLO_SEVERITY["body_gate_and_parked"],
        "metrics": {
            "open_prs_checked": checked,
            "body_gate_bounces": len(bounced_prs),
            "body_gate_bounce_rate": round(bounce_rate, 4),
            "parked_rework_count": len(parked_rework),
        },
        "breaches": breaches,
    }


def _evaluate_backlog_floor(backlog: dict, default_floor: int) -> dict:
    supply = int(backlog.get("supply", 0))
    floor = int(backlog.get("floor", default_floor))
    tickets = list(backlog.get("merged_tickets") or [])
    breached = supply < floor and bool(tickets)
    breaches = (
        [{"kind": "under_floor_with_tickets", "supply": supply, "floor": floor, "merged_tickets": tickets}]
        if breached
        else []
    )
    return {
        "id": "backlog_floor",
        "name": "Backlog supply floor",
        "status": "BREACH" if breached else "PASS",
        "severity": SLO_SEVERITY["backlog_floor"],
        "metrics": {
            "supply": supply,
            "floor": floor,
            "merged_tickets_count": len(tickets),
        },
        "breaches": breaches,
    }


def _recent_prs(open_prs: list[dict], merged_prs: list[dict], now: dt.datetime) -> list[dict]:
    """Open non-draft PRs, plus PRs merged in the last RECENT_HOURS."""
    cutoff = now - dt.timedelta(hours=RECENT_HOURS)
    recent = [pr for pr in open_prs if pr.get("state", "OPEN") == "OPEN" and not pr.get("isDraft")]
    for pr in merged_prs:
        merged_at = _parse_ts(pr.get("mergedAt"))
        if merged_at is not None and cutoff <= merged_at <= now:
            recent.append(pr)
    return recent


def _receipts(pr: dict) -> list[tuple[dt.datetime, str, str, str]]:
    """Counted receipts at any head as (time, label, status, head), oldest first."""
    out = []
    for comment in _counted_comments(pr.get("comments")):
        match = RECEIPT_HEAD_RE.match(_first_line(comment.get("body")))
        ts = _parse_ts(comment.get("createdAt"))
        if match and ts is not None:
            out.append((ts, match.group("label"), match.group("status"), match.group("head")))
    return sorted(out)


def _comment_count(pr: dict, label: str) -> int:
    comments = [c for c in pr.get("comments") or [] if isinstance(c, dict)]
    return sum(1 for c in comments if _first_line(c.get("body")).startswith(f"{label}:"))


def _checks_run_count(pr: dict) -> int:
    """Checks runs of a PR. A repo may use Actions, receipts or both for one run, so take the larger."""
    receipts = sum(1 for _ts, label, status, _head in _receipts(pr) if label == "Checks" and status != "SKIPPED")
    return max(receipts, len(pr.get("checks_runs") or []))


def _push_times(pr: dict) -> dict[str, dt.datetime]:
    """Known push time by head, oldest first. An Actions run starts at the push."""
    created = _parse_ts(pr.get("createdAt"))
    times: dict[str, dt.datetime] = {}
    for item in pr.get("checks_runs") or []:
        ts = _parse_ts(item.get("createdAt"))
        if ts is not None:
            times[item["headSha"]] = min(ts, times.get(item["headSha"], ts))
    if not times and created and pr.get("headRefOid"):
        # Without runs, only a PR that never moved off its first head has a known push time.
        one_head = {head for _ts, _label, _status, head in _receipts(pr)} <= {pr["headRefOid"]}
        if one_head and all(ts <= created for ts in _commit_times(pr).values()):
            times[pr["headRefOid"]] = created
    return dict(sorted(times.items(), key=lambda item: item[1]))


def _commit_times(pr: dict) -> dict[str, dt.datetime]:
    """Commit time by head, oldest first. Never later than the push, so it cannot invent a late push."""
    times = {c["oid"]: _parse_ts(c.get("committedDate")) for c in pr.get("commits") or [] if c.get("oid")}
    return dict(sorted(((oid, ts) for oid, ts in times.items() if ts), key=lambda item: item[1]))


def _first_passes(pr: dict, label: str) -> dict[str, dt.datetime]:
    """Time of the first PASS of this label by head, from receipts and, for Checks, Actions runs.

    A rerun overwrites updatedAt, so a run with more than one attempt has no known first PASS.
    """
    passes = [(ts, head) for ts, kind, status, head in _receipts(pr) if kind == label and status == "PASS"]
    if label == "Checks":
        for item in pr.get("checks_runs") or []:
            ts = _parse_ts(item.get("updatedAt"))
            if item.get("conclusion") == "success" and ts is not None and (item.get("attempt") or 1) == 1:
                passes.append((ts, item["headSha"]))
    first: dict[str, dt.datetime] = {}
    for ts, head in sorted(passes):
        first.setdefault(head, ts)
    return first


def _share_over_limit(count: int, total: int, limit: float) -> bool:
    """True when total meets MIN_RATE_SAMPLES and count/total is strictly over limit."""
    return total >= MIN_RATE_SAMPLES and Fraction(count, total) > Fraction(str(limit))


def _evaluate_size_s_review(recent_prs: list[dict], now: dt.datetime) -> dict:
    checked = 0
    late: list[dict] = []
    for pr in recent_prs:
        created = _parse_ts(pr.get("createdAt"))
        if created is None or _pr_size(pr) != "S":
            continue
        checked += 1
        ended = _parse_ts(pr.get("mergedAt")) or now
        if not pr.get("mergedAt") and _awaiting_owner_merge(pr):
            # The team is done at its last receipt. Time spent waiting for the owner is not theirs.
            ended = max((r[0] for r in _receipts(pr) if r[3] == pr.get("headRefOid")), default=now)
        minutes = (ended - created).total_seconds() / 60.0
        if minutes > SIZE_S_REVIEW_MINUTES:
            late.append({
                "kind": "size_s_over_limit",
                "repo": pr.get("repo", ""),
                "pr": pr.get("number"),
                "state": "merged" if pr.get("mergedAt") else "open",
                "minutes": round(minutes, 1),
                "limit_minutes": SIZE_S_REVIEW_MINUTES,
                "commits": pr.get("commit_count"),
                "checks_comments": _comment_count(pr, "Checks"),
                "review_comments": _comment_count(pr, "Review"),
                "checks_runs": _checks_run_count(pr),
                "review_checklist": REVIEW_CHECKLIST,
            })
    late.sort(key=lambda b: -b["minutes"])
    share = len(late) / checked if checked else 0.0
    breaches = late if _share_over_limit(len(late), checked, MAX_SIZE_S_OVER_LIMIT_SHARE) else []
    return {
        "id": "size_s_review",
        "name": "size:S structured review trigger",
        "status": "BREACH" if breaches else "PASS",
        "severity": SLO_SEVERITY["size_s_review"],
        "metrics": {
            "size_s_prs_checked": checked,
            "limit_minutes": SIZE_S_REVIEW_MINUTES,
            "over_limit_count": len(late),
            "over_limit_share": round(share, 4),
            "over_limit_share_limit": MAX_SIZE_S_OVER_LIMIT_SHARE,
            "breach_count": len(breaches),
        },
        "late_prs": late,
        "breaches": breaches,
    }


def _evaluate_checks_latency(recent_prs: list[dict], now: dt.datetime) -> dict:
    cutoff = now - dt.timedelta(hours=RECENT_HOURS)
    samples: list[dict] = []
    for pr in recent_prs:
        pushes = _push_times(pr)
        for head, passed in _first_passes(pr, "Checks").items():
            if head in pushes and max(cutoff, pushes[head]) <= passed <= now:
                minutes = (passed - pushes[head]).total_seconds() / 60.0
                samples.append({"repo": pr.get("repo", ""), "pr": pr.get("number"), "head": head[:12], "minutes": minutes})
    samples.sort(key=lambda s: -s["minutes"])
    ordered = [s["minutes"] for s in reversed(samples)]
    median = statistics.median(ordered) if ordered else None
    p95 = ordered[math.ceil(0.95 * len(ordered)) - 1] if ordered else None
    slowest = [{**s, "minutes": round(s["minutes"], 2)} for s in samples[:5]]
    breaches: list[dict] = []
    if len(ordered) >= MIN_RATE_SAMPLES:
        for kind, value, limit in (
            ("median_over_limit", median, CHECKS_MEDIAN_LIMIT_MINUTES),
            ("p95_over_limit", p95, CHECKS_P95_LIMIT_MINUTES),
        ):
            if value > limit:
                breaches.append({"kind": kind, "minutes": round(value, 2), "limit_minutes": limit, "slowest": slowest})
    return {
        "id": "checks_latency",
        "name": "Push to Checks PASS latency",
        "status": "BREACH" if breaches else "PASS",
        "severity": SLO_SEVERITY["checks_latency"],
        "metrics": {
            "samples": len(ordered),
            "median_minutes": None if median is None else round(median, 2),
            "p95_minutes": None if p95 is None else round(p95, 2),
            "median_limit_minutes": CHECKS_MEDIAN_LIMIT_MINUTES,
            "p95_limit_minutes": CHECKS_P95_LIMIT_MINUTES,
        },
        "breaches": breaches,
    }


def _pushes_after_full_pass(pr: dict) -> list[dict]:
    """Pushes that replaced a head with Checks and Review PASS and no Review or Verdict FAIL before the push."""
    pushes = list((_push_times(pr) if pr.get("checks_runs") else _commit_times(pr)).items())
    checks, reviews = _first_passes(pr, "Checks"), _first_passes(pr, "Review")
    fails = [(ts, head) for ts, label, status, head in _receipts(pr) if status == "FAIL" and label != "Checks"]
    wasted = []
    for (head, _pushed), (next_head, next_pushed) in zip(pushes, pushes[1:]):
        if head not in checks or head not in reviews or any(h == head and ts <= next_pushed for ts, h in fails):
            continue
        if next_pushed > max(checks[head], reviews[head]):
            wasted.append({
                "kind": "push_after_full_pass",
                "repo": pr.get("repo", ""),
                "pr": pr.get("number"),
                "passed_head": head[:12],
                "pushed_head": next_head[:12],
            })
    return wasted


def _evaluate_ci_churn(recent_prs: list[dict], checks_runs: list[dict], now: dt.datetime) -> dict:
    cutoff = now - dt.timedelta(hours=RECENT_HOURS)
    breaches: list[dict] = []

    merged_prs = [pr for pr in recent_prs if _parse_ts(pr.get("mergedAt")) is not None]
    counts = [n for n in (_checks_run_count(pr) for pr in merged_prs) if n]
    average = round(statistics.mean(counts), 2) if counts else None
    if len(counts) >= MIN_RATE_SAMPLES and statistics.mean(counts) > MAX_CHECKS_RUNS_PER_PR:
        breaches.append({"kind": "checks_runs_per_pr", "average": average, "limit": MAX_CHECKS_RUNS_PER_PR, "merged_prs": len(counts)})

    finished = [
        r for r in checks_runs
        if r.get("status") == "completed" and cutoff <= (_parse_ts(r.get("createdAt")) or cutoff) <= now
    ]
    cancelled = sum(1 for r in finished if r.get("conclusion") == "cancelled")
    share = cancelled / len(finished) if finished else 0.0
    if len(finished) >= MIN_RATE_SAMPLES and share > MAX_CANCELLED_SHARE:
        breaches.append({"kind": "cancelled_runs", "cancelled": cancelled, "runs": len(finished), "limit_share": MAX_CANCELLED_SHARE})

    wasted = [push for pr in recent_prs for push in _pushes_after_full_pass(pr)]
    merged_count = len(merged_prs)
    push_share = len(wasted) / merged_count if merged_count else 0.0
    if _share_over_limit(len(wasted), merged_count, MAX_PUSH_AFTER_PASS_SHARE):
        breaches.extend(wasted)
    return {
        "id": "ci_churn",
        "name": "CI churn and pushes after a full PASS",
        "status": "BREACH" if breaches else "PASS",
        "severity": SLO_SEVERITY["ci_churn"],
        "metrics": {
            "merged_prs": merged_count,
            "merged_prs_with_checks": len(counts),
            "average_checks_runs": average,
            "average_limit": MAX_CHECKS_RUNS_PER_PR,
            "pushes_after_full_pass": len(wasted),
            "pushes_after_full_pass_share": round(push_share, 4),
            "pushes_after_full_pass_share_limit": MAX_PUSH_AFTER_PASS_SHARE,
            "finished_runs": len(finished),
            "cancelled_share": round(share, 4),
            "cancelled_share_limit": MAX_CANCELLED_SHARE,
        },
        "pushes_after_full_pass": wasted,
        "breaches": breaches,
    }


def evaluate_slos(
    snapshot: dict,
    *,
    now: dt.datetime | None = None,
    size_s_minutes: float = DEFAULT_SIZE_S_MINUTES,
    size_m_minutes: float = DEFAULT_SIZE_M_MINUTES,
    review_sla_minutes: float = DEFAULT_REVIEW_SLA_MINUTES,
    floor: int = DEFAULT_FLOOR,
) -> dict:
    """Evaluate all seven hard SLOs against a snapshot dict."""
    now_dt = now or dt.datetime.now(dt.timezone.utc)
    open_prs = list(snapshot.get("open_prs") or [])
    recent_prs = _recent_prs(open_prs, list(snapshot.get("merged_prs") or []), now_dt)
    parked = list(snapshot.get("parked_rework") or [])
    backlog = dict(snapshot.get("backlog") or {})

    slos = [
        _evaluate_cycle_time(open_prs, now_dt, size_s_minutes, size_m_minutes),
        _evaluate_cold_review(open_prs, now_dt, review_sla_minutes),
        _evaluate_body_gate_and_parked(open_prs, parked),
        _evaluate_backlog_floor(backlog, floor),
        _evaluate_size_s_review(recent_prs, now_dt),
        _evaluate_checks_latency(recent_prs, now_dt),
        _evaluate_ci_churn(recent_prs, list(snapshot.get("checks_runs") or []), now_dt),
    ]
    return {
        "checked_at": _format_ts(now_dt),
        "repos": list(snapshot.get("repos") or []),
        "ok": all(s["status"] == "PASS" for s in slos),
        "slos": slos,
    }


def _median_or_none(values: list[float]) -> float | None:
    if not values:
        return None
    return round(float(statistics.median(values)), 1)


def build_weekly_report(snapshot: dict, *, now: dt.datetime | None = None, days: int = 7) -> dict:
    """Compute a rolling 7-day median report across merged PRs in snapshot."""
    now_dt = now or dt.datetime.now(dt.timezone.utc)
    cutoff = now_dt - dt.timedelta(days=days)
    cycle_s: list[float] = []
    cycle_m: list[float] = []
    cycle_all: list[float] = []
    review_durations: list[float] = []
    duplicate_reviews = 0
    bounces = 0
    sample_size = 0

    for pr in snapshot.get("merged_prs") or []:
        merged_at = _parse_ts(pr.get("mergedAt"))
        if merged_at is None or merged_at < cutoff or merged_at > now_dt:
            continue
        sample_size += 1
        created_at = _parse_ts(pr.get("createdAt"))
        if created_at is not None and merged_at >= created_at:
            cycle_min = (merged_at - created_at).total_seconds() / 60.0
            cycle_all.append(cycle_min)
            size = _pr_size(pr)
            if size == "S":
                cycle_s.append(cycle_min)
            elif size == "M":
                cycle_m.append(cycle_min)

        head = str(pr.get("headRefOid") or "")
        if head:
            checks_pass, reviews = _receipt_events(pr, head)
            if checks_pass and reviews:
                review_durations.append(max(0.0, (reviews[0][0] - checks_pass[0][0]).total_seconds() / 60.0))
            fam_counts: dict[str, int] = {}
            for _ts, _c, model in reviews:
                fam = _model_family(None, model)
                if fam:
                    fam_counts[fam] = fam_counts.get(fam, 0) + 1
            if any(c >= 2 for c in fam_counts.values()):
                duplicate_reviews += 1

        comments = pr.get("comments") or []
        if any(BODY_GATE_FAIL_RE.match(_first_line(c.get("body"))) for c in comments if isinstance(c, dict)):
            bounces += 1

    backlog = snapshot.get("backlog") or {}
    return {
        "generated_at": _format_ts(now_dt),
        "window_days": days,
        "sample_size": sample_size,
        "medians": {
            "cycle_minutes_all": _median_or_none(cycle_all),
            "cycle_minutes_size_s": _median_or_none(cycle_s),
            "cycle_minutes_size_m": _median_or_none(cycle_m),
            "cold_review_minutes": _median_or_none(review_durations),
        },
        "duplicate_same_family_reviews": duplicate_reviews,
        "body_gate_bounce_rate": round(bounces / sample_size, 4) if sample_size else 0.0,
        "parked_rework_count": len(snapshot.get("parked_rework") or []),
        "backlog_supply": int(backlog.get("supply", 0)),
    }


def _find_open_regression_issue(issue_repo: str, title: str, run=subprocess.run) -> int | None:
    proc = run(
        [
            "gh", "issue", "list", "--repo", issue_repo, "--state", "open",
            "--limit", "50", "--search", f'"{title}" in:title', "--json", "number,title",
        ],
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"gh issue list failed: {(proc.stderr or proc.stdout).strip()}")
    rows = json.loads(proc.stdout or "[]")
    if not isinstance(rows, list):
        return None
    for row in rows:
        if isinstance(row, dict) and str(row.get("title") or "").strip() == title:
            num = row.get("number")
            if isinstance(num, int):
                return num
    return None


def _hide_other_repos(text: str, report: dict, issue_repo: str) -> str:
    """Replace the names of other repos, because the issue repo is public."""
    for repo in report.get("repos") or []:
        if repo != issue_repo:
            text = re.sub(rf"{re.escape(repo)}(?![\w-])", OTHER_REPO, text)
    return text


def _size_s_review_lines(slo: dict) -> str:
    """One line per slow size:S PR, for the review issue and its follow-up comments."""
    lines = []
    for breach in slo["breaches"]:
        commits = "unknown" if breach["commits"] is None else breach["commits"]
        lines.append(
            f"- {breach['repo']}#{breach['pr']} ({breach['state']}): {breach['minutes']} minutes "
            f"(limit {breach['limit_minutes']}), commits {commits}, Checks comments {breach['checks_comments']}, "
            f"Review comments {breach['review_comments']}, Checks runs {breach['checks_runs']}"
        )
    return "\n".join(lines)


def _regression_issue_body(slo: dict, streak: int, checked_at: str) -> str:
    if slo["id"] == "size_s_review":
        details = _size_s_review_lines(slo)
        acceptance = "".join(f"- [ ] {key}: {question}\n" for key, question in REVIEW_CHECKLIST.items())
    else:
        details = f"```json\n{json.dumps(slo.get('breaches') or [], indent=2)}\n```"
        acceptance = (
            f"- [ ] `{slo['id']}` returns to PASS under `python3 script/check-pipeline-sla.py --check`\n"
            "- [ ] Regression test verifies the failure path returns non-zero on breach without filing duplicate issues\n"
        )
    allowed_file = SLO_ALLOWED_FILES.get(slo["id"], DEFAULT_SLO_ALLOWED_FILE)
    if pathlib.PurePosixPath(str(allowed_file).strip().replace("\\", "/")).name == "check-pipeline-sla.py":
        raise ValueError(f"SLO {slo['id']!r} must not target script/check-pipeline-sla.py")
    return (
        f"Automated SLA watchdog filed this issue after {streak} consecutive breaches "
        f"of `{slo['id']}` (last checked {checked_at}).\n\n"
        f"Cause: incident\n"
        f"Evidence: SLA watchdog breach `{slo['id']}` (streak {streak}, checked {checked_at})\n"
        f"Metrics: `{json.dumps(slo.get('metrics') or {})}`\n\n"
        f"{details}\n\n"
        f"## Acceptance\n{acceptance}\n"
        "## Out of scope\n"
        "Unrelated pipeline changes outside the breaching SLO.\n\n"
        "## Verify\n"
        "bash script/checks-local.sh\n"
        "python3 script/check-pipeline-sla.py --check\n\n"
        "## Allowed files\n"
        f"- {allowed_file}\n\n"
        "Grill approved: automated SLA regression watchdog (#2751).\n"
    )


def _save_state_atomic(path: str, state: dict) -> None:
    target = pathlib.Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(dir=str(target.parent), prefix=".pipeline-sla-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(state, fh, indent=2)
            fh.write("\n")
        os.replace(tmp_name, target)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def _comment_on_issue(issue: int, body: str, issue_repo: str, run=subprocess.run) -> None:
    proc = run(
        ["gh", "issue", "comment", str(issue), "--repo", issue_repo, "--body", body],
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"gh issue comment failed for #{issue}: {(proc.stderr or proc.stdout).strip()}")


def file_regressions(
    report: dict,
    *,
    issue_repo: str = DEFAULT_ISSUE_REPO,
    state_path: str = "",
    repeat_threshold: int = DEFAULT_REPEAT_THRESHOLD,
    dry_run: bool = False,
    run=subprocess.run,
) -> list[dict]:
    """Idempotently file deduplicated P0/P1 issues on repeated SLO breaches.

    size_s_review names PRs, not a trend, so it files on the first breach and reports a PR once while
    it stays over the limit: in a new issue, or as a comment on the open one.
    """
    resolved_state = state_path or os.path.expanduser("~/.claude/state/pipeline-sla-state.json")
    state = load_json_object(resolved_state, required=False)
    streaks = state.setdefault("streaks", {})
    if not isinstance(streaks, dict):
        streaks = {}
        state["streaks"] = streaks

    actions: list[dict] = []
    try:
        for slo in report.get("slos") or []:
            slo_id = slo["id"]
            is_review = slo_id == "size_s_review"
            if slo["status"] == "PASS":
                streaks[slo_id] = 0
                if is_review:
                    known = state.get("reviewed_prs")
                    known = known if isinstance(known, list) else []
                    late_keys = {f"{b['repo']}#{b['pr']}" for b in slo.get("late_prs") or []}
                    state["reviewed_prs"] = [key for key in known if key in late_keys]
                continue
            streak = int(streaks.get(slo_id, 0)) + 1
            streaks[slo_id] = streak
            if is_review:
                known = state.get("reviewed_prs")
                known = known if isinstance(known, list) else []
                keys = [f"{b['repo']}#{b['pr']}" for b in slo["breaches"]]
                state["reviewed_prs"] = [key for key in keys if key in known]
                new = [b for b, key in zip(slo["breaches"], keys) if key not in known]
                if not new:
                    actions.append({"slo": slo_id, "action": "deduplicated", "streak": streak})
                    continue
                slo = {**slo, "breaches": new}
            elif streak < repeat_threshold:
                actions.append({"slo": slo_id, "action": "streak_incremented", "streak": streak})
                continue

            title = SLO_TITLES[slo_id]
            severity = SLO_SEVERITY[slo_id]
            existing = _find_open_regression_issue(issue_repo, title, run=run)
            if existing is not None and is_review:
                if not dry_run:
                    text = f"More size:S PRs over the limit (last checked {report.get('checked_at', '')}):\n\n{_size_s_review_lines(slo)}\n"
                    _comment_on_issue(existing, _hide_other_repos(text, report, issue_repo), issue_repo, run=run)
                    state["reviewed_prs"] = keys
                actions.append({
                    "slo": slo_id, "action": "would_update" if dry_run else "updated",
                    "issue": existing, "prs": len(new), "streak": streak,
                })
                continue
            if existing is not None:
                actions.append({"slo": slo_id, "action": "deduplicated", "issue": existing, "streak": streak})
                continue
            if dry_run:
                actions.append({"slo": slo_id, "action": "would_file", "severity": severity, "title": title, "streak": streak})
                continue

            body = _hide_other_repos(_regression_issue_body(slo, streak, report.get("checked_at", "")), report, issue_repo)
            proc = run(
                [
                    "gh", "issue", "create", "--repo", issue_repo,
                    "--title", title,
                    "--label", severity,
                    "--label", "ready-for-agent",
                    "--label", "role:ops",
                    "--label", "size:S",
                    "--body", body,
                ],
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            if proc.returncode != 0:
                raise RuntimeError(f"gh issue create failed for {slo_id}: {(proc.stderr or proc.stdout).strip()}")
            if is_review:
                state["reviewed_prs"] = keys
            actions.append({
                "slo": slo_id,
                "action": "filed",
                "severity": severity,
                "url": (proc.stdout or "").strip(),
                "streak": streak,
            })
    finally:
        if not dry_run:
            _save_state_atomic(resolved_state, state)
    return actions


def _human_report_items(slo: dict) -> list[dict]:
    items = list(slo["breaches"])
    for key, kind in (("late_prs", "size_s_over_limit"), ("pushes_after_full_pass", "push_after_full_pass")):
        if slo.get(key) and not any(item.get("kind") == kind for item in items):
            items.extend(slo[key])
    return items


def format_human_check(report: dict, actions: list[dict] | None = None) -> str:
    lines = [f"Pipeline SLA ({report['checked_at']}): {'PASS' if report['ok'] else 'BREACH'}"]
    for slo in report["slos"]:
        lines.append(
            f"  [{slo['status']}] {slo['id']} ({slo['severity']}): "
            f"{slo['name']} metrics={json.dumps(slo['metrics'], sort_keys=True)}"
        )
        for item in _human_report_items(slo)[:5]:
            lines.append(f"    - {json.dumps(item, sort_keys=True)}")
    if actions:
        lines.append("Regression actions:")
        for action in actions:
            lines.append(f"  - {json.dumps(action, sort_keys=True)}")
    return "\n".join(lines)


def format_human_weekly(weekly: dict) -> str:
    med = weekly["medians"]
    return "\n".join([
        f"Pipeline SLA weekly report ({weekly['window_days']}d ending {weekly['generated_at']})",
        f"  merged PR sample: {weekly['sample_size']}",
        f"  median cycle (all / S / M): {med['cycle_minutes_all']} / {med['cycle_minutes_size_s']} / {med['cycle_minutes_size_m']} min",
        f"  median cold review: {med['cold_review_minutes']} min",
        f"  duplicate same-family reviews: {weekly['duplicate_same_family_reviews']}",
        f"  body-gate bounce rate: {weekly['body_gate_bounce_rate']}",
        f"  parked rework count: {weekly['parked_rework_count']}",
        f"  backlog supply: {weekly['backlog_supply']}",
    ])


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Live pipeline SLA watchdog and weekly velocity reporter.")
    parser.add_argument("--check", action="store_true", help="Evaluate all seven hard SLOs (exit 1 on breach).")
    parser.add_argument("--weekly", action="store_true", help="Print 7-day rolling median report.")
    parser.add_argument("--file-regressions", action="store_true", help="Idempotently file P0/P1 issues on repeated breaches.")
    parser.add_argument("--json", action="store_true", dest="json_only", help="Print JSON only.")
    parser.add_argument("--dry-run", action="store_true", help="Preview --file-regressions without creating issues.")
    parser.add_argument("--config", default="", help="Fleet-watch config JSON path.")
    parser.add_argument("--repo", action="append", default=[], help="Repo owner/name (repeatable).")
    parser.add_argument("--root", action="append", default=[], help="Repo root owner/name=/path (repeatable).")
    parser.add_argument("--snapshot", default="", help="Offline snapshot JSON file (bypasses gh).")
    parser.add_argument("--state-file", default="", help="Fleet-watch state JSON path for parked rework.")
    parser.add_argument("--sla-state-file", default="", help="Local streak state JSON for --file-regressions.")
    parser.add_argument("--issue-repo", default=DEFAULT_ISSUE_REPO, help="Target repo for regression issues.")
    parser.add_argument("--floor", type=int, default=None, help="Backlog supply floor (default work_order.ready_floor, else 12).")
    parser.add_argument("--size-s-minutes", type=float, default=DEFAULT_SIZE_S_MINUTES)
    parser.add_argument("--size-m-minutes", type=float, default=DEFAULT_SIZE_M_MINUTES)
    parser.add_argument("--review-sla-minutes", type=float, default=DEFAULT_REVIEW_SLA_MINUTES)
    parser.add_argument("--repeat-threshold", type=int, default=DEFAULT_REPEAT_THRESHOLD)
    parser.add_argument("--now", default="", help="Override current UTC timestamp (ISO 8601).")
    return parser


def main(argv: list[str] | None = None) -> int:
    args = _build_parser().parse_args(argv)
    if not (args.check or args.weekly or args.file_regressions):
        args.check = True

    now = _parse_ts(args.now) if args.now else dt.datetime.now(dt.timezone.utc)
    if args.now and now is None:
        print(f"check-pipeline-sla: invalid --now timestamp: {args.now}", file=sys.stderr)
        return 2

    resolved_floor = DEFAULT_FLOOR if args.floor is None else args.floor
    try:
        if args.snapshot:
            snapshot = load_json_object(args.snapshot, required=True)
            snap_backlog = snapshot.get("backlog") if isinstance(snapshot.get("backlog"), dict) else {}
            if args.floor is None and isinstance(snap_backlog.get("floor"), int) and not isinstance(snap_backlog.get("floor"), bool):
                resolved_floor = snap_backlog["floor"]
        else:
            if (args.repo or args.root) and not args.config:
                cfg = {}
            else:
                cfg_path = args.config or default_config_path()
                cfg = load_json_object(cfg_path, required=bool(args.config))
            repos, roots = discover_repos(cfg, cli_repos=args.repo, cli_roots=args.root)
            if not repos:
                print("check-pipeline-sla: no repos discovered from config or --repo/--root", file=sys.stderr)
                return 2
            work_order = cfg.get("work_order") if isinstance(cfg.get("work_order"), dict) else {}
            issue_scan = cfg.get("issue_scan") if isinstance(cfg.get("issue_scan"), dict) else {}
            if "backlog_floor" in work_order:
                print(
                    "check-pipeline-sla: warning: work_order.backlog_floor is removed; use work_order.ready_floor instead (ignoring old value)",
                    file=sys.stderr,
                )
            if "backlog_refill_target" in issue_scan:
                print(
                    "check-pipeline-sla: warning: issue_scan.backlog_refill_target is removed; refill target is ready_floor + min_active (ignoring old value)",
                    file=sys.stderr,
                )
            cfg_floor = work_order.get("ready_floor")
            if args.floor is None and isinstance(cfg_floor, int) and not isinstance(cfg_floor, bool) and cfg_floor >= 0:
                resolved_floor = cfg_floor
            state_file = args.state_file or default_fleet_state_path()
            snapshot = collect_snapshot(repos, roots, floor=resolved_floor, state_file=state_file, now=now, config=cfg)
    except (ValueError, RuntimeError, OSError, subprocess.SubprocessError) as exc:
        print(f"check-pipeline-sla: {exc}", file=sys.stderr)
        return 2

    if args.weekly and not args.check and not args.file_regressions:
        weekly = build_weekly_report(snapshot, now=now)
        if args.json_only:
            print(json.dumps(weekly, indent=2))
        else:
            print(format_human_weekly(weekly))
            print(json.dumps(weekly, indent=2))
        return 0

    report = evaluate_slos(
        snapshot,
        now=now,
        size_s_minutes=args.size_s_minutes,
        size_m_minutes=args.size_m_minutes,
        review_sla_minutes=args.review_sla_minutes,
        floor=resolved_floor,
    )
    actions: list[dict] = []
    if args.file_regressions:
        try:
            actions = file_regressions(
                report,
                issue_repo=args.issue_repo,
                state_path=args.sla_state_file,
                repeat_threshold=args.repeat_threshold,
                dry_run=args.dry_run,
            )
        except (ValueError, RuntimeError, OSError, subprocess.SubprocessError) as exc:
            print(f"check-pipeline-sla: {exc}", file=sys.stderr)
            return 2

    payload = dict(report)
    if actions:
        payload["regression_actions"] = actions
    if args.weekly:
        payload["weekly"] = build_weekly_report(snapshot, now=now)

    if args.json_only:
        print(json.dumps(payload, indent=2))
    else:
        print(format_human_check(report, actions=actions))
        if args.weekly:
            print(format_human_weekly(payload["weekly"]))
        print(json.dumps(payload, indent=2))
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
