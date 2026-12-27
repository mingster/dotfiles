#!/usr/bin/env bash
# Deterministic, zero-LLM health check, bounded auto-heal and direct owner alerting
# for support-bot LaunchAgents (#3071).
#
# Usage: support-bot-health.sh [--config <path>] [--state <path>] [--host <host>]
#          [--auto-heal] [--alert] [--check-ai-quota] [--json | --check] [--if-configured]
#   --config <path>   Host-local config JSON (default ~/.config/agent-team/support-bot-health.json)
#   --state <path>    Alert dedupe state JSON (default ${XDG_STATE_HOME:-~/.local/state}/agent-team/support-bot-health-state.json)
#   --host <host>     Run this check on a remote host via ssh stdin
#   --auto-heal       Attempt at most one bounded recovery per recoverable fault, then re-check
#   --alert           Send one deduped direct alert per new P0/P1 fault and one recovery notice when cleared
#   --check-ai-quota  Include the zero-LLM AI provider quota check (usage-gate.py show --json)
#   --json            Print report as JSON
#   --check           Print only P0/P1 faults (silent when healthy)
#   --if-configured   Exit 0 silently when the config file is absent
#   -h, --help        Show this help
# Exit 0 healthy (or skipped by --if-configured), 1 at least one P0/P1 fault remains, 2 usage or config error.
#
# Env / test seams:
#   SUPPORT_BOT_HEALTH_CONFIG       Default config path
#   SUPPORT_BOT_HEALTH_STATE        Default state path
#   SUPPORT_BOT_HEALTH_USAGE_GATE   usage-gate.py path override
#   USAGE_GATE_RUNTIME_PAUSES       Host-local runtime pause file override
#   SUPPORT_BOT_HEALTH_LAUNCHCTL    launchctl binary (default launchctl)
#   SUPPORT_BOT_HEALTH_ORCA         orca binary (default orca)
#   SUPPORT_BOT_HEALTH_SECURITY     security binary (default security)
#   SUPPORT_BOT_HEALTH_GH           gh binary (default gh)
#   SUPPORT_BOT_HEALTH_SSH          ssh binary for --host (default ssh)
#   SUPPORT_BOT_HEALTH_ALERT_CMD    Direct push command override
#   SUPPORT_BOT_HEALTH_OS           OS name override (default uname -s)
#   SUPPORT_BOT_HEALTH_UID          UID override (default id -u)
#   SUPPORT_BOT_HEALTH_HOST         Host name override (default hostname -s)
#   SUPPORT_BOT_HEALTH_NOW          Unix timestamp override for deterministic staleness checks
#
# Security: never calls `security` with -w/-g, never prints raw log lines, and redacts secret-like text.
set -uo pipefail

usage() { sed -n '/^# Usage:/,/^# Exit /s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; }
die() { echo "support-bot-health: $*" >&2; exit 2; }

config_path="${SUPPORT_BOT_HEALTH_CONFIG:-$HOME/.config/agent-team/support-bot-health.json}"
state_path="${SUPPORT_BOT_HEALTH_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team/support-bot-health-state.json}"
remote_host=""
auto_heal=0
do_alert=0
check_ai_quota=0
view="summary"
if_configured=0

while [ $# -gt 0 ]; do
  case "$1" in
    --config)
      [ -n "${2:-}" ] || die "--config needs a path"
      config_path=$2; shift 2 ;;
    --state)
      [ -n "${2:-}" ] || die "--state needs a path"
      state_path=$2; shift 2 ;;
    --host)
      [ -n "${2:-}" ] || die "--host needs a host name"
      remote_host=$2; shift 2 ;;
    --auto-heal) auto_heal=1; shift ;;
    --alert) do_alert=1; shift ;;
    --check-ai-quota) check_ai_quota=1; shift ;;
    --json | --check)
      [ "$view" = summary ] || die "use only one of --json and --check"
      view=${1#--}; shift ;;
    --if-configured) if_configured=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) echo "support-bot-health: unknown argument" >&2; usage >&2; exit 2 ;;
  esac
done

script_dir=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
default_usage_gate="${SUPPORT_BOT_HEALTH_USAGE_GATE:-}"
if [ -z "$default_usage_gate" ]; then
  if [ -n "$script_dir" ] && [ -f "$script_dir/usage-gate.py" ]; then
    default_usage_gate="$script_dir/usage-gate.py"
  else
    default_usage_gate="${FLEET_HEALTH_DOTFILES:-$HOME/dotfiles}/script/usage-gate.py"
  fi
fi

if [ -n "$remote_host" ]; then
  local_host="${SUPPORT_BOT_HEALTH_HOST:-$(hostname -s 2>/dev/null || echo localhost)}"
  if [ "$remote_host" != "$local_host" ]; then
    case "$remote_host" in
      -*) die "invalid host name" ;;
    esac
    ssh_cmd="${SUPPORT_BOT_HEALTH_SSH:-ssh}"
    remote_args=()
    [ "$auto_heal" = 0 ] || remote_args+=(--auto-heal)
    [ "$do_alert" = 0 ] || remote_args+=(--alert)
    [ "$check_ai_quota" = 0 ] || remote_args+=(--check-ai-quota)
    [ "$view" = summary ] || remote_args+=("--$view")
    [ "$if_configured" = 0 ] || remote_args+=(--if-configured)
    [ "$config_path" = "$HOME/.config/agent-team/support-bot-health.json" ] || remote_args+=(--config "$config_path")
    [ "$state_path" = "${XDG_STATE_HOME:-$HOME/.local/state}/agent-team/support-bot-health-state.json" ] || remote_args+=(--state "$state_path")
    quoted_cmd="bash -s --"
    for arg in "${remote_args[@]}"; do
      quoted_cmd="$quoted_cmd $(printf '%q' "$arg")"
    done
    exec "$ssh_cmd" -o BatchMode=yes -o ConnectTimeout=8 "$remote_host" "$quoted_cmd" < "${BASH_SOURCE[0]}"
  fi
fi

command -v python3 >/dev/null 2>&1 || die "python3 is required"

health_alert_lib=""
if [ -n "$script_dir" ] && [ -f "$script_dir/lib/health-alert.py" ]; then
  health_alert_lib="$script_dir/lib/health-alert.py"
elif [ -f "${SUPPORT_BOT_HEALTH_DOTFILES:-$HOME/dotfiles}/script/lib/health-alert.py" ]; then
  health_alert_lib="${SUPPORT_BOT_HEALTH_DOTFILES:-$HOME/dotfiles}/script/lib/health-alert.py"
fi
[ -n "$health_alert_lib" ] || die "missing script/lib/health-alert.py"

python3 - "$config_path" "$state_path" "$auto_heal" "$do_alert" "$view" "$if_configured" "$check_ai_quota" "$default_usage_gate" "$health_alert_lib" <<'PY'
import fcntl
import hashlib
import importlib.util
import json
import math
import os
import plistlib
import re
import socket
import sys
import tempfile
from collections import deque
from datetime import datetime

CONFIG_PATH = os.path.expanduser(sys.argv[1])
STATE_PATH = os.path.expanduser(sys.argv[2])
AUTO_HEAL = sys.argv[3] == "1"
DO_ALERT = sys.argv[4] == "1"
VIEW = sys.argv[5]
IF_CONFIGURED = sys.argv[6] == "1"
CHECK_AI_QUOTA = sys.argv[7] == "1"
DEFAULT_USAGE_GATE = sys.argv[8]
HEALTH_ALERT_LIB = sys.argv[9]

_spec = importlib.util.spec_from_file_location("health_alert", HEALTH_ALERT_LIB)
ha = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ha)

ENV = os.environ
LAUNCHCTL = ENV.get("SUPPORT_BOT_HEALTH_LAUNCHCTL") or "launchctl"
ORCA = ENV.get("SUPPORT_BOT_HEALTH_ORCA") or "orca"
SECURITY = ENV.get("SUPPORT_BOT_HEALTH_SECURITY") or "security"
GH = ENV.get("SUPPORT_BOT_HEALTH_GH") or "gh"
ALERT_CMD_ENV = ENV.get("SUPPORT_BOT_HEALTH_ALERT_CMD") or ""
OS_NAME = ENV.get("SUPPORT_BOT_HEALTH_OS") or ""
HOST = ENV.get("SUPPORT_BOT_HEALTH_HOST") or socket.gethostname().split(".")[0]
CALL_TIMEOUT = 20

DEFAULT_FATAL_PATTERNS = [
    "pass failed",
    "no_sender_terminal",
    "password authentication failed",
    "returned error: 401",
    "alert mail failed",
    "operator_not_configured",
    "Send authorization required",
]

clean = ha.clean
run_cmd = ha.run_cmd
fingerprint = ha.fingerprint


def die(msg):
    print(f"support-bot-health: {clean(msg)}", file=sys.stderr)
    sys.exit(2)


def expand(path):
    return os.path.expanduser(path) if isinstance(path, str) else ""


def get_os():
    if OS_NAME:
        return OS_NAME
    try:
        return os.uname().sysname
    except AttributeError:
        return ""


def get_uid():
    raw = ENV.get("SUPPORT_BOT_HEALTH_UID")
    if raw and raw.isdigit():
        return raw
    return str(os.getuid())


def now_epoch():
    raw = ENV.get("SUPPORT_BOT_HEALTH_NOW")
    if raw:
        try:
            return float(raw)
        except ValueError:
            die("SUPPORT_BOT_HEALTH_NOW must be a unix timestamp")
    return datetime.now().timestamp()


def now_iso():
    return ha.now_iso(now_epoch())


def load_config():
    if not os.path.isfile(CONFIG_PATH):
        if CHECK_AI_QUOTA:
            return {"schema": 1, "ai_quota": {"enabled": True}}
        if IF_CONFIGURED:
            if VIEW == "json":
                report = {
                    "schema": 1,
                    "generated_at": now_iso(),
                    "host": HOST,
                    "status": "skipped",
                    "checks": [],
                    "faults": [],
                    "heals": [],
                    "alerts_sent": 0,
                    "recoveries_sent": 0,
                }
                print(json.dumps(report, indent=2))
            sys.exit(0)
        die(f"config file not found: {CONFIG_PATH}")
    try:
        with open(CONFIG_PATH, encoding="utf-8") as f:
            cfg = json.load(f)
    except (OSError, ValueError):
        die(f"cannot read config as JSON: {CONFIG_PATH}")
    if not isinstance(cfg, dict):
        die("config must be a JSON object")
    for key in ("launchagents", "logs", "terminals", "keychain", "soul_files"):
        val = cfg.get(key, [])
        if not isinstance(val, list):
            die(f"config field {key} must be a list")
    alert = cfg.get("alert", {})
    if not isinstance(alert, dict):
        die("config field alert must be an object")
    if "ai_quota" in cfg and not isinstance(cfg["ai_quota"], dict):
        die("config field ai_quota must be an object")
    return cfg


def field_value(text, key):
    pat = re.compile(rf"^\s*{re.escape(key)}\s*=\s*(.+?)\s*$", re.MULTILINE)
    m = pat.search(text or "")
    return m.group(1) if m else ""


def parse_launchctl_list(text):
    jobs = {}
    for line in (text or "").splitlines():
        parts = line.split(None, 2)
        if len(parts) < 3 or parts[0] == "PID":
            continue
        jobs[parts[2]] = (parts[0], parts[1])
    return jobs


def list_orca_terminals():
    out, rc = run_cmd([ORCA, "terminal", "list", "--limit", "500", "--json"])
    if rc != 0:
        return None
    try:
        data = json.loads(out)
    except ValueError:
        return None
    if not isinstance(data, dict) or data.get("ok") is not True:
        return None
    result = data.get("result")
    if not isinstance(result, dict):
        return None
    rows = result.get("terminals")
    if not isinstance(rows, list):
        return None
    return [r for r in rows if isinstance(r, dict) and r.get("connected") is not False]


def terminal_matches(row, name, title=None):
    want = {v for v in (name, title) if v}
    if not want:
        return False
    for key in ("title", "customTitle", "name", "handle", "id", "terminalId"):
        val = row.get(key)
        if isinstance(val, str) and val in want:
            return True
    return False


def make_result(kind, target, level, code, detail, heal_class="none", meta=None):
    item = {
        "kind": kind,
        "target": clean(target),
        "level": level,
        "code": clean(code),
        "heal_class": heal_class,
        "detail": clean(detail),
    }
    if level in ("P0", "P1"):
        item["fingerprint"] = fingerprint(HOST, kind, target, code)
    if meta:
        item["_meta"] = meta
    return item


def plist_is_periodic(plist_path):
    """Return True when plist exists and defines StartInterval (>0) or non-empty StartCalendarInterval."""
    if not plist_path or not os.path.isfile(plist_path):
        return False
    try:
        with open(plist_path, "rb") as f:
            data = f.read()
        if not data.startswith(b"bplist"):
            data = re.sub(rb"<!--.*?-->", b"", data, flags=re.S)
        doc = plistlib.loads(data)
    except Exception:
        return False
    if not isinstance(doc, dict):
        return False
    si = doc.get("StartInterval")
    sci = doc.get("StartCalendarInterval")
    has_interval = isinstance(si, (int, float)) and not isinstance(si, bool) and si > 0
    has_calendar = (isinstance(sci, dict) and bool(sci)) or (isinstance(sci, list) and bool(sci))
    return has_interval or has_calendar


def check_launchagents(cfg, uid, os_name):
    items = cfg.get("launchagents") or []
    if not items:
        return [], {}
    if os_name != "Darwin" and "SUPPORT_BOT_HEALTH_LAUNCHCTL" not in ENV:
        return [make_result("launchagent", entry.get("label", "unknown"), "skip", "not_darwin", "skipped on non-macOS host") for entry in items if isinstance(entry, dict)], {}

    list_out, list_rc = run_cmd([LAUNCHCTL, "list"])
    jobs = parse_launchctl_list(list_out) if list_rc == 0 else None
    results = []
    states = {}
    for entry in items:
        if not isinstance(entry, dict) or not entry.get("label"):
            die("each launchagents entry must have a non-empty label")
        label = entry["label"]
        domain = entry.get("domain") or f"gui/{uid}"
        plist = expand(entry.get("plist") or f"~/Library/LaunchAgents/{label}.plist")
        if "require_running" in entry:
            require_running = entry["require_running"]
            if not isinstance(require_running, bool):
                die(f"require_running for {label} must be a boolean")
        else:
            require_running = not plist_is_periodic(plist)

        print_out, print_rc = run_cmd([LAUNCHCTL, "print", f"{domain}/{label}"])
        effective_domain = domain
        if (print_rc != 0 or not print_out.strip()) and not entry.get("domain"):
            alt_out, alt_rc = run_cmd([LAUNCHCTL, "print", f"user/{uid}/{label}"])
            if alt_rc == 0 and alt_out.strip():
                print_out, print_rc = alt_out, alt_rc
                effective_domain = f"user/{uid}"

        in_list = jobs is not None and label in jobs
        loaded = (print_rc == 0 and bool(print_out.strip())) or in_list

        if not loaded:
            if jobs is None and print_rc == 127:
                results.append(make_result("launchagent", label, "P1", "launchctl_unavailable", f"{label}: launchctl command unavailable", "escalate"))
            else:
                results.append(
                    make_result(
                        "launchagent",
                        label,
                        "P1",
                        "unloaded",
                        f"{label}: required LaunchAgent is not loaded",
                        "bootstrap",
                        {"domain": effective_domain, "plist": plist, "label": label},
                    )
                )
            continue

        state = field_value(print_out, "state")
        runs_raw = field_value(print_out, "runs")
        exit_raw = field_value(print_out, "last exit code").split(":", 1)[0].strip()
        props = field_value(print_out, "properties").replace("|", " ")
        runs = int(runs_raw) if runs_raw.isdigit() else 0
        exit_code = int(exit_raw) if exit_raw.isdigit() else -1

        if not state and in_list:
            pid_str, status_str = jobs[label]
            state = "running" if pid_str.isdigit() and int(pid_str) > 0 else "not running"
            if exit_code == -1 and status_str.isdigit():
                exit_code = int(status_str)
        states[label] = state

        crash_reason = ""
        if state == "spawn scheduled":
            crash_reason = "state spawn scheduled"
        elif exit_code > 0 and runs >= 20:
            crash_reason = f"exit {exit_code} after {runs} runs"
        elif " keepalive " in f" {props} " and state != "running" and runs >= 2:
            crash_reason = f"KeepAlive exited after {runs} runs"

        if crash_reason:
            results.append(
                make_result(
                    "launchagent",
                    label,
                    "P1",
                    "crash_loop",
                    f"{label}: crash loop, {crash_reason}",
                    "escalate",
                )
            )
        elif require_running and state != "running":
            results.append(
                make_result(
                    "launchagent",
                    label,
                    "P1",
                    "not_running",
                    f"{label}: loaded but not running (state {state or 'unknown'})",
                    "kickstart",
                    {"domain": effective_domain, "label": label},
                )
            )
        elif not require_running and state != "running" and exit_code > 0:
            results.append(
                make_result(
                    "launchagent",
                    label,
                    "P1",
                    "exit_nonzero",
                    f"{label}: exited with code {exit_code}",
                    "kickstart",
                    {"domain": effective_domain, "label": label},
                )
            )
        else:
            results.append(make_result("launchagent", label, "ok", "ok", f"{label}: loaded and {state or 'ok'}"))
    return results, states


MAX_TAIL_BYTES = 256 * 1024

NEGATIVE_RECOVERY_RE = re.compile(
    r"\b(?:"
    r"not|no|never|none|fail(?:ed|ing|ure)?|err(?:or)?|denied|unauthoriz(?:ed|ation)"
    r"|forbidden|missing|unconfigured|refused|timeout|timed\s+out|exception|traceback"
    r"|invalid|expired|locked|false|retry(?:ing)?|skip(?:ped)?|warn(?:ing)?|abort(?:ed)?"
    r"|reject(?:ed)?|blocked|unable|cannot|can't|couldn't|401|403|429|5\d\d"
    r")\b",
    re.I,
)

EXCLUDED_RECOVERY_RE = re.compile(
    r"\b(?:alert\s+mail|heartbeat|db\s+connected)\b",
    re.I,
)

RECOVERY_LINE_RE = re.compile(
    r"(?:"
    r"\b(?:poll|sync|check|relay|watch|pass)\s+(?:ok|succeeded|completed|healthy)\b"
    r"|\bhealthy\s+(?:poll|sync|check|relay|pass)\s+ok\b"
    r"|\b(?:reply|message|email|mail|draft|ticket|response)\s+(?:sent|delivered|dispatched)\b"
    r"|\b(?:auth(?:entication)?|login|token|credentials?)\s+(?:ok|succeeded|valid|verified|refreshed|restored)\b"
    r"|\bsend\s+authoriz(?:ed|ation\s+(?:ok|succeeded|granted|verified))\b"
    r"|\boperator\s+configured\b"
    r"|\bsender\s+terminal\s+(?:ready|connected|restored|verified)\b"
    r")",
    re.I,
)


def is_recovery_line(line, fatal_patterns_low):
    """Return True only for a genuine, non-negated, non-excluded post-error recovery line."""
    low = line.lower()
    if any(p in low for p in fatal_patterns_low):
        return False
    if EXCLUDED_RECOVERY_RE.search(line):
        return False
    if NEGATIVE_RECOVERY_RE.search(line):
        return False
    return bool(RECOVERY_LINE_RE.search(line))


def read_tail_with_offsets(path, count, file_size, start_offset=0):
    """Read up to count tail lines from start_offset (bounded to 256 KiB from EOF).

    Returns (entries, last_newline_offset) where each entry is (end_offset_or_None, text).
    Partial trailing lines without newline have end_offset=None so saved cursors snap to '\\n'.
    """
    read_from = max(0, start_offset)
    if read_from == 0 and file_size > MAX_TAIL_BYTES:
        read_from = file_size - MAX_TAIL_BYTES
    with open(path, "rb") as f:
        f.seek(read_from)
        data = f.read()
    if read_from > 0 and read_from > start_offset:
        nl = data.find(b"\n")
        if nl >= 0:
            read_from += nl + 1
            data = data[nl + 1:]
        else:
            return [], read_from
    pos = read_from
    last_nl = read_from
    entries = deque(maxlen=count)
    for raw in data.splitlines(keepends=True):
        has_nl = raw.endswith(b"\n")
        end_pos = pos + len(raw)
        text = raw.decode("utf-8", errors="replace")
        if has_nl:
            last_nl = end_pos
            entries.append((end_pos, text))
        else:
            entries.append((None, text))
        pos = end_pos
    return list(entries), last_nl


def live_terminal_info(term_rows, term_name, term_title, la_states, launchagent):
    """Return live terminal presence, handle, and LaunchAgent running status."""
    if not term_name or term_rows is None:
        return {"known": False, "present": False, "handle": None, "la_ok": False}
    matches = [r for r in term_rows if terminal_matches(r, term_name, term_title)]
    present = bool(matches)
    handle = None
    if matches:
        row = matches[0]
        for key in ("handle", "id", "terminalId"):
            val = row.get(key)
            if isinstance(val, str) and val:
                handle = val
                break
    la_ok = (not launchagent) or (la_states.get(launchagent) == "running")
    return {"known": True, "present": present, "handle": handle, "la_ok": la_ok}


def no_sender_transition_cleared(prev_pending, info, err_end, rotated_or_reset):
    """Return True when prior absent/old-handle evidence cleared with no newer error and running relay."""
    if not isinstance(prev_pending, dict) or rotated_or_reset:
        return False
    if not info["known"] or not info["present"] or not info["la_ok"]:
        return False
    if err_end is None:
        return False
    prev_err_end = prev_pending.get("err_offset")
    if not isinstance(prev_err_end, int) or isinstance(prev_err_end, bool):
        return False
    if err_end > prev_err_end:
        return False
    was_absent = bool(prev_pending.get("was_absent"))
    old_handle = prev_pending.get("old_handle")
    handle_changed = bool(old_handle and info["handle"] and info["handle"] != old_handle)
    return was_absent or handle_changed


def next_pending_terminal(prev_pending, info, err_end, st, path, rotated_or_reset):
    """Preserve prior absent/old-handle evidence across non-clearing runs until actually cleared."""
    prev_valid = (
        isinstance(prev_pending, dict)
        and not rotated_or_reset
        and prev_pending.get("inode") == st.st_ino
        and prev_pending.get("path") == path
        and (
            not isinstance(prev_pending.get("err_offset"), int)
            or st.st_size >= prev_pending["err_offset"]
        )
    )
    was_absent = bool(prev_valid and prev_pending.get("was_absent"))
    old_handle = prev_pending.get("old_handle") if prev_valid else None
    if info["known"] and not info["present"]:
        was_absent = True
    elif not was_absent and not old_handle and info["known"] and info["present"] and info["handle"]:
        old_handle = info["handle"]
    return {
        "was_absent": was_absent,
        "old_handle": old_handle,
        "err_offset": err_end,
        "inode": st.st_ino,
        "path": path,
    }


def read_tail(path, count, start_offset=0):
    if start_offset <= 0:
        with open(path, encoding="utf-8", errors="replace") as f:
            return list(deque(f, maxlen=count))
    with open(path, "rb") as f:
        f.seek(start_offset)
        return list(deque((line.decode("utf-8", errors="replace") for line in f), maxlen=count))


def effective_log_offset(name, path, st, log_offsets):
    """Return (start_offset, skip_scan, rotated_or_reset) from saved per-log state."""
    if not isinstance(log_offsets, dict):
        return 0, False, False
    saved = log_offsets.get(name)
    if not isinstance(saved, dict):
        return 0, False, False
    saved_path = saved.get("path")
    if isinstance(saved_path, str) and saved_path and os.path.realpath(saved_path) != os.path.realpath(path):
        return 0, False, True
    raw_off = saved.get("offset")
    if isinstance(raw_off, int) and not isinstance(raw_off, bool) and raw_off >= 0:
        saved_inode = saved.get("inode")
        inode_changed = (
            isinstance(saved_inode, int) and not isinstance(saved_inode, bool) and st.st_ino != saved_inode
        )
        if st.st_size < raw_off or inode_changed:
            return 0, False, True
        return raw_off, False, False
    rec_epoch = parse_epoch(saved.get("recovered_at_epoch"))
    if rec_epoch is None:
        rec_epoch = parse_epoch(saved.get("recovered_at"))
    if rec_epoch is not None and st.st_mtime <= rec_epoch:
        return 0, True, False
    return 0, False, False


def find_terminal_spec(cfg, term_name):
    for entry in cfg.get("terminals") or []:
        if isinstance(entry, dict) and entry.get("name") == term_name:
            return entry
    return None


def check_logs(cfg, uid, current_epoch, log_offsets=None, term_rows=None, la_states=None, pending_terminal=None):
    items = cfg.get("logs") or []
    la_states = la_states or {}
    pending_in = pending_terminal if isinstance(pending_terminal, dict) else {}
    pending_updates = {}
    results = []
    log_meta = {}
    for entry in items:
        if not isinstance(entry, dict) or not entry.get("path"):
            die("each logs entry must have a non-empty path")
        path = expand(entry["path"])
        name = entry.get("name") or os.path.basename(path)
        tail_lines = entry.get("tail_lines", 50)
        if not isinstance(tail_lines, int) or tail_lines <= 0:
            die(f"tail_lines for {name} must be a positive integer")
        max_age = entry.get("max_age_seconds")
        if max_age is not None and (not isinstance(max_age, (int, float)) or max_age < 0):
            die(f"max_age_seconds for {name} must be a non-negative number")
        patterns = entry.get("fatal_patterns")
        if patterns is None:
            patterns = DEFAULT_FATAL_PATTERNS
        if not isinstance(patterns, list) or not all(isinstance(p, str) and p for p in patterns):
            die(f"fatal_patterns for {name} must be a list of strings")

        if not os.path.isfile(path):
            results.append(make_result("log", name, "P1", "log_missing", f"{name}: log file not found", "escalate"))
            continue

        had_fault = False
        had_fatal_fault = False
        try:
            st = os.stat(path)
            start_offset, skip_scan, rotated_or_reset = effective_log_offset(name, path, st, log_offsets)
            if skip_scan:
                line_entries, last_nl = [], start_offset
            else:
                line_entries, last_nl = read_tail_with_offsets(path, tail_lines, st.st_size, start_offset=start_offset)
        except OSError:
            results.append(make_result("log", name, "P1", "log_unreadable", f"{name}: log file unreadable", "escalate"))
            continue

        if max_age and max_age > 0:
            age = max(0.0, current_epoch - st.st_mtime)
            if age > max_age:
                had_fault = True
                results.append(
                    make_result(
                        "log",
                        name,
                        "P1",
                        "log_stale",
                        f"{name}: log stale ({int(age)}s old, max {int(max_age)}s)",
                        "escalate",
                    )
                )

        patterns_low = [p.lower() for p in patterns]
        last_recovery_end = None
        for end_pos, line in line_entries:
            if end_pos is not None and is_recovery_line(line, patterns_low):
                last_recovery_end = end_pos

        matched_patterns = []
        cleared_any = False
        last_err_end_by_pat = {}
        active_fatal_codes = set()
        for pattern, pat_low in zip(patterns, patterns_low):
            hits = 0
            last_end = None
            has_partial = False
            for end_pos, line in line_entries:
                if pat_low in line.lower():
                    hits += 1
                    if end_pos is None:
                        has_partial = True
                    else:
                        last_end = end_pos
            if hits == 0:
                continue
            last_err_end_by_pat[pat_low] = None if has_partial else last_end
            recovered_by_line = (
                not has_partial
                and last_end is not None
                and last_recovery_end is not None
                and last_recovery_end > last_end
            )
            if pat_low == "no_sender_terminal":
                term_name = entry.get("sender_terminal") or ""
                term_spec = find_terminal_spec(cfg, term_name) if term_name else None
                term_title = (term_spec.get("title") if term_spec else None) or term_name
                launchagent = entry.get("launchagent") or (term_spec.get("launchagent") if term_spec else "") or ""
                info = live_terminal_info(term_rows, term_name, term_title, la_states, launchagent)
                prev_pending = pending_in.get(name)
                if recovered_by_line:
                    cleared_any = True
                    pending_updates[name] = None
                    continue
                if not has_partial and no_sender_transition_cleared(prev_pending, info, last_end, rotated_or_reset):
                    cleared_any = True
                    pending_updates[name] = None
                    continue
                if term_name:
                    pending_updates[name] = next_pending_terminal(prev_pending, info, last_end, st, path, rotated_or_reset)
            elif recovered_by_line:
                cleared_any = True
                continue
            matched_patterns.append((pattern, pat_low, hits))

        for pattern, pat_low, hits in matched_patterns:
            had_fault = True
            had_fatal_fault = True
            active_fatal_codes.add(pattern)
            if pat_low == "no_sender_terminal":
                term_name = entry.get("sender_terminal") or ""
                term_spec = find_terminal_spec(cfg, term_name) if term_name else None
                launchagent = entry.get("launchagent") or (term_spec.get("launchagent") if term_spec else "") or ""
                domain = entry.get("domain") or (term_spec.get("domain") if term_spec else "") or f"gui/{uid}"
                if term_name or launchagent:
                    heal_class = "recreate_terminal"
                    meta = {
                        "terminal_name": term_name,
                        "terminal_title": (term_spec.get("title") if term_spec else None) or term_name,
                        "worktree": (term_spec.get("worktree") if term_spec else "") or "",
                        "cwd": (term_spec.get("cwd") if term_spec else "") or "",
                        "command": (term_spec.get("command") if term_spec else "") or "",
                        "launchagent": launchagent,
                        "domain": domain,
                    }
                else:
                    heal_class = "escalate"
                    meta = None
                results.append(
                    make_result(
                        "log",
                        name,
                        "P1",
                        pattern,
                        f"{name}: matched fatal pattern {pattern} ({hits}x in last {tail_lines} lines)",
                        heal_class,
                        meta,
                    )
                )
            else:
                results.append(
                    make_result(
                        "log",
                        name,
                        "P1",
                        pattern,
                        f"{name}: matched fatal pattern {pattern} ({hits}x in last {tail_lines} lines)",
                        "escalate",
                    )
                )

        if "no_sender_terminal" not in last_err_end_by_pat and name in pending_in:
            pending_updates[name] = None

        log_meta[name] = {
            "path": path,
            "size": st.st_size,
            "last_newline_offset": last_nl,
            "inode": st.st_ino,
            "has_fatal_fault": had_fatal_fault,
            "rotated_or_reset": rotated_or_reset,
            "recovered_by_line": cleared_any and not had_fatal_fault,
            "last_err_end_by_pat": last_err_end_by_pat,
            "active_fatal_codes": active_fatal_codes,
        }
        if not had_fault:
            results.append(make_result("log", name, "ok", "ok", f"{name}: fresh and no fatal pattern in last {tail_lines} lines"))
    return results, log_meta, pending_updates


def check_terminals(cfg, uid):
    items = cfg.get("terminals") or []
    if not items:
        return [], None
    rows = list_orca_terminals()
    if rows is None:
        return [
            make_result("terminal", "orca", "P1", "terminal_list_failed", "orca terminal list failed or returned invalid JSON", "escalate")
        ], None
    results = []
    for entry in items:
        if not isinstance(entry, dict) or not entry.get("name"):
            die("each terminals entry must have a non-empty name")
        name = entry["name"]
        title = entry.get("title") or name
        found = any(terminal_matches(r, name, title) for r in rows)
        if found:
            results.append(make_result("terminal", name, "ok", "ok", f"{name}: Orca sender terminal is present"))
        else:
            meta = {
                "terminal_name": name,
                "terminal_title": title,
                "worktree": entry.get("worktree") or "",
                "cwd": entry.get("cwd") or "",
                "command": entry.get("command") or "",
                "launchagent": entry.get("launchagent") or "",
                "domain": entry.get("domain") or f"gui/{uid}",
            }
            results.append(
                make_result(
                    "terminal",
                    name,
                    "P1",
                    "terminal_missing",
                    f"{name}: required Orca sender terminal is missing",
                    "recreate_terminal",
                    meta,
                )
            )
    return results, rows


def check_keychain(cfg, os_name):
    items = cfg.get("keychain") or []
    if not items:
        return []
    if os_name != "Darwin" and "SUPPORT_BOT_HEALTH_SECURITY" not in ENV:
        return [make_result("keychain", entry.get("service", "unknown"), "skip", "not_darwin", "skipped on non-macOS host") for entry in items if isinstance(entry, dict)]

    results = []
    for entry in items:
        if not isinstance(entry, dict) or not entry.get("service"):
            die("each keychain entry must have a non-empty service")
        service = entry["service"]
        account = entry.get("account") or ""
        # Presence check only: never pass -w or -g, and discard all output.
        cmd = [SECURITY, "find-generic-password", "-s", service]
        if account:
            cmd += ["-a", account]
        _, rc = run_cmd(cmd, capture_stdout=False)
        if rc == 0:
            results.append(make_result("keychain", service, "ok", "ok", f"{service}: Keychain item present"))
        else:
            results.append(
                make_result(
                    "keychain",
                    service,
                    "P1",
                    "keychain_missing",
                    f"{service}: Keychain item missing or inaccessible (escalate)",
                    "escalate",
                )
            )
    return results


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def check_soul_files(cfg):
    items = cfg.get("soul_files") or []
    results = []
    for entry in items:
        if not isinstance(entry, dict) or not entry.get("installed") or not entry.get("source"):
            die("each soul_files entry must have installed and source paths")
        installed = expand(entry["installed"])
        source = expand(entry["source"])
        name = entry.get("name") or os.path.basename(installed)
        if not os.path.isfile(installed):
            results.append(make_result("soul", name, "P1", "soul_missing_installed", f"{name}: installed SOUL.md missing", "escalate"))
            continue
        if not os.path.isfile(source):
            results.append(make_result("soul", name, "P1", "soul_missing_source", f"{name}: source SOUL.md missing", "escalate"))
            continue
        try:
            inst_sha = sha256_file(installed)
            src_sha = sha256_file(source)
        except OSError:
            results.append(make_result("soul", name, "P1", "soul_unreadable", f"{name}: cannot read SOUL.md for hash check", "escalate"))
            continue
        if inst_sha == src_sha:
            results.append(make_result("soul", name, "ok", "ok", f"{name}: SHA-256 matches source ({inst_sha[:12]})"))
        else:
            results.append(
                make_result(
                    "soul",
                    name,
                    "P1",
                    "soul_drift",
                    f"{name}: SHA-256 drift (installed {inst_sha[:12]} != source {src_sha[:12]})",
                    "escalate",
                )
            )
    return results


def ai_quota_enabled(cfg):
    if CHECK_AI_QUOTA:
        return True
    block = cfg.get("ai_quota")
    return isinstance(block, dict) and block.get("enabled", True) is not False


def runtime_pauses_path(cfg):
    env_path = ENV.get("USAGE_GATE_RUNTIME_PAUSES")
    if env_path:
        return os.path.expanduser(env_path)
    block = cfg.get("ai_quota") if isinstance(cfg.get("ai_quota"), dict) else {}
    if isinstance(block.get("runtime_pauses"), str) and block["runtime_pauses"].strip():
        return expand(block["runtime_pauses"].strip())
    return os.path.join(
        ENV.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state"),
        "agent-team",
        "usage-gate-runtime-pauses.json",
    )


def usage_gate_path(cfg):
    env_path = ENV.get("SUPPORT_BOT_HEALTH_USAGE_GATE")
    if env_path:
        return os.path.expanduser(env_path)
    block = cfg.get("ai_quota") if isinstance(cfg.get("ai_quota"), dict) else {}
    if isinstance(block.get("usage_gate"), str) and block["usage_gate"].strip():
        return expand(block["usage_gate"].strip())
    return os.path.expanduser(DEFAULT_USAGE_GATE)


def parse_epoch(val):
    if val is None or isinstance(val, bool):
        return None
    if isinstance(val, (int, float)):
        fval = float(val)
        return fval if math.isfinite(fval) and fval > 0 else None
    if isinstance(val, str):
        text = val.strip()
        if not text:
            return None
        try:
            fval = float(text)
            return fval if math.isfinite(fval) and fval > 0 else None
        except ValueError:
            pass
        if re.fullmatch(r"\d{4}-\d{2}-\d{2}", text):
            try:
                return datetime.strptime(text, "%Y-%m-%d").timestamp()
            except (ValueError, OverflowError, OSError):
                return None
        try:
            return datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()
        except ValueError:
            return None
    return None


def pause_is_expired(entry, current_epoch):
    raw_until = entry.get("until")
    if isinstance(raw_until, str) and re.fullmatch(r"\d{4}-\d{2}-\d{2}", raw_until.strip()):
        try:
            until_date = datetime.strptime(raw_until.strip(), "%Y-%m-%d").date()
            return datetime.fromtimestamp(current_epoch).date() >= until_date
        except (ValueError, OverflowError, OSError):
            return False
    until_ts = parse_epoch(raw_until)
    if until_ts is None:
        return False
    return current_epoch >= until_ts


def load_runtime_pause_doc(path):
    """Return (data_list, ok). Missing file -> ([], True). Corrupt/invalid -> ([], False)."""
    if not os.path.isfile(path):
        return [], True
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return [], False
    if isinstance(data, dict):
        pauses = data.get("pauses", [])
        return (pauses, True) if isinstance(pauses, list) else ([], False)
    if isinstance(data, list):
        return data, True
    return [], False


def save_runtime_pauses(path, pauses):
    parent = os.path.dirname(path) or "."
    os.makedirs(parent, mode=0o700, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=parent, prefix=".usage-gate-runtime-pauses.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump({"schema": 1, "pauses": pauses}, f, indent=2)
            f.write("\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def coordinator_ceiling(cfg, provider):
    """Highest/coordinator ceiling (never worker_ceilings) for raw exhaustion checks."""
    base = provider.split("/", 1)[0]
    block = cfg.get("ai_quota") if isinstance(cfg.get("ai_quota"), dict) else {}
    overrides = block.get("ceilings") if isinstance(block.get("ceilings"), dict) else {}
    if base in overrides and not isinstance(overrides[base], bool) and isinstance(overrides[base], (int, float)):
        return float(overrides[base])
    gate = usage_gate_path(cfg)
    cfg_candidates = []
    if ENV.get("USAGE_GATE_CONFIG"):
        cfg_candidates.append(os.path.expanduser(ENV["USAGE_GATE_CONFIG"]))
    cfg_candidates.append(os.path.join(os.path.dirname(os.path.abspath(gate)), "usage-gate.config.json"))
    for path in cfg_candidates:
        try:
            with open(path, encoding="utf-8") as f:
                ug_cfg = json.load(f)
            if isinstance(ug_cfg, dict):
                ceilings = ug_cfg.get("ceilings") if isinstance(ug_cfg.get("ceilings"), dict) else {}
                raw = ceilings.get(base, ug_cfg.get("default_ceiling"))
                if not isinstance(raw, bool) and isinstance(raw, (int, float)) and math.isfinite(float(raw)):
                    return float(raw)
        except (OSError, ValueError):
            continue
    return {"claude": 99.0, "antigravity": 95.0}.get(base, 95.0)


def _runtime_pause_lock(path):
    """Context manager holding an exclusive flock beside the runtime pause file."""
    parent = os.path.dirname(path) or "."
    os.makedirs(parent, mode=0o700, exist_ok=True)
    lock_path = path + ".lock"
    class _Lock:
        def __enter__(self):
            self.fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
            fcntl.flock(self.fd, fcntl.LOCK_EX)
            return self
        def __exit__(self, *_exc):
            try:
                fcntl.flock(self.fd, fcntl.LOCK_UN)
            finally:
                os.close(self.fd)
    return _Lock()


def prune_expired_runtime_pauses(path, current_epoch):
    """Remove expired entries from a valid runtime pause file under flock. Never overwrites a corrupt file."""
    if not os.path.isfile(path):
        return 0
    with _runtime_pause_lock(path):
        if not os.path.isfile(path):
            return 0
        pauses, ok = load_runtime_pause_doc(path)
        if not ok:
            return 0
        kept = [p for p in pauses if isinstance(p, dict) and not pause_is_expired(p, current_epoch)]
        removed = len(pauses) - len(kept)
        if removed > 0 or len(kept) != len(pauses):
            save_runtime_pauses(path, kept)
        return removed


def upsert_runtime_pause(path, provider, until_iso, reason, current_epoch):
    """Atomically write or update a runtime pause entry under flock after validating until_iso."""
    parsed_until = parse_epoch(until_iso)
    if parsed_until is None or not math.isfinite(parsed_until) or parsed_until <= current_epoch:
        return False, "invalid or expired reset timestamp; refusing to write pause"
    with _runtime_pause_lock(path):
        pauses, ok = load_runtime_pause_doc(path)
        if not ok:
            return False, "runtime pause file is corrupt or unreadable; refusing to overwrite"
        kept = [
            p for p in pauses
            if isinstance(p, dict)
            and not pause_is_expired(p, current_epoch)
            and p.get("provider") != provider
        ]
        kept.append({
            "provider": provider,
            "until": until_iso,
            "reason": reason,
            "created_at": now_iso(),
        })
        save_runtime_pauses(path, kept)
    return True, f"paused {provider} until {until_iso}"


def _num_field(row, key):
    val = row.get(key)
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        return None
    fval = float(val)
    return fval if math.isfinite(fval) else None


def check_ai_quota(cfg, current_epoch):
    if not ai_quota_enabled(cfg):
        return []
    block = cfg.get("ai_quota") if isinstance(cfg.get("ai_quota"), dict) else {}
    low_pct = block.get("low_headroom_pct", 10.0)
    if isinstance(low_pct, bool) or not isinstance(low_pct, (int, float)) or low_pct < 0 or low_pct > 100:
        die("ai_quota.low_headroom_pct must be a number between 0 and 100")
    low_pct = float(low_pct)
    allowlist = block.get("providers")
    if allowlist is not None and (not isinstance(allowlist, list) or not all(isinstance(p, str) and p for p in allowlist)):
        die("ai_quota.providers must be a list of strings")

    gate = usage_gate_path(cfg)
    pauses_path = runtime_pauses_path(cfg)
    if not os.path.isfile(gate):
        return [make_result("ai_quota", "usage-gate", "P1", "usage_gate_unavailable", "usage-gate script not found", "escalate")]

    # Query at coordinator (elon) ceiling with reserve=0 so worker ceilings and running-worker reserves
    # never trigger false multi-day runtime pauses (#3074).
    cmd = (
        [sys.executable, gate, "show", "--role", "elon", "--reserve", "0", "--json"]
        if gate.endswith(".py")
        else [gate, "show", "--role", "elon", "--reserve", "0", "--json"]
    )
    child_env = {**ENV, "USAGE_GATE_RUNTIME_PAUSES": pauses_path}
    out, rc = run_cmd(cmd, env=child_env)
    if rc != 0 or not out.strip():
        return [make_result("ai_quota", "usage-gate", "P1", "usage_gate_unavailable", f"usage-gate show --json failed (exit {rc})", "escalate")]
    try:
        raw = json.loads(out)
    except ValueError:
        return [make_result("ai_quota", "usage-gate", "P1", "usage_gate_unavailable", "usage-gate show --json returned invalid JSON", "escalate")]

    rows = raw if isinstance(raw, list) else ([raw] if isinstance(raw, dict) else [])
    if not rows:
        return [make_result("ai_quota", "usage-gate", "P1", "usage_gate_unavailable", "usage-gate show --json returned no provider rows", "escalate")]

    results = []
    if any(isinstance(r, dict) and r.get("runtime_pause_error") for r in rows):
        results.append(
            make_result(
                "ai_quota",
                "runtime-pauses",
                "P1",
                "runtime_pauses_corrupt",
                "runtime pause file is corrupt or unreadable (fail closed; escalate)",
                "escalate",
            )
        )
        return results

    monitored = []
    for r in rows:
        if not isinstance(r, dict):
            continue
        provider = str(r.get("provider") or "").strip()
        if not provider:
            continue
        if allowlist is not None:
            if provider not in allowlist:
                continue
        elif provider in ("grok", "cursor"):
            continue
        monitored.append(r)

    if not monitored:
        return [make_result("ai_quota", "providers", "skip", "no_monitored_providers", "no monitored AI quota providers reported")]

    usable_count = 0
    has_measured = False
    for r in monitored:
        provider = str(r.get("provider"))
        verdict = str(r.get("verdict") or "unknown")
        used = _num_field(r, "weekly_used")
        ceiling = _num_field(r, "ceiling")
        hr = _num_field(r, "headroom")
        accounts = _num_field(r, "accounts")
        eff_hr = hr / accounts if (hr is not None and accounts and accounts > 0) else hr
        raw_reason = str(r.get("reason") or "")
        is_blind = bool(r.get("blind"))
        is_runtime_pause = bool(r.get("runtime_pause")) or (
            str(r.get("source") or "") == pauses_path
        )
        is_paused = bool(r.get("paused")) or is_runtime_pause or (
            verdict == "blocked" and "paused" in raw_reason.lower()
        )
        coord_ceil = coordinator_ceiling(cfg, provider)
        # For multi-account Claude, prefer earliest_resets_at across all accounts so we never pause past the first reset.
        multi_acct = accounts is not None and accounts > 1
        earliest_ts = parse_epoch(r.get("earliest_resets_at")) if multi_acct else None
        has_other_account = multi_acct and (
            r.get("all_accounts_exhausted") is False or (hr is not None and hr > 0)
        )
        reset_raw = (
            earliest_ts
            if (multi_acct and earliest_ts is not None and earliest_ts > current_epoch)
            else (r.get("blocked_until") if r.get("blocked_until") is not None else r.get("resets_at"))
        )
        reset_ts = parse_epoch(reset_raw)
        reset_iso_raw = r.get("blocked_until_iso") or r.get("resets_at_iso")
        reset_iso = ""
        if not multi_acct and isinstance(reset_iso_raw, str) and reset_iso_raw.strip():
            iso_ts = parse_epoch(reset_iso_raw.strip())
            if iso_ts is not None and math.isfinite(iso_ts) and iso_ts > current_epoch:
                reset_iso = reset_iso_raw.strip()
                if reset_ts is None or reset_ts <= current_epoch:
                    reset_ts = iso_ts
        if not reset_iso and reset_ts is not None and math.isfinite(reset_ts) and reset_ts > current_epoch:
            reset_iso = datetime.fromtimestamp(reset_ts).astimezone().isoformat(timespec="seconds")
        else:
            if not reset_iso:
                reset_ts = None

        raw_exhausted = used is not None and used >= coord_ceil
        if verdict in ("allowed", "blocked") and not is_blind:
            has_measured = True
        # Blind allowed pools start anyway per owner policy, so count them usable to avoid false P0 pages.
        if verdict == "allowed" and not raw_exhausted:
            usable_count += 1
        elif multi_acct and has_other_account and not is_paused:
            usable_count += 1

        used_txt = (
            f"{used:g}%/{coord_ceil:g}% used"
            if used is not None
            else ""
        )
        if is_paused:
            detail = f"{provider}: paused"
            if reset_iso:
                detail += f" until {reset_iso}"
            elif raw_reason:
                detail += f" ({raw_reason})"
            results.append(make_result("ai_quota", provider, "P1", "provider_paused", detail, "escalate"))
        elif raw_exhausted:
            if multi_acct and has_other_account:
                detail = f"{provider}: active account exhausted ({used_txt}), another account has headroom"
                results.append(make_result("ai_quota", provider, "P1", "account_exhausted_other_available", detail, "escalate"))
            elif reset_ts is not None and reset_iso:
                detail = f"{provider}: quota exhausted ({used_txt}), resets {reset_iso}"
                meta = {
                    "provider": provider,
                    "until_epoch": reset_ts,
                    "until_iso": reset_iso,
                    "runtime_pauses_path": pauses_path,
                    "reason": f"auto-paused by support-bot-health: quota exhausted ({used_txt})",
                }
                results.append(make_result("ai_quota", provider, "P1", "quota_exhausted", detail, "auto_pause_provider", meta))
            else:
                detail = f"{provider}: quota exhausted with no known reset time ({used_txt})"
                results.append(make_result("ai_quota", provider, "P1", "quota_exhausted_no_reset", detail, "escalate"))
        elif verdict == "blocked":
            # Blocked by worker ceiling or live running-worker reserve (or without raw pct proof): never auto-pause.
            if used is not None:
                rem = max(coord_ceil - used, 0.0)
                if rem < low_pct:
                    detail = f"{provider}: low headroom ({rem:g}% left below {coord_ceil:g}% ceiling, threshold {low_pct:g}%), {used_txt}"
                    results.append(make_result("ai_quota", provider, "P1", "low_headroom", detail, "escalate"))
                else:
                    detail = f"{provider}: reserve or worker ceiling active ({used_txt}, not raw-exhausted)"
                    results.append(make_result("ai_quota", provider, "ok", "ok", detail))
            else:
                detail = f"{provider}: blocked without raw usage percentage (never auto-paused)"
                results.append(make_result("ai_quota", provider, "P1", "quota_exhausted_no_reset", detail, "escalate"))
        elif verdict == "allowed" and is_blind:
            results.append(make_result("ai_quota", provider, "ok", "no_reading", f"{provider}: no quota reading (blind)"))
        elif verdict == "allowed" and eff_hr is not None and eff_hr < low_pct:
            detail = f"{provider}: low headroom ({eff_hr:g}% left, threshold {low_pct:g}%)"
            if used_txt:
                detail += f", {used_txt}"
            results.append(make_result("ai_quota", provider, "P1", "low_headroom", detail, "escalate"))
        elif verdict == "allowed":
            if eff_hr is not None:
                detail = f"{provider}: headroom {eff_hr:g}%"
                if used_txt:
                    detail += f" ({used_txt})"
            elif used_txt:
                detail = f"{provider}: {used_txt}"
            else:
                detail = f"{provider}: allowed"
            results.append(make_result("ai_quota", provider, "ok", "ok", detail))
        else:
            results.append(make_result("ai_quota", provider, "skip", "unknown_reading", f"{provider}: unknown quota reading"))

    if has_measured and usable_count == 0:
        results.append(
            make_result(
                "ai_quota",
                "all_pools",
                "P0",
                "all_pools_exhausted",
                f"all AI quota pools exhausted or blocked ({len(monitored)} monitored)",
                "escalate",
            )
        )
    return results


def run_checks(cfg, log_offsets=None, pending_terminal=None):
    os_name = get_os()
    uid = get_uid()
    ts = now_epoch()
    checks = []
    la_results, la_states = check_launchagents(cfg, uid, os_name)
    checks.extend(la_results)
    term_results, term_rows = check_terminals(cfg, uid)
    if term_rows is None and any(isinstance(e, dict) and e.get("sender_terminal") for e in (cfg.get("logs") or [])):
        term_rows = list_orca_terminals()
    log_results, log_meta, pending_updates = check_logs(
        cfg,
        uid,
        ts,
        log_offsets=log_offsets,
        term_rows=term_rows,
        la_states=la_states,
        pending_terminal=pending_terminal,
    )
    checks.extend(log_results)
    checks.extend(term_results)
    checks.extend(check_keychain(cfg, os_name))
    checks.extend(check_soul_files(cfg))
    checks.extend(check_ai_quota(cfg, ts))
    return checks, term_rows, la_states, log_meta, pending_updates


def apply_heal_policy(faults, heal_attempts, term_rows, la_states):
    """Downgrade faults that already used their single heal attempt or do not need a restart."""
    ha.apply_heal_attempt_cap(faults, heal_attempts)
    for f in faults:
        meta = f.get("_meta") or {}
        if meta.get("skip_reason"):
            continue
        if f["heal_class"] == "recreate_terminal":
            term_name = meta.get("terminal_name") or ""
            term_title = meta.get("terminal_title") or term_name
            launchagent = meta.get("launchagent") or ""
            already_present = bool(term_name and term_rows is not None and any(terminal_matches(r, term_name, term_title) for r in term_rows))
            la_running = bool(launchagent and la_states.get(launchagent) == "running")
            if already_present and (not launchagent or la_running):
                f["heal_class"] = "escalate"
                f["_meta"] = {**meta, "skip_reason": "terminal already present and LaunchAgent already running"}


def strip_meta(item):
    return {k: v for k, v in item.items() if k != "_meta"}


def record_heal_attempt(heal_attempts, fp, entry):
    ha.record_heal_attempt(heal_attempts, fp, entry, attempted_at=now_iso())


def attempt_auto_heal(faults, term_rows, la_states, heal_attempts):
    """At most one attempt per fault fingerprint across runs; never touches credentials or auth faults."""
    heals = []
    bootstrapped = set()
    kickstarted = set()
    recreated_terminals = set()
    state_changed = False

    for f in faults:
        hc = f["heal_class"]
        meta = f.get("_meta") or {}
        fp = f.get("fingerprint") or ""
        if hc == "escalate":
            skip_reason = meta.get("skip_reason") or "auth or non-recoverable fault; never auto-healed"
            heals.append({
                "kind": f["kind"],
                "target": f["target"],
                "code": f["code"],
                "action": "escalate",
                "status": "escalate",
                "detail": skip_reason,
            })
            continue
        if hc == "bootstrap":
            label = meta.get("label") or f["target"]
            domain = meta.get("domain") or f"gui/{get_uid()}"
            plist = meta.get("plist") or ""
            if label in bootstrapped:
                continue
            bootstrapped.add(label)
            if not plist or not os.path.isfile(plist):
                entry = {
                    "kind": f["kind"],
                    "target": f["target"],
                    "code": f["code"],
                    "action": f"launchctl bootstrap {domain} {label}",
                    "status": "failed",
                    "detail": "plist file not found",
                }
            else:
                _, rc = run_cmd([LAUNCHCTL, "bootstrap", domain, plist], capture_stdout=False)
                entry = {
                    "kind": f["kind"],
                    "target": f["target"],
                    "code": f["code"],
                    "action": f"launchctl bootstrap {domain} {os.path.basename(plist)}",
                    "status": "healed" if rc == 0 else "failed",
                    "detail": "bootstrapped once" if rc == 0 else f"launchctl bootstrap exited {rc}",
                }
            heals.append(entry)
            record_heal_attempt(heal_attempts, fp, entry)
            state_changed = True
        elif hc == "kickstart":
            label = meta.get("label") or f["target"]
            domain = meta.get("domain") or f"gui/{get_uid()}"
            if label in kickstarted:
                continue
            kickstarted.add(label)
            _, rc = run_cmd([LAUNCHCTL, "kickstart", "-k", f"{domain}/{label}"], capture_stdout=False)
            entry = {
                "kind": f["kind"],
                "target": f["target"],
                "code": f["code"],
                "action": f"launchctl kickstart -k {domain}/{label}",
                "status": "healed" if rc == 0 else "failed",
                "detail": "kickstarted once" if rc == 0 else f"launchctl kickstart exited {rc}",
            }
            heals.append(entry)
            record_heal_attempt(heal_attempts, fp, entry)
            state_changed = True
        elif hc == "recreate_terminal":
            term_name = meta.get("terminal_name") or ""
            term_title = meta.get("terminal_title") or term_name
            launchagent = meta.get("launchagent") or ""
            domain = meta.get("domain") or f"gui/{get_uid()}"
            already_present = bool(term_name and term_rows is not None and any(terminal_matches(r, term_name, term_title) for r in term_rows))
            la_running = bool(launchagent and la_states.get(launchagent) == "running")

            parts = []
            ok = True
            if term_name and not already_present and term_name not in recreated_terminals:
                recreated_terminals.add(term_name)
                cmd = [ORCA, "terminal", "create", "--keep-open", "--title", term_title, "--json"]
                worktree = meta.get("worktree") or ""
                cwd = expand(meta.get("cwd") or "")
                if worktree:
                    cmd += ["--worktree", worktree]
                elif cwd:
                    cmd += ["--worktree", f"path:{cwd}"]
                startup = meta.get("command") or ""
                if startup:
                    cmd += ["--command", startup]
                _, rc = run_cmd(cmd, capture_stdout=False)
                if rc == 0:
                    parts.append(f"created terminal {term_name}")
                else:
                    ok = False
                    parts.append(f"orca terminal create exited {rc}")
            elif term_name in recreated_terminals:
                parts.append(f"terminal {term_name} already recreated in this pass")
            elif already_present:
                parts.append(f"terminal {term_name} already present")

            if launchagent and launchagent not in kickstarted:
                if already_present and la_running:
                    parts.append(f"{launchagent} already running; skipped kickstart")
                else:
                    kickstarted.add(launchagent)
                    _, rc = run_cmd([LAUNCHCTL, "kickstart", "-k", f"{domain}/{launchagent}"], capture_stdout=False)
                    if rc == 0:
                        parts.append(f"kickstarted {launchagent}")
                    else:
                        ok = False
                        parts.append(f"launchctl kickstart exited {rc}")
            elif launchagent in kickstarted:
                parts.append(f"{launchagent} already kickstarted in this pass")

            entry = {
                "kind": f["kind"],
                "target": f["target"],
                "code": f["code"],
                "action": f"recreate_terminal {term_name or launchagent}",
                "status": "healed" if ok and parts else ("deferred" if not parts else "failed"),
                "detail": "; ".join(parts) or "nothing to recreate",
            }
            heals.append(entry)
            record_heal_attempt(heal_attempts, fp, entry)
            state_changed = True
        elif hc == "auto_pause_provider":
            provider = meta.get("provider") or f["target"]
            until_iso = meta.get("until_iso") or ""
            pauses_path = meta.get("runtime_pauses_path") or ""
            reason = meta.get("reason") or f"auto-paused by support-bot-health: {f['code']}"
            if not until_iso or not pauses_path:
                entry = {
                    "kind": f["kind"],
                    "target": f["target"],
                    "code": f["code"],
                    "action": f"auto_pause_provider {provider}",
                    "status": "escalate",
                    "detail": "missing reset timestamp; refusing unbounded pause",
                }
            else:
                try:
                    ok, msg = upsert_runtime_pause(pauses_path, provider, until_iso, reason, now_epoch())
                except OSError as exc:
                    ok, msg = False, f"cannot write runtime pause file: {exc.strerror}"
                entry = {
                    "kind": f["kind"],
                    "target": f["target"],
                    "code": f["code"],
                    "action": f"auto_pause_provider {provider}",
                    "status": "healed" if ok else "failed",
                    "detail": msg,
                }
                record_heal_attempt(heal_attempts, fp, entry)
                state_changed = True
            heals.append(entry)
    return heals, state_changed


def confirm_heals(heals, remaining_faults):
    remaining_keys = {(f["kind"], f["target"], f["code"]) for f in remaining_faults}
    for h in heals:
        if h["status"] != "healed":
            continue
        if (h["kind"], h["target"], h["code"]) in remaining_keys:
            if h["code"] == "no_sender_terminal":
                h["status"] = "deferred"
                h["detail"] += "; terminal recreated but old log line remains until next healthy write"
            else:
                h["status"] = "failed"
                h["detail"] += "; check still fails after one attempt"


def load_state():
    return ha.load_state(STATE_PATH, label="support-bot-health")


def save_state(state):
    ha.save_state(STATE_PATH, state, prefix=".support-bot-health-state.")


def process_alerts(cfg, faults, state):
    return ha.process_alerts(
        HOST,
        faults,
        state,
        cfg.get("alert") or {},
        alert_cmd_env=ALERT_CMD_ENV,
        gh_bin=GH,
        env_prefix="SUPPORT_BOT_HEALTH",
        marker_prefix="support-bot-health-fp",
        default_labels=["P1", "support-bot-health"],
        default_prefix="[support-bot-health]",
        label="support-bot-health",
        timestamp=now_iso(),
        env=ENV,
        timeout=CALL_TIMEOUT,
    )


def apply_pending_updates(pending_terminal, pending_updates):
    """Apply check_logs pending_terminal updates. Returns True when state changed."""
    changed = False
    for name, val in pending_updates.items():
        if val is None:
            if name in pending_terminal:
                del pending_terminal[name]
                changed = True
        elif pending_terminal.get(name) != val:
            pending_terminal[name] = val
            changed = True
    return changed


def record_post_heal_log_offsets(heals, pre_faults, pre_log_meta, re_log_meta, re_term_rows, re_la_states, log_offsets, pending_terminal):
    """Advance per-log offset only after re-check confirms the healed fault cleared live."""
    healed_by_key = {
        (h["target"], h["code"]): h
        for h in heals
        if h.get("kind") == "log" and h.get("status") == "healed"
    }
    if not healed_by_key:
        return False, set()
    pre_by_key = {(f["target"], f["code"]): f for f in pre_faults if f.get("kind") == "log"}
    verified_keys = set()
    for (name, code) in healed_by_key:
        if code.lower() != "no_sender_terminal":
            continue
        pre_f = pre_by_key.get((name, code)) or {}
        meta_f = pre_f.get("_meta") or {}
        info = live_terminal_info(
            re_term_rows,
            meta_f.get("terminal_name") or "",
            meta_f.get("terminal_title") or meta_f.get("terminal_name") or "",
            re_la_states,
            meta_f.get("launchagent") or "",
        )
        if not info["known"] or not info["present"] or not info["la_ok"]:
            continue
        pre_err = (pre_log_meta.get(name) or {}).get("last_err_end_by_pat", {}).get("no_sender_terminal")
        re_err_map = (re_log_meta.get(name) or {}).get("last_err_end_by_pat", {})
        if "no_sender_terminal" in re_err_map and re_err_map["no_sender_terminal"] is None:
            continue
        re_err = re_err_map.get("no_sender_terminal")
        if pre_err is not None and re_err is not None and re_err > pre_err:
            continue
        verified_keys.add((name, code))

    verified_targets = {name for name, _ in verified_keys}
    blocked_targets = set()
    for name in verified_targets:
        re_meta = re_log_meta.get(name) or {}
        for active_code in re_meta.get("active_fatal_codes") or ():
            if (name, active_code) not in verified_keys:
                blocked_targets.add(name)
                break

    changed = False
    cleared_keys = set()
    ts = now_epoch()
    iso = now_iso()
    for name in verified_targets - blocked_targets:
        meta = re_log_meta.get(name)
        if not meta:
            continue
        cursor = meta["last_newline_offset"]
        log_offsets[name] = {
            "path": meta["path"],
            "offset": cursor,
            "size": meta["size"],
            "inode": meta["inode"],
            "recovered_at": iso,
            "recovered_at_epoch": ts,
        }
        pending_terminal.pop(name, None)
        changed = True
        for key in verified_keys:
            if key[0] == name:
                cleared_keys.add(key)
    return changed, cleared_keys


def sync_log_offsets(log_meta, log_offsets):
    """Persist verified recovery offsets, rotation/truncation resets, and clean log offsets."""
    changed = False
    ts = now_epoch()
    iso = now_iso()
    for name, meta in log_meta.items():
        if meta.get("recovered_by_line"):
            cursor = meta["last_newline_offset"]
            prev = log_offsets.get(name) if isinstance(log_offsets.get(name), dict) else {}
            if (
                prev.get("offset") != cursor
                or prev.get("inode") != meta["inode"]
                or prev.get("path") != meta["path"]
                or not prev.get("recovered_at")
            ):
                log_offsets[name] = {
                    "path": meta["path"],
                    "offset": cursor,
                    "size": meta["size"],
                    "inode": meta["inode"],
                    "recovered_at": iso,
                    "recovered_at_epoch": ts,
                }
                changed = True
            continue
        if name not in log_offsets:
            continue
        prev = log_offsets.get(name)
        if not isinstance(prev, dict):
            prev = {}
        if meta["has_fatal_fault"]:
            if meta["rotated_or_reset"]:
                log_offsets[name] = {
                    "path": meta["path"],
                    "offset": 0,
                    "size": 0,
                    "inode": meta["inode"],
                }
                changed = True
            continue
        cursor = meta["last_newline_offset"]
        if (
            meta["rotated_or_reset"]
            or prev.get("offset") != cursor
            or prev.get("inode") != meta["inode"]
            or prev.get("path") != meta["path"]
        ):
            entry = {
                "path": meta["path"],
                "offset": cursor,
                "size": meta["size"],
                "inode": meta["inode"],
            }
            if prev.get("recovered_at"):
                entry["recovered_at"] = prev["recovered_at"]
            if prev.get("recovered_at_epoch") is not None:
                entry["recovered_at_epoch"] = prev["recovered_at_epoch"]
            log_offsets[name] = entry
            changed = True
    return changed


def main():
    cfg = load_config()
    state = load_state()
    heal_attempts = state.setdefault("heal_attempts", {})
    log_offsets = state.setdefault("log_offsets", {})
    if not isinstance(log_offsets, dict):
        log_offsets = {}
        state["log_offsets"] = log_offsets
    pending_terminal = state.setdefault("pending_terminal_recovery", {})
    if not isinstance(pending_terminal, dict):
        pending_terminal = {}
        state["pending_terminal_recovery"] = pending_terminal

    if AUTO_HEAL and ai_quota_enabled(cfg):
        try:
            prune_expired_runtime_pauses(runtime_pauses_path(cfg), now_epoch())
        except OSError as exc:
            print(f"support-bot-health: cannot prune runtime pauses: {exc.strerror}", file=sys.stderr)

    checks, term_rows, la_states, log_meta, pending_updates = run_checks(
        cfg, log_offsets=log_offsets, pending_terminal=pending_terminal
    )
    faults = [c for c in checks if c["level"] in ("P0", "P1")]
    apply_heal_policy(faults, heal_attempts, term_rows, la_states)

    pre_heal_fps = {f["fingerprint"] for f in faults}
    state_dirty = False
    if (AUTO_HEAL or DO_ALERT) and apply_pending_updates(pending_terminal, pending_updates):
        state_dirty = True
    if (AUTO_HEAL or DO_ALERT) and ha.prune_cleared_attempts(heal_attempts, pre_heal_fps):
        state_dirty = True

    heals = []
    if AUTO_HEAL and faults:
        pre_faults = list(faults)
        pre_log_meta = log_meta
        heals, attempted = attempt_auto_heal(faults, term_rows, la_states, heal_attempts)
        if attempted:
            state_dirty = True
        did_mutate = any(h["action"] != "escalate" for h in heals)
        if did_mutate:
            checks, re_term_rows, re_la_states, log_meta, re_pending_updates = run_checks(
                cfg, log_offsets=log_offsets, pending_terminal=pending_terminal
            )
            if apply_pending_updates(pending_terminal, re_pending_updates):
                state_dirty = True
            adv_changed, cleared_keys = record_post_heal_log_offsets(
                heals, pre_faults, pre_log_meta, log_meta, re_term_rows, re_la_states, log_offsets, pending_terminal
            )
            if adv_changed:
                state_dirty = True
                checks = [
                    c for c in checks
                    if not (c.get("kind") == "log" and (c["target"], c["code"]) in cleared_keys)
                ]
                for cleared_name in {name for name, _ in cleared_keys}:
                    if not any(c.get("kind") == "log" and c.get("target") == cleared_name and c["level"] in ("P0", "P1") for c in checks):
                        log_meta[cleared_name]["has_fatal_fault"] = False
                        checks.append(make_result("log", cleared_name, "ok", "ok", f"{cleared_name}: recovered and offset advanced"))
            faults = [c for c in checks if c["level"] in ("P0", "P1")]
            apply_heal_policy(faults, heal_attempts, re_term_rows, re_la_states)
            confirm_heals(heals, faults)

    if (AUTO_HEAL or DO_ALERT) and sync_log_offsets(log_meta, log_offsets):
        state_dirty = True

    alerts_sent = 0
    recoveries_sent = 0
    if DO_ALERT:
        alerts_sent, recoveries_sent = process_alerts(cfg, faults, state)
        state_dirty = True

    if state_dirty:
        try:
            save_state(state)
        except OSError as exc:
            die(f"cannot write state file {STATE_PATH}: {exc.strerror}")

    status = "degraded" if faults else "healthy"
    report = {
        "schema": 1,
        "generated_at": now_iso(),
        "host": HOST,
        "status": status,
        "checks": [strip_meta(c) for c in checks],
        "faults": [strip_meta(f) for f in faults],
        "heals": heals,
        "alerts_sent": alerts_sent,
        "recoveries_sent": recoveries_sent,
    }

    if VIEW == "json":
        print(json.dumps(report, indent=2))
    elif VIEW == "check":
        for f in report["faults"]:
            print(f"{f['level']} {HOST} {f['kind']}/{f['target']}: {f['detail']}")
    else:
        for f in report["faults"]:
            print(f"{f['level']} {HOST} {f['kind']}/{f['target']}: {f['detail']} [action={f['heal_class']}]")
        for h in heals:
            print(f"{h['status']} {HOST} {h['kind']}/{h['target']}: {h['action']}, {h['detail']}")
        print(f"support-bot-health: {status}, {len(report['checks'])} checks, {len(report['faults'])} faults")

    sys.exit(1 if faults else 0)


main()
PY
