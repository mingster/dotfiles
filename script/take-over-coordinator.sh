#!/usr/bin/env bash
# Move the coordinator role to this host. Manual only: nothing schedules this, failover is never automatic.
# Hosts come from coordinator.conf in the private agent-state repo (`coordinator <name>`, ordered
# `backup <name>` lines, names are `hostname -s`). Hand back by running the same command on the other host.
#
# Usage: take-over-coordinator.sh --yes [--state-dir DIR] [--dry-run] [--skip-order] [--demote-old HOST]
#   --yes         required; without it the plan is printed and nothing runs
#   --dry-run     print what would happen after the read-only checks, change nothing
#   --skip-order  continue although an earlier backup answers ssh
#   --demote-old  repeat step 5 on HOST; refused unless HOST is the coordinator this host took over from
#   --state-dir   agent-state checkout (default $AGENT_STATE_DIR or ~/agent-state)
#
# Steps: 2 fetch, check, fast-forward, 3 role checks, 4 fence (coordinator.conf, commit, push), 5 stop the old host's
# sync and handoff runner and turn off its automations over ssh, 6 restore live state, 7 fleet config and Orca run,
# 8 local automations and sync, 9 one push. Safe to run again: until every part of step 5 has worked, the old host's
# name stays in ${XDG_STATE_HOME:-~/.local/state}/agent-team/takeover-decommission-pending and a re-run finishes it.
# Exit: 0 done (read the warnings), 1 stopped, 2 usage, 5 the old host's sync is still loaded.
set -uo pipefail

usage() { sed -n 2,17p "$0"; }
state=${AGENT_STATE_DIR:-$HOME/agent-state}
dry=0 yes=0 skip_order=0 demote=
while [ $# -gt 0 ]; do
  case "$1" in
    --yes) yes=1 ;;
    --dry-run) dry=1 ;;
    --skip-order) skip_order=1 ;;
    --demote-old) demote=${2:?}; shift ;;
    --state-dir) state=${2:?}; shift ;;
    -h | --help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

label=com.agent-state.sync
me=$(hostname -s | tr '[:upper:]' '[:lower:]')
sync_sh="$state/sync.sh"
dotfiles=${DOTFILES_DIR:-$HOME/dotfiles}
installer="$dotfiles/script/install-fleet-automations.sh"
elon_json="$HOME/.claude/state/fleet-watch-elon.json"
fleet_json="$HOME/.claude/state/fleet-config.json"
link_json="$HOME/.config/fleet-watch/config.json"
pending_file="${XDG_STATE_HOME:-$HOME/.local/state}/agent-team/takeover-decommission-pending"
enable_file="${pending_file%/*}/takeover-enable-pending" # this host's automations still have to be enabled
rerun="bash $0 --yes --state-dir $state"
tmp=$(mktemp -d) || exit 1
warnings=() fixes=()

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
say() { printf '%s\n' "$*"; }
warn() { # what is not done, command that finishes it. Printed now and again in the final summary.
  say "WARNING: $1"
  warnings+=("$1") fixes+=("$2")
}
finish() {
  local i
  rm -rf "$tmp"
  [ "${#warnings[@]}" -gt 0 ] || return 0
  say ""
  say "NOT DONE (${#warnings[@]}):"
  for i in "${!warnings[@]}"; do
    say "  * ${warnings[$i]}"
    say "    To finish: ${fixes[$i]}"
  done
}
trap finish EXIT
git_s() { git -C "$state" "$@"; }
conf() { git_s show origin/main:coordinator.conf 2>/dev/null; }
coord_name() { conf | awk '$1 == "coordinator" { print $2; exit }'; }
stop() { # step, what happened, next command, exit code (default 1)
  say ""
  say "STOPPED at step $1: $2"
  say "State: this host $me; origin coordinator.conf names '$(coord_name)'."
  say "Next: $3"
  exit "${4:-1}"
}

with_timeout() {
  local secs=$1 pid killer rc
  shift
  if command -v timeout >/dev/null 2>&1; then timeout "$secs" "$@"; return; fi
  if command -v gtimeout >/dev/null 2>&1; then gtimeout "$secs" "$@"; return; fi
  "$@" &
  pid=$!
  # Off stdout, or the sleep would hold a $(...) capture open.
  (sleep "$secs"; kill "$pid" 2>/dev/null) >/dev/null 2>&1 &
  killer=$!
  wait "$pid"
  rc=$?
  kill "$killer" 2>/dev/null
  return $rc
}

# -n: ssh must not read this script's stdin (it would eat the rest of a `while read` list).
ssh_t() { local secs=$1; shift; with_timeout "$secs" ssh -n -o BatchMode=yes -o ConnectTimeout=6 "$@"; }
sq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
# The login shell on a Mac is zsh, which does not split unquoted variables, so every remote script runs under sh.
remote() { # seconds, host, script text, args...
  local secs=$1 host=$2 cmd a
  cmd="sh -c $(sq "$3") sh"
  shift 3
  for a in "$@"; do cmd="$cmd $(sq "$a")"; done
  ssh_t "$secs" "$host" "$cmd"
}

remote_sync_stop() {
  cat <<'SH'
# args: label. Exit 3 when it is still loaded.
command -v launchctl >/dev/null 2>&1 || exit 0
target="gui/$(id -u)/$1"
launchctl bootout "$target" >/dev/null 2>&1
for _ in 1 2 3; do
  launchctl print "$target" >/dev/null 2>&1 || exit 0
  sleep 1
done
exit 3
SH
}

remote_runner_stop() {
  cat <<'SH'
# args: real|dry, seconds to wait. The runner acts on TERM only between two 30 second sleeps, so the wait is longer.
runners() { # pids of `handoff-runner.sh --loop` processes, nothing else
  rows=$(ps -A -ww -o pid= -o args=) && [ -n "$rows" ] || return 1
  printf '%s\n' "$rows" | awk '{
    pid = $1
    sub(/^ *[0-9]+ +/, "")
    if ($0 ~ /^([^ ]*\/)?((ba|z|da)?sh +)?([^ ]*\/)?handoff-runner\.sh --loop *$/) print pid
  }'
}
pids=$(runners) || { echo "WARNING: cannot read the process list"; exit 1; }
if [ "$1" = dry ]; then
  echo "would stop handoff runner pid(s): $(echo ${pids:-none})"
  exit 0
fi
for pid in $pids; do kill -TERM "$pid" 2>/dev/null; done
waited=0
while :; do
  left=$(runners) || { echo "WARNING: cannot read the process list"; exit 1; }
  [ -n "$left" ] || break
  [ "$waited" -lt "$2" ] || break
  sleep 1
  waited=$((waited + 1))
done
for pid in $pids; do
  if printf '%s\n' "$left" | grep -qx "$pid"; then
    echo "WARNING: handoff runner pid $pid is still running"
  else
    echo "stopped handoff runner pid $pid"
  fi
done
[ -z "$left" ] || exit 1
[ -n "$pids" ] || echo "no handoff runner was running"
queue=${HANDOFF_QUEUE_FILE:-$(dirname "${FLEET_WATCH_STATE:-$HOME/.local/state/agent-team/fleet-watch.state.json}")/handoff-queue.jsonl}
rm -f "$queue.runner.pid"
SH
}

remote_flip() {
  cat <<'SH'
# args: real|dry, new coordinator (lower case), coordinator.conf text for a dry run. Exit 4 when Orca is not installed there.
for d in "${DOTFILES_DIR:-$HOME/dotfiles}" "$HOME/GitHub/dotfiles"; do
  installer="$d/script/install-fleet-automations.sh"
  [ -f "$installer" ] && break
  installer=
done
[ -n "$installer" ] || { echo "no dotfiles checkout with install-fleet-automations.sh"; exit 1; }
export DOTFILES_DIR="$d"
if [ "$1" = dry ]; then
  AGENT_STATE_DIR=$(mktemp -d) || exit 1
  export AGENT_STATE_DIR
  printf '%s\n' "$3" >"$AGENT_STATE_DIR/coordinator.conf"
  bash "$installer" --dry-run --install 2>&1
  rc=$?
  rm -rf "$AGENT_STATE_DIR"
  exit "$rc"
fi
export AGENT_STATE_DIR="${AGENT_STATE_DIR:-$HOME/agent-state}"
git -C "$AGENT_STATE_DIR" fetch -q origin && git -C "$AGENT_STATE_DIR" merge -q --ff-only origin/main || {
  echo "cannot fast-forward $AGENT_STATE_DIR, so the installer would still see the old coordinator"
  exit 1
}
named=$(awk '$1 == "coordinator" { print tolower($2); exit }' "$AGENT_STATE_DIR/coordinator.conf")
[ "$named" = "$2" ] || { echo "coordinator.conf there names '$named', not '$2'"; exit 1; }
bash "$installer" --dry-run --install 2>&1 || { echo "the installer dry run failed"; exit 1; }
out=$(bash "$installer" --install 2>&1)
rc=$?
printf '%s\n' "$out"
[ "$rc" -eq 0 ] || { echo "the installer failed (exit $rc)"; exit 1; }
case "$out" in *"Orca app not installed"*) exit 4 ;; esac
status=$(bash "$installer" --status 2>&1)
bad=
for name in fleet-watch board-sweep team-audit-daily team-audit-weekly self-regression-bottleneck fleet-toolchain daily-program-1900; do
  printf '%s\n' "$status" | grep -qx "$name: disabled" || bad="$bad $name"
done
[ -z "$bad" ] || { echo "not shown as disabled after the install:$bad"; exit 1; }
SH
}

check_conf() { # coordinator.conf on stdin; prints why it is not usable
  awk '
    $1 == "coordinator" || $1 == "backup" {
      if (NF != 2 || $2 !~ /^[A-Za-z0-9_][A-Za-z0-9._-]*$/) { print "bad line: " $0; bad = 1; exit }
      if ($1 == "coordinator") n++
    }
    END { if (!bad && n != 1) print "it has " n + 0 " coordinator lines, not 1" }'
}
check_json() { # files... ; prints why one is not a JSON object
  python3 -c '
import json, os, sys
for path in sys.argv[1:]:
    if not os.path.exists(path):
        continue
    try:
        if not isinstance(json.load(open(path, encoding="utf-8")), dict):
            raise ValueError("not a JSON object")
    except (OSError, ValueError) as exc:
        sys.exit("%s: %s" % (path, exc))' "$@" 2>&1
}
fenced_conf() { # coordinator.conf on stdin, the same with this host as coordinator on stdout
  local text old_is_backup=0
  text=$(cat)
  if [ -n "$old" ] && grep -qx -- "$(lower "$old")" <<<"$(awk '$1 == "backup" { print tolower($2) }' <<<"$text")"; then old_is_backup=1; fi
  printf '%s\n' "$text" | awk -v me="$me" -v old="$old" -v keep="$old_is_backup" '
    tolower($2) == tolower(old) && $1 == "coordinator" { print "coordinator " me; next }
    $1 == "backup" && tolower($2) == me { if (!keep) print "backup " old; next }
    { print }'
}

say "Take over the coordinator role on $me (state: $state):"
say "  2. fetch, check coordinator.conf and the local config files, fast-forward the state repo"
say "  3. check this host is a backup and no earlier backup answers ssh"
say "  4. fence: set 'coordinator $me' in coordinator.conf, commit that file, push"
say "  5. on the old host over ssh: stop the sync, stop the handoff runner, turn off its automations"
say "     (unreachable is fine, the fence holds it and a re-run finishes this step)"
say "  6. restore live state with sync.sh pull (this host's .zshenv.local is kept)"
say "  7. write $elon_json for this host, with a local Orca run"
say "  8. turn on this host's automations, install and load $label.plist"
say "  9. run one sync.sh push"
if [ "$yes" != 1 ] && [ "$dry" != 1 ]; then
  say ""
  say "Refused: the owner runs this by hand. Re-run with --yes to go ahead, or --dry-run to look."
  exit 1
fi
[ "$dry" = 1 ] && say "(dry run: read-only checks, nothing is changed)"

say ""
say "== Step 2: fetch, check and fast-forward"
[ -d "$state/.git" ] && [ -f "$sync_sh" ] || stop 2 "$state is not an agent-state checkout" "clone agent-state there or pass --state-dir"
[ -f "$installer" ] || stop 2 "$installer is missing" "clone dotfiles to $dotfiles, then re-run"
git_s fetch -q origin || stop 2 "git fetch failed" "check the network and gh sign-in, then re-run"
problem=$(conf | check_conf)
[ -z "$problem" ] || stop 2 "origin coordinator.conf is missing or invalid: $problem" "fix coordinator.conf in agent-state, then re-run"
git_s show origin/main:fleet-config.json >"$tmp/fleet-config.json" 2>/dev/null || rm -f "$tmp/fleet-config.json"
problem=$(check_json "$elon_json" "$fleet_json" "$link_json" "$tmp/fleet-config.json") ||
  stop 2 "a config file is not valid JSON: ${problem/#$tmp\//origin/main:}" "fix or move that file away, then re-run"
unpushed=$(git_s log --oneline origin/main..HEAD)
if [ -n "$unpushed" ]; then
  say "Unpushed local commits:"; say "$unpushed"
  stop 2 "local commits are not on origin" "push or drop them in $state, then re-run"
fi
dirty=$(git_s status --porcelain)
if [ -n "$dirty" ]; then
  say "Uncommitted changes:"; say "$dirty"
  stop 2 "the state repo has changes that are not on origin" "commit or discard them in $state, then re-run"
fi
if [ "$dry" = 1 ]; then
  say "would fast-forward to origin/main"
else
  git_s merge -q --ff-only origin/main || stop 2 "cannot fast-forward to origin/main" "inspect $state, then re-run"
fi

old=$(coord_name)
already=0
target= # the old coordinator step 5 still has to demote, empty when there is none
say ""
say "== Step 3: role checks"
if [ "$(lower "$old")" = "$me" ]; then
  already=1
  say "This host is already the coordinator. Only what an earlier run left open is done."
  target=$(head -n 1 "$pending_file" 2>/dev/null)
  if [ -n "$target" ]; then
    [ -z "$(printf 'coordinator %s\n' "$target" | check_conf)" ] || stop 3 "$pending_file does not hold a host name" "write the old coordinator's name into it, or remove it, then re-run"
    say "Step 5 is still open for the old coordinator '$target'."
  fi
  real_old=${target:-$(git_s log origin/main --format=%s -- coordinator.conf | awk -v me="$me" '
    $1 == "coordinator:" && $3 == "takes" && $4 == "over" { if (tolower($2) == me && $6 != "none") print $6; exit }')}
else
  target=$old real_old=$old
  backups=$(conf | awk '$1 == "backup" { print $2 }')
  if ! grep -qx -- "$me" <<<"$(lower "$backups")"; then
    stop 3 "this host is not a backup in coordinator.conf, so it cannot take over" "ask the owner to add 'backup $me' to coordinator.conf in agent-state"
  fi
fi
if [ -n "$demote" ]; then
  [ -n "$real_old" ] || stop 3 "no takeover by this host is recorded, so --demote-old $demote cannot be checked" "$rerun"
  [ "$(lower "$demote")" = "$(lower "$real_old")" ] ||
    stop 3 "--demote-old $demote refused: the old coordinator is '$real_old'" "$rerun --demote-old $real_old"
  target=$real_old
  rerun="$rerun --demote-old $real_old" # nothing may be pending, so a plain re-run would skip step 5
fi
if [ "$already" = 0 ]; then
  blockers=
  while read -r b; do
    [ -n "$b" ] || continue
    [ "$(lower "$b")" = "$me" ] && break
    [ "$(lower "$b")" = "$(lower "$old")" ] && continue
    if ssh_t 8 "$b" true >/dev/null 2>&1; then
      say "WARNING: backup '$b' comes before this host and answers ssh. It should take over first."
      blockers="$blockers $b"
    fi
  done <<<"$backups"
  if [ -n "$blockers" ] && [ "$skip_order" != 1 ]; then
    stop 3 "earlier backup answers ssh:$blockers" "run this command on that host, or re-run here with --skip-order"
  fi
  say "ok: $me is a backup; old coordinator is '$old'."
fi

# Restore live state only until a takeover has completed here. After that this host's live files are the newer ones.
# .sync-ok is removed at the fence and comes back in step 8.
fresh=1
[ "$already" = 1 ] && [ -e "$state/.sync-ok" ] && fresh=0

set_pending() { # name, or empty to remove the marker
  if [ -z "$1" ]; then rm -f "$pending_file"; return; fi
  mkdir -p "$(dirname "$pending_file")" && printf '%s\n' "$1" >"$pending_file.tmp" && mv -f "$pending_file.tmp" "$pending_file"
}
fence_commit_push() {
  conf | fenced_conf >"$tmp/coordinator.conf" && cat "$tmp/coordinator.conf" >"$state/coordinator.conf" || return 1
  git_s add coordinator.conf
  git_s commit -q -m "coordinator: $me takes over from $old" -- coordinator.conf || return 1
  git_s push -q origin HEAD:main
}
fence_failed() { set_pending "$earlier_pending"; stop 4 "$@"; }

if [ "$already" = 0 ]; then
  say ""
  say "== Step 4: fence"
  if [ "$dry" = 1 ]; then
    say "would set 'coordinator $me', commit coordinator.conf only, push"
  else
    # Before the push, so no crash can leave a fenced old host that nothing remembers.
    earlier_pending=$(head -n 1 "$pending_file" 2>/dev/null)
    set_pending "$old" || stop 4 "cannot write $pending_file" "fix that folder, then re-run"
    rm -f "$state/.sync-ok"
    if ! fence_commit_push; then
      say "push rejected, fetching and retrying once"
      # Step 2 made sure nothing local was unpushed, so this drops only the fence commit. Without it a failed fetch blocks the re-run.
      git_s reset -q --hard origin/main || fence_failed "cannot undo the local fence commit" "inspect $state, then re-run"
      git_s fetch -q origin || fence_failed "git fetch failed during the retry" "re-run when origin is reachable"
      git_s reset -q --hard origin/main || fence_failed "cannot return to origin/main after the rejection" "inspect $state, then re-run"
      now=$(coord_name)
      [ "$(lower "$now")" = "$(lower "$old")" ] || fence_failed "coordinator changed to '$now' while this ran" "ask the owner who is coordinator now"
      if ! fence_commit_push; then
        git_s reset -q --hard origin/main
        fence_failed "push rejected twice" "check the origin settings, then re-run"
      fi
    fi
    say "ok: origin names $me as coordinator. '$old' refuses on its next sync."
  fi
fi

demote_old() { # runs every part whatever the others did; the marker goes only when all of them worked
  local rc out failed=0 sync_loaded=0
  if ! ssh_t 8 "$target" true >/dev/null 2>&1; then
    say "old host unreachable, fenced by coordinator.conf"
    warn "$target did not answer ssh: its sync and handoff runner were not stopped and its automations were not turned off" "$rerun (when $target answers ssh)"
    return 0
  fi
  if [ "$dry" = 1 ]; then
    say "would stop $label on $target"
    remote 20 "$target" "$(remote_runner_stop)" dry 0 || warn "cannot list the handoff runners on $target" "$rerun"
    remote 180 "$target" "$(remote_flip)" dry "$me" "$(conf | fenced_conf)" || warn "the installer dry run failed on $target" "ssh $target, then read the lines above"
    return 0
  fi

  remote 20 "$target" "$(remote_sync_stop)" "$label" >/dev/null 2>&1
  rc=$?
  case $rc in
    0) say "old host sync stopped" ;;
    3) sync_loaded=1; warn "the sync is still loaded on $target" "ssh $target 'launchctl bootout gui/\$(id -u)/$label', then $rerun" ;;
    *) failed=1; warn "stopping the sync on $target failed (exit $rc)" "$rerun" ;;
  esac

  if ! remote $((${TAKEOVER_RUNNER_WAIT:-40} + 20)) "$target" "$(remote_runner_stop)" real "${TAKEOVER_RUNNER_WAIT:-40}" 2>&1; then
    failed=1
    warn "the handoff runner on $target is not confirmed stopped" "$rerun"
  fi

  out=$(remote 180 "$target" "$(remote_flip)" real "$me" 2>&1)
  rc=$?
  say "$out"
  case $rc in
    0) say "old host automations turned off" ;;
    4) failed=1; warn "Orca is not installed on $target: its LaunchAgents were switched, its Orca automations were not turned off" "install Orca on $target (or check it holds no automations and remove $pending_file), then $rerun" ;;
    *) failed=1; warn "turning off the automations on $target failed: $(printf '%s\n' "$out" | tail -n 1)" "$rerun" ;;
  esac

  if [ "$sync_loaded" = 1 ]; then
    stop 5 "the sync is still loaded on $target (the fence already holds it)" "ssh $target 'launchctl bootout gui/\$(id -u)/$label', then $rerun" 5
  fi
  [ "$failed" = 0 ] || return 0
  set_pending "" || { warn "cannot remove $pending_file" "rm $pending_file"; return 0; }
  say "ok: $target is demoted"
}

if [ -n "$target" ]; then
  say ""
  say "== Step 5: demote the old host $target"
  demote_old
fi

say ""
say "== Step 6: restore live state"
if [ "$fresh" = 0 ]; then
  say "already restored by an earlier run, this host's live files are kept"
elif [ "$dry" = 1 ]; then
  say "would run sync.sh pull, keeping $HOME/.zshenv.local"
else
  aside=
  if [ -f "$HOME/.zshenv.local" ]; then aside="$tmp/zshenv.local" && cp -p "$HOME/.zshenv.local" "$aside"; fi
  bash "$sync_sh" pull
  pull_rc=$?
  if [ -n "$aside" ]; then cp -p "$aside" "$HOME/.zshenv.local"; fi
  [ "$pull_rc" -eq 0 ] || stop 6 "sync.sh pull failed" "bash $sync_sh pull, then re-run"
  say "ok: live state restored"
fi

find_orca() { # the same places install-fleet-automations.sh looks in; the app must also answer
  local cli
  # shellcheck source=/dev/null
  . "$dotfiles/script/lib/app-path.sh"
  for cli in ${ORCA_CLI_COMMAND:+"$ORCA_CLI_COMMAND"} "$(app_path Orca.app)/Contents/Resources/bin/orca" orca "$HOME/.local/bin/orca"; do
    command -v "$cli" >/dev/null 2>&1 || { [ "$cli" = "${ORCA_CLI_COMMAND:-}" ] && return 1; continue; }
    with_timeout 15 "$cli" status --json </dev/null 2>/dev/null | python3 -c '
import json, sys
s = sys.stdin.read()
d = json.loads(s[s.find("{"):])
sys.exit(0 if d.get("ok") and d["result"]["runtime"].get("reachable") is not False else 1)' 2>/dev/null || return 1
    command -v "$cli"
    return 0
  done
  return 1
}

write_config() {
  TK_ORCA="$orca_cli" TK_DRY="$dry" TK_FRESH="$fresh" TK_ME="$me" TK_HOME="$HOME" TK_STATE="$state" TK_CONF="$(conf)" \
    TK_ELON="$elon_json" TK_FLEET="$fleet_json" TK_LINK="$link_json" TK_WARN="$tmp/config-warnings" \
    TK_FLEET_SOURCE="$([ "$dry" = 1 ] && [ "$fresh" = 1 ] && echo "$tmp/fleet-config.json" || echo "$fleet_json")" python3 - <<'PY'
import copy, json, os, re, subprocess, sys, time

env = os.environ
orca_cli, dry, fresh, me, home = env["TK_ORCA"], env["TK_DRY"] == "1", env["TK_FRESH"] == "1", env["TK_ME"], env["TK_HOME"]
elon_path, fleet_path, link_path = env["TK_ELON"], env["TK_FLEET"], env["TK_LINK"]


def warn(text):
    with open(env["TK_WARN"], "a", encoding="utf-8") as fh:
        fh.write(text + "\n")


def load(path):
    if not os.path.exists(path):
        return {}
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, dict):
        raise SystemExit("ERROR: %s is not a JSON object" % path)
    return data


def write(path, data):
    path = os.path.realpath(path)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path + ".tmp", "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    os.replace(path + ".tmp", path)


def orca(*args):
    """(result, error code). result is None on any failure."""
    try:
        out = subprocess.run([orca_cli, *args, "--json"], capture_output=True, text=True, timeout=30, stdin=subprocess.DEVNULL).stdout
        data = json.loads(out[out.find("{"):])
    except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
        return None, type(exc).__name__
    if data.get("ok"):
        return data.get("result") or {}, ""
    return None, (data.get("error") or {}).get("code") or "unknown"


def section(cfg, name):
    if not isinstance(cfg.get(name), dict):
        cfg[name] = {}
    return cfg[name]


def merge(base, over):
    out = copy.deepcopy(base)
    for key, val in over.items():
        out[key] = merge(out[key], val) if isinstance(val, dict) and isinstance(out.get(key), dict) else copy.deepcopy(val)
    return out


names, conf_repos = {}, {}
for line in env["TK_CONF"].splitlines():
    part = line.split()
    if len(part) >= 2 and part[0] in ("host", "backup", "coordinator"):
        names.setdefault(part[1].lower(), part[1])
    elif len(part) >= 3 and part[0] == "repo":
        conf_repos["/".join(re.split("[/:]", re.sub(r"\.git$", "", part[1]))[-2:])] = part[2]
host = names.get(me, me)

# The synced fleet-config.json is the old coordinator's; this host's own file is a stale copy until a takeover is done.
link_file = {} if os.path.realpath(link_path) in (os.path.realpath(elon_path), os.path.realpath(fleet_path)) else load(link_path)
own, synced = load(elon_path), load(env["TK_FLEET_SOURCE"])
cfg = merge(link_file, merge(own, synced) if fresh else merge(synced, own))
cfg["local_host"] = host
scan, babysit, placement = section(cfg, "issue_scan"), section(cfg, "babysit"), section(cfg, "worker_placement")
watch = section(cfg, "pr_watch")
slugs = list(dict.fromkeys((scan.get("repos") or []) + (watch.get("repos") or []) + list(conf_repos)))
watch.setdefault("repos", slugs)
scan.setdefault("repos", slugs)
cfg.setdefault("work_order", {"min_active": 12, "target_workers": "auto", "max_workers": "auto"})
section(cfg, "backup")["stamp"] = os.path.join(env["TK_STATE"], ".sync-ok")

# Local checkouts, as real paths (Orca and git worktrees report those).
host_roots = scan.get("host_repo_roots") if isinstance(scan.get("host_repo_roots"), dict) else {}
by_host = {h.lower(): m for h, m in host_roots.items() if isinstance(m, dict)}
old_roots = scan.get("repo_roots") if isinstance(scan.get("repo_roots"), dict) else {}
roots = {}
for slug in slugs:
    tries = [by_host.get(me, {}).get(slug), os.path.join(home, conf_repos[slug]) if slug in conf_repos else None, old_roots.get(slug)]
    found = next((os.path.realpath(os.path.expanduser(p)) for p in tries if p and os.path.isdir(os.path.expanduser(p))), None)
    if found:
        roots[slug] = found
    else:
        warn("no checkout of %s on this host, so it is not in repo_roots\tclone it, then add it to repo_roots in %s" % (slug, elon_path))
scan["repo_roots"] = roots
extra = [os.path.realpath(os.path.expanduser(p)) for p in cfg.get("repo_roots") or [] if isinstance(p, str) and p not in old_roots.values() and os.path.isdir(os.path.expanduser(p))]
cfg["repo_roots"] = list(dict.fromkeys(list(roots.values()) + extra))
if host_roots:
    for key in [k for k in host_roots if k.lower() == me]:
        del host_roots[key]
    host_roots[host] = dict(roots)

# worker_placement.repos is {host: {local repo id or owner/name: "id:<repo id on that host>"}}. The local ids change with the
# coordinator. This host's old entry already pairs the old coordinator's ids with this host's ids, so it translates the rest.
maps = section(placement, "repos")
for key in [k for k in maps if k.lower() == me and k != host]:
    maps[host] = maps.pop(key)
mine = maps.get(host) if isinstance(maps.get(host), dict) else {}
if orca_cli:
    result, err = orca("repo", "list")
    local = {}
    for repo in (result or {}).get("repos") or []:
        for slug, root in roots.items():
            if repo.get("path") and os.path.realpath(repo["path"]) == root:
                local[slug] = repo["id"]
    if not local:
        warn("Orca here lists none of the fleet repos (%s), so worker_placement.repos keeps the old ids\tadd the repos in Orca" % (err or "no match"))
    else:
        for slug in [s for s in roots if s not in local]:
            warn("%s is not in Orca on this host, so no worker can be placed for it\torca repo add %s" % (slug, roots[slug]))
        live = {}
        result, err = orca("environment", "list")
        if result is None:
            warn("cannot list the paired Orca hosts (%s), so their repo ids are the last known ones\tpair Orca on this host" % err)
        for item in (result or {}).get("environments") or []:
            name = names.get(str(item.get("name")).lower())
            if not name or name == host:
                continue
            result, err = orca("repo", "list", "--environment", item["name"])
            if result is None:
                warn("cannot read the repos on %s (%s), so its repo ids are the last known ones\tcheck Orca on %s" % (name, err, name))
                continue
            known = by_host.get(name.lower(), {})
            for repo in result.get("repos") or []:
                path = (repo.get("path") or "").rstrip("/")
                for slug in local:
                    if path and (known.get(slug) == path or (slug not in known and os.path.basename(path) == slug.split("/")[1])):
                        live.setdefault(name, {})[slug] = "id:" + repo["id"]
        ids = set(local.values())
        for name in set(maps) | set(live):
            if name == host:
                continue
            new = {}
            for key, val in (maps.get(name) or {}).items():
                key = key if "/" in key or key in ids else str(mine.get(key, ""))[3:]
                if "/" in key or key in ids:
                    new[key] = val
            new.update(live.get(name, {}))
            new.update({rid: new[slug] for slug, rid in local.items() if slug in new})
            maps[name] = new
        maps[host] = {key: "id:" + rid for slug, rid in local.items() for key in (rid, slug)}
else:
    warn("Orca does not answer on this host, so worker_placement.repos keeps the old coordinator's ids\tstart Orca here")


def first_run(data):
    runs = data.get("runs")
    return dict(runs[0]) if isinstance(runs, list) and runs and isinstance(runs[0], dict) else {}


def use_run(run_id, terminal):
    entry = first_run(cfg)
    entry.update(id=run_id, terminal=terminal)
    entry.setdefault("waiter_pattern", r"elon-wait\.sh")
    cfg["runs"] = [entry]
    scan.update(run=run_id, from_terminal=terminal)
    # Set babysit fields follow issue_scan. Unset ones stay unset: fleet-watch then reads issue_scan itself.
    if babysit.get("run"):
        babysit["run"] = run_id
    if babysit.get("from_terminal"):
        babysit["from_terminal"] = terminal


recorded = [r for r in (first_run(own), first_run(synced)) if r.get("id")]
if not orca_cli:
    warn("Orca does not answer on this host, so no local Orca run was made and the recorded one was kept\tstart Orca here")
else:
    unsure = ""
    for run in recorded:
        result, err = orca("orchestration", "run-show", "--id", run["id"], "--full")
        if result is None:
            # Either error means the run does not live here; the second is a run whose home host is off.
            unsure = unsure or ("" if err in ("run_not_found", "run_home_unreachable") else err)
            continue
        handle = (result.get("run") or result).get("coordinator_handle") or ""
        if handle.startswith("peer:"):  # a mirror of a run that lives on another host
            continue
        use_run(run["id"], handle or run.get("terminal") or "")
        print("ok: Orca run %s is local" % run["id"])
        break
    else:
        if unsure:
            warn("cannot tell whether the recorded Orca run is local (%s), so it was kept\tcheck orca orchestration run-show --id %s" % (unsure, recorded[0]["id"]))
        elif dry:
            print("would create a local Orca run")
        else:
            args = ["orchestration", "run-create", "--objective", "Coordinated from %s (%s)" % (host, time.strftime("%Y-%m-%d")), "--full"]
            terminal = env.get("ORCA_TERMINAL_HANDLE", "")
            result, err = orca(*args, *(["--from", terminal] if terminal else []))
            run = (result or {}).get("run") or result or {}
            handle = run.get("coordinator_handle") or terminal
            use_run(run.get("id") or "", handle)
            if not run.get("id"):
                warn("creating a local Orca run failed (%s), so no run is recorded\torca orchestration run-create --objective coordinator, then put its id in %s" % (err or "no run id", elon_path))
            else:
                print("ok: created local Orca run %s" % run["id"])
                if not handle:
                    warn("Orca run %s has no terminal yet\tstart the coordinator agent here, then put its terminal in %s" % (run["id"], elon_path))

if dry:
    print("would write %s (local_host %s, %d repo roots) and link %s to it" % (elon_path, host, len(cfg["repo_roots"]), link_path))
    sys.exit(0)
write(elon_path, cfg)
if synced and os.path.realpath(fleet_path) != os.path.realpath(elon_path):
    synced = {key: cfg[key] for key in synced}
    synced["local_host"] = host
    write(fleet_path, synced)
if os.path.realpath(link_path) != os.path.realpath(elon_path):
    os.makedirs(os.path.dirname(link_path), exist_ok=True)
    if os.path.lexists(link_path + ".tmp"):
        os.remove(link_path + ".tmp")
    os.symlink(elon_path, link_path + ".tmp")
    os.replace(link_path + ".tmp", link_path)
print("ok: wrote %s, linked %s" % (elon_path, link_path))
PY
}

say ""
say "== Step 7: fleet config and Orca run"
orca_cli=$(find_orca) || orca_cli=
: >"$tmp/config-warnings"
write_config || stop 7 "the fleet config was not written" "fix the error above, then re-run"
while IFS=$'\t' read -r what fix; do warn "$what" "$fix"; done <"$tmp/config-warnings"

run_installer() { # state dir, installer args...
  local dir=$1
  shift
  AGENT_STATE_DIR="$dir" DOTFILES_DIR="$dotfiles" FLEET_WATCH_CONFIG="$elon_json" \
    ORCA_CLI_COMMAND="${orca_cli:-orca-does-not-answer}" bash "$installer" "$@"
}
# The installer keeps an existing disabled entry disabled. A new coordinator had them off because it was a backup.
enable_automations() {
  local id want="fleet-watch team-audit-daily team-audit-weekly" name status
  while read -r id; do
    [ -n "$id" ] || continue
    with_timeout 30 "$orca_cli" automations edit "$id" --enabled --json </dev/null >/dev/null || return 1
  done <<<"$(with_timeout 30 "$orca_cli" automations list --json </dev/null | WANT="$want" python3 -c '
import json, os, sys
s = sys.stdin.read()
for a in json.loads(s[s.find("{"):])["result"]["automations"]:
    if a.get("name") in os.environ["WANT"].split() and not a.get("enabled"):
        print(a["id"])')"
  status=$(run_installer "$state" --status)
  for name in $want; do grep -qx "$name: enabled" <<<"$status" || return 1; done
}

say ""
say "== Step 8: local automations and sync"
if [ "$dry" = 1 ]; then
  if [ "$already" = 1 ]; then conf; else conf | fenced_conf; fi >"$tmp/coordinator.conf"
  run_installer "$tmp" --dry-run --install || stop 8 "the installer dry run failed" "read the lines above, fix them, then re-run"
  say "would run sync.sh install-agent $label and touch .sync-ok"
else
  run_installer "$state" --dry-run --install || stop 8 "the installer dry run failed" "read the lines above, fix them, then re-run"
  run_installer "$state" --install || stop 8 "installing the local automations failed" "read the lines above, fix them, then re-run"
  if [ -z "$orca_cli" ]; then
    [ "$fresh" = 0 ] || { mkdir -p "${enable_file%/*}" && touch "$enable_file"; } || stop 8 "cannot write $enable_file" "fix that folder, then re-run"
    warn "Orca does not answer on this host, so its Orca automations were not turned on" "start Orca here, then $rerun"
  elif [ "$fresh" = 1 ] || [ -e "$enable_file" ]; then
    enable_automations || stop 8 "fleet-watch, team-audit-daily and team-audit-weekly are not all enabled" "check orca automations list, then re-run"
    rm -f "$enable_file"
    say "ok: fleet-watch, team-audit-daily and team-audit-weekly are enabled"
  fi
  bash "$sync_sh" install-agent "$label" || stop 8 "could not install $label.plist" "bash $sync_sh install-agent $label, then re-run"
  touch "$state/.sync-ok"
fi

say ""
say "== Step 9: first push"
if [ "$dry" = 1 ]; then
  say "would run sync.sh push"
else
  if result=$(bash "$sync_sh" push 2>&1); then
    say "$result"
  else
    say "$result"
    stop 9 "the first push did not pass" "read the lines above, fix them, then bash $sync_sh push"
  fi
fi

say ""
say "Left for the owner:"
say "  * Orca pairing on this host"
say "  * start the coordinator agent here"
say "Hand back: run this same command on the other host."
