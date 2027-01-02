#!/usr/bin/env python3
"""Verify caller actor role for issue intake and promotion gates (#3668).

Replaces honor-system `--actor` flags with Orca terminal handle verification against
`${FLEET_WATCH_STATE:-$HOME/.claude/state/fleet-watch-elon.json}`:
  1. Non-empty ORCA_DISPATCH_ID -> verified role is `pm` (dispatched worker, cannot escalate).
  2. Non-empty ORCA_TERMINAL_HANDLE -> matches active `runs[].coordinator_handle` or
     `runs[].terminal` in FLEET_WATCH_STATE -> `coordinator`; otherwise -> `pm`.
  3. Outside Orca -> non-coordinator WORKER_ROLE -> `pm`; else `--actor owner` with TTY
     or valid unexpired owner approval token -> `owner`; else `--actor cron` -> `cron`;
     else fail-closed `pm`.
  4. Refuses `--actor owner` or `--actor coordinator` from verified `pm` (exit 1).

Usage: verify-gate-actor.py [--actor <requested>] [--state <path>]
"""
from __future__ import annotations

import argparse
import json
import math
import os
import sys
import time
from typing import Mapping


ENDED_RUN_STATES = frozenset({"completed", "ended", "stopped", "closed", "failed", "abandoned", "cancelled", "canceled"})
OWNER_TOKEN_SCOPES = frozenset({"issue-gate", "issue-label-gate", "all"})
OWNER_TOKEN_MAX_TTL_SECONDS = 3600


def active_coordinator_handles(state_path: str) -> set[str]:
    """Return active coordinator terminal handles from fleet-watch-elon.json (fail-closed empty set)."""
    if not state_path or not os.path.isfile(state_path):
        return set()
    try:
        with open(state_path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return set()
    if not isinstance(data, dict):
        return set()
    handles: set[str] = set()
    for row in data.get("runs") or []:
        if not isinstance(row, dict):
            continue
        state = str(row.get("status") or row.get("state") or "").strip().lower()
        if state in ENDED_RUN_STATES or row.get("ended_at") or row.get("closed_at"):
            continue
        for key in ("coordinator_handle", "terminal"):
            val = row.get(key)
            if isinstance(val, str) and val.strip():
                handles.add(val.strip())
    return handles


def has_valid_owner_token(env: Mapping[str, str], now: float | None = None) -> bool:
    """True when OWNER_APPROVAL_FILE or GUARD_APPROVAL_FILE holds a valid scoped, bounded-TTL approval entry."""
    path = (env.get("OWNER_APPROVAL_FILE") or env.get("GUARD_APPROVAL_FILE") or "").strip()
    if not path or not os.path.isfile(path):
        return False
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return False
    if isinstance(data, dict) and isinstance(data.get("approvals"), list):
        entries = data["approvals"]
    elif isinstance(data, dict):
        entries = [data]
    else:
        return False
    cur = time.time() if now is None else now
    for entry in entries:
        if not isinstance(entry, dict):
            continue
        exp = entry.get("expires_at")
        scope = entry.get("scope")
        if isinstance(exp, bool) or not isinstance(exp, (int, float)) or not math.isfinite(exp):
            continue
        if not isinstance(scope, str) or scope.strip().lower() not in OWNER_TOKEN_SCOPES:
            continue
        remaining = exp - cur
        if 0 < remaining <= OWNER_TOKEN_MAX_TTL_SECONDS:
            return True
    return False


def verify_actor(
    requested_actor: str = "",
    env: Mapping[str, str] | None = None,
    stdin_isatty: bool | None = None,
    state_path: str | None = None,
    now: float | None = None,
) -> tuple[str, str | None]:
    """Return (verified_role, error_message). Non-None error_message means privilege escalation refused."""
    env_map = os.environ if env is None else env
    req = (requested_actor or "").strip().lower()
    dispatch_id = (env_map.get("ORCA_DISPATCH_ID") or "").strip()
    handle = (env_map.get("ORCA_TERMINAL_HANDLE") or "").strip()
    resolved_state = state_path or env_map.get("FLEET_WATCH_STATE") or os.path.expanduser(
        "~/.claude/state/fleet-watch-elon.json"
    )
    is_tty = sys.stdin.isatty() if stdin_isatty is None else bool(stdin_isatty)

    if dispatch_id:
        verified = "pm"
    elif handle:
        handles = active_coordinator_handles(resolved_state)
        verified = "coordinator" if handle in handles else "pm"
    else:
        worker_role = (env_map.get("WORKER_ROLE") or "").strip().lower()
        if worker_role and worker_role not in ("coordinator", "elon"):
            verified = "pm"
        elif req == "owner" and (is_tty or has_valid_owner_token(env_map, now=now)):
            verified = "owner"
        elif req == "cron":
            verified = "cron"
        else:
            verified = "pm"

    if req in ("owner", "coordinator") and verified == "pm":
        origin = handle or (f"dispatch:{dispatch_id}" if dispatch_id else "unverified")
        return ("pm", f"refusing --actor {req} from non-coordinator terminal ({origin})")
    return (verified, None)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify gate actor role from Orca terminal handle.")
    parser.add_argument("--actor", default="", help="Requested actor flag from caller")
    parser.add_argument("--state", default="", help="Override fleet-watch-elon.json path")
    args = parser.parse_args(argv)
    role, err = verify_actor(requested_actor=args.actor, state_path=args.state or None)
    if err:
        print(err, file=sys.stderr)
        return 1
    print(role)
    return 0


if __name__ == "__main__":
    sys.exit(main())
