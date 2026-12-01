#!/usr/bin/env bash
# Run the worker starts fleet-watch hands off (#2243, owner decision 2026-12-01 on #2243).
# Orca refuses starts from the fleet-watch automation (consumer_fenced, #1170), so fleet-watch appends each handoff's
# ready command to a queue file beside its state file. This runner, started by elon-startup.sh from the coordinator
# terminal, runs them. It never runs a fleet-watch pass and touches no fleet-watch file except the queue.
#
# Usage: handoff-runner.sh --start | --status | --once | --loop
#   --start   start the loop in the background unless one runs; print its state. Safe to run twice.
#   --status  print "handoff-runner: running pid N" or "handoff-runner: not running"; exit 0 or 1.
#   --once    claim the queue and run it once, in the foreground.
#   --loop    the loop itself (what --start runs): one queue run every HANDOFF_RUNNER_INTERVAL seconds (default 30).
# Queue: HANDOFF_QUEUE_FILE, else handoff-queue.jsonl beside FLEET_WATCH_STATE
# (default ~/.local/state/agent-team/fleet-watch.state.json). One JSON line per entry: key, kind, repo, number, command.
# The runner claims the file by renaming it, keeps the last line per key (a new head replaces the older command),
# runs each command with FLEET_WATCH=1 (the same gates as a fleet-watch start), then removes the claimed file.
# A start worker-startup.sh refuses because the PR or issue already has a live worker of the same role class
# (refuse_live_duplicate, exit 2) is logged as "duplicate" and dropped. A usage or host cap refusal (exit 3 or 4) is
# logged as "deferred" and dropped: fleet-watch keeps the handoff open (#2242) and queues it again every 5 minutes while it
# stays open (HANDOFF_REQUEUE_SECONDS), so a deferred or failed start is retried.
# Log: HANDOFF_RUNNER_LOG (default ~/.orca/logs/handoff-runner.log), one line per entry with its exit code.
# One runner at a time: a pid file beside the queue holds "<pid> <terminal handle>". A pid file whose process is gone, or is
# not a runner, is replaced. worker-startup.sh takes --from from ORCA_TERMINAL_HANDLE, so --start from another terminal (a
# coordinator takeover, #2233) stops the old loop and starts one that carries the new handle.
set -uo pipefail

usage() { echo "Usage: handoff-runner.sh --start | --status | --once | --loop" >&2; exit 2; }
[ $# -eq 1 ] || usage
mode=$1
case "$mode" in --start|--status|--once|--loop) ;; *) usage ;; esac

here=$(cd "$(dirname "$0")" && pwd)
self="$here/$(basename "$0")"
state_file=${FLEET_WATCH_STATE:-$HOME/.local/state/agent-team/fleet-watch.state.json}
queue=${HANDOFF_QUEUE_FILE:-$(dirname "$state_file")/handoff-queue.jsonl}
pidfile="$queue.runner.pid"
log=${HANDOFF_RUNNER_LOG:-$HOME/.orca/logs/handoff-runner.log}
interval=${HANDOFF_RUNNER_INTERVAL:-30}
python3=${HANDOFF_RUNNER_PYTHON:-python3}

live_pid() { # prints the pid of a live runner from the pid file, else nothing
  local pid _handle
  read -r pid _handle 2>/dev/null <"$pidfile" || [ -n "${pid:-}" ] || return 0
  [[ $pid =~ ^[0-9]+$ ]] || return 0
  kill -0 "$pid" 2>/dev/null || return 0
  ps -p "$pid" -o command= 2>/dev/null | grep -q 'handoff-runner' || return 0
  printf '%s\n' "$pid"
}

live_handle() { # the terminal handle the live runner was started with
  local _pid handle=''
  read -r _pid handle 2>/dev/null <"$pidfile" || true
  printf '%s\n' "$handle"
}

owns_pidfile() { local pid _handle; read -r pid _handle 2>/dev/null <"$pidfile"; [ "${pid:-}" = "$$" ]; }

run_queue() { # claim the queue (and any claim a crashed run left) and run each entry
  local claimed="$queue.claimed"
  if [ ! -f "$claimed" ]; then
    [ -s "$queue" ] || return 0
    mv "$queue" "$claimed" 2>/dev/null || return 0
  fi
  "$python3" - "$claimed" "$log" <<'PY'
import json, os, subprocess, sys, time
claimed, log = sys.argv[1:3]
entries = {}
with open(claimed, encoding='utf-8') as handle:
    for raw in handle:
        try:
            entry = json.loads(raw)
        except ValueError:
            continue
        if isinstance(entry, dict) and entry.get('key') and isinstance(entry.get('command'), list) and entry['command']:
            entries.pop(entry['key'], None)
            entries[entry['key']] = entry  # the last line per key wins, in the order it was queued
os.makedirs(os.path.dirname(log) or '.', exist_ok=True)
env = dict(os.environ, FLEET_WATCH='1')
timeout = int(os.environ.get('HANDOFF_RUNNER_TIMEOUT') or 600)
for key, entry in entries.items():
    try:
        done = subprocess.run([str(part) for part in entry['command']], env=env, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=timeout)
        rc, err = done.returncode, done.stderr or ''
    except subprocess.TimeoutExpired:
        rc, err = 124, 'timed out after %ds' % timeout
    except OSError as error:
        rc, err = 127, str(error)
    if rc == 0:
        result = 'started'
    elif rc == 2 and 'already has live' in err:
        result = 'duplicate'
    elif rc in (3, 4):
        result = 'deferred'
    else:
        result = 'failed'
    last = next((line.strip() for line in reversed(err.splitlines()) if line.strip()), '')
    line = '%s handoff-runner key=%s exit=%d result=%s%s\n' % (
        time.strftime('%Y-%m-%dT%H:%M:%S%z'), key, rc, result, (' ' + last[:300]) if last else '')
    with open(log, 'a', encoding='utf-8') as out:
        out.write(line)
    sys.stdout.write(line)
PY
  rm -f "$claimed"
}

case "$mode" in
  --status)
    pid=$(live_pid)
    if [ -n "$pid" ]; then echo "handoff-runner: running pid $pid (queue $queue)"; exit 0; fi
    echo "handoff-runner: not running (queue $queue)"; exit 1 ;;
  --once)
    mkdir -p "$(dirname "$queue")"
    run_queue ;;
  --start)
    pid=$(live_pid)
    replaced=''
    if [ -n "$pid" ]; then
      old=$(live_handle)
      if [ -z "${ORCA_TERMINAL_HANDLE:-}" ] || [ "$old" = "${ORCA_TERMINAL_HANDLE:-}" ]; then
        echo "handoff-runner: running pid $pid (queue $queue)"; exit 0
      fi
      kill "$pid" 2>/dev/null
      for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$pid" 2>/dev/null || break; sleep 0.2; done
      replaced=" (replaced pid $pid of terminal ${old:-none})"
    fi
    mkdir -p "$(dirname "$queue")" "$(dirname "$log")"
    nohup bash "$self" --loop >>"$log" 2>&1 </dev/null &
    disown 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      pid=$(live_pid)
      [ -n "$pid" ] && break
      sleep 0.2
    done
    if [ -n "$pid" ]; then echo "handoff-runner: started pid $pid (queue $queue)$replaced"; exit 0; fi
    echo "handoff-runner: did not start; see $log" >&2; exit 1 ;;
  --loop)
    mkdir -p "$(dirname "$queue")"
    pid=$(live_pid)
    if [ -n "$pid" ] && [ "$pid" != "$$" ]; then echo "handoff-runner: already running pid $pid"; exit 0; fi
    printf '%s %s\n' "$$" "${ORCA_TERMINAL_HANDLE:-}" >"$pidfile.$$" && mv "$pidfile.$$" "$pidfile"
    owns_pidfile || { echo "handoff-runner: lost the pid file to another start"; exit 0; }
    trap 'owns_pidfile && rm -f "$pidfile"' EXIT
    trap 'exit 0' INT TERM
    while :; do
      owns_pidfile || exit 0
      run_queue
      sleep "$interval"
    done ;;
esac
