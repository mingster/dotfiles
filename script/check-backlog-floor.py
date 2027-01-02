#!/usr/bin/env python3
"""Read-only backlog floor audit checker across configured repos.

Scans ALL open issues and open pull requests via paginated GitHub API calls,
joins live Orca workers across all Runs (local and remote, matching
script/fleet-watch.py's projection.host.id and remote server-row schema), and
reports three actionable lists:
  1. stale_in_progress: status:進行中 issues with no open PR and no live worker
  2. unlabeled_ready_candidates: unblocked, unheld open issues missing ready-for-agent
  3. newly_unblockable: blocked issues whose Blocked by refs are all closed/merged

Exit codes:
  0: no actionable gaps found
  1: one or more actionable gaps found
  2: usage, config, gh, Orca (including ok: false), or unexpected error
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import subprocess
import sys
from pathlib import Path
from typing import Any, Callable, Iterable

CLAIM_LABEL = "status:\u9032\u884c\u4e2d"
DECISION_LABEL = "status:\u7b49\u4f60\u6c7a\u5b9a"
READY_LABEL = "ready-for-agent"
BLOCKED_LABEL = "blocked"

EXCLUDED_LABELS = frozenset((
    "tracking",
    "owner",
    BLOCKED_LABEL,
    "deferred",
    "ready-for-human",
    DECISION_LABEL,
))
HOLD_LABELS = frozenset((
    "needs-triage",
    "needs-elon",
    "needs-redesign",
))

_FINISHED_WORKER_STATES = frozenset((
    "succeeded",
    "completed",
    "failed",
    "cancelled",
    "released",
    "abandoned",
    "stopped",
))
_LIVE_REMOTE_WORKER_STATES = frozenset(("ready", "starting", "running", "active"))

GITHUB_URL_PREFIXES = (
    "git@github.com:",
    "ssh://git@github.com/",
    "git://github.com/",
    "https://github.com/",
    "http://github.com/",
)

_CLOSING_CLAUSE_RE = re.compile(
    r"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?|refs?)\b:?\s+"
    r"((?:[\w.-]+/[\w.-]+)?#\d+(?:\s*(?:,|and)\s*(?:[\w.-]+/[\w.-]+)?#\d+)*)",
    re.I,
)
_PR_ISSUE_REF_RE = re.compile(r"(?:([\w.-]+/[\w.-]+))?#(\d+)(?!\d)")
_PR_BRANCH_ISSUE_RE = re.compile(
    r"(?:^|/)(?:[bw](\d+)(?:r\d+)?$|issue-(\d+)(?:[-_/].*)?$)",
    re.I,
)

_BLOCKED_BY_LINE_RE = re.compile(
    r"^\s*(?:[-*]\s+)?blocked by\b:?(?!\s+red gate\b)(.*)$", re.I
)
_RED_GATE_RE = re.compile(r"^\s*(?:[-*]\s+)?blocked by\s+red gate\b", re.I)
_BLOCKED_BY_HEADING_RE = re.compile(r"^#{1,6}\s*blocked by\b:?(.*)$", re.I)
_ANY_HEADING_RE = re.compile(r"^#{1,6}\s")
_ISSUE_REF_RE = re.compile(r"(?:([\w.-]+/[\w.-]+))?#(\d+)\b")
_HUMAN_GATE_RE = re.compile(
    r"\b(?:owner|elon|approv(?:al|als|e|ed|es|ing)|sign(?:ed|s|ing)?[- ]?off|"
    r"written (?:answer|reply|confirmation|consent)|in writing|by hand)\b",
    re.I,
)

_SPEC_REFS_LINE_RE = re.compile(r"^(?:Issues|Refs):?\s.*$", re.M)
_SPEC_REPO_HINT_RE = re.compile(
    r"(?:--repo\s+|github\.com/)([\w.-]+/[\w.-]+)", re.I
)
_WORKER_BRANCH_ISSUE_RE = re.compile(r"(?:^|/)[bw]([0-9]+)(?:r\d+)?$", re.I)
_WORKSPACES_REPO_RE = re.compile(r"/orca/workspaces/([^/]+)/", re.I)

DEFAULT_TIMEOUT_SECONDS = 60


class CheckerError(RuntimeError):
    """Raised for any operational error that must exit 2."""


class GitHubNotFoundError(CheckerError):
    """Raised when gh api returns HTTP 404 or 410 for a requested object."""


_NOT_FOUND_STATUSES = frozenset(("404", "410"))
_NOT_FOUND_PHRASE_RE = re.compile(r"\b(?:404\s+not\s+found|410\s+gone)\b", re.I)
_HTTP_STATUS_RE = re.compile(r"\bhttp(?:/\S+)?\s+(\d{3})\b", re.I)


def _is_gh_not_found(stderr: str, stdout: str) -> bool:
    err_text = (stderr or "").strip()
    out_text = (stdout or "").strip()
    statuses = _HTTP_STATUS_RE.findall(f"{err_text}\n{out_text}")
    if statuses:
        return all(code in _NOT_FOUND_STATUSES for code in statuses)
    if _NOT_FOUND_PHRASE_RE.search(err_text) or _NOT_FOUND_PHRASE_RE.search(out_text):
        return True
    if out_text:
        try:
            payload = json.loads(out_text)
        except ValueError:
            payload = None
        if (
            isinstance(payload, dict)
            and str(payload.get("status") or "").strip() in _NOT_FOUND_STATUSES
        ):
            return True
    return False


def _as_dict(value: Any) -> dict[str, Any]:
    return value if isinstance(value, dict) else {}


def _non_empty_str(value: Any) -> str:
    return value.strip() if isinstance(value, str) and value.strip() else ""


def _unique_keep_order(items: Iterable[Any]) -> list[str]:
    seen: set[str] = set()
    out: list[str] = []
    for item in items:
        if not isinstance(item, str):
            continue
        text = item.strip()
        if text and text not in seen:
            seen.add(text)
            out.append(text)
    return out


def _expand_path(raw: str, env: dict[str, str]) -> str:
    if raw == "~":
        return env.get("HOME") or os.path.expanduser("~")
    if raw.startswith("~/"):
        home = env.get("HOME") or os.path.expanduser("~")
        return os.path.join(home, raw[2:])
    return raw


def discover_config_path(
    explicit_path: str | None, env: dict[str, str]
) -> str | None:
    if explicit_path is not None:
        path = _expand_path(explicit_path, env)
        if not path or not os.path.isfile(path) or not os.access(path, os.R_OK):
            raise CheckerError(f"cannot read config: {explicit_path}")
        return path
    env_cfg = _non_empty_str(env.get("FLEET_WATCH_CONFIG"))
    if env_cfg:
        path = _expand_path(env_cfg, env)
        if not os.path.isfile(path) or not os.access(path, os.R_OK):
            raise CheckerError(f"cannot read FLEET_WATCH_CONFIG: {env_cfg}")
        return path
    home = _non_empty_str(env.get("HOME"))
    if not home:
        return None
    for rel in (
        ".claude/state/fleet-watch-elon.json",
        ".config/fleet-watch/config.json",
    ):
        candidate = os.path.join(home, rel)
        if os.path.isfile(candidate) and os.access(candidate, os.R_OK):
            return candidate
    return None


def load_config(path: str | None) -> dict[str, Any]:
    if not path:
        return {}
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError) as exc:
        raise CheckerError(f"cannot parse config {path}: {exc}") from exc
    if not isinstance(data, dict):
        raise CheckerError(f"config {path} must be a JSON object")
    return data


def github_repo_from_url(url: str | None) -> str | None:
    text = (url or "").strip().rstrip("/")
    rest: str | None = None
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


def github_repo_from_origin(
    path: str, run: Callable[..., Any] = subprocess.run
) -> str | None:
    if not path or not os.path.isdir(path):
        return None
    try:
        proc = run(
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


def _iter_repo_root_entries(value: Any, env: dict[str, str]):
    if isinstance(value, str) and value.strip():
        yield None, _expand_path(value.strip(), env)
    elif isinstance(value, list):
        for item in value:
            yield from _iter_repo_root_entries(item, env)
    elif isinstance(value, dict):
        for key, item in value.items():
            key_repo = key.strip() if isinstance(key, str) and "/" in key else None
            if isinstance(item, str) and item.strip():
                yield key_repo, _expand_path(item.strip(), env)
            else:
                yield from _iter_repo_root_entries(item, env)


def resolve_repos_and_roots(
    config: dict[str, Any],
    cli_repos: list[str],
    cli_roots: list[str],
    env: dict[str, str],
    origin_of: Callable[[str], str | None],
) -> tuple[list[str], dict[str, str]]:
    repo_roots: dict[str, str] = {}
    derived_repos: list[str] = []

    def add_root(explicit_repo: str | None, path: str) -> None:
        repo = explicit_repo or origin_of(path)
        if not repo:
            return
        if repo not in repo_roots:
            repo_roots[repo] = path
            derived_repos.append(repo)

    for entry in cli_roots:
        repo_part, sep, path_part = entry.partition("=")
        if not sep or "/" not in repo_part or not path_part.strip():
            raise CheckerError(f"invalid --root value: {entry} (expected owner/name=/path)")
        add_root(repo_part.strip(), _expand_path(path_part.strip(), env))

    for source in (
        config.get("repo_roots"),
        _as_dict(config.get("issue_scan")).get("repo_roots"),
        _as_dict(config.get("babysit")).get("repo_roots"),
    ):
        for explicit_repo, path in _iter_repo_root_entries(source, env):
            add_root(explicit_repo, path)

    if cli_repos:
        repos = _unique_keep_order(cli_repos)
    else:
        repos = _unique_keep_order(
            list(_as_dict(config.get("issue_scan")).get("repos") or [])
            + list(_as_dict(config.get("pr_watch")).get("repos") or [])
            + derived_repos
        )
    if not repos:
        raise CheckerError("no repositories configured (pass --repo or configure repo_roots/repos)")
    for r in repos:
        if "/" not in r:
            raise CheckerError(f"invalid repository name: {r} (expected owner/name)")
    return repos, repo_roots


def _run_subprocess(
    cmd: list[str],
    run: Callable[..., Any],
    context: str,
    timeout: int = DEFAULT_TIMEOUT_SECONDS,
) -> Any:
    try:
        return run(
            cmd,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        raise CheckerError(f"{context} failed: {exc}") from exc


def _decode_json_pages(raw: str, context: str) -> list[Any]:
    """Decode a single JSON list or concatenated JSON lists from `gh api --paginate`."""
    text = (raw or "").strip()
    if not text:
        raise CheckerError(f"empty JSON response for {context}")
    decoder = json.JSONDecoder()
    idx = 0
    length = len(text)
    items: list[Any] = []
    while idx < length:
        while idx < length and text[idx].isspace():
            idx += 1
        if idx >= length:
            break
        try:
            obj, end = decoder.raw_decode(text, idx)
        except ValueError as exc:
            raise CheckerError(f"invalid JSON for {context}: {exc}") from exc
        if not isinstance(obj, list):
            raise CheckerError(f"expected JSON list for {context}, got {type(obj).__name__}")
        items.extend(obj)
        idx = end
    return items


def gh_api_paginate_list(
    endpoint: str, context: str, run: Callable[..., Any] = subprocess.run
) -> list[dict[str, Any]]:
    proc = _run_subprocess(
        ["gh", "api", "--paginate", endpoint],
        run=run,
        context=f"gh api {context}",
    )
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip()
        raise CheckerError(
            f"gh api failed for {context}: {err or f'exit {proc.returncode}'}"
        )
    items = _decode_json_pages(proc.stdout or "", context)
    for item in items:
        if not isinstance(item, dict):
            raise CheckerError(f"malformed element in {context}: expected object")
    return items


def gh_api_object(
    endpoint: str, context: str, run: Callable[..., Any] = subprocess.run
) -> dict[str, Any]:
    proc = _run_subprocess(
        ["gh", "api", endpoint],
        run=run,
        context=f"gh api {context}",
    )
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip()
        msg = f"gh api failed for {context}: {err or f'exit {proc.returncode}'}"
        if _is_gh_not_found(proc.stderr or "", proc.stdout or ""):
            raise GitHubNotFoundError(msg)
        raise CheckerError(msg)
    try:
        data = json.loads(proc.stdout or "")
    except ValueError as exc:
        raise CheckerError(f"invalid JSON for {context}: {exc}") from exc
    if not isinstance(data, dict):
        raise CheckerError(f"expected JSON object for {context}, got {type(data).__name__}")
    return data


def fetch_open_issues(
    repo: str, run: Callable[..., Any] = subprocess.run
) -> list[dict[str, Any]]:
    rows = gh_api_paginate_list(
        f"repos/{repo}/issues?state=open&per_page=100",
        context=f"{repo} open issues",
        run=run,
    )
    return [row for row in rows if "pull_request" not in row]


def fetch_open_prs(
    repo: str, run: Callable[..., Any] = subprocess.run
) -> list[dict[str, Any]]:
    return gh_api_paginate_list(
        f"repos/{repo}/pulls?state=open&per_page=100",
        context=f"{repo} open pulls",
        run=run,
    )


def fetch_blocker_state(
    repo: str, number: int, run: Callable[..., Any] = subprocess.run
) -> str:
    """Return OPEN, CLOSED, MERGED, CLOSED_UNMERGED, NOT_FOUND, or UNKNOWN for an issue or PR."""
    try:
        data = gh_api_object(
            f"repos/{repo}/issues/{number}",
            context=f"{repo}#{number}",
            run=run,
        )
    except GitHubNotFoundError:
        return "NOT_FOUND"
    state = _non_empty_str(data.get("state")).upper()
    if state == "OPEN":
        return "OPEN"
    pr_meta = data.get("pull_request")
    if isinstance(pr_meta, dict):
        if state == "CLOSED":
            if "merged_at" in pr_meta:
                return "MERGED" if pr_meta.get("merged_at") else "CLOSED_UNMERGED"
            try:
                pr_data = gh_api_object(
                    f"repos/{repo}/pulls/{number}",
                    context=f"{repo} pull #{number}",
                    run=run,
                )
            except GitHubNotFoundError:
                return "NOT_FOUND"
            if pr_data.get("merged") is True or bool(pr_data.get("merged_at")):
                return "MERGED"
            return "CLOSED_UNMERGED"
        return "UNKNOWN"
    if state == "CLOSED":
        return "CLOSED"
    return "UNKNOWN"


# --- Orca worker inventory (mirrors script/fleet-watch.py) ---

def _orca_error_code(receipt: dict[str, Any]) -> str:
    for key in ("code", "reason", "message"):
        val = receipt.get(key)
        if isinstance(val, str) and val.strip():
            return val.strip()
    err = receipt.get("error")
    if isinstance(err, dict):
        for key in ("code", "message", "reason"):
            val = err.get(key)
            if isinstance(val, str) and val.strip():
                return val.strip()
    elif isinstance(err, str) and err.strip():
        return err.strip()
    return ""


def orca_rpc(
    *args: str,
    run: Callable[..., Any] = subprocess.run,
    env: dict[str, str] | None = None,
) -> dict[str, Any]:
    active_env = os.environ if env is None else env
    raw_cli = _non_empty_str(active_env.get("ORCA_CLI_COMMAND")) or "orca"
    cmd = shlex.split(raw_cli) + list(args) + ["--json"]
    proc = _run_subprocess(cmd, run=run, context=f"orca {' '.join(args[:2])}", timeout=30)
    if proc.returncode != 0:
        detail = ""
        try:
            receipt = json.loads(proc.stdout or "")
        except ValueError:
            receipt = None
        if isinstance(receipt, dict):
            detail = _orca_error_code(receipt)
        if not detail:
            detail = (proc.stderr or proc.stdout or f"exit {proc.returncode}").strip()
        raise CheckerError(f"orca failed ({' '.join(args[:2])}): {detail}")
    try:
        receipt = json.loads(proc.stdout or "")
    except ValueError as exc:
        raise CheckerError(f"invalid JSON from orca ({' '.join(args[:2])}): {exc}") from exc
    if not isinstance(receipt, dict):
        raise CheckerError(f"orca reply is not a JSON object ({' '.join(args[:2])})")
    if receipt.get("ok") is False:
        code = _orca_error_code(receipt) or "ok=false"
        raise CheckerError(f"orca refused ({' '.join(args[:2])}): {code}")
    if "result" not in receipt or not isinstance(receipt["result"], dict):
        raise CheckerError(f"missing result object in orca reply ({' '.join(args[:2])})")
    return receipt["result"]


def orca_list_pages(
    *command: str,
    run: Callable[..., Any] = subprocess.run,
    env: dict[str, str] | None = None,
):
    """Yield every page of an Orca list command (matches fleet-watch.py list_pages)."""
    cursor: str | None = None
    seen: set[str] = set()
    sub = command[1] if len(command) > 1 else None
    while True:
        args = command + (("--cursor", cursor) if cursor else ())
        result = orca_rpc(*args, run=run, env=env)
        if sub == "run-list":
            if "runs" not in result or not isinstance(result["runs"], list):
                raise CheckerError("malformed run-list page")
        elif sub == "worker-list":
            if "workers" not in result or not isinstance(result["workers"], list):
                raise CheckerError("malformed worker-list page")
        yield result
        if "page" in result:
            page = result["page"]
            if not isinstance(page, dict) or "hasMore" not in page:
                raise CheckerError(f"bad page metadata in orca {sub}")
            if page["hasMore"] not in (True, False):
                raise CheckerError(f"bad hasMore flag in orca {sub}")
            cursor = page.get("nextCursor") if page["hasMore"] else None
            if cursor is None and page["hasMore"]:
                raise CheckerError(f"missing nextCursor in orca {sub}")
        else:
            cursor = result.get("nextCursor")
        if cursor is None:
            return
        if not isinstance(cursor, str) or not cursor or cursor in seen:
            raise CheckerError(f"bad or repeated cursor in orca {sub}")
        seen.add(cursor)


def _remote_server_row(w: Any) -> bool:
    """True for a remote --include-remote row with server metadata and no local terminal/resource."""
    if not isinstance(w, dict):
        return False
    server = w.get("server")
    named = (isinstance(server, dict) and bool(server)) or (
        isinstance(server, str) and bool(server.strip())
    )
    return (
        (named or w.get("stage") == "server_record")
        and not w.get("projection")
        and not w.get("agentTerminalHandle")
        and not w.get("terminalState")
        and not w.get("resource")
    )


def projection_host_id(w: Any) -> str:
    """Host id from worker-list row (mirrors fleet-watch.py projection_host_id)."""
    if not isinstance(w, dict):
        return "local"
    proj = _as_dict(w.get("projection"))
    host = proj.get("host")
    if isinstance(host, dict):
        hid = _non_empty_str(host.get("id"))
        if hid:
            return hid
    elif isinstance(host, str) and host.strip():
        return host.strip()
    top = _non_empty_str(w.get("host"))
    if top:
        return top
    if _remote_server_row(w):
        srv = w.get("server")
        if isinstance(srv, str) and srv.strip():
            return srv.strip()
        srv_dict = _as_dict(srv)
        for key in ("name", "environmentId", "id"):
            val = _non_empty_str(srv_dict.get(key))
            if val:
                return val
    return "local"


def worker_inventory_status(w: Any) -> str:
    if not isinstance(w, dict):
        return ""
    status = w.get("dispatchStatus") or w.get("status")
    if isinstance(status, str) and status:
        return status
    state = w.get("workerState") or w.get("state")
    if isinstance(state, str) and state:
        return state
    return ""


def worker_task_id(w: Any) -> str:
    if not isinstance(w, dict):
        return ""
    tid = _non_empty_str(w.get("taskId"))
    if tid:
        return tid
    return _non_empty_str(_as_dict(w.get("projection")).get("taskId"))


def worker_branch_name(w: Any) -> str:
    if not isinstance(w, dict):
        return ""
    for src in (w, _as_dict(w.get("projection"))):
        for key in ("headRefName", "branch", "headBranch"):
            val = _non_empty_str(src.get(key))
            if val:
                return val
    return ""


def worker_checkout_path(w: Any) -> str:
    if not isinstance(w, dict):
        return ""
    resource = _as_dict(w.get("resource"))
    ws = w.get("workspace")
    workspace = _as_dict(_as_dict(w.get("projection")).get("workspace"))
    raw = ""
    if isinstance(ws, str) and ws.strip():
        raw = ws.strip()
    else:
        for candidate in (
            resource.get("worktreeId"),
            w.get("worktreeId"),
            workspace.get("path"),
            workspace.get("id"),
        ):
            text = _non_empty_str(candidate)
            if text:
                raw = text
                break
    if not raw:
        return ""
    if "::" in raw:
        raw = raw.split("::", 1)[1]
    return raw


def deduplicate_workers(workers: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Deduplicate workers across runs/pages by dispatch and host-scoped resource identity."""
    by_dispatch: dict[Any, dict[str, Any]] = {}
    for w in workers:
        did = _non_empty_str(w.get("dispatchId"))
        if did:
            if did not in by_dispatch:
                by_dispatch[did] = w
            else:
                by_dispatch[did] = {**by_dispatch[did], **w}
        else:
            by_dispatch[id(w)] = w

    def priority(w: dict[str, Any]) -> int:
        status = worker_inventory_status(w)
        if status in ("running", "dispatched", "active", "pending"):
            return 3
        if status == "completed":
            return 2
        return 1

    sorted_workers = sorted(by_dispatch.values(), key=priority, reverse=True)
    deduped: list[dict[str, Any]] = []
    seen_resources: set[tuple[str, str, str]] = set()
    for w in sorted_workers:
        resource = _as_dict(w.get("resource"))
        proj_ws = _as_dict(_as_dict(w.get("projection")).get("workspace"))
        wt = (
            _non_empty_str(w.get("worktreeId"))
            or _non_empty_str(resource.get("worktreeId"))
            or _non_empty_str(proj_ws.get("id"))
        )
        term = (
            _non_empty_str(w.get("agentTerminalHandle"))
            or _non_empty_str(resource.get("terminalHandle"))
            or _non_empty_str(w.get("terminal"))
        )
        host = projection_host_id(w)
        keys: list[tuple[str, str, str]] = []
        if wt:
            keys.append(("worktree", host, wt))
        if term:
            keys.append(("terminal", host, term))
        if keys and any(k in seen_resources for k in keys):
            continue
        seen_resources.update(keys)
        deduped.append(w)
    return deduped


def worker_row_is_live(w: Any) -> bool:
    """True when a worker-list row represents an active worker (local or remote)."""
    if not isinstance(w, dict):
        return False
    if w.get("_host") and w.get("_state") in _FINISHED_WORKER_STATES:
        return False
    if "dispatchStatus" in w or "projection" in w:
        proj = _as_dict(w.get("projection"))
        liv = proj.get("liveness")
        verdict = liv.get("verdict") if isinstance(liv, dict) else liv
        term_state = w.get("terminalState")
        if term_state == "released":
            return False
        host_id = projection_host_id(w)
        is_remote = _remote_server_row(w) or host_id != "local"
        term_live = term_state in ("active", "retained") or (
            is_remote and w.get("workerState") in _LIVE_REMOTE_WORKER_STATES
        )
        return (
            term_live
            and w.get("dispatchStatus") not in ("completed", "failed", "cancelled", "abandoned")
            and (proj.get("outcome") or "in_progress") == "in_progress"
            and verdict != "exited"
        )
    return (
        w.get("state") not in _FINISHED_WORKER_STATES
        and w.get("workerState") not in _FINISHED_WORKER_STATES
        and w.get("status") not in _FINISHED_WORKER_STATES
        and w.get("stage") != "released"
        and w.get("terminalState") != "released"
        and w.get("liveness") != "exited"
    )


def fetch_task_rows(
    run_id: str,
    run: Callable[..., Any] = subprocess.run,
    env: dict[str, str] | None = None,
) -> dict[str, dict[str, Any]]:
    result = orca_rpc(
        "orchestration", "task-list", "--run", run_id, "--full", run=run, env=env
    )
    tasks = result.get("tasks")
    if not isinstance(tasks, list):
        raise CheckerError(f"malformed task-list reply for run {run_id}")
    return {
        t["id"]: t
        for t in tasks
        if isinstance(t, dict) and isinstance(t.get("id"), str) and t["id"]
    }


def fetch_live_workers(
    config: dict[str, Any],
    run: Callable[..., Any] = subprocess.run,
    env: dict[str, str] | None = None,
) -> list[dict[str, Any]]:
    configured_runs = [
        _non_empty_str(r.get("id"))
        for r in (config.get("runs") or [])
        if isinstance(r, dict) and _non_empty_str(r.get("id"))
    ]
    if configured_runs:
        run_ids = _unique_keep_order(configured_runs)
    else:
        run_ids = _unique_keep_order(
            _non_empty_str(r.get("id"))
            for page in orca_list_pages("orchestration", "run-list", run=run, env=env)
            for r in page["runs"]
            if isinstance(r, dict)
        )
    raw_workers: list[dict[str, Any]] = []
    for run_id in run_ids:
        tasks = fetch_task_rows(run_id, run=run, env=env)
        for page in orca_list_pages(
            "orchestration", "worker-list", "--run", run_id, "--include-remote", "--full",
            run=run, env=env,
        ):
            for w in page["workers"]:
                if not isinstance(w, dict):
                    raise CheckerError("malformed worker element in worker-list")
                row = dict(w)
                task = tasks.get(worker_task_id(row))
                if task:
                    title = task.get("title") or task.get("task_title") or task.get("display_name")
                    if isinstance(title, str) and title:
                        row["_task_title"] = title
                    if isinstance(task.get("spec"), str):
                        row["_task_spec"] = task["spec"]
                raw_workers.append(row)
    return [w for w in deduplicate_workers(raw_workers) if worker_row_is_live(w)]


# --- Matching PRs and live workers to issues ---

def open_pr_issue_numbers(prs: list[dict[str, Any]], repo: str) -> set[int]:
    nums: set[int] = set()
    repo_l = repo.lower()
    for pr in prs:
        if not isinstance(pr, dict):
            continue
        text = f"{pr.get('title') or ''}\n{pr.get('body') or ''}"
        for clause in _CLOSING_CLAUSE_RE.findall(text):
            for ref_repo, num_str in _PR_ISSUE_REF_RE.findall(clause):
                if ref_repo and ref_repo.lower() != repo_l:
                    continue
                nums.add(int(num_str))
        head_ref = _non_empty_str(
            _as_dict(pr.get("head")).get("ref") or pr.get("headRefName")
        )
        if head_ref:
            match = _PR_BRANCH_ISSUE_RE.search(head_ref.rstrip("/"))
            if match:
                nums.add(int(match.group(1) or match.group(2)))
    return nums


def _worker_inferred_repo(
    w: dict[str, Any],
    repo_roots: dict[str, str],
    origin_of: Callable[[str], str | None],
) -> str | None:
    explicit = _non_empty_str(w.get("repo"))
    if explicit and "/" in explicit:
        return explicit
    checkout = worker_checkout_path(w) or _non_empty_str(w.get("_host_workspace"))
    if checkout:
        norm = os.path.normpath(checkout)
        best_repo: str | None = None
        best_len = -1
        for repo, root in repo_roots.items():
            root_norm = os.path.normpath(root)
            if norm == root_norm or norm.startswith(root_norm + os.sep):
                if len(root_norm) > best_len:
                    best_len = len(root_norm)
                    best_repo = repo
        if best_repo:
            return best_repo
        origin = origin_of(checkout)
        if origin:
            return origin
    spec = str(w.get("_task_spec") or "")
    hint = _SPEC_REPO_HINT_RE.search(spec)
    if hint:
        return hint.group(1).rstrip(".,;:")
    return None


def _worker_mentions_issue(
    w: dict[str, Any], repo: str, number: int, repo_roots: dict[str, str],
    repo_count: int, origin_of: Callable[[str], str | None],
) -> bool:
    repo_l = repo.lower()
    inferred_repo = _worker_inferred_repo(w, repo_roots, origin_of)
    refs_text = " ".join(_SPEC_REFS_LINE_RE.findall(str(w.get("_task_spec") or "")))

    # Qualified refs (owner/repo#N) match only the named repo.
    qualified_matches = [
        (r.lower(), int(n))
        for r, n in _ISSUE_REF_RE.findall(refs_text)
        if r
    ]
    if any(r == repo_l and n == number for r, n in qualified_matches):
        return True
    if any(n == number and r != repo_l for r, n in qualified_matches):
        return False

    # Check whether the worker names the issue number by title, unqualified ref, or branch.
    names_number = False
    title = str(w.get("_task_title") or "")
    if title.startswith(f"#{number}|"):
        names_number = True
    elif re.search(rf"(?<![\w/.-])#{number}(?!\d)", refs_text):
        names_number = True
    else:
        for candidate in (
            worker_branch_name(w),
            worker_checkout_path(w),
            w.get("_host_workspace"),
        ):
            match = _WORKER_BRANCH_ISSUE_RE.search(str(candidate or "").rstrip("/"))
            if match and int(match.group(1)) == number:
                names_number = True
                break
    if not names_number:
        return False

    if inferred_repo:
        return inferred_repo.lower() == repo_l

    # Check workspace directory segment (/orca/workspaces/<repo-name>/...).
    for candidate in (worker_checkout_path(w), w.get("_host_workspace")):
        ws_match = _WORKSPACES_REPO_RE.search(str(candidate or ""))
        if ws_match:
            return ws_match.group(1).lower() == repo_l.split("/", 1)[1]

    # Truly unknown repo: allow match only when auditing a single repo.
    return repo_count == 1


def issue_has_live_worker(
    live_workers: list[dict[str, Any]],
    repo: str,
    number: int,
    repo_roots: dict[str, str],
    repo_count: int,
    origin_of: Callable[[str], str | None],
) -> bool:
    return any(
        _worker_mentions_issue(w, repo, number, repo_roots, repo_count, origin_of)
        for w in live_workers
    )


# --- Blocker parsing (mirrors script/fleet-watch.py) ---

def _blocked_by_texts(issue: dict[str, Any]) -> list[str]:
    texts: list[str] = []
    in_section = False
    for line in (issue.get("body") or "").splitlines():
        stripped = line.strip()
        if _ANY_HEADING_RE.match(stripped):
            heading = _BLOCKED_BY_HEADING_RE.match(stripped)
            in_section = heading is not None
            if not heading:
                continue
            text = heading.group(1)
        else:
            line_match = _BLOCKED_BY_LINE_RE.match(line)
            if line_match:
                text = line_match.group(1)
            elif in_section:
                text = line
            else:
                continue
        if text.strip():
            texts.append(text)
    return texts


def issue_has_red_gate(issue: dict[str, Any]) -> bool:
    return any(
        _RED_GATE_RE.match(line) for line in (issue.get("body") or "").splitlines()
    )


def issue_human_gate(issue: dict[str, Any]) -> str | None:
    for text in _blocked_by_texts(issue):
        match = _HUMAN_GATE_RE.search(_ISSUE_REF_RE.sub(" ", text))
        if match:
            return match.group(0).lower()
    return None


def issue_blocker_analysis(
    issue: dict[str, Any], repo: str
) -> tuple[list[tuple[str, int]], bool]:
    """Return (unique blocker refs, has_unreferenced_blocker_text)."""
    refs: list[tuple[str, int]] = []
    has_unreferenced = False
    self_num = int(issue.get("number") or 0)
    for text in _blocked_by_texts(issue):
        matches = list(_ISSUE_REF_RE.finditer(text))
        if not matches:
            has_unreferenced = True
            continue
        for match in matches:
            ref = (match.group(1) or repo, int(match.group(2)))
            if ref != (repo, self_num) and ref not in refs:
                refs.append(ref)
    return refs, has_unreferenced


def _issue_label_names(issue: dict[str, Any]) -> set[str]:
    return {
        entry["name"]
        for entry in (issue.get("labels") or [])
        if isinstance(entry, dict) and isinstance(entry.get("name"), str)
    }


def _format_blocker(ref: tuple[str, int], repo: str) -> str:
    ref_repo, num = ref
    return f"#{num}" if ref_repo.lower() == repo.lower() else f"{ref_repo}#{num}"


# --- Core analysis ---

def analyze_backlog(
    repos: list[str],
    issues_by_repo: dict[str, list[dict[str, Any]]],
    prs_by_repo: dict[str, list[dict[str, Any]]],
    live_workers: list[dict[str, Any]],
    blocker_state: Callable[[str, int], str],
    repo_roots: dict[str, str] | None = None,
    origin_of: Callable[[str], str | None] | None = None,
) -> dict[str, Any]:
    roots = repo_roots or {}
    origin_fn = origin_of or (lambda _path: None)
    blocker_cache: dict[tuple[str, int], str] = {}
    repo_count = len(repos)

    stale_in_progress: list[dict[str, Any]] = []
    unlabeled_ready: list[dict[str, Any]] = []
    newly_unblockable: list[dict[str, Any]] = []
    missing_blockers: list[dict[str, Any]] = []
    excluded_counts = {
        "excluded_label": 0,
        "hold_label": 0,
        "open_pr": 0,
        "live_worker": 0,
        "ready_for_agent": 0,
        "still_blocked": 0,
    }
    open_issue_count = 0

    for repo in repos:
        issues = issues_by_repo.get(repo, [])
        prs = prs_by_repo.get(repo, [])
        open_pr_issues = open_pr_issue_numbers(prs, repo)

        for issue in issues:
            if not isinstance(issue, dict) or "pull_request" in issue:
                continue
            number = int(issue.get("number") or 0)
            if not number:
                continue
            open_issue_count += 1
            labels = _issue_label_names(issue)
            title = str(issue.get("title") or "")
            sorted_labels = sorted(labels)
            has_pr = number in open_pr_issues
            has_worker = issue_has_live_worker(
                live_workers, repo, number, roots, repo_count, origin_fn
            )
            entry = {
                "repo": repo,
                "number": number,
                "title": title,
                "labels": sorted_labels,
            }

            if has_pr:
                excluded_counts["open_pr"] += 1
                continue
            if has_worker:
                excluded_counts["live_worker"] += 1
                continue

            if CLAIM_LABEL in labels:
                stale_in_progress.append(entry)
                continue

            if labels & HOLD_LABELS:
                excluded_counts["hold_label"] += 1
                continue

            other_excluded = EXCLUDED_LABELS - {BLOCKED_LABEL}
            if labels & other_excluded:
                excluded_counts["excluded_label"] += 1
                continue

            if BLOCKED_LABEL in labels:
                if issue_has_red_gate(issue) or issue_human_gate(issue):
                    excluded_counts["still_blocked"] += 1
                    continue
                refs, has_unreferenced = issue_blocker_analysis(issue, repo)
                if not refs or has_unreferenced:
                    excluded_counts["still_blocked"] += 1
                    continue
                states = []
                missing_refs = []
                for ref in refs:
                    key = (ref[0].lower(), ref[1])
                    if key not in blocker_cache:
                        blocker_cache[key] = blocker_state(ref[0], ref[1])
                    st = blocker_cache[key]
                    states.append(st)
                    if st == "NOT_FOUND":
                        missing_refs.append(ref)
                if missing_refs:
                    missing_blockers.append({
                        **entry,
                        "blockers": [_format_blocker(r, repo) for r in missing_refs],
                    })
                if all(st in ("CLOSED", "MERGED") for st in states):
                    newly_unblockable.append({
                        **entry,
                        "closed_blockers": [_format_blocker(r, repo) for r in refs],
                    })
                else:
                    excluded_counts["still_blocked"] += 1
                continue

            if READY_LABEL in labels:
                excluded_counts["ready_for_agent"] += 1
                continue

            unlabeled_ready.append(entry)

    total_gaps = len(stale_in_progress) + len(unlabeled_ready) + len(newly_unblockable)
    return {
        "repos": repos,
        "open_issue_count": open_issue_count,
        "live_worker_count": len(live_workers),
        "stale_in_progress": stale_in_progress,
        "unlabeled_ready_candidates": unlabeled_ready,
        "newly_unblockable": newly_unblockable,
        "missing_blockers": missing_blockers,
        "excluded_counts": excluded_counts,
        "total_gaps": total_gaps,
    }


def format_report(report: dict[str, Any]) -> str:
    lines = [
        f"backlog_floor_audit: repos={len(report['repos'])} "
        f"open_issues={report['open_issue_count']} "
        f"live_workers={report['live_worker_count']} "
        f"total_gaps={report['total_gaps']}"
    ]
    sections = (
        ("stale_in_progress", report["stale_in_progress"]),
        ("unlabeled_ready_candidates", report["unlabeled_ready_candidates"]),
        ("newly_unblockable", report["newly_unblockable"]),
    )
    for name, items in sections:
        lines.append(f"{name} ({len(items)}):")
        for item in items:
            extra = ""
            if "closed_blockers" in item:
                extra = f" [closed: {', '.join(item['closed_blockers'])}]"
            lines.append(
                f"  {item['repo']}#{item['number']}{extra}  {item['title']}"
            )
    missing_blockers = report.get("missing_blockers") or []
    if missing_blockers:
        lines.append(f"missing_blockers ({len(missing_blockers)}):")
        for item in missing_blockers:
            lines.append(
                f"  {item['repo']}#{item['number']} "
                f"[not found: {', '.join(item['blockers'])}]  {item['title']}"
            )
    return "\n".join(lines)


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="check-backlog-floor.py",
        description="Read-only backlog floor audit across configured repos.",
    )
    parser.add_argument("--config", default=None, help="Path to fleet-watch JSON config.")
    parser.add_argument(
        "--repo", action="append", default=[], help="Target repo owner/name (repeatable)."
    )
    parser.add_argument(
        "--root",
        action="append",
        default=[],
        help="Explicit repo root mapping owner/name=/path (repeatable).",
    )
    parser.add_argument("--json", action="store_true", help="Emit JSON report.")
    return parser


def main(
    argv: list[str] | None = None,
    *,
    run: Callable[..., Any] = subprocess.run,
    env: dict[str, str] | None = None,
) -> int:
    active_env = dict(os.environ if env is None else env)
    parser = _build_parser()
    try:
        args = parser.parse_args(argv)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 2

    try:
        config_path = discover_config_path(args.config, active_env)
        config = load_config(config_path)
        origin_of = lambda path: github_repo_from_origin(path, run=run)
        repos, repo_roots = resolve_repos_and_roots(
            config, args.repo, args.root, active_env, origin_of
        )
        live_workers = fetch_live_workers(config, run=run, env=active_env)
        issues_by_repo = {repo: fetch_open_issues(repo, run=run) for repo in repos}
        prs_by_repo = {repo: fetch_open_prs(repo, run=run) for repo in repos}
        report = analyze_backlog(
            repos=repos,
            issues_by_repo=issues_by_repo,
            prs_by_repo=prs_by_repo,
            live_workers=live_workers,
            blocker_state=lambda r, n: fetch_blocker_state(r, n, run=run),
            repo_roots=repo_roots,
            origin_of=origin_of,
        )
    except CheckerError as exc:
        print(f"check-backlog-floor: {exc}", file=sys.stderr)
        return 2
    except Exception as exc:  # pragma: no cover - defensive boundary
        print(f"check-backlog-floor: unexpected error: {exc}", file=sys.stderr)
        return 2

    if args.json:
        print(json.dumps(report, indent=2, ensure_ascii=False))
    else:
        print(format_report(report))
    return 1 if report["total_gaps"] > 0 else 0


if __name__ == "__main__":
    sys.exit(main())
