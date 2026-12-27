#!/usr/bin/env bash
# Health check of every configured fleet host, run twice a day (#2901, #2991). Read only on the hosts: it repairs nothing
# unless --auto-heal is given.
# Writes fleet-health-daily.json and fleet-health-daily.md, then prints one summary.
#
# Usage: fleet-health-check.sh [--tier fast|medium|deep] [--json | --md | --check] [--auto-heal] [--alert] [--out-dir <dir>] [--state <path>]
#   (no flag)        print one line per host and one per alert
#   --tier <t>       check tier: fast (5m), medium (60m), or deep (daily full, default)
#   --check          print only the P0 and P1 alerts, nothing when all is healthy
#   --json, --md     print that report
#   --auto-heal      one recovery pass per host with a recoverable finding, then a new check of that host
#   --alert          send deduplicated direct alerts / GitHub issues and recovery notices via script/lib/health-alert.py
#   --out-dir <dir>  where the two reports go (default ${XDG_STATE_HOME:-~/.local/state}/agent-team)
#   --state <path>   persistent alert, ssh-strike and heal-attempt state JSON (default <out-dir>/fleet-health-state.json)
# Exit 0 healthy (P2 notes allowed), 1 at least one P0 or P1 alert, 2 usage, config or write error.
#
# Levels: P0 host unreachable, or root disk under 50 GB free. P1 root disk under 100 GB, a failed, missing or older than
# 16 hours wrap-up-daily, a broken claude, agy, gh or codex login, a FAIL from check-fleet-host.sh (it covers
# orca_daemon_mismatch), a dead GitHub runner, an unreachable database, a reading that is missing, or a LaunchAgent in
# a crash loop. P2 high load, low free RAM, dead worktrees, orphan headless browsers, a LaunchAgent that is not running
# whose last exit is not zero, a plist program that is not on disk, a plist with no Label, or a leftover disabled or bak file.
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
# FLEET_HEALTH_LAUNCHCTL (launchctl), FLEET_HEALTH_ALERT_CMD (direct push alert command),
# FLEET_HEALTH_ALERT_CONFIG (alert config JSON), FLEET_HEALTH_GH (gh binary), FLEET_HEALTH_STATE (state JSON path),
# FLEET_HEALTH_TELEMETRY_PATH (host-telemetry.json path), FLEET_HEALTH_NOW (unix timestamp override).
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

probe_host_check() { # <dotfiles> <db targets>
  local dotfiles=$1 target args=()
  for target in $2; do args+=(--probe-tcp "$target"); done
  bounded 45 bash "$dotfiles/script/check-fleet-host.sh" ${args[@]+"${args[@]}"} 2>/dev/null |
    grep -E '^(FAIL |PASS tcp |fleet-host-check: )' | sed 's/^/hostcheck /'
}

probe_orca_liveness() {
  if command -v orca >/dev/null 2>&1; then
    if bounded 10 orca --version >/dev/null 2>&1; then
      echo "orca_cli alive"
    else
      echo "orca_cli dead"
    fi
  else
    echo "orca_cli missing"
  fi
}

probe_telemetry() {
  local path=${FLEET_HEALTH_TELEMETRY_PATH:-$HOME/.local/state/agent-team/host-telemetry.json}
  if [ ! -f "$path" ]; then
    echo "telemetry missing"
    return 0
  fi
  bounded 10 python3 - "$path" "${FLEET_HEALTH_NOW:-}" <<'PY' 2>/dev/null || echo "telemetry unreadable"
import json, sys
from datetime import datetime

path, now_raw = sys.argv[1], sys.argv[2]
try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
except (OSError, ValueError):
    print("telemetry unreadable")
    sys.exit(0)
if not isinstance(data, dict):
    print("telemetry unreadable")
    sys.exit(0)

now_ts = float(now_raw) if now_raw else datetime.now().timestamp()
gen = data.get("generated_at")
if isinstance(gen, str) and gen:
    try:
        dt = datetime.fromisoformat(gen.replace("Z", "+00:00"))
        if dt.tzinfo is None:
            dt = dt.astimezone()
        age = max(0, int(now_ts - dt.timestamp()))
        print(f"telemetry_age_s {age}")
    except ValueError:
        print("telemetry_age_s invalid")
else:
    print("telemetry_age_s invalid")

agy = data.get("agy")
if isinstance(agy, dict):
    if isinstance(agy.get("signed_in"), bool):
        print(f"telemetry_agy_signed_in {1 if agy['signed_in'] else 0}")
    pools = agy.get("pools")
    if isinstance(pools, dict):
        for pname in sorted(pools):
            p = pools[pname]
            if not isinstance(p, dict):
                continue
            safe_name = "".join(c for c in str(pname) if c.isalnum() or c in "_-") or "pool"
            w = p.get("weekly_remaining_pct")
            h = p.get("five_hour_remaining_pct")
            rem = []
            if isinstance(w, (int, float)):
                rem.append(w)
            if isinstance(h, (int, float)):
                rem.append(h)
            if rem:
                print(f"telemetry_agy_pool {safe_name} {min(rem):g}")

claude = data.get("claude")
if isinstance(claude, dict):
    if isinstance(claude.get("logged_in"), bool):
        print(f"telemetry_claude_logged_in {1 if claude['logged_in'] else 0}")
    used = claude.get("weekly_used_pct")
    if isinstance(used, (int, float)):
        print(f"telemetry_claude_weekly_used {used:g}")

orca = data.get("orca")
if isinstance(orca, dict) and isinstance(orca.get("alive"), bool):
    print(f"telemetry_orca_alive {1 if orca['alive'] else 0}")

print("telemetry ok")
PY
}

probe_main() { # [--tier fast|medium|deep] <db targets> <repo>...
  local tier=deep
  if [ "${1:-}" = --tier ]; then
    tier=${2:-deep}
    shift 2
  fi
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
  # All parts run at once. Each prints in one write when it ends, so a slow part never costs the host the others.
  if [ "$tier" = fast ]; then
    for part in "probe_resources $os" probe_orca_liveness probe_telemetry; do
      # shellcheck disable=SC2086 # the parts above are fixed words
      { work=$($part 2>/dev/null); [ -z "$work" ] || printf '%s\n' "$work"; } &
    done
    { work=$(probe_support_bots "$dotfiles" "$os"); [ -z "$work" ] || printf '%s\n' "$work"; } &
  elif [ "$tier" = medium ]; then
    for part in probe_runners probe_versions probe_node_pin; do
      # shellcheck disable=SC2086 # the parts above are fixed words
      { work=$($part 2>/dev/null); [ -z "$work" ] || printf '%s\n' "$work"; } &
    done
    { work=$(probe_worktrees "$dotfiles" "$@"); [ -z "$work" ] || printf '%s\n' "$work"; echo "worktrees_read 1"; } &
    { work=$(probe_host_check "$dotfiles" "$db"); [ -z "$work" ] || printf '%s\n' "$work"; } &
  else
    for part in "probe_resources $os" probe_wrap_up probe_browsers probe_runners probe_versions probe_node_pin \
      "probe_launchagents $os" \
      "probe_login claude claude auth status" "probe_login gh gh auth status" "probe_login codex codex login status"; do
      # shellcheck disable=SC2086 # the parts above are fixed words
      { work=$($part 2>/dev/null); [ -z "$work" ] || printf '%s\n' "$work"; } &
    done
    { work=$(probe_worktrees "$dotfiles" "$@"); [ -z "$work" ] || printf '%s\n' "$work"; echo "worktrees_read 1"; } &
    { work=$(probe_support_bots "$dotfiles" "$os"); [ -z "$work" ] || printf '%s\n' "$work"; } &
    { work=$(probe_host_check "$dotfiles" "$db"); [ -z "$work" ] || printf '%s\n' "$work"; } &
  fi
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
do_alert=0
tier=deep
out_dir=${XDG_STATE_HOME:-$HOME/.local/state}/agent-team
state_path=${FLEET_HEALTH_STATE:-}
while [ $# -gt 0 ]; do
  case "$1" in
    --json | --md | --check)
      [ "$view" = summary ] || die "use only one of --json, --md and --check"
      view=${1#--}; shift ;;
    --tier)
      [ -n "${2:-}" ] || die "--tier needs fast, medium or deep"
      case "$2" in fast | medium | deep) tier=$2 ;; *) die "--tier must be fast, medium or deep" ;; esac
      shift 2 ;;
    --auto-heal) auto_heal=1; shift ;;
    --alert) do_alert=1; shift ;;
    --out-dir)
      [ -n "${2:-}" ] || die "--out-dir needs a folder"
      out_dir=$2; shift 2 ;;
    --state)
      [ -n "${2:-}" ] || die "--state needs a path"
      state_path=$2; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "fleet-health-check: unknown argument" >&2; usage >&2; exit 2 ;;
  esac
done
[ -n "$state_path" ] || state_path="$out_dir/fleet-health-state.json"
command -v python3 >/dev/null 2>&1 || die "python3 is required"

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
python3 - "$here" "$view" "$out_dir" "$auto_heal" "$tier" "$do_alert" "$state_path" <<'PY'
import importlib.util, json, os, re, shlex, socket, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime

HERE, VIEW, OUT_DIR = sys.argv[1:4]
AUTO_HEAL = sys.argv[4] == "1"
TIER = sys.argv[5]
DO_ALERT = sys.argv[6] == "1"
STATE_PATH = os.path.expanduser(sys.argv[7])
ENV = os.environ
DISK_P0_GB, DISK_P1_GB, WRAP_UP_MAX_HOURS = 50, 100, 16
CLAUDE_CEILING, PUBLISH_TIMEOUT = 99, 35
LOAD_PER_CORE, RAM_MIN_GB = 2, 1
TELEMETRY_MAX_AGE_S = 900
SSH_DEBOUNCE_TICKS = 2
HOST_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._@-]*")
RUNNER_RE = re.compile(r"actions-runner[A-Za-z0-9._-]*")
TARGET_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*:[0-9]{1,5}")

_ha_path = os.path.join(HERE, "lib", "health-alert.py")
if not os.path.isfile(_ha_path):
    _ha_path = os.path.join(ENV.get("FLEET_HEALTH_DOTFILES") or os.path.expanduser("~/dotfiles"), "script", "lib", "health-alert.py")
if not os.path.isfile(_ha_path):
    print("fleet-health-check: missing script/lib/health-alert.py", file=sys.stderr)
    sys.exit(2)
_ha_spec = importlib.util.spec_from_file_location("health_alert", _ha_path)
ha = importlib.util.module_from_spec(_ha_spec)
_ha_spec.loader.exec_module(ha)


def die(text):
    print(f"fleet-health-check: {text}", file=sys.stderr)
    sys.exit(2)


def clean(text):
    """Report text: no secret, no control character, no dash as punctuation."""
    return ha.clean(text)


def now_epoch():
    raw = ENV.get("FLEET_HEALTH_NOW")
    if raw:
        try:
            return float(raw)
        except ValueError:
            die("FLEET_HEALTH_NOW must be a unix timestamp")
    return datetime.now().timestamp()


def now_iso():
    return ha.now_iso(now_epoch())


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
    out, rc = ha.run_cmd(cmd, timeout=timeout, stdin_text=stdin, env=env)
    return out, (None if rc == 124 else rc)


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
    probe_args = ["--probe", *(["--tier", TIER] if TIER != "deep" else []), " ".join(DB_TARGETS), *REPOS]
    out, rc = run_on(host, "fleet-health-check.sh", probe_args, TIMEOUT)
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


def check_claude(got, host, agents):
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


def check_telemetry(got, facts):
    """Summarize host-telemetry.json auth/quota without touching remote keychains."""
    state = (got.get("telemetry") or [""])[0]
    if state == "missing":
        return "skip", "no host-telemetry.json on host"
    if state != "ok":
        return "P2", "host-telemetry.json unreadable"
    issues = []
    level = "ok"
    age_raw = (got.get("telemetry_age_s") or [""])[0]
    if age_raw.isdigit():
        age = int(age_raw)
        facts["telemetry_age_s"] = age
        if age > TELEMETRY_MAX_AGE_S:
            level = "P2"
            issues.append(f"telemetry stale ({age}s old)")
    else:
        level = "P2"
        issues.append("telemetry timestamp unreadable")
    if (got.get("telemetry_agy_signed_in") or [""])[0] == "0":
        level = "P1"
        issues.append("agy signed out")
    for line in got.get("telemetry_agy_pool", []):
        pname, _, rem = line.partition(" ")
        try:
            if float(rem) <= 0:
                level = "P1"
                issues.append(f"agy pool {pname} exhausted")
        except ValueError:
            pass
    if (got.get("telemetry_claude_logged_in") or [""])[0] == "0":
        level = "P1"
        issues.append("claude logged out")
    used_raw = (got.get("telemetry_claude_weekly_used") or [""])[0]
    try:
        if used_raw and float(used_raw) >= 100:
            level = "P1"
            issues.append("claude weekly quota exhausted")
    except ValueError:
        pass
    if not issues:
        return "ok", "host-telemetry fresh and auth ok"
    return level, "; ".join(issues)


def check_orca_liveness(got):
    """Fast Orca liveness from telemetry or local orca CLI."""
    tel_orca = (got.get("telemetry_orca_alive") or [""])[0]
    cli = (got.get("orca_cli") or [""])[0]
    if tel_orca == "0":
        return "P1", "orca reported dead in host-telemetry.json"
    if cli == "dead":
        return "P1", "orca --version failed"
    if cli == "missing":
        return "P1", "orca is not installed"
    return "ok", "orca alive"


def check_all(host):
    """One host's report row."""
    if TIER == "deep":
        with ThreadPoolExecutor(max_workers=2) as pool:
            probing, asking = pool.submit(probe, host), pool.submit(read_agents, host)
            (got, problem), agents = probing.result(), asking.result()
    else:
        got, problem = probe(host)
        agents = None
    facts, rows = {}, []
    if problem:
        rows.append(("ssh", "P0", f"unreachable: {problem}"))
    elif TIER == "fast":
        rows.append(("ssh", "ok", "reachable"))
        rows += [r for r in check_resources(got, facts) if r[0] == "disk"]
        rows.append(("orca_liveness", *check_orca_liveness(got)))
        rows.append(("telemetry", *check_telemetry(got, facts)))
        rows.append(("support_bots", *check_support_bots(got)))
    elif TIER == "medium":
        rows.append(("ssh", "ok", "reachable"))
        rows.append(("runners", *check_runners(got, facts)))
        rows.append(("toolchain", *check_toolchain(got, facts)))
        rows += check_host(got)
        rows.append(("worktrees", *check_worktrees(got, facts)))
    else:
        rows.append(("ssh", "ok", "reachable"))
        rows += check_resources(got, facts)
        rows.append(("wrap_up", *check_wrap_up(got, facts)))
        rows.append(("worktrees", *check_worktrees(got, facts)))
        rows.append(("browsers", *check_browsers(got, facts)))
        rows.append(("launchagents", *check_launchagents(got)))
        rows.append(("support_bots", *check_support_bots(got)))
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
    alert = lambda name: name in row and row[name]["level"] in ("P0", "P1")
    found = {}
    if "claude" in row:
        reason = claude_reason(got, agents, row["claude"]["level"])
        if reason:
            found["claude"] = ["--claude-reason", reason]
    if "toolchain" in row and (facts.get("versions", {}).get("node") in ("missing", "unreadable") or got.get("node_pin") == ["differ"]):
        found["toolchain"] = []
    if alert("disk") and "disk_free_gb" in facts:
        found["disk"] = []
    if facts.get("dead_worktrees"):
        found["worktrees"] = []
    if alert("wrap_up"):
        found["wrap_up"] = []
    if "orca_daemon" in row:
        pid = re.search(r"orca_daemon_mismatch \S+ \S+ (\d+)\.", row["orca_daemon"]["detail"])
        if pid:
            found["orca_daemon"] = ["--daemon-pid", pid[1]]
    dead = [name for name, state in facts.get("runners", {}).items() if state == "dead" and RUNNER_RE.fullmatch(name)]
    if dead:
        found["runners"] = [arg for name in dead for arg in ("--runner", name)]
    if "support_bots" in row and any(re.search(r"\[heal_class=(bootstrap|kickstart|recreate_terminal)\]$", v) for v in got.get("support_bot", [])):
        found["support_bots"] = []
    return found


def heal_fingerprints_for(host, check, extra):
    """Return [(target, code, fp)] matching fleet-health-heal.sh for one recoverable check."""
    if check == "support_bots":
        return []
    if check == "claude":
        reason = extra[1] if len(extra) >= 2 and extra[0] == "--claude-reason" else "no-reading"
        return [(check, reason, ha.fingerprint(host, "fleet", check, reason))]
    if check == "toolchain":
        return [(check, "node_pin", ha.fingerprint(host, "fleet", check, "node_pin"))]
    if check == "disk":
        return [(check, "low_disk", ha.fingerprint(host, "fleet", check, "low_disk"))]
    if check == "worktrees":
        return [(check, "dead_worktrees", ha.fingerprint(host, "fleet", check, "dead_worktrees"))]
    if check == "wrap_up":
        return [(check, "wrap_up", ha.fingerprint(host, "fleet", check, "wrap_up"))]
    if check == "orca_daemon":
        pid = extra[1] if len(extra) >= 2 and extra[0] == "--daemon-pid" else "unknown"
        return [(check, f"pid_{pid}", ha.fingerprint(host, "fleet", check, f"pid_{pid}"))]
    if check == "runners":
        runners = [extra[i + 1] for i in range(len(extra) - 1) if extra[i] == "--runner"]
        return [(name, "runner_dead", ha.fingerprint(host, "fleet", name, "runner_dead")) for name in runners]
    return [(check, check, ha.fingerprint(host, "fleet", check, check))]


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


def heal(host, heal_attempts):
    """One bounded recovery pass on the host, enforcing persistent heal_attempts."""
    found = RECOVERABLE[host]
    to_heal = {}
    escalated = []
    for check, extra in found.items():
        if check == "support_bots":
            to_heal[check] = extra
            continue
        fps = heal_fingerprints_for(host, check, extra)
        if check == "runners":
            pending = [(name, code, fp) for name, code, fp in fps if ha.get_heal_attempt(heal_attempts, fp) is None]
            for name, _, fp in fps:
                prev = ha.get_heal_attempt(heal_attempts, fp)
                if prev is not None:
                    when = prev.get("attempted_at") or "earlier run"
                    escalated.append({"host": host, "check": check, "action": f"restart GitHub runner {name}",
                                      "status": "escalate", "detail": f"heal already attempted once at {when}; escalate"})
            if pending:
                to_heal[check] = [arg for name, _, _ in pending for arg in ("--runner", name)]
        else:
            prev = ha.get_heal_attempt(heal_attempts, fps[0][2]) if fps else None
            if prev is not None:
                when = prev.get("attempted_at") or "earlier run"
                escalated.append({"host": host, "check": check, "action": "escalate",
                                  "status": "escalate", "detail": f"heal already attempted once at {when}; escalate"})
            else:
                to_heal[check] = extra
    if not to_heal:
        return escalated

    args = ["--budget", str(HEAL_TIMEOUT), "--host", host, "--org", ORG, *(["--coordinator"] if is_local(host) else [])]
    if set(to_heal) & {"disk", "worktrees", "wrap_up"}:
        args += [arg for repo in REPOS for arg in ("--repo", repo)]
    out, _ = run_on(host, "fleet-health-heal.sh", args + [arg for extra in to_heal.values() for arg in extra] + list(to_heal),
                    HEAL_TIMEOUT + 15)
    heals = list(escalated)
    for line in out.splitlines():
        part = line.split("\t")
        if len(part) != 5 or part[0] != "heal" or part[1] not in to_heal or part[2] not in ("healed", "failed", "deferred", "escalate"):
            continue
        _, check, status, action, detail = part
        if check == "claude" and status == "healed":
            detail += share_reading(host, to_heal["claude"][1])
        heals.append({"host": host, "check": check, "action": clean(action), "status": status, "detail": clean(detail)})
    for check in to_heal:
        if not any(h["check"] == check for h in heals):
            heals.append({"host": host, "check": check, "action": "recovery pass", "status": "failed",
                          "detail": "the pass gave no result for this check"})
    return heals


def record_fleet_heals(heals, heal_attempts, pre_recoverable):
    """Persist healed/failed attempts (never deferred/escalate) into coordinator heal_attempts."""
    changed = False
    ts = now_iso()
    for h in heals:
        if h["status"] not in ("healed", "failed"):
            continue
        host, check = h["host"], h["check"]
        if check == "support_bots":
            continue
        extra = pre_recoverable.get(host, {}).get(check, [])
        fps = heal_fingerprints_for(host, check, extra)
        if check == "runners":
            runner_name = h["action"].split()[-1] if h["action"] else ""
            fps = [item for item in fps if item[0] == runner_name]
        for target, code, fp in fps:
            ha.record_heal_attempt(
                heal_attempts,
                fp,
                {"kind": check, "target": target, "code": code, "action": h["action"], "status": h["status"], "detail": h["detail"]},
                attempted_at=ts,
                host=host,
            )
            changed = True
    return changed


def load_alert_config():
    named = ENV.get("FLEET_HEALTH_ALERT_CONFIG") or ""
    paths = [os.path.expanduser(named)] if named else [
        os.path.expanduser("~/.config/agent-team/fleet-health.json"),
        os.path.expanduser("~/.config/agent-team/support-bot-health.json"),
    ]
    for path in paths:
        if not os.path.isfile(path):
            continue
        try:
            with open(path, encoding="utf-8") as f:
                cfg = json.load(f)
            if isinstance(cfg, dict):
                alert = cfg.get("alert")
                return alert if isinstance(alert, dict) else {}
        except (OSError, ValueError):
            continue
    return {}


def update_ssh_strikes(hosts, state):
    """Track consecutive unreachable SSH ticks per host. Returns (changed, debounced_hosts)."""
    strikes = state.setdefault("ssh_strikes", {})
    if not isinstance(strikes, dict):
        strikes = {}
        state["ssh_strikes"] = strikes
    changed = False
    debounced = set()
    for h in hosts:
        host = h["host"]
        if h["reachable"]:
            if host in strikes:
                del strikes[host]
                changed = True
            continue
        count = int(strikes.get(host, 0)) + 1
        strikes[host] = count
        changed = True
        if count < SSH_DEBOUNCE_TICKS:
            debounced.add(host)
            for c in h["checks"]:
                if c["name"] == "ssh":
                    c["detail"] = clean(f"strike {count}/{SSH_DEBOUNCE_TICKS} awaiting confirmation, {c['detail']}")
                    if TIER == "fast":
                        c["level"] = "P2"
            h["status"] = status_of(h["checks"])
    return changed, debounced


def build_alert_faults(hosts, debounced_ssh):
    """Convert P0/P1 checks to shared health-alert fault dicts, suppressing tick-1 SSH P0 pushes."""
    faults = []
    for h in hosts:
        host = h["host"]
        for c in h["checks"]:
            if c["level"] not in ("P0", "P1"):
                continue
            if c["name"] == "ssh" and host in debounced_ssh:
                continue
            code = "unreachable" if c["name"] == "ssh" else c["name"]
            faults.append({
                "host": host,
                "kind": c["name"],
                "target": host,
                "level": c["level"],
                "code": code,
                "heal_class": "auto_heal" if c["name"] in RECOVERABLE.get(host, {}) else "escalate",
                "detail": c["detail"],
                "fingerprint": ha.fingerprint(host, c["name"], host, code),
            })
    return faults


def clear_remote_attempts(cleared_by_host):
    """Tell each host whose faults cleared to remove those fingerprints from its local heal ledger."""
    for host, fps in cleared_by_host.items():
        if not fps:
            continue
        args = [arg for fp in fps for arg in ("--clear-fp", fp)]
        run_on(host, "fleet-health-heal.sh", args, 20)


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
REPORT_BASE = "fleet-health-daily" if TIER == "deep" else f"fleet-health-{TIER}"

state_dirty = False
state = ha.load_state(STATE_PATH, label="fleet-health-check") if (AUTO_HEAL or DO_ALERT or TIER == "fast") else {"schema": 1, "active": {}, "heal_attempts": {}}
heal_attempts = state.setdefault("heal_attempts", {})

with ThreadPoolExecutor(max_workers=len(HOSTS)) as pool:
    hosts = list(pool.map(check_all, HOSTS))
    pre_recoverable = {k: dict(v) for k, v in RECOVERABLE.items()}
    heals = []
    sick = [host for host in HOSTS if RECOVERABLE[host]] if AUTO_HEAL else []
    if sick:
        # The organization every host should use is the one of the Claude account active on this host.
        ORG = run_on(LOCAL, "fleet-health-heal.sh", ["--active-org"], 25)[0].strip() \
            if any("claude" in RECOVERABLE[host] for host in sick) else ""
        heals = [h for rows in pool.map(lambda h: heal(h, heal_attempts), sick) for h in rows]
        ran_hosts = [host for host in sick if any(h["status"] != "escalate" for h in heals if h["host"] == host)]
        if ran_hosts:
            again = dict(zip(ran_hosts, pool.map(check_all, ran_hosts)))
            hosts = [again.get(h["host"], h) for h in hosts]
            confirm(heals, again)
        if record_fleet_heals(heals, heal_attempts, pre_recoverable):
            state_dirty = True

debounced_ssh = set()
if AUTO_HEAL or DO_ALERT or TIER == "fast":
    strikes_changed, debounced_ssh = update_ssh_strikes(hosts, state)
    if strikes_changed:
        state_dirty = True

evaluated_checks = {h["host"]: {c["name"] for c in h["checks"]} for h in hosts}
if AUTO_HEAL or DO_ALERT:
    active_heal_fps = set()
    for h in hosts:
        host = h["host"]
        for check, extra in RECOVERABLE.get(host, {}).items():
            for _, _, fp in heal_fingerprints_for(host, check, extra):
                active_heal_fps.add(fp)
    cleared_by_host = {}
    for fp, entry in heal_attempts.items():
        if fp in active_heal_fps or not isinstance(entry, dict):
            continue
        ehost, ekind = entry.get("host"), entry.get("kind")
        if ehost and ekind in evaluated_checks.get(ehost, set()):
            cleared_by_host.setdefault(ehost, []).append(fp)
    pruned = ha.prune_cleared_attempts(
        heal_attempts,
        active_heal_fps,
        scope_filter=lambda e: e.get("kind") in evaluated_checks.get(e.get("host"), set()),
    )
    if pruned:
        state_dirty = True
        clear_remote_attempts(cleared_by_host)

alerts_sent = 0
recoveries_sent = 0
if DO_ALERT:
    alert_faults = build_alert_faults(hosts, debounced_ssh)
    alerts_sent, recoveries_sent = ha.process_alerts(
        LOCAL,
        alert_faults,
        state,
        load_alert_config(),
        alert_cmd_env=ENV.get("FLEET_HEALTH_ALERT_CMD") or "",
        gh_bin=ENV.get("FLEET_HEALTH_GH") or "gh",
        env_prefix="FLEET_HEALTH",
        marker_prefix="fleet-health-fp",
        default_labels=["P1", "fleet-health"],
        default_prefix="[fleet-health]",
        label="fleet-health-check",
        timestamp=now_iso(),
        env=ENV,
        scope_filter=lambda prev: prev.get("kind") in evaluated_checks.get(prev.get("host"), set()),
    )
    state_dirty = True

if state_dirty:
    try:
        ha.save_state(STATE_PATH, state, prefix=".fleet-health-state.")
    except OSError as e:
        die(f"cannot write state file {STATE_PATH}: {e.strerror}")

alerts = sorted(({"level": c["level"], "host": h["host"], "check": c["name"], "detail": c["detail"]}
                 for h in hosts for c in h["checks"] if c["level"].startswith("P")), key=lambda a: a["level"])
report = {"schema": 1, "generated_at": now_iso(),
          "status": status_of(alerts), "hosts": hosts, "alerts": alerts}
if TIER != "deep":
    report["tier"] = TIER
if AUTO_HEAL:
    report["heals"] = heals
if DO_ALERT:
    report["alerts_sent"] = alerts_sent
    report["recoveries_sent"] = recoveries_sent
as_json, as_md = json.dumps(report, indent=2) + "\n", markdown(report)
try:
    os.makedirs(OUT_DIR, exist_ok=True)
    write_atomic(f"{REPORT_BASE}.json", as_json)
    write_atomic(f"{REPORT_BASE}.md", as_md)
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
