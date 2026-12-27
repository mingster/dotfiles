#!/usr/bin/env python3
"""Shared deduplicated alerting, recovery notices and persistent heal-attempt ledger (#3081).

Reused by script/support-bot-health.sh, script/fleet-health-check.sh and script/fleet-health-heal.sh.
Stdlib only. Never prints raw stderr from child commands and redacts secret-like text.
"""
import argparse
import contextlib
import fcntl
import hashlib
import json
import os
import re
import shlex
import signal
import subprocess
import sys
import tempfile
from datetime import datetime

CALL_TIMEOUT = 20

SECRET_RE = re.compile(
    r"\b(?:gh[a-z]_|github_pat_|sk-|xox[a-z]-|AKIA|ya29\.|eyJ)[A-Za-z0-9._\-]+"
    r"|(?<=://)[^/\s@]+(?=@)"
    r"|(?i:\bbearer\s+\S+)"
    r"|(?i:\b[\w-]*(?:token|secret|password|passwd|api_?key)\b[\"']?\s*=\s*\S+)"
    r"|(?i:(?<![\w-])(?:[a-z0-9_]*_)?(?:token|secret|password|passwd|api_?key)\b[\"']?\s*:\s*\S+)"
)


def clean(text):
    """Sanitize report text: redact secrets, drop control chars, avoid dashes as punctuation."""
    text = SECRET_RE.sub("[redacted]", str(text))
    text = "".join(c if c.isprintable() else " " for c in text)
    return re.sub(r"\s*[\u2013\u2014]\s*|\s+--?\s+", ", ", text).strip()


def fingerprint(host, kind, target, code):
    """Stable 16-hex-char fingerprint for a fault."""
    raw = f"{host}:{kind}:{target}:{code}".encode("utf-8", errors="replace")
    return hashlib.sha256(raw).hexdigest()[:16]


def now_iso(epoch=None):
    ts = datetime.now().timestamp() if epoch is None else float(epoch)
    return datetime.fromtimestamp(ts).astimezone().isoformat(timespec="seconds")


def run_cmd(cmd, timeout=CALL_TIMEOUT, stdin_text=None, env=None, capture_stdout=True):
    """Run a command with timeout. Never returns stderr to callers to avoid secret leakage."""
    stdout_dest = subprocess.PIPE if capture_stdout else subprocess.DEVNULL
    try:
        proc = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE if stdin_text is not None else subprocess.DEVNULL,
            stdout=stdout_dest,
            stderr=subprocess.DEVNULL,
            text=True,
            errors="replace",
            env=env,
            start_new_session=True,
        )
    except OSError:
        return "", 127
    try:
        out, _ = proc.communicate(stdin_text, timeout=timeout)
        return (out or ""), proc.returncode
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        proc.communicate()
        return "", 124


def load_state(state_path, label="health-alert"):
    """Load persistent health state JSON; preserves extra keys such as ssh_strikes."""
    path = os.path.expanduser(state_path)
    if not os.path.isfile(path):
        return {"schema": 1, "active": {}, "heal_attempts": {}}
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, dict) and isinstance(data.get("active"), dict):
            if not isinstance(data.get("heal_attempts"), dict):
                data["heal_attempts"] = {}
            return data
    except (OSError, ValueError):
        pass
    print(f"{label}: state file unreadable, starting fresh: {path}", file=sys.stderr)
    return {"schema": 1, "active": {}, "heal_attempts": {}}


def save_state(state_path, state, prefix=".health-state."):
    """Atomically write health state JSON with 0700 parent directory."""
    path = os.path.expanduser(state_path)
    parent = os.path.dirname(path) or "."
    os.makedirs(parent, mode=0o700, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=parent, prefix=prefix)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(state, f, indent=2)
            f.write("\n")
        os.replace(tmp, path)
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def get_heal_attempt(heal_attempts, fp):
    """Return recorded heal attempt dict for fp, or None if not recorded."""
    if not fp or fp not in heal_attempts:
        return None
    entry = heal_attempts[fp]
    return entry if isinstance(entry, dict) else {}


@contextlib.contextmanager
def state_lock(state_path):
    """Hold an exclusive flock sidecar lock around state read-modify-write and heal claims."""
    path = os.path.expanduser(state_path)
    parent = os.path.dirname(path) or "."
    os.makedirs(parent, mode=0o700, exist_ok=True)
    lock_path = path + ".lock"
    fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield lock_path
    finally:
        try:
            fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)


def claim_heal_attempt(state_path, fp, entry, *, attempted_at=None, host=None, label="health-alert", prefix=".health-state."):
    """Atomically claim fp under state_lock before executing a heal.

    Returns (True, record) when this caller acquired the claim and wrote status='in_progress'.
    Returns (False, existing_record) when fp is already claimed or attempted.
    """
    if not fp:
        return True, None
    with state_lock(state_path):
        state = load_state(state_path, label=label)
        attempts = state.setdefault("heal_attempts", {})
        prev = get_heal_attempt(attempts, fp)
        if prev is not None:
            return False, prev
        claim_entry = dict(entry)
        claim_entry.setdefault("status", "in_progress")
        record_heal_attempt(attempts, fp, claim_entry, attempted_at=attempted_at, host=host)
        save_state(state_path, state, prefix=prefix)
        return True, attempts[fp]


def record_heal_attempt(heal_attempts, fp, entry, attempted_at=None, host=None):
    """Record one bounded heal attempt for fp."""
    if not fp:
        return
    record = {
        "kind": entry["kind"],
        "target": entry["target"],
        "code": entry["code"],
        "action": entry["action"],
        "status": entry["status"],
        "attempted_at": attempted_at or now_iso(),
        "detail": entry["detail"],
    }
    if host is not None:
        record["host"] = host
    heal_attempts[fp] = record


def prune_cleared_attempts(heal_attempts, active_fps, scope_filter=None):
    """Remove cleared fingerprints from heal_attempts.

    When scope_filter(entry) is supplied, only entries for which it returns True are eligible
    for pruning so partial-tier runs never wipe attempts belonging to unchecked tiers.
    Returns the list of removed fingerprints.
    """
    removed = []
    for fp in list(heal_attempts):
        if fp in active_fps:
            continue
        entry = heal_attempts[fp] if isinstance(heal_attempts[fp], dict) else {}
        if scope_filter is not None and not scope_filter(entry):
            continue
        del heal_attempts[fp]
        removed.append(fp)
    return removed


def apply_heal_attempt_cap(faults, heal_attempts):
    """Downgrade any fault already present in heal_attempts to escalate."""
    for f in faults:
        fp = f.get("fingerprint")
        prev = get_heal_attempt(heal_attempts, fp)
        if prev is not None:
            when = prev.get("attempted_at") or "earlier run"
            meta = f.get("_meta") or {}
            f["heal_class"] = "escalate"
            f["_meta"] = {**meta, "skip_reason": f"heal already attempted once at {when}; escalate"}


def resolve_alert_cmd(alert_cfg, env_override=""):
    """Resolve direct push alert command list from env override or config dict."""
    if env_override:
        return shlex.split(env_override)
    cmd = (alert_cfg or {}).get("command")
    if isinstance(cmd, str) and cmd.strip():
        return [os.path.expanduser(p) for p in shlex.split(cmd)]
    if isinstance(cmd, list) and cmd and all(isinstance(x, str) and x for x in cmd):
        return [os.path.expanduser(cmd[0])] + cmd[1:]
    return None


def send_command_alert(cmd, payload, env_prefix="SUPPORT_BOT_HEALTH", env=None, timeout=CALL_TIMEOUT):
    """Invoke alert command with JSON payload on stdin and standard summary env vars."""
    base_env = os.environ if env is None else env
    child_env = {
        **base_env,
        f"{env_prefix}_EVENT": payload["event"],
        f"{env_prefix}_FINGERPRINT": payload["fingerprint"],
        f"{env_prefix}_LEVEL": payload["level"],
        f"{env_prefix}_SUMMARY": payload["text"],
    }
    _, rc = run_cmd(cmd, timeout=timeout, stdin_text=json.dumps(payload) + "\n", env=child_env, capture_stdout=False)
    return rc == 0


def gh_find_issue(repo, fp, gh_bin="gh", marker_prefix="support-bot-health-fp", timeout=CALL_TIMEOUT):
    out, rc = run_cmd(
        [gh_bin, "issue", "list", "--repo", repo, "--state", "open", "--search", f"{fp} in:body", "--json", "number,body", "--limit", "10"],
        timeout=timeout,
    )
    if rc != 0:
        return None
    try:
        rows = json.loads(out)
    except ValueError:
        return None
    if not isinstance(rows, list):
        return None
    marker = f"{marker_prefix}:{fp}"
    for r in rows:
        if isinstance(r, dict) and marker in str(r.get("body") or "") and isinstance(r.get("number"), int):
            return r["number"]
    return None


def gh_open_issue(repo, labels, prefix, payload, gh_bin="gh", marker_prefix="support-bot-health-fp", label="health-alert", timeout=CALL_TIMEOUT):
    fp = payload["fingerprint"]
    existing = gh_find_issue(repo, fp, gh_bin=gh_bin, marker_prefix=marker_prefix, timeout=timeout)
    if existing is not None:
        return existing
    title = f"{prefix} {payload['level']} {payload['host']} {payload['kind']}/{payload['target']}: {payload['code']}"
    body = (
        f"Host: {payload['host']}\n"
        f"Level: {payload['level']}\n"
        f"Check: {payload['kind']}/{payload['target']}\n"
        f"Fault: {payload['code']}\n"
        f"Action: {payload['heal_class']}\n"
        f"Detail: {payload['detail']}\n"
        f"First seen: {payload['timestamp']}\n\n"
        f"{marker_prefix}:{fp}\n"
    )
    cmd = [gh_bin, "issue", "create", "--repo", repo, "--title", title, "--body", body]
    for lbl in labels:
        cmd += ["--label", lbl]
    out, rc = run_cmd(cmd, timeout=timeout)
    if rc != 0:
        return None
    m = re.search(r"/issues/(\d+)\b", out)
    if not m:
        print(f"{label}: gh issue create returned no parseable issue number for fp {fp}", file=sys.stderr)
        return None
    return int(m.group(1))


def gh_close_issue(repo, issue_num, payload, gh_bin="gh", label="health-alert", timeout=CALL_TIMEOUT):
    if not isinstance(issue_num, int) or issue_num <= 0:
        return False
    _, rc = run_cmd([gh_bin, "issue", "close", str(issue_num), "--repo", repo, "--comment", payload["text"]], timeout=timeout, capture_stdout=False)
    if rc != 0:
        print(f"{label}: gh issue close failed for issue #{issue_num} (exit {rc})", file=sys.stderr)
        return False
    return True


def process_alerts(
    host,
    faults,
    state,
    alert_cfg,
    *,
    alert_cmd_env="",
    gh_bin="gh",
    env_prefix="SUPPORT_BOT_HEALTH",
    marker_prefix="support-bot-health-fp",
    default_labels=None,
    default_prefix="[support-bot-health]",
    label="support-bot-health",
    timestamp=None,
    env=None,
    scope_filter=None,
    warn_no_channel=True,
    timeout=CALL_TIMEOUT,
):
    """Deduplicated direct push, optional GitHub issue open/close, and recovery alerts.

    Updates state["active"] in place and returns (alerts_sent, recoveries_sent).
    When scope_filter(prev_entry) is provided, inactive faults outside scope are kept untouched.
    """
    active = state.get("active", {})
    alert_cfg = alert_cfg if isinstance(alert_cfg, dict) else {}
    alert_cmd = resolve_alert_cmd(alert_cfg, env_override=alert_cmd_env)
    gh_repo = alert_cfg.get("github_repo") or ""
    gh_labels = alert_cfg.get("github_labels") or (default_labels if default_labels is not None else ["P1", "support-bot-health"])
    prefix = alert_cfg.get("issue_title_prefix") or default_prefix
    ts = timestamp or now_iso()

    if warn_no_channel and not alert_cmd and not gh_repo:
        print(f"{label}: no alert channel configured", file=sys.stderr)

    current = {f["fingerprint"]: f for f in faults}
    new_active = {}
    alerts_sent = 0
    recoveries_sent = 0

    for fp, f in current.items():
        f_host = f.get("host") or host
        prev = active.get(fp) if isinstance(active.get(fp), dict) else {}
        prev_push = bool(prev.get("push_alerted", prev.get("alerted") if alert_cmd else False))
        prev_issue = prev.get("github_issue")
        issue_num = prev_issue if isinstance(prev_issue, int) and prev_issue > 0 else None

        push_needed = bool(alert_cmd and not prev_push)
        issue_needed = bool(gh_repo and issue_num is None)

        text = clean(f"[{f['level']}] {f_host} {f['kind']}/{f['target']}: {f['detail']} (action: {f['heal_class']}, fp: {fp})")
        payload = {
            "event": "alert",
            "schema": 1,
            "host": f_host,
            "level": f["level"],
            "fingerprint": fp,
            "kind": f["kind"],
            "target": f["target"],
            "code": f["code"],
            "heal_class": f["heal_class"],
            "detail": f["detail"],
            "text": text,
            "timestamp": ts,
        }
        push_alerted = prev_push
        sent_now = False
        if push_needed:
            if send_command_alert(alert_cmd, payload, env_prefix=env_prefix, env=env, timeout=timeout):
                push_alerted = True
                sent_now = True
            else:
                print(f"{label}: alert command failed for fp {fp}", file=sys.stderr)
        if issue_needed:
            opened = gh_open_issue(gh_repo, gh_labels, prefix, payload, gh_bin=gh_bin, marker_prefix=marker_prefix, label=label, timeout=timeout)
            if isinstance(opened, int) and opened > 0:
                issue_num = opened
                sent_now = True
            else:
                print(f"{label}: gh issue create failed for fp {fp}", file=sys.stderr)

        if sent_now:
            alerts_sent += 1
        fully_alerted = bool(alert_cmd or gh_repo) and (not alert_cmd or push_alerted) and (not gh_repo or issue_num is not None)
        new_active[fp] = {
            "fingerprint": fp,
            "host": f_host,
            "kind": f["kind"],
            "target": f["target"],
            "code": f["code"],
            "level": f["level"],
            "heal_class": f["heal_class"],
            "detail": f["detail"],
            "first_seen": prev.get("first_seen", ts),
            "last_seen": ts,
            "alerted": fully_alerted,
            "push_alerted": push_alerted,
            "github_issue": issue_num,
        }

    for fp, prev in active.items():
        if fp in current:
            continue
        if not isinstance(prev, dict):
            continue
        if scope_filter is not None and not scope_filter(prev):
            new_active[fp] = dict(prev)
            continue
        prev_host = prev.get("host") or host
        prev_push_alerted = bool(prev.get("push_alerted", prev.get("alerted") if alert_cmd else False))
        prev_issue = prev.get("github_issue")
        issue_num = prev_issue if isinstance(prev_issue, int) and prev_issue > 0 else None
        push_recovered = bool(prev.get("push_recovered", False))

        push_recovery_needed = bool(alert_cmd and prev_push_alerted and not push_recovered)
        issue_recovery_needed = bool(gh_repo and issue_num is not None)

        if not push_recovery_needed and not issue_recovery_needed:
            continue

        text = clean(f"[RECOVERED] {prev_host} {prev.get('kind', 'check')}/{prev.get('target', 'unknown')}: {prev.get('code', 'fault')} cleared (fp: {fp})")
        payload = {
            "event": "recovery",
            "schema": 1,
            "host": prev_host,
            "level": "ok",
            "fingerprint": fp,
            "kind": prev.get("kind", ""),
            "target": prev.get("target", ""),
            "code": prev.get("code", ""),
            "heal_class": "none",
            "detail": text,
            "text": text,
            "timestamp": ts,
        }
        sent_now = False
        if push_recovery_needed:
            if send_command_alert(alert_cmd, payload, env_prefix=env_prefix, env=env, timeout=timeout):
                push_recovered = True
                sent_now = True
            else:
                print(f"{label}: recovery alert command failed for fp {fp}", file=sys.stderr)
        if issue_recovery_needed:
            if gh_close_issue(gh_repo, issue_num, payload, gh_bin=gh_bin, label=label, timeout=timeout):
                issue_num = None
                sent_now = True

        if sent_now:
            recoveries_sent += 1
        still_pending = (alert_cmd and prev_push_alerted and not push_recovered) or (gh_repo and issue_num is not None)
        if still_pending:
            entry = dict(prev)
            entry["push_recovered"] = push_recovered
            entry["github_issue"] = issue_num
            entry["recovering"] = True
            new_active[fp] = entry

    state["active"] = new_active
    return alerts_sent, recoveries_sent


def _cli(argv=None):
    parser = argparse.ArgumentParser(prog="health-alert.py", description="Shared health alert and heal-attempt ledger CLI")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_fp = sub.add_parser("fingerprint")
    p_fp.add_argument("host")
    p_fp.add_argument("kind")
    p_fp.add_argument("target")
    p_fp.add_argument("code")

    p_chk = sub.add_parser("check-attempt")
    p_chk.add_argument("--state", required=True)
    p_chk.add_argument("--fp", required=True)

    p_clm = sub.add_parser("claim-attempt")
    p_clm.add_argument("--state", required=True)
    p_clm.add_argument("--fp", required=True)
    p_clm.add_argument("--kind", required=True)
    p_clm.add_argument("--target", required=True)
    p_clm.add_argument("--code", required=True)
    p_clm.add_argument("--action", required=True)
    p_clm.add_argument("--detail", required=True)
    p_clm.add_argument("--host", default=None)
    p_clm.add_argument("--now", default=None)

    p_rec = sub.add_parser("record-attempt")
    p_rec.add_argument("--state", required=True)
    p_rec.add_argument("--fp", required=True)
    p_rec.add_argument("--kind", required=True)
    p_rec.add_argument("--target", required=True)
    p_rec.add_argument("--code", required=True)
    p_rec.add_argument("--action", required=True)
    p_rec.add_argument("--status", required=True)
    p_rec.add_argument("--detail", required=True)
    p_rec.add_argument("--host", default=None)
    p_rec.add_argument("--now", default=None)

    p_clr = sub.add_parser("clear-attempts")
    p_clr.add_argument("--state", required=True)
    p_clr.add_argument("--fp", action="append", required=True)

    args = parser.parse_args(argv)
    if args.cmd == "fingerprint":
        print(fingerprint(args.host, args.kind, args.target, args.code))
        return 0
    if args.cmd == "check-attempt":
        with state_lock(args.state):
            state = load_state(args.state)
            prev = get_heal_attempt(state.get("heal_attempts", {}), args.fp)
        if prev is not None:
            print(prev.get("attempted_at") or "earlier run")
            return 1
        return 0
    if args.cmd == "claim-attempt":
        ts = now_iso(float(args.now)) if args.now else now_iso()
        entry = {
            "kind": clean(args.kind),
            "target": clean(args.target),
            "code": clean(args.code),
            "action": clean(args.action),
            "status": "in_progress",
            "detail": clean(args.detail),
        }
        try:
            claimed, rec = claim_heal_attempt(args.state, args.fp, entry, attempted_at=ts, host=args.host)
        except OSError as exc:
            print(f"health-alert: cannot lock/write state {args.state}: {exc.strerror}", file=sys.stderr)
            return 2
        if not claimed:
            print(rec.get("attempted_at") or "earlier run")
            return 1
        return 0
    if args.cmd == "record-attempt":
        ts = now_iso(float(args.now)) if args.now else now_iso()
        entry = {
            "kind": clean(args.kind),
            "target": clean(args.target),
            "code": clean(args.code),
            "action": clean(args.action),
            "status": clean(args.status),
            "detail": clean(args.detail),
        }
        try:
            with state_lock(args.state):
                state = load_state(args.state)
                record_heal_attempt(state.setdefault("heal_attempts", {}), args.fp, entry, attempted_at=ts, host=args.host)
                save_state(args.state, state)
        except OSError as exc:
            print(f"health-alert: cannot lock/write state {args.state}: {exc.strerror}", file=sys.stderr)
            return 2
        return 0
    if args.cmd == "clear-attempts":
        try:
            with state_lock(args.state):
                state = load_state(args.state)
                attempts = state.setdefault("heal_attempts", {})
                removed = []
                for fp in args.fp:
                    if fp in attempts:
                        del attempts[fp]
                        removed.append(fp)
                if removed:
                    save_state(args.state, state)
        except OSError as exc:
            print(f"health-alert: cannot lock/write state {args.state}: {exc.strerror}", file=sys.stderr)
            return 2
        for fp in removed:
            print(fp)
        return 0
    return 2


if __name__ == "__main__":
    sys.exit(_cli())
