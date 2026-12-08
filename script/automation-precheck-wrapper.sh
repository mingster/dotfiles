#!/usr/bin/env bash
# Orca fleet automation precheck wrapper: one traceable start and end line per run.
# Usage: automation-precheck-wrapper.sh <name> <log-path> -- <command...>
# Orca keeps the precheck's stdout and exit code on the run record, so the wrapper prints one result
# line ("ok ..." or "FAILED ...") on stdout and never exits 0 (0 would start the agent).
# Exit 1: the job ran fine. Exit 2: the job failed (the tail of this run's log goes to stderr).
# 143 or 130: the wrapper was stopped.
set -uo pipefail
usage='Usage: automation-precheck-wrapper.sh <name> <log-path> -- <command...>'
case "${1:-}" in -h | --help) echo "$usage"; exit 0 ;; esac
[ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }
name=$1
log=$2
shift 2
[ "${1:-}" = -- ] && shift
[ $# -gt 0 ] || {
  echo "automation-precheck-wrapper: missing command" >&2
  exit 2
}

mkdir -p "$(dirname "$log")"
here=$(cd "$(dirname "$0")" && pwd)
# Preflight (#1211, #1916): fast-forward DOTFILES_DIR before the inner command. Its output goes to the run log.
. "$here/lib/dotfiles-fresh.sh" >>"$log" 2>&1
host=$(hostname -s 2>/dev/null || hostname | cut -d. -f1)
rid=$$
started=$SECONDS

trace_ts() { date '+%Y-%m-%dT%H:%M:%S%z'; }

trace_emit() {
  # shellcheck disable=SC2129
  printf '%s host=%s automation=%s run=%s %s\n' "$(trace_ts)" "$host" "$name" "$rid" "$*" >>"$log"
}

summary_file="${AUTOMATION_TRACE_SUMMARY_FILE:-${TMPDIR:-/tmp}/orca-automation-trace-$$.txt}"
export AUTOMATION_TRACE_SUMMARY_FILE="$summary_file"
: >"$summary_file"

inner_rc=0
final_rc=1
child_pid=""
trace_done=0

stop_child() {
  local pid=${child_pid:-}
  [ -n "$pid" ] || return 0
  child_pid=""
  kill -TERM -"$pid" "$pid" 2>/dev/null || true
  local _
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 -"$pid" 2>/dev/null || kill -0 "$pid" 2>/dev/null || break
    sleep 0.05
  done
  kill -KILL -"$pid" "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

finish_trace() {
  [ "$trace_done" -eq 0 ] || return 0
  trace_done=1
  trap '' EXIT TERM INT
  stop_child
  if [ -s "$summary_file" ]; then
    export AUTOMATION_TRACE_SUMMARY
    AUTOMATION_TRACE_SUMMARY=$(head -1 "$summary_file")
    export AUTOMATION_TRACE_SUMMARY
  fi

  local duration=$((SECONDS - started)) summary
  # The scheduled log path is argument 2; inner env may set WRAP_UP_SCHEDULED_LOG only for the child.
  case "$name" in wrap-up-scheduled|wrap-up-daily) export WRAP_UP_SCHEDULED_LOG="$log" ;; esac
  summary=$(
    AUTOMATION_NAME="$name" AUTOMATION_INNER_RC="$inner_rc" AUTOMATION_LOG="$log" AUTOMATION_RID="$rid" python3 - <<'PY'
import os, re, sys

name = os.environ.get("AUTOMATION_NAME", "")
rc = int(os.environ.get("AUTOMATION_INNER_RC", "0"))
log_path = os.environ.get("AUTOMATION_LOG", "")
rid = os.environ.get("AUTOMATION_RID", "")
manual = (os.environ.get("AUTOMATION_TRACE_SUMMARY") or "").strip()
if manual:
    sys.stdout.write(manual[:240])
    raise SystemExit

def this_run(path: str) -> list:
    """Log lines written after this run's start line, so an older round never names this one."""
    try:
        lines = open(path, encoding="utf-8", errors="replace").read().splitlines()
    except OSError:
        return []
    marker = f"run={rid} phase=start"
    for idx in range(len(lines) - 1, -1, -1):
        if marker in lines[idx]:
            return lines[idx + 1:]
    return []

def last_wrapup_summary(path: str) -> str:
    for line in reversed(this_run(path)):
        if "phase=" in line:
            continue
        if "wrap-up-scheduled" not in line and "wrap-up-daily" not in line:
            continue
        s = re.sub(r"^\S+\s+wrap-up-(?:scheduled|daily)\s+\[\d+\]\s*", "", line).strip()
        # The weekly cache cleanup runs apart from the round and can log after it; its line never names the round.
        if s.startswith("weekly-cache-clean:"):
            continue
        return s
    return ""

if name in ("wrap-up-scheduled", "wrap-up-daily"):
    s = last_wrapup_summary(os.environ.get("WRAP_UP_SCHEDULED_LOG", "") or log_path)
    if s:
        sys.stdout.write(s[:240])
        raise SystemExit

for line in reversed(this_run(log_path)):
    m = re.search(r"((?:drift or check failure|team-audit findings|metrics failed|weekly-update failed) \(exit \d+\)|skip: [^\n]+)", line)
    if m:
        sys.stdout.write(m.group(1).strip()[:240])
        raise SystemExit

if rc != 0:
    sys.stdout.write("failed inner exit %s" % rc)
else:
    sys.stdout.write("no change")
PY
  )
  summary=${summary//$'\n'/ }
  [ -n "$summary" ] || {
    if [ "$inner_rc" -ne 0 ]; then summary="failed inner exit $inner_rc"; else summary="no change"; fi
  }

  trace_emit "phase=end exit=$inner_rc duration=${duration}s summary=$summary"
  rm -f "$summary_file"

  local result=ok
  case "$summary" in
    'round failed'*|failed*|'drift or check failure'*|'team-audit findings'*|'metrics failed'*|'weekly-update failed'*) result=FAILED ;;
  esac
  [ "$inner_rc" -eq 0 ] || result=FAILED
  printf '%s %s: %s (exit=%s, %ss, log=%s)\n' "$result" "$name" "$summary" "$inner_rc" "$duration" "$log"
  if [ "$result" = FAILED ]; then
    final_rc=2
    awk -v m="run=$rid phase=start" 'index($0, m) { n = NR } { l[NR] = $0 } END { s = (n && NR - n > 20) ? NR - 20 : (n ? n : NR - 20); if (s < 1) s = 1; for (i = s; i <= NR; i++) print l[i] }' "$log" >&2
  fi
}

# shellcheck disable=SC2329
on_term() {
  trap '' TERM INT
  inner_rc=143
  stop_child
  exit 143
}

# shellcheck disable=SC2329
on_int() {
  trap '' TERM INT
  inner_rc=130
  stop_child
  exit 130
}

trap finish_trace EXIT
trap on_term TERM
trap on_int INT

trace_emit "phase=start exit=- duration=0s summary=starting"

perl -e 'setpgrp(0, 0); exec(@ARGV) or exit 127' -- "$@" >>"$log" 2>&1 &
child_pid=$!
wait "$child_pid"
inner_rc=$?
child_pid=""
finish_trace
exit "$final_rc"
