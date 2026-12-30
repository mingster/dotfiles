#!/usr/bin/env python3
"""Single writer and invariant checker for issue state labels (dotfiles#3334).

Subcommands:
  move  --repo OWNER/REPO --issue N --to STATE --actor ACTOR --reason TEXT [--apply]
  check --repo OWNER/REPO [--issue N]

Dry run by default for `move`.
Exit codes:
  0  done, already at target state, or check clean
  1  transition refused, gh issue edit failed, or check found violations
  2  usage error or unreadable issue
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterable

STATES: tuple[str, ...] = (
    "needs-triage",
    "ready-for-agent",
    "status:進行中",
    "blocked",
    "owner",
    "tracking",
)
CLOSED_STATE = "closed"
VALID_TARGETS: tuple[str, ...] = (*STATES, CLOSED_STATE)
RETIRED_BOARD_LABELS: tuple[str, ...] = ("status:接下來", "status:等你決定")
OLD_HOLD_LABELS: tuple[str, ...] = (
    "deferred",
    "ready-for-human",
    "needs-elon",
    "needs-redesign",
)
ACTORS: tuple[str, ...] = ("cron", "pm", "worker", "ship", "owner")

# Healing precedence (docs/design/dispatch-decision-tree-redesign.md section 2.3):
# never starts work by mistake.
HEAL_PRECEDENCE: tuple[str, ...] = (
    "status:進行中",
    "owner",
    "tracking",
    "blocked",
    "needs-triage",
    "ready-for-agent",
)

# Allowed transitions from docs/design/dispatch-decision-tree-redesign.md section 2.3
# plus slice C1 claim_issue (needs-triage -> status:進行中 for worker) and gate hold moves
# (ready-for-agent -> blocked|owner for pm). Actor "owner" is allowed for every pair.
_NON_OWNER_TRANSITIONS: dict[tuple[str | None, str], frozenset[str]] = {
    (None, "needs-triage"): frozenset({"cron"}),
    (None, CLOSED_STATE): frozenset({"pm"}),
    ("needs-triage", "ready-for-agent"): frozenset({"pm"}),
    ("needs-triage", "status:進行中"): frozenset({"worker"}),
    ("needs-triage", "blocked"): frozenset({"pm"}),
    ("needs-triage", "owner"): frozenset({"pm"}),
    ("needs-triage", "tracking"): frozenset({"pm"}),
    ("needs-triage", CLOSED_STATE): frozenset({"pm"}),
    ("ready-for-agent", "status:進行中"): frozenset({"worker"}),
    ("ready-for-agent", "needs-triage"): frozenset({"cron", "pm"}),
    ("ready-for-agent", "blocked"): frozenset({"pm"}),
    ("ready-for-agent", "owner"): frozenset({"pm"}),
    ("ready-for-agent", CLOSED_STATE): frozenset({"pm"}),
    ("status:進行中", "ready-for-agent"): frozenset({"cron", "pm"}),
    ("status:進行中", "needs-triage"): frozenset({"cron"}),
    ("status:進行中", "blocked"): frozenset({"pm"}),
    ("status:進行中", "owner"): frozenset({"pm"}),
    ("status:進行中", CLOSED_STATE): frozenset({"ship", "pm"}),
    ("blocked", "ready-for-agent"): frozenset({"cron", "pm"}),
    ("blocked", "needs-triage"): frozenset({"cron", "pm"}),
    ("blocked", "owner"): frozenset({"pm"}),
    ("blocked", CLOSED_STATE): frozenset({"pm"}),
    ("owner", "needs-triage"): frozenset({"cron", "pm"}),
    ("owner", CLOSED_STATE): frozenset({"pm"}),
    ("tracking", "needs-triage"): frozenset({"pm"}),
    ("tracking", CLOSED_STATE): frozenset({"pm"}),
}

# Full transition table as data: every (from_state, to_state) -> allowed actors.
TRANSITIONS: dict[tuple[str | None, str], frozenset[str]] = {
    (src, dst): _NON_OWNER_TRANSITIONS.get((src, dst), frozenset()) | frozenset({"owner"})
    for src in (None, *STATES)
    for dst in VALID_TARGETS
    if src != dst
}

# Targets a PM may assign when migrating an issue that carries only an old hold and no canonical state.
_PM_OLD_HOLD_FROM_NONE_TARGETS: frozenset[str] = frozenset(
    {"needs-triage", "blocked", "owner", "tracking", CLOSED_STATE}
)

_REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
_STATE_SET = frozenset(STATES)
_RETIRED_SET = frozenset(RETIRED_BOARD_LABELS)
_OLD_HOLD_SET = frozenset(OLD_HOLD_LABELS)


class IssueStateUsageError(ValueError):
    """Invalid CLI arguments or parameters (exit 2)."""


class IssueReadError(RuntimeError):
    """Issue or issue list could not be read or parsed (exit 2)."""


@dataclass(frozen=True)
class MoveResult:
    exit_code: int
    repo: str
    issue: int
    to_state: str
    actor: str
    reason: str
    to_add: tuple[str, ...] = ()
    to_remove: tuple[str, ...] = ()
    changed: bool = False
    applied: bool = False
    refused: bool = False
    message: str = ""


@dataclass(frozen=True)
class CheckResult:
    exit_code: int
    problems: tuple[str, ...] = field(default_factory=tuple)


def validate_repo(repo: str) -> str:
    if not isinstance(repo, str) or not _REPO_RE.match(repo):
        raise IssueStateUsageError(f"invalid --repo (expected OWNER/REPO): {repo!r}")
    owner, name = repo.split("/", 1)
    if owner in (".", "..") or name in (".", ".."):
        raise IssueStateUsageError(f"invalid --repo (expected OWNER/REPO): {repo!r}")
    return repo


def validate_issue(issue: Any) -> int:
    if isinstance(issue, bool):
        raise IssueStateUsageError(f"invalid --issue: {issue!r}")
    if isinstance(issue, str):
        raw = issue.strip().lstrip("#")
        if not raw.isdigit():
            raise IssueStateUsageError(f"invalid --issue: {issue!r}")
        num = int(raw)
    elif isinstance(issue, int):
        num = issue
    else:
        raise IssueStateUsageError(f"invalid --issue: {issue!r}")
    if num < 1:
        raise IssueStateUsageError(f"invalid --issue (must be >= 1): {issue!r}")
    return num


def extract_label_names(issue_obj: Any) -> list[str]:
    if not isinstance(issue_obj, dict):
        raise IssueReadError("issue payload is not a JSON object")
    raw_labels = issue_obj.get("labels")
    if not isinstance(raw_labels, list):
        raise IssueReadError("issue payload is missing a labels array")
    names: list[str] = []
    for entry in raw_labels:
        if isinstance(entry, str):
            name = entry
        elif isinstance(entry, dict) and isinstance(entry.get("name"), str):
            name = entry["name"]
        else:
            raise IssueReadError(f"malformed label entry in issue payload: {entry!r}")
        if name and name not in names:
            names.append(name)
    return names


def current_states(labels: Iterable[str]) -> list[str]:
    present = set(labels)
    return [state for state in STATES if state in present]


def old_holds_on(labels: Iterable[str]) -> list[str]:
    present = set(labels)
    return [hold for hold in OLD_HOLD_LABELS if hold in present]


def heal_target(labels: Iterable[str], *, in_progress_live: bool = True) -> str | None:
    present = set(labels)
    for state in HEAL_PRECEDENCE:
        if state == "status:進行中" and not in_progress_live:
            continue
        if state in present:
            return state
    if "status:進行中" in present:
        return "status:進行中"
    return None


def check_transition(
    current_labels: Iterable[str],
    to_state: str,
    actor: str,
    *,
    in_progress_live: bool = True,
) -> tuple[bool, str]:
    if to_state not in VALID_TARGETS:
        raise IssueStateUsageError(f"unknown target state: {to_state!r}")
    if actor not in ACTORS:
        raise IssueStateUsageError(f"unknown actor: {actor!r}")

    labels = list(current_labels)
    holds = old_holds_on(labels)
    if holds and actor not in ("pm", "owner"):
        return (
            False,
            f"issue carries old hold label(s) ({', '.join(holds)}); only pm or owner may move it",
        )

    states = current_states(labels)

    if to_state == CLOSED_STATE:
        if not states:
            if actor in TRANSITIONS.get((None, CLOSED_STATE), frozenset()):
                return True, "allowed"
            return False, f"actor {actor} may not move none -> {CLOSED_STATE}"
        for state in states:
            if actor not in TRANSITIONS.get((state, CLOSED_STATE), frozenset()):
                return False, f"actor {actor} may not move {state} -> {CLOSED_STATE}"
        return True, "allowed"

    if states == [to_state]:
        return True, f"already {to_state}"

    if not states:
        if holds and actor == "pm" and to_state in _PM_OLD_HOLD_FROM_NONE_TARGETS:
            return True, "allowed"
        if actor in TRANSITIONS.get((None, to_state), frozenset()):
            return True, "allowed"
        return False, f"actor {actor} may not move none -> {to_state}"

    if len(states) == 1:
        src = states[0]
        if actor in TRANSITIONS.get((src, to_state), frozenset()):
            return True, "allowed"
        return False, f"actor {actor} may not move {src} -> {to_state}"

    # Multiple state labels currently present on the issue.
    # Only cron, pm, and owner may reconcile duplicate state labels; workers and ship never touch a conflicting pair.
    if actor not in ("cron", "pm", "owner"):
        return (
            False,
            f"actor {actor} may not reconcile duplicate states ({', '.join(states)})",
        )
    # First check whether every other present state legally transitions to to_state for this actor
    # (e.g. cron moving [status:進行中, needs-triage] -> needs-triage on close_after_fails).
    other_states = [state for state in states if state != to_state]
    if all(actor in TRANSITIONS.get((state, to_state), frozenset()) for state in other_states):
        return True, "allowed"

    if to_state in states:
        if actor in ("pm", "owner"):
            return True, "allowed (heal duplicate states)"
        winner = heal_target(labels, in_progress_live=in_progress_live)
        if to_state == winner:
            return True, "allowed (cron heal)"
        return (
            False,
            f"actor cron must heal duplicate states ({', '.join(states)}) to {winner}, not {to_state}",
        )

    for state in other_states:
        if actor not in TRANSITIONS.get((state, to_state), frozenset()):
            return (
                False,
                f"actor {actor} may not move {state} -> {to_state} (current states: {', '.join(states)})",
            )
    return True, "allowed"


def _validate_extra_labels(
    add_labels: Iterable[str],
    remove_labels: Iterable[str],
) -> tuple[list[str], list[str]]:
    extra_add: list[str] = []
    for lbl in add_labels:
        clean = lbl.strip()
        if not clean:
            continue
        if clean in _STATE_SET or clean in _RETIRED_SET:
            raise IssueStateUsageError(
                f"state or retired board label {clean!r} cannot be passed via --add-label; use --to"
            )
        if clean not in extra_add:
            extra_add.append(clean)

    extra_rm: list[str] = []
    for lbl in remove_labels:
        clean = lbl.strip()
        if not clean:
            continue
        if clean in _STATE_SET or clean in _RETIRED_SET:
            raise IssueStateUsageError(
                f"state or retired board label {clean!r} cannot be passed via --remove-label; managed automatically"
            )
        if clean not in extra_rm:
            extra_rm.append(clean)

    return extra_add, extra_rm


def plan_edit(
    current_labels: Iterable[str],
    to_state: str,
    *,
    add_labels: Iterable[str] = (),
    remove_labels: Iterable[str] = (),
) -> tuple[list[str], list[str]]:
    if to_state not in VALID_TARGETS:
        raise IssueStateUsageError(f"unknown target state: {to_state!r}")

    extra_add, extra_rm = _validate_extra_labels(add_labels, remove_labels)

    cur = set(current_labels)
    to_add: list[str] = []
    if to_state != CLOSED_STATE and to_state not in cur:
        to_add.append(to_state)
    for lbl in extra_add:
        if lbl not in cur and lbl not in to_add:
            to_add.append(lbl)

    to_remove: list[str] = []
    for state in STATES:
        if state != to_state and state in cur:
            to_remove.append(state)
    for retired in RETIRED_BOARD_LABELS:
        if retired in cur and retired not in to_remove:
            to_remove.append(retired)
    for lbl in extra_rm:
        if lbl in cur and lbl not in to_remove and lbl not in to_add:
            to_remove.append(lbl)

    return to_add, to_remove


def _load_gh_rest_module() -> Any:
    rest_path = Path(__file__).resolve().parent / "lib" / "gh_rest.py"
    if not rest_path.is_file():
        raise IssueReadError(f"gh_rest.py not found at {rest_path}")
    spec = importlib.util.spec_from_file_location("dotfiles_issue_state_gh_rest", rest_path)
    if spec is None or spec.loader is None:
        raise IssueReadError(f"cannot load {rest_path}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _reader_mode() -> str:
    explicit = os.environ.get("ISSUE_STATE_READER", "").strip().lower()
    if explicit == "gh":
        return "gh"
    if os.environ.get("GH_REST_CLI", "").strip():
        return "rest-cli"
    if explicit == "rest" or os.environ.get("GH_REST_API_BASE", "").strip():
        return "rest-py"
    return "gh"


def _run_cmd(cmd: list[str], run: Callable[..., Any]) -> subprocess.CompletedProcess[str]:
    try:
        return run(cmd, capture_output=True, text=True, timeout=60, check=False)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise IssueReadError(f"command failed ({cmd[0]}): {exc}") from exc


def read_issue(
    repo: str,
    issue: int,
    *,
    run: Callable[..., Any] = subprocess.run,
) -> dict[str, Any]:
    mode = _reader_mode()
    if mode == "rest-cli":
        cli = os.environ["GH_REST_CLI"].strip()
        cmd = [cli, "get-issue", "--repo", repo, "--number", str(issue)]
        if not os.access(cli, os.X_OK):
            cmd = ["bash", *cmd]
        proc = _run_cmd(cmd, run)
        if proc.returncode != 0:
            detail = (proc.stderr or "").strip()[:200]
            raise IssueReadError(f"could not read {repo}#{issue} via GH_REST_CLI: {detail or f'exit {proc.returncode}'}")
        try:
            data = json.loads(proc.stdout)
        except ValueError as exc:
            raise IssueReadError(f"malformed JSON reading {repo}#{issue}") from exc
        if not isinstance(data, dict):
            raise IssueReadError(f"expected JSON object reading {repo}#{issue}")
        return data

    if mode == "rest-py":
        try:
            mod = _load_gh_rest_module()
            client = mod.GitHubRestClient()
            data = client.get_issue(repo, issue)
        except Exception as exc:
            raise IssueReadError(f"could not read {repo}#{issue} over REST: {exc}") from exc
        if not isinstance(data, dict):
            raise IssueReadError(f"expected JSON object reading {repo}#{issue}")
        return data

    cmd = ["gh", "issue", "view", str(issue), "--repo", repo, "--json", "number,state,labels"]
    proc = _run_cmd(cmd, run)
    if proc.returncode != 0:
        detail = (proc.stderr or "").strip()[:200]
        raise IssueReadError(f"could not read {repo}#{issue}: {detail or f'exit {proc.returncode}'}")
    try:
        data = json.loads(proc.stdout)
    except ValueError as exc:
        raise IssueReadError(f"malformed JSON reading {repo}#{issue}") from exc
    if not isinstance(data, dict):
        raise IssueReadError(f"expected JSON object reading {repo}#{issue}")
    return data


def list_open_issues(
    repo: str,
    *,
    run: Callable[..., Any] = subprocess.run,
) -> list[dict[str, Any]]:
    mode = _reader_mode()
    if mode == "rest-cli":
        cli = os.environ["GH_REST_CLI"].strip()
        cmd = [cli, "list-issues", "--repo", repo, "--state", "open", "--limit", "500"]
        if not os.access(cli, os.X_OK):
            cmd = ["bash", *cmd]
        proc = _run_cmd(cmd, run)
        if proc.returncode != 0:
            detail = (proc.stderr or "").strip()[:200]
            raise IssueReadError(f"could not list open issues for {repo} via GH_REST_CLI: {detail or f'exit {proc.returncode}'}")
        try:
            data = json.loads(proc.stdout)
        except ValueError as exc:
            raise IssueReadError(f"malformed JSON listing open issues for {repo}") from exc
        if not isinstance(data, list):
            raise IssueReadError(f"expected JSON array listing open issues for {repo}")
        return [row for row in data if isinstance(row, dict) and "pull_request" not in row]

    if mode == "rest-py":
        try:
            mod = _load_gh_rest_module()
            client = mod.GitHubRestClient()
            data = client.list_issues(repo, state="open", limit=500)
        except Exception as exc:
            raise IssueReadError(f"could not list open issues for {repo} over REST: {exc}") from exc
        if not isinstance(data, list):
            raise IssueReadError(f"expected JSON array listing open issues for {repo}")
        return data

    cmd = ["gh", "issue", "list", "--repo", repo, "--state", "open", "--limit", "500", "--json", "number,state,labels"]
    proc = _run_cmd(cmd, run)
    if proc.returncode != 0:
        detail = (proc.stderr or "").strip()[:200]
        raise IssueReadError(f"could not list open issues for {repo}: {detail or f'exit {proc.returncode}'}")
    try:
        data = json.loads(proc.stdout)
    except ValueError as exc:
        raise IssueReadError(f"malformed JSON listing open issues for {repo}") from exc
    if not isinstance(data, list):
        raise IssueReadError(f"expected JSON array listing open issues for {repo}")
    return data


def format_diff_line(issue: int, to_add: Iterable[str], to_remove: Iterable[str]) -> str:
    parts = [f"#{issue}"]
    for lbl in to_add:
        parts.append(f"+{lbl}")
    for lbl in to_remove:
        parts.append(f"-{lbl}")
    return " ".join(parts)


def move_issue(
    repo: str,
    issue: int,
    to_state: str,
    actor: str,
    reason: str,
    *,
    apply: bool = False,
    add_labels: Iterable[str] = (),
    remove_labels: Iterable[str] = (),
    current_labels: Iterable[str] | None = None,
    in_progress_live: bool = True,
    run: Callable[..., Any] = subprocess.run,
    read_issue_fn: Callable[[str, int], dict[str, Any]] | None = None,
) -> MoveResult:
    repo = validate_repo(repo)
    issue_num = validate_issue(issue)
    if to_state not in VALID_TARGETS:
        raise IssueStateUsageError(f"unknown --to state {to_state!r} (valid: {', '.join(VALID_TARGETS)})")
    if actor not in ACTORS:
        raise IssueStateUsageError(f"unknown --actor {actor!r} (valid: {', '.join(ACTORS)})")
    clean_reason = reason.strip() if isinstance(reason, str) else ""
    if not clean_reason:
        raise IssueStateUsageError("--reason must be non-empty")
    extra_add, extra_rm = _validate_extra_labels(add_labels, remove_labels)

    if current_labels is None:
        if read_issue_fn is not None:
            issue_obj = read_issue_fn(repo, issue_num)
        else:
            issue_obj = read_issue(repo, issue_num, run=run)
        labels = extract_label_names(issue_obj)
    else:
        labels = [lbl.strip() for lbl in current_labels if lbl and lbl.strip()]

    allowed, note = check_transition(labels, to_state, actor, in_progress_live=in_progress_live)
    if not allowed:
        return MoveResult(
            exit_code=1,
            repo=repo,
            issue=issue_num,
            to_state=to_state,
            actor=actor,
            reason=clean_reason,
            refused=True,
            message=note,
        )

    to_add, to_remove = plan_edit(
        labels,
        to_state,
        add_labels=extra_add,
        remove_labels=extra_rm,
    )
    if not to_add and not to_remove:
        return MoveResult(
            exit_code=0,
            repo=repo,
            issue=issue_num,
            to_state=to_state,
            actor=actor,
            reason=clean_reason,
            changed=False,
            applied=False,
            message=f"#{issue_num} ok ({note})",
        )

    if apply:
        cmd = ["gh", "issue", "edit", str(issue_num), "--repo", repo]
        if to_add:
            cmd.extend(["--add-label", ",".join(to_add)])
        if to_remove:
            cmd.extend(["--remove-label", ",".join(to_remove)])
        try:
            proc = run(cmd, capture_output=True, text=True, timeout=60, check=False)
        except (OSError, subprocess.TimeoutExpired) as exc:
            return MoveResult(
                exit_code=1,
                repo=repo,
                issue=issue_num,
                to_state=to_state,
                actor=actor,
                reason=clean_reason,
                to_add=tuple(to_add),
                to_remove=tuple(to_remove),
                changed=True,
                applied=False,
                message=f"gh issue edit failed for {repo}#{issue_num}: {exc}",
            )
        if proc.returncode != 0:
            detail = (proc.stderr or "").strip()[:200]
            return MoveResult(
                exit_code=1,
                repo=repo,
                issue=issue_num,
                to_state=to_state,
                actor=actor,
                reason=clean_reason,
                to_add=tuple(to_add),
                to_remove=tuple(to_remove),
                changed=True,
                applied=False,
                message=f"gh issue edit failed for {repo}#{issue_num}: {detail or f'exit {proc.returncode}'}",
            )

    return MoveResult(
        exit_code=0,
        repo=repo,
        issue=issue_num,
        to_state=to_state,
        actor=actor,
        reason=clean_reason,
        to_add=tuple(to_add),
        to_remove=tuple(to_remove),
        changed=True,
        applied=apply,
        message=format_diff_line(issue_num, to_add, to_remove),
    )


def _is_open_issue(issue_obj: dict[str, Any]) -> bool:
    raw_state = issue_obj.get("state")
    if raw_state is None:
        return True
    return str(raw_state).strip().lower() == "open"


def check_issues(
    repo: str,
    *,
    issue: int | None = None,
    run: Callable[..., Any] = subprocess.run,
    read_issue_fn: Callable[[str, int], dict[str, Any]] | None = None,
    list_issues_fn: Callable[[str], list[dict[str, Any]]] | None = None,
) -> CheckResult:
    repo = validate_repo(repo)
    if issue is not None:
        issue_num = validate_issue(issue)
        obj = read_issue_fn(repo, issue_num) if read_issue_fn is not None else read_issue(repo, issue_num, run=run)
        if "number" not in obj:
            obj = dict(obj, number=issue_num)
        rows = [obj]
    else:
        rows = list_issues_fn(repo) if list_issues_fn is not None else list_open_issues(repo, run=run)

    problems: list[str] = []
    for row in rows:
        if not isinstance(row, dict):
            raise IssueReadError("issue list contains a non-object entry")
        if "pull_request" in row:
            continue
        if not _is_open_issue(row):
            continue
        num = row.get("number")
        if isinstance(num, bool) or not isinstance(num, int) or num < 1:
            raise IssueReadError(f"issue entry has invalid number: {num!r}")
        labels = extract_label_names(row)
        states = current_states(labels)
        if len(states) == 0:
            problems.append(f"#{num} no state label")
        elif len(states) > 1:
            problems.append(f"#{num} multiple state labels: {', '.join(states)}")

    return CheckResult(exit_code=1 if problems else 0, problems=tuple(problems))


def _split_csv_args(values: list[str] | None) -> list[str]:
    out: list[str] = []
    for chunk in values or []:
        for part in chunk.split(","):
            item = part.strip()
            if item and item not in out:
                out.append(item)
    return out


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="issue_state.py",
        description="Single writer and checker for issue state labels.",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    move_p = sub.add_parser("move", help="Move an issue to a target state label (dry run by default).")
    move_p.add_argument("--repo", required=True, help="GitHub repository (OWNER/REPO)")
    move_p.add_argument("--issue", required=True, help="Issue number")
    move_p.add_argument("--to", required=True, dest="to_state", help=f"Target state ({', '.join(VALID_TARGETS)})")
    move_p.add_argument("--actor", required=True, help=f"Actor ({', '.join(ACTORS)})")
    move_p.add_argument("--reason", required=True, help="Reason for the transition")
    move_p.add_argument("--apply", action="store_true", help="Write the edit via gh issue edit")
    move_p.add_argument(
        "--add-label",
        action="append",
        default=[],
        help="Optional non-state label(s) to add in the same edit (comma-separated or repeatable)",
    )
    move_p.add_argument(
        "--remove-label",
        action="append",
        default=[],
        help="Optional non-state label(s) to remove in the same edit (comma-separated or repeatable)",
    )
    move_p.add_argument(
        "--current-labels",
        default=None,
        help="Optional pre-fetched comma-separated labels for batch sweeps (skips extra issue read)",
    )
    move_p.add_argument(
        "--in-progress-stale",
        action="store_true",
        help="Treat status:進行中 as having no live worker or open PR when healing duplicate states",
    )

    check_p = sub.add_parser("check", help="Check that open issues carry exactly one state label.")
    check_p.add_argument("--repo", required=True, help="GitHub repository (OWNER/REPO)")
    check_p.add_argument("--issue", default=None, help="Optional single issue number")

    return parser


def main(argv: list[str] | None = None, *, run: Callable[..., Any] = subprocess.run) -> int:
    parser = _build_parser()
    try:
        args = parser.parse_args(argv)
    except SystemExit as exc:
        code = exc.code if isinstance(exc.code, int) else 2
        return 0 if code == 0 else 2

    try:
        if args.command == "move":
            cur = None
            if args.current_labels is not None:
                cur = _split_csv_args([args.current_labels])
            result = move_issue(
                args.repo,
                args.issue,
                args.to_state,
                args.actor,
                args.reason,
                apply=args.apply,
                add_labels=_split_csv_args(args.add_label),
                remove_labels=_split_csv_args(args.remove_label),
                current_labels=cur,
                in_progress_live=not args.in_progress_stale,
                run=run,
            )
            if result.exit_code != 0:
                print(f"issue_state: refused: {result.message}" if result.refused else f"issue_state: {result.message}", file=sys.stderr)
                return result.exit_code
            print(result.message)
            return 0

        if args.command == "check":
            res = check_issues(args.repo, issue=args.issue, run=run)
            for line in res.problems:
                print(line)
            return res.exit_code

        raise IssueStateUsageError(f"unknown command: {args.command!r}")
    except IssueStateUsageError as exc:
        print(f"issue_state: usage error: {exc}", file=sys.stderr)
        return 2
    except IssueReadError as exc:
        print(f"issue_state: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
