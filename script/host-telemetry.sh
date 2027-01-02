#!/usr/bin/env bash
# Collect local host auth and quota telemetry inside the GUI session (unlocked keychain)
# and atomically write sanitized JSON to ~/.local/state/agent-team/host-telemetry.json.
# Never writes tokens, passwords, or raw credential strings. Antigravity account fields
# (account_email, account_subject, account_key, saved_account_keys) are read only from
# `orca account list --json`.
#
# Usage: host-telemetry.sh [--out <path>] [--print-launchagent]
#        host-telemetry.sh [--print-systemd-service | --print-systemd-timer]
#        host-telemetry.sh [-h | --help]
#
# Env:
#   HOST_TELEMETRY_FILE                  output JSON path (default ${XDG_STATE_HOME:-~/.local/state}/agent-team/host-telemetry.json)
#   HOST_TELEMETRY_TIMEOUT               per-command timeout in seconds (default 20)
#   HOST_TELEMETRY_OS                    OS override (default uname -s / platform.system(), for tests)
#   HOST_TELEMETRY_AGY                   agy binary override (for tests)
#   HOST_TELEMETRY_CLAUDE                claude binary override (for tests)
#   HOST_TELEMETRY_ORCA                  orca binary override (for tests)
#   HOST_TELEMETRY_PG_ENABLED            set 1 to force Linux Postgres checks, 0 to disable
#   HOST_TELEMETRY_PG_ISREADY            pg_isready binary override (for tests)
#   HOST_TELEMETRY_PSQL                  psql binary override (for tests)
#   HOST_TELEMETRY_SUDO                  sudo binary override for peer-auth fallback (for tests)
#   HOST_TELEMETRY_PG_USER               Postgres role for psql (default PGUSER or postgres; never printed)
#   HOST_TELEMETRY_PG_DB                 Postgres database for psql (default PGDATABASE or postgres; never printed)
#   HOST_TELEMETRY_PG_HOST               optional Postgres host (never printed)
#   HOST_TELEMETRY_PG_PORT               optional Postgres port (1-65535)
#   HOST_TELEMETRY_PG_DATA_DIR           optional Postgres data directory for disk free check
#   HOST_TELEMETRY_SYSTEMCTL             systemctl binary override (for tests)
#   HOST_TELEMETRY_SYSTEMD_UNITS         space/comma-separated systemd user units to check (Linux)
#   HOST_TELEMETRY_SYSTEMD_SYSTEM_UNITS  space/comma-separated systemd system units to check (Linux)
#   HOST_TELEMETRY_MEMORY_PRESSURE       memory_pressure binary override (for tests)
#   HOST_TELEMETRY_SYSCTL                sysctl binary override (for tests)
#   HOST_TELEMETRY_VM_STAT               vm_stat binary override (for tests)
#   HOST_TELEMETRY_MEMINFO               /proc/meminfo path override (for tests)
#   HOST_TELEMETRY_PS                    ps binary override (for tests)
#   HOST_TELEMETRY_XCRUN                 xcrun binary override (for tests)
#   HOST_TELEMETRY_HEAVY_GATE_DIR        heavy-gate state directory override (for tests)
#   HOST_TELEMETRY_HOSTNAME              hostname override for fseventsd alert hint (for tests)
#   DOTFILES_DIR                         dotfiles root for printed scheduler templates (default ~/dotfiles)
set -euo pipefail

usage() {
  sed -n '/^# Usage:/,/^$/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"
}

die() {
  echo "host-telemetry: $*" >&2
  exit 2
}

default_out="${HOST_TELEMETRY_FILE:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team/host-telemetry.json}"
out_path="$default_out"
mode="collect"

while [ $# -gt 0 ]; do
  case "$1" in
    --out)
      [ -n "${2:-}" ] || die "--out needs a file path"
      out_path=$2
      shift 2
      ;;
    --print-launchagent)
      mode="launchagent"
      shift
      ;;
    --print-systemd-service)
      mode="systemd-service"
      shift
      ;;
    --print-systemd-timer)
      mode="systemd-timer"
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
dotfiles_dir="${DOTFILES_DIR:-$(cd "$script_dir/.." && pwd)}"
if [ -d "$dotfiles_dir" ]; then
  dotfiles_dir=$(cd "$dotfiles_dir" && pwd -P)
fi

if [ "$mode" = "launchagent" ]; then
  log_dir="${XDG_STATE_HOME:-$HOME/.local/state}/agent-team"
  cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.dotfiles.host-telemetry</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/env</string>
    <string>bash</string>
    <string>${dotfiles_dir}/script/host-telemetry.sh</string>
  </array>
  <key>StartInterval</key>
  <integer>300</integer>
  <key>RunAtLoad</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${log_dir}/host-telemetry.out.log</string>
  <key>StandardErrorPath</key>
  <string>${log_dir}/host-telemetry.err.log</string>
</dict>
</plist>
PLIST
  exit 0
fi

if [ "$mode" = "systemd-service" ]; then
  cat <<UNIT
# Managed by dotfiles (script/install-fleet-automations.sh). Edits here are overwritten.
[Unit]
Description=Dotfiles local host auth and quota telemetry emitter

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash ${dotfiles_dir}/script/host-telemetry.sh
StandardOutput=append:%h/.local/state/agent-team/host-telemetry.log
StandardError=append:%h/.local/state/agent-team/host-telemetry.log
UNIT
  exit 0
fi

if [ "$mode" = "systemd-timer" ]; then
  cat <<UNIT
# Managed by dotfiles (script/install-fleet-automations.sh). Edits here are overwritten.
[Unit]
Description=Dotfiles local host auth and quota telemetry emitter (5 min)

[Timer]
OnBootSec=1min
OnUnitActiveSec=5min
Persistent=true

[Install]
WantedBy=timers.target
UNIT
  exit 0
fi

command -v python3 >/dev/null 2>&1 || die "python3 is required"

# Resolve PATH for minimal scheduler environments (LaunchAgent, systemd).
extra_path="$HOME/.local/bin:$HOME/.bun/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
if [ -f "$dotfiles_dir/script/lib/find-orca-dir.sh" ]; then
  # shellcheck source=script/lib/find-orca-dir.sh disable=SC1091
  . "$dotfiles_dir/script/lib/find-orca-dir.sh"
  orca_dir=$(find_orca_dir || true)
  [ -z "${orca_dir:-}" ] || extra_path="$orca_dir:$extra_path"
fi
shims="${ASDF_DATA_DIR:-$HOME/.asdf}/shims"
[ ! -d "$shims" ] || extra_path="$shims:$extra_path"
export PATH="$extra_path:$PATH"

timeout_s="${HOST_TELEMETRY_TIMEOUT:-20}"
case "$timeout_s" in
  '' | *[!0-9]*) die "HOST_TELEMETRY_TIMEOUT must be a positive integer" ;;
esac
[ "$timeout_s" -gt 0 ] || die "HOST_TELEMETRY_TIMEOUT must be greater than zero"

export HOST_TELEMETRY_OUT="$out_path"
export HOST_TELEMETRY_TIMEOUT="$timeout_s"
export HOST_TELEMETRY_DOTFILES="$dotfiles_dir"

python3 - <<'PY'
import glob
import hashlib
import json
import os
import platform
import re
import shutil
import socket
import subprocess
import sys
import tempfile
from datetime import datetime, timezone

OUT_PATH = os.environ["HOST_TELEMETRY_OUT"]
TIMEOUT = int(os.environ.get("HOST_TELEMETRY_TIMEOUT", "20"))
DOTFILES = os.environ.get("HOST_TELEMETRY_DOTFILES", "")
OS_NAME = (os.environ.get("HOST_TELEMETRY_OS") or platform.system() or "").strip()

ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
EMAIL_RE = re.compile(r"[^\s@<>()]+@[^\s@<>()]+")
VERSION_RE = re.compile(r"[0-9]+(?:\.[0-9]+)+")
ISO_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$")
SAFE_METHOD_RE = re.compile(r"^[A-Za-z0-9._-]{1,40}$")
SAFE_SUBJECT_RE = re.compile(r"^[A-Za-z0-9._:@|/+-]{1,128}$")
SAFE_UNIT_RE = re.compile(r"^[A-Za-z0-9@._:-]{1,128}$")
SAFE_STATE_RE = re.compile(r"^[a-z0-9_-]{1,32}$")
SECRET_LIKE_RE = re.compile(r"^(?:gh[a-z]_|github_pat_|sk-|xox[a-z]-|AKIA|AIza|ya29\.|1//|eyJ|bearer\s+)", re.I)


def iso_utc(dt=None):
    if dt is None:
        dt = datetime.now(timezone.utc)
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def clean_text(text):
    text = ANSI_RE.sub("", text or "")
    lines = []
    for raw in text.splitlines():
        if "\r" in raw:
            raw = raw.split("\r")[-1]
        lines.append(raw)
    return "\n".join(lines)


def run_cmd(cmd, unset_ssh=False):
    env = os.environ.copy()
    if unset_ssh:
        for key in ("SSH_CONNECTION", "SSH_TTY", "SSH_CLIENT"):
            env.pop(key, None)
    try:
        proc = subprocess.run(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            errors="replace",
            timeout=TIMEOUT,
            env=env,
        )
        return proc.returncode, proc.stdout or "", proc.stderr or ""
    except subprocess.TimeoutExpired:
        return 142, "", ""
    except OSError:
        return 127, "", ""


def resolve_bin(env_name, name, fallback_wrapper=None):
    override = os.environ.get(env_name)
    if override:
        return override if (os.path.isfile(override) and os.access(override, os.X_OK)) else (shutil.which(override) or None)
    if fallback_wrapper and os.path.isfile(fallback_wrapper) and os.access(fallback_wrapper, os.X_OK):
        return fallback_wrapper
    return shutil.which(name)


def pool_key_from_label(label):
    lower = (label or "").strip().lower()
    if not lower:
        return None
    if "gemini" in lower:
        tokens = set(re.split(r"[\s_-]+", lower))
        if "flash" in tokens:
            return "gemini-flash"
        if tokens & {"pro", "neon", "helium"}:
            return "gemini-pro"
        return "gemini"
    if "claude" in lower or "gpt" in lower:
        return "claude"
    slug = re.sub(r"[^a-z0-9]+", "-", lower).strip("-")
    return slug or None


def parse_pct(raw):
    text = (raw or "").strip().rstrip("%").strip()
    try:
        val = float(text)
    except ValueError:
        return None
    if not (0.0 <= val <= 100.0):
        return None
    return int(val) if val.is_integer() else round(val, 2)


def parse_iso_timestamp(raw):
    text = (raw or "").strip()
    if not text or not ISO_RE.match(text):
        return None
    try:
        datetime.fromisoformat(text.replace("Z", "+00:00"))
        return text
    except ValueError:
        return None


def parse_agy_usage_tsv(text):
    pools = {}
    for line in clean_text(text).splitlines():
        line = line.strip()
        if not line or line.lower().startswith("quota:"):
            continue
        parts = [p.strip() for p in line.split("\t")]
        if len(parts) < 4:
            continue
        label, window_raw, pct_raw, resets_raw = parts[0], parts[1], parts[2], parts[3]
        key = pool_key_from_label(label)
        if not key:
            continue
        pct = parse_pct(pct_raw)
        resets_at = parse_iso_timestamp(resets_raw)
        if pct is None or resets_at is None:
            continue
        win_lower = window_raw.lower()
        entry = pools.setdefault(
            key,
            {
                "weekly_remaining_pct": None,
                "weekly_resets_at": None,
                "five_hour_remaining_pct": None,
                "five_hour_resets_at": None,
            },
        )
        if "weekly" in win_lower:
            entry["weekly_remaining_pct"] = pct
            entry["weekly_resets_at"] = resets_at
        elif "five hour" in win_lower or "5 hour" in win_lower or "5-hour" in win_lower or "five_hour" in win_lower:
            entry["five_hour_remaining_pct"] = pct
            entry["five_hour_resets_at"] = resets_at
    return {k: v for k, v in pools.items() if v["weekly_remaining_pct"] is not None or v["five_hour_remaining_pct"] is not None}


def sanitize_agy_email(raw):
    if not isinstance(raw, str):
        return None
    text = raw.strip().lower()
    if not text or len(text) > 254 or SECRET_LIKE_RE.search(text) or not EMAIL_RE.fullmatch(text):
        return None
    return text


def sanitize_agy_subject(raw):
    if not isinstance(raw, str):
        return None
    text = raw.strip()
    if not text or SECRET_LIKE_RE.search(text) or not SAFE_SUBJECT_RE.fullmatch(text):
        return None
    return text


def collect_orca_agy_identity():
    empty = {
        "account_email": None,
        "account_subject": None,
        "account_key": None,
        "saved_account_keys": [],
        "saved_accounts_known": False,
    }
    orca_bin = resolve_bin("HOST_TELEMETRY_ORCA", "orca")
    if not orca_bin:
        return empty
    rc, out, _ = run_cmd([orca_bin, "account", "list", "--json"], unset_ssh=False)
    if rc != 0 or not out.strip():
        return empty
    try:
        data = json.loads(out)
    except ValueError:
        return empty
    if not isinstance(data, dict) or data.get("ok") is False:
        return empty
    result = data.get("result")
    agy = result.get("antigravity") if isinstance(result, dict) else None
    if not isinstance(agy, dict):
        return empty
    raw_accounts = agy.get("accounts")
    saved_accounts_known = isinstance(raw_accounts, list)
    accounts = raw_accounts if saved_accounts_known else []
    by_id = {}
    by_email = {}
    saved_keys = []
    seen_keys = set()
    for acct in accounts:
        if not isinstance(acct, dict):
            continue
        sub = sanitize_agy_subject(acct.get("subject"))
        em = sanitize_agy_email(acct.get("email"))
        key = sub or em
        entry = {"subject": sub, "email": em, "key": key}
        acct_id = acct.get("id")
        if isinstance(acct_id, str) and acct_id.strip():
            by_id[acct_id.strip()] = entry
        if em and em not in by_email:
            by_email[em] = entry
        if key and key not in seen_keys:
            seen_keys.add(key)
            saved_keys.append(key)
    current = agy.get("currentAccount") if isinstance(agy.get("currentAccount"), dict) else {}
    cur_sub = sanitize_agy_subject(current.get("subject"))
    cur_em = sanitize_agy_email(current.get("email"))
    active_id = agy.get("activeAccountId") or agy.get("selectedAccountId")
    matched = by_id.get(active_id.strip()) if isinstance(active_id, str) and active_id.strip() else None
    if matched is None and cur_em:
        matched = by_email.get(cur_em)
    if matched is not None:
        same_email = bool(matched["email"] and cur_em and matched["email"] == cur_em)
        same_subject = bool(matched["subject"] and cur_sub and matched["subject"] == cur_sub)
        account_subject = matched["subject"] or (cur_sub if same_email else None)
        account_email = matched["email"] or (cur_em if same_subject else None)
    else:
        account_subject = cur_sub
        account_email = cur_em
    account_key = account_subject or account_email
    return {
        "account_email": account_email,
        "account_subject": account_subject,
        "account_key": account_key,
        "saved_account_keys": saved_keys,
        "saved_accounts_known": saved_accounts_known,
    }


def collect_agy():
    identity = collect_orca_agy_identity()
    agy_wrapper = os.path.join(DOTFILES, "bin", "agy") if DOTFILES else None
    agy_bin = resolve_bin("HOST_TELEMETRY_AGY", "agy", fallback_wrapper=agy_wrapper)
    if not agy_bin:
        out = {
            "installed": False,
            "signed_in": False,
            "account_id_hash": None,
            "account_email": identity["account_email"],
            "account_subject": identity["account_subject"],
            "account_key": identity["account_key"],
            "pools": {},
            "usage_ok": False,
        }
        if identity["saved_accounts_known"]:
            out["saved_account_keys"] = identity["saved_account_keys"]
        return out
    rc_status, out_status, err_status = run_cmd([agy_bin, "login", "--status"], unset_ssh=True)
    combined = clean_text(out_status + "\n" + err_status)
    lower = combined.lower()
    if rc_status == 142:
        signed_in = None
        account_hash = None
    elif (
        rc_status == 0
        and ("signed in" in lower or "logged in" in lower)
        and "not signed in" not in lower
        and "not logged in" not in lower
    ):
        signed_in = True
        match = EMAIL_RE.search(combined)
        if match:
            account_hash = hashlib.sha256(match.group(0).strip().lower().encode("utf-8")).hexdigest()[:12]
        elif identity["account_email"]:
            account_hash = hashlib.sha256(identity["account_email"].encode("utf-8")).hexdigest()[:12]
        else:
            account_hash = None
    else:
        signed_in = False
        account_hash = None

    pools = {}
    usage_ok = False
    if signed_in is True:
        rc_usage, out_usage, _ = run_cmd([agy_bin, "usage"], unset_ssh=True)
        if rc_usage == 0:
            pools = parse_agy_usage_tsv(out_usage)
            usage_ok = bool(pools)

    out = {
        "installed": True,
        "signed_in": signed_in,
        "account_id_hash": account_hash,
        "account_email": identity["account_email"],
        "account_subject": identity["account_subject"],
        "account_key": identity["account_key"],
        "pools": pools,
        "usage_ok": usage_ok,
    }
    if identity["saved_accounts_known"]:
        out["saved_account_keys"] = identity["saved_account_keys"]
    return out


def sanitize_auth_method(raw):
    if not isinstance(raw, str):
        return None
    text = raw.strip()
    if not text or SECRET_LIKE_RE.search(text) or "@" in text or not SAFE_METHOD_RE.match(text):
        return None
    return text


def sanitize_expires_at(raw):
    if isinstance(raw, (int, float)) and not isinstance(raw, bool):
        ts = float(raw)
        if ts > 10_000_000_000:
            ts = ts / 1000.0
        try:
            return iso_utc(datetime.fromtimestamp(ts, tz=timezone.utc))
        except (OSError, OverflowError, ValueError):
            return None
    if isinstance(raw, str):
        return parse_iso_timestamp(raw)
    return None


def collect_claude():
    claude_bin = resolve_bin("HOST_TELEMETRY_CLAUDE", "claude")
    if not claude_bin:
        return {
            "installed": False,
            "logged_in": False,
            "auth_method": None,
            "expires_at": None,
        }
    rc, out, _ = run_cmd([claude_bin, "auth", "status"], unset_ssh=False)
    if rc == 142:
        return {
            "installed": True,
            "logged_in": None,
            "auth_method": None,
            "expires_at": None,
        }
    logged_in = False
    auth_method = None
    expires_at = None
    text = clean_text(out).strip()
    data = None
    if text:
        try:
            data = json.loads(text)
        except ValueError:
            start, end = text.find("{"), text.rfind("}")
            if start >= 0 and end > start:
                try:
                    data = json.loads(text[start : end + 1])
                except ValueError:
                    data = None
    if isinstance(data, dict):
        if isinstance(data.get("loggedIn"), bool):
            logged_in = data["loggedIn"]
        elif isinstance(data.get("logged_in"), bool):
            logged_in = data["logged_in"]
        else:
            logged_in = rc == 0
        auth_method = sanitize_auth_method(data.get("authMethod") or data.get("auth_method"))
        expires_at = sanitize_expires_at(
            data.get("loginExpiresAt") or data.get("expiresAt") or data.get("expires_at")
        )
    else:
        logged_in = rc == 0
    return {
        "installed": True,
        "logged_in": logged_in,
        "auth_method": auth_method,
        "expires_at": expires_at,
    }


def collect_orca():
    checked_at = iso_utc()
    orca_bin = resolve_bin("HOST_TELEMETRY_ORCA", "orca")
    if not orca_bin:
        return {"alive": False, "version": None, "checked_at": checked_at}
    rc, out, _ = run_cmd([orca_bin, "--version"], unset_ssh=False)
    match = VERSION_RE.search(clean_text(out)) if rc == 0 else None
    return {
        "alive": rc == 0,
        "version": match.group(0) if match else None,
        "checked_at": checked_at,
    }


def _resolve_pg_data_dir():
    configured = (os.environ.get("HOST_TELEMETRY_PG_DATA_DIR") or "").strip()
    if configured:
        return configured
    for candidate in ("/var/lib/postgresql", "/var/lib/pgsql"):
        if os.path.isdir(candidate):
            return candidate
    return None


def _pg_common_args():
    args = []
    pg_host = (os.environ.get("HOST_TELEMETRY_PG_HOST") or "").strip()
    pg_port = (os.environ.get("HOST_TELEMETRY_PG_PORT") or "").strip()
    if pg_host and not pg_host.startswith("-"):
        args.extend(["-h", pg_host])
    if pg_port.isdigit() and 1 <= int(pg_port) <= 65535:
        args.extend(["-p", pg_port])
    return args


def _pg_server_present(systemctl_bin):
    if not systemctl_bin:
        return False
    rc_show, out_show, _ = run_cmd(
        [systemctl_bin, "show", "--property=LoadState,ActiveState,UnitFileState", "postgresql.service"],
        unset_ssh=False,
    )
    props = {}
    if rc_show == 0:
        for line in clean_text(out_show).splitlines():
            if "=" in line:
                k, _, v = line.partition("=")
                props[k.strip()] = v.strip().lower()
    if props:
        if props.get("LoadState") != "loaded":
            return False
        active_state = props.get("ActiveState") or ""
        unit_file_state = props.get("UnitFileState") or ""
        if active_state in ("active", "activating", "reloading", "failed"):
            return True
        return unit_file_state in ("enabled", "enabled-runtime", "alias", "indirect", "generated")
    rc_act, _, _ = run_cmd([systemctl_bin, "is-active", "postgresql"], unset_ssh=False)
    if rc_act == 0:
        return True
    rc_en, out_en, _ = run_cmd([systemctl_bin, "is-enabled", "postgresql"], unset_ssh=False)
    first_en = (clean_text(out_en).splitlines() or [""])[0].strip().lower()
    return rc_en == 0 and first_en in ("enabled", "enabled-runtime", "alias", "indirect", "generated")


def _parse_pg_conn_output(out_psql):
    lines = [ln.strip() for ln in clean_text(out_psql).splitlines() if ln.strip()]
    if not lines:
        return None
    parts = lines[-1].split(",")
    if len(parts) == 2 and parts[0].strip().isdigit() and parts[1].strip().isdigit():
        nb = int(parts[0].strip())
        mc = int(parts[1].strip())
        if mc > 0:
            return nb, mc, round((nb * 100.0) / mc, 1)
    return None


def collect_postgres():
    explicit = any(
        (os.environ.get(k) or "").strip()
        for k in (
            "HOST_TELEMETRY_PG_ENABLED",
            "HOST_TELEMETRY_PG_ISREADY",
            "HOST_TELEMETRY_PSQL",
            "HOST_TELEMETRY_PG_HOST",
            "HOST_TELEMETRY_PG_PORT",
            "HOST_TELEMETRY_PG_DATA_DIR",
        )
    )
    if (os.environ.get("HOST_TELEMETRY_PG_ENABLED") or "").strip() == "0":
        return {"enabled": False}
    if not explicit:
        systemctl_bin = resolve_bin("HOST_TELEMETRY_SYSTEMCTL", "systemctl")
        if not _pg_server_present(systemctl_bin):
            return {"enabled": False}
    pg_isready_bin = resolve_bin("HOST_TELEMETRY_PG_ISREADY", "pg_isready")

    common_args = _pg_common_args()
    if pg_isready_bin:
        rc_ready, _, _ = run_cmd([pg_isready_bin, *common_args], unset_ssh=False)
        ready = rc_ready == 0
    else:
        rc_ready = 127
        ready = False

    numbackends = None
    max_connections = None
    conn_used_pct = None
    conn_ok = False
    if ready:
        psql_bin = resolve_bin("HOST_TELEMETRY_PSQL", "psql")
        if psql_bin:
            query = (
                "SELECT COALESCE(SUM(numbackends), 0), "
                "COALESCE((SELECT setting::int FROM pg_settings WHERE name = 'max_connections'), 0) "
                "FROM pg_stat_database;"
            )
            pg_user = (os.environ.get("HOST_TELEMETRY_PG_USER") or os.environ.get("PGUSER") or "postgres").strip()
            pg_db = (os.environ.get("HOST_TELEMETRY_PG_DB") or os.environ.get("PGDATABASE") or "postgres").strip()
            psql_args = [*common_args]
            if pg_user and not pg_user.startswith("-"):
                psql_args.extend(["-U", pg_user])
            if pg_db and not pg_db.startswith("-"):
                psql_args.extend(["-d", pg_db])
            tail_args = ["-X", "-t", "-A", "-F", ",", "-c", query]
            rc_psql, out_psql, _ = run_cmd([psql_bin, *psql_args, *tail_args], unset_ssh=False)
            parsed = _parse_pg_conn_output(out_psql) if rc_psql == 0 else None
            if (
                parsed is None
                and not (os.environ.get("HOST_TELEMETRY_PG_HOST") or "").strip()
                and pg_user == "postgres"
            ):
                sudo_bin = resolve_bin("HOST_TELEMETRY_SUDO", "sudo")
                if sudo_bin:
                    sudo_args = [sudo_bin, "-n", "-u", "postgres", psql_bin, *common_args]
                    if pg_db and not pg_db.startswith("-"):
                        sudo_args.extend(["-d", pg_db])
                    rc_sudo, out_sudo, _ = run_cmd([*sudo_args, *tail_args], unset_ssh=False)
                    parsed = _parse_pg_conn_output(out_sudo) if rc_sudo == 0 else None
            if parsed is not None:
                numbackends, max_connections, conn_used_pct = parsed
                conn_ok = True

    data_dir = _resolve_pg_data_dir()
    disk_free_kb = None
    disk_free_gb = None
    disk_ok = False
    if data_dir and os.path.exists(data_dir):
        try:
            usage = shutil.disk_usage(data_dir)
            disk_free_kb = int(usage.free // 1024)
            disk_free_gb = round(usage.free / (1024 ** 3), 1)
            disk_ok = True
        except OSError:
            disk_ok = False

    return {
        "enabled": True,
        "ready": ready,
        "pg_isready_rc": rc_ready,
        "numbackends": numbackends,
        "max_connections": max_connections,
        "conn_used_pct": conn_used_pct,
        "conn_ok": conn_ok,
        "disk_ok": disk_ok,
        "disk_free_kb": disk_free_kb,
        "disk_free_gb": disk_free_gb,
    }


def _split_units(raw):
    items = []
    for tok in re.split(r"[\s,]+", raw or ""):
        unit = tok.strip()
        if unit and SAFE_UNIT_RE.match(unit) and not unit.startswith("-"):
            items.append(unit)
    return items


def _discover_user_units():
    configured = (os.environ.get("HOST_TELEMETRY_SYSTEMD_UNITS") or "").strip()
    if configured:
        return _split_units(configured)
    xdg = os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.path.expanduser("~"), ".config")
    pattern = os.path.join(xdg, "systemd", "user", "dotfiles-*.timer")
    units = []
    for path in sorted(glob.glob(pattern)):
        name = os.path.basename(path)
        if SAFE_UNIT_RE.match(name):
            units.append(name)
    return units


def _safe_systemd_token(raw, fallback="unknown"):
    low = (raw or "").strip().lower()
    if low and SAFE_STATE_RE.match(low):
        return low
    return fallback


def _probe_systemd_unit(systemctl_bin, unit, scope):
    if not systemctl_bin:
        return {"unit": unit, "scope": scope, "load": "unknown", "active": "missing", "result": "unknown", "ok": False}
    prefix = [systemctl_bin, "--user"] if scope == "user" else [systemctl_bin]
    rc_show, out_show, _ = run_cmd(
        [*prefix, "show", "--property=LoadState,Type,ActiveState,Result", unit],
        unset_ssh=False,
    )
    props = {}
    if rc_show == 0:
        for line in clean_text(out_show).splitlines():
            if "=" in line:
                k, _, v = line.partition("=")
                props[k.strip()] = v.strip()
    if props:
        load_state = _safe_systemd_token(props.get("LoadState"), "unknown")
        unit_type = _safe_systemd_token(props.get("Type"), "unknown")
        active_state = _safe_systemd_token(props.get("ActiveState"), "unknown")
        result_state = _safe_systemd_token(props.get("Result"), "unknown")
        if load_state != "loaded":
            ok = False
        elif unit.endswith(".timer"):
            ok = active_state == "active"
        elif unit.endswith(".service") and unit_type == "oneshot":
            ok = active_state in ("active", "activating") or (active_state == "inactive" and result_state == "success")
        else:
            ok = active_state == "active"
        return {
            "unit": unit,
            "scope": scope,
            "load": load_state,
            "active": active_state,
            "result": result_state,
            "ok": ok,
        }

    rc_act, out_act, _ = run_cmd([*prefix, "is-active", unit], unset_ssh=False)
    if rc_act == 142:
        state = "timeout"
    else:
        first = (clean_text(out_act).splitlines() or [""])[0]
        state = _safe_systemd_token(first, "error" if rc_act != 0 else "unknown")
    ok = rc_act == 0 and state == "active"
    return {
        "unit": unit,
        "scope": scope,
        "load": "unknown",
        "active": state,
        "result": "unknown",
        "ok": ok,
    }


def collect_systemd():
    user_units = _discover_user_units()
    sys_units = _split_units(os.environ.get("HOST_TELEMETRY_SYSTEMD_SYSTEM_UNITS") or "")
    if not user_units and not sys_units:
        return {"available": bool(resolve_bin("HOST_TELEMETRY_SYSTEMCTL", "systemctl")), "ok": True, "units": []}
    systemctl_bin = resolve_bin("HOST_TELEMETRY_SYSTEMCTL", "systemctl")
    results = []
    for unit in user_units:
        results.append(_probe_systemd_unit(systemctl_bin, unit, "user"))
    for unit in sys_units:
        results.append(_probe_systemd_unit(systemctl_bin, unit, "system"))
    return {
        "available": bool(systemctl_bin),
        "ok": all(r["ok"] for r in results),
        "units": results,
    }


def _parse_swap_to_gb(text):
    m = re.search(r"\bused\s*=\s*([0-9]+(?:\.[0-9]+)?)\s*([KMGTP]?)(?=\s|$)", text or "", re.I)
    if not m:
        return None
    val = float(m.group(1))
    unit = (m.group(2) or "M").upper()
    scale = {"K": 1 / (1024 * 1024), "M": 1 / 1024, "G": 1.0, "T": 1024.0, "P": 1024.0 * 1024.0}
    return round(val * scale.get(unit, 1 / 1024), 1)


def _inspect_memory_processes(ps_bin):
    fseventsd_kb = 0
    jvm_daemons = 0
    gradle_wrapper_active = False
    xcode_build_active = False
    if not ps_bin:
        return fseventsd_kb // 1024, jvm_daemons, gradle_wrapper_active, xcode_build_active
    rc, out, _ = run_cmd([ps_bin, "-awwxo", "pid=,rss=,args="], unset_ssh=False)
    if rc != 0:
        return 0, 0, False, False
    self_pid = os.getpid()
    inspectors = {"grep", "egrep", "fgrep", "rg", "awk", "sed", "vim", "less", "cat"}
    non_jvm_wrappers = inspectors | {"sh", "bash", "zsh", "python", "python3"}
    for line in out.splitlines():
        parts = line.split(None, 2)
        if len(parts) < 3 or not parts[0].isdigit():
            continue
        pid = int(parts[0])
        if pid == self_pid:
            continue
        rss_kb = int(parts[1]) if parts[1].isdigit() else 0
        args = parts[2].strip()
        if not args:
            continue
        exe = args.split()[0]
        exe_base = os.path.basename(exe)
        if exe_base in inspectors:
            continue
        if exe_base == "fseventsd":
            fseventsd_kb += rss_kb
        if re.search(r"(?:^|[\s/.])GradleWrapperMain(?:\s|$)", args):
            gradle_wrapper_active = True
        if exe_base not in non_jvm_wrappers and re.search(
            r"(?:^|[\s/.])(?:GradleDaemon|KotlinCompileDaemon)(?:\s|$)", args
        ):
            jvm_daemons += 1
        if (
            exe_base in {"xcodebuild", "xctest", "build-and-test.sh"}
            or re.search(r"(?:^|[\s/])build-and-test\.sh(?:\s|$)", args)
            or re.search(r"(?:^|[\s/])xcodebuild(?:\s|$)", args)
            or re.search(r"(?:^|[\s/])simctl\s+(?:boot|install|launch|spawn|io|erase)\b", args)
        ):
            xcode_build_active = True
    idle_jvm = 0 if gradle_wrapper_active else jvm_daemons
    return fseventsd_kb // 1024, idle_jvm, gradle_wrapper_active, xcode_build_active


def _count_booted_simulators():
    if OS_NAME != "Darwin":
        return 0
    xcrun_bin = resolve_bin("HOST_TELEMETRY_XCRUN", "xcrun")
    if not xcrun_bin:
        return 0
    rc, out, _ = run_cmd([xcrun_bin, "simctl", "list", "devices", "booted", "-j"], unset_ssh=False)
    if rc != 0 or not out.strip():
        return 0
    try:
        data = json.loads(out)
        devices = data.get("devices") if isinstance(data, dict) else {}
        if not isinstance(devices, dict):
            return 0
        count = 0
        for group in devices.values():
            if not isinstance(group, list):
                continue
            for dev in group:
                if isinstance(dev, dict) and str(dev.get("state") or "").lower() == "booted":
                    count += 1
        return count
    except ValueError:
        return 0


def _pid_alive(pid):
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except PermissionError:
        return True
    except ProcessLookupError:
        return False
    except OSError:
        return False


def _count_dead_heavy_gate_slots():
    root = (
        os.environ.get("HOST_TELEMETRY_HEAVY_GATE_DIR")
        or os.environ.get("HEAVY_GATE_STATE_DIR")
        or os.path.join(os.path.expanduser("~"), ".cache", "heavy-gate")
    )
    if not os.path.isdir(root):
        return 0
    dead = 0
    try:
        for entry in os.scandir(root):
            if not entry.name.startswith("slot-") or entry.is_symlink() or not entry.is_dir(follow_symlinks=False):
                continue
            pid_file = os.path.join(entry.path, "pid")
            if not os.path.isfile(pid_file):
                continue
            try:
                raw = open(pid_file, encoding="utf-8").read(32).strip()
            except OSError:
                continue
            if not raw.isdigit():
                continue
            pid = int(raw)
            if pid > 0 and not _pid_alive(pid):
                dead += 1
    except OSError:
        return 0
    return dead


def _memory_alerts(mempct, swapused_gb, memfree_gb, fseventsd_mb, host_name):
    alerts = []
    if mempct is not None and mempct < 25:
        alerts.append(f"low_mempct: {mempct}% free (< 25%)")
    elif mempct is not None and mempct < 35:
        pressure_parts = []
        if swapused_gb is not None and swapused_gb >= 6:
            pressure_parts.append(f"swap {swapused_gb} GB >= 6 GB")
        if memfree_gb is not None and memfree_gb < 4:
            pressure_parts.append(f"memfree {memfree_gb} GB < 4 GB")
        if pressure_parts:
            alerts.append(f"low_mempct: {mempct}% free (< 35% with {', '.join(pressure_parts)})")
    if swapused_gb is not None:
        if swapused_gb >= 12:
            alerts.append(f"high_swap: {swapused_gb} GB used (>= 12 GB)")
        elif swapused_gb >= 8 and mempct is not None and mempct < 50:
            alerts.append(f"high_swap: {swapused_gb} GB used (>= 8 GB with {mempct}% free < 50%)")
    if fseventsd_mb > 4096:
        alerts.append(f"fseventsd_leak: {fseventsd_mb} MB (> 4096 MB); run: ssh -t {host_name} 'sudo killall fseventsd'")
    return alerts


def collect_memory():
    memfree_gb = None
    memtotal_gb = None
    mempct = None
    swapused_gb = None
    if OS_NAME == "Darwin":
        sysctl_bin = resolve_bin("HOST_TELEMETRY_SYSCTL", "sysctl")
        if sysctl_bin:
            rc, out, _ = run_cmd([sysctl_bin, "-n", "hw.memsize"], unset_ssh=False)
            if rc == 0 and out.strip().isdigit():
                memtotal_gb = round(int(out.strip()) / (1024 ** 3), 1)
            rc, out, _ = run_cmd([sysctl_bin, "vm.swapusage"], unset_ssh=False)
            if rc == 0:
                swapused_gb = _parse_swap_to_gb(out)
        vm_bin = resolve_bin("HOST_TELEMETRY_VM_STAT", "vm_stat")
        if vm_bin:
            rc, out, _ = run_cmd([vm_bin], unset_ssh=False)
            if rc == 0:
                ps_match = re.search(r"page size of (\d+) bytes", out)
                if ps_match:
                    page_size = int(ps_match.group(1))
                    pages = 0
                    for label in ("Pages free", "Pages inactive", "Pages speculative"):
                        m = re.search(r"^" + label + r":\s+(\d+)", out, re.M)
                        if m:
                            pages += int(m.group(1))
                    memfree_gb = round((pages * page_size) / (1024 ** 3), 1)
        mp_bin = resolve_bin("HOST_TELEMETRY_MEMORY_PRESSURE", "memory_pressure")
        if mp_bin:
            rc, out, _ = run_cmd([mp_bin, "-Q"], unset_ssh=False)
            if rc == 0:
                m = re.search(r"free percentage:\s*([0-9]+(?:\.[0-9]+)?)%", out, re.I)
                if m:
                    val = float(m.group(1))
                    mempct = int(val) if val.is_integer() else round(val, 1)
    else:
        meminfo_path = os.environ.get("HOST_TELEMETRY_MEMINFO") or "/proc/meminfo"
        try:
            with open(meminfo_path, encoding="utf-8") as handle:
                kv = {
                    m.group(1): int(m.group(2))
                    for m in re.finditer(r"^([A-Za-z_]+):\s+(\d+)", handle.read(), re.M)
                }
            if kv.get("MemTotal", 0) > 0:
                total_kb = kv["MemTotal"]
                memtotal_gb = round(total_kb / 1048576, 1)
                if "MemAvailable" in kv:
                    avail_kb = kv["MemAvailable"]
                    memfree_gb = round(avail_kb / 1048576, 1)
                    pct_val = round((avail_kb * 100.0) / total_kb, 1)
                    mempct = int(pct_val) if pct_val.is_integer() else pct_val
            if "SwapTotal" in kv and "SwapFree" in kv:
                swapused_gb = round(max(0, kv["SwapTotal"] - kv["SwapFree"]) / 1048576, 1)
        except OSError:
            pass

    ps_bin = resolve_bin("HOST_TELEMETRY_PS", "ps")
    fseventsd_mb, idle_jvm, gradle_active, xcode_active = _inspect_memory_processes(ps_bin)
    booted_sims = _count_booted_simulators()
    idle_sims = 0 if xcode_active else booted_sims
    dead_slots = _count_dead_heavy_gate_slots()

    host_name = (os.environ.get("HOST_TELEMETRY_HOSTNAME") or socket.gethostname().split(".")[0] or "localhost").strip()
    alerts = _memory_alerts(mempct, swapused_gb, memfree_gb, fseventsd_mb, host_name)

    return {
        "memfree_gb": memfree_gb,
        "memtotal_gb": memtotal_gb,
        "mempct": mempct,
        "swapused_gb": swapused_gb,
        "fseventsd_mb": fseventsd_mb,
        "idle_jvm_daemons": idle_jvm,
        "gradle_wrapper_active": gradle_active,
        "booted_simulators": booted_sims,
        "idle_simulators": idle_sims,
        "xcode_build_active": xcode_active,
        "dead_heavy_gate_slots": dead_slots,
        "status": "fail" if alerts else "ok",
        "alerts": alerts,
    }


def write_atomic(path, payload):
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=parent, prefix=".host-telemetry.")
    try:
        os.chmod(tmp, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, indent=2, sort_keys=False)
            handle.write("\n")
        os.replace(tmp, path)
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def main():
    now_dt = datetime.now(timezone.utc)
    payload = {
        "schema": 1,
        "generated_at": iso_utc(now_dt),
        "generated_at_epoch": int(now_dt.timestamp()),
        "agy": collect_agy(),
        "claude": collect_claude(),
        "orca": collect_orca(),
        "memory": collect_memory(),
    }
    if OS_NAME == "Linux":
        payload["postgres"] = collect_postgres()
        payload["systemd"] = collect_systemd()
    try:
        write_atomic(OUT_PATH, payload)
    except OSError as exc:
        print(f"host-telemetry: failed to write {OUT_PATH}: {exc.strerror}", file=sys.stderr)
        return 2
    return 0


sys.exit(main())
PY
