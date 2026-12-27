#!/usr/bin/env bash
# Collect local host auth and quota telemetry inside the GUI session (unlocked keychain)
# and atomically write sanitized JSON to ~/.local/state/agent-team/host-telemetry.json.
# Never writes tokens, passwords, raw credential strings, or email addresses.
#
# Usage: host-telemetry.sh [--out <path>] [--print-launchagent]
#        host-telemetry.sh [--print-systemd-service | --print-systemd-timer]
#        host-telemetry.sh [-h | --help]
#
# Env:
#   HOST_TELEMETRY_FILE      output JSON path (default ${XDG_STATE_HOME:-~/.local/state}/agent-team/host-telemetry.json)
#   HOST_TELEMETRY_CONFIG    optional config JSON path (default ${XDG_CONFIG_HOME:-~/.config}/agent-team/host-telemetry.json)
#   HOST_TELEMETRY_TIMEOUT   per-command timeout in seconds (default 20)
#   HOST_TELEMETRY_OS        OS override (default uname -s / platform.system, for tests)
#   HOST_TELEMETRY_AGY       agy binary override (for tests)
#   HOST_TELEMETRY_CLAUDE    claude binary override (for tests)
#   HOST_TELEMETRY_ORCA      orca binary override (for tests)
#   HOST_TELEMETRY_PG_ISREADY pg_isready binary override (for tests)
#   HOST_TELEMETRY_PSQL      psql binary override (for tests)
#   HOST_TELEMETRY_PG_HOST   optional Postgres host or socket dir (never a URL or credentials)
#   HOST_TELEMETRY_PG_PORT   optional Postgres port (1-65535)
#   HOST_TELEMETRY_PG_DATA_DIR optional Postgres data directory for disk free check
#   HOST_TELEMETRY_SYSTEMCTL systemctl binary override (for tests)
#   HOST_TELEMETRY_SYSTEMD_UNITS space or comma separated systemd units (prefix system: for system scope)
#   DOTFILES_DIR             dotfiles root for printed scheduler templates (default ~/dotfiles)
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
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime, timezone

OUT_PATH = os.environ["HOST_TELEMETRY_OUT"]
TIMEOUT = int(os.environ.get("HOST_TELEMETRY_TIMEOUT", "20"))
DOTFILES = os.environ.get("HOST_TELEMETRY_DOTFILES", "")
CONFIG_PATH = os.environ.get(
    "HOST_TELEMETRY_CONFIG",
    os.path.join(os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config"), "agent-team", "host-telemetry.json"),
)
HOST_OS = os.environ.get("HOST_TELEMETRY_OS") or platform.system()

ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
EMAIL_RE = re.compile(r"[^\s@<>()]+@[^\s@<>()]+")
VERSION_RE = re.compile(r"[0-9]+(?:\.[0-9]+)+")
ISO_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$")
SAFE_METHOD_RE = re.compile(r"^[A-Za-z0-9._-]{1,40}$")
SAFE_PG_HOST_RE = re.compile(r"^(?:/[A-Za-z0-9._/-]+|[A-Za-z0-9][A-Za-z0-9._-]*)$")
SAFE_UNIT_RE = re.compile(r"^[A-Za-z0-9@._:-]{1,128}$")
SAFE_STATE_RE = re.compile(r"^[A-Za-z0-9._-]{1,32}$")
SECRET_LIKE_RE = re.compile(r"(?:gh[a-z]_|github_pat_|sk-|xox[a-z]-|AKIA|ya29\.|eyJ|bearer\s+)", re.I)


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


def collect_agy():
    agy_wrapper = os.path.join(DOTFILES, "bin", "agy") if DOTFILES else None
    agy_bin = resolve_bin("HOST_TELEMETRY_AGY", "agy", fallback_wrapper=agy_wrapper)
    if not agy_bin:
        return {
            "installed": False,
            "signed_in": False,
            "account_id_hash": None,
            "pools": {},
            "usage_ok": False,
        }
    rc_status, out_status, err_status = run_cmd([agy_bin, "login", "--status"], unset_ssh=True)
    combined = clean_text(out_status + "\n" + err_status)
    lower = combined.lower()
    if rc_status == 142:
        signed_in = None
        account_hash = None
    elif rc_status == 0 and ("signed in" in lower or "logged in" in lower) and "not signed in" not in lower:
        signed_in = True
        match = EMAIL_RE.search(combined)
        if match:
            account_hash = hashlib.sha256(match.group(0).strip().lower().encode("utf-8")).hexdigest()[:12]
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

    return {
        "installed": True,
        "signed_in": signed_in,
        "account_id_hash": account_hash,
        "pools": pools,
        "usage_ok": usage_ok,
    }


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


def load_config():
    if not CONFIG_PATH or not os.path.isfile(CONFIG_PATH):
        return {}
    try:
        with open(CONFIG_PATH, encoding="utf-8") as handle:
            data = json.load(handle)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def split_words(raw):
    if isinstance(raw, list):
        return [str(item).strip() for item in raw if str(item).strip()]
    if isinstance(raw, str):
        return [w for w in re.split(r"[\s,]+", raw) if w]
    return []


def safe_pg_args(cfg):
    host = os.environ.get("HOST_TELEMETRY_PG_HOST")
    if host is None:
        host = cfg.get("pg_host")
    port = os.environ.get("HOST_TELEMETRY_PG_PORT")
    if port is None:
        port = cfg.get("pg_port")
    args = []
    if isinstance(host, str):
        host = host.strip()
        if host:
            if "://" in host or "@" in host or not SAFE_PG_HOST_RE.match(host):
                return None, "invalid_config"
            args.extend(["-h", host])
    if port is not None and str(port).strip():
        port_s = str(port).strip()
        if not port_s.isdigit() or not (1 <= int(port_s) <= 65535):
            return None, "invalid_config"
        args.extend(["-p", port_s])
    return args, None


def collect_postgres(cfg):
    pg_isready_bin = resolve_bin("HOST_TELEMETRY_PG_ISREADY", "pg_isready")
    psql_bin = resolve_bin("HOST_TELEMETRY_PSQL", "psql")
    pg_args, cfg_err = safe_pg_args(cfg)

    explicit_dir = os.environ.get("HOST_TELEMETRY_PG_DATA_DIR")
    if explicit_dir is None:
        raw_cfg_dir = cfg.get("pg_data_dir")
        explicit_dir = raw_cfg_dir if isinstance(raw_cfg_dir, str) else None
    if explicit_dir:
        explicit_dir = explicit_dir.strip() or None

    data_dir = None
    data_disk_free_gb = None
    if explicit_dir:
        if os.path.isdir(explicit_dir):
            data_dir = explicit_dir
            data_disk_status = "ok"
        else:
            data_disk_status = "missing"
    else:
        for candidate in ("/var/lib/postgresql", "/var/lib/pgsql"):
            if os.path.isdir(candidate):
                data_dir = candidate
                break
        data_disk_status = "ok" if data_dir else "not_configured"

    if data_dir:
        try:
            usage = shutil.disk_usage(data_dir)
            data_disk_free_gb = round(usage.free / (1024 ** 3), 1)
        except OSError:
            data_disk_status = "error"

    configured = bool(
        os.environ.get("HOST_TELEMETRY_PG_ISREADY")
        or os.environ.get("HOST_TELEMETRY_PG_HOST")
        or os.environ.get("HOST_TELEMETRY_PG_PORT")
        or explicit_dir
        or cfg.get("pg_host")
        or cfg.get("pg_port")
    )

    if cfg_err:
        return {
            "installed": bool(pg_isready_bin),
            "ready": False,
            "status": "error",
            "connections_used": None,
            "max_connections": None,
            "connection_slot_pct": None,
            "data_disk_free_gb": data_disk_free_gb,
            "data_disk_status": data_disk_status,
        }

    if not pg_isready_bin:
        return {
            "installed": False,
            "ready": False if configured else None,
            "status": "missing",
            "connections_used": None,
            "max_connections": None,
            "connection_slot_pct": None,
            "data_disk_free_gb": data_disk_free_gb,
            "data_disk_status": data_disk_status,
        }

    rc_ready, _, _ = run_cmd([pg_isready_bin, *pg_args], unset_ssh=False)
    if rc_ready == 0:
        ready = True
        status = "ready"
    elif rc_ready == 142:
        ready = False
        status = "timeout"
    else:
        ready = False
        status = "not_ready"

    conn_used = None
    max_conn = None
    conn_pct = None
    if ready and psql_bin:
        sql = "SELECT COALESCE((SELECT sum(numbackends) FROM pg_stat_database), 0), current_setting('max_connections')::int;"
        rc_sql, out_sql, _ = run_cmd(
            [psql_bin, *pg_args, "-X", "-A", "-t", "-F", ",", "-v", "ON_ERROR_STOP=1", "-c", sql],
            unset_ssh=False,
        )
        if rc_sql == 0:
            for line in clean_text(out_sql).splitlines():
                parts = [p.strip() for p in line.strip().split(",")]
                if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
                    used_val = int(parts[0])
                    max_val = int(parts[1])
                    if max_val > 0:
                        conn_used = used_val
                        max_conn = max_val
                        conn_pct = round(used_val * 100.0 / max_val, 1)
                    break

    return {
        "installed": True,
        "ready": ready,
        "status": status,
        "connections_used": conn_used,
        "max_connections": max_conn,
        "connection_slot_pct": conn_pct,
        "data_disk_free_gb": data_disk_free_gb,
        "data_disk_status": data_disk_status,
    }


def collect_systemd(cfg):
    raw_units = os.environ.get("HOST_TELEMETRY_SYSTEMD_UNITS")
    unit_list = split_words(raw_units) if raw_units is not None else split_words(cfg.get("systemd_units"))
    systemctl_bin = resolve_bin("HOST_TELEMETRY_SYSTEMCTL", "systemctl")
    units = {}
    for entry in unit_list:
        scope = "user"
        name = entry
        if entry.startswith("system:"):
            scope = "system"
            name = entry[len("system:"):]
        elif entry.startswith("user:"):
            name = entry[len("user:"):]
        if not name or not SAFE_UNIT_RE.match(name) or name.startswith("-"):
            continue
        if not systemctl_bin:
            units[entry] = {"active": False, "state": "missing"}
            continue
        cmd = [systemctl_bin, "is-active", name] if scope == "system" else [systemctl_bin, "--user", "is-active", name]
        rc, out, _ = run_cmd(cmd, unset_ssh=False)
        raw_state = (clean_text(out).splitlines() or [""])[0].strip().lower()
        if rc == 142:
            state = "timeout"
        elif raw_state and SAFE_STATE_RE.match(raw_state):
            state = raw_state
        else:
            state = "active" if rc == 0 else "unknown"
        units[entry] = {"active": (rc == 0 and state == "active"), "state": state}
    return {
        "available": bool(systemctl_bin),
        "units": units,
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
    }
    if HOST_OS == "Linux":
        cfg = load_config()
        payload["postgres"] = collect_postgres(cfg)
        payload["systemd"] = collect_systemd(cfg)
    try:
        write_atomic(OUT_PATH, payload)
    except OSError as exc:
        print(f"host-telemetry: failed to write {OUT_PATH}: {exc.strerror}", file=sys.stderr)
        return 2
    return 0


sys.exit(main())
PY
