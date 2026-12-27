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
# FLEET_PROBE_ORCA_CMD, FLEET_ORCA_PEER_TIMEOUT (default 8),
# FLEET_ORCA_SUPPORT_DIR, FLEET_ORCA_REMOTE_DIR, FLEET_ORCA_WAIT_SECS (daemon stop wait, default 15).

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

# Read-only Orca app and paired peer liveness probe.
# Emits sanitized "<key> <value>" lines (never endpoint URLs, tokens, or pairing codes):
#   orca_cli alive|dead|missing
#   orca_app alive | orca_app dead <reason>
#   orca_peers_count <N>
#   orca_peers_error <reason>
#   orca_peer connected <name> | orca_peer disconnected <name> <reason>
orca_liveness_report() {
  local cmd=${FLEET_PROBE_ORCA_CMD:-orca} timeout_s=${FLEET_ORCA_PEER_TIMEOUT:-8}
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "orca_cli missing"
    return 0
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    echo "orca_cli alive"
    echo "orca_app dead python3_missing"
    return 0
  fi
  ORCA_LIVENESS_CMD="$cmd" ORCA_LIVENESS_TIMEOUT="$timeout_s" python3 - <<'PY'
import json, os, re, subprocess

CMD = os.environ["ORCA_LIVENESS_CMD"]
try:
    TIMEOUT = max(1, int(os.environ.get("ORCA_LIVENESS_TIMEOUT", "8")))
except ValueError:
    TIMEOUT = 8
SAFE_NAME_RE = re.compile(r"[^A-Za-z0-9._-]+")
BAD_STATES = {"disconnected", "offline", "unreachable", "error", "failed", "down", "closed", "stopped", "dead"}


def safe_token(raw, fallback="unknown"):
    cleaned = SAFE_NAME_RE.sub("_", str(raw or "").strip()).strip("_")
    return cleaned[:64] or fallback


def run_orca(args, timeout=TIMEOUT):
    try:
        proc = subprocess.run(
            [CMD, *args],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            errors="replace",
            timeout=timeout,
        )
        return proc.returncode, proc.stdout or ""
    except subprocess.TimeoutExpired:
        return 142, ""
    except OSError:
        return 127, ""


def parse_json(text):
    stripped = (text or "").strip()
    if not stripped:
        return None
    try:
        doc = json.loads(stripped)
        return doc if isinstance(doc, dict) else None
    except ValueError:
        return None


def is_headless(runtime):
    rus = runtime.get("remoteUpdateSupport")
    mode = str((rus or {}).get("installMode") or "").lower() if isinstance(rus, dict) else ""
    return "headless" in mode


def status_problem(doc):
    if doc is None:
        return "status_unreadable"
    if doc.get("ok") is not True:
        return "status_not_ok"
    result = doc.get("result")
    if not isinstance(result, dict):
        return "status_invalid"
    app = result.get("app") if isinstance(result.get("app"), dict) else {}
    runtime = result.get("runtime") if isinstance(result.get("runtime"), dict) else {}
    if runtime.get("reachable") is False:
        return "runtime_unreachable"
    conn = runtime.get("connectionState")
    if isinstance(conn, str) and conn.strip() and conn.strip().lower() != "connected":
        return f"runtime_{safe_token(conn.lower())}"
    state = runtime.get("state")
    if isinstance(state, str) and state.strip().lower() in BAD_STATES:
        return f"runtime_{safe_token(state.lower())}"
    # Desktop hosts require app.running is True; headless `orca serve` reports app.running=false while ready and connected.
    if app.get("running") is not True:
        headless_ok = (
            is_headless(runtime)
            and runtime.get("reachable") is True
            and isinstance(conn, str)
            and conn.strip().lower() == "connected"
            and isinstance(state, str)
            and state.strip().lower() == "ready"
        )
        if not headless_ok:
            return "app_not_running"
    return None


def peer_entry_problem(entry):
    for key in ("connected", "online", "reachable"):
        if entry.get(key) is False:
            return f"{key}_false"
    for key in ("connectionState", "status", "state"):
        val = entry.get(key)
        if isinstance(val, str) and val.strip().lower() in BAD_STATES:
            return safe_token(val.lower())
    return None


def main():
    rc_ver, _ = run_orca(["--version"], timeout=10)
    if rc_ver != 0:
        print("orca_cli dead")
        print("orca_app dead cli_failed")
        return
    print("orca_cli alive")

    rc_st, out_st = run_orca(["status", "--json"], timeout=min(TIMEOUT, 10))
    if rc_st == 142:
        print("orca_app dead status_timeout")
    elif rc_st != 0:
        print("orca_app dead status_failed")
    else:
        problem = status_problem(parse_json(out_st))
        if problem:
            print(f"orca_app dead {problem}")
        else:
            print("orca_app alive")

    rc_env, out_env = run_orca(["environment", "list", "--json"], timeout=min(TIMEOUT, 10))
    if rc_env == 142:
        print("orca_peers_error environment_list_timeout")
        return
    if rc_env != 0:
        print("orca_peers_error environment_list_failed")
        return
    env_doc = parse_json(out_env)
    if env_doc is None or env_doc.get("ok") is not True:
        print("orca_peers_error environment_list_invalid")
        return
    result = env_doc.get("result")
    envs = result.get("environments") if isinstance(result, dict) else None
    if not isinstance(envs, list):
        print("orca_peers_error environment_list_invalid")
        return
    print(f"orca_peers_count {len(envs)}")
    for entry in envs:
        if not isinstance(entry, dict):
            continue
        name = safe_token(entry.get("name") or entry.get("id"))
        eid = entry.get("id") or entry.get("name")
        entry_prob = peer_entry_problem(entry)
        if entry_prob:
            print(f"orca_peer disconnected {name} {entry_prob}")
            continue
        if not isinstance(eid, str) or not eid.strip() or eid.strip().startswith("-"):
            print(f"orca_peer disconnected {name} missing_id")
            continue
        rc_p, out_p = run_orca(["status", "--environment", eid.strip(), "--json"], timeout=TIMEOUT)
        if rc_p == 142:
            print(f"orca_peer disconnected {name} timeout")
            continue
        if rc_p != 0:
            print(f"orca_peer disconnected {name} unreachable")
            continue
        prob = status_problem(parse_json(out_p))
        if prob:
            print(f"orca_peer disconnected {name} {prob}")
        else:
            print(f"orca_peer connected {name}")


main()
PY
}
