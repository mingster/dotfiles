#!/usr/bin/env bash
# Health check of every configured fleet host, run twice a day (#2901, #2991). Read only on the hosts: it repairs nothing
# unless --auto-heal is given.
# Writes fleet-health-daily.json and fleet-health-daily.md, then prints one summary.
#
# Usage: fleet-health-check.sh [--json | --md | --check] [--auto-heal] [--out-dir <dir>]
#   (no flag)        print one line per host and one per alert
#   --check          print only the P0 and P1 alerts, nothing when all is healthy
#   --json, --md     print that report
#   --auto-heal      one recovery pass per host with a recoverable finding, then a new check of that host
#   --out-dir <dir>  where the two reports go (default ${XDG_STATE_HOME:-~/.local/state}/agent-team)
# Exit 0 healthy (P2 notes allowed), 1 at least one P0 or P1 alert, 2 usage, config or write error.
#
# Levels: P0 host unreachable, or root disk under 50 GB free. P1 root disk under 100 GB, a failed, missing or older than
# 16 hours wrap-up-daily, a broken claude, agy, gh or codex login, a FAIL from check-fleet-host.sh (it covers
# orca_daemon_mismatch), a dead GitHub runner, an unreachable database, a reading that is missing, or a LaunchAgent in
# a crash loop. P2 high load, low free RAM, dead worktrees, orphan headless browsers, stale or corrupt host-telemetry.json
# (>15 min), a LaunchAgent that is not running whose last exit is not zero, a plist program that is not on disk, a plist
# with no Label, or a leftover disabled or bak file.
#
# --auto-heal runs script/fleet-health-heal.sh once on each host with a recoverable finding: a Claude account of another
# organization, at 99 percent or with no reading, a Node that is missing or not the pinned one, dead worktrees, LOW_DISK,
# a bad wrap-up-daily, orca_daemon_mismatch on an idle host, a dead runner. Each such host is then checked again, so the
# reports show the state after it. The JSON gets heals [{host, check, action, status, detail}] with status healed, failed
# or deferred, and the Markdown gets "## Auto-recovery".
#
# Hosts and repos: the first of FLEET_HEALTH_CONFIG, FLEET_PULL_CONFIG, ~/.claude/state/fleet-pull.config.json,
# ${AGENT_STATE_DIR:-~/agent-state}/fleet-pull.json and script/fleet-pull.config.json. This host is always added.
# Env:
#   FLEET_HEALTH_HOSTS       host names (space or comma separated) in place of the config's; nothing is added
#   FLEET_HEALTH_DB_PROBE    host:port targets every host must reach over TCP. Never a URL, never a password
#   FLEET_HEALTH_TIMEOUT     seconds allowed for one host (default 90)
#   FLEET_HEALTH_HEAL_TIMEOUT  seconds allowed for the recovery pass of one host (default 280). Two checks, the pass and
#                            the copy of the usage reading stay inside the 600 seconds Orca gives the automation
# Test seams: FLEET_HEALTH_SSH (ssh), FLEET_HEALTH_AGENTS_CMD (check-fleet-agents.py), FLEET_HEALTH_LOCAL_HOST (this
# host's name), FLEET_HEALTH_PATH (PATH of the probe), FLEET_HEALTH_USAGE_GATE (usage-gate.py),
# FLEET_HEALTH_LAUNCHCTL (launchctl).
#
# The same file is the probe: it is sent over ssh on stdin and run as `bash -s -- --probe <db targets> <repo>...`.
# The probe prints "<key> <value>" lines and never prints what a login command said, so no token leaves a host.
set -uo pipefail

# Runs a command with a time limit (macOS has no timeout command). Exit 142 is the time limit.
bounded() { perl -e 'alarm shift; exec @ARGV or exit 127' "$@"; }

probe_login() { # <name> <command>...: prints "login_<name> in|out|timeout|missing"
  local name=$1 state=out rc=0
  shift
  if ! command -v "$1" >/dev/null 2>&1; then
    state=missing
  else
    bounded 25 "$@" >/dev/null 2>&1 || rc=$?
    case "$rc" in 0) state="in" ;; 142) state="timeout" ;; esac
  fi
  echo "login_$name $state"
}

probe_resources() {
  local ram
  echo "load1 $(uptime | sed -E 's/.*load averages?: *//; s/[, ].*//')"
  echo "cores $(getconf _NPROCESSORS_ONLN)"
  if [ "$1" = Darwin ]; then
    ram=$(vm_stat | awk '/page size of/ { size = $8 } /^Pages (free|inactive|speculative):/ { n += $NF } END { if (size) printf "%d", n * size / 1048576 }')
  else
    ram=$(awk '$1 == "MemAvailable:" { printf "%d", $2 / 1024 }' /proc/meminfo)
  fi
  echo "ram_free_mb $ram"
  echo "disk_free_kb $(df -Pk / | awk 'NR == 2 { print $4 }')"
}

probe_wrap_up() {
  local log="$HOME/.orca/logs/wrap-up-daily.log"
  # The log moves to .1 when it grows, so the last round may be there. A Mac's scheduled run closes with a phase=end line;
  # a Linux timer run has only the round line of wrap-up.sh. The last one of either kind counts.
  cat "$log.1" "$log" 2>/dev/null | awk '
    / automation=wrap-up-daily / && / phase=end / {
      at = $1; code = ""
      for (i = 2; i <= NF; i++) if ($i ~ /^exit=[0-9]+$/) { code = substr($i, 6); break }
    }
    $2 == "wrap-up-daily" && $4 == "round" && ($5 == "ok:" || $5 == "failed:") { at = $1; code = ($5 == "ok:") ? 0 : 1 }
    END { if (at != "") print "wrap_end", at, code; else print "wrap_end none" }'
}

probe_worktrees() { # <dotfiles> <repo>...
  local dotfiles=$1 raw dir out rc
  shift
  for raw in "$@"; do
    dir=${raw/#\~\//$HOME/}
    [ -e "$dir/.git" ] || continue
    rc=0
    out=$(bounded 45 bash "$dotfiles/script/check-stale-worktrees.sh" "$dir" 2>/dev/null) || rc=$?
    case "$rc" in
      0 | 1) echo "worktrees $(printf '%s' "$out" | grep -c .)" ;;
      *) echo "worktrees unreadable" ;;
    esac
  done
}

# A browser whose starter is gone: a headless or Playwright main process whose parent is PID 1 or the user's systemd.
probe_browsers() {
  ps -A -ww -o pid=,ppid=,args= | awk '
    { pid = $1; parent = $2; $1 = $2 = ""; args[pid] = $0; ppid[pid] = parent; seen = 1 }
    END {
      if (!seen) exit
      for (p in args) {
        if (args[p] !~ /--headless|ms-playwright/ || args[p] ~ /--type=/) continue
        if (ppid[p] == 1 || args[ppid[p]] ~ /systemd --user/) n++
      }
      print "orphan_browsers", n + 0
    }'
}

probe_runners() {
  local f dir procs
  procs=$(ps -A -ww -o args=)
  for f in "$HOME"/actions-runner*/.runner; do
    [ -f "$f" ] || continue
    dir=${f%/.runner}
    case "$procs" in
      *"$dir/bin"*/Runner.Listener*) echo "runner alive ${dir##*/}" ;;
      *) echo "runner dead ${dir##*/}" ;;
    esac
  done
  echo "runners_read 1"
}

probe_versions() {
  local tool version
  for tool in node bun git orca agy; do
    if command -v "$tool" >/dev/null 2>&1; then
      version=$(bounded 15 "$tool" --version 2>/dev/null | grep -Eo '[0-9]+(\.[0-9]+)+' | sed -n 1p)
      echo "version $tool ${version:-unreadable}"
    else
      echo "version $tool missing"
    fi
  done
}

# "node_pin agree|differ": the node of the home folder against the nodejs line of ~/.tool-versions. Only --auto-heal reads it.
probe_node_pin() {
  local pin
  pin=$(awk '$1 == "nodejs" { print $2; exit }' "$HOME/.tool-versions" 2>/dev/null)
  case "$pin" in '' | *[!0-9.]*) return 0 ;; esac
  case "$(cd "$HOME" && bounded 15 node --version 2>/dev/null)" in "v$pin") echo "node_pin agree" ;; *) echo "node_pin differ" ;; esac
}

# One field of `launchctl print` ("state", "runs", "last exit code", "properties").
launchagent_field() {
  printf '%s\n' "$1" | awk -F ' = ' -v k="$2" '$1 ~ "^[[:space:]]*" k "$" { print $2; exit }'
}

launchagent_program_exists() {
  case "$1" in
    */*) [ -e "$1" ] ;;
    *) command -v "$1" >/dev/null 2>&1 ;;
  esac
}

# P1 is a crash loop. P2 is a failed job that is not running. A running job keeps an old non zero exit.
launchagent_classify() { # <label> <list status> <print text>
  local label=$1 status=$2 text=$3 state runs exitc props nruns nexit
  state=$(launchagent_field "$text" state)
  runs=$(launchagent_field "$text" runs)
  exitc=$(launchagent_field "$text" "last exit code")
  exitc=${exitc%%:*} # launchctl names some codes: "78: EX_CONFIG"
  props=$(launchagent_field "$text" properties | tr '|' ' ')
  case $runs in '' | *[!0-9]*) nruns=0 ;; *) nruns=$runs ;; esac
  case $exitc in '' | *[!0-9]*) nexit=-1 ;; *) nexit=$exitc ;; esac
  if [ -z "$text" ]; then
    case $status in '' | 0 | - | *[!0-9]*) return 0 ;; esac
    echo "launchagent P2 $label: exit $status"
    return 0
  fi
  if [ "$state" = "spawn scheduled" ]; then
    echo "launchagent P1 $label: crash loop, state spawn scheduled"
    return 0
  fi
  if [ "$nexit" -gt 0 ] && [ "$nruns" -ge 20 ]; then
    echo "launchagent P1 $label: crash loop, exit $nexit after $nruns runs"
    return 0
  fi
  case " $props " in
    *" keepalive "*)
      if [ "$state" != "running" ] && [ "$nruns" -ge 2 ]; then
        echo "launchagent P1 $label: crash loop, KeepAlive exited after $nruns runs"
        return 0
      fi
      ;;
  esac
  if [ "$nexit" -gt 0 ] && [ "$state" != "running" ]; then
    echo "launchagent P2 $label: exit $nexit"
  fi
}

launchagent_jobs() { # <launchctl> <uid>
  local cmd=$1 uid=$2 list pid status label print
  list=$(bounded 8 "$cmd" list 2>/dev/null) || { echo "launchagent P2 launchctl: list failed"; return 0; }
  [ -n "$list" ] || { echo "launchagent P2 launchctl: list failed"; return 0; }
  while read -r pid status label; do
    [ "$pid" = PID ] && continue
    [ -n "${label:-}" ] || continue
    case "$label" in com.apple.*) continue ;; esac
    print=$(bounded 5 "$cmd" print "gui/$uid/$label" 2>/dev/null) || print=""
    [ -n "$print" ] || print=$(bounded 5 "$cmd" print "user/$uid/$label" 2>/dev/null) || print=""
    launchagent_classify "$label" "$status" "$print"
  done <<< "$list"
}

# Prints "<label><tab><program>" for one plist, both empty when it cannot be read. plutil is only on a Mac.
# launchd accepts "--" inside an XML comment and the Python parser does not, so comments go first.
launchagent_plist() { # <file>
  bounded 8 python3 -c '
import plistlib, re, sys
try:
    with open(sys.argv[1], "rb") as f:
        data = f.read()
    if not data.startswith(b"bplist"):
        data = re.sub(rb"<!--.*?-->", b"", data, flags=re.S)
    job = plistlib.loads(data)
    program = job.get("Program") or (job.get("ProgramArguments") or [""])[0]
    fields = [v if isinstance(v, str) else "" for v in (job.get("Label"), program)]
except Exception:
    fields = ["", ""]
sys.stdout.buffer.write("\t".join(fields).encode() + b"\n")
' "$1" 2>/dev/null
}

launchagent_files() { # <LaunchAgents dir>
  local dir=$1 file base label program fields
  for file in "$dir"/*; do
    [ -e "$file" ] || continue
    base=${file##*/}
    case "$base" in
      com.apple.*) continue ;;
      *.disabled | *.bak | *.bak[!a-zA-Z]*) echo "launchagent P2 $base: leftover file" ;;
    esac
  done
  for file in "$dir"/*.plist; do
    [ -f "$file" ] || continue
    base=${file##*/}
    case "$base" in
      com.apple.* | *.disabled | *.bak | *.bak[!a-zA-Z]*) continue ;;
    esac
    fields=$(launchagent_plist "$file") || { echo "launchagent P2 python3: cannot read plist files"; return 0; }
    label=${fields%%$'\t'*} program=${fields#*$'\t'}
    if [ -z "$label" ]; then
      echo "launchagent P2 $base: no Label"
      continue
    fi
    case "$label" in com.apple.*) continue ;; esac
    [ -n "$program" ] || continue
    launchagent_program_exists "$program" || echo "launchagent P2 $label: program missing $program"
  done
}

# Read only. Never bootout, bootstrap, kickstart, or delete. com.apple.* is skipped. No osascript, no sfltool.
probe_launchagents() { # <uname -s>
  local dir=$HOME/Library/LaunchAgents cmd=${FLEET_HEALTH_LAUNCHCTL:-launchctl} found uid
  if [ "$1" != Darwin ] || [ ! -d "$dir" ] || ! command -v "$cmd" >/dev/null 2>&1; then
    printf '%s\n' "launchagents ok" "launchagents_read 1"
    return 0
  fi
  uid=$(id -u)
  found=$({ launchagent_jobs "$cmd" "$uid"; launchagent_files "$dir"; } | sort -u)
  if [ -z "$found" ]; then
    echo "launchagents ok"
  else
    printf '%s\n' "$found"
  fi
  echo "launchagents_read 1"
}

probe_support_bots() { # <dotfiles> <uname -s>
  local dotfiles=$1 os=$2 cfg=${SUPPORT_BOT_HEALTH_CONFIG:-$HOME/.config/agent-team/support-bot-health.json} out rc=0
  if [ ! -f "$cfg" ]; then
    printf '%s\n' "support_bots skip" "support_bots_read 1"
    return 0
  fi
  if [ ! -f "$dotfiles/script/support-bot-health.sh" ]; then
    printf '%s\n' "support_bot P2 support-bot-health.sh missing" "support_bots_read 1"
    return 0
  fi
  out=$(bounded 30 env SUPPORT_BOT_HEALTH_OS="$os" bash "$dotfiles/script/support-bot-health.sh" --if-configured --config "$cfg" --json 2>/dev/null) || rc=$?
  if [ "$rc" != 0 ] && [ "$rc" != 1 ]; then
    printf '%s\n' "support_bot P1 support-bot-health.sh failed (exit $rc) [heal_class=escalate]" "support_bots_read 1"
    return 0
  fi
  printf '%s\n' "$out" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    faults = data.get("faults") or []
    if data.get("status") == "skipped":
        print("support_bots skip")
    elif not faults:
        print("support_bots ok")
    else:
        for f in faults:
            lvl = f.get("level") or "P1"
            kind = f.get("kind") or "check"
            target = f.get("target") or "unknown"
            detail = f.get("detail") or f.get("code") or "fault"
            hc = f.get("heal_class") or "escalate"
            print(f"support_bot {lvl} {kind}/{target}: {detail} [heal_class={hc}]")
except (ValueError, TypeError, AttributeError):
    print("support_bot P1 support-bot-health.sh returned invalid JSON [heal_class=escalate]")
' 2>/dev/null || echo "support_bot P1 support-bot-health.sh output unreadable [heal_class=escalate]"
  echo "support_bots_read 1"
}

probe_telemetry() {
  local path=${HOST_TELEMETRY_FILE:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team/host-telemetry.json}
  if [ ! -e "$path" ]; then
    printf '%s\n' "telemetry_status missing" "telemetry_read 1"
    return 0
  fi
  bounded 8 python3 - "$path" <<'PY' 2>/dev/null || printf '%s\n' "telemetry_status corrupt"
import json, math, sys, time
from datetime import datetime

MAX_AGE = 15 * 60
FUTURE_SKEW = 60

def parse_epoch(raw):
    if isinstance(raw, bool) or raw is None:
        return None
    if isinstance(raw, (int, float)):
        return float(raw) if math.isfinite(float(raw)) else None
    try:
        return datetime.fromisoformat(str(raw).replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None

def tri(val, yes="in", no="out"):
    return yes if val is True else no if val is False else "unknown"

try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        data = json.load(handle)
    if not isinstance(data, dict) or data.get("schema") != 1:
        raise ValueError("bad schema")
    ts = parse_epoch(data.get("generated_at_epoch"))
    if ts is None:
        ts = parse_epoch(data.get("generated_at"))
    if ts is None:
        raise ValueError("bad timestamp")
    age = int(time.time() - ts)
    status = "ok" if -FUTURE_SKEW <= age <= MAX_AGE else "stale"
    claude = data.get("claude") if isinstance(data.get("claude"), dict) else {}
    agy = data.get("agy") if isinstance(data.get("agy"), dict) else {}
    orca = data.get("orca") if isinstance(data.get("orca"), dict) else {}
    print(f"telemetry_status {status}")
    print(f"telemetry_age {age}")
    print(f"telemetry_claude {tri(claude.get('logged_in'))}")
    print(f"telemetry_agy {tri(agy.get('signed_in'))}")
    print(f"telemetry_orca {tri(orca.get('alive'), 'alive', 'down')}")
except (OSError, ValueError, TypeError, AttributeError):
    print("telemetry_status corrupt")
PY
  echo "telemetry_read 1"
}

probe_host_check() { # <dotfiles> <db targets>
  local dotfiles=$1 target args=()
  for target in $2; do args+=(--probe-tcp "$target"); done
  bounded 45 bash "$dotfiles/script/check-fleet-host.sh" ${args[@]+"${args[@]}"} 2>/dev/null |
    grep -E '^(FAIL |PASS tcp |fleet-host-check: )' | sed 's/^/hostcheck /'
}

probe_main() { # <db targets> <repo>...
  local db=$1 dotfiles=${FLEET_HEALTH_DOTFILES:-$HOME/dotfiles} os orca_dir part work shims
  shift
  export LC_ALL=C
  export PATH="${FLEET_HEALTH_PATH:-$HOME/.local/bin:$HOME/.bun/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH}"
  if [ -f "$dotfiles/script/lib/find-orca-dir.sh" ]; then
    # shellcheck source=script/lib/find-orca-dir.sh disable=SC1091
    . "$dotfiles/script/lib/find-orca-dir.sh"
    orca_dir=$(find_orca_dir)
    [ -z "$orca_dir" ] || PATH="$orca_dir:$PATH" # ahead of an old copy in ~/.local/bin
  fi
  # node comes from asdf on fleet hosts, and a scheduled run or plain ssh may start without the shims.
  shims="${ASDF_DATA_DIR:-$HOME/.asdf}/shims"
  [ -n "${FLEET_HEALTH_PATH:-}" ] || [ ! -d "$shims" ] || PATH="$shims:$PATH"
  os=$(uname -s)
  echo "os $os"
  local telemetry_file=${HOST_TELEMETRY_FILE:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team/host-telemetry.json}
  local login_parts=("probe_login gh gh auth status" "probe_login codex codex login status")
  # Avoid probing the macOS login keychain over SSH when local host-telemetry.json is present.
  if [ ! -e "$telemetry_file" ]; then
    login_parts=("probe_login claude claude auth status" "${login_parts[@]}")
  fi
  # All parts run at once. Each prints in one write when it ends, so a slow part never costs the host the others.
  for part in "probe_resources $os" probe_wrap_up probe_browsers probe_runners probe_versions probe_node_pin \
    "probe_launchagents $os" probe_telemetry \
    "${login_parts[@]}"; do
    # shellcheck disable=SC2086 # the parts above are fixed words
    { work=$($part 2>/dev/null); [ -z "$work" ] || printf '%s\n' "$work"; } &
  done
  { work=$(probe_worktrees "$dotfiles" "$@"); [ -z "$work" ] || printf '%s\n' "$work"; echo "worktrees_read 1"; } &
  { work=$(probe_support_bots "$dotfiles" "$os"); [ -z "$work" ] || printf '%s\n' "$work"; } &
  { work=$(probe_host_check "$dotfiles" "$db"); [ -z "$work" ] || printf '%s\n' "$work"; } &
  wait
}

if [ "${1:-}" = --probe ]; then
  shift
  probe_main "$@" </dev/null
  exit 0
fi

usage() { sed -n '/^# Usage:/,/^# Exit /s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; }
die() { echo "fleet-health-check: $*" >&2; exit 2; }

view=summary
auto_heal=0
out_dir=${XDG_STATE_HOME:-$HOME/.local/state}/agent-team
while [ $# -gt 0 ]; do
  case "$1" in
    --json | --md | --check)
      [ "$view" = summary ] || die "use only one of --json, --md and --check"
      view=${1#--}; shift ;;
    --auto-heal) auto_heal=1; shift ;;
    --out-dir)
      [ -n "${2:-}" ] || die "--out-dir needs a folder"
      out_dir=$2; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "fleet-health-check: unknown argument" >&2; usage >&2; exit 2 ;;
  esac
done
command -v python3 >/dev/null 2>&1 || die "python3 is required"

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
python3 - "$here" "$view" "$out_dir" "$auto_heal" <<'PY'
import json, os, re, shlex, signal, socket, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime

HERE, VIEW, OUT_DIR = sys.argv[1:4]
AUTO_HEAL = sys.argv[4] == "1"
ENV = os.environ
DISK_P0_GB, DISK_P1_GB, WRAP_UP_MAX_HOURS = 50, 100, 16
CLAUDE_CEILING, PUBLISH_TIMEOUT = 99, 35
LOAD_PER_CORE, RAM_MIN_GB = 2, 1
HOST_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._@-]*")
RUNNER_RE = re.compile(r"actions-runner[A-Za-z0-9._-]*")
TARGET_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*:[0-9]{1,5}")
SECRET_RE = re.compile(
    r"\b(?:gh[a-z]_|github_pat_|sk-|xox[a-z]-|AKIA|ya29\.|eyJ)[A-Za-z0-9._\-]+"
    r"|(?<=://)[^/\s@]+(?=@)"
    r"|(?i:\bbearer\s+\S+)"
    r"|(?i:\b[\w-]*(?:token|secret|password|passwd|api_?key)\b[\"']?\s*[=:]\s*\S+)")


def die(text):
    print(f"fleet-health-check: {text}", file=sys.stderr)
    sys.exit(2)


def clean(text):
    """Report text: no secret, no control character, no dash as punctuation."""
    text = SECRET_RE.sub("[redacted]", text)
    text = "".join(c if c.isprintable() else " " for c in text)
    return re.sub(r"\s*[\u2013\u2014]\s*|\s+--?\s+", ", ", text).strip()


def load_config():
    """The fleet-pull config (hosts, repos), or {} when no file exists."""
    state = ENV.get("AGENT_STATE_DIR") or os.path.expanduser("~/agent-state")
    named = os.path.expanduser(ENV.get("FLEET_HEALTH_CONFIG") or ENV.get("FLEET_PULL_CONFIG") or "")
    paths = [named] if named else [
        os.path.expanduser("~/.claude/state/fleet-pull.config.json"),
        os.path.join(state, "fleet-pull.json"),
        os.path.join(HERE, "fleet-pull.config.json")]
    path = next((p for p in paths if os.path.isfile(p)), None)
    if path is None:
        if named:
            die(f"no config file at {named}")
        return {}
    try:
        with open(path) as f:
            config = json.load(f)
    except (OSError, ValueError):
        die(f"cannot read {path} as JSON")
    if not isinstance(config, dict):
        die(f"{path} is not a JSON object")
    for key in ("hosts", "repos"):
        value = config.get(key, [])
        if not isinstance(value, list) or not all(isinstance(v, str) and v for v in value):
            die(f"{key} in {path} must be a list of names")
    return config


def words(value):
    return [w for w in re.split(r"[\s,]+", value or "") if w]


def run(cmd, timeout, stdin=None, env=None):
    """(stdout, exit code). The code is None at the time limit; stdout then holds what arrived."""
    try:
        p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                             text=True, errors="replace", env=env, start_new_session=True)
    except OSError:
        return "", 127
    try:
        return p.communicate(stdin, timeout=timeout)[0], p.returncode
    except subprocess.TimeoutExpired:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass  # it ended right at the time limit
        return p.communicate()[0], None


def is_local(host):
    return host.lower() == LOCAL.lower()


def run_on(host, name, args, timeout):
    """Run a script of this folder on the host, sent on stdin. Returns what run() returns."""
    with open(os.path.join(HERE, name)) as f:
        script = f.read()
    cmd = ["bash", "-s", "--", *args]
    if is_local(host):
        return run(cmd, timeout, script, {**ENV, "FLEET_HEALTH_DOTFILES": os.path.dirname(HERE)})
    remote = " ".join(shlex.quote(a) for a in cmd)
    return run([ENV.get("FLEET_HEALTH_SSH") or "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", host, remote],
               timeout, script)


def probe(host):
    """Run this script's --probe on the host. Returns (lines by key, problem or None)."""
    out, rc = run_on(host, "fleet-health-check.sh", ["--probe", " ".join(DB_TARGETS), *REPOS], TIMEOUT)
    got = {}
    for line in out.splitlines():
        key, _, value = line.partition(" ")
        got.setdefault(key, []).append(value.strip())
    if "os" in got:
        return got, None
    if rc is None:
        return got, f"no answer over ssh within {TIMEOUT:g} seconds"
    if rc == 255:
        return got, "ssh could not connect"
    return got, f"ssh connected but the probe did not run (exit {rc})"


def read_agents(host):
    """The claude and agy result of check-fleet-agents.py for one host, or None."""
    cmd = ENV.get("FLEET_HEALTH_AGENTS_CMD") or os.path.join(HERE, "check-fleet-agents.py")
    # Its own empty state folder keeps this run away from the throttle file fleet-watch uses, and it then publishes nothing.
    with tempfile.TemporaryDirectory() as state:
        out, _ = run([cmd, "--host", host, "--json", "--state", state], TIMEOUT)
    try:
        row = json.loads(out)["probed"][0]
        return row if isinstance(row["alerts"], list) else None
    except (ValueError, KeyError, IndexError, TypeError):
        return None


def number(got, key):
    try:
        return float(got[key][0])
    except (KeyError, ValueError):
        return None


def check_resources(got, facts):
    load, cores, ram, disk = (number(got, k) for k in ("load1", "cores", "ram_free_mb", "disk_free_kb"))
    if load is None or not cores:
        yield "load", "P2", "load unreadable"
    else:
        facts.update(load1=load, cores=int(cores))
        yield "load", "P2" if load >= LOAD_PER_CORE * cores else "ok", f"load {load:g} on {cores:g} cores"
    if ram is None:
        yield "ram", "P2", "free RAM unreadable"
    else:
        facts["ram_free_gb"] = round(ram / 1024, 1)
        yield "ram", "P2" if ram < RAM_MIN_GB * 1024 else "ok", f"{ram / 1024:.1f} GB RAM free"
    if disk is None:
        yield "disk", "P1", "root disk free space unreadable"
        return
    free = disk / 1048576
    facts["disk_free_gb"] = round(free, 1)
    level = "P0" if free < DISK_P0_GB else "P1" if free < DISK_P1_GB else "ok"
    limit = DISK_P0_GB if level == "P0" else DISK_P1_GB
    yield "disk", level, f"{free:.1f} GB free" + ("" if level == "ok" else f", LOW_DISK under {limit} GB")


def check_wrap_up(got, facts):
    if "wrap_end" not in got:
        return "P1", "the wrap-up-daily log could not be read"
    at, _, code = got["wrap_end"][0].partition(" ")
    if at == "none":
        return "P1", "no finished wrap-up-daily round in the log"
    try:
        hours = (datetime.now().astimezone() - datetime.strptime(at, "%Y-%m-%dT%H:%M:%S%z")).total_seconds() / 3600
    except ValueError:
        return "P1", "the time of the last wrap-up-daily round is unreadable"
    facts["wrap_up"] = {"exit": code, "ended_at": at, "age_hours": round(hours, 1)}
    detail = f"last wrap-up-daily exit={code}, {hours:.1f} hours ago"
    if hours > WRAP_UP_MAX_HOURS:
        return "P1", f"{detail}, stale over {WRAP_UP_MAX_HOURS} hours"
    return ("ok" if code == "0" else "P1"), detail


def check_worktrees(got, facts):
    if "worktrees_read" not in got:
        return "P2", "dead worktree check did not finish"
    counts = got.get("worktrees", [])
    dead = sum(int(c) for c in counts if c.isdigit())
    facts["dead_worktrees"] = dead
    detail = f"{dead} dead worktrees in {len(counts)} repos"
    if "unreadable" in counts:
        return "P2", f"{detail}, {counts.count('unreadable')} repos unreadable"
    return ("P2" if dead else "ok"), detail


def check_launchagents(got):
    """One launchagents row. Findings are 'P1 <label>: <reason>' lines from the probe."""
    if "launchagents_read" not in got:
        return "P2", "LaunchAgents check did not finish"
    rows = [v for v in got.get("launchagent", []) if v.startswith(("P1 ", "P2 "))]
    if not rows:
        return "ok", "OK"
    level = "P1" if any(v.startswith("P1 ") for v in rows) else "P2"
    return level, "; ".join(v.split(" ", 1)[1] for v in rows)


def check_support_bots(got):
    """One support_bots row; gracefully skipped when host has no config file."""
    if "support_bots_read" not in got:
        return "P2", "support-bot health check did not finish"
    if got.get("support_bots") == ["skip"]:
        return "skip", "no support-bot-health config on host"
    rows = [v for v in got.get("support_bot", []) if v.startswith(("P0 ", "P1 ", "P2 "))]
    if not rows:
        return "ok", "all configured support-bot checks pass"
    level = "P0" if any(v.startswith("P0 ") for v in rows) else "P1" if any(v.startswith("P1 ") for v in rows) else "P2"
    details = [re.sub(r"\s*\[heal_class=[^\]]+\]$", "", v.split(" ", 1)[1]) for v in rows]
    return level, "; ".join(details)


def check_browsers(got, facts):
    count = number(got, "orphan_browsers")
    if count is None:
        return "P2", "process list unreadable"
    facts["orphan_browsers"] = int(count)
    return ("P2" if count else "ok"), f"{count:g} orphan headless browsers"


def login(got, tool, command):
    """(level, detail) of a login the host itself reported."""
    state = got.get(f"login_{tool}", [""])[0]
    return {
        "in": ("ok", "logged in"),
        "out": ("P1", f"logged out: `{command}` failed on the host"),
        "timeout": ("P1", f"`{command}` hit its time limit"),
        "missing": ("P1", f"{tool} is not installed"),
    }.get(state, ("P1", f"no reading from `{command}`"))


TELEMETRY_MAX_AGE_SEC = 15 * 60


def check_telemetry(got, facts):
    """One telemetry row from ~/.local/state/agent-team/host-telemetry.json. Never raises on missing or corrupt data."""
    if "telemetry_read" not in got:
        return "P2", "telemetry_corrupt: telemetry probe did not finish"
    status = got.get("telemetry_status", ["missing"])[0]
    if status == "missing":
        return "skip", "telemetry_missing: host-telemetry.json not configured"
    if status == "corrupt":
        return "P2", "telemetry_corrupt: host-telemetry.json is invalid or unreadable"
    age = number(got, "telemetry_age")
    age_s = int(age) if age is not None else None
    age_min = round(age_s / 60, 1) if age_s is not None else None
    t_claude = got.get("telemetry_claude", ["unknown"])[0]
    t_agy = got.get("telemetry_agy", ["unknown"])[0]
    t_orca = got.get("telemetry_orca", ["unknown"])[0]
    facts["telemetry"] = {"status": status, "age_seconds": age_s, "claude": t_claude, "agy": t_agy, "orca": t_orca}
    if status == "stale" or (age_s is not None and (age_s > TELEMETRY_MAX_AGE_SEC or age_s < -60)):
        age_text = f"{age_min:g}m old" if age_min is not None else "age unknown"
        return "P2", f"telemetry_stale: host-telemetry.json is {age_text} (limit 15m)"
    age_text = f"{age_min:g}m old" if age_min is not None else "fresh"
    return "ok", f"telemetry {age_text}, claude={t_claude}, agy={t_agy}, orca={t_orca}"


def check_claude(got, host, agents):
    t_status = got.get("telemetry_status", ["missing"])[0]
    t_claude = got.get("telemetry_claude", ["unknown"])[0]
    if t_status in ("ok", "stale"):
        if agents and "account_mismatch" in agents["alerts"]:
            return "P1", "account_mismatch: the usage reading belongs to another account than the other hosts, sign in again"
        if t_status == "stale":
            if t_claude == "in":
                return "ok", "last host-telemetry reports logged_in (telemetry_stale)"
            return "P2", f"telemetry_stale: last host-telemetry reported claude {t_claude}"
        if t_claude == "out":
            return "P1", "logged out: host-telemetry reports claude logged_in=false"
        if t_claude == "in":
            if agents is None:
                return "P1", "logged in via host-telemetry, usage gate check failed"
            gate = agents.get("claude") if isinstance(agents.get("claude"), dict) else {}
            verdict = gate.get("verdict")
            if verdict not in ("allowed", "blocked"):
                return "P1", "logged in via host-telemetry, usage gate has no reading (login expired or usage unreadable)"
            return "ok", f"logged in via host-telemetry, usage gate {verdict}"
        return "P2", "host-telemetry reports claude status unknown"
    if t_status == "corrupt":
        if agents and "account_mismatch" in agents["alerts"]:
            return "P1", "account_mismatch: the usage reading belongs to another account than the other hosts, sign in again"
        gate = agents.get("claude") if isinstance((agents or {}).get("claude"), dict) else {}
        verdict = gate.get("verdict")
        source = str(gate.get("source", ""))
        own_reading = source.startswith("ssh:") or source.endswith(f"/hosts/{host}/claude-rate-limits.json")
        if verdict in ("allowed", "blocked") and own_reading and not gate.get("carried"):
            return "ok", f"telemetry_corrupt, fresh own usage gate {verdict}"
        return "P2", "telemetry_corrupt: claude login check skipped to avoid locked SSH keychain"
    level, detail = login(got, "claude", "claude auth status")
    if got.get("login_claude") == ["missing"]:
        return level, detail
    if agents is None:
        return "P1", f"{detail}, usage gate check failed"
    alerts, gate = agents["alerts"], agents.get("claude")
    gate = gate if isinstance(gate, dict) else {}
    if "account_mismatch" in alerts:
        return "P1", "account_mismatch: the usage reading belongs to another account than the other hosts, sign in again"
    verdict = gate.get("verdict")
    if verdict not in ("allowed", "blocked"):
        return "P1", f"{detail}, usage gate has no reading (login expired or usage unreadable)"
    # usage-gate.py names a reading from the host itself "ssh:<host> ...", and its cached copy by the host's own file. One
    # borrowed from another host is "same-org-peer:<other>" and proves nothing about this login.
    source = str(gate.get("source", ""))
    own_reading = source.startswith("ssh:") or source.endswith(f"/hosts/{host}/claude-rate-limits.json")
    if got.get("login_claude") == ["out"] and got["os"] == ["Darwin"] and not is_local(host) \
            and own_reading and not gate.get("carried"):
        # ssh cannot open a Mac's login keychain, so "logged out" proves nothing there. The host's own fresh reading does.
        return "ok", f"fresh usage reading from the host, usage gate {verdict} (ssh cannot read the Mac keychain)"
    return level, f"{detail}, usage gate {verdict}"


def check_agy(got, agents):
    if "agy missing" in got.get("version", []):
        return "P1", "agy is not installed"
    t_status = got.get("telemetry_status", ["missing"])[0]
    t_agy = got.get("telemetry_agy", ["unknown"])[0]
    if t_status == "ok":
        if t_agy == "out":
            return "P1", "agy unusable: host-telemetry reports agy signed_in=false, run script/agy-signin-host.sh for it"
        if t_agy == "in":
            if agents is not None and agents.get("agy_usable") is False:
                return "P1", "agy unusable: the host is marked signed out, run script/agy-signin-host.sh for it"
            return "ok", "signed in via host-telemetry"
        return "P2", "host-telemetry reports agy status unknown"
    if t_status == "stale":
        if t_agy == "in":
            if agents is not None and agents.get("agy_usable") is False:
                return "P1", "agy unusable: the host is marked signed out, run script/agy-signin-host.sh for it"
            return "ok", "last host-telemetry reports signed_in (telemetry_stale)"
        return "P2", f"telemetry_stale: last host-telemetry reported agy {t_agy}"
    if t_status == "corrupt":
        if agents is not None and agents.get("agy_usable") is True:
            return "ok", "telemetry_corrupt, usable, no signed out mark"
        if agents is not None and agents.get("agy_usable") is False:
            return "P1", "agy unusable: the host is marked signed out, run script/agy-signin-host.sh for it"
        return "P2", "telemetry_corrupt: agy status unreadable"
    if agents is None or agents.get("agy_usable") is None:
        return "P1", "agy sign in check failed"
    if agents["agy_usable"] is not True:
        return "P1", "agy unusable: the host is marked signed out, run script/agy-signin-host.sh for it"
    return "ok", "usable, no signed out mark"


def check_codex(got):
    if got.get("login_codex") == ["missing"]:
        return "skip", "codex is not installed"
    return login(got, "codex", "codex login status")


def check_host(got):
    """host_readiness, orca_daemon and db, all from check-fleet-host.sh."""
    lines = got.get("hostcheck", [])
    if not any(line.startswith("fleet-host-check: ") for line in lines):
        for name in ("host_readiness", "orca_daemon"):
            yield name, "P1", "check-fleet-host.sh gave no result"
    else:
        fails = [line[5:] for line in lines if line.startswith("FAIL ") and not line.startswith("FAIL tcp ")]
        daemon = [f.partition(": ")[2] for f in fails if f.startswith("orca-daemon: ")]
        other = [f for f in fails if not f.startswith("orca-daemon: ")]
        yield "host_readiness", "P1" if other else "ok", "; ".join(other) or "power, CLIs and slots.conf pass"
        yield "orca_daemon", "P1" if daemon else "ok", "; ".join(daemon) or "no mismatch or stale job"
    if not DB_TARGETS:
        yield "db", "skip", "FLEET_HEALTH_DB_PROBE is not set"
        return
    bad = [t for t in DB_TARGETS if f"PASS tcp {t}: reachable" not in lines]
    yield "db", "P1" if bad else "ok", (f"unreachable: {', '.join(bad)}" if bad else f"reachable: {', '.join(DB_TARGETS)}")


def check_toolchain(got, facts):
    versions = dict(v.partition(" ")[::2] for v in got.get("version", []))
    facts["versions"] = versions
    broken = [t for t in ("node", "bun", "git", "orca") if versions.get(t, "unreadable") in ("missing", "unreadable")]
    if broken:
        return "P1", "; ".join(f"{t} is not installed" if versions.get(t) == "missing"
                               else f"{t} does not run: `{t} --version` gives no version" for t in broken)
    return "ok", ", ".join(f"{t} {v}" for t, v in versions.items())


def check_runners(got, facts):
    if "runners_read" not in got:
        return "P1", "GitHub runner check did not finish"
    runners = dict(reversed(r.split(" ", 1)) for r in got.get("runner", []))
    facts["runners"] = runners
    if not runners:
        return "skip", "no GitHub runner configured"
    dead = [name for name, state in runners.items() if state == "dead"]
    if dead:
        return "P1", f"GitHub runner not running: {', '.join(dead)}"
    return "ok", f"{len(runners)} GitHub runners running"


def check_all(host):
    """One host's report row."""
    with ThreadPoolExecutor(max_workers=2) as pool:
        probing, asking = pool.submit(probe, host), pool.submit(read_agents, host)
        (got, problem), agents = probing.result(), asking.result()
    facts, rows = {}, []
    if problem:
        rows.append(("ssh", "P0", f"unreachable: {problem}"))
    else:
        rows.append(("ssh", "ok", "reachable"))
        rows += check_resources(got, facts)
        rows.append(("wrap_up", *check_wrap_up(got, facts)))
        rows.append(("worktrees", *check_worktrees(got, facts)))
        rows.append(("browsers", *check_browsers(got, facts)))
        rows.append(("launchagents", *check_launchagents(got)))
        rows.append(("support_bots", *check_support_bots(got)))
        rows.append(("telemetry", *check_telemetry(got, facts)))
        rows.append(("claude", *check_claude(got, host, agents)))
        rows.append(("agy", *check_agy(got, agents)))
        rows.append(("gh", *login(got, "gh", "gh auth status")))
        rows.append(("codex", *check_codex(got)))
        rows += check_host(got)
        rows.append(("toolchain", *check_toolchain(got, facts)))
        rows.append(("runners", *check_runners(got, facts)))
    checks = [{"name": n, "level": level, "detail": clean(detail)} for n, level, detail in rows]
    RECOVERABLE[host] = {} if problem else recoverable(got, agents, facts, checks)
    return {"host": host, "status": status_of(checks), "reachable": problem is None, "facts": facts, "checks": checks}


def claude_reason(got, agents, level):
    """Why another Claude account may help this host, or None."""
    if agents is None or got.get("login_claude") in (["missing"], ["timeout"]):
        return None
    gate = agents.get("claude")
    gate = gate if isinstance(gate, dict) else {}
    if "account_mismatch" in agents["alerts"]:
        return "mismatch"
    if level == "P1":
        return "no-reading"
    used = gate.get("weekly_used")
    return "exhausted" if isinstance(used, (int, float)) and used >= CLAUDE_CEILING else None


def recoverable(got, agents, facts, checks):
    """{check: arguments for fleet-health-heal.sh} for the findings it can work on."""
    row = {c["name"]: c for c in checks}
    alert = lambda name: row[name]["level"] in ("P0", "P1")
    found = {}
    reason = claude_reason(got, agents, row["claude"]["level"])
    if reason:
        found["claude"] = ["--claude-reason", reason]
    if facts["versions"].get("node") in ("missing", "unreadable") or got.get("node_pin") == ["differ"]:
        found["toolchain"] = []
    if alert("disk") and "disk_free_gb" in facts:
        found["disk"] = []
    if facts.get("dead_worktrees"):
        found["worktrees"] = []
    if alert("wrap_up"):
        found["wrap_up"] = []
    pid = re.search(r"orca_daemon_mismatch \S+ \S+ (\d+)\.", row["orca_daemon"]["detail"])
    if pid:
        found["orca_daemon"] = ["--daemon-pid", pid[1]]
    dead = [name for name, state in facts.get("runners", {}).items() if state == "dead" and RUNNER_RE.fullmatch(name)]
    if dead:
        found["runners"] = [arg for name in dead for arg in ("--runner", name)]
    if any(re.search(r"\[heal_class=(bootstrap|kickstart|recreate_terminal)\]$", v) for v in got.get("support_bot", [])):
        found["support_bots"] = []
    return found


def share_reading(host, reason):
    """After an account switch: drop this host's cached reading of the other one and send it the coordinator's."""
    state = ENV.get("USAGE_GATE_STATE") or os.path.expanduser("~/.claude/state/usage-gate")
    try:
        os.unlink(os.path.join(state, "hosts", host.lower(), "claude-rate-limits.json"))
    except OSError:
        pass  # no cached reading
    if is_local(host):
        return ""
    if reason == "no-reading":
        # A sent reading looks like the host's own, so it would hide a login that is really gone.
        return ", no shared reading sent"
    gate = ENV.get("FLEET_HEALTH_USAGE_GATE") or os.path.join(HERE, "usage-gate.py")
    _, rc = run([gate, "publish", "--host", host], PUBLISH_TIMEOUT)
    return ", shared reading sent" if rc == 0 else ", the shared reading could not be sent"


def heal(host):
    """One recovery pass on the host. Returns its heals."""
    found = RECOVERABLE[host]
    args = ["--budget", str(HEAL_TIMEOUT), "--org", ORG, *(["--coordinator"] if is_local(host) else [])]
    if set(found) & {"disk", "worktrees", "wrap_up"}:
        args += [arg for repo in REPOS for arg in ("--repo", repo)]
    out, _ = run_on(host, "fleet-health-heal.sh", args + [arg for extra in found.values() for arg in extra] + list(found),
                    HEAL_TIMEOUT + 15)
    heals = []
    for line in out.splitlines():
        part = line.split("\t")
        if len(part) != 5 or part[0] != "heal" or part[1] not in found or part[2] not in ("healed", "failed", "deferred"):
            continue
        _, check, status, action, detail = part
        if check == "claude" and status == "healed":
            detail += share_reading(host, found["claude"][1])
        heals.append({"host": host, "check": check, "action": clean(action), "status": status, "detail": clean(detail)})
    for check in found:
        if not any(h["check"] == check for h in heals):
            heals.append({"host": host, "check": check, "action": "recovery pass", "status": "failed",
                          "detail": "the pass gave no result for this check"})
    return heals


def confirm(heals, again):
    """A heal counts only when the new check agrees."""
    for h in heals:
        if h["status"] != "healed":
            continue
        if not again[h["host"]]["reachable"]:
            h["status"], h["detail"] = "failed", h["detail"] + ", but the host could not be checked again"
        elif h["check"] not in RECOVERABLE[h["host"]]:
            continue
        elif h["check"] == "runners" and h["action"].split()[-1] not in RECOVERABLE[h["host"]]["runners"]:
            continue  # this runner is back, another one is still dead
        elif h["check"] in ("disk", "worktrees", "wrap_up"):
            h["status"], h["detail"] = "deferred", h["detail"] + ", the check still finds work, the next run goes on"
        else:
            h["status"], h["detail"] = "failed", h["detail"] + ", but the check still fails"


def status_of(items):
    return "degraded" if any(i["level"] in ("P0", "P1") for i in items) else "healthy"


def summary_lines(report):
    for h in report["hosts"]:
        f = h["facts"]
        numbers = "".join(f" {label}={f[key]}" for label, key in
                          (("disk_gb", "disk_free_gb"), ("ram_gb", "ram_free_gb"), ("load", "load1")) if key in f)
        yield f"{h['host']}: {h['status']}{numbers}"
    yield from alert_lines(report["alerts"])
    for h in report.get("heals", []):
        yield f"{h['status']} {h['host']} {h['check']}: {h['action']}, {h['detail']}"


def alert_lines(alerts):
    return [f"{a['level']} {a['host']} {a['check']}: {a['detail']}" for a in alerts]


def markdown(report):
    cell = lambda text: text.replace("|", "\\|")
    lines = ["# Fleet health", "", f"{report['generated_at']}: **{report['status']}**", "", "## Alerts", ""]
    lines += [f"* {line}" for line in alert_lines(report["alerts"])] or ["No alerts."]
    if "heals" in report:
        lines += ["", "## Auto-recovery", ""]
        lines += [f"* {h['status']}: {h['host']} {h['check']}, {h['action']}. Result: {h['detail']}." for h in report["heals"]] or \
            ["Nothing to recover."]
    for h in report["hosts"]:
        lines += ["", f"## {h['host']}: {h['status']}", "", "| Check | Level | Detail |", "| :-- | :-- | :-- |"]
        lines += [f"| {c['name']} | {c['level']} | {cell(c['detail'])} |" for c in h["checks"]]
    return "\n".join(lines) + "\n"


def write_atomic(name, text):
    fd, tmp = tempfile.mkstemp(dir=OUT_DIR, prefix=f".{name}.")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
        os.replace(tmp, os.path.join(OUT_DIR, name))
    except OSError:
        os.unlink(tmp)
        raise


CONFIG = load_config()
LOCAL = ENV.get("FLEET_HEALTH_LOCAL_HOST") or socket.gethostname().split(".")[0]
REPOS = CONFIG.get("repos", [])
HOSTS = words(ENV.get("FLEET_HEALTH_HOSTS"))
if not HOSTS:
    HOSTS = CONFIG.get("hosts", [])
    if not HOSTS:
        die("no hosts: set FLEET_HEALTH_HOSTS or add hosts to the fleet-pull config")
    if LOCAL.lower() not in [h.lower() for h in HOSTS]:
        HOSTS = HOSTS + [LOCAL]
if not all(HOST_RE.fullmatch(h) for h in HOSTS):
    die("a host name holds a character that is not allowed")
DB_TARGETS = words(ENV.get("FLEET_HEALTH_DB_PROBE"))
if not all(TARGET_RE.fullmatch(t) for t in DB_TARGETS):
    die("FLEET_HEALTH_DB_PROBE must be host:port only")  # the value may hold a password, so it is never printed


def seconds(name, default):
    try:
        value = float(ENV.get(name) or default)
        if not 0 < value <= 3600:
            raise ValueError
    except ValueError:
        die(f"{name} must be a number of seconds from 1 to 3600")
    return value


TIMEOUT = seconds("FLEET_HEALTH_TIMEOUT", 90)
HEAL_TIMEOUT = max(int(seconds("FLEET_HEALTH_HEAL_TIMEOUT", 280)), 1)
RECOVERABLE = {}  # host: what recoverable() found in its last check

with ThreadPoolExecutor(max_workers=len(HOSTS)) as pool:
    hosts = list(pool.map(check_all, HOSTS))
    heals = []
    sick = [host for host in HOSTS if RECOVERABLE[host]] if AUTO_HEAL else []
    if sick:
        # The organization every host should use is the one of the Claude account active on this host.
        ORG = run_on(LOCAL, "fleet-health-heal.sh", ["--active-org"], 25)[0].strip() \
            if any("claude" in RECOVERABLE[host] for host in sick) else ""
        heals = [h for rows in pool.map(heal, sick) for h in rows]
        again = dict(zip(sick, pool.map(check_all, sick)))
        hosts = [again.get(h["host"], h) for h in hosts]
        confirm(heals, again)
alerts = sorted(({"level": c["level"], "host": h["host"], "check": c["name"], "detail": c["detail"]}
                 for h in hosts for c in h["checks"] if c["level"].startswith("P")), key=lambda a: a["level"])
report = {"schema": 1, "generated_at": datetime.now().astimezone().isoformat(timespec="seconds"),
          "status": status_of(alerts), "hosts": hosts, "alerts": alerts}
if AUTO_HEAL:
    report["heals"] = heals
as_json, as_md = json.dumps(report, indent=2) + "\n", markdown(report)
try:
    os.makedirs(OUT_DIR, exist_ok=True)
    write_atomic("fleet-health-daily.json", as_json)
    write_atomic("fleet-health-daily.md", as_md)
except OSError as e:
    die(f"cannot write the reports to {OUT_DIR}: {e.strerror}")

if VIEW == "json":
    print(as_json, end="")
elif VIEW == "md":
    print(as_md, end="")
elif VIEW == "check":
    for line in alert_lines([a for a in alerts if a["level"] != "P2"]):
        print(line)
else:
    print("\n".join(summary_lines(report)))
    print(f"fleet health: {report['status']}, {len(hosts)} hosts, {len(alerts)} alerts")
sys.exit(1 if report["status"] == "degraded" else 0)
PY
