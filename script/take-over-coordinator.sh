#!/usr/bin/env bash
# Move the coordinator role to this host. Manual only: nothing schedules this, failover is never automatic.
# Hosts come from coordinator.conf in the private agent-state repo (`coordinator <name>`, ordered
# `backup <name>` lines, names are `hostname -s`). Hand back by running the same command on the other host.
#
# Usage: take-over-coordinator.sh --yes [--state-dir DIR] [--dry-run] [--skip-order] [--demote-old HOST]
#   --yes         required; without it the plan is printed and nothing runs
#   --dry-run     print what would happen after the read-only checks, change nothing
#   --skip-order  continue although an earlier backup answers ssh
#   --demote-old  explicitly run old-host shutdown (step 5) against HOST
#   --state-dir   agent-state checkout (default $AGENT_STATE_DIR or ~/agent-state)
#
# Steps: 2 fetch, validate coordinator.conf and fast-forward, 3 role checks, 4 fence (coordinator.conf,
# commit, push), 5 decommission old host over ssh (sync, handoff-runner by PID, automations/LaunchAgents),
# 6 restore live state, 7 update local coordinator config, symlink and Orca run, 8 install local sync
# and flip LaunchAgents/Orca automations, 9 one push and local validation. Safe to run again.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
dotfiles_dir=${DOTFILES_DIR:-$(cd "$here/.." && pwd -P)}
# shellcheck source=lib/app-path.sh
. "$here/lib/app-path.sh"

state=${AGENT_STATE_DIR:-$HOME/agent-state}
dry=0 yes=0 skip_order=0 demote_old_arg=""
while [ $# -gt 0 ]; do
  case "$1" in
    --yes) yes=1 ;;
    --dry-run) dry=1 ;;
    --skip-order) skip_order=1 ;;
    --demote-old) demote_old_arg=${2:?}; shift ;;
    --state-dir) state=${2:?}; shift ;;
    -h | --help) sed -n 2,16p "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

label=com.agent-state.sync
me_raw=$(hostname -s)
me=$(printf '%s' "$me_raw" | tr '[:upper:]' '[:lower:]')
sync_sh="$state/sync.sh"
install_auto_sh="${TAKEOVER_INSTALL_AUTOMATIONS:-$here/install-fleet-automations.sh}"
fleet_watch_config="${FLEET_WATCH_CONFIG:-$HOME/.claude/state/fleet-watch-elon.json}"
fleet_config="$HOME/.claude/state/fleet-config.json"
stub_config="$HOME/.config/fleet-watch/config.json"
demoted_stamp="${TAKEOVER_DEMOTED_FILE:-$HOME/.local/state/agent-team/takeover-demoted-sha}"
old_host_warnings=()

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
say() { printf '%s\n' "$*"; }
record_old_host_warning() {
  say "WARNING: $1"
  old_host_warnings+=("$1")
}
git_s() { git -C "$state" "$@"; }
conf() { git_s show origin/main:coordinator.conf 2>/dev/null; }
coord_name() { conf | awk '$1 == "coordinator" { print $2; exit }'; }
stop() { # step, what happened, next command
  say ""
  say "STOPPED at step $1: $2"
  say "State: this host $me; origin coordinator.conf names '$(coord_name)'."
  say "Next: $3"
  exit 1
}

with_timeout() {
  local secs=$1 pid killer rc
  shift
  if command -v timeout >/dev/null 2>&1; then timeout "$secs" "$@"; return; fi
  if command -v gtimeout >/dev/null 2>&1; then gtimeout "$secs" "$@"; return; fi
  "$@" <&0 &
  pid=$!
  (sleep "$secs"; kill "$pid" 2>/dev/null) >/dev/null 2>&1 &
  killer=$!
  wait "$pid"
  rc=$?
  kill "$killer" 2>/dev/null || true
  return $rc
}
ssh6() { with_timeout 8 ssh -o BatchMode=yes -o ConnectTimeout=6 "$@"; }
ssh_long() { with_timeout 90 ssh -o BatchMode=yes -o ConnectTimeout=6 "$@"; }

orca_app_bin=${FLEET_ORCA_APP_BIN:-$(app_path Orca.app)/Contents/Resources/bin}
resolve_orca_cli() {
  if [ -n "${ORCA_CLI_COMMAND:-}" ]; then
    command -v "$ORCA_CLI_COMMAND" >/dev/null 2>&1 || return 1
    printf '%s\n' "$ORCA_CLI_COMMAND"
    return 0
  fi
  if [ -x "$orca_app_bin/orca" ]; then
    printf '%s\n' "$orca_app_bin/orca"
    return 0
  fi
  if [ -z "${FLEET_ORCA_APP_BIN+x}" ] && command -v orca >/dev/null 2>&1; then
    command -v orca
    return 0
  fi
  if [ -z "${FLEET_ORCA_APP_BIN+x}" ] && [ -x "$HOME/.local/bin/orca" ]; then
    printf '%s\n' "$HOME/.local/bin/orca"
    return 0
  fi
  return 1
}

orca_runtime_ready() { # <orca_cli>
  local cli=$1 out
  if out=$(with_timeout 8 "$cli" status --json 2>/dev/null); then
    if ORCA_STATUS_OUT="$out" python3 - <<'PY' >/dev/null 2>&1
import json, os, sys
raw = os.environ["ORCA_STATUS_OUT"]
start, end = raw.find("{"), raw.rfind("}")
if start < 0 or end < start:
    sys.exit(1)
data = json.loads(raw[start:end + 1])
if not data.get("ok"):
    sys.exit(1)
rt = (data.get("result") or {}).get("runtime") or {}
if rt.get("reachable") is False:
    sys.exit(1)
sys.exit(0)
PY
    then
      return 0
    fi
  fi
  if out=$(with_timeout 8 "$cli" repo list --json 2>/dev/null); then
    ORCA_REPO_OUT="$out" python3 - <<'PY' >/dev/null 2>&1
import json, os, sys
raw = os.environ["ORCA_REPO_OUT"]
start, end = raw.find("{"), raw.rfind("}")
if start < 0 or end < start:
    sys.exit(1)
data = json.loads(raw[start:end + 1])
sys.exit(0 if data.get("ok") else 1)
PY
    return $?
  fi
  return 1
}

validate_conf_text() { # reads coordinator.conf on stdin; prints error reason on failure
  awk '
    /^[[:space:]]*(#|$)/ { next }
    $1 == "coordinator" {
      if (NF != 2 || $2 !~ /^[A-Za-z0-9._-]+$/) {
        print "malformed coordinator line: " $0
        exit 1
      }
      coords++
      next
    }
    $1 == "backup" {
      if (NF != 2 || $2 !~ /^[A-Za-z0-9._-]+$/) {
        print "malformed backup line: " $0
        exit 1
      }
      next
    }
    END {
      if (coords == 0) { print "missing coordinator line"; exit 1 }
      if (coords > 1) { print "multiple coordinator lines"; exit 1 }
    }
  '
}

canonical_host_name() { # <conf_text> <lower_name> <fallback>
  printf '%s\n' "$1" | awk -v want="$2" -v fb="$3" '
    ($1 == "coordinator" || $1 == "backup" || $1 == "host") && tolower($2) == want { print $2; found = 1; exit }
    END { if (!found) print fb }
  '
}

render_fenced_conf() { # <conf_text> <me_canon> <old>
  local text=$1 me_c=$2 old_c=$3 old_is_backup=0
  if [ -n "$old_c" ] && printf '%s\n' "$text" | awk '$1 == "backup" { print tolower($2) }' | grep -qx "$(lower "$old_c")"; then
    old_is_backup=1
  fi
  printf '%s\n' "$text" | awk -v me="$me_c" -v me_l="$(lower "$me_c")" -v old="$old_c" -v keep="$old_is_backup" '
    $1 == "coordinator" { print "coordinator " me; done = 1; next }
    $1 == "backup" && tolower($2) == me_l { if (old != "" && !keep) print "backup " old; next }
    { print }
    END { if (!done) print "coordinator " me }'
}

validate_local_json() {
  TK_FLEET_WATCH_CONFIG="$fleet_watch_config" \
  TK_FLEET_CONFIG="$fleet_config" \
  TK_STUB_CONFIG="$stub_config" \
  python3 - <<'PY'
import json
import os
import sys
from pathlib import Path

fw_path = Path(os.environ["TK_FLEET_WATCH_CONFIG"])
fc_path = Path(os.environ["TK_FLEET_CONFIG"])
stub_path = Path(os.environ["TK_STUB_CONFIG"])

targets = [fw_path, fc_path]
if stub_path.exists():
    same_file = False
    try:
        if fw_path.exists() and os.path.realpath(stub_path) == os.path.realpath(fw_path):
            same_file = True
    except OSError:
        pass
    if not same_file:
        targets.append(stub_path)

for path in targets:
    if not path.exists():
        continue
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        print(f"invalid JSON in {path}: {exc}")
        sys.exit(1)
    if not isinstance(data, dict):
        print(f"expected JSON object in {path}")
        sys.exit(1)
PY
}

latest_fence_info() { # prints "<sha> <prev_host>" if latest fence on origin/main targets $me
  local line sha subj new_h prev
  line=$(git_s log -n 1 --grep='^coordinator: .* takes over from ' --format='%H %s' origin/main 2>/dev/null || true)
  [ -n "$line" ] || return 1
  sha=${line%% *}
  subj=${line#* }
  case "$subj" in
    "coordinator: "*" takes over from "*) ;;
    *) return 1 ;;
  esac
  new_h=${subj#coordinator: }
  new_h=${new_h%% takes over from *}
  prev=${subj##* takes over from }
  [ "$(lower "$new_h")" = "$me" ] || return 1
  [ -n "$prev" ] && [ "$prev" != "none" ] && [ "$(lower "$prev")" != "$me" ] || return 1
  case "$prev" in *[!A-Za-z0-9._-]*) return 1 ;; esac
  printf '%s %s\n' "$sha" "$prev"
}

say "Take over the coordinator role on $me (state: $state):"
say "  2. fetch, validate coordinator.conf and fast-forward the state repo"
say "  3. check this host is a backup and no earlier backup answers ssh"
say "  4. fence: set 'coordinator $me' in coordinator.conf, commit that file, push"
say "  5. decommission the old host over ssh (sync, handoff-runner by PID, automations/LaunchAgents)"
say "  6. restore live state with sync.sh pull (this host's .zshenv.local is kept)"
say "  7. update local fleet-watch-elon.json, fleet-config.json, config.json symlink, and local Orca run"
say "  8. install $label.plist and flip LaunchAgents and Orca automations via install-fleet-automations.sh"
say "  9. run one sync.sh push and validate local coordinator state"
if [ "$yes" != 1 ] && [ "$dry" != 1 ]; then
  say ""
  say "Refused: the owner runs this by hand. Re-run with --yes to go ahead, or --dry-run to look."
  exit 1
fi
[ "$dry" = 1 ] && say "(dry run: read-only checks, nothing is changed)"

say ""
say "== Step 2: fetch, validate coordinator.conf and fast-forward"
[ -d "$state/.git" ] && [ -f "$sync_sh" ] || stop 2 "$state is not an agent-state checkout" "clone agent-state there or pass --state-dir"
git_s fetch -q origin || stop 2 "git fetch failed" "check the network and gh sign-in, then re-run"
if ! git_s cat-file -e origin/main:coordinator.conf 2>/dev/null; then
  stop 2 "missing coordinator.conf in origin/main" "add coordinator.conf in $state and push, then re-run"
fi
origin_conf=$(conf)
conf_err=$(printf '%s\n' "$origin_conf" | validate_conf_text) || stop 2 "invalid coordinator.conf in origin/main ($conf_err)" "fix coordinator.conf in $state and push, then re-run"
if [ -n "$demote_old_arg" ]; then
  case "$demote_old_arg" in
    ""|*[!A-Za-z0-9._-]*) stop 2 "invalid --demote-old host '$demote_old_arg'" "pass a valid hostname" ;;
  esac
  [ "$(lower "$demote_old_arg")" != "$me" ] || stop 2 "--demote-old cannot be this host ($me)" "pass the old coordinator hostname"
fi
json_err=$(validate_local_json) || stop 2 "$json_err" "fix or remove the corrupt JSON file, then re-run"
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
me_canon=$(canonical_host_name "$origin_conf" "$me" "$me_raw")
already=0
demote_host=""
demote_fence_sha=""
say ""
say "== Step 3: role checks"
if [ "$(lower "$old")" = "$me" ]; then
  already=1
  if [ -n "$demote_old_arg" ]; then
    demote_host=$demote_old_arg
    say "This host is already the coordinator. Running requested old-host demotion for '$demote_host' (steps 5 to 9)."
  elif fence_info=$(latest_fence_info); then
    fence_cand_sha=${fence_info%% *}
    fence_cand_prev=${fence_info#* }
    recorded_sha=""
    [ -r "$demoted_stamp" ] && read -r recorded_sha <"$demoted_stamp" || true
    if [ "$recorded_sha" != "$fence_cand_sha" ]; then
      demote_host=$fence_cand_prev
      demote_fence_sha=$fence_cand_sha
      say "This host is already the coordinator, but old host '$demote_host' demotion is incomplete. Running steps 5 to 9."
    else
      say "This host is already the coordinator. Only restoring, reconciling config/automations, and turning on sync (steps 6 to 9)."
    fi
  else
    say "This host is already the coordinator. Only restoring, reconciling config/automations, and turning on sync (steps 6 to 9)."
  fi
else
  demote_host=${demote_old_arg:-$old}
  backups=$(conf | awk '$1 == "backup" { print $2 }')
  if ! printf '%s\n' "$backups" | tr '[:upper:]' '[:lower:]' | grep -qx "$me"; then
    stop 3 "this host is not a backup in coordinator.conf, so it cannot take over" "ask the owner to add 'backup $me' to coordinator.conf in agent-state"
  fi
  blockers=
  while read -r b; do
    [ -n "$b" ] || continue
    [ "$(lower "$b")" = "$me" ] && break
    [ "$(lower "$b")" = "$(lower "$old")" ] && continue
    if ssh6 "$b" true >/dev/null 2>&1; then
      say "WARNING: backup '$b' comes before this host and answers ssh. It should take over first."
      blockers="$blockers $b"
    fi
  done <<<"$backups"
  if [ -n "$blockers" ] && [ "$skip_order" != 1 ]; then
    stop 3 "earlier backup answers ssh:$blockers" "run this command on that host, or re-run here with --skip-order"
  fi
  say "ok: $me is a backup; old coordinator is '${old:-none}'."
fi

write_fence() {
  local f="$state/coordinator.conf" tmp cur
  cur=$(cat "$f")
  tmp=$(mktemp)
  render_fenced_conf "$cur" "$me_canon" "$old" >"$tmp" && cat "$tmp" >"$f"
  rm -f "$tmp"
}
fence_commit_push() {
  write_fence
  git_s add coordinator.conf
  git_s commit -q -m "coordinator: $me_canon takes over from ${old:-none}" -- coordinator.conf || return 1
  git_s push -q origin HEAD:main
}

stop_remote_handoff_runner() { # <host>
  local host=$1 out rc=0
  # Match handoff-runner[.]sh ... --[l]oop so this remote shell command never matches itself in ps output
  # and unrelated processes mentioning handoff-runner.sh are ignored. Never uses pkill or killall:
  # stops each matching process by PID only. Works safely under both sh and zsh (no unquoted word splitting).
  # shellcheck disable=SC2016
  out=$(ssh6 "$host" '
    [ -n "${ZSH_VERSION:-}" ] && emulate -L sh
    q="${HANDOFF_QUEUE_FILE:-}"
    if [ -z "$q" ]; then
      sf="${FLEET_WATCH_STATE:-$HOME/.local/state/agent-team/fleet-watch.state.json}"
      q="$(dirname "$sf")/handoff-queue.jsonl"
    fi
    pidfile="$q.runner.pid"
    nl="
"
    pids_nl=""
    add_pid() {
      case "$1" in ""|*[!0-9]*) return 0 ;; esac
      case "${nl}${pids_nl}${nl}" in
        *"${nl}${1}${nl}"*) return 0 ;;
      esac
      pids_nl="${pids_nl:+$pids_nl$nl}$1"
    }
    if [ -r "$pidfile" ]; then
      read -r pf_pid _rest <"$pidfile" || true
      case "$pf_pid" in
        ""|*[!0-9]*) ;;
        *)
          if kill -0 "$pf_pid" 2>/dev/null && ps -p "$pf_pid" -o args= 2>/dev/null | grep -Eq "handoff-runner[.]sh[[:space:]]+--[l]oop([[:space:]]|$)"; then
            add_pid "$pf_pid"
          fi
          ;;
      esac
    fi
    ps_pids=$(ps -eo pid=,args= 2>/dev/null | awk -v self="$$" -v pp="${PPID:-0}" '\''$1 ~ /^[0-9]+$/ && $1 != self && $1 != pp && $0 ~ /handoff-runner[.]sh[[:space:]]+--[l]oop([[:space:]]|$)/ { print $1 }'\'')
    while IFS= read -r p; do
      add_pid "$p"
    done <<EOF
$ps_pids
EOF
    if [ -z "$pids_nl" ]; then
      echo "handoff-runner: not running"
      exit 0
    fi
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      kill -TERM "$p" 2>/dev/null || true
    done <<EOF
$pids_nl
EOF
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      alive=0
      while IFS= read -r p; do
        [ -n "$p" ] || continue
        if kill -0 "$p" 2>/dev/null; then
          alive=1
          break
        fi
      done <<EOF
$pids_nl
EOF
      [ "$alive" -eq 1 ] || break
      sleep 0.2
    done
    rc=0
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      if kill -0 "$p" 2>/dev/null; then
        kill -KILL "$p" 2>/dev/null || true
        sleep 0.1
        kill -0 "$p" 2>/dev/null && rc=1
      fi
    done <<EOF
$pids_nl
EOF
    if [ -r "$pidfile" ]; then
      read -r pf_pid _rest <"$pidfile" || true
      case "${nl}${pids_nl}${nl}" in
        *"${nl}${pf_pid}${nl}"*)
          if [ -n "$pf_pid" ] && ! kill -0 "$pf_pid" 2>/dev/null; then
            rm -f "$pidfile"
          fi
          ;;
      esac
    fi
    pid_summary=$(printf "%s\n" "$pids_nl" | tr "\n" " " | sed "s/ $//")
    if [ "$rc" -eq 0 ]; then
      echo "handoff-runner: stopped pid(s) $pid_summary"
    else
      echo "handoff-runner: failed to stop all pid(s) $pid_summary"
    fi
    exit "$rc"
  ' 2>&1) || rc=$?
  if [ "$rc" -eq 0 ]; then
    say "old host $out"
    return 0
  else
    record_old_host_warning "could not stop handoff-runner.sh --loop on $host (exit $rc): $out"
    return "$rc"
  fi
}

flip_remote_automations() { # <host> <dry:0|1> <projected_conf_text>
  local host=$1 is_dry=$2 proj_conf=$3 out rc=0
  if [ "$is_dry" = 1 ]; then
    # Read-only preview on old coordinator with projected coordinator.conf in a temporary state dir.
    # shellcheck disable=SC2016
    out=$(printf '%s\n' "$proj_conf" | ssh_long "$host" '
      [ -n "${ZSH_VERSION:-}" ] && emulate -L sh
      ri=""
      for cand in "$HOME/dotfiles/script/install-fleet-automations.sh" "$HOME/GitHub/dotfiles/script/install-fleet-automations.sh"; do
        if [ -f "$cand" ]; then ri="$cand"; break; fi
      done
      if [ -z "$ri" ]; then
        echo "missing install-fleet-automations.sh on remote host"
        exit 4
      fi
      td=$(mktemp -d)
      trap '\''rm -rf "$td"'\'' EXIT
      cat >"$td/coordinator.conf"
      rd=$(cd "$(dirname "$ri")/.." && pwd -P)
      AGENT_STATE_DIR="$td" DOTFILES_DIR="$rd" bash "$ri" --dry-run --install
    ' 2>&1) || rc=$?
    if [ "$rc" -eq 0 ]; then
      say "$out"
    else
      record_old_host_warning "remote install-fleet-automations.sh --dry-run --install skipped on $host (exit $rc): $out"
    fi
    return 0
  fi

  # Real flip on old coordinator (best effort): fast-forward agent-state, dry-run first, then install.
  # shellcheck disable=SC2016
  out=$(ssh_long "$host" '
    [ -n "${ZSH_VERSION:-}" ] && emulate -L sh
    rs="${REMOTE_AGENT_STATE_DIR:-$HOME/agent-state}"
    if [ ! -d "$rs/.git" ]; then
      echo "missing agent-state repo at $rs"
      exit 4
    fi
    git -C "$rs" fetch -q origin || { echo "remote git fetch failed in $rs"; exit 5; }
    git -C "$rs" merge -q --ff-only origin/main || { echo "remote git fast-forward failed in $rs"; exit 6; }
    ri=""
    for cand in "$HOME/dotfiles/script/install-fleet-automations.sh" "$HOME/GitHub/dotfiles/script/install-fleet-automations.sh"; do
      if [ -f "$cand" ]; then ri="$cand"; break; fi
    done
    if [ -z "$ri" ]; then
      echo "missing install-fleet-automations.sh on remote host"
      exit 7
    fi
    rd=$(cd "$(dirname "$ri")/.." && pwd -P)
    AGENT_STATE_DIR="$rs" DOTFILES_DIR="$rd" bash "$ri" --dry-run --install && AGENT_STATE_DIR="$rs" DOTFILES_DIR="$rd" bash "$ri" --install
  ' 2>&1) || rc=$?
  if [ "$rc" -eq 0 ]; then
    say "$out"
    say "old host LaunchAgents and Orca automations flipped"
    return 0
  else
    record_old_host_warning "remote automation flip skipped or failed on $host (exit $rc): $out"
    return "$rc"
  fi
}

if [ "$already" = 0 ]; then
  projected_conf=$(render_fenced_conf "$origin_conf" "$me_canon" "$old")
else
  projected_conf=$origin_conf
fi

if [ "$already" = 0 ]; then
  say ""
  say "== Step 4: fence"
  if [ "$dry" = 1 ]; then
    say "would set 'coordinator $me_canon', commit coordinator.conf only, push"
  elif ! fence_commit_push; then
    say "push rejected, fetching and retrying once"
    git_s reset -q --hard HEAD~1
    git_s fetch -q origin || stop 4 "git fetch failed during the retry" "re-run when origin is reachable"
    git_s merge -q --ff-only origin/main || stop 4 "cannot fast-forward after the rejection" "inspect $state, then re-run"
    now=$(coord_name)
    [ "$(lower "$now")" = "$(lower "$old")" ] || stop 4 "coordinator changed to '$now' while this ran" "ask the owner who is coordinator now"
    fence_commit_push || stop 4 "push rejected twice" "check the origin settings, then re-run"
    demote_fence_sha=$(git_s rev-parse HEAD 2>/dev/null || true)
    say "ok: origin names $me_canon as coordinator. '${old:-none}' refuses on its next sync."
  else
    demote_fence_sha=$(git_s rev-parse HEAD 2>/dev/null || true)
    say "ok: origin names $me_canon as coordinator. '${old:-none}' refuses on its next sync."
  fi
fi

if [ "$already" = 0 ] || [ -n "$demote_host" ]; then
  say ""
  say "== Step 5: decommission the old host over ssh"
  if [ -z "$demote_host" ]; then
    say "no old coordinator recorded, nothing to stop"
  elif [ "$dry" = 1 ]; then
    say "would run launchctl bootout for $label on $demote_host over ssh"
    say "would stop any running handoff-runner.sh --loop process by PID on $demote_host over ssh"
    say "would run install-fleet-automations.sh --dry-run --install and --install on $demote_host over ssh"
    flip_remote_automations "$demote_host" 1 "$projected_conf"
  else
    step5_ok=1
    # shellcheck disable=SC2016
    ssh6 "$demote_host" '[ -n "${ZSH_VERSION:-}" ] && emulate -L sh; launchctl bootout gui/$(id -u)/'"$label"' >/dev/null 2>&1; if launchctl print gui/$(id -u)/'"$label"' >/dev/null 2>&1; then exit 3; fi' >/dev/null 2>&1
    case $? in
      0)
        say "old host sync stopped"
        stop_remote_handoff_runner "$demote_host" || step5_ok=0
        flip_remote_automations "$demote_host" 0 "$projected_conf" || step5_ok=0
        if [ "$step5_ok" -eq 1 ] && [ -n "$demote_fence_sha" ]; then
          mkdir -p "$(dirname "$demoted_stamp")"
          printf '%s\n' "$demote_fence_sha" >"$demoted_stamp"
        fi
        ;;
      3)
        stop 5 "the sync is still loaded on $demote_host" "ssh $demote_host launchctl bootout gui/\$(id -u)/$label, then re-run $0 --yes (the fence already holds $demote_host; re-running finishes stopping handoff-runner.sh --loop and flipping automations)"
        ;;
      *)
        step5_ok=0
        record_old_host_warning "old host unreachable, fenced by coordinator.conf (skipped stopping $label, handoff-runner.sh --loop, and install-fleet-automations.sh on $demote_host)"
        ;;
    esac
  fi
fi

say ""
say "== Step 6: restore live state"
if [ "$dry" = 1 ]; then
  say "would run sync.sh pull, keeping $HOME/.zshenv.local"
else
  aside=
  if [ -f "$HOME/.zshenv.local" ]; then aside=$(mktemp) && cp -p "$HOME/.zshenv.local" "$aside"; fi
  bash "$sync_sh" pull
  pull_rc=$?
  if [ -n "$aside" ]; then cp -p "$aside" "$HOME/.zshenv.local"; rm -f "$aside"; fi
  [ "$pull_rc" -eq 0 ] || stop 6 "sync.sh pull failed" "bash $sync_sh pull, then re-run"
  say "ok: live state restored"
fi

say ""
say "== Step 7: local coordinator config, symlink and Orca run"
orca_cli=""
orca_ready_cli=""
if orca_cli=$(resolve_orca_cli); then
  if orca_runtime_ready "$orca_cli"; then
    orca_ready_cli=$orca_cli
  else
    say "WARNING: Orca runtime unreachable via $orca_cli; skipped Orca repo ID mapping, local Orca run creation, and Orca automation updates"
  fi
else
  say "WARNING: Orca CLI unavailable; skipped Orca repo ID mapping, local Orca run creation, and Orca automation updates"
fi

reconcile_fleet_config() {
  TK_STATE_DIR="$state" \
  TK_HOME="$HOME" \
  TK_ME_LOWER="$me" \
  TK_ME_RAW="$me_raw" \
  TK_OLD="$old" \
  TK_FLEET_WATCH_CONFIG="$fleet_watch_config" \
  TK_FLEET_CONFIG="$fleet_config" \
  TK_STUB_CONFIG="$stub_config" \
  TK_ORCA_CLI="$orca_ready_cli" \
  TK_DRY="$dry" \
  TK_CONF_TEXT="$projected_conf" \
  python3 - <<'PY'
import copy
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

state_dir = os.environ["TK_STATE_DIR"]
home = os.environ["TK_HOME"]
me_lower = os.environ["TK_ME_LOWER"]
me_raw = os.environ["TK_ME_RAW"]
fw_path = Path(os.environ["TK_FLEET_WATCH_CONFIG"])
fc_path = Path(os.environ["TK_FLEET_CONFIG"])
stub_path = Path(os.environ["TK_STUB_CONFIG"])
orca_cli = os.environ.get("TK_ORCA_CLI", "").strip()
dry = os.environ.get("TK_DRY", "0") == "1"
conf_text = os.environ["TK_CONF_TEXT"]

SLUG_RE = re.compile(r"^(?:git@[^:/]+:|[A-Za-z+]+://[^/]+/)([^/]+/[^/]+?)(?:\.git)?$")


def parse_slug(url: str) -> str | None:
    m = SLUG_RE.match(url.strip())
    return m.group(1) if m else None


def resolve_local_path(raw: str) -> str:
    expanded = os.path.expanduser(raw.strip())
    if not expanded:
        return ""
    if os.path.exists(expanded):
        return os.path.realpath(expanded)
    if expanded.startswith(("/", "./", "../")):
        return os.path.abspath(expanded)
    return expanded


def git_origin_slug(path: str) -> str | None:
    if not os.path.isdir(path):
        return None
    try:
        proc = subprocess.run(
            ["git", "-C", path, "remote", "get-url", "origin"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if proc.returncode != 0:
        return None
    return parse_slug(proc.stdout.strip())


def load_json_strict(path: Path) -> dict | None:
    if not path.exists():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        print(f"ERROR: invalid JSON in {path}: {exc}", file=sys.stderr)
        sys.exit(1)
    if not isinstance(data, dict):
        print(f"ERROR: expected JSON object in {path}", file=sys.stderr)
        sys.exit(1)
    return data


def is_empty_val(val) -> bool:
    return val is None or val == "" or val == [] or val == {}


def deep_merge_prefer_nonempty(base: dict, overlay: dict) -> dict:
    out = copy.deepcopy(base)
    for k, v in overlay.items():
        if isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k] = deep_merge_prefer_nonempty(out[k], v)
        elif not is_empty_val(v) or k not in out:
            out[k] = copy.deepcopy(v)
    return out


def parse_orca_json(raw: str) -> dict | None:
    start, end = raw.find("{"), raw.rfind("}")
    if start < 0 or end < start:
        return None
    try:
        data = json.loads(raw[start:end + 1])
    except ValueError:
        return None
    return data if isinstance(data, dict) else None


def run_orca(*args: str, timeout: int = 12) -> tuple[int, dict | None, str]:
    if not orca_cli:
        return 127, None, "orca cli unavailable"
    try:
        proc = subprocess.run(
            [orca_cli, *args, "--json"],
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        return 124, None, str(exc)
    data = parse_orca_json(proc.stdout or "")
    err = (proc.stderr or proc.stdout or "").strip()
    return proc.returncode, data, err


def atomic_write_json(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    tmp.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def atomic_symlink(link_path: Path, target_path: Path) -> None:
    link_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = link_path.with_name(f".{link_path.name}.link.{os.getpid()}")
    try:
        tmp.unlink()
    except FileNotFoundError:
        pass
    os.symlink(str(target_path), str(tmp))
    os.replace(tmp, link_path)


# 1. Parse coordinator.conf for canonical host names, hosts list, and repo definitions.
conf_coord = ""
conf_backups: list[str] = []
conf_hosts: list[str] = []
conf_repos: list[tuple[str, str]] = []
for raw_line in conf_text.splitlines():
    line = raw_line.strip()
    if not line or line.startswith("#"):
        continue
    parts = line.split()
    kind = parts[0]
    if kind == "coordinator" and len(parts) >= 2:
        conf_coord = parts[1]
    elif kind == "backup" and len(parts) >= 2:
        conf_backups.append(parts[1])
    elif kind == "host" and len(parts) >= 2:
        conf_hosts.append(parts[1])
    elif kind == "repo" and len(parts) >= 3:
        slug = parse_slug(parts[1])
        if slug:
            conf_repos.append((slug, parts[2]))

canon_map: dict[str, str] = {}
for h in [conf_coord, *conf_backups, *conf_hosts]:
    if h and h.lower() not in canon_map:
        canon_map[h.lower()] = h
local_host = canon_map.get(me_lower, me_raw)

# 2. Load existing configs strictly (corrupt JSON stops before modifying files).
fc_live = load_json_strict(fc_path)
fc_repo = load_json_strict(Path(state_dir) / "fleet-config.json") if fc_live is None else None
fleet_cfg = fc_live if fc_live is not None else fc_repo
elon_cfg = load_json_strict(fw_path)

stub_cfg = None
if stub_path.exists():
    same_file = False
    try:
        if fw_path.exists() and os.path.realpath(stub_path) == os.path.realpath(fw_path):
            same_file = True
    except OSError:
        pass
    if not same_file:
        stub_cfg = load_json_strict(stub_path)

cfg: dict = {}
if stub_cfg:
    cfg = deep_merge_prefer_nonempty(cfg, stub_cfg)
if elon_cfg:
    cfg = deep_merge_prefer_nonempty(cfg, elon_cfg)
if fleet_cfg:
    cfg = deep_merge_prefer_nonempty(cfg, fleet_cfg)

cfg["local_host"] = local_host
if not isinstance(cfg.get("leads"), list):
    cfg["leads"] = []

# 3. Collect slugs and resolve local repo_roots via realpath.
ordered_slugs: list[str] = []
slug_to_local: dict[str, str] = {}
slug_to_rel: dict[str, str] = {}


def add_slug(slug: str | None) -> None:
    if slug and "/" in slug and slug not in ordered_slugs:
        ordered_slugs.append(slug)


def record_local_path(slug: str, raw_p: str, prefer: bool = False) -> None:
    add_slug(slug)
    resolved = resolve_local_path(raw_p)
    if not resolved:
        return
    cur = slug_to_local.get(slug)
    if cur is None:
        slug_to_local[slug] = resolved
    elif prefer and os.path.exists(resolved):
        slug_to_local[slug] = resolved
    elif not os.path.exists(cur) and os.path.exists(resolved):
        slug_to_local[slug] = resolved


issue_scan_in = cfg.get("issue_scan") if isinstance(cfg.get("issue_scan"), dict) else {}
host_repo_roots_in = issue_scan_in.get("host_repo_roots") if isinstance(issue_scan_in.get("host_repo_roots"), dict) else {}
for h_key, mapping in host_repo_roots_in.items():
    if isinstance(h_key, str) and h_key.lower() == me_lower and isinstance(mapping, dict):
        for slug, raw_p in mapping.items():
            if isinstance(slug, str) and isinstance(raw_p, str):
                record_local_path(slug, raw_p, prefer=True)

for slug, rel_dest in conf_repos:
    slug_to_rel[slug] = rel_dest.strip("/")
    record_local_path(slug, os.path.join(home, rel_dest))

if isinstance(issue_scan_in.get("repo_roots"), dict):
    for slug, raw_p in issue_scan_in["repo_roots"].items():
        if isinstance(slug, str) and isinstance(raw_p, str):
            record_local_path(slug, raw_p)

raw_repo_roots: list[str] = []
if isinstance(cfg.get("repo_roots"), list):
    known_paths = set(slug_to_local.values())
    for raw_p in cfg["repo_roots"]:
        if isinstance(raw_p, str) and raw_p.strip():
            resolved = resolve_local_path(raw_p)
            if resolved:
                raw_repo_roots.append(resolved)
                if resolved not in known_paths:
                    slug = git_origin_slug(resolved)
                    if slug:
                        record_local_path(slug, resolved, prefer=True)
                        known_paths.add(resolved)

for section in (cfg.get("pr_watch"), issue_scan_in):
    if isinstance(section, dict):
        for list_key in ("repos", "pr_repos"):
            vals = section.get(list_key)
            if isinstance(vals, list):
                for item in vals:
                    if isinstance(item, str):
                        add_slug(item.strip())

# 4. Discover Orca repo IDs (local and remote environments) when Orca CLI is ready.
local_slug_to_id: dict[str, str] = {}
remote_env_repos: dict[str, dict[str, str]] = {}
local_runtime_id = ""


def match_repo_slug(repo_obj: dict, host_name: str | None = None, is_local: bool = False) -> str | None:
    rpath = repo_obj.get("path") or ""
    dname = repo_obj.get("displayName") or ""
    if is_local and isinstance(rpath, str) and rpath.strip():
        resolved = resolve_local_path(rpath)
        for slug, lp in slug_to_local.items():
            if lp == resolved:
                return slug
        slug = git_origin_slug(resolved)
        if slug:
            return slug
    if host_name and isinstance(rpath, str) and rpath.strip():
        norm_rp = rpath.rstrip("/")
        for h_key, mapping in host_repo_roots_in.items():
            if isinstance(h_key, str) and h_key.lower() == host_name.lower() and isinstance(mapping, dict):
                for slug, hp in mapping.items():
                    if isinstance(hp, str) and hp.rstrip("/") == norm_rp:
                        return slug
        for slug, rel in slug_to_rel.items():
            if norm_rp.endswith("/" + rel):
                return slug
    # Unambiguous basename/displayName fallback against known slugs.
    candidates: set[str] = set()
    base = os.path.basename(rpath.rstrip("/")) if isinstance(rpath, str) and rpath else ""
    for slug in ordered_slugs:
        short = slug.split("/", 1)[1]
        if (base and base == short) or (isinstance(dname, str) and dname == short):
            candidates.add(slug)
    if len(candidates) == 1:
        return next(iter(candidates))
    return None


if orca_cli:
    s_rc, s_data, _ = run_orca("status")
    if s_rc == 0 and s_data and s_data.get("ok"):
        local_runtime_id = str(((s_data.get("result") or {}).get("runtime") or {}).get("runtimeId") or "")

    lr_rc, lr_data, lr_err = run_orca("repo", "list")
    if lr_rc == 0 and lr_data and lr_data.get("ok"):
        for r in (lr_data.get("result") or {}).get("repos") or []:
            if not isinstance(r, dict) or not r.get("id"):
                continue
            slug = match_repo_slug(r, host_name=local_host, is_local=True)
            if slug:
                local_slug_to_id[slug] = str(r["id"])
                if isinstance(r.get("path"), str) and r["path"].strip():
                    record_local_path(slug, r["path"], prefer=True)
    else:
        print(f"WARNING: local orca repo list failed; skipped local repo ID mapping ({lr_err})")

    ev_rc, ev_data, ev_err = run_orca("environment", "list")
    if ev_rc == 0 and ev_data and ev_data.get("ok"):
        for env in (ev_data.get("result") or {}).get("environments") or []:
            if not isinstance(env, dict):
                continue
            env_name = str(env.get("name") or "").strip()
            if not env_name or env_name.lower() == me_lower:
                continue
            canon_env = canon_map.get(env_name.lower(), env_name)
            rr_rc, rr_data, rr_err = run_orca("repo", "list", "--environment", env_name)
            if rr_rc != 0 or not rr_data or not rr_data.get("ok"):
                print(f"WARNING: remote orca repo list failed for {canon_env}; preserving existing mapping ({rr_err})")
                continue
            matched: dict[str, str] = {}
            for r in (rr_data.get("result") or {}).get("repos") or []:
                if not isinstance(r, dict) or not r.get("id"):
                    continue
                slug = match_repo_slug(r, host_name=canon_env, is_local=False)
                if slug:
                    matched[slug] = str(r["id"])
            remote_env_repos[canon_env] = matched
    else:
        print(f"WARNING: orca environment list failed; skipped remote repo ID mapping ({ev_err})")

# Finalize deduplicated realpath repo_roots list (prefer resolved local paths, keep existing extra paths on disk).
final_repo_roots: list[str] = []
for s in ordered_slugs:
    if s in slug_to_local:
        rp = resolve_local_path(slug_to_local[s])
        if rp and rp not in final_repo_roots:
            final_repo_roots.append(rp)
for p in raw_repo_roots:
    rp = resolve_local_path(p)
    if rp and rp not in final_repo_roots and (not final_repo_roots or os.path.exists(rp)):
        final_repo_roots.append(rp)
cfg["repo_roots"] = final_repo_roots

# 5. Ensure complete required sections.
pr_watch = cfg.get("pr_watch") if isinstance(cfg.get("pr_watch"), dict) else {}
if not isinstance(pr_watch.get("repos"), list) or not pr_watch["repos"]:
    pr_watch["repos"] = list(ordered_slugs)
pr_watch.setdefault("stuck_minutes", 30)
if not isinstance(pr_watch.get("workflows"), list) or not pr_watch["workflows"]:
    pr_watch["workflows"] = ["Checks", "Review"]
cfg["pr_watch"] = pr_watch

issue_scan = cfg.get("issue_scan") if isinstance(cfg.get("issue_scan"), dict) else {}
issue_scan.setdefault("enabled", True)
issue_scan["host"] = issue_scan.get("host") or "local"
if not isinstance(issue_scan.get("repos"), list) or not issue_scan["repos"]:
    issue_scan["repos"] = list(ordered_slugs)
if not isinstance(issue_scan.get("pr_repos"), list) or not issue_scan["pr_repos"]:
    issue_scan["pr_repos"] = list(issue_scan["repos"])
issue_scan["repo_roots"] = {s: slug_to_local[s] for s in ordered_slugs if s in slug_to_local}
if not isinstance(issue_scan.get("hosts"), list) or not issue_scan["hosts"]:
    other_hosts = [h for h in conf_hosts if h.lower() != me_lower]
    issue_scan["hosts"] = [*other_hosts, "local"]
if isinstance(issue_scan.get("host_repo_roots"), dict):
    issue_scan["host_repo_roots"][local_host] = dict(issue_scan["repo_roots"])
cfg["issue_scan"] = issue_scan

babysit = cfg.get("babysit") if isinstance(cfg.get("babysit"), dict) else {}
babysit.setdefault("per_pass_cap", 2)
sv = babysit.get("standing_verifier") if isinstance(babysit.get("standing_verifier"), dict) else {}
sv.setdefault("enabled", True)
if not isinstance(sv.get("hosts"), list) or not sv["hosts"]:
    sv["hosts"] = ["auto"]
babysit["standing_verifier"] = sv
cfg["babysit"] = babysit

work_order = cfg.get("work_order") if isinstance(cfg.get("work_order"), dict) else {}
work_order.setdefault("min_active", 12)
work_order.setdefault("target_workers", 18)
work_order.setdefault("max_workers", 18)
cfg["work_order"] = work_order

backup = cfg.get("backup") if isinstance(cfg.get("backup"), dict) else {}
backup["stamp"] = os.path.join(state_dir, ".sync-ok")
cfg["backup"] = backup

wp = cfg.get("worker_placement") if isinstance(cfg.get("worker_placement"), dict) else {}
wp_repos = wp.get("repos") if isinstance(wp.get("repos"), dict) else {}
# Normalize host casing keys and rebuild repo mappings keyed by local repo IDs and slugs.
if local_slug_to_id:
    local_map: dict[str, str] = {}
    for slug, rid in local_slug_to_id.items():
        local_map[rid] = f"id:{rid}"
    for slug, rid in local_slug_to_id.items():
        local_map[slug] = f"id:{rid}"
    for existing_k in list(wp_repos.keys()):
        if existing_k.lower() == me_lower and existing_k != local_host:
            del wp_repos[existing_k]
    wp_repos[local_host] = local_map

for env_name, matched in remote_env_repos.items():
    if not matched:
        continue
    env_map: dict[str, str] = {}
    for slug, remote_rid in matched.items():
        if slug in local_slug_to_id:
            env_map[local_slug_to_id[slug]] = f"id:{remote_rid}"
    for slug, remote_rid in matched.items():
        env_map[slug] = f"id:{remote_rid}"
    for existing_k in list(wp_repos.keys()):
        if existing_k.lower() == env_name.lower() and existing_k != env_name:
            del wp_repos[existing_k]
    wp_repos[env_name] = env_map

# Re-key any preserved host mappings by new local_repo_id when slug is known.
if local_slug_to_id:
    for h_name, mapping in wp_repos.items():
        if not isinstance(mapping, dict):
            continue
        for slug, local_rid in local_slug_to_id.items():
            if slug in mapping and local_rid not in mapping:
                mapping[local_rid] = mapping[slug]

wp["repos"] = wp_repos
if not isinstance(wp.get("order"), list) or not wp["order"]:
    wp["order"] = list(conf_hosts) if conf_hosts else [local_host]
wp.setdefault("recent_start_seconds", 300)
wp.setdefault("cores_per_worker", 1.7)
cfg["worker_placement"] = wp

# 6. Verify recorded Orca run is homed locally; create a fresh local run when not.
def first_run_entry(source: dict | None) -> dict | None:
    if not isinstance(source, dict):
        return None
    runs = source.get("runs")
    if isinstance(runs, list) and runs and isinstance(runs[0], dict):
        return runs[0]
    return None


def is_run_homed_locally(run_id: str) -> tuple[bool, str]:
    if not run_id or not orca_cli:
        return False, ""
    rc, data, _ = run_orca("orchestration", "run-show", "--id", run_id, "--full")
    if rc != 0 or not data or not data.get("ok"):
        return False, ""
    meta_rt = str((data.get("_meta") or {}).get("runtimeId") or local_runtime_id or "")
    res = data.get("result") or {}
    run_obj = res.get("run") if isinstance(res.get("run"), dict) else res
    home_rt = str(run_obj.get("homeRuntimeId") or run_obj.get("home_runtime_id") or "")
    if home_rt and meta_rt and home_rt != meta_rt:
        return False, ""
    handle = str(run_obj.get("coordinator_handle") or "")
    if handle.startswith("peer:"):
        return False, ""
    return True, handle


elon_run = first_run_entry(elon_cfg)
fleet_run = first_run_entry(fleet_cfg)
waiter_pattern = (
    (elon_run or {}).get("waiter_pattern")
    or (fleet_run or {}).get("waiter_pattern")
    or r"elon-wait\.sh"
)

if orca_cli:
    chosen_id = ""
    chosen_handle = ""
    for cand in (elon_run, fleet_run):
        cid = str((cand or {}).get("id") or "").strip()
        if not cid:
            continue
        ok_local, show_handle = is_run_homed_locally(cid)
        if ok_local:
            chosen_id = cid
            chosen_handle = show_handle or str((cand or {}).get("terminal") or "")
            break
    if chosen_id:
        print(f"ok: local Orca run verified ({chosen_id})")
        cfg["runs"] = [{
            "id": chosen_id,
            "terminal": chosen_handle,
            "waiter_pattern": waiter_pattern,
        }]
        cfg["issue_scan"]["run"] = chosen_id
        if chosen_handle:
            cfg["issue_scan"]["from_terminal"] = chosen_handle
        if isinstance(cfg.get("babysit"), dict):
            old_babysit_run = str(cfg["babysit"].get("run") or "").strip()
            if "run" in cfg["babysit"]:
                cfg["babysit"]["run"] = chosen_id
            if "from_terminal" in cfg["babysit"]:
                if chosen_handle:
                    cfg["babysit"]["from_terminal"] = chosen_handle
                elif old_babysit_run and old_babysit_run != chosen_id:
                    cfg["babysit"]["from_terminal"] = ""
    elif dry:
        objective = f"Coordinated from {local_host} ({time.strftime('%Y-%m-%d')})"
        print(f"would create fresh local Orca run: {orca_cli} orchestration run-create --objective {objective!r}")
    else:
        objective = f"Coordinated from {local_host} ({time.strftime('%Y-%m-%d')})"
        c_rc, c_data, c_err = run_orca("orchestration", "run-create", "--objective", objective, "--full")
        if c_rc != 0 or not c_data or not c_data.get("ok"):
            print(f"ERROR: failed to create local Orca run: {c_err}", file=sys.stderr)
            sys.exit(1)
        res = c_data.get("result") or {}
        run_obj = res.get("run") if isinstance(res.get("run"), dict) else res
        new_id = str(run_obj.get("id") or res.get("runId") or res.get("id") or "").strip()
        if not new_id:
            print(f"ERROR: orca run-create returned no run id: {c_data}", file=sys.stderr)
            sys.exit(1)
        new_handle = str(run_obj.get("coordinator_handle") or "").strip()
        cfg["runs"] = [{
            "id": new_id,
            "terminal": new_handle,
            "waiter_pattern": waiter_pattern,
        }]
        cfg["issue_scan"]["run"] = new_id
        cfg["issue_scan"]["from_terminal"] = new_handle
        if isinstance(cfg.get("babysit"), dict):
            if "run" in cfg["babysit"]:
                cfg["babysit"]["run"] = new_id
            if "from_terminal" in cfg["babysit"]:
                cfg["babysit"]["from_terminal"] = new_handle
        print(f"ok: created fresh local Orca run ({new_id})")
else:
    if not isinstance(cfg.get("runs"), list):
        cfg["runs"] = []

if dry:
    print(f"would write {fw_path} (local_host={local_host}, repo_roots={len(cfg['repo_roots'])}, pr_watch.repos={len(cfg['pr_watch']['repos'])})")
    if fc_live is not None:
        print(f"would update {fc_path} local_host={local_host}")
    print(f"would symlink {stub_path} -> {fw_path}")
    sys.exit(0)

# 7. Write updated configs and create symlink atomically.
atomic_write_json(fw_path, cfg)
if fc_live is not None:
    updated_fc = copy.deepcopy(fc_live)
    updated_fc["local_host"] = local_host
    for sync_key in ("runs", "repo_roots", "pr_watch", "issue_scan", "worker_placement", "babysit", "work_order", "backup"):
        if sync_key in updated_fc:
            updated_fc[sync_key] = copy.deepcopy(cfg[sync_key])
    atomic_write_json(fc_path, updated_fc)
atomic_symlink(stub_path, fw_path)

# 8. Validate written local coordinator state on disk.
errors: list[str] = []
written = load_json_strict(fw_path)
if not written:
    errors.append(f"missing {fw_path}")
else:
    if str(written.get("local_host") or "").lower() != me_lower:
        errors.append(f"local_host mismatch in {fw_path}")
    if not isinstance(written.get("pr_watch"), dict) or not isinstance(written["pr_watch"].get("repos"), list):
        errors.append(f"missing pr_watch.repos in {fw_path}")
    if not isinstance(written.get("issue_scan"), dict) or not isinstance(written["issue_scan"].get("repos"), list):
        errors.append(f"missing issue_scan.repos in {fw_path}")
    if not isinstance(written.get("worker_placement"), dict) or not isinstance(written["worker_placement"].get("repos"), dict):
        errors.append(f"missing worker_placement.repos in {fw_path}")
    if not isinstance(written.get("babysit"), dict):
        errors.append(f"missing babysit in {fw_path}")
    if not isinstance(written.get("work_order"), dict):
        errors.append(f"missing work_order in {fw_path}")
if not stub_path.is_symlink() or os.path.realpath(stub_path) != os.path.realpath(fw_path):
    errors.append(f"symlink {stub_path} does not point to {fw_path}")
if fc_path.exists():
    fc_check = load_json_strict(fc_path)
    if not fc_check or str(fc_check.get("local_host") or "").lower() != me_lower:
        errors.append(f"local_host mismatch in {fc_path}")
if errors:
    for err in errors:
        print(f"ERROR: local coordinator state validation failed: {err}", file=sys.stderr)
    sys.exit(1)

print(f"ok: wrote {fw_path}, linked {stub_path}")
PY
}

reconcile_fleet_config || stop 7 "local coordinator config reconciliation failed" "fix the error above, then re-run"

say ""
say "== Step 8: local sync, LaunchAgents and Orca automations"
if [ "$dry" = 1 ]; then
  say "would run sync.sh install-agent $label and touch .sync-ok"
  if [ -f "$install_auto_sh" ]; then
    tmp_state=$(mktemp -d)
    printf '%s\n' "$projected_conf" >"$tmp_state/coordinator.conf"
    local_orca_env="${orca_ready_cli:-__takeover_orca_unavailable__}"
    AGENT_STATE_DIR="$tmp_state" DOTFILES_DIR="$dotfiles_dir" FLEET_WATCH_CONFIG="$fleet_watch_config" \
      FLEET_AUTOMATIONS_ENABLE_COORDINATOR=1 ORCA_CLI_COMMAND="$local_orca_env" \
      bash "$install_auto_sh" --dry-run --install || {
        rm -rf "$tmp_state"
        stop 8 "install-fleet-automations.sh --dry-run --install failed" "inspect the output above, then re-run"
      }
    rm -rf "$tmp_state"
  fi
else
  bash "$sync_sh" install-agent "$label" || stop 8 "could not install $label.plist" "bash $sync_sh install-agent $label, then re-run"
  touch "$state/.sync-ok"
  if [ -f "$install_auto_sh" ]; then
    local_orca_env="${orca_ready_cli:-__takeover_orca_unavailable__}"
    AGENT_STATE_DIR="$state" DOTFILES_DIR="$dotfiles_dir" FLEET_WATCH_CONFIG="$fleet_watch_config" \
      FLEET_AUTOMATIONS_ENABLE_COORDINATOR=1 ORCA_CLI_COMMAND="$local_orca_env" \
      bash "$install_auto_sh" --dry-run --install || stop 8 "install-fleet-automations.sh --dry-run --install failed" "inspect the output above, then re-run"
    AGENT_STATE_DIR="$state" DOTFILES_DIR="$dotfiles_dir" FLEET_WATCH_CONFIG="$fleet_watch_config" \
      FLEET_AUTOMATIONS_ENABLE_COORDINATOR=1 ORCA_CLI_COMMAND="$local_orca_env" \
      bash "$install_auto_sh" --install || stop 8 "install-fleet-automations.sh --install failed" "inspect the output above, then re-run"
  else
    say "WARNING: $install_auto_sh not found; skipped local LaunchAgent and Orca automation flip"
  fi
fi

say ""
say "== Step 9: first push and final validation"
if [ "$dry" = 1 ]; then
  say "would run sync.sh push"
else
  if result=$(bash "$sync_sh" push 2>&1); then
    say "$result"
  else
    say "$result"
    stop 9 "the first push did not pass" "read the lines above, fix them, then bash $sync_sh push"
  fi
  [ -f "$state/.sync-ok" ] || stop 9 "missing $state/.sync-ok" "touch $state/.sync-ok and re-run"
  local_coord=$(awk '$1 == "coordinator" { print tolower($2); exit }' "$state/coordinator.conf" 2>/dev/null || true)
  [ "$local_coord" = "$me" ] || stop 9 "local coordinator.conf names '$local_coord', not '$me'" "inspect $state/coordinator.conf"
fi

if [ "${#old_host_warnings[@]}" -gt 0 ]; then
  say ""
  say "Warnings (old-host shutdown incomplete):"
  for w in "${old_host_warnings[@]}"; do
    say "  * $w"
  done
  if [ -n "$demote_host" ]; then
    say "  * To finish old-host demotion once reachable: $0 --yes --demote-old $demote_host"
  fi
fi

say ""
say "Left for the owner:"
say "  * Orca pairing on this host"
say "  * start the coordinator agent here"
say "Hand back: run this same command on the other host."
