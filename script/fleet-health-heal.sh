#!/usr/bin/env bash
# One bounded recovery pass on one fleet host (#2991). fleet-health-check.sh --auto-heal sends this file to the host over
# ssh stdin, or runs it here for its own host. Each check named gets at most one attempt; nothing is retried or looped.
#
# Usage: fleet-health-heal.sh [option]... <check>...
#        fleet-health-heal.sh --active-org
#        fleet-health-heal.sh --clear-fp <fp>...
#   <check>               claude, runners, orca_daemon, toolchain, memory, disk, worktrees, wrap_up, support_bots or ai_quota
#   --active-org          print the organization UUID of the Claude account active on this host, then exit
#   --clear-fp <fp>       remove a cleared fault fingerprint from the persistent heal_attempts ledger (repeatable)
#   --claimed-fp <fp>     fingerprint already atomically claimed by fleet-health-check.sh on this same state file (repeatable)
#   --state <path>        persistent heal ledger JSON (default ${FLEET_HEALTH_HEAL_STATE:-${XDG_STATE_HOME:-~/.local/state}/agent-team/fleet-health-state.json})
#   --host <name>         host name used in fault fingerprints (default hostname -s)
#   --coordinator         this host is the coordinator: Orca is never restarted here
#   --budget <seconds>    time for the whole pass (default 280)
#   --org <uuid>          the coordinator's Claude organization
#   --claude-reason <r>   mismatch, exhausted or no-reading
#   --daemon-pid <pid>    the PID from orca_daemon_mismatch
#   --runner <folder>     a dead runner's folder name under the home folder (repeatable)
#   --repo <dir>          a repo whose dead worktrees may go (repeatable)
# Exit 0 the pass ran (read the lines for each result), 1 --active-org found none, 2 usage error.
#
# Prints one line per attempt: heal<TAB>check<TAB>healed|failed|deferred|escalate<TAB>action<TAB>detail. The texts are fixed words
# and counts. What a command said is never printed, so no token or email leaves the host.
#
# It never signs in, never touches a credential, never deletes a Time Machine snapshot, and removes files only through
# nm_store_prune and wrap-up.sh, which keep every worktree with a live terminal, open PR, uncommitted or unpushed work.
# Each fault fingerprint gets at most 1 bounded attempt until it clears (via script/lib/health-alert.py); subsequent runs
# downgrade to escalate and perform 0 heals.
# Test seams: FLEET_HEALTH_DOTFILES, FLEET_HEALTH_PATH, FLEET_HEALTH_HEAL_STATE, FLEET_HEALTH_NOW, and those of lib/orca-daemon.sh.
set -uo pipefail

usage() { sed -n '/^# Usage:/,/^# Exit /s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; }
die() { echo "fleet-health-heal: $*" >&2; exit 2; }
say() { printf 'heal\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4"; } # <check> <status> <action> <detail>
left() { echo $((budget - SECONDS)); }
at_most() { if [ "$(left)" -lt "$1" ]; then left; else echo "$1"; fi; } # <seconds>: that, or what the pass has left

resolve_health_alert_lib() {
  local here=""
  if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
    here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  fi
  if [ -n "$here" ] && [ -f "$here/lib/health-alert.py" ]; then
    printf '%s\n' "$here/lib/health-alert.py"
  elif [ -f "$dotfiles/script/lib/health-alert.py" ]; then
    printf '%s\n' "$dotfiles/script/lib/health-alert.py"
  fi
}

fp_for() { # <target> <code>
  [ -n "$health_alert_lib" ] || return 0
  python3 "$health_alert_lib" fingerprint "$host_name" fleet "$1" "$2" 2>/dev/null || true
}

attempt_allowed() { # <check> <fp> <target> <code> <action>: atomically claims fp under flock
  local check=$1 fp=$2 target=${3:-$1} code=${4:-$1} action=${5:-heal} when="" rc=0
  case " ${claimed_fps_str:-} " in
    *" $fp "*) [ -n "$fp" ] && return 0 ;;
  esac
  if ! command -v python3 >/dev/null 2>&1 || [ -z "$health_alert_lib" ]; then
    say "$check" escalate escalate "heal ledger unavailable; cannot safely verify prior attempts"
    return 1
  fi
  [ -n "$fp" ] || return 0
  local now_args=()
  [ -z "${FLEET_HEALTH_NOW:-}" ] || now_args=(--now "$FLEET_HEALTH_NOW")
  when=$(python3 "$health_alert_lib" claim-attempt \
    --state "$state_path" --fp "$fp" --host "$host_name" \
    --kind "$check" --target "$target" --code "$code" \
    --action "$action" --detail "claimed by active heal pass" \
    ${now_args[@]+"${now_args[@]}"} 2>/dev/null) || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) say "$check" escalate escalate "heal already attempted once at ${when:-earlier run}; escalate"; return 1 ;;
    *) say "$check" escalate escalate "heal ledger check failed (exit $rc); escalate"; return 1 ;;
  esac
}

release_claim() { # <fp>: release an in_progress claim when a check deferred before completing
  local fp=$1
  [ -n "$health_alert_lib" ] && [ -n "$fp" ] || return 0
  case " ${recorded_fps:-} " in *" $fp "*) return 0 ;; esac
  if ! python3 "$health_alert_lib" clear-attempts --state "$state_path" --fp "$fp" >/dev/null 2>&1; then
    echo "fleet-health-heal: failed to release heal claim for $fp" >&2
  fi
}

record_attempt() { # <check> <fp> <target> <code> <status> <action> <detail>
  local check=$1 fp=$2 target=$3 code=$4 status=$5 action=$6 detail=$7
  case "$status" in
    healed | failed)
      [ -n "$health_alert_lib" ] && [ -n "$fp" ] || return 0
      recorded_fps="${recorded_fps:-} $fp"
      local now_args=()
      [ -z "${FLEET_HEALTH_NOW:-}" ] || now_args=(--now "$FLEET_HEALTH_NOW")
      if ! python3 "$health_alert_lib" record-attempt \
        --state "$state_path" --fp "$fp" --host "$host_name" \
        --kind "$check" --target "$target" --code "$code" \
        --action "$action" --status "$status" --detail "$detail" \
        ${now_args[@]+"${now_args[@]}"} >/dev/null 2>&1; then
        echo "fleet-health-heal: failed to record heal attempt for $check ($fp)" >&2
      fi
      ;;
    deferred)
      release_claim "$fp"
      ;;
  esac
}

say_rec() { # <check> <fp> <target> <code> <status> <action> <detail>
  say "$1" "$5" "$6" "$7"
  record_attempt "$1" "$2" "$3" "$4" "$5" "$6" "$7"
}

# Runs a command with a time limit and ends its whole process group at the limit (exit 142): TERM, then KILL after 5 s.
limited() {
  [ "$1" -gt 0 ] || return 142
  perl -e '
    my $limit = shift; my $pid = fork; defined $pid or exit 127;
    if (!$pid) { setpgrp(0, 0); exec @ARGV or exit 127 }
    $SIG{ALRM} = sub {
      kill TERM => -$pid;
      for (1 .. 50) { waitpid($pid, 1); last unless kill 0 => -$pid; select undef, undef, undef, 0.1 }
      kill KILL => -$pid; exit 142;
    };
    alarm $limit; waitpid $pid, 0;
    exit($? & 127 ? 128 + ($? & 127) : $? >> 8)' "$@"
}

# --- claude: select the account of the coordinator's organization.

# Reads `orca account list --json`. "org" prints the active organization. "pick <org> <reason>" prints the account to
# select (system or an id), "none" when no account belongs to that organization, "full" when each one is used up.
claude_accounts() {
  limited "$(at_most 20)" orca account list --json 2>/dev/null | python3 -c '
import json, sys
CEILING = 99
try:
    result = json.load(sys.stdin)["result"]
    claude, limits = result["claude"], result.get("rateLimits") or {}
    accounts = claude.get("accounts") or []
except (ValueError, KeyError, TypeError):
    sys.exit(1)
active = claude.get("activeAccountId") or "system"
orgs = {"system": claude.get("systemDefaultOrganizationUuid")}
orgs.update({a["id"]: a.get("organizationUuid") for a in accounts})
if sys.argv[1] == "org":
    print(orgs.get(active) or "")
    sys.exit(0 if orgs.get(active) else 1)
def used(row):
    try:
        return float(row["weekly"]["usedPercent"])
    except (KeyError, TypeError, ValueError):
        return None
weekly = {active: used(limits.get("claude"))}
for row in limits.get("inactiveClaudeAccounts") or []:
    weekly[row.get("accountId") or "system"] = used(row.get("rateLimits"))
org, reason = sys.argv[2:4]
same = [k for k, v in orgs.items() if v and v == org]
if not same:
    print("none")
    sys.exit()
if reason == "exhausted":
    same = [k for k in same if k != active]
# The own sign in of the host may have no reading. A managed account needs one, except the account already in use.
free = [k for k in same if (weekly.get(k) is None and k in ("system", active)) or
        (weekly.get(k) is not None and weekly[k] < CEILING)]
free.sort(key=lambda k: (k != "system", weekly.get(k) if weekly.get(k) is not None else 0))
print(free[0] if free else "full")' "$@"
}

# Drops pct/observed_at from claude-accounts.last-good.json while keeping each account's saved resets_at.
clear_claude_last_good() { # <path>
  python3 -c '
import datetime, json, math, os, sys, tempfile
path = sys.argv[1]
try:
    os.lstat(path)
except FileNotFoundError:
    sys.exit(0)
except OSError:
    sys.exit(1)
try:
    with open(path, encoding="utf-8") as f:
        saved = json.load(f)
except (OSError, ValueError):
    sys.exit(1)
if not isinstance(saved, dict) or not os.access(path, os.W_OK):
    sys.exit(1)
def valid_resets(raw):
    if isinstance(raw, bool) or raw is None:
        return None
    try:
        ts = float(raw)
    except (TypeError, ValueError):
        if not isinstance(raw, str):
            return None
        iso = raw[:-1] + "+00:00" if raw.endswith(("Z", "z")) else raw
        try:
            ts = datetime.datetime.fromisoformat(iso).timestamp()
        except ValueError:
            return None
    return ts if math.isfinite(ts) else None
kept = {}
for key, entry in saved.items():
    if isinstance(entry, dict):
        ts = valid_resets(entry.get("resets_at"))
        if ts is not None:
            kept[key] = {"resets_at": ts}
parent = os.path.dirname(os.path.abspath(path)) or "."
tmp = None
try:
    fd, tmp = tempfile.mkstemp(prefix=".claude-last-good-", suffix=".tmp", dir=parent)
    try:
        out = os.fdopen(fd, "w", encoding="utf-8")
    except Exception:
        os.close(fd)
        raise
    with out:
        json.dump(kept, out, allow_nan=False)
        out.flush()
    os.replace(tmp, path)
except Exception:
    if tmp:
        try:
            os.unlink(tmp)
        except OSError:
            pass
    sys.exit(1)
' "$1" >/dev/null 2>&1
}

heal_claude() {
  local action="select the Claude account of the coordinator's organization" pick kind fp last_good
  fp=$(fp_for claude "$reason")
  attempt_allowed claude "$fp" claude "$reason" "$action" || return 0
  [ -n "$org" ] || { say_rec claude "$fp" claude "$reason" failed "$action" "the coordinator's organization could not be read"; return; }
  pick=$(claude_accounts pick "$org" "$reason") || pick=''
  case "$pick" in
    '') say_rec claude "$fp" claude "$reason" failed "$action" "the Orca account list could not be read"; return ;;
    none) say_rec claude "$fp" claude "$reason" failed "$action" "no account of that organization on this host, a person must sign in"; return ;;
    full) say_rec claude "$fp" claude "$reason" failed "$action" "every other account of that organization is at the weekly limit or has no reading"; return ;;
    system) kind="the host's own sign in" ;;
    *) kind="a managed account" ;;
  esac
  if ! limited "$(at_most 20)" orca account select --agent claude --account "$pick" >/dev/null 2>&1; then
    say_rec claude "$fp" claude "$reason" failed "$action" "orca account select failed for $kind"; return
  fi
  last_good="${USAGE_GATE_STATE:-$HOME/.claude/state/usage-gate}/claude-accounts.last-good.json"
  if ! clear_claude_last_good "$last_good"; then
    say_rec claude "$fp" claude "$reason" failed "$action" "selected $kind, but the old usage reading could not be cleared"; return
  fi
  say_rec claude "$fp" claude "$reason" healed "$action" "selected $kind and cleared the old usage reading"
}

# --- toolchain: install the pinned Node.

heal_toolchain() {
  local action="install the pinned Node with asdf" asdf pin rc=0 fp
  fp=$(fp_for toolchain node_pin)
  attempt_allowed toolchain "$fp" toolchain node_pin "$action" || return 0
  asdf=$(command -v asdf) || asdf="$HOME/.asdf/bin/asdf"
  [ -x "$asdf" ] || { say_rec toolchain "$fp" toolchain node_pin failed "$action" "asdf is not installed"; return; }
  pin=$(awk '$1 == "nodejs" { print $2; exit }' "$HOME/.tool-versions" 2>/dev/null)
  [[ "$pin" =~ ^[0-9]+(\.[0-9]+)*$ ]] || { say_rec toolchain "$fp" toolchain node_pin failed "$action" "the home .tool-versions pins no Node version"; return; }
  action="install Node $pin with asdf"
  (cd "$HOME" && limited "$(at_most 200)" "$asdf" install nodejs "$pin") >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) say_rec toolchain "$fp" toolchain node_pin healed "$action" "asdf install finished" ;;
    142) say_rec toolchain "$fp" toolchain node_pin failed "$action" "asdf install hit its time limit" ;;
    *) say_rec toolchain "$fp" toolchain node_pin failed "$action" "asdf install failed (exit $rc)" ;;
  esac
}

# --- runners: restart the service that is already configured. A runner without one is a person's step.

runner_service() { # <runner folder>: prints the LaunchAgent label or the systemd unit
  local dir=$1 file name='' found=''
  if [ -f "$dir/.service" ]; then
    name=$(sed -n 1p "$dir/.service")
  elif [ "$os" = Darwin ]; then
    for file in "$HOME"/Library/LaunchAgents/actions.runner.*.plist; do
      [ -f "$file" ] && grep -Eq "[>/]${dir##*/}[</]" "$file" && found=$file && break
    done
    name=$found
  else
    for file in "$HOME"/.config/systemd/user/*.service; do
      [ -f "$file" ] && grep -Eq "/${dir##*/}(/|$)" "$file" && found=$file && break
    done
    name=$found
  fi
  name=${name##*/}
  [ "$os" != Darwin ] || name=${name%.plist}
  [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9@._-]*$ ]] && printf '%s\n' "$name"
}

runner_alive() { # <runner folder>
  case "$(ps -A -ww -o args=)" in *"$1/bin"*/Runner.Listener*) return 0 ;; esac
  return 1
}

heal_runner() { # <folder name>
  local dir="$HOME/$1" action="restart GitHub runner $1" service n=0 fp
  fp=$(fp_for "$1" runner_dead)
  attempt_allowed runners "$fp" "$1" runner_dead "$action" || return 0
  [ -f "$dir/.runner" ] || { say_rec runners "$fp" "$1" runner_dead failed "$action" "no configured runner in that folder"; return; }
  service=$(runner_service "$dir") || { say_rec runners "$fp" "$1" runner_dead failed "$action" "no service is installed for it"; return; }
  if [ "$os" = Darwin ]; then
    limited "$(at_most 20)" launchctl kickstart -k "gui/$(id -u)/$service" >/dev/null 2>&1
  else
    XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)} \
      limited "$(at_most 20)" systemctl --user restart "$service" >/dev/null 2>&1
  fi || { say_rec runners "$fp" "$1" runner_dead failed "$action" "the service did not restart"; return; }
  until runner_alive "$dir"; do
    [ "$n" -lt 10 ] || { say_rec runners "$fp" "$1" runner_dead failed "$action" "the service restarted but no listener came up"; return; }
    sleep 1; n=$((n + 1))
  done
  say_rec runners "$fp" "$1" runner_dead healed "$action" "the listener runs again"
}

# --- orca_daemon: restart Orca around a leftover terminal daemon, only on a proven idle host.

is_orca_daemon() { # <pid>: true only when that process is Orca's terminal host
  local line
  line=$(ps -ww -o args= -p "$1" 2>/dev/null) || return 1
  # Its own program path, from the first letter: another process may name the path in an argument.
  case "$line" in "${FLEET_ORCA_SUPPORT_DIR:-$HOME/Library/Application Support/orca}"/daemon-host/*/terminal-host-*/bin/orca-terminal-host*) return 0 ;; esac
  return 1
}

orca_rows() { # <workers|terminals>, JSON on stdin: prints how many are active; fails when the list is not complete
  python3 -c '
import json, sys
kind = sys.argv[1]
try:
    data = json.load(sys.stdin)
    result = data["result"]
    rows = result[kind]
    whole = result["scope"]["source"] == "all" if kind == "workers" else result["truncated"] is False
    if data["ok"] is not True or not whole or result.get("nextCursor"):
        sys.exit(1)
    print(len(rows) if kind == "workers" else sum(r.get("connected") is not False for r in rows))
except (ValueError, KeyError, TypeError, AttributeError):
    sys.exit(1)' "$1"
}

host_idle() { # prints why not
  local n why
  n=$(limited "$(at_most 15)" orca orchestration worker-list --terminal-state active --limit 100 --json 2>/dev/null | orca_rows workers) ||
    { echo "the Orca worker list could not be read"; return 1; }
  [ "$n" = 0 ] || { echo "active workers: $n"; return 1; }
  n=$(limited "$(at_most 15)" orca terminal list --limit 500 --json 2>/dev/null | orca_rows terminals) ||
    { echo "the Orca terminal list could not be read"; return 1; }
  [ "$n" = 0 ] || { echo "active terminals: $n"; return 1; }
  # A leftover daemon can hold a terminal that Orca no longer lists, so the processes under it count too.
  why=$(orca_terminals_idle 2>/dev/null) || { echo "$why"; return 1; }
}

is_coordinator() { # the caller said so, or coordinator.conf names this host
  local name
  [ "$coordinator" = 0 ] || return 0
  name=$(awk '$1 == "coordinator" { print $2; exit }' "${AGENT_STATE_DIR:-$HOME/agent-state}/coordinator.conf" 2>/dev/null)
  [ -n "$name" ] && [ "$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')" = "$(hostname -s | tr '[:upper:]' '[:lower:]')" ]
}

heal_orca_daemon() {
  local action="restart Orca and end the old terminal daemon" why n=0 app reopened killed="it ended with Orca" code fp
  code="pid_${daemon_pid:-unknown}"
  fp=$(fp_for orca_daemon "$code")
  attempt_allowed orca_daemon "$fp" orca_daemon "$code" "$action" || return 0
  if is_coordinator; then say_rec orca_daemon "$fp" orca_daemon "$code" deferred "$action" "this host is the coordinator"; return; fi
  [ "$os" = Darwin ] || { say_rec orca_daemon "$fp" orca_daemon "$code" deferred "$action" "only done on macOS"; return; }
  [[ "$daemon_pid" =~ ^[1-9][0-9]*$ ]] || { say_rec orca_daemon "$fp" orca_daemon "$code" deferred "$action" "the alert names no PID"; return; }
  if ! is_orca_daemon "$daemon_pid"; then
    say_rec orca_daemon "$fp" orca_daemon "$code" deferred "$action" "PID $daemon_pid is not an Orca terminal daemon, nothing was stopped"; return
  fi
  if [ ! -f "$dotfiles/script/lib/orca-daemon.sh" ] || [ ! -f "$dotfiles/script/lib/app-path.sh" ]; then
    say_rec orca_daemon "$fp" orca_daemon "$code" deferred "$action" "the dotfiles checkout on the host has no Orca helpers"; return
  fi
  # shellcheck source=script/lib/orca-daemon.sh disable=SC1091
  . "$dotfiles/script/lib/orca-daemon.sh"
  # shellcheck source=script/lib/app-path.sh disable=SC1091
  . "$dotfiles/script/lib/app-path.sh"
  [ "$(left)" -ge 60 ] || { say_rec orca_daemon "$fp" orca_daemon "$code" deferred "$action" "no time left in this pass"; return; }
  why=$(host_idle) || { say_rec orca_daemon "$fp" orca_daemon "$code" deferred "$action" "the host is busy or unknown: $why"; return; }
  app=$(app_path Orca.app)
  # A failed quit is not trusted either way: the process reading decides.
  limited 10 osascript -e 'tell application "Orca" to quit' >/dev/null 2>&1 || true
  if ! orca_wait_app_gone "$app" 10 >/dev/null 2>&1; then
    limited 10 open -a Orca >/dev/null 2>&1
    say_rec orca_daemon "$fp" orca_daemon "$code" failed "$action" "Orca did not quit within 10 seconds, nothing was killed"; return
  fi
  if is_orca_daemon "$daemon_pid"; then # read again: the PID may be another process by now
    killed="PID $daemon_pid was ended"
    "${FLEET_PROBE_KILL_CMD:-kill}" "$daemon_pid" >/dev/null 2>&1
    while is_orca_daemon "$daemon_pid"; do
      [ "$n" -lt 5 ] || { killed=''; break; }
      sleep 1; n=$((n + 1))
    done
  fi
  limited 10 open -a Orca >/dev/null 2>&1
  n=0 reopened=$SECONDS
  until limited 5 orca terminal list --limit 500 --json 2>/dev/null | orca_rows terminals >/dev/null; do
    [ "$n" -lt 15 ] && [ $((SECONDS - reopened)) -lt 15 ] || { say_rec orca_daemon "$fp" orca_daemon "$code" failed "$action" "Orca did not answer within 15 seconds after it was reopened"; return; }
    sleep 1; n=$((n + 1))
  done
  [ -n "$killed" ] || { say_rec orca_daemon "$fp" orca_daemon "$code" failed "$action" "PID $daemon_pid did not end"; return; }
  say_rec orca_daemon "$fp" orca_daemon "$code" healed "$action" "$killed and Orca answers again"
}

# --- memory: safe remediation for idle JVM daemons, idle Simulators, dead heavy-gate slots, and macOS fseventsd leak.
# Uses non-interactive `sudo -n /usr/bin/killall fseventsd` only when fseventsd_mb > 4096; never hangs for TTY.

heal_memory() {
  local action="clean memory leaks" fp out line status act detail had_action=0 had_fail=0 had_escalate=0
  fp=$(fp_for memory memory_pressure)
  attempt_allowed memory "$fp" memory memory_pressure "$action" || return 0
  out=$(
    MEM_OS="$os" \
    MEM_HOST="$host_name" \
    MEM_DOTFILES="$dotfiles" \
    MEM_PS="${FLEET_PROBE_PS_CMD:-ps}" \
    MEM_KILL="${FLEET_PROBE_KILL_CMD:-kill}" \
    MEM_SUDO="${FLEET_PROBE_SUDO_CMD:-sudo}" \
    MEM_XCRUN="${FLEET_PROBE_XCRUN_CMD:-xcrun}" \
    MEM_ORCA="${FLEET_PROBE_ORCA_CMD:-orca}" \
    MEM_HG_DIR="${FLEET_HEALTH_HEAVY_GATE_DIR:-${HEAVY_GATE_STATE_DIR:-$HOME/.cache/heavy-gate}}" \
    MEM_FSEVENTSD_MAX="${FLEET_HEALTH_FSEVENTSD_MB_MAX:-4096}" \
    MEM_FSEVENTSD_WAIT_SECS="${FLEET_HEALTH_FSEVENTSD_WAIT_SECS:-1}" \
    python3 - <<'PY' 2>/dev/null
import fcntl, importlib.util, json, os, pathlib, re, shutil, subprocess, time

os_name = os.environ.get("MEM_OS", "")
host = os.environ.get("MEM_HOST") or "localhost"
dotfiles = os.environ.get("MEM_DOTFILES") or ""
fseventsd_max = int(os.environ.get("MEM_FSEVENTSD_MAX") or "4096")
fseventsd_wait = max(0.0, float(os.environ.get("MEM_FSEVENTSD_WAIT_SECS") or "1"))

def find_cmd(raw):
    if not raw:
        return None
    if os.path.sep in raw:
        return raw if (os.path.isfile(raw) and os.access(raw, os.X_OK)) else None
    return shutil.which(raw)

def run_cmd(cmd, timeout=20):
    try:
        proc = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, errors="replace", timeout=timeout)
        return proc.returncode, proc.stdout or ""
    except (OSError, subprocess.TimeoutExpired):
        return 127, ""

def measure_fseventsd_mb(ps_path):
    """Return fseventsd RSS in MB when at least one live fseventsd process is seen, else None."""
    if not ps_path:
        return None
    rc, out = run_cmd([ps_path, "-awwxo", "pid=,rss=,args="], timeout=10)
    if rc != 0 or not out.strip():
        return None
    self_pid = os.getpid()
    inspectors = {"grep", "egrep", "fgrep", "rg", "awk", "sed", "vim", "less", "cat"}
    total_kb = 0
    seen = False
    for ln in out.splitlines():
        parts = ln.split(None, 2)
        if len(parts) < 3 or not parts[0].isdigit() or int(parts[0]) == self_pid:
            continue
        rss_kb = int(parts[1]) if parts[1].isdigit() else 0
        args = parts[2].strip()
        if not args:
            continue
        exe_base = os.path.basename(args.split()[0])
        if exe_base in inspectors:
            continue
        if exe_base == "fseventsd":
            seen = True
            total_kb += rss_kb
    return (total_kb // 1024) if seen else None

def pid_alive(pid):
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

def load_heavy_gate():
    hg_script = os.path.join(dotfiles, "script", "heavy-gate.py") if dotfiles else ""
    if not hg_script or not os.path.isfile(hg_script):
        return None
    try:
        spec = importlib.util.spec_from_file_location("heavy_gate_mod", hg_script)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod
    except Exception:
        return None

def slot_reclaimable(slot_path, hg_mod_box):
    p = pathlib.Path(slot_path)
    if (p / "prelaunch").exists():
        return True
    if (p / "quarantine").exists() and (p / "running").exists():
        return False
    if (p / "groups").exists():
        if not hg_mod_box:
            hg_mod_box.append(load_heavy_gate())
        hg_mod = hg_mod_box[0]
        if hg_mod is None or not hasattr(hg_mod, "dead_owner_state"):
            return False
        return hg_mod.dead_owner_state(p) == "free"
    if (p / "quarantine").exists() or (p / "running").exists():
        return False
    return True

def active_orca_workers_reason(orca_path):
    """Return None only when Orca worker-list proves 0 active workers; else return skip reason."""
    if not orca_path:
        return "orca CLI not found"
    rc, out = run_cmd([orca_path, "orchestration", "worker-list", "--terminal-state", "active", "--limit", "100", "--json"], timeout=15)
    if rc != 0 or not out.strip():
        return "Orca worker list unreadable"
    try:
        data = json.loads(out)
        result = data["result"]
        workers = result["workers"]
        if data.get("ok") is not True or result.get("scope", {}).get("source") != "all" or result.get("nextCursor"):
            return "Orca worker list incomplete"
        if not isinstance(workers, list):
            return "Orca worker list invalid"
        if len(workers) > 0:
            return f"active Orca workers: {len(workers)}"
        return None
    except (ValueError, KeyError, TypeError, AttributeError):
        return "Orca worker list unreadable"

ps_bin = find_cmd(os.environ.get("MEM_PS"))
kill_bin = find_cmd(os.environ.get("MEM_KILL")) or "kill"
sudo_bin = find_cmd(os.environ.get("MEM_SUDO"))
xcrun_bin = find_cmd(os.environ.get("MEM_XCRUN"))
orca_bin = find_cmd(os.environ.get("MEM_ORCA"))
hg_dir = os.environ.get("MEM_HG_DIR") or ""

ps_ok = False
fseventsd_kb = 0
fseventsd_seen = False
jvm_pids = []
gradle_active = False
xcode_active = False
if ps_bin:
    rc, out = run_cmd([ps_bin, "-awwxo", "pid=,rss=,args="], timeout=10)
    if rc == 0 and out.strip():
        ps_ok = True
        self_pid = os.getpid()
        inspectors = {"grep", "egrep", "fgrep", "rg", "awk", "sed", "vim", "less", "cat"}
        non_jvm = inspectors | {"sh", "bash", "zsh", "python", "python3"}
        for ln in out.splitlines():
            parts = ln.split(None, 2)
            if len(parts) < 3 or not parts[0].isdigit():
                continue
            pid = int(parts[0])
            if pid == self_pid:
                continue
            rss_kb = int(parts[1]) if parts[1].isdigit() else 0
            args = parts[2].strip()
            if not args:
                continue
            exe_base = os.path.basename(args.split()[0])
            if exe_base in inspectors:
                continue
            if exe_base == "fseventsd":
                fseventsd_seen = True
                fseventsd_kb += rss_kb
            if re.search(r"(?:^|[\s/.])GradleWrapperMain(?:\s|$)", args):
                gradle_active = True
            if exe_base not in non_jvm and re.search(r"(?:^|[\s/.])(?:GradleDaemon|KotlinCompileDaemon)(?:\s|$)", args):
                jvm_pids.append(pid)
            if (
                exe_base in {"xcodebuild", "xctest", "build-and-test.sh"}
                or re.search(r"(?:^|[\s/])build-and-test\.sh(?:\s|$)", args)
                or re.search(r"(?:^|[\s/])xcodebuild(?:\s|$)", args)
                or re.search(r"(?:^|[\s/])simctl\s+(?:boot|install|launch|spawn|io|erase)\b", args)
                or re.search(r"(?:^|[\s/])orca\s+emulator\b", args)
            ):
                xcode_active = True

fseventsd_mb = (fseventsd_kb // 1024) if fseventsd_seen else None
notes = []
healed = 0
failed = 0
escalated = 0

# 1. Idle JVM build daemons (only when ps succeeded and no GradleWrapperMain is active).
if not ps_ok:
    notes.append("skipped JVM daemons (ps unreadable)")
elif gradle_active:
    if jvm_pids:
        notes.append(f"skipped {len(jvm_pids)} JVM daemon(s) because GradleWrapperMain is active")
elif jvm_pids:
    stopped = 0
    for pid in jvm_pids:
        rc, _ = run_cmd([kill_bin, str(pid)], timeout=5)
        if rc == 0:
            stopped += 1
        else:
            failed += 1
    if stopped:
        healed += stopped
        notes.append(f"stopped {stopped} idle JVM daemon(s)")
    if failed:
        notes.append(f"failed to stop {failed} idle JVM daemon(s)")

# 2. Idle booted Simulators (macOS only, fail closed when ps or Orca worker list is unreadable,
# and refuse whenever an Xcode build, simctl command, orca emulator, or active Orca worker is present).
if os_name == "Darwin" and xcrun_bin:
    if not ps_ok:
        notes.append("skipped simulators (ps unreadable)")
    else:
        booted = 0
        rc, out = run_cmd([xcrun_bin, "simctl", "list", "devices", "booted", "-j"], timeout=10)
        if rc == 0 and out.strip():
            try:
                devices = json.loads(out).get("devices") or {}
                for grp in devices.values():
                    if isinstance(grp, list):
                        booted += sum(1 for d in grp if isinstance(d, dict) and str(d.get("state") or "").lower() == "booted")
            except (ValueError, AttributeError):
                booted = 0
        if booted:
            if xcode_active:
                notes.append(f"skipped {booted} booted simulator(s) because Xcode build or simulator worker is active")
            else:
                busy_reason = active_orca_workers_reason(orca_bin)
                if busy_reason:
                    notes.append(f"skipped {booted} booted simulator(s) ({busy_reason})")
                else:
                    rc, _ = run_cmd([xcrun_bin, "simctl", "shutdown", "all"], timeout=30)
                    if rc == 0:
                        healed += booted
                        notes.append(f"shut down {booted} idle simulator(s)")
                    else:
                        failed += 1
                        notes.append(f"failed to shut down {booted} idle simulator(s)")

# 3. Dead heavy-gate slot directories (must satisfy heavy-gate dead_owner_state == 'free' when groups exist).
if hg_dir and os.path.isdir(hg_dir):
    lock_fh = None
    lock_busy = False
    alloc_path = os.path.join(hg_dir, ".allocator")
    if os.path.exists(alloc_path):
        try:
            lock_fh = open(alloc_path, "a+")
            fcntl.flock(lock_fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            lock_busy = True
        except OSError:
            lock_fh = None
    try:
        if lock_busy:
            notes.append("skipped heavy-gate slots because allocator lock is held")
        else:
            removed = 0
            skipped_live = 0
            skipped_held = 0
            hg_mod_box = []
            for entry in sorted(os.scandir(hg_dir), key=lambda e: e.name):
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
                if pid <= 0:
                    continue
                if pid_alive(pid):
                    skipped_live += 1
                    continue
                if not slot_reclaimable(entry.path, hg_mod_box):
                    skipped_held += 1
                    continue
                try:
                    shutil.rmtree(entry.path)
                    removed += 1
                except OSError:
                    failed += 1
            if removed:
                healed += removed
                notes.append(f"removed {removed} dead heavy-gate slot(s)")
            if skipped_live:
                notes.append(f"kept {skipped_live} active heavy-gate slot(s)")
            if skipped_held:
                notes.append(f"kept {skipped_held} held heavy-gate slot(s)")
    finally:
        if lock_fh is not None:
            try:
                fcntl.flock(lock_fh, fcntl.LOCK_UN)
                lock_fh.close()
            except OSError:
                pass

# 4. macOS fseventsd leak: attempt non-interactive narrow-sudo restart, verify a live fseventsd PID respawned
# below threshold, and fall back to an actionable alert when sudo -n is missing or refused (never hangs for TTY).
if os_name == "Darwin":
    if not ps_ok:
        notes.append("skipped fseventsd check (ps unreadable)")
    elif fseventsd_mb is not None and fseventsd_mb > fseventsd_max:
        if not sudo_bin:
            escalated += 1
            print(f"result\tescalate\tmanual fseventsd restart required\tfseventsd at {fseventsd_mb} MB (> {fseventsd_max} MB); sudo not found; run: ssh -t {host} 'sudo killall fseventsd'")
        else:
            rc, _ = run_cmd([sudo_bin, "-n", "/usr/bin/killall", "fseventsd"], timeout=10)
            if rc != 0:
                escalated += 1
                print(f"result\tescalate\tmanual fseventsd restart required\tfseventsd at {fseventsd_mb} MB (> {fseventsd_max} MB); sudo -n refused (exit {rc}); run: ssh -t {host} 'sudo killall fseventsd'")
            else:
                after_mb = measure_fseventsd_mb(ps_bin)
                attempts = 0
                while (after_mb is None or after_mb > fseventsd_max) and attempts < 3:
                    if fseventsd_wait > 0:
                        time.sleep(fseventsd_wait)
                    after_mb = measure_fseventsd_mb(ps_bin)
                    attempts += 1
                if after_mb is not None and after_mb <= fseventsd_max:
                    healed += 1
                    notes.append(f"restarted fseventsd via sudo -n ({fseventsd_mb} MB -> {after_mb} MB)")
                elif after_mb is None:
                    failed += 1
                    escalated += 1
                    notes.append("fseventsd did not respawn after sudo -n restart")
                    print(f"result\tescalate\tmanual fseventsd restart required\tfseventsd did not respawn after sudo -n restart; run: ssh -t {host} 'sudo killall fseventsd'")
                else:
                    failed += 1
                    escalated += 1
                    notes.append(f"fseventsd restart via sudo -n did not recover ({after_mb} MB > {fseventsd_max} MB)")
                    print(f"result\tescalate\tmanual fseventsd restart required\tfseventsd still {after_mb} MB after sudo -n restart; run: ssh -t {host} 'sudo killall fseventsd'")

if failed:
    print(f"result\tfailed\tclean memory leaks\t{'; '.join(notes) or 'memory cleanup failed'}")
elif healed:
    print(f"result\thealed\tclean memory leaks\t{'; '.join(notes)}")
elif not escalated:
    detail = "; ".join(notes) if notes else "no recoverable memory leaks found"
    print(f"result\tdeferred\tclean memory leaks\t{detail}")
PY
  ) || { say_rec memory "$fp" memory memory_pressure failed "$action" "memory heal helper failed"; return; }
  while IFS=$'\t' read -r tag status act detail; do
    [ "$tag" = "result" ] || continue
    case "$status" in
      healed)
        had_action=1
        say_rec memory "$fp" memory memory_pressure healed "$act" "$detail"
        ;;
      failed)
        had_fail=1
        say_rec memory "$fp" memory memory_pressure failed "$act" "$detail"
        ;;
      escalate)
        had_escalate=1
        say memory escalate "$act" "$detail"
        ;;
      deferred)
        if [ "$had_action" = 0 ] && [ "$had_fail" = 0 ]; then
          say_rec memory "$fp" memory memory_pressure deferred "$act" "$detail"
        fi
        ;;
    esac
  done <<< "$out"
  if [ "$had_escalate" = 1 ] && [ "$had_action" = 0 ] && [ "$had_fail" = 0 ]; then
    release_claim "$fp"
  fi
}

# --- disk, worktrees, wrap_up: one shared cleanup. Every delete goes through the tools that own the rules.

flagged() { case " $checks " in *" $1 "*) return 0 ;; esac; return 1; }
cleanup_flagged() { case " $cleanup_checks " in *" $1 "*) return 0 ;; esac; return 1; }
first_flagged() { local c; for c in "$@"; do if cleanup_flagged "$c"; then echo "$c"; return; fi; done; }
cleanup_code() {
  case "$1" in
    disk) echo low_disk ;;
    worktrees) echo dead_worktrees ;;
    *) echo wrap_up ;;
  esac
}

heal_store() {
  local check action="remove retired node_modules snapshots" rc=0 code fp
  check=$(first_flagged disk worktrees wrap_up)
  code=$(cleanup_code "$check")
  fp=$(fp_for "$check" "$code")
  # shellcheck disable=SC2016 # expanded by the inner bash
  limited "$(at_most 60)" bash -c '. "$1"; nm_store_prune --apply' _ "$dotfiles/script/lib/node-modules-store.sh" >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) say_rec "$check" "$fp" "$check" "$code" healed "$action" "the store holds no retired snapshot that can go" ;;
    2) say_rec "$check" "$fp" "$check" "$code" deferred "$action" "some snapshots are in use or were refused" ;;
    142) say_rec "$check" "$fp" "$check" "$code" deferred "$action" "the time limit came first, the next run goes on" ;;
    *) say_rec "$check" "$fp" "$check" "$code" failed "$action" "a removal failed" ;;
  esac
}

# wrap-up.sh takes worktrees one at a time, stops at its budget and remembers where it was, so a long list shrinks each run.
heal_worktrees() { # <seconds for all repos>
  local check action="remove finished worktrees" until=$((SECONDS + $1)) raw dir share out n rc removed=0 done=0 busy=0 bad=0 todo=0 code fp
  check=$(first_flagged worktrees disk wrap_up)
  code=$(cleanup_code "$check")
  fp=$(fp_for "$check" "$code")
  for raw in ${repos[@]+"${repos[@]}"}; do [ ! -e "${raw/#\~\//$HOME/}/.git" ] || todo=$((todo + 1)); done
  [ "$todo" -gt 0 ] || { say_rec "$check" "$fp" "$check" "$code" deferred "$action" "no configured repo on this host"; return; }
  for raw in "${repos[@]}"; do
    dir=${raw/#\~\//$HOME/}
    [ -e "$dir/.git" ] || continue
    share=$(((until - SECONDS) / (todo - done - busy - bad) - 10)) # 10 s for the child to end by itself
    if [ "$share" -lt 15 ]; then busy=$((busy + 1)); continue; fi
    rc=0
    out=$(limited "$((share + 5))" env WRAP_UP_SCHEDULED_CHILD=1 WRAP_UP_STRICT_KEEP=1 WRAP_UP_SKIP_HOST_WIDE=1 WRAP_UP_RECENT_MIN=180 \
      WRAP_UP_CALL_TIMEOUT=30 WRAP_UP_PANE_TIMEOUT=20 WRAP_UP_TOTAL_TIMEOUT="$share" WRAP_UP_WORKTREE_BUDGET="$((share * 2 / 3))" \
      WRAP_UP_TERMINAL_BUDGET="$((share / 3))" \
      bash "$dotfiles/script/wrap-up.sh" --worktrees-only --apply --repo "$dir" 2>/dev/null) || rc=$?
    n=$(printf '%s\n' "$out" | sed -n 's/^removed worktrees=\([0-9][0-9]*\) .*/\1/p' | tail -n 1)
    removed=$((removed + ${n:-0}))
    case "$rc" in 0) done=$((done + 1)) ;; 75 | 142) busy=$((busy + 1)) ;; *) bad=$((bad + 1)) ;; esac
  done
  out="removed $removed worktrees, $done of $todo repos finished"
  if [ "$bad" -gt 0 ]; then say_rec "$check" "$fp" "$check" "$code" failed "$action" "$out, $bad failed"
  elif [ "$busy" -gt 0 ]; then say_rec "$check" "$fp" "$check" "$code" deferred "$action" "$out, the next run goes on"
  else say_rec "$check" "$fp" "$check" "$code" healed "$action" "$out"
  fi
}

last_round() { grep -E '^[^ ]+ wrap-up-daily \[[0-9]+\] round (ok|failed):' "$1" 2>/dev/null | tail -n 1; }

# Run without automation-precheck-wrapper.sh on purpose: it logs exit=0 for a round that was skipped, and that would clear
# the alert with no work done. Only a new "round ok" line counts here.
heal_wrap_up() {
  local check action="run wrap-up-daily" log="$HOME/.orca/logs/wrap-up-daily.log" before after limit rc=0 code fp
  check=$(first_flagged wrap_up disk)
  [ -n "$check" ] || return 0 # dead worktrees alone need no full round
  code=$(cleanup_code "$check")
  fp=$(fp_for "$check" "$code")
  limit=$(left)
  [ "$limit" -ge 90 ] || { say_rec "$check" "$fp" "$check" "$code" deferred "$action" "no time left in this pass"; return; }
  before=$(last_round "$log")
  limited "$((limit - 5))" env WRAP_UP_DAILY_LOG="$log" WRAP_UP_PRECHECK_TIMEOUT="$((limit - 10))" \
    bash "$dotfiles/script/wrap-up.sh" --daily >/dev/null 2>&1 || rc=$?
  after=$(last_round "$log")
  if [ "$rc" = 142 ]; then say_rec "$check" "$fp" "$check" "$code" failed "$action" "the round hit its time limit"
  elif [ "$rc" != 0 ]; then say_rec "$check" "$fp" "$check" "$code" failed "$action" "the round failed (exit $rc)"
  elif [ -z "$after" ] || [ "$before" = "$after" ]; then say_rec "$check" "$fp" "$check" "$code" deferred "$action" "the round was skipped, the host is busy or another round runs"
  else say_rec "$check" "$fp" "$check" "$code" healed "$action" "the round finished"
  fi
}

heal_cleanup() {
  local time c code fp
  cleanup_checks=""
  for c in disk worktrees wrap_up; do
    flagged "$c" || continue
    code=$(cleanup_code "$c")
    fp=$(fp_for "$c" "$code")
    if attempt_allowed "$c" "$fp" "$c" "$code" "clean up $c"; then
      cleanup_checks="$cleanup_checks $c"
    fi
  done
  [ -n "$cleanup_checks" ] || return 0
  [ -f "$dotfiles/script/wrap-up.sh" ] || {
    c=$(first_flagged disk worktrees wrap_up)
    code=$(cleanup_code "$c")
    fp=$(fp_for "$c" "$code")
    say_rec "$c" "$fp" "$c" "$code" failed "clean up" "no dotfiles checkout on this host"
    for c in $cleanup_checks; do
      release_claim "$(fp_for "$c" "$(cleanup_code "$c")")"
    done
    return
  }
  heal_store
  time=$(left)
  if cleanup_flagged disk || cleanup_flagged wrap_up; then time=$((time / 2)); fi
  heal_worktrees "$time"
  heal_wrap_up
  for c in $cleanup_checks; do
    release_claim "$(fp_for "$c" "$(cleanup_code "$c")")"
  done
}

# --- support_bots: one bounded recovery pass via support-bot-health.sh (never touches credentials).

heal_support_bots() {
  local action="auto-heal support-bot faults" cfg=${SUPPORT_BOT_HEALTH_CONFIG:-$HOME/.config/agent-team/support-bot-health.json} out rc=0
  if [ ! -f "$cfg" ]; then
    say support_bots deferred "$action" "no support-bot-health config on host"; return
  fi
  if [ ! -f "$dotfiles/script/support-bot-health.sh" ]; then
    say support_bots failed "$action" "support-bot-health.sh is missing on this host"; return
  fi
  out=$(limited "$(at_most 60)" env SUPPORT_BOT_HEALTH_OS="$os" bash "$dotfiles/script/support-bot-health.sh" --if-configured --config "$cfg" --auto-heal --json 2>/dev/null) || rc=$?
  if [ "$rc" = 142 ]; then
    say support_bots failed "$action" "support-bot-health.sh hit its time limit"; return
  fi
  if [ "$rc" != 0 ] && [ "$rc" != 1 ]; then
    say support_bots failed "$action" "support-bot-health.sh exited $rc"; return
  fi
  printf '%s\n' "$out" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    heals = data.get("heals") or []
    if not heals:
        print("heal\tsupport_bots\tdeferred\tauto-heal support-bot faults\tno recoverable faults reported")
        sys.exit(0)
    for h in heals:
        status = h.get("status") or "failed"
        if status == "escalate":
            status = "deferred"
        elif status not in ("healed", "failed", "deferred"):
            status = "failed"
        kind = str(h.get("kind") or "check").replace("\t", " ")
        target = str(h.get("target") or "unknown").replace("\t", " ")
        act = str(h.get("action") or "heal").replace("\t", " ")
        detail = str(h.get("detail") or status).replace("\t", " ")
        print(f"heal\tsupport_bots\t{status}\t{kind}/{target}: {act}\t{detail}")
except (ValueError, TypeError, AttributeError):
    print("heal\tsupport_bots\tfailed\tauto-heal support-bot faults\tunreadable JSON from support-bot-health.sh")
' 2>/dev/null || say support_bots failed "$action" "failed to parse heal output"
}

# --- ai_quota: one bounded auto-pause pass via support-bot-health.sh (never touches credentials).

heal_ai_quota() {
  local action="auto-pause exhausted AI quota providers" cfg=${SUPPORT_BOT_HEALTH_CONFIG:-$HOME/.config/agent-team/support-bot-health.json} out rc=0 args=(--check-ai-quota --auto-heal --json)
  if [ ! -f "$dotfiles/script/support-bot-health.sh" ]; then
    say ai_quota failed "$action" "support-bot-health.sh is missing on this host"; return
  fi
  [ ! -f "$cfg" ] || args+=(--config "$cfg")
  out=$(limited "$(at_most 60)" env SUPPORT_BOT_HEALTH_OS="$os" bash "$dotfiles/script/support-bot-health.sh" "${args[@]}" 2>/dev/null) || rc=$?
  if [ "$rc" = 142 ]; then
    say ai_quota failed "$action" "support-bot-health.sh hit its time limit"; return
  fi
  if [ "$rc" != 0 ] && [ "$rc" != 1 ]; then
    say ai_quota failed "$action" "support-bot-health.sh exited $rc"; return
  fi
  printf '%s\n' "$out" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    heals = [h for h in (data.get("heals") or []) if isinstance(h, dict) and h.get("kind") == "ai_quota"]
    if not heals:
        print("heal\tai_quota\tdeferred\tauto-pause exhausted AI quota providers\tno recoverable ai_quota faults reported")
        sys.exit(0)
    for h in heals:
        status = h.get("status") or "failed"
        if status == "escalate":
            status = "deferred"
        elif status not in ("healed", "failed", "deferred"):
            status = "failed"
        kind = str(h.get("kind") or "ai_quota").replace("\t", " ")
        target = str(h.get("target") or "unknown").replace("\t", " ")
        act = str(h.get("action") or "heal").replace("\t", " ")
        detail = str(h.get("detail") or status).replace("\t", " ")
        print(f"heal\tai_quota\t{status}\t{kind}/{target}: {act}\t{detail}")
except (ValueError, TypeError, AttributeError):
    print("heal\tai_quota\tfailed\tauto-pause exhausted AI quota providers\tunreadable JSON from support-bot-health.sh")
' 2>/dev/null || say ai_quota failed "$action" "failed to parse heal output"
}

main() {
  local runner orca_dir shims active_org=0 fp
  budget=280 coordinator=0 org='' reason=no-reading daemon_pid='' checks='' cleanup_checks='' recorded_fps='' claimed_fps_str='' runners=() repos=() clear_fps=()
  state_path=${FLEET_HEALTH_HEAL_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team/fleet-health-state.json}
  host_name=''
  while [ $# -gt 0 ]; do
    case "$1" in
      --active-org) active_org=1; shift ;;
      --coordinator) coordinator=1; shift ;;
      --budget | --org | --claude-reason | --daemon-pid | --runner | --repo | --state | --host | --clear-fp | --claimed-fp)
        [ $# -ge 2 ] || die "$1 needs a value"
        case "$1" in
          --budget) [[ "$2" =~ ^[1-9][0-9]{0,3}$ ]] || die "--budget needs a number of seconds"; budget=$2 ;;
          --org) org=$2 ;;
          --claude-reason)
            case "$2" in mismatch | exhausted | no-reading) reason=$2 ;; *) die "unknown --claude-reason" ;; esac ;;
          --daemon-pid) daemon_pid=$2 ;;
          --runner) [[ "$2" =~ ^actions-runner[A-Za-z0-9._-]*$ ]] || die "--runner needs a runner folder name"; runners+=("$2") ;;
          --repo) repos+=("$2") ;;
          --state) state_path=$2 ;;
          --host) host_name=$2 ;;
          --clear-fp) clear_fps+=("$2") ;;
          --claimed-fp) claimed_fps_str="$claimed_fps_str $2" ;;
        esac
        shift 2 ;;
      -h | --help) usage; exit 0 ;;
      claude | runners | orca_daemon | toolchain | memory | disk | worktrees | wrap_up | support_bots | ai_quota) checks="$checks $1"; shift ;;
      *) echo "fleet-health-heal: unknown argument" >&2; usage >&2; exit 2 ;;
    esac
  done
  [ "$active_org" = 1 ] || [ "${#clear_fps[@]}" -gt 0 ] || [ -n "$checks" ] || die "name at least one check"
  export LC_ALL=C
  dotfiles=${FLEET_HEALTH_DOTFILES:-$HOME/dotfiles}
  health_alert_lib=$(resolve_health_alert_lib)
  if [ "${#clear_fps[@]}" -gt 0 ]; then
    if [ -n "$health_alert_lib" ]; then
      local args=()
      for fp in "${clear_fps[@]}"; do args+=(--fp "$fp"); done
      python3 "$health_alert_lib" clear-attempts --state "$state_path" "${args[@]}" >/dev/null 2>&1 || true
    fi
    [ -n "$checks" ] || [ "$active_org" = 1 ] || exit 0
  fi
  # The same PATH as the probe of fleet-health-check.sh.
  export PATH="${FLEET_HEALTH_PATH:-$HOME/.local/bin:$HOME/.bun/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH}"
  if [ -f "$dotfiles/script/lib/find-orca-dir.sh" ]; then
    # shellcheck source=script/lib/find-orca-dir.sh disable=SC1091
    . "$dotfiles/script/lib/find-orca-dir.sh"
    orca_dir=$(find_orca_dir)
    [ -z "$orca_dir" ] || PATH="$orca_dir:$PATH"
  fi
  shims="${ASDF_DATA_DIR:-$HOME/.asdf}/shims"
  [ -n "${FLEET_HEALTH_PATH:-}" ] || [ ! -d "$shims" ] || PATH="$shims:$PATH"
  [ -n "$host_name" ] || host_name=$(hostname -s 2>/dev/null || echo localhost)
  os=$(uname -s)
  if [ "$active_org" = 1 ]; then claude_accounts org; exit; fi
  # Short steps first. The cleanup takes whatever time is left.
  if flagged claude; then heal_claude; fi
  if flagged runners; then
    for runner in ${runners[@]+"${runners[@]}"}; do heal_runner "$runner"; done
  fi
  if flagged orca_daemon; then heal_orca_daemon; fi
  if flagged toolchain; then heal_toolchain; fi
  if flagged memory; then heal_memory; fi
  if flagged support_bots; then heal_support_bots; fi
  if flagged ai_quota; then heal_ai_quota; fi
  if flagged disk || flagged worktrees || flagged wrap_up; then heal_cleanup; fi
}

main "$@" </dev/null
exit 0
