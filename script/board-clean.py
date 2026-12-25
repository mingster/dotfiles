#!/usr/bin/env python3
"""Clean Orca board cards that have been Done for 30 minutes.

The hourly board-sweep job (and a wrap-up round) runs this after board-done. A card that just
became Done stays until a later round. An `archived` card (a stopped stalled
worker) is treated the same as a Done (`completed`) card. Cleanup runs on the host named by the
dispatch record (`--environment`): worktree, local branch, remote branch,
terminals and session. A host that cannot be reached is skipped and tried again
next round. It is not treated as gone. A round cut off by BOARD_CLEAN_BUDGET_S
resumes next time with the cards it has not looked at for longest.

--fleet gives each host its own worker, so a slow or unreachable host holds up
only its own cards. One host still cleans one card at a time.

Guards that keep a card, with a board comment naming the reason: unsaved
changes, commits that are not on main and not on any remote (unless HEAD is
exactly the last commit of a merged or closed PR: a squash merge deletes the
remote branch, and GitHub keeps the commits of the PR), a pushed branch
whose commits are on no other origin ref and that has an open PR or no PR
(cleaning deletes origin/<branch>, its only copy), an unreleased
worker, the coordinator's own worktree, a lead-* worktree, an rm-* worktree,
the main checkout, a protected branch, or an archive/ branch. Once its worker
is released, a verify-*, qa-* or rm-* branch is deleted even with local
commits. A failed or stopped card is cleaned under those same guards.

Dry run is the default and names every Done card it would clean or keep.
"""
from __future__ import annotations

import builtins
import importlib.util
import json
import os
import re
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path

CLEAN_DETAIL = "worktree, local branch, remote branch, terminals, session"
THROWAWAY_PREFIXES = ("verify-", "qa-", "rm-")
PROTECTED_BRANCHES = frozenset({"main", "master", "staging", "production", "HEAD"})
_MODULE = None
DEADLINE: float | None = None
MIN_CALL_S = 1.0
BUDGET_LINE = "board-clean: time budget spent; the cards left are cleaned next round"
STATE_LOCK = threading.Lock()  # the stamp and seen files, and the Round fields
PRINT_LOCK = threading.Lock()


def print(text: str, file=None) -> None:
    """Write a whole line at once, so lines from two hosts never mix."""
    with PRINT_LOCK:
        builtins.print(text + "\n", end="", file=file)


class OutOfTime(Exception):
    """The round budget cut a call short or left too little time to start one."""


def start_budget() -> None:
    """Set the round deadline from BOARD_CLEAN_BUDGET_S. No variable means no deadline."""
    global DEADLINE
    DEADLINE = None
    try:
        seconds = float(os.environ.get("BOARD_CLEAN_BUDGET_S", ""))
    except ValueError:
        return
    DEADLINE = time.monotonic() + seconds


def check_budget() -> None:
    if DEADLINE is not None and DEADLINE - time.monotonic() < MIN_CALL_S:
        raise OutOfTime()


def run_process(cmd: list[str], timeout: float) -> subprocess.CompletedProcess:
    """Every subprocess starts here. The timeout drops to the time left in the round.

    A call whose lowered timeout expires raises OutOfTime: its answer is unknown.
    A call that ran its own full timeout raises TimeoutExpired, a normal failure.
    """
    allowed = timeout
    if DEADLINE is not None:
        left = DEADLINE - time.monotonic()
        if left < MIN_CALL_S:
            raise OutOfTime()
        allowed = min(timeout, left)
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=allowed, check=False)
    except subprocess.TimeoutExpired:
        if allowed < timeout:
            raise OutOfTime() from None
        raise


def run_json(cmd: list[str], timeout: int) -> tuple[dict | list | None, str]:
    """board-done's run_json, run through run_process. board() installs it."""
    try:
        proc = run_process(cmd, timeout)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return None, str(exc)
    if proc.returncode != 0:
        return None, (proc.stderr or proc.stdout or "exit %s" % proc.returncode).strip()
    try:
        return json.loads(proc.stdout), ""
    except json.JSONDecodeError:
        return None, "unreadable json"


def board():
    global _MODULE
    if _MODULE is None:
        path = Path(__file__).resolve().parent / "board-done.py"
        spec = importlib.util.spec_from_file_location("board_done", path)
        if spec is None or spec.loader is None:
            raise RuntimeError("cannot load board-done.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        module.run_json = run_json
        _MODULE = module
    return _MODULE


def seen_path() -> str:
    return os.path.join(os.path.dirname(board().stamp_path()), "board-clean-seen.json")


def load_seen() -> dict:
    try:
        with open(seen_path(), encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, json.JSONDecodeError):
        return {}
    return {k: v for k, v in data.items() if isinstance(v, int)} if isinstance(data, dict) else {}


def save_seen(seen: dict) -> None:
    try:
        os.makedirs(os.path.dirname(seen_path()), exist_ok=True)
        with open(seen_path() + ".tmp", "w", encoding="utf-8") as handle:
            json.dump(seen, handle, sort_keys=True)
        os.replace(seen_path() + ".tmp", seen_path())
    except OSError as exc:
        print("board-clean: could not record the cards looked at (%s)" % exc, file=sys.stderr)


def clock_ms() -> int:
    override = os.environ.get("BOARD_CLEAN_NOW_MS")
    if override and override.isdigit():
        return int(override)
    return int(time.time() * 1000)


def window_ms() -> int:
    override = os.environ.get("BOARD_CLEAN_DONE_MS")
    if override and override.isdigit():
        return int(override)
    return 30 * 60 * 1000


def as_ms(value: object) -> int | None:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    number = int(value)
    if number <= 0:
        return None
    if number < 10_000_000_000:
        return number * 1000
    return number


def normalize(environment: str) -> str:
    return environment or "local"


def plain_branch(tree: dict) -> str:
    return board().branch_name(tree)


def is_throwaway(branch: str) -> bool:
    name = branch.split("/")[-1]
    return any(name.startswith(prefix) for prefix in THROWAWAY_PREFIXES)


def leaf(path: str) -> str:
    return os.path.basename(path.rstrip("/"))


def is_coordinator(tree: dict, workers: list[dict]) -> bool:
    if tree.get("coordinator") is True:
        return True
    name = leaf(str(tree.get("path") or ""))
    if name.startswith("elon-") or name.startswith("coord-"):
        return True
    for row in workers:
        projection = row.get("projection") if isinstance(row.get("projection"), dict) else {}
        role = projection.get("role") or row.get("role") or ""
        if isinstance(role, str) and role.lower() in ("elon", "coordinator"):
            return True
    return False


def named_host(value: object) -> str:
    """A remote environment id. "local" only means the machine the list was taken from."""
    if not isinstance(value, str):
        return ""
    text = value.strip()
    if text in ("", "local"):
        return ""
    return text


def dispatch_environment(workers: list[dict], listed: str) -> tuple[str, str | None]:
    """Host from the dispatch record. The listed environment is the fallback."""
    found: list[str] = []
    for row in workers:
        projection = row.get("projection") if isinstance(row.get("projection"), dict) else {}
        host = projection.get("host") if isinstance(projection.get("host"), dict) else {}
        ident = named_host(host.get("id")) or named_host(projection.get("environment")) or named_host(row.get("host"))
        if ident:
            found.append(ident)
    unique = set(found)
    if len(unique) > 1:
        return normalize(listed), "dispatch hosts disagree"
    if len(unique) == 1:
        return normalize(next(iter(unique))), None
    return normalize(listed), None


def resolve_since(tree: dict, environment: str, stamps: dict[str, int], now: int) -> int:
    key = board().stamp_key(environment, str(tree.get("path") or ""))
    if key in stamps:
        return stamps[key]
    activity = as_ms(tree.get("lastActivityAt"))
    if activity is not None:
        return activity
    return now


def metadata_keep_reason(
    tree: dict,
    workers: list[dict],
    now_ms: int,
    done_since_ms: int,
    limit_ms: int,
) -> str | None:
    """Why this Done card stays from its board data alone, before any git probe."""
    if now_ms - done_since_ms < limit_ms:
        minutes = max(1, limit_ms // 60000)
        return "Done for less than %s minutes" % minutes
    if tree.get("isMainWorktree") is True:
        return "main checkout"
    branch = plain_branch(tree)
    if branch.startswith("archive/"):
        return "archive branch"
    if branch in PROTECTED_BRANCHES:
        return "protected branch"
    if is_coordinator(tree, workers):
        return "coordinator worktree"
    name = leaf(str(tree.get("path") or ""))
    if name.startswith("lead-"):
        return "lead worktree"
    kinds = [board().worker_kind(row) for row in workers]
    if any(kind in ("working", "other") for kind in kinds):
        return "unreleased worker"
    return None


def keep_reason(
    tree: dict,
    workers: list[dict],
    facts: dict,
    now_ms: int,
    done_since_ms: int,
    limit_ms: int,
) -> str | None:
    """Why this Done card stays. None means clean it."""
    early = metadata_keep_reason(tree, workers, now_ms, done_since_ms, limit_ms)
    if early:
        return early
    branch = plain_branch(tree)
    name = leaf(str(tree.get("path") or ""))
    kinds = [board().worker_kind(row) for row in workers]
    dirty = facts.get("dirty")
    unpushed = facts.get("unpushed")
    if dirty is None:
        return "unsaved changes unreadable"
    if dirty:
        return "unsaved changes"
    released = not workers or all(kind == "released" for kind in kinds)
    if is_throwaway(branch) and released:
        return None
    if name.startswith("rm-"):
        return "rm worktree"
    if unpushed is None:
        return "commit reachability unreadable"
    pr = facts.get("pr")
    if unpushed:
        pr_heads = facts.get("pr_heads")
        if pr in ("merged", "closed") and facts.get("head") and pr_heads:
            return None if facts["head"] in pr_heads else "commits after PR head"
        return "commits not on any remote"
    unmerged = facts.get("unmerged")
    if unmerged is None:
        return "commit reachability unreadable"
    if not unmerged:
        return None
    # The work lives only on origin/<branch>, which cleaning deletes.
    if pr in ("merged", "closed"):
        return None
    if pr == "open":
        return "open PR"
    if pr == "none":
        return "pushed branch not merged and has no PR"
    return "PR state unreadable"


def report_line(apply: bool, action: str, path: str, detail: str, environment: str) -> str:
    host = normalize(environment)
    if apply:
        return "%s %s (%s) environment=%s" % (action, path, detail, host)
    return "[dry-run] would %s %s (%s) environment=%s" % (action, path, detail, host)


UNKNOWN_FACTS = {"dirty": None, "unpushed": None, "unmerged": None, "head": None}


def parse_probe(text: str) -> dict:
    """Read the probe's dirty/unpushed/head/unmerged lines. done: the last line arrived."""
    found = {**UNKNOWN_FACTS, "done": False}
    for line in text.splitlines():
        if ":" not in line:
            continue
        key, raw = line.split(":", 1)
        key, raw = key.strip(), raw.strip()
        if key == "head" and re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", raw):
            found["head"] = raw
        if key not in ("dirty", "unpushed", "unmerged"):
            continue
        if raw.isdigit():
            found[key] = int(raw) > 0
        elif raw != "unknown":
            continue
        if key == "unmerged":
            found["done"] = True
    return found


def text_from_read(data: dict) -> str:
    result = data.get("result") if isinstance(data.get("result"), dict) else {}
    for key in ("output", "text", "content", "screen"):
        if isinstance(result.get(key), str):
            return result[key]
    terminal = result.get("terminal") if isinstance(result.get("terminal"), dict) else {}
    tail = terminal.get("tail")
    if isinstance(tail, list):
        return "\n".join(str(line) for line in tail)
    for key in ("preview", "output", "text"):
        if isinstance(terminal.get(key), str):
            return terminal[key]
    lines = result.get("lines")
    if isinstance(lines, list):
        parts = []
        for line in lines:
            if isinstance(line, dict):
                parts.append(str(line.get("text") or ""))
            else:
                parts.append(str(line))
        return "\n".join(parts)
    return ""


def handle_of(data: dict) -> str:
    result = data.get("result") if isinstance(data.get("result"), dict) else {}
    if isinstance(result.get("handle"), str):
        return result["handle"]
    terminal = result.get("terminal") if isinstance(result.get("terminal"), dict) else {}
    if isinstance(terminal.get("handle"), str):
        return terminal["handle"]
    return ""


def call(environment: str, *args: str):
    cmd = list(args)
    if environment and environment != "local":
        cmd += ["--environment", environment]
    return board().orca_json(*cmd)


def tri(value: object) -> bool | None:
    if isinstance(value, bool):
        return value
    return None


def load_fact_table() -> dict | None:
    path = os.environ.get("BOARD_CLEAN_FACTS")
    if not path:
        return None
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, json.JSONDecodeError) as exc:
        print("board-clean: cannot read facts (%s); cards stay" % exc, file=sys.stderr)
        return {}
    return data if isinstance(data, dict) else {}


def _git(path: str, *args: str) -> str | None:
    try:
        done = run_process(["git", "-C", path, *args], 30)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return done.stdout.strip() if done.returncode == 0 else None


def _count(text: str | None) -> bool | None:
    return int(text) > 0 if text is not None and text.isdigit() else None


def local_git_facts(path: str) -> dict:
    """dirty: unsaved changes. unpushed: commits on no origin ref.
    unmerged: commits on no origin ref except the branch's own origin/<branch>. head: the commit checked out."""
    if not os.path.isdir(path):
        return dict(UNKNOWN_FACTS)
    status = _git(path, "status", "--porcelain", "--untracked-files=all")
    if status is None:
        return dict(UNKNOWN_FACTS)
    branch = _git(path, "symbolic-ref", "--short", "-q", "HEAD") or ""
    return {
        "dirty": bool(status),
        "unpushed": _count(_git(path, "rev-list", "--count", "HEAD", "--not", "--remotes=origin")),
        "unmerged": _count(_git(
            path, "rev-list", "--count", "HEAD", "--not",
            "--exclude=origin/%s" % branch, "--remotes=origin",
        )),
        "head": _git(path, "rev-parse", "HEAD"),
    }


def pr_facts(repo: str, branch: str) -> dict:
    """pr: open, merged, closed or none for the branch's PRs, None when gh cannot tell.
    pr_heads: the last commit of each merged or closed one. An open PR wins, since cleaning would close it."""
    found: dict = {"pr": None, "pr_heads": []}
    if not repo or not branch:
        return found
    rows = board().gh_json(
        ["pr", "list", "--repo", repo, "--head", branch, "--state", "all", "--json", "state,headRefOid"])
    if not isinstance(rows, list):
        return found
    prs = [(str(row.get("state") or "").upper(), row.get("headRefOid")) for row in rows if isinstance(row, dict)]
    states = {state for state, _head in prs}
    found["pr"] = next((state.lower() for state in ("OPEN", "MERGED", "CLOSED") if state in states), "none")
    found["pr_heads"] = [head for state, head in prs if state in ("MERGED", "CLOSED") and head]
    return found


PROBE_COMMAND = (
    "d=$(git status --porcelain --untracked-files=all 2>/dev/null | wc -l | tr -d ' '); "
    "u=$(git rev-list --count HEAD --not --remotes=origin 2>/dev/null || echo unknown); "
    "b=$(git symbolic-ref --short -q HEAD); "
    "m=$(git rev-list --count HEAD --not --exclude=\"origin/$b\" --remotes=origin 2>/dev/null"
    " || echo unknown); "
    "h=$(git rev-parse HEAD 2>/dev/null || echo unknown); "
    "printf 'dirty:%s\\nunpushed:%s\\nhead:%s\\nunmerged:%s\\n' \"$d\" \"$u\" \"$h\" \"$m\""
)
PROBE_READS = 15


def pause() -> None:
    time.sleep(1)


def remote_facts(path: str, environment: str) -> dict:
    """Run the probe in a shell on the host and read its lines back.

    The shell stays open (no `exit`): an exited terminal reads back an empty
    tail. A plain shell never reaches tui-idle, so poll the read instead.
    """
    data, _err = call(environment, "terminal", "create", "--worktree", "path:%s" % path, "--command", PROBE_COMMAND)
    if data is None:
        return dict(UNKNOWN_FACTS)
    handle = handle_of(data)
    parsed = parse_probe(text_from_read(data))
    if handle:
        for attempt in range(PROBE_READS):
            if parsed["done"]:
                break
            if attempt:
                pause()
            read, _err = call(environment, "terminal", "read", "--terminal", handle)
            if read is not None:
                parsed = parse_probe(text_from_read(read))
        call(environment, "terminal", "close", "--terminal", handle)
    if parsed["dirty"] is None and parsed["unpushed"] is None:
        return dict(UNKNOWN_FACTS)
    return {key: parsed[key] for key in UNKNOWN_FACTS}


def facts_for(path: str, environment: str, table: dict | None) -> dict:
    if table is not None:
        row = table.get(path)
        if not isinstance(row, dict):
            return dict(UNKNOWN_FACTS)
        found = {key: tri(row.get(key)) for key in ("dirty", "unpushed", "unmerged")}
        if isinstance(row.get("pr"), str):
            found["pr"] = row["pr"]
            found["pr_heads"] = row.get("pr_heads")
        found["head"] = row.get("head")
        return found
    if normalize(environment) == "local":
        return local_git_facts(path)
    return remote_facts(path, environment)


def shell_quote(value: str) -> str | None:
    if not value or re.search(r"[\n\r']", value):
        return None
    return "'%s'" % value


def branch_script(main: str, branch: str, throwaway: bool, proven_head: str = "") -> str | None:
    if not main or not branch:
        return None
    quoted_main = shell_quote(main)
    quoted_branch = shell_quote(branch)
    if not quoted_main or not quoted_branch:
        return None
    if proven_head:
        return "git -C %s update-ref -d %s %s; exit" % (
            quoted_main, shell_quote("refs/heads/" + branch), shell_quote(proven_head))
    flag = "-D" if throwaway else "-d"
    return "git -C %s branch %s %s; git -C %s push origin --delete %s; exit" % (
        quoted_main, flag, quoted_branch, quoted_main, quoted_branch,
    )


def main_checkout(trees: list[dict], project_id: object) -> str:
    for tree in trees:
        if tree.get("isMainWorktree") is True and tree.get("projectId") == project_id:
            path = tree.get("path") or ""
            if isinstance(path, str) and path:
                return path
    return ""


def comment(path: str, environment: str, reason: str, current: object) -> None:
    if isinstance(current, str) and current == reason:
        return
    data, err = call(environment, "worktree", "set", "--worktree", "path:%s" % path, "--comment", reason)
    if data is None:
        print("board-clean: could not comment on %s (%s)" % (path, err or "failed"), file=sys.stderr)


def sessions_closed(path: str, environment: str) -> bool:
    data, err = call(environment, "terminal", "list", "--worktree", "path:%s" % path)
    if data is None:
        print("board-clean: terminal list failed for %s (%s)" % (path, err or "failed"), file=sys.stderr)
        return False
    result = data.get("result") if isinstance(data.get("result"), dict) else {}
    if result.get("truncated") is True:
        print("board-clean: terminal list truncated for %s" % path, file=sys.stderr)
        return False
    terminals = result.get("terminals")
    if not isinstance(terminals, list):
        print("board-clean: terminal list unreadable for %s" % path, file=sys.stderr)
        return False
    if not terminals:
        return True
    closed, err = call(environment, "terminal", "close", "--worktree", "path:%s" % path, "--all")
    if closed is None:
        print("board-clean: terminal close failed for %s (%s)" % (path, err or "failed"), file=sys.stderr)
        return False
    return True


def delete_local_branches(main: str, branch: str, throwaway: bool, proven_head: str = "") -> None:
    """proven_head: the finished PR's last commit, on no remote ref. git branch -d refuses such a branch, so it is
    deleted only while it still points at that commit. The remote branch is gone or holds other commits: not touched."""
    if not main or not branch or not os.path.isdir(main):
        return
    if proven_head:
        if _git(main, "update-ref", "-d", "refs/heads/" + branch, proven_head) is None:
            print("board-clean: local branch delete failed for %s" % branch, file=sys.stderr)
        return
    flag = "-D" if throwaway else "-d"
    try:
        deleted = run_process(["git", "-C", main, "branch", flag, branch], 30)
        pushed = run_process(["git", "-C", main, "push", "origin", "--delete", branch], 30)
    except (OSError, subprocess.TimeoutExpired) as exc:
        print("board-clean: branch delete failed for %s (%s)" % (branch, exc), file=sys.stderr)
        return
    if deleted.returncode != 0:
        print("board-clean: local branch delete failed for %s" % branch, file=sys.stderr)
    if pushed.returncode != 0:
        print("board-clean: remote branch delete failed for %s" % branch, file=sys.stderr)


def delete_remote_branches(environment: str, main: str, branch: str, throwaway: bool, proven_head: str = "") -> None:
    script = branch_script(main, branch, throwaway, proven_head)
    if script is None:
        if branch:
            print("board-clean: branch delete skipped for %s" % branch, file=sys.stderr)
        return
    data, err = call(environment, "terminal", "create", "--worktree", "path:%s" % main, "--command", script)
    if data is None:
        print("board-clean: branch delete failed for %s (%s)" % (branch, err or "failed"), file=sys.stderr)
        return
    handle = handle_of(data)
    if not handle:
        return
    call(environment, "terminal", "wait", "--terminal", handle, "--for", "exit", "--timeout-ms", "20000")
    call(environment, "terminal", "close", "--terminal", handle)


def act_clean(path: str, environment: str, branch: str, main: str, throwaway: bool,
              proven_head: str = "") -> str | None:
    if not sessions_closed(path, environment):
        return "terminal close failed"
    data, err = call(environment, "worktree", "rm", "--worktree", "path:%s" % path, "--delete-branch")
    if data is None:
        print("board-clean: could not remove %s (%s)" % (path, err or "failed"), file=sys.stderr)
        return "remove failed"
    if normalize(environment) == "local":
        delete_local_branches(main, branch, throwaway, proven_head)
    else:
        delete_remote_branches(environment, main, branch, throwaway, proven_head)
    return None


def _next_cursor(result: dict) -> str:
    nxt = result.get("nextCursor")
    if not nxt and isinstance(result.get("page"), dict):
        page = result["page"]
        nxt = page.get("nextCursor") if page.get("hasMore") is True else ""
    return nxt if isinstance(nxt, str) else ""


def collect_pages(environment: str, base: list[str], field: str) -> tuple[list | None, str, str]:
    """Read every page. A missing or repeated cursor stops the walk; a failed page fails the walk."""
    rows: list = []
    cursor = ""
    seen: set[str] = set()
    scope = ""
    for _ in range(50):
        args = list(base)
        if cursor:
            args += ["--cursor", cursor]
        data, err = call(environment, *args)
        if data is None:
            return None, err or (field + " unreadable"), ""
        result = data.get("result") if isinstance(data.get("result"), dict) else {}
        if result.get("truncated") is True:
            return None, field + " truncated", ""
        page = result.get(field)
        if not isinstance(page, list):
            return None, field + " unreadable", ""
        if not scope:
            reported = result.get("scope") if isinstance(result.get("scope"), dict) else {}
            if isinstance(reported.get("source"), str):
                scope = reported["source"]
        rows.extend(page)
        nxt = _next_cursor(result)
        if not nxt or nxt in seen:
            break
        seen.add(nxt)
        cursor = nxt
    return rows, "", scope


def dedupe_workers(rows: list) -> list[dict]:
    kept: list[dict] = []
    seen: set[str] = set()
    for row in rows:
        if not isinstance(row, dict):
            continue
        ident = row.get("dispatchId") if isinstance(row.get("dispatchId"), str) else ""
        if ident and ident in seen:
            continue
        if ident:
            seen.add(ident)
        kept.append(row)
    return kept


def workers_for_host(environment: str) -> tuple[list[dict] | None, str]:
    """Workers on this host. A bound caller only sees its own run, so that list is not trusted."""
    direct, err, scope = collect_pages(
        environment, ["orchestration", "worker-list", "--limit", "100"], "workers"
    )
    if direct is None:
        return None, err
    if scope == "all":
        return dedupe_workers(direct), ""
    runs, err, _scope = collect_pages(environment, ["orchestration", "run-list"], "runs")
    if runs is None:
        return None, err or "worker list unavailable"
    rows: list = []
    for run in runs:
        if not isinstance(run, dict):
            continue
        run_id = run.get("id")
        if not isinstance(run_id, str) or not run_id:
            continue
        page, err, _page_scope = collect_pages(
            environment,
            ["orchestration", "worker-list", "--run", run_id, "--limit", "100"],
            "workers",
        )
        if page is None:
            return None, err
        rows.extend(page)
    return dedupe_workers(rows), ""


def workers_by_path(workers: list[dict]) -> dict[str, list[dict]]:
    grouped: dict[str, list[dict]] = {}
    for row in workers:
        path = board().row_path(row)
        if path:
            grouped.setdefault(path, []).append(row)
    return grouped


def consider(tree: dict, listed: str, grouped: dict[str, list[dict]] | None, trees: list[dict],
             stamps: dict[str, int], table: dict | None, apply: bool, now: int, limit: int,
             unreachable: set[str]) -> str:
    """Print one clean or keep line. Returns 'clean' or 'keep'."""
    path = str(tree.get("path") or "")
    workers = [] if grouped is None else grouped.get(path, [])
    if grouped is None:
        host, blocked = normalize(listed), "worker list unavailable"
    else:
        host, blocked = dispatch_environment(workers, listed)
    since = resolve_since(tree, listed, stamps, now)
    with STATE_LOCK:
        if apply and board().stamp_key(listed, path) not in stamps:
            board().remember_done(listed, path, since)
            stamps[board().stamp_key(listed, path)] = since
    card_facts: dict = {}
    if blocked:
        reason = blocked
    elif host in unreachable:
        reason = "host unreachable, retry next round"
    else:
        reason = metadata_keep_reason(tree, workers, now, since, limit)
        if reason is None:
            card_facts = facts_for(path, host, table)
            if card_facts.get("unmerged") and "pr" not in card_facts:
                card_facts.update(pr_facts(board().github_repo(tree.get("projectId")), plain_branch(tree)))
            reason = keep_reason(tree, workers, card_facts, now, since, limit)
    if reason:
        print(report_line(apply, "keep", path, reason, host))
        if apply:
            comment_host = listed if host in unreachable or blocked == "worker list unavailable" else host
            comment(path, comment_host, reason, tree.get("comment"))
        return "keep"
    branch = plain_branch(tree)
    main = main_checkout(trees, tree.get("projectId"))
    throwaway = is_throwaway(branch)
    if throwaway and branch and normalize(host) != "local" and branch_script(main, branch, True) is None:
        why = "main checkout unknown" if not main else "branch name is not safe to delete"
        print(report_line(apply, "keep", path, why, host))
        if apply:
            comment(path, host, why, tree.get("comment"))
        return "keep"
    if not apply:
        print(report_line(False, "clean", path, CLEAN_DETAIL, host))
        return "clean"
    # Unpushed work is cleaned only for a throwaway branch or when a finished PR holds this exact commit.
    proven_head = card_facts["head"] if card_facts.get("unpushed") and not throwaway else ""
    failed = act_clean(path, host, branch, main, throwaway, proven_head)
    if failed:
        print(report_line(True, "keep", path, failed, host))
        comment(path, host, failed, tree.get("comment"))
        return "keep"
    print(report_line(True, "clean", path, CLEAN_DETAIL, host))
    return "clean"


@dataclass(frozen=True)
class Card:
    key: str
    tree: dict
    listed: str
    host: str  # where the cleanup runs, from the dispatch record
    grouped: dict[str, list[dict]] | None
    trees: list[dict]


@dataclass
class Round:
    """What the host workers share. Writes hold STATE_LOCK."""
    apply: bool
    now: int
    limit: int
    table: dict | None
    stamps: dict[str, int]
    seen: dict[str, int]
    unreachable: set[str] = field(default_factory=set)
    deferred: list[Card] = field(default_factory=list)
    turn: int = 0
    cleaned: int = 0
    kept: int = 0
    out_of_time: bool = False


def host_cards(environment: str, state: Round) -> list[Card]:
    """The Done and archived cards one host lists. An unreachable host has none."""
    check_budget()
    label = normalize(environment)
    trees, err = board().worktrees_for(environment)
    if trees is None:
        with STATE_LOCK:
            state.unreachable.add(label)
        print("board-clean: skip %s (unreachable), retry next round" % label)
        if err:
            print("board-clean: %s: %s" % (label, err), file=sys.stderr)
        return []
    workers, werr = workers_for_host(environment)
    if workers is None:
        print("board-clean: worker list unavailable on %s; cards stay this round" % label, file=sys.stderr)
        if werr:
            print("board-clean: %s: %s" % (label, werr), file=sys.stderr)
    grouped = None if workers is None else workers_by_path(workers)
    cards = []
    for tree in trees:
        if (tree.get("workspaceStatus") or "") not in ("completed", "archived"):
            continue
        path = tree.get("path") or tree.get("workspacePath") or ""
        if not isinstance(path, str) or not path:
            continue
        host = label if grouped is None else dispatch_environment(grouped.get(path, []), label)[0]
        cards.append(Card(board().stamp_key(label, path), tree, label, host, grouped, trees))
    return cards


def clean_cards(cards: list[Card], state: Round) -> None:
    """One card at a time. Longest unvisited first, so a round cut off by the budget is resumed, not restarted."""
    for card in sorted(cards, key=lambda card: state.seen.get(card.key, 0)):
        check_budget()
        if state.apply:
            with STATE_LOCK:
                state.seen[card.key] = state.now + state.turn
                state.turn += 1
                save_seen(state.seen)
        outcome = consider(card.tree, card.listed, card.grouped, card.trees, state.stamps, state.table,
                           state.apply, state.now, state.limit, state.unreachable)
        with STATE_LOCK:
            if outcome == "clean":
                state.cleaned += 1
            else:
                state.kept += 1


def host_worker(environment: str, state: Round) -> None:
    """List one host and clean its own cards. A card whose cleanup runs on another host is deferred:
    that host has its own worker, and may not have answered yet."""
    label = normalize(environment)
    try:
        cards = host_cards(environment, state)
        with STATE_LOCK:
            if label not in state.unreachable:
                listed = {card.key for card in cards}
                for key in [key for key in state.seen if key.startswith(label + "\t") and key not in listed]:
                    del state.seen[key]
            state.deferred.extend(card for card in cards if card.host != label)
        clean_cards([card for card in cards if card.host == label], state)
    except OutOfTime:
        state.out_of_time = True


def main(argv: list[str] | None = None) -> int:
    start_budget()
    import argparse
    parser = argparse.ArgumentParser(description="Clean Done Orca board cards after 30 minutes.")
    parser.add_argument("--apply", action="store_true", help="Clean the cards. The default is a dry run.")
    parser.add_argument("--dry-run", action="store_true", help="Name every Done card that would be cleaned or kept.")
    parser.add_argument("--environment", default="", help="One paired Orca environment. Empty means this machine.")
    parser.add_argument("--fleet", action="store_true", help="This machine and every paired environment.")
    args = parser.parse_args(argv)
    if args.apply and args.dry_run:
        print("board-clean: --apply and --dry-run are exclusive", file=sys.stderr)
        return 2
    if args.fleet and args.environment:
        print("board-clean: --fleet and --environment are exclusive", file=sys.stderr)
        return 2
    apply = args.apply
    state = Round(apply, clock_ms(), window_ms(), load_fact_table(), board().load_stamps(), load_seen())
    try:
        targets = [args.environment]
        if args.fleet:
            targets = [""]
            ids, err = board().environment_ids()
            if ids is None:
                print("board-clean: environment list unavailable; remote hosts retry next round")
                if err:
                    print("board-clean: %s" % err, file=sys.stderr)
            else:
                targets.extend(ids)
        targets = list(dict.fromkeys(targets))
        with ThreadPoolExecutor(max_workers=len(targets)) as pool:
            workers = [pool.submit(host_worker, environment, state) for environment in targets]
        for worker in workers:
            worker.result()
        clean_cards(state.deferred, state)
    except OutOfTime:
        state.out_of_time = True
    if state.out_of_time:
        print(BUDGET_LINE)
    mode = "applied" if apply else "dry-run"
    print("%s: clean=%s keep=%s skipped_hosts=%s" % (mode, state.cleaned, state.kept, len(state.unreachable)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
