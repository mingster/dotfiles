#!/usr/bin/env python3
"""Audit all open issues across configured repos for actionable backlog gaps.

Fetches every open issue and pull request with GitHub API pagination (never truncated at 40)
and reports three read-only gap categories per repo:
  1. stale_in_progress: open issues labeled status:進行中 with no open PR and no live worker claim.
  2. unlabeled_ready_candidates: open issues missing ready-for-agent (excluding held, blocked,
     in-progress, open-PR, and live-worker issues).
  3. newly_unblockable: open issues labeled blocked whose Blocked by issue refs are all closed
     and carry no human-gate wording.

Excludes tracking epics, owner, ready-for-human, status:等你決定, deferred, and any issue that
already has an open PR or a live worker claim across all three categories.

Usage: check-backlog-floor.py [-h | --help] [--config FILE] [--repo owner/name]... [--json]
Config discovery: --config, $FLEET_WATCH_CONFIG, ~/.claude/state/fleet-watch-elon.json,
or ~/.config/fleet-watch/config.json.
Exit 0: no actionable gaps found. Exit 1: one or more gaps found. Exit 2: usage, config, or gh error.
"""
import json
import os
import re
import subprocess
import sys

CLAIM_LABEL = "status:\u9032\u884c\u4e2d"
READY_LABEL = "ready-for-agent"
BLOCKED_LABEL = "blocked"
EXCLUDED_LABELS = frozenset((
    "tracking",
    "owner",
    "ready-for-human",
    "status:\u7b49\u4f60\u6c7a\u5b9a",
    "deferred",
))

CLOSING_CLAUSE_RE = re.compile(
    r"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?|refs?)\b:?\s+"
    r"((?:[\w.-]+/[\w.-]+)?#\d+(?:\s*(?:,|and)\s*(?:[\w.-]+/[\w.-]+)?#\d+)*)",
    re.I,
)
ISSUE_REF_RE = re.compile(r"((?:[\w.-]+/[\w.-]+)?#\d+)(?!\d)")
BRANCH_ISSUE_RE = re.compile(r"(?:^|/)(?:issue[-_/]?|[bw])?(\d+)(?:$|[-_/])", re.I)
WORKER_BRANCH_ISSUE_RE = re.compile(r"(?:^|/)[bw]([0-9]+)$")
SPEC_REFS_LINE_RE = re.compile(r"^(?:Issues|Refs):?\s.*$", re.M)

BLOCKED_BY_LINE_RE = re.compile(r"^\s*(?:[-*]\s+)?blocked by\b:?(?!\s+red gate\b)(.*)$", re.I)
BLOCKED_BY_HEADING_RE = re.compile(r"^#{1,6}\s*blocked by\b:?(.*)$", re.I)
ANY_HEADING_RE = re.compile(r"^#{1,6}\s")
BLOCKER_ISSUE_REF_RE = re.compile(r"(?:([\w.-]+/[\w.-]+))?#(\d+)\b")
HUMAN_GATE_RE = re.compile(
    r"\b(?:owner|elon|approv(?:al|als|e|ed|es|ing)|sign(?:ed|s|ing)?[- ]?off|"
    r"written (?:answer|reply|confirmation|consent)|in writing|by hand)\b",
    re.I,
)

GITHUB_URL_PREFIXES = (
    "git@github.com:",
    "ssh://git@github.com/",
    "git://github.com/",
    "https://github.com/",
    "http://github.com/",
)

USAGE = (
    "Usage: check-backlog-floor.py [-h | --help] [--config FILE] "
    "[--repo owner/name]... [--json]"
)
HELP = (
    USAGE + "\n"
    "Scans all open issues with pagination across configured repos and reports:\n"
    "  stale_in_progress, unlabeled_ready_candidates, and newly_unblockable.\n"
    "Exits 0 when no gaps exist, 1 when gaps exist, and 2 on usage, config, or gh failure."
)


class CheckerError(Exception):
    """Error resulting in exit code 2."""


def unique_keep_order(items):
    seen = set()
    out = []
    for item in items:
        if not isinstance(item, str):
            continue
        item = item.strip()
        if item and item not in seen:
            seen.add(item)
            out.append(item)
    return out


def github_repo_from_url(url):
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


def github_repo_from_origin(path, run=subprocess.run):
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


def repos_from_roots_value(value, run=subprocess.run):
    derived_repos = []
    mapping = {}
    for key_repo, path in iter_repo_root_entries(value):
        repo = key_repo or github_repo_from_origin(path, run=run)
        if not repo:
            continue
        if repo not in mapping:
            mapping[repo] = path
            derived_repos.append(repo)
    return derived_repos, mapping


def discover_config_path(explicit_cfg, cfg_set, env=None):
    env = os.environ if env is None else env
    if cfg_set:
        if not explicit_cfg or not os.access(explicit_cfg, os.R_OK):
            raise CheckerError(f"cannot read config: {explicit_cfg}")
        return explicit_cfg
    env_cfg = env.get("FLEET_WATCH_CONFIG") or ""
    if env_cfg:
        expanded = os.path.expanduser(env_cfg)
        if not os.access(expanded, os.R_OK):
            raise CheckerError(f"cannot read config: {expanded}")
        return expanded
    for candidate in (
        "~/.claude/state/fleet-watch-elon.json",
        "~/.config/fleet-watch/config.json",
    ):
        expanded = os.path.expanduser(candidate)
        if os.access(expanded, os.R_OK):
            return expanded
    return ""


def load_config(path):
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


def resolve_repos_and_roots(cfg, cli_repos, run=subprocess.run):
    issue_scan_cfg = cfg.get("issue_scan") if isinstance(cfg.get("issue_scan"), dict) else {}
    pr_watch_cfg = cfg.get("pr_watch") if isinstance(cfg.get("pr_watch"), dict) else {}
    babysit_cfg = cfg.get("babysit") if isinstance(cfg.get("babysit"), dict) else {}

    top_repos, top_roots = repos_from_roots_value(cfg.get("repo_roots"), run=run)
    scan_root_repos, scan_roots = repos_from_roots_value(issue_scan_cfg.get("repo_roots"), run=run)
    babysit_root_repos, babysit_roots = repos_from_roots_value(babysit_cfg.get("repo_roots"), run=run)

    roots = {}
    for src in (babysit_roots, scan_roots, top_roots):
        roots.update(src)

    if cli_repos:
        repos = unique_keep_order(cli_repos)
    else:
        scan_repos = issue_scan_cfg.get("repos") if isinstance(issue_scan_cfg.get("repos"), list) else []
        pr_repos = pr_watch_cfg.get("repos") if isinstance(pr_watch_cfg.get("repos"), list) else []
        repos = unique_keep_order(
            top_repos + scan_repos + pr_repos + scan_root_repos + babysit_root_repos
        )
    if not repos:
        raise CheckerError(
            "no repos configured; pass --repo owner/name or configure repo_roots / issue_scan.repos / pr_watch.repos"
        )
    return repos, roots


def decode_json_pages(raw, context):
    """Decode single JSON array, slurped array-of-arrays, or concatenated JSON page arrays."""
    text = (raw or "").strip()
    if not text:
        raise CheckerError(f"empty JSON from gh for {context}")
    decoder = json.JSONDecoder()
    idx = 0
    length = len(text)
    items = []
    while idx < length:
        while idx < length and text[idx].isspace():
            idx += 1
        if idx >= length:
            break
        try:
            chunk, next_idx = decoder.raw_decode(text, idx)
        except ValueError as exc:
            raise CheckerError(f"invalid JSON from gh for {context}: {exc}") from exc
        if not isinstance(chunk, list):
            raise CheckerError(f"expected JSON list from gh for {context}, got {type(chunk).__name__}")
        for entry in chunk:
            if isinstance(entry, list):
                items.extend(entry)
            else:
                items.append(entry)
        idx = next_idx
    return items


def fetch_paginated(endpoint, context, run=subprocess.run):
    cmd = ["gh", "api", "--paginate", endpoint]
    try:
        proc = run(cmd, capture_output=True, text=True, timeout=120, check=False)
    except (OSError, subprocess.SubprocessError) as exc:
        raise CheckerError(f"gh failed for {context}: {exc}") from exc
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip()
        raise CheckerError(f"gh failed for {context}: {err or f'exit {proc.returncode}'}")
    return decode_json_pages(proc.stdout, context)


def fetch_open_issues(repo, run=subprocess.run):
    rows = fetch_paginated(
        f"repos/{repo}/issues?state=open&per_page=100",
        f"issues in {repo}",
        run=run,
    )
    return [row for row in rows if isinstance(row, dict) and "pull_request" not in row]


def fetch_open_prs(repo, run=subprocess.run):
    rows = fetch_paginated(
        f"repos/{repo}/pulls?state=open&per_page=100",
        f"PRs in {repo}",
        run=run,
    )
    return [row for row in rows if isinstance(row, dict)]


def _dict_or_empty(value):
    return value if isinstance(value, dict) else {}


def fetch_issue_state(repo, number, run=subprocess.run):
    """Return 'OPEN', 'CLOSED', 'CLOSED_UNMERGED', or None when gh cannot read the state.

    A pull request closed without merging returns 'CLOSED_UNMERGED' so it never clears a blocker.
    """
    cmd = ["gh", "api", f"repos/{repo}/issues/{number}"]
    try:
        proc = run(cmd, capture_output=True, text=True, timeout=30, check=False)
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    try:
        data = json.loads(proc.stdout or "")
    except ValueError:
        return None
    if not isinstance(data, dict):
        return None
    state = str(data.get("state") or "").strip().upper()
    if state not in ("OPEN", "CLOSED"):
        return None
    pr_info = data.get("pull_request")
    if state == "CLOSED" and isinstance(pr_info, dict):
        merged_at = pr_info.get("merged_at")
        if merged_at:
            return "CLOSED"
        if "merged_at" not in pr_info:
            try:
                pr_proc = run(
                    ["gh", "api", f"repos/{repo}/pulls/{number}", "--jq", ".merged_at // \"\""],
                    capture_output=True,
                    text=True,
                    timeout=30,
                    check=False,
                )
            except (OSError, subprocess.SubprocessError):
                return None
            if pr_proc.returncode != 0:
                return None
            merged_at = (pr_proc.stdout or "").strip()
        return "CLOSED" if merged_at else "CLOSED_UNMERGED"
    return state


def _run_orca(args, run=subprocess.run):
    cmd = ["orca", *args, "--json"]
    try:
        proc = run(cmd, capture_output=True, text=True, timeout=30, check=False)
    except (OSError, subprocess.SubprocessError) as exc:
        raise CheckerError(f"orca failed for {' '.join(args)}: {exc}") from exc
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip()
        raise CheckerError(f"orca failed for {' '.join(args)}: {err or f'exit {proc.returncode}'}")
    try:
        data = json.loads(proc.stdout or "")
    except ValueError as exc:
        raise CheckerError(f"invalid JSON from orca for {' '.join(args)}: {exc}") from exc
    if not isinstance(data, dict):
        raise CheckerError(f"expected JSON object from orca for {' '.join(args)}")
    result = data.get("result")
    if not isinstance(result, dict):
        raise CheckerError(f"missing result object from orca for {' '.join(args)}")
    return result


def orca_list_pages(args, run=subprocess.run):
    """Yield every page of an orca list command (matching fleet-watch.py list_pages)."""
    sub = args[1] if len(args) > 1 else None
    cursor = None
    seen = set()
    while True:
        cmd_args = [*args, *(["--cursor", cursor] if cursor else [])]
        result = _run_orca(cmd_args, run=run)
        if sub == "run-list":
            if not isinstance(result.get("runs"), list):
                raise CheckerError("malformed run-list page from orca")
        elif sub == "worker-list":
            if not isinstance(result.get("workers"), list):
                raise CheckerError("malformed worker-list page from orca")
        yield result
        if "page" in result:
            page = result["page"]
            if not isinstance(page, dict) or not isinstance(page.get("hasMore"), bool):
                raise CheckerError(f"malformed page metadata from orca for {sub}")
            if page["hasMore"]:
                cursor = page.get("nextCursor")
                if not isinstance(cursor, str) or not cursor:
                    raise CheckerError(f"missing nextCursor from orca for {sub}")
            else:
                cursor = None
        else:
            cursor = result.get("nextCursor")
        if cursor is None:
            return
        if not isinstance(cursor, str) or not cursor or cursor in seen:
            raise CheckerError(f"invalid or repeated cursor from orca for {sub}")
        seen.add(cursor)


def fetch_task_rows(run_id, run=subprocess.run):
    """Map task id to its task-list --full row for a Run."""
    result = _run_orca(["orchestration", "task-list", "--run", run_id, "--full"], run=run)
    tasks = result.get("tasks")
    if not isinstance(tasks, list):
        raise CheckerError(f"malformed task-list response for run {run_id}")
    return {
        t["id"]: t
        for t in tasks
        if isinstance(t, dict) and isinstance(t.get("id"), str) and t["id"]
    }


def worker_task_id(worker):
    w = _dict_or_empty(worker)
    tid = w.get("taskId")
    if isinstance(tid, str) and tid:
        return tid
    proj = _dict_or_empty(w.get("projection"))
    ptid = proj.get("taskId")
    return ptid if isinstance(ptid, str) else ""


def fetch_live_workers(config=None, run=subprocess.run):
    """Fetch and deduplicate workers across configured (or all) Runs, joined with task-list --full.

    Matches fleet-watch.py fetch_workers / run_workers: uses --run, --include-remote, --full,
    and nextCursor pagination. Raises CheckerError when any Run, task, or worker list cannot be read.
    """
    cfg = _dict_or_empty(config)
    raw_runs = cfg.get("runs")
    run_ids = []
    if isinstance(raw_runs, list):
        for entry in raw_runs:
            if isinstance(entry, dict) and isinstance(entry.get("id"), str) and entry["id"].strip():
                run_ids.append(entry["id"].strip())
    if not run_ids:
        for page in orca_list_pages(["orchestration", "run-list"], run=run):
            for entry in page["runs"]:
                if isinstance(entry, dict) and isinstance(entry.get("id"), str) and entry["id"].strip():
                    run_ids.append(entry["id"].strip())

    seen_runs = unique_keep_order(run_ids)
    by_dispatch = {}
    anonymous = []
    for run_id in seen_runs:
        tasks = fetch_task_rows(run_id, run=run)
        for page in orca_list_pages(
            ["orchestration", "worker-list", "--run", run_id, "--include-remote", "--full"],
            run=run,
        ):
            for raw_worker in page["workers"]:
                if not isinstance(raw_worker, dict):
                    continue
                worker = dict(raw_worker)
                task = tasks.get(worker_task_id(worker))
                if task:
                    title = task.get("title") or task.get("task_title") or task.get("display_name")
                    if isinstance(title, str) and title:
                        worker["_task_title"] = title
                    if isinstance(task.get("spec"), str):
                        worker["_task_spec"] = task["spec"]
                dispatch_id = worker.get("dispatchId")
                if isinstance(dispatch_id, str) and dispatch_id:
                    if dispatch_id in by_dispatch:
                        merged = {**by_dispatch[dispatch_id], **worker}
                        for key in ("_task_title", "_task_spec"):
                            if key not in worker and key in by_dispatch[dispatch_id]:
                                merged[key] = by_dispatch[dispatch_id][key]
                        by_dispatch[dispatch_id] = merged
                    else:
                        by_dispatch[dispatch_id] = worker
                else:
                    anonymous.append(worker)
    return list(by_dispatch.values()) + anonymous


def issue_label_names(issue):
    names = set()
    for entry in issue.get("labels") or []:
        if isinstance(entry, dict) and isinstance(entry.get("name"), str) and entry["name"]:
            names.add(entry["name"])
        elif isinstance(entry, str) and entry:
            names.add(entry)
    return names


def open_pr_issue_numbers(prs, repo):
    nums = set()
    repo_l = repo.lower()
    for pr in prs or ():
        if not isinstance(pr, dict):
            continue
        text = f"{pr.get('title') or ''}\n{pr.get('body') or ''}"
        for clause in CLOSING_CLAUSE_RE.findall(text):
            for ref in ISSUE_REF_RE.findall(clause):
                prefix, num = ref.rsplit("#", 1)
                if prefix and prefix.lower() != repo_l:
                    continue
                nums.add(int(num))
        head = pr.get("head")
        branch = pr.get("headRefName") or (head.get("ref") if isinstance(head, dict) else "") or ""
        for match in BRANCH_ISSUE_RE.finditer(branch):
            nums.add(int(match.group(1)))
    return nums


def worker_row_is_live(worker):
    """True when an Orca worker-list row represents an in-progress live worker."""
    if not isinstance(worker, dict):
        return False
    if "dispatchStatus" in worker or "projection" in worker:
        proj = _dict_or_empty(worker.get("projection"))
        liv = proj.get("liveness")
        verdict = liv.get("verdict") if isinstance(liv, dict) else liv
        term_live = worker.get("terminalState") in ("active", "retained") or (
            worker.get("workerState") in ("ready", "starting", "running", "active")
            and worker.get("host") not in (None, "local")
        )
        return (
            term_live
            and worker.get("dispatchStatus") not in ("completed", "failed", "cancelled", "abandoned")
            and (proj.get("outcome") or "in_progress") == "in_progress"
            and verdict != "exited"
        )
    outcome = worker.get("outcome")
    liveness = worker.get("liveness")
    if isinstance(liveness, dict):
        liveness = liveness.get("verdict")
    return outcome in (None, "in_progress") and liveness != "exited"


def worker_worktree_selector(worker):
    w = _dict_or_empty(worker)
    ws = w.get("workspace")
    if isinstance(ws, str) and ws:
        return ws
    resource = _dict_or_empty(w.get("resource"))
    proj_ws = _dict_or_empty(_dict_or_empty(w.get("projection")).get("workspace"))
    wid = resource.get("worktreeId") or w.get("worktreeId") or proj_ws.get("id")
    return wid if isinstance(wid, str) else ""


def worker_checkout_path(worker):
    raw = worker_worktree_selector(worker)
    if not raw:
        proj_ws = _dict_or_empty(_dict_or_empty(worker.get("projection")).get("workspace"))
        path = proj_ws.get("path")
        raw = path if isinstance(path, str) else ""
    if not raw:
        for key in ("checkout", "cwd", "_host_workspace"):
            val = worker.get(key)
            if isinstance(val, str) and val:
                raw = val
                break
    return raw.split("::", 1)[-1].rstrip("/") if raw else ""


def worker_branch_name(worker):
    w = _dict_or_empty(worker)
    proj = _dict_or_empty(w.get("projection"))
    for container in (w, proj):
        for key in ("headRefName", "branch", "headBranch"):
            val = container.get(key)
            if isinstance(val, str) and val:
                return val
    return ""


def worker_repo_name(worker, roots=None):
    explicit = worker.get("repo")
    if isinstance(explicit, str) and "/" in explicit:
        return explicit.strip()
    if not roots:
        return None
    candidates = [worker_checkout_path(worker)]
    for key in ("checkout", "cwd", "_host_workspace"):
        raw = worker.get(key)
        if isinstance(raw, str) and raw:
            candidates.append(raw.split("::", 1)[-1].rstrip("/"))
    for path in candidates:
        if not path:
            continue
        for repo, root in roots.items():
            norm_root = os.path.expanduser(str(root)).rstrip("/")
            if norm_root and (path == norm_root or path.startswith(norm_root + "/")):
                return repo
    return None


def worker_names_issue(worker, number):
    title = str(worker.get("_task_title") or "")
    if title.startswith(f"#{number}|"):
        return True
    spec = str(worker.get("_task_spec") or "")
    refs = " ".join(SPEC_REFS_LINE_RE.findall(spec))
    if re.search(rf"#{number}(?![0-9])", refs):
        return True
    candidates = [
        worker_branch_name(worker),
        worker_checkout_path(worker),
        worker.get("_host_workspace"),
    ]
    for raw in candidates:
        if not isinstance(raw, str) or not raw:
            continue
        val = raw.split("::", 1)[-1].rstrip("/")
        match = WORKER_BRANCH_ISSUE_RE.search(val)
        if match and int(match.group(1)) == number:
            return True
    return False


def issue_has_live_worker(workers, repo, number, roots=None):
    repo_l = repo.lower()
    for worker in workers or ():
        if not worker_row_is_live(worker):
            continue
        w_repo = worker_repo_name(worker, roots=roots)
        if w_repo is not None and w_repo.lower() != repo_l:
            continue
        if worker_names_issue(worker, number):
            return True
    return False


def blocked_by_texts(issue):
    in_section = False
    for line in (issue.get("body") or "").splitlines():
        stripped = line.strip()
        if ANY_HEADING_RE.match(stripped):
            heading = BLOCKED_BY_HEADING_RE.match(stripped)
            in_section = heading is not None
            if not heading:
                continue
            text = heading.group(1)
        else:
            line_match = BLOCKED_BY_LINE_RE.match(line)
            if line_match:
                text = line_match.group(1)
            elif in_section:
                text = line
            else:
                continue
        if text.strip():
            yield text


def has_human_gate(issue):
    for text in blocked_by_texts(issue):
        if HUMAN_GATE_RE.search(BLOCKER_ISSUE_REF_RE.sub(" ", text)):
            return True
    return False


def issue_blocker_refs(issue, repo):
    refs = []
    issue_num = issue.get("number")
    self_ref = (repo, int(issue_num)) if isinstance(issue_num, int) else None
    for text in blocked_by_texts(issue):
        for match in BLOCKER_ISSUE_REF_RE.finditer(text):
            ref = (match.group(1) or repo, int(match.group(2)))
            if ref != self_ref and ref not in refs:
                refs.append(ref)
    return refs


def format_blocker_ref(ref, repo):
    ref_repo, number = ref
    return f"#{number}" if ref_repo.lower() == repo.lower() else f"{ref_repo}#{number}"


def all_blockers_closed(issue, repo, open_issue_numbers, issue_state, state_cache):
    """Return (unblockable, blocker_labels). Only True when refs exist, no human gate, and all CLOSED."""
    if has_human_gate(issue):
        return False, []
    refs = issue_blocker_refs(issue, repo)
    if not refs:
        return False, []
    labels = []
    repo_l = repo.lower()
    for ref_repo, ref_num in refs:
        key = (ref_repo.lower(), ref_num)
        if key[0] == repo_l and ref_num in open_issue_numbers:
            return False, []
        if key not in state_cache:
            state_cache[key] = issue_state(ref_repo, ref_num)
        if state_cache[key] != "CLOSED":
            return False, []
        labels.append(format_blocker_ref((ref_repo, ref_num), repo))
    return True, labels


def analyze_repo(repo, issues, prs, live_workers, issue_state, state_cache=None, roots=None):
    cache = {} if state_cache is None else state_cache
    clean_issues = [
        row for row in (issues or ()) if isinstance(row, dict) and "pull_request" not in row
    ]
    open_nums = {
        row["number"] for row in clean_issues if isinstance(row.get("number"), int)
    }
    pr_nums = open_pr_issue_numbers(prs, repo)

    stale_in_progress = []
    unlabeled_ready_candidates = []
    newly_unblockable = []
    excluded = {
        "excluded_label": 0,
        "open_pr": 0,
        "live_worker": 0,
        "ready_for_agent": 0,
        "still_blocked": 0,
    }

    for issue in sorted(clean_issues, key=lambda r: int(r.get("number") or 0)):
        num = issue.get("number")
        if not isinstance(num, int):
            continue
        title = str(issue.get("title") or "")
        labels = issue_label_names(issue)
        label_list = sorted(labels)

        if labels & EXCLUDED_LABELS:
            excluded["excluded_label"] += 1
            continue
        if num in pr_nums:
            excluded["open_pr"] += 1
            continue
        if issue_has_live_worker(live_workers, repo, num, roots=roots):
            excluded["live_worker"] += 1
            continue

        item = {"number": num, "title": title, "labels": label_list}
        if CLAIM_LABEL in labels:
            stale_in_progress.append(item)
        elif BLOCKED_LABEL in labels:
            unblockable, blocker_labels = all_blockers_closed(
                issue, repo, open_nums, issue_state, cache
            )
            if unblockable:
                item["blockers"] = blocker_labels
                newly_unblockable.append(item)
            else:
                excluded["still_blocked"] += 1
        elif READY_LABEL in labels:
            excluded["ready_for_agent"] += 1
        else:
            unlabeled_ready_candidates.append(item)

    return {
        "repo": repo,
        "open_issue_count": len(clean_issues),
        "stale_in_progress": stale_in_progress,
        "unlabeled_ready_candidates": unlabeled_ready_candidates,
        "newly_unblockable": newly_unblockable,
        "excluded_counts": excluded,
    }


def total_gaps(results):
    return sum(
        len(r["stale_in_progress"])
        + len(r["unlabeled_ready_candidates"])
        + len(r["newly_unblockable"])
        for r in results
    )


def format_text_report(results, warnings=()):
    lines = []
    total_open = sum(r["open_issue_count"] for r in results)
    stale_total = sum(len(r["stale_in_progress"]) for r in results)
    unlabeled_total = sum(len(r["unlabeled_ready_candidates"]) for r in results)
    unblock_total = sum(len(r["newly_unblockable"]) for r in results)
    gaps = stale_total + unlabeled_total + unblock_total

    lines.append(
        f"backlog floor audit: {total_open} open issue(s) across {len(results)} repo(s) "
        f"(stale_in_progress={stale_total}, unlabeled_ready_candidates={unlabeled_total}, "
        f"newly_unblockable={unblock_total})"
    )
    for warning in warnings:
        lines.append(f"warning: {warning}")

    for category, heading in (
        ("stale_in_progress", "stale_in_progress (status:進行中, no open PR, no live worker)"),
        ("unlabeled_ready_candidates", "unlabeled_ready_candidates (missing ready-for-agent)"),
        ("newly_unblockable", "newly_unblockable (blocked, all Blocked by refs closed)"),
    ):
        rows = [
            (r["repo"], item)
            for r in results
            for item in r[category]
        ]
        if not rows:
            continue
        lines.append("")
        lines.append(f"{heading}:")
        for repo, item in rows:
            extra = f" [blockers closed: {', '.join(item['blockers'])}]" if "blockers" in item else ""
            label_str = ",".join(item["labels"]) if item["labels"] else "(none)"
            lines.append(f"  {repo}#{item['number']}\t{label_str}\t{item['title']}{extra}")

    lines.append("")
    if gaps == 0:
        lines.append("STATUS: OK (no actionable backlog gaps)")
    else:
        lines.append(f"STATUS: GAPS FOUND ({gaps} actionable issue(s))")
    return "\n".join(lines)


def parse_args(argv):
    cfg = ""
    cfg_set = False
    repos = []
    as_json = False
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg in ("-h", "--help"):
            return {"help": True}
        if arg == "--json":
            as_json = True
            i += 1
        elif arg == "--config":
            if i + 1 >= len(argv):
                raise CheckerError("missing value for --config")
            cfg = argv[i + 1]
            cfg_set = True
            i += 2
        elif arg == "--repo":
            if i + 1 >= len(argv):
                raise CheckerError("missing value for --repo")
            repos.append(argv[i + 1])
            i += 2
        else:
            raise CheckerError(f"unknown argument: {arg}")
    return {"help": False, "cfg": cfg, "cfg_set": cfg_set, "repos": repos, "json": as_json}


def main(argv=None, run=subprocess.run, env=None):
    args_list = sys.argv[1:] if argv is None else argv
    try:
        opts = parse_args(args_list)
        if opts["help"]:
            print(HELP)
            return 0
        cfg_path = discover_config_path(opts["cfg"], opts["cfg_set"], env=env)
        cfg = load_config(cfg_path)
        repos, roots = resolve_repos_and_roots(cfg, opts["repos"], run=run)
        live_workers = fetch_live_workers(config=cfg, run=run)
        state_cache = {}
        results = []
        for repo in repos:
            issues = fetch_open_issues(repo, run=run)
            prs = fetch_open_prs(repo, run=run)
            results.append(
                analyze_repo(
                    repo,
                    issues,
                    prs,
                    live_workers,
                    lambda r, n: fetch_issue_state(r, n, run=run),
                    state_cache=state_cache,
                    roots=roots,
                )
            )
    except CheckerError as exc:
        print(f"check-backlog-floor: {exc}", file=sys.stderr)
        print(USAGE, file=sys.stderr)
        return 2
    except Exception as exc:
        print(f"check-backlog-floor: unexpected error: {exc}", file=sys.stderr)
        return 2

    gaps = total_gaps(results)
    if opts["json"]:
        print(json.dumps({
            "repos": results,
            "total_gaps": gaps,
        }, ensure_ascii=False, indent=2))
    else:
        print(format_text_report(results))
    return 1 if gaps > 0 else 0


if __name__ == "__main__":
    sys.exit(main())
