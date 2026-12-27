# shellcheck shell=bash
# Orca daemon hygiene (#2430). The only code that reads processes and launchd jobs for Orca daemons,
# classifies them, prunes leftovers and stops old daemons. Defines functions only.
# fleet-toolchain-check.sh sends this file over ssh; toolchain-probe.sh and check-fleet-host.sh source it.
# Runs under bash 3.2, zsh after `emulate -L sh`, and `set -euo pipefail`.
#
# One rule: live items are kept, items a valid reading proves unused are reported and pruned, and when any
# reading fails, is missing or is incomplete the host is unknown: a named error, nothing deleted.
# A kill, bootout or rm counts only when a fresh reading shows the result.
#
# Report lines (a clean host prints nothing):
#   orca_probe_error <what failed>
#   orca_daemon_mismatch <pty host folder> <Orca Agents folder or none> <pty host pid>
#   orca_stale_launchd <label>
#   orca_stale_daemon_file <name>
#   orca_unused_terminal_host <folder>
#   orca_unused_orcad <folder>   (only orcad-<version> folders; other orcad-* folders are Orca data and are kept, prune says so)
#
# Test seams: FLEET_PROBE_OS, FLEET_PROBE_PS_CMD, FLEET_PROBE_LAUNCHCTL_CMD, FLEET_PROBE_KILL_CMD,
# FLEET_ORCA_SUPPORT_DIR, FLEET_ORCA_REMOTE_DIR, FLEET_ORCA_WAIT_SECS (daemon stop wait, default 15),
# FLEET_ORCA_CMD (orca binary for peer probe, default orca), FLEET_ORCA_APP_PATH (default /Applications/Orca.app),
# FLEET_ORCA_SERVER_RELEASES_DIR (default $HOME/.orca/server/releases),
# FLEET_ORCA_PEER_TIMEOUT (per-peer probe timeout seconds, default 5),
# FLEET_ORCA_EXPECTED_PEERS (optional space/comma-separated list of expected peer names or ids).

orca_support_dir() { printf '%s\n' "${FLEET_ORCA_SUPPORT_DIR:-$HOME/Library/Application Support/orca}"; }
orca_remote_dir() { printf '%s\n' "${FLEET_ORCA_REMOTE_DIR:-$HOME/.orca-remote}"; }

orca_unreadable_dir() { # <dir>: true when it exists but cannot be listed
  [ -d "$1" ] && { [ ! -r "$1" ] || [ ! -x "$1" ]; }
}

orca_read_ps() { # sets ORCA_PS, or ORCA_ERR and returns 1
  local cmd=${FLEET_PROBE_PS_CMD:-ps}
  command -v "$cmd" >/dev/null 2>&1 || { ORCA_ERR="ps not found ($cmd)"; return 1; }
  ORCA_PS=$("$cmd" -A -ww -o pid=,ppid=,args=) || { ORCA_ERR="ps failed"; return 1; }
  [ -n "$ORCA_PS" ] || { ORCA_ERR="ps printed nothing"; return 1; }
  printf '%s\n' "$ORCA_PS" | awk '$1 == "1" && $2 ~ /^[0-9]+$/ { found = 1 } END { exit !found }' ||
    { ORCA_ERR="ps output has no PID 1 row, so it is not a full process list"; return 1; }
}

orca_read_launchctl() { # sets ORCA_LC, or ORCA_ERR and returns 1
  local cmd=${FLEET_PROBE_LAUNCHCTL_CMD:-launchctl}
  command -v "$cmd" >/dev/null 2>&1 || { ORCA_ERR="launchctl not found ($cmd)"; return 1; }
  ORCA_LC=$("$cmd" list) || { ORCA_ERR="launchctl list failed"; return 1; }
  [ -n "$ORCA_LC" ] || { ORCA_ERR="launchctl list printed nothing"; return 1; }
}

orca_read_releases() { # Linux: sets ORCA_ACTIVE and ORCA_PREVIOUS from orcad-active.json
  local f
  f="$(orca_remote_dir)/orcad-active.json"
  command -v jq >/dev/null 2>&1 || { ORCA_ERR="jq not found, cannot read orcad-active.json"; return 1; }
  [ -r "$f" ] || { ORCA_ERR="orcad-active.json is missing or unreadable ($f)"; return 1; }
  ORCA_ACTIVE=$(jq -er '.active | strings | select(length > 0)' "$f") ||
    { ORCA_ERR="orcad-active.json is broken or names no active release ($f)"; return 1; }
  ORCA_PREVIOUS=$(jq -r '.previous // empty' "$f") || { ORCA_ERR="orcad-active.json is broken ($f)"; return 1; }
}

orca_has_releases() {
  local d
  for d in "$(orca_remote_dir)"/orcad-*; do
    [ -d "$d" ] && return 0
  done
  return 1
}

# One reading of the host. Sets ORCA_OS (Darwin, Linux, or none when there is nothing to check),
# ORCA_PS, ORCA_LC, ORCA_ACTIVE and ORCA_PREVIOUS. On failure sets ORCA_ERR and returns 1.
orca_snapshot() {
  ORCA_PS='' ORCA_LC='' ORCA_ACTIVE='' ORCA_PREVIOUS='' ORCA_ERR=''
  ORCA_OS=${FLEET_PROBE_OS:-}
  [ -n "$ORCA_OS" ] || ORCA_OS=$(uname -s) || { ORCA_ERR="uname failed"; return 1; }
  case "$ORCA_OS" in
    Darwin)
      orca_read_ps && orca_read_launchctl
      ;;
    Linux)
      if orca_unreadable_dir "$(orca_remote_dir)"; then ORCA_ERR="cannot list $(orca_remote_dir)"; return 1; fi
      if ! orca_has_releases; then ORCA_OS=none; return 0; fi
      orca_read_ps && orca_read_releases
      ;;
    *) ORCA_OS=none ;;
  esac
}

# "agent <pid> <folder>" for each live Orca Agents daemon and "host <pid> <folder>" for each live pty host
# in the snapshot. The command must start with the daemon-host path, compared as fixed text.
orca_daemons() {
  printf '%s\n' "$ORCA_PS" | ORCA_PREFIX="$(orca_support_dir)/daemon-host/macos/terminal-host-" awk '
    function marker(s, m,    i) { # position of m in s when followed by a space or the end, else 0
      i = index(s, m)
      if (i && (substr(s, i + length(m), 1) == " " || length(s) == i + length(m) - 1)) return i
      return 0
    }
    BEGIN { prefix = ENVIRON["ORCA_PREFIX"] }
    $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {
      cmd = $0
      sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]+/, "", cmd)
      if (index(cmd, prefix) != 1) next
      rest = substr(cmd, length(prefix) + 1)
      slash = index(rest, "/")
      if (!slash) next
      folder = "terminal-host-" substr(rest, 1, slash - 1)
      a = marker(rest, "/Contents/MacOS/Orca Agents")
      h = marker(rest, "/bin/orca-terminal-host")
      if (a && (!h || a < h)) print "agent", $1, folder
      else if (h) print "host", $1, folder
    }'
}

orca_daemon_pids() { orca_daemons | awk '{ print $2 }' | tr '\n' ' ' | sed 's/ *$//'; }
orca_has_agents() { [ -n "$(orca_daemons | awk '$1 == "agent"')" ]; }

# Daemon versions in use. Three readings, any one is enough:
#   launchd jobs with a PID, label com.stablyai.orca.terminal.<hash>.v<N>, optionally with a suffix (Orca 1.4.309 adds .primary-ho);
#   daemon/daemon-v<N>.pid whose "pid" is a live daemon (Orca 1.4.309 no longer puts daemon-v<N>.sock in the command);
#   daemon-v<N>.sock in a live daemon's command (older Orca).
orca_live_versions() {
  local pids f pid n
  pids=$(orca_daemon_pids)
  {
    printf '%s\n' "$ORCA_LC" |
      awk '$1 ~ /^[0-9]+$/ && $3 ~ /^com\.stablyai\.orca\.terminal\..*\.v[0-9]+(\..*)?$/ { n = $3; sub(/.*\.v/, "", n); sub(/[^0-9].*/, "", n); print n }'
    for f in "$(orca_support_dir)/daemon"/daemon-v[0-9]*.pid; do
      [ -f "$f" ] || continue
      pid=$(sed -n 's/.*"pid":\([0-9][0-9]*\).*/\1/p' "$f")
      [ -n "$pid" ] || continue
      case " $pids " in *" $pid "*) ;; *) continue ;; esac
      n=${f##*/daemon-v}
      printf '%s\n' "${n%%.*}"
    done
    printf '%s\n' "$ORCA_PS" | ORCA_PIDS="$pids" awk '
      BEGIN { n = split(ENVIRON["ORCA_PIDS"], a, " "); for (i = 1; i <= n; i++) daemon[a[i]] = 1 }
      ($1 in daemon) {
        s = $0
        while (match(s, /daemon-v[0-9]+\.sock/)) {
          print substr(s, RSTART + 8, RLENGTH - 13)
          s = substr(s, RSTART + RLENGTH)
        }
      }'
  } | sort -u | tr '\n' ' '
}

orca_name_in_use() { # <name>: true when any process row mentions it, as fixed text
  case "$ORCA_PS" in *"$1"*) return 0 ;; *) return 1 ;; esac
}

orca_classify_mac() {
  local support daemons kind pid folder agents agent_folder live label dir f name n old out=''
  support=$(orca_support_dir)
  daemons=$(orca_daemons)
  agents=$(printf '%s\n' "$daemons" | awk '$1 == "agent" { print $3 }')
  while read -r kind pid folder; do
    [ "$kind" = host ] || continue
    printf '%s\n' "$agents" | grep -Fx -- "$folder" >/dev/null && continue
    agent_folder=$(printf '%s\n' "$agents" | sed -n 1p)
    out="${out}orca_daemon_mismatch $folder ${agent_folder:-none} $pid
"
  done <<EOF
$daemons
EOF
  # Nothing is stale without a live Orca Agents daemon to compare with
  if [ -z "$agents" ]; then
    printf '%s' "$out"
    return 0
  fi
  for dir in "$support" "$support/daemon" "$support/daemon-host/macos"; do
    if orca_unreadable_dir "$dir"; then echo "orca_probe_error cannot list $dir"; return 1; fi
  done
  live=" $(orca_live_versions) "
  while read -r pid n label; do
    [ "$pid" = - ] || continue
    printf '%s\n' "$label" | grep -E '^com\.stablyai\.orca\.terminal\.[A-Za-z0-9._-]+\.v[0-9]+$' >/dev/null || continue
    n=${label##*.v}
    case "$live" in *" $n "*) continue ;; esac
    out="${out}orca_stale_launchd $label
"
  done <<EOF
$ORCA_LC
EOF
  for f in "$support/daemon"/daemon-v*; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    [ -d "$f" ] && continue
    name=${f##*/}
    n=$(printf '%s\n' "$name" | sed -n 's/^daemon-v\([0-9][0-9]*\)\..*/\1/p')
    [ -n "$n" ] || continue
    case "$live" in *" $n "*) continue ;; esac
    out="${out}orca_stale_daemon_file $name
"
  done
  # With no known live version every version would look stale, so the reading is incomplete
  case "$live$out" in
    "  "*orca_stale_launchd* | "  "*orca_stale_daemon_file*)
      echo "orca_probe_error no live daemon version found in launchd or the daemon commands"
      return 1
      ;;
  esac
  for dir in "$support/daemon-host/macos"/terminal-host-*; do
    [ -d "$dir" ] && [ ! -L "$dir" ] || continue
    name=${dir##*/}
    orca_name_in_use "$name" && continue
    # Orca may be writing a new version, so a folder changed in the last hour stays
    old=$(find "$dir" -maxdepth 0 -mmin +60) || { echo "orca_probe_error cannot read the age of $dir"; return 1; }
    [ -n "$old" ] || continue
    out="${out}orca_unused_terminal_host $name
"
  done
  printf '%s' "$out"
}

orca_orcad_is_release() { # <orcad-name>: a release folder is named orcad-<version>, which starts with a digit
  case "$1" in orcad-[0-9]*) return 0 ;; *) return 1 ;; esac
}

orca_classify_linux() {
  local dir name
  for dir in "$(orca_remote_dir)"/orcad-*; do
    [ -d "$dir" ] && [ ! -L "$dir" ] || continue
    name=${dir##*/}
    orca_orcad_is_release "$name" || continue # Orca's own data folders (rollback snapshots) are not releases
    [ "$name" = "orcad-$ORCA_ACTIVE" ] && continue
    [ -n "$ORCA_PREVIOUS" ] && [ "$name" = "orcad-$ORCA_PREVIOUS" ] && continue
    orca_name_in_use "$name" && continue
    echo "orca_unused_orcad $name"
  done
}

orca_classify() { # report lines for the current snapshot; returns 1 after an orca_probe_error line
  case "$ORCA_OS" in
    Darwin) orca_classify_mac ;;
    Linux) orca_classify_linux ;;
  esac
}

orca_report() {
  orca_snapshot || { echo "orca_probe_error $ORCA_ERR"; return 1; }
  orca_classify
}

orca_mismatch_help() { # <pty host pid>
  printf '%s\n' "Quitting and reopening Orca does not clear it. When no agent or terminal is in use: quit Orca, run kill $1, then reopen Orca."
}

orca_label_listed() { # <label>: 0 listed, 1 gone, 2 launchctl cannot be read
  orca_read_launchctl || return 2
  printf '%s\n' "$ORCA_LC" | ORCA_LABEL="$1" awk '$3 == ENVIRON["ORCA_LABEL"] { found = 1 } END { exit !found }'
}

orca_remove_job() { # <label>: true only when a fresh launchctl list no longer shows it
  local cmd=${FLEET_PROBE_LAUNCHCTL_CMD:-launchctl} uid rc=0
  uid=$(id -u) || return 1
  "$cmd" bootout "gui/$uid/$1" </dev/null >/dev/null 2>&1 || rc=$? # the fresh list below decides
  orca_label_listed "$1" && rc=0 || rc=$?
  if [ "$rc" = 0 ]; then
    "$cmd" remove "$1" </dev/null >/dev/null 2>&1 || rc=$?
    orca_label_listed "$1" && rc=0 || rc=$?
  fi
  [ "$rc" = 1 ]
}

orca_remove_path() { # <path>: true only when it is gone; a symlink is removed, never followed
  if [ -L "$1" ] || [ ! -d "$1" ]; then
    rm -f -- "$1" || return 1
  else
    rm -rf -- "$1" || return 1
  fi
  [ ! -e "$1" ] && [ ! -L "$1" ]
}

# Deletes exactly what the report names and stops at the first failure. Prints "__orca_prune__ <text>"
# for each result and "__apply_failed__ <text>" for a failure, the markers fleet-toolchain-check.sh reads.
orca_prune() {
  local lines kind item what ok dir
  if ! orca_snapshot; then
    echo "__apply_failed__ orca prune: nothing deleted, orca_probe_error $ORCA_ERR"
    return 1
  fi
  if ! lines=$(orca_classify); then
    echo "__apply_failed__ orca prune: nothing deleted, $lines"
    return 1
  fi
  if [ "$ORCA_OS" = Darwin ] && ! orca_has_agents; then
    echo "__orca_prune__ prune skipped, no live Orca Agents daemon to compare with"
    return 0
  fi
  if [ "$ORCA_OS" = Linux ]; then
    for dir in "$(orca_remote_dir)"/orcad-*; do
      [ -d "$dir" ] && [ ! -L "$dir" ] || continue
      orca_orcad_is_release "${dir##*/}" ||
        echo "__orca_prune__ kept folder ${dir##*/}, it is not an Orca release (Orca's own rollback data)"
    done
  fi
  while read -r kind item <&3; do
    ok=0
    case "$kind" in
      orca_stale_launchd) what="launchd job $item"; orca_remove_job "$item" || ok=1 ;;
      orca_stale_daemon_file) what="daemon file $item"; orca_remove_path "$(orca_support_dir)/daemon/$item" || ok=1 ;;
      orca_unused_terminal_host) what="folder $item"; orca_remove_path "$(orca_support_dir)/daemon-host/macos/$item" || ok=1 ;;
      orca_unused_orcad) what="folder $item"; orca_remove_path "$(orca_remote_dir)/$item" || ok=1 ;;
      *) continue ;;
    esac
    if [ "$ok" != 0 ]; then
      echo "__apply_failed__ orca prune: could not remove $what, stopped pruning this host"
      return 1
    fi
    echo "__orca_prune__ pruned $what"
  done 3<<EOF
$lines
EOF
}

# macOS: the commands running in Orca terminals, space separated. Everything under a pty host counts
# except login and the first bare shell of each terminal.
orca_busy_commands() {
  local hosts
  hosts=$(orca_daemons | awk '$1 == "host" { print $2 }' | tr '\n' ' ')
  printf '%s\n' "$ORCA_PS" | ORCA_HOSTS="$hosts" awk '
    function name(p,    w, n, parts) {
      split(args[p], w, " ")
      sub(/^-/, "", w[1])
      n = split(w[1], parts, "/")
      return parts[n]
    }
    function bare_shell(p,    w, n, i) {
      if (name(p) !~ /^(sh|bash|zsh|fish|dash|ksh|csh|tcsh)$/) return 0
      n = split(args[p], w, " ")
      for (i = 2; i <= n; i++) if (w[i] !~ /^(-l|-i|-il|-li|--login)$/) return 0
      return 1
    }
    BEGIN { n = split(ENVIRON["ORCA_HOSTS"], a, " "); for (i = 1; i <= n; i++) host[a[i]] = 1 }
    $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {
      parent[$1] = $2
      cmd = $0
      sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]+/, "", cmd)
      args[$1] = cmd
    }
    function above(p) { return (p in parent) ? parent[p] : "" } # never adds a key while END walks the array
    END {
      for (p in parent) {
        q = parent[p]
        under = 0
        for (depth = 0; depth < 100 && q != "" && q + 0 > 1; depth++) {
          if (q in host) { under = 1; break }
          q = above(q)
        }
        if (!under) continue
        up = parent[p]
        if (up in host) { if (name(p) == "login" || bare_shell(p)) continue }
        else if ((above(up) in host) && name(up) == "login" && bare_shell(p)) continue
        print name(p)
      }
    }' | sort -u | tr '\n' ' ' | sed 's/ *$//'
}

# macOS: true when no Orca terminal is running anything. Otherwise prints why.
orca_terminals_idle() {
  local busy
  orca_snapshot || { echo "cannot read Orca processes: $ORCA_ERR"; return 1; }
  busy=$(orca_busy_commands)
  [ -z "$busy" ] || { echo "live terminals: $busy"; return 1; }
}

orca_app_pids() { # <Orca.app>: PIDs in the snapshot whose command starts inside the app
  printf '%s\n' "$ORCA_PS" | ORCA_PREFIX="$1/Contents/MacOS/" awk '
    $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {
      cmd = $0
      sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]+/, "", cmd)
      if (index(cmd, ENVIRON["ORCA_PREFIX"]) == 1) print $1
    }' | tr '\n' ' ' | sed 's/ *$//'
}

orca_wait_app_gone() { # <Orca.app> <seconds>: true when a fresh reading shows no app process. Otherwise prints why.
  local n=0 pids
  while :; do
    orca_snapshot || { echo "cannot read Orca processes after quitting Orca: $ORCA_ERR"; return 1; }
    pids=$(orca_app_pids "$1")
    [ -n "$pids" ] || return 0
    [ "$n" -lt "$2" ] || break
    sleep 1
    n=$((n + 1))
  done
  echo "Orca is still running after $2 seconds, PIDs: $pids"
  return 1
}

# macOS: SIGTERM every Orca Agents and orca-terminal-host daemon, never SIGKILL. True only when a fresh
# reading shows none, old PID or new. Otherwise prints the survivors or the failed reading.
orca_stop_daemons() {
  local pids pid n=0 limit=${FLEET_ORCA_WAIT_SECS:-15}
  orca_snapshot || { echo "cannot read Orca daemons: $ORCA_ERR"; return 1; }
  pids=$(orca_daemon_pids)
  for pid in $(printf '%s' "$pids" | tr ' ' '\n'); do
    "${FLEET_PROBE_KILL_CMD:-kill}" -TERM "$pid" || echo "could not signal $pid" >&2 # the reading below decides
  done
  while [ -n "$pids" ] && [ "$n" -lt "$limit" ]; do
    sleep 1
    n=$((n + 1))
    orca_snapshot || break
    pids=$(orca_daemon_pids)
  done
  orca_snapshot || { echo "cannot read Orca daemons after stopping them: $ORCA_ERR"; return 1; }
  pids=$(orca_daemon_pids)
  [ -z "$pids" ] || { echo "Orca daemons still alive, PIDs: $pids"; return 1; }
}

orca_server_releases_dir() { printf '%s\n' "${FLEET_ORCA_SERVER_RELEASES_DIR:-$HOME/.orca/server/releases}"; }

orca_has_server_releases() {
  local dir d
  dir=$(orca_server_releases_dir)
  for d in "$dir"/*; do
    [ -d "$d" ] && return 0
  done
  return 1
}

# Liveness report for Orca.app / daemon processes. Separate from orca_report so daemon hygiene callers keep
# treating a quiet host with no daemon as clean.
# Output lines:
#   orca_app_alive
#   orca_app_dead <reason>
#   orca_app_skip <reason>
#   orca_probe_error <reason>
orca_liveness_report() {
  local os app_path server_dir found
  ORCA_PS='' ORCA_ERR=''
  os=${FLEET_PROBE_OS:-}
  [ -n "$os" ] || os=$(uname -s) || { echo "orca_probe_error uname failed"; return 1; }
  case "$os" in
    Darwin)
      orca_read_ps || { echo "orca_probe_error $ORCA_ERR"; return 1; }
      app_path=${FLEET_ORCA_APP_PATH:-/Applications/Orca.app}
      found=$(printf '%s\n' "$ORCA_PS" | ORCA_APP_BIN="$app_path/Contents/MacOS/Orca" awk '
        function has_bin(cmd, bin,    n) {
          n = length(bin)
          if (index(cmd, bin) != 1) return 0
          return length(cmd) == n || substr(cmd, n + 1, 1) ~ /[ \t]/
        }
        $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {
          cmd = $0
          sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]+/, "", cmd)
          if (has_bin(cmd, ENVIRON["ORCA_APP_BIN"]) || cmd ~ /\/Orca\.app\/Contents\/MacOS\/Orca([ \t]|$)/) print $1
        }' | tr '\n' ' ' | sed 's/ *$//')
      if [ -n "$found" ]; then
        echo "orca_app_alive"
        return 0
      fi
      echo "orca_app_dead no live Orca.app process"
      return 1
      ;;
    Linux)
      server_dir=$(orca_server_releases_dir)
      if orca_unreadable_dir "$(orca_remote_dir)"; then
        echo "orca_probe_error cannot list $(orca_remote_dir)"
        return 1
      fi
      if orca_unreadable_dir "$server_dir"; then
        echo "orca_probe_error cannot list $server_dir"
        return 1
      fi
      if ! orca_has_releases && ! orca_has_server_releases; then
        echo "orca_app_skip linux host has no Orca releases"
        return 0
      fi
      orca_read_ps || { echo "orca_probe_error $ORCA_ERR"; return 1; }
      found=$(printf '%s\n' "$ORCA_PS" | awk '
        $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {
          cmd = $0
          sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]+/, "", cmd)
          if (cmd ~ /^(awk|grep|sed|sh|bash|zsh)([ \t]|$)/) next
          if (cmd ~ /\/orcad-[0-9]/ || cmd ~ /\/orca-terminal-host([ \t]|$)/ || cmd ~ /\/\.orca\/server\/releases\//) print $1
        }' | tr '\n' ' ' | sed 's/ *$//')
      if [ -n "$found" ]; then
        echo "orca_app_alive"
        return 0
      fi
      echo "orca_app_dead no live orcad process"
      return 1
      ;;
    *)
      echo "orca_app_skip unsupported os"
      return 0
      ;;
  esac
}

# Paired peer connectivity report from `orca environment list --json` and per-peer
# `orca terminal list --environment <peer> --json` reachability checks.
# Never prints raw stderr, pairing codes, tokens, or URLs.
# Output lines:
#   orca_peers_ok <count>
#   orca_peer_disconnected <safe-name> <reason>
#   orca_peers_error <reason>
orca_peers_report() {
  local cmd=${FLEET_ORCA_CMD:-orca}
  command -v "$cmd" >/dev/null 2>&1 || { echo "orca_peers_error orca_missing"; return 1; }
  command -v python3 >/dev/null 2>&1 || { echo "orca_peers_error python3_missing"; return 1; }
  FLEET_ORCA_CMD="$cmd" python3 - <<'PY'
import concurrent.futures, json, os, re, subprocess, sys

OK_STATES = {"connected", "online", "ready", "ok", "healthy", "active", "paired", "live"}
BOOL_KEYS = ("connected", "online", "reachable", "alive")
STATE_KEYS = ("status", "state", "connectionState", "connectionStatus")

cmd = os.environ.get("FLEET_ORCA_CMD") or "orca"
try:
    peer_timeout = float(os.environ.get("FLEET_ORCA_PEER_TIMEOUT") or "5")
    if peer_timeout <= 0:
        peer_timeout = 5.0
except ValueError:
    peer_timeout = 5.0
env_timeout = max(peer_timeout, 10.0)
expected_raw = os.environ.get("FLEET_ORCA_EXPECTED_PEERS") or ""
expected_peers = [p.strip() for p in re.split(r"[\s,]+", expected_raw) if p.strip()]

def safe_name(raw):
    text = re.sub(r"[^A-Za-z0-9._-]+", "_", str(raw or "")).strip("_")
    return text[:48] or "peer"

def safe_state(raw):
    text = re.sub(r"[^a-z0-9_-]+", "_", str(raw or "").strip().lower()).strip("_")
    return text[:32] or "unknown"

try:
    env_proc = subprocess.run(
        [cmd, "environment", "list", "--json"],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        errors="replace",
        timeout=env_timeout,
    )
except subprocess.TimeoutExpired:
    print("orca_peers_error environment_list_timeout")
    sys.exit(1)
except OSError:
    print("orca_peers_error environment_list_exec_error")
    sys.exit(1)

if env_proc.returncode != 0:
    print(f"orca_peers_error environment_list_exit_{env_proc.returncode}")
    sys.exit(1)

raw = (env_proc.stdout or "").strip()
if not raw:
    print("orca_peers_error empty_output")
    sys.exit(1)
try:
    doc = json.loads(raw)
except ValueError:
    print("orca_peers_error invalid_json")
    sys.exit(1)
if not isinstance(doc, dict) or doc.get("ok") is False:
    print("orca_peers_error response_not_ok")
    sys.exit(1)
result = doc.get("result")
if not isinstance(result, dict):
    print("orca_peers_error missing_result")
    sys.exit(1)
envs = result.get("environments")
if not isinstance(envs, list):
    print("orca_peers_error missing_environments")
    sys.exit(1)

def probe_peer(selector, name):
    if not selector or selector.startswith("-"):
        return (name, "invalid_selector")
    try:
        proc = subprocess.run(
            [cmd, "terminal", "list", "--environment", selector, "--json"],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            errors="replace",
            timeout=peer_timeout,
        )
    except subprocess.TimeoutExpired:
        return (name, "terminal_list_timeout")
    except OSError:
        return (name, "terminal_list_exec_error")
    if proc.returncode != 0:
        return (name, f"terminal_list_exit_{proc.returncode}")
    out = (proc.stdout or "").strip()
    if not out:
        return (name, "terminal_list_empty")
    try:
        pdoc = json.loads(out)
    except ValueError:
        return (name, "terminal_list_invalid_json")
    if not isinstance(pdoc, dict) or pdoc.get("ok") is not True:
        return (name, "terminal_list_not_ok")
    return None

bad = []
seen = set()
to_probe = []
for entry in envs:
    if not isinstance(entry, dict):
        bad.append(("peer", "invalid_entry"))
        continue
    raw_name = entry.get("name")
    raw_id = entry.get("id")
    if isinstance(raw_name, str) and raw_name.strip():
        seen.add(raw_name.strip().lower())
    if isinstance(raw_id, str) and raw_id.strip():
        seen.add(raw_id.strip().lower())
    selector = (raw_name if isinstance(raw_name, str) and raw_name.strip() else raw_id if isinstance(raw_id, str) and raw_id.strip() else "")
    name = safe_name(selector or "peer")
    reason = None
    for key in BOOL_KEYS:
        if key in entry and entry[key] is False:
            reason = f"{key}_false"
            break
    if reason is None:
        for key in STATE_KEYS:
            val = entry.get(key)
            if isinstance(val, str) and val.strip():
                low = safe_state(val)
                if low not in OK_STATES:
                    reason = f"{key}_{low}"
                    break
    if reason is not None:
        bad.append((name, reason))
    else:
        to_probe.append((selector.strip(), name))

for expected in expected_peers:
    if expected.lower() not in seen:
        bad.append((safe_name(expected), "missing_from_environment_list"))

if to_probe:
    with concurrent.futures.ThreadPoolExecutor(max_workers=min(len(to_probe), 8)) as pool:
        for failure in pool.map(lambda item: probe_peer(item[0], item[1]), to_probe):
            if failure is not None:
                bad.append(failure)

if bad:
    for name, reason in bad:
        print(f"orca_peer_disconnected {name} {reason}")
    if result.get("truncated") is True:
        print("orca_peers_error truncated")
    sys.exit(1)
if result.get("truncated") is True:
    print("orca_peers_error truncated")
    sys.exit(1)
print(f"orca_peers_ok {len(envs)}")
PY
}
