#!/usr/bin/env bash
# Install Orca automations: fleet-watch (5 min), wrap-up-daily (worktree and disk cleanup, twice a day at 10:00 and 22:00),
# board-sweep (hourly), sync drift (daily), fleet-health-daily (04:00 and 16:00), team-audit-daily (06:30), team-audit-weekly (Monday 07:00), self-regression-bottleneck (every 2 hours) and weekly-update (Monday). wrap-up-daily is enabled on every Orca host;
# the rest are enabled only on the coordinator in agent-state/coordinator.conf. The old 10 minute wrap-up-scheduled
# round is no longer installed, and --install removes it from a host that still has it (owner decision 2026-11-23, #1533).
# On macOS it also manages OS-native LaunchAgents for tiered fleet health (fast 5m, medium 60m, deep 04:00) on the
# coordinator (disabling the overlapping Orca fleet-health-daily entry), coordinator-watch (5m fast check targeting
# the coordinator) only on hosts listed as 'backup <name>' in coordinator.conf (#3081), and com.dotfiles.host-telemetry
# (gui/$uid, StartInterval=300, #3080).
# On Linux with no Orca app it also manages the dotfiles-weekly-cache-clean, dotfiles-linux-daily-disk-round and
# dotfiles-host-telemetry systemd user timers, and dotfiles-wrap-up (wrap-up.sh --daily) where a headless Orca has put a
# CLI in ~/.orca/cli/bin (#2836).
# Private paths: env vars or ~/.config/fleet-watch/automations.env (no secrets in this repo).
#
# Usage: install-fleet-automations.sh --status
#        install-fleet-automations.sh [--dry-run] --install
#        install-fleet-automations.sh --uninstall
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/automation-path.sh
. "$here/lib/automation-path.sh"
# shellcheck source=lib/app-path.sh
. "$here/lib/app-path.sh"

orca_cli=${ORCA_CLI_COMMAND:-orca}
dry=0
action=""

usage() {
  sed -n '2,12p' "$0"
  printf '\n'
  printf '  --status     Print enabled/disabled for each fleet automation\n'
  printf '  --install    Create or update automations (idempotent by name)\n'
  printf '  --uninstall  Remove fleet automations by name\n'
  printf '  --dry-run    With --install, print planned orca and launchctl commands only\n'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --status) action=status ;;
    --install) action=install ;;
    --uninstall) action=uninstall ;;
    --dry-run) dry=1 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "install-fleet-automations: unknown option $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

[ -n "$action" ] || { usage >&2; exit 2; }
[ "$dry" = 1 ] && [ "$action" = install ] || [ "$dry" = 0 ] || {
  echo 'install-fleet-automations: --dry-run applies only to --install' >&2
  exit 2
}

env_file=${FLEET_AUTOMATIONS_ENV:-$HOME/.config/fleet-watch/automations.env}
if [ -f "$env_file" ]; then
  set -a
  # shellcheck source=/dev/null
  . "$env_file"
  set +a
fi

DOTFILES_DIR=${DOTFILES_DIR:-$HOME/dotfiles}
if [ -d "$DOTFILES_DIR" ]; then
  DOTFILES_DIR=$(cd "$DOTFILES_DIR" && pwd -P)
fi
if [ ! -f "$DOTFILES_DIR/script/fleet-watch.py" ]; then
  echo "install-fleet-automations: missing $DOTFILES_DIR/script/fleet-watch.py" >&2
  exit 1
fi
# Issue 855: failed rounds open an issue on the private fleet state repo. wrap-up.sh refuses a public one, since titles name hosts.
WRAP_UP_ISSUE_REPO=${WRAP_UP_ISSUE_REPO:-mingster/agent-state}
case "$WRAP_UP_ISSUE_REPO" in
  *[!A-Za-z0-9._/-]*) echo "install-fleet-automations: WRAP_UP_ISSUE_REPO must be owner/name" >&2; exit 2 ;;
esac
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
# A Linux host with no Orca has no wrap-up automation: a systemd user timer runs the git only branch prune (#2406).
linux_prune_timer() {
  local dir=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user unit=dotfiles-prune-merged
  [ "$(uname -s)" = Linux ] && command -v systemctl >/dev/null 2>&1 || return 0
  case "$action" in
    status)
      if [ -f "$dir/$unit.timer" ]; then echo "$unit.timer: installed"; else echo "$unit.timer: missing"; fi ;;
    install)
      if [ "$dry" = 1 ]; then echo "install-fleet-automations: would install $unit.timer in $dir"; return 0; fi
      mkdir -p "$dir" "$HOME/.orca/logs"
      cat >"$dir/$unit.service" <<UNIT
[Unit]
Description=Dotfiles merged branch prune

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash $DOTFILES_DIR/script/prune-merged-branches.sh --apply
StandardOutput=append:$HOME/.orca/logs/prune-merged-branches.log
StandardError=append:$HOME/.orca/logs/prune-merged-branches.log
UNIT
      cat >"$dir/$unit.timer" <<UNIT
[Unit]
Description=Dotfiles merged branch prune, daily

[Timer]
OnCalendar=*-*-* 04:45:00
Persistent=true

[Install]
WantedBy=timers.target
UNIT
      systemctl --user daemon-reload
      systemctl --user enable --now "$unit.timer"
      echo "install-fleet-automations: $unit.timer installed" ;;
    uninstall)
      [ -f "$dir/$unit.timer" ] || return 0
      systemctl --user disable --now "$unit.timer" || true
      rm -f "$dir/$unit.timer" "$dir/$unit.service"
      systemctl --user daemon-reload
      echo "install-fleet-automations: $unit.timer removed" ;;
  esac
}
# Linux systemd user timers rendered from $DOTFILES_DIR/systemd (#2591). An existing unit is replaced only when it carries
# the managed marker or its service runs the same script (a hand installed copy); anything else is left and refused.
# The wrap-up service also gets WRAP_UP_ISSUE_REPO (#2898): without it a failed round on a Linux host opened no issue.
linux_render() {
  sed "s|@DOTFILES_DIR@|$DOTFILES_DIR|g" "$DOTFILES_DIR/systemd/$1" | awk -v unit="$1" -v repo="$WRAP_UP_ISSUE_REPO" '
    { print }
    unit == "dotfiles-wrap-up.service" && $0 == "[Service]" { print "Environment=WRAP_UP_ISSUE_REPO=" repo }'
}
linux_unit_ours() { # <unit dir> <name>: 0 when both files of the pair are absent or ours
  local file runs=0 script=${2#dotfiles-}.sh
  if grep -qE "^ExecStart=.*/script/$script( |\$)" "$1/$2.service" 2>/dev/null; then runs=1; fi
  for file in "$1/$2.service" "$1/$2.timer"; do
    [ -e "$file" ] || [ -L "$file" ] || continue
    [ "$runs" = 1 ] || grep -q '^# Managed by dotfiles ' "$file" 2>/dev/null || return 1
  done
}
linux_unit_state() { # <unit dir> <name>
  local file
  [ -f "$1/$2.timer" ] || { echo missing; return; }
  linux_unit_ours "$1" "$2" || { echo unmanaged; return; }
  for file in "$2.service" "$2.timer"; do
    [ "$(linux_render "$file")" = "$(cat "$1/$file" 2>/dev/null)" ] || { echo outdated; return; }
  done
  systemctl --user is-enabled --quiet "$2.timer" >/dev/null 2>&1 || { echo 'installed, not enabled'; return; }
  echo installed
}
linux_unit_write() { # <unit dir> <name>
  local file
  mkdir -p "$1" "$HOME/.orca/logs" || return 1
  for file in "$2.service" "$2.timer"; do
    linux_render "$file" >"$1/$file.tmp" || { rm -f "$1/$file.tmp"; return 1; }
    mv -f "$1/$file.tmp" "$1/$file" || return 1 # replaces a link instead of writing through it
  done
  systemctl --user daemon-reload && systemctl --user enable "$2.timer" &&
    systemctl --user restart "$2.timer" # restart picks up a changed schedule
}
linux_disk_timers() {
  local dir=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user name file rc=0
  [ "$(uname -s)" = Linux ] && command -v systemctl >/dev/null 2>&1 || return 0
  for name in dotfiles-weekly-cache-clean dotfiles-linux-daily-disk-round dotfiles-wrap-up; do
    if [ "$action" = status ]; then
      echo "$name.timer: $(linux_unit_state "$dir" "$name")"
      continue
    fi
    if ! linux_unit_ours "$dir" "$name"; then
      echo "install-fleet-automations: refused $name: unmanaged unit in $dir, left as it is" >&2
      [ "$action" != install ] || rc=1
      continue
    fi
    case "$action" in
      install)
        # Without an Orca CLI, wrap-up --daily fails every round and opens an issue.
        [ "$name" != dotfiles-wrap-up ] || [ -x "$HOME/.orca/cli/bin/orca" ] || continue
        if [ "$dry" = 1 ]; then echo "install-fleet-automations: would install $name.timer in $dir"; continue; fi
        # Called with ||, so set -e is off in here: each step is checked.
        if ! linux_unit_write "$dir" "$name"; then
          echo "install-fleet-automations: failed to install $name.timer" >&2
          rc=1
          continue
        fi
        echo "install-fleet-automations: $name.timer installed" ;;
      uninstall)
        [ -f "$dir/$name.timer" ] || continue
        systemctl --user disable --now "$name.timer" || true
        rm -f "$dir/$name.timer" "$dir/$name.service"
        systemctl --user daemon-reload
        echo "install-fleet-automations: $name.timer removed" ;;
    esac
  done
  return "$rc"
}
# OS-native macOS LaunchAgents for tiered fleet health (#3081): removes Orca as a single point of failure.
# Coordinator gets fast (5m), medium (60m) and deep (04:00). Hosts listed as 'backup <name>' in coordinator.conf get
# coordinator-watch (5m fast check on coordinator). Other spoke Macs get neither.
mac_health_plist_write() { # <plist path> <label> <tier> <interval_or_hour> <auto_heal> <target_host_or_empty>
  local out_path=$1 label=$2 tier=$3 sched=$4 auto_heal=$5 target_host=$6
  local log_dir="$HOME/.local/state/agent-team" tool_path
  tool_path=$(automation_tool_path)
  mkdir -p "$(dirname "$out_path")" "$log_dir"
  FLEET_PLIST_PATH="$out_path" \
  FLEET_PLIST_LABEL="$label" \
  FLEET_PLIST_DOTFILES="$DOTFILES_DIR" \
  FLEET_PLIST_TIER="$tier" \
  FLEET_PLIST_SCHED="$sched" \
  FLEET_PLIST_AUTO_HEAL="$auto_heal" \
  FLEET_PLIST_OUT_DIR="$log_dir" \
  FLEET_PLIST_STATE_DIR="$state_dir" \
  FLEET_PLIST_TOOL_PATH="$tool_path" \
  FLEET_PLIST_TARGET_HOST="$target_host" \
  FLEET_PLIST_DB_PROBE="${FLEET_HEALTH_DB_PROBE:-}" \
  python3 - <<'PY'
import os, plistlib

out_path = os.environ["FLEET_PLIST_PATH"]
label = os.environ["FLEET_PLIST_LABEL"]
dotfiles = os.environ["FLEET_PLIST_DOTFILES"]
tier = os.environ["FLEET_PLIST_TIER"]
sched = os.environ["FLEET_PLIST_SCHED"]
auto_heal = os.environ["FLEET_PLIST_AUTO_HEAL"] == "1"
out_dir = os.environ["FLEET_PLIST_OUT_DIR"]
agent_state = os.environ["FLEET_PLIST_STATE_DIR"]
tool_path = os.environ["FLEET_PLIST_TOOL_PATH"]
target_host = os.environ["FLEET_PLIST_TARGET_HOST"]
db_probe = os.environ["FLEET_PLIST_DB_PROBE"]

args = ["/bin/bash", os.path.join(dotfiles, "script", "fleet-health-check.sh"), "--tier", tier]
if auto_heal:
    args.append("--auto-heal")
args.extend(["--alert", "--out-dir", out_dir])

env = {"PATH": tool_path, "AGENT_STATE_DIR": agent_state}
if target_host:
    env["FLEET_HEALTH_HOSTS"] = target_host
if db_probe and tier in ("medium", "deep"):
    env["FLEET_HEALTH_DB_PROBE"] = db_probe

doc = {
    "Label": label,
    "ProgramArguments": args,
    "EnvironmentVariables": env,
    "StandardOutPath": os.path.join(out_dir, f"{label}.out.log"),
    "StandardErrorPath": os.path.join(out_dir, f"{label}.err.log"),
}
if sched.startswith("hour:"):
    doc["StartCalendarInterval"] = {"Hour": int(sched.split(":", 1)[1]), "Minute": 0}
else:
    doc["StartInterval"] = int(sched)
    doc["RunAtLoad"] = True

tmp = out_path + ".tmp"
with open(tmp, "wb") as f:
    plistlib.dump(doc, f, fmt=plistlib.FMT_XML)
os.replace(tmp, out_path)
PY
}

mac_health_launchagents() {
  local dir="$HOME/Library/LaunchAgents"
  local lctl=${FLEET_AUTOMATIONS_LAUNCHCTL:-launchctl}
  local uid
  uid=$(id -u)
  [ "$(uname -s)" = Darwin ] || return 0
  local all_labels="com.dotfiles.fleet-health-fast com.dotfiles.fleet-health-medium com.dotfiles.fleet-health-deep com.dotfiles.coordinator-watch"
  local label plist
  case "$action" in
    status)
      for label in $all_labels; do
        plist="$dir/$label.plist"
        if [ -f "$plist" ]; then
          echo "$label: installed"
        else
          echo "$label: missing"
        fi
      done
      return 0
      ;;
    uninstall)
      for label in $all_labels; do
        plist="$dir/$label.plist"
        [ -f "$plist" ] || continue
        "$lctl" bootout "gui/$uid/$label" >/dev/null 2>&1 || true
        rm -f "$plist"
        echo "install-fleet-automations: $label removed"
      done
      return 0
      ;;
    install)
      [ -f "$state_dir/coordinator.conf" ] || return 0
      local coord_want=""
      coord_want=$(awk '$1 == "coordinator" { print $2; exit }' "$state_dir/coordinator.conf" 2>/dev/null | tr '[:upper:]' '[:lower:]')
      [ -n "$coord_want" ] || return 0
      local me="" is_backup=0
      me=$(hostname -s | tr '[:upper:]' '[:lower:]')
      if awk '$1 == "backup" { print tolower($2) }' "$state_dir/coordinator.conf" 2>/dev/null | grep -Fxq -- "$me"; then
        is_backup=1
      fi
      local want_labels=() remove_labels=()
      if [ "$me" = "$coord_want" ]; then
        want_labels=(
          "com.dotfiles.fleet-health-fast|fast|300|0|"
          "com.dotfiles.fleet-health-medium|medium|3600|1|"
          "com.dotfiles.fleet-health-deep|deep|hour:4|1|"
        )
        remove_labels=("com.dotfiles.coordinator-watch")
      elif [ "$is_backup" = 1 ]; then
        want_labels=("com.dotfiles.coordinator-watch|fast|300|0|$coord_want")
        remove_labels=(
          "com.dotfiles.fleet-health-fast"
          "com.dotfiles.fleet-health-medium"
          "com.dotfiles.fleet-health-deep"
        )
      else
        want_labels=()
        remove_labels=(
          "com.dotfiles.fleet-health-fast"
          "com.dotfiles.fleet-health-medium"
          "com.dotfiles.fleet-health-deep"
          "com.dotfiles.coordinator-watch"
        )
      fi
      local spec tier sched auto_heal target_host rc=0
      for spec in ${want_labels[@]+"${want_labels[@]}"}; do
        IFS='|' read -r label tier sched auto_heal target_host <<<"$spec"
        plist="$dir/$label.plist"
        if [ "$dry" = 1 ]; then
          echo "[dry-run] would install $label.plist in $dir (tier=$tier schedule=$sched${target_host:+ target=$target_host})"
          continue
        fi
        mac_health_plist_write "$plist" "$label" "$tier" "$sched" "$auto_heal" "$target_host" || {
          echo "install-fleet-automations: failed to write $label.plist" >&2
          rc=1
          continue
        }
        "$lctl" bootout "gui/$uid/$label" >/dev/null 2>&1 || true
        if ! "$lctl" bootstrap "gui/$uid" "$plist"; then
          echo "install-fleet-automations: failed to bootstrap $label" >&2
          rc=1
          continue
        fi
        echo "install-fleet-automations: $label installed"
      done
      for label in "${remove_labels[@]}"; do
        plist="$dir/$label.plist"
        [ -f "$plist" ] || continue
        if [ "$dry" = 1 ]; then
          echo "[dry-run] would remove $label.plist from $dir"
          continue
        fi
        "$lctl" bootout "gui/$uid/$label" >/dev/null 2>&1 || true
        rm -f "$plist"
        echo "install-fleet-automations: $label removed"
      done
      return "$rc"
      ;;
  esac
}

state_dir=${AGENT_STATE_DIR:-$HOME/agent-state}
# Local host auth and quota telemetry timer (5 min) on Linux systemd hosts (#3080).
linux_telemetry_timer() {
  local dir=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user unit=dotfiles-host-telemetry
  [ "$(uname -s)" = Linux ] && command -v systemctl >/dev/null 2>&1 || return 0
  case "$action" in
    status)
      if [ ! -f "$dir/$unit.timer" ]; then
        echo "$unit.timer: missing"
      elif ! linux_unit_ours "$dir" "$unit"; then
        echo "$unit.timer: unmanaged"
      else
        echo "$unit.timer: installed"
      fi ;;
    install)
      if ! linux_unit_ours "$dir" "$unit"; then
        echo "install-fleet-automations: refused $unit: unmanaged unit in $dir, left as it is" >&2
        return 1
      fi
      if [ "$dry" = 1 ]; then echo "install-fleet-automations: would install $unit.timer in $dir (every 5min)"; return 0; fi
      mkdir -p "$dir" "${XDG_STATE_HOME:-$HOME/.local/state}/agent-team" || {
        echo "install-fleet-automations: failed to create directories for $unit.timer" >&2
        return 1
      }
      bash "$DOTFILES_DIR/script/host-telemetry.sh" --print-systemd-service >"$dir/$unit.service.tmp" || {
        rm -f "$dir/$unit.service.tmp"
        echo "install-fleet-automations: failed to render $unit.service" >&2
        return 1
      }
      mv -f "$dir/$unit.service.tmp" "$dir/$unit.service" || {
        rm -f "$dir/$unit.service.tmp"
        echo "install-fleet-automations: failed to write $unit.service" >&2
        return 1
      }
      bash "$DOTFILES_DIR/script/host-telemetry.sh" --print-systemd-timer >"$dir/$unit.timer.tmp" || {
        rm -f "$dir/$unit.timer.tmp"
        echo "install-fleet-automations: failed to render $unit.timer" >&2
        return 1
      }
      mv -f "$dir/$unit.timer.tmp" "$dir/$unit.timer" || {
        rm -f "$dir/$unit.timer.tmp"
        echo "install-fleet-automations: failed to write $unit.timer" >&2
        return 1
      }
      systemctl --user daemon-reload || {
        echo "install-fleet-automations: failed to reload systemd for $unit.timer" >&2
        return 1
      }
      systemctl --user enable --now "$unit.timer" || {
        echo "install-fleet-automations: failed to enable $unit.timer" >&2
        return 1
      }
      echo "install-fleet-automations: $unit.timer installed" ;;
    uninstall)
      if ! linux_unit_ours "$dir" "$unit"; then
        echo "install-fleet-automations: refused $unit: unmanaged unit in $dir, left as it is" >&2
        return 1
      fi
      [ -f "$dir/$unit.timer" ] || return 0
      systemctl --user disable --now "$unit.timer" || true
      rm -f "$dir/$unit.timer" "$dir/$unit.service" || return 1
      systemctl --user daemon-reload || return 1
      echo "install-fleet-automations: $unit.timer removed" ;;
  esac
}
# Local host auth and quota telemetry LaunchAgent (gui/$uid, StartInterval=300) on macOS (#3080).
mac_telemetry_agent() {
  local label=com.dotfiles.host-telemetry dir="$HOME/Library/LaunchAgents" plist launchctl_cmd uid real_home can_launchctl=0
  [ "$(uname -s)" = Darwin ] || return 0
  plist="$dir/$label.plist"
  launchctl_cmd=${FLEET_TELEMETRY_LAUNCHCTL:-launchctl}
  uid=$(id -u)
  real_home=$(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)' 2>/dev/null || true)
  if command -v "$launchctl_cmd" >/dev/null 2>&1; then
    if [ -n "${FLEET_TELEMETRY_LAUNCHCTL:-}" ] || { [ -n "$real_home" ] && [ "$HOME" = "$real_home" ]; }; then
      can_launchctl=1
    fi
  fi
  case "$action" in
    status)
      if [ -f "$plist" ]; then echo "$label.plist: installed"; else echo "$label.plist: missing"; fi ;;
    install)
      if [ "$dry" = 1 ]; then
        echo "install-fleet-automations: would install $label.plist in $dir (gui/$uid, StartInterval=300)"
        return 0
      fi
      mkdir -p "$dir" "${XDG_STATE_HOME:-$HOME/.local/state}/agent-team" || {
        echo "install-fleet-automations: failed to create directories for $label.plist" >&2
        return 1
      }
      DOTFILES_DIR="$DOTFILES_DIR" bash "$DOTFILES_DIR/script/host-telemetry.sh" --print-launchagent >"$plist.tmp" || {
        rm -f "$plist.tmp"
        echo "install-fleet-automations: failed to render $label.plist" >&2
        return 1
      }
      mv -f "$plist.tmp" "$plist" || {
        rm -f "$plist.tmp"
        echo "install-fleet-automations: failed to write $label.plist" >&2
        return 1
      }
      if [ "$can_launchctl" = 1 ]; then
        "$launchctl_cmd" bootout "gui/$uid/$label" >/dev/null 2>&1 || true
        "$launchctl_cmd" bootstrap "gui/$uid" "$plist" || {
          echo "install-fleet-automations: failed to bootstrap $label.plist" >&2
          return 1
        }
        echo "install-fleet-automations: $label.plist installed"
      else
        echo "install-fleet-automations: $label.plist written (launchctl skipped for non-login HOME)"
      fi ;;
    uninstall)
      [ -f "$plist" ] || return 0
      if [ "$can_launchctl" = 1 ]; then
        "$launchctl_cmd" bootout "gui/$uid/$label" >/dev/null 2>&1 || true
      fi
      rm -f "$plist" || return 1
      echo "install-fleet-automations: $label.plist removed" ;;
  esac
}
if ! orca_cli=$(resolve_orca_cli); then
  echo "install-fleet-automations: skip: Orca app not installed on $(uname -n)"
  mac_health_launchagents || exit $?
  linux_prune_timer
  linux_disk_timers || exit 1
  linux_telemetry_timer || exit 1
  mac_telemetry_agent || exit 1
  exit 0
fi
# Scheduled config: repo_roots, host_caps, and per-host monitor paths.
# ~/.config/fleet-watch/config.json is not the scheduled config.
FLEET_WATCH_CONFIG=${FLEET_WATCH_CONFIG:-$HOME/.claude/state/fleet-watch-elon.json}
FLEET_WATCH_STATE=${FLEET_WATCH_STATE:-$HOME/.local/state/agent-team/fleet-watch.state.json}
FLEET_WATCH_AUTOMATION_LOG=${FLEET_WATCH_AUTOMATION_LOG:-$HOME/.orca/logs/fleet-watch.log}
FLEET_WATCH_PRECHECK_LOG=${FLEET_WATCH_PRECHECK_LOG:-$FLEET_WATCH_AUTOMATION_LOG}
FLEET_AUTOMATIONS_TIMEZONE=${FLEET_AUTOMATIONS_TIMEZONE:-${TZ:-}}
FLEET_AUTOMATIONS_PROVIDER=${FLEET_AUTOMATIONS_PROVIDER:-claude}
FLEET_WATCH_PRECHECK_TIMEOUT=${FLEET_WATCH_PRECHECK_TIMEOUT:-280}
WRAP_UP_SCHEDULED_REPO_LIMIT=${WRAP_UP_SCHEDULED_REPO_LIMIT:-600}  # the round budget still caps it
WRAP_UP_DAILY_LOG=${WRAP_UP_DAILY_LOG:-$HOME/.orca/logs/wrap-up-daily.log}
WRAP_UP_DAILY_PRECHECK_TIMEOUT=${WRAP_UP_DAILY_PRECHECK_TIMEOUT:-600}  # Orca caps a precheck at 600 s
SYNC_DRIFT_LOG=${SYNC_DRIFT_LOG:-$HOME/.local/state/agent-team/sync-team-skills-drift.log}
TEAM_AUDIT_DAILY_LOG=${TEAM_AUDIT_DAILY_LOG:-$HOME/.local/state/agent-team/team-audit-daily.log}
TEAM_AUDIT_WEEKLY_LOG=${TEAM_AUDIT_WEEKLY_LOG:-$HOME/.local/state/agent-team/team-audit-weekly.log}
SYNC_DRIFT_PRECHECK_TIMEOUT=${SYNC_DRIFT_PRECHECK_TIMEOUT:-300}
TEAM_AUDIT_DAILY_PRECHECK_TIMEOUT=${TEAM_AUDIT_DAILY_PRECHECK_TIMEOUT:-600}
TEAM_AUDIT_WEEKLY_PRECHECK_TIMEOUT=${TEAM_AUDIT_WEEKLY_PRECHECK_TIMEOUT:-600}
SELF_REGRESSION_BOTTLENECK_LOG=${SELF_REGRESSION_BOTTLENECK_LOG:-$HOME/.local/state/agent-team/self-regression-bottleneck.log}
SELF_REGRESSION_BOTTLENECK_PRECHECK_TIMEOUT=${SELF_REGRESSION_BOTTLENECK_PRECHECK_TIMEOUT:-120}
WEEKLY_UPDATE_LOG=${WEEKLY_UPDATE_LOG:-$HOME/.local/state/agent-team/weekly-update.log}
WEEKLY_UPDATE_PRECHECK_TIMEOUT=${WEEKLY_UPDATE_PRECHECK_TIMEOUT:-600}  # Orca caps a precheck at 600 s
FLEET_TOOLCHAIN_LOG=${FLEET_TOOLCHAIN_LOG:-$HOME/.local/state/agent-team/fleet-toolchain.log}
FLEET_TOOLCHAIN_PRECHECK_TIMEOUT=${FLEET_TOOLCHAIN_PRECHECK_TIMEOUT:-600}
FLEET_HEALTH_DAILY_LOG=${FLEET_HEALTH_DAILY_LOG:-$HOME/.local/state/agent-team/fleet-health-daily.log}
FLEET_HEALTH_DAILY_PRECHECK_TIMEOUT=${FLEET_HEALTH_DAILY_PRECHECK_TIMEOUT:-600}
# The value is stored in the automation command, so a URL with a password is refused here and never printed.
for db_target in $(printf '%s' "${FLEET_HEALTH_DB_PROBE:-}" | tr ',' ' '); do
  [[ "$db_target" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*:[0-9]{1,5}$ ]] || {
    echo "install-fleet-automations: FLEET_HEALTH_DB_PROBE must be host:port only" >&2
    exit 2
  }
done
BOARD_SWEEP_LOG=${BOARD_SWEEP_LOG:-$HOME/.local/state/agent-team/board-sweep.log}
BOARD_SWEEP_PRECHECK_TIMEOUT=${BOARD_SWEEP_PRECHECK_TIMEOUT:-600}  # above the two step limits in board-sweep.py
STAGING_DAILY_LOG=${STAGING_DAILY_LOG:-$HOME/.local/state/agent-team/staging-daily.log}
STAGING_DAILY_PRECHECK_TIMEOUT=${STAGING_DAILY_PRECHECK_TIMEOUT:-300}
FLEET_STAGING_DAILY_TIMEZONE=${FLEET_STAGING_DAILY_TIMEZONE:-Asia/Taipei}
FLEET_AUTOMATION_NAMES='fleet-watch wrap-up-daily board-sweep sync-team-skills-drift fleet-health-daily team-audit-daily team-audit-weekly self-regression-bottleneck weekly-update fleet-toolchain daily-program-1900'

precheck_path() {
  automation_tool_path
}

coordinator_name() {
  local conf want
  if [ ! -f "$state_dir/coordinator.conf" ]; then
    echo "install-fleet-automations: missing $state_dir/coordinator.conf" >&2
    return 1
  fi
  conf=$(cat "$state_dir/coordinator.conf" 2>/dev/null || true)
  want=$(printf '%s\n' "$conf" | awk '$1 == "coordinator" { print $2; exit }' | tr '[:upper:]' '[:lower:]')
  if [ -z "$want" ]; then
    echo "install-fleet-automations: missing coordinator in $state_dir/coordinator.conf" >&2
    return 1
  fi
  printf '%s' "$want"
}

host_is_coordinator() {
  local me want
  me=$(hostname -s | tr '[:upper:]' '[:lower:]')
  want=$1
  [ -n "$want" ] && [ "$me" = "$want" ]
}

automation_wrap() {
  local name=$1 log=$2
  shift 2
  local path shell_pw log_pw
  path=$(precheck_path)
  shell_pw=$(printf '%s' "$path" | sed "s/'/'\\\\''/g")
  log_pw=$(printf '%s' "$log" | sed "s/'/'\\\\''/g")
  printf "PATH='%s' bash '%s/script/automation-precheck-wrapper.sh' '%s' '%s' --" \
    "$shell_pw" "$DOTFILES_DIR" "$name" "$log_pw"
  while [ $# -gt 0 ]; do
    printf ' %q' "$1"
    shift
  done
  # The wrapper never exits 0. Its own code (1 ok, 2 failed) must reach Orca, and a 0 must never start the agent.
  printf ' || exit $?; exit 1'
}

# Run now skips the precheck and starts the agent, so the prompt runs the same job and replies with its result line.
# The agent's command exits 0 for an ok job (wrapper exit 1) and non zero otherwise, so an ok run shows no error.
manual_prompt() {
  local name=$1 precheck=$2 timeout=$3
  if [ -n "${FLEET_AUTOMATIONS_PROMPT:-}" ]; then
    printf '%s' "$FLEET_AUTOMATIONS_PROMPT"
    return 0
  fi
  precheck="${precheck%' || exit $?; exit 1'}; [ \$? -eq 1 ]"
  printf 'Manual run of the %s script job. Run the shell command below once, exactly as written, with a timeout of %s seconds. Do not run it again or try to fix anything. Do not edit, commit or open anything. Then reply with only the line it printed that starts with "ok %s" or "FAILED %s".\n\n%s\n' \
    "$name" "$timeout" "$name" "$name" "$precheck"
}

fleet_watch_precheck() {
  automation_wrap fleet-watch "$FLEET_WATCH_AUTOMATION_LOG" \
    env "FLEET_WATCH_LOG_PATH=$FLEET_WATCH_AUTOMATION_LOG" \
    python3 "$DOTFILES_DIR/script/fleet-watch.py" --config "$FLEET_WATCH_CONFIG" --state "$FLEET_WATCH_STATE"
}

wrap_up_daily_precheck() {
  local env_args=(
    "WRAP_UP_DAILY_LOG=$WRAP_UP_DAILY_LOG"
    "WRAP_UP_SCHEDULED_REPO_LIMIT=$WRAP_UP_SCHEDULED_REPO_LIMIT"
    "WRAP_UP_PRECHECK_TIMEOUT=$WRAP_UP_DAILY_PRECHECK_TIMEOUT"
  )
  [ -n "$WRAP_UP_ISSUE_REPO" ] && env_args+=("WRAP_UP_ISSUE_REPO=$WRAP_UP_ISSUE_REPO")
  automation_wrap wrap-up-daily "$WRAP_UP_DAILY_LOG" \
    env "${env_args[@]}" \
    bash "$DOTFILES_DIR/script/wrap-up.sh" --daily
}

board_sweep_precheck() {
  # The schedule shell is bare: name the orca CLI, or an unresolved one would skip every host and still exit 0.
  automation_wrap board-sweep "$BOARD_SWEEP_LOG" env "ORCA_CLI_COMMAND=$orca_cli" python3 "$DOTFILES_DIR/script/board-sweep.py"
}

sync_drift_precheck() {
  automation_wrap sync-team-skills-drift "$SYNC_DRIFT_LOG" \
    env "DOTFILES=$DOTFILES_DIR" "SYNC_DRIFT_LOG=$SYNC_DRIFT_LOG" bash "$DOTFILES_DIR/script/automation-precheck-sync-drift.sh"
}

fleet_health_daily_precheck() {
  # team-audit.sh reads the report from this folder. The script itself would follow XDG_STATE_HOME.
  local env_args=("AGENT_STATE_DIR=$state_dir")
  [ -n "${FLEET_HEALTH_DB_PROBE:-}" ] && env_args+=("FLEET_HEALTH_DB_PROBE=$FLEET_HEALTH_DB_PROBE")
  automation_wrap fleet-health-daily "$FLEET_HEALTH_DAILY_LOG" \
    env "${env_args[@]}" \
    bash "$DOTFILES_DIR/script/fleet-health-check.sh" --out-dir "$HOME/.local/state/agent-team" --auto-heal
}

team_audit_daily_precheck() {
  automation_wrap team-audit-daily "$TEAM_AUDIT_DAILY_LOG" \
    env "DOTFILES=$DOTFILES_DIR" "TEAM_AUDIT_DAILY_LOG=$TEAM_AUDIT_DAILY_LOG" bash "$DOTFILES_DIR/script/automation-precheck-team-audit-daily.sh"
}

team_audit_weekly_precheck() {
  automation_wrap team-audit-weekly "$TEAM_AUDIT_WEEKLY_LOG" \
    env "DOTFILES=$DOTFILES_DIR" "TEAM_AUDIT_WEEKLY_LOG=$TEAM_AUDIT_WEEKLY_LOG" bash "$DOTFILES_DIR/script/automation-precheck-team-audit-weekly.sh"
}

self_regression_bottleneck_precheck() {
  # The schedule shell is bare: name the orca CLI and fleet-watch config so alerts reach the coordinator run.
  # Redirect stdin from /dev/null so non-TTY runs never block. Allowlist only escalation=none|deduped|sent
  # and fail non-zero on missing config, missing/other escalation status, or bottlenecks=unknown even when exit is 0.
  # shellcheck disable=SC2016 # Expanded inside the nested bash -c command.
  local inner='cfg=${FLEET_WATCH_CONFIG:-}; if [ -z "$cfg" ] || [ ! -r "$cfg" ]; then echo "self-regression-bottleneck: missing or unreadable FLEET_WATCH_CONFIG: ${cfg:-<unset>}" >&2; exit 2; fi; out=$(python3 "$BRIEF_SCRIPT" --bottleneck-check </dev/null 2>&1); rc=$?; [ -z "$out" ] || printf "%s\n" "$out"; if [ "$rc" -ne 0 ]; then exit "$rc"; fi; esc=""; case "$out" in *escalation=*) esc=${out##*escalation=}; esc=${esc%%[[:space:]]*} ;; esac; fail_reason=""; case "$esc" in none|deduped|sent) ;; "") fail_reason="missing escalation status" ;; *) fail_reason="escalation=$esc" ;; esac; case "$out" in *bottlenecks=unknown*) fail_reason="${fail_reason:+$fail_reason }bottlenecks=unknown" ;; esac; if [ -n "$fail_reason" ]; then echo "self-regression-bottleneck: $fail_reason" >&2; exit 2; fi'
  automation_wrap self-regression-bottleneck "$SELF_REGRESSION_BOTTLENECK_LOG" \
    env "ORCA_CLI_COMMAND=$orca_cli" "FLEET_WATCH_CONFIG=$FLEET_WATCH_CONFIG" \
    "BRIEF_SCRIPT=$DOTFILES_DIR/script/self-regression-daily-brief.py" \
    bash -c "$inner"
}

weekly_update_precheck() {
  automation_wrap weekly-update "$WEEKLY_UPDATE_LOG" \
    env "DOTFILES=$DOTFILES_DIR" "WEEKLY_UPDATE_LOG=$WEEKLY_UPDATE_LOG" bash "$DOTFILES_DIR/script/automation-precheck-weekly-update.sh"
}

fleet_toolchain_precheck() {
  automation_wrap fleet-toolchain "$FLEET_TOOLCHAIN_LOG" \
    env "DOTFILES_DIR=$DOTFILES_DIR" "AGENT_STATE_DIR=$state_dir" \
    bash -c "rc=0; bash '$DOTFILES_DIR/script/fleet-pull.sh' || rc=\$?; bash '$DOTFILES_DIR/script/fleet-toolchain-check.sh' --apply || rc=\$?; exit \$rc"
}

staging_daily_precheck() {
  local env_args=(
    "DOTFILES=$DOTFILES_DIR"
    "AGENT_STATE_DIR=$state_dir"
    "FLEET_WATCH_CONFIG=$FLEET_WATCH_CONFIG"
    "STAGING_DAILY_LOG=$STAGING_DAILY_LOG"
  )
  [ -n "${FLEET_STAGING_REPOS:-}" ] && env_args+=("FLEET_STAGING_REPOS=$FLEET_STAGING_REPOS")
  automation_wrap daily-program-1900 "$STAGING_DAILY_LOG" \
    env "${env_args[@]}" \
    bash "$DOTFILES_DIR/script/automation-precheck-staging-daily.sh"
}

list_json() {
  "$orca_cli" automations list --json
}

automation_by_name() {
  local name=$1 json
  json=$(list_json)
  AUTOMATION_LOOKUP_JSON=$json AUTOMATION_LOOKUP_NAME=$name python3 - <<'PY'
import json, os, sys
data = json.loads(os.environ["AUTOMATION_LOOKUP_JSON"])
if not data.get("ok"):
    sys.exit(2)
for a in data.get("result", {}).get("automations", []):
    if a.get("name") == os.environ["AUTOMATION_LOOKUP_NAME"]:
        print(json.dumps(a))
        sys.exit(0)
sys.exit(1)
PY
}

run_orca() {
  if [ "$dry" = 1 ]; then
    printf '[dry-run]'; printf ' %q' "$@"
    printf '\n'
    return 0
  fi
  "$@"
}

run_orca_with_timezone() {
  if [ -n "$FLEET_AUTOMATIONS_TIMEZONE" ]; then
    run_orca "$@" --timezone "$FLEET_AUTOMATIONS_TIMEZONE"
  else
    run_orca "$@"
  fi
}

orca_json_sink=/dev/null

run_orca_json() {
  if [ "$dry" = 1 ]; then
    run_orca_with_timezone "$@"
    return 0
  fi
  local out rc=0
  out=$(run_orca_with_timezone "$@" --json) || rc=$?
  printf '%s\n' "$out" >"$orca_json_sink"
  [ "$rc" -eq 0 ] || echo "install-fleet-automations: orca $2 $3 failed: $out" >&2
  return "$rc"
}

# Orca matches path: selectors as strings, so a repo registered under a
# symlink is missed. Prefer the id of the repo whose real path is dotfiles.
dotfiles_repo_selector() {
  { "$orca_cli" repo list --json 2>/dev/null || true; } | WANT="$DOTFILES_DIR" python3 -c '
import json, os, sys
s = sys.stdin.read()
try:
    repos = json.loads(s[s.find("{"):s.rfind("}") + 1])["result"]["repos"]
except Exception:
    repos = []
for r in repos:
    if r.get("path") and os.path.realpath(r["path"]) == os.environ["WANT"]:
        print("id:" + r["id"])
        sys.exit(0)
print("path:" + os.environ["WANT"])
'
}

# enabled: 1, 0, keep (the owner's choice on an existing entry; a new entry starts disabled), or keep:1 (the same,
# but a new entry starts enabled).
ensure_automation() {
  local name=$1 trigger=$2 precheck=$3 timeout=$4 enabled=$5 tz=${6:-$FLEET_AUTOMATIONS_TIMEZONE}
  local existing id prompt
  prompt=$(manual_prompt "$name" "$precheck" "$timeout")
  case "$enabled" in keep) enabled=0 ;; keep:1) enabled=1 ;; esac
  if existing=$(automation_by_name "$name" 2>/dev/null); then
    id=$(AUTOMATION_ROW="$existing" python3 - <<'PY'
import json, os
print(json.loads(os.environ["AUTOMATION_ROW"])["id"])
PY
)
    case "$5" in keep*) enabled=$(AUTOMATION_ROW="$existing" python3 -c 'import json, os; print(1 if json.loads(os.environ["AUTOMATION_ROW"]).get("enabled") else 0)') ;; esac
    if AUTOMATION_ROW="$existing" AUTOMATION_WANT_TRIGGER="$trigger" AUTOMATION_WANT_PROMPT="$prompt" \
      AUTOMATION_WANT_PRECHECK="$precheck" AUTOMATION_WANT_TIMEOUT="$timeout" \
      AUTOMATION_WANT_ENABLED="$enabled" AUTOMATION_WANT_TIMEZONE="$tz" python3 - <<'PY'
import json, os
cur = json.loads(os.environ["AUTOMATION_ROW"])
want_enabled = os.environ["AUTOMATION_WANT_ENABLED"] == "1"
if cur.get("rrule") != os.environ["AUTOMATION_WANT_TRIGGER"]:
    raise SystemExit(1)
if (cur.get("prompt") or "") != os.environ["AUTOMATION_WANT_PROMPT"]:
    raise SystemExit(1)
pc = cur.get("precheck") or {}
if pc.get("command") != os.environ["AUTOMATION_WANT_PRECHECK"]:
    raise SystemExit(1)
if int(pc.get("timeoutSeconds") or 0) != int(os.environ["AUTOMATION_WANT_TIMEOUT"]):
    raise SystemExit(1)
if bool(cur.get("enabled")) != want_enabled:
    raise SystemExit(1)
want_tz = os.environ.get("AUTOMATION_WANT_TIMEZONE") or ""
if want_tz and (cur.get("timezone") or "") != want_tz:
    raise SystemExit(1)
PY
    then
      echo "install-fleet-automations: $name unchanged (${id})"
      return 0
    fi
    if [ "$enabled" = 1 ]; then
      FLEET_AUTOMATIONS_TIMEZONE="$tz" run_orca_json "$orca_cli" automations edit "$id" \
        --trigger "$trigger" \
        --prompt "$prompt" \
        --precheck "$precheck" \
        --precheck-timeout "$timeout" \
        --enabled
    else
      FLEET_AUTOMATIONS_TIMEZONE="$tz" run_orca_json "$orca_cli" automations edit "$id" \
        --trigger "$trigger" \
        --prompt "$prompt" \
        --precheck "$precheck" \
        --precheck-timeout "$timeout" \
        --disabled
    fi
    if [ "$dry" = 1 ]; then
      echo "install-fleet-automations: would update $name (${id})"
    else
      echo "install-fleet-automations: $name updated (${id})"
    fi
    return 0
  fi
  if [ "$enabled" = 1 ]; then
    FLEET_AUTOMATIONS_TIMEZONE="$tz" run_orca_json "$orca_cli" automations create \
      --name "$name" \
      --trigger "$trigger" \
      --prompt "$prompt" \
      --provider "$FLEET_AUTOMATIONS_PROVIDER" \
      --repo "$repo_selector" \
      --setup skip \
      --precheck "$precheck" \
      --precheck-timeout "$timeout" \
      --enabled
  else
    FLEET_AUTOMATIONS_TIMEZONE="$tz" run_orca_json "$orca_cli" automations create \
      --name "$name" \
      --trigger "$trigger" \
      --prompt "$prompt" \
      --provider "$FLEET_AUTOMATIONS_PROVIDER" \
      --repo "$repo_selector" \
      --setup skip \
      --precheck "$precheck" \
      --precheck-timeout "$timeout" \
      --disabled
  fi
  if [ "$dry" = 1 ]; then
    echo "install-fleet-automations: would create $name ($trigger${tz:+ $tz})"
  else
    echo "install-fleet-automations: $name created"
  fi
}

remove_by_name() {
  local name=$1 existing id
  if ! existing=$(automation_by_name "$name" 2>/dev/null); then
    echo "install-fleet-automations: $name not installed"
    return 0
  fi
  id=$(AUTOMATION_ROW="$existing" python3 - <<'PY'
import json, os
print(json.loads(os.environ["AUTOMATION_ROW"])["id"])
PY
)
  if [ "$dry" = 1 ]; then
    run_orca "$orca_cli" automations remove "$id"
    echo "install-fleet-automations: would remove $name (${id})"
  else
    run_orca "$orca_cli" automations remove "$id" --json >"$orca_json_sink"
    echo "install-fleet-automations: $name removed (${id})"
  fi
}

print_status() {
  local name state
  for name in $FLEET_AUTOMATION_NAMES; do
    if existing=$(automation_by_name "$name" 2>/dev/null); then
      state=$(AUTOMATION_ROW="$existing" python3 - <<'PY'
import json, os
print("enabled" if json.loads(os.environ["AUTOMATION_ROW"]).get("enabled") else "disabled")
PY
)
    else
      state=missing
    fi
    printf '%s: %s\n' "$name" "$state"
  done
}

case "$action" in
  status)
    print_status
    mac_health_launchagents
    linux_telemetry_timer || true
    mac_telemetry_agent || true
    ;;
  install)
    coord_want=$(coordinator_name) || exit 1
    enabled=0
    host_is_coordinator "$coord_want" && enabled=1
    repo_selector=$(dotfiles_repo_selector)
    # fleet-watch is the only fleet-watch scheduler (#1838). The coordinator creates it enabled and then keeps the
    # owner's choice; any other host keeps it disabled.
    fleet_watch_enabled=0
    [ "$enabled" = 1 ] && fleet_watch_enabled=keep:1
    ensure_automation fleet-watch '*/5 * * * *' "$(fleet_watch_precheck)" "$FLEET_WATCH_PRECHECK_TIMEOUT" "$fleet_watch_enabled"
    # Dropped 2026-11-23 (#1533): wrap-up runs twice a day (10:00 and 22:00, owner 2026-11-26). Drop the old 10 minute entry when a host still has it.
    automation_by_name wrap-up-scheduled >/dev/null 2>&1 && remove_by_name wrap-up-scheduled
    ensure_automation wrap-up-daily '0 10,22 * * *' "$(wrap_up_daily_precheck)" "$WRAP_UP_DAILY_PRECHECK_TIMEOUT" 1
    ensure_automation board-sweep '20 * * * *' "$(board_sweep_precheck)" "$BOARD_SWEEP_PRECHECK_TIMEOUT" "$enabled"
    # The owner turns sync-team-skills-drift and weekly-update on by hand; the installer creates them disabled and keeps the owner's choice after that.
    ensure_automation sync-team-skills-drift '0 6 * * *' "$(sync_drift_precheck)" "$SYNC_DRIFT_PRECHECK_TIMEOUT" keep
    # Before team-audit-daily, which reads the report (#2906). On macOS coordinator the OS-native LaunchAgents
    # (fast/medium/deep) replace Orca scheduling only when bootstrap succeeds so no coordinator loses its daily report (#3081).
    mac_health_rc=0
    if [ "$enabled" = 1 ] && [ "$(uname -s)" = Darwin ]; then
      mac_health_launchagents || mac_health_rc=$?
    fi
    fleet_health_daily_enabled=$enabled
    if [ "$enabled" = 1 ] && [ "$(uname -s)" = Darwin ] && [ "$mac_health_rc" -eq 0 ]; then
      fleet_health_daily_enabled=0
    fi
    ensure_automation fleet-health-daily '0 4,16 * * *' "$(fleet_health_daily_precheck)" "$FLEET_HEALTH_DAILY_PRECHECK_TIMEOUT" "$fleet_health_daily_enabled"
    # Owner decision 3 (2026-12-20, #2762): coordinator creates team-audit-daily and team-audit-weekly enabled
    # and keeps the owner's choice after that; any other host creates them disabled.
    team_audit_enabled=0
    [ "$enabled" = 1 ] && team_audit_enabled=keep:1
    ensure_automation team-audit-daily '30 6 * * *' "$(team_audit_daily_precheck)" "$TEAM_AUDIT_DAILY_PRECHECK_TIMEOUT" "$team_audit_enabled"
    ensure_automation team-audit-weekly '0 7 * * 1' "$(team_audit_weekly_precheck)" "$TEAM_AUDIT_WEEKLY_PRECHECK_TIMEOUT" "$team_audit_enabled"
    # Owner-approved 2026-12-30 (#3362, #3352): scan P0 bottlenecks every 2 hours on the coordinator.
    ensure_automation self-regression-bottleneck '0 */2 * * *' "$(self_regression_bottleneck_precheck)" "$SELF_REGRESSION_BOTTLENECK_PRECHECK_TIMEOUT" "$team_audit_enabled"
    ensure_automation weekly-update '0 8 * * 1' "$(weekly_update_precheck)" "$WEEKLY_UPDATE_PRECHECK_TIMEOUT" keep
    ensure_automation fleet-toolchain '0 5 * * *' "$(fleet_toolchain_precheck)" "$FLEET_TOOLCHAIN_PRECHECK_TIMEOUT" "$enabled"
    # Renamed from staging-daily-1900 (#834); drop the old entry when a host still has it.
    automation_by_name staging-daily-1900 >/dev/null 2>&1 && remove_by_name staging-daily-1900
    ensure_automation daily-program-1900 '0 19 * * *' "$(staging_daily_precheck)" "$STAGING_DAILY_PRECHECK_TIMEOUT" "$enabled" "$FLEET_STAGING_DAILY_TIMEZONE"
    if [ "$enabled" = 1 ] && [ "$(uname -s)" = Darwin ]; then
      [ "$mac_health_rc" -eq 0 ] || exit "$mac_health_rc"
    else
      mac_health_launchagents || exit $?
    fi
    linux_telemetry_timer || exit 1
    mac_telemetry_agent || exit 1
    ;;
  uninstall)
    for name in $FLEET_AUTOMATION_NAMES; do
      remove_by_name "$name"
    done
    if automation_by_name wrap-up-scheduled >/dev/null 2>&1; then remove_by_name wrap-up-scheduled; fi
    mac_health_launchagents
    linux_telemetry_timer || true
    mac_telemetry_agent || true
    ;;
esac
