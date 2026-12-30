#!/usr/bin/env bash
# Append team-audit.sh --check --auto-file output for fleet automations and emit a one-line summary plus digest.
# Then self-regression-daily-brief.py turns that output into the owner's daily brief. A brief failure never fails the audit job.
# Pass --bottleneck-check (or TEAM_AUDIT_BOTTLENECK_ONLY=1) for the lightweight 2h P0 bottleneck scan (<15s) that sends
# a compact <=15-line Top-3 urgent status alert directly to Elon's active run without running the full daily audit.
set -uo pipefail
usage='Usage: automation-precheck-team-audit-daily.sh [-h|--help]'
help_usage='Usage: automation-precheck-team-audit-daily.sh [-h|--help] [--bottleneck-check]'
bottleneck_only=0
if [ "${TEAM_AUDIT_BOTTLENECK_ONLY:-0}" = "1" ]; then
  bottleneck_only=1
fi
while [ $# -gt 0 ]; do
  case "$1" in
    -h)
      if [ $# -eq 1 ]; then echo "$usage"; exit 0; fi
      echo "$usage" >&2
      exit 2
      ;;
    --help)
      if [ $# -eq 1 ]; then echo "$help_usage"; exit 0; fi
      echo "$help_usage" >&2
      exit 2
      ;;
    --bottleneck-check)
      bottleneck_only=1
      shift
      ;;
    *)
      echo "$usage" >&2
      exit 2
      ;;
  esac
done
DOTFILES="${DOTFILES:-$HOME/dotfiles}"
log=${TEAM_AUDIT_DAILY_LOG:-$HOME/.local/state/agent-team/team-audit-daily.log}
mkdir -p "$(dirname "$log")"

set_trace_summary() {
  if [ -n "${AUTOMATION_TRACE_SUMMARY_FILE:-}" ]; then
    printf '%s\n' "$1" >"$AUTOMATION_TRACE_SUMMARY_FILE"
  fi
}

if [ "$bottleneck_only" -eq 1 ]; then
  brief_script="$DOTFILES/script/self-regression-daily-brief.py"
  if [ -f "$brief_script" ]; then
    bn_out=$(python3 "$brief_script" --bottleneck-check 2>>"$log") || bn_out="breaches=unknown fresh=0 notice=failed"
    summary="bottleneck-check: ${bn_out:-breaches=unknown fresh=0 notice=failed}"
  else
    summary="bottleneck-check: brief=missing $brief_script"
  fi
  set_trace_summary "$summary"
  {
    printf '%s team-audit-bottleneck-check\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')"
    printf '%s\n' "$summary"
  } >>"$log" 2>&1
  exit $?
fi

script_path="$DOTFILES/script/team-audit.sh"
# Orca kills this job at 600 seconds and the brief needs up to 110, so the audit gets 480 at most. This stops
# the whole process group when it still runs at the end of that budget. The output goes to a file, so what the audit
# printed before a stop is kept.
budget=${TEAM_AUDIT_TIME_BUDGET_S:-480}
case "$budget" in ''|*[!0-9]*|0*|????*) budget=480 ;; esac
[ "$budget" -le 480 ] || budget=480
audit_out=$(mktemp)
set -m # the audit gets its own process group
DOTFILES="$DOTFILES" TEAM_AUDIT_TIME_BUDGET_S="$budget" bash "$script_path" --check --auto-file >"$audit_out" 2>&1 </dev/null &
audit_pid=$!
set +m
trap 'rm -f "$audit_out"' EXIT
trap 'kill -TERM -- "-$audit_pid" 2>/dev/null; exit 143' TERM INT
stopped=0
while kill -0 "$audit_pid" 2>/dev/null; do
  if [ "$SECONDS" -ge "$budget" ]; then
    stopped=1
    kill -TERM -- "-$audit_pid" 2>/dev/null
    sleep 2
    kill -KILL -- "-$audit_pid" 2>/dev/null
    break
  fi
  sleep 0.2
done
wait "$audit_pid" 2>/dev/null
rc=$?
trap - TERM INT # the audit is gone, so its PID may belong to another process
[ "$stopped" -eq 0 ] || rc=124
output=$(cat "$audit_out")
# 124: a check ran into a time limit, or the audit was stopped above. The brief prints every WARN line.
[ "$rc" -ne 124 ] || output="$output"$'\n'"WARN team-audit: incomplete (audit time limit reached)"

findings=0
warns=0
filed=0
escalated=0
circuit_breaker=0
rate_cap=0
dedup=0
cooldown=0
refused=0
digest_only=0
if [ -n "$output" ]; then
  while IFS= read -r line; do
    case "$line" in
      'FINDING '*) findings=$((findings + 1)) ;;
      'WARN '*) warns=$((warns + 1)) ;;
      'AUTO-FILE FILED '*) filed=$((filed + 1)) ;;
      'AUTO-FILE ESCALATE '*) escalated=$((escalated + 1)) ;;
      'AUTO-FILE CIRCUIT-BREAKER '*) circuit_breaker=$((circuit_breaker + 1)) ;;
      'AUTO-FILE RATE-CAP '*) rate_cap=$((rate_cap + 1)) ;;
      'AUTO-FILE DEDUP '*) dedup=$((dedup + 1)) ;;
      'AUTO-FILE COOLDOWN '*) cooldown=$((cooldown + 1)) ;;
      'AUTO-FILE REFUSED '*) refused=$((refused + 1)) ;;
      'AUTO-FILE DIGEST-ONLY '*) digest_only=$((digest_only + 1)) ;;
    esac
  done <<< "$output"
fi

digest_line="digest: findings=${findings} warns=${warns} filed=${filed} escalated=${escalated} circuit_breaker=${circuit_breaker} rate_cap=${rate_cap} dedup=${dedup} cooldown=${cooldown} refused=${refused} digest_only=${digest_only} exit=${rc}"
if [ "$rc" -ne 0 ]; then
  summary="team-audit findings (exit ${rc}): findings=${findings} filed=${filed} escalated=${escalated} digest=${digest_only} refused=${refused} circuit_breaker=${circuit_breaker} warns=${warns}"
elif [ "$findings" -eq 0 ] && [ "$warns" -eq 0 ] && [ "$filed" -eq 0 ] && [ "$escalated" -eq 0 ] && [ "$digest_only" -eq 0 ] && [ "$refused" -eq 0 ] && [ "$circuit_breaker" -eq 0 ] && [ "$rate_cap" -eq 0 ] && [ "$dedup" -eq 0 ] && [ "$cooldown" -eq 0 ]; then
  summary="clean: findings=0 filed=0 escalated=0 digest=0 warns=0"
else
  summary="findings=${findings} filed=${filed} escalated=${escalated} digest=${digest_only} refused=${refused} circuit_breaker=${circuit_breaker} dedup=${dedup} cooldown=${cooldown} rate_cap=${rate_cap} warns=${warns}"
fi

set_trace_summary "$summary"

{
  printf '%s team-audit-daily\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')"
  if [ -n "$output" ]; then
    printf '%s\n' "$output"
  fi
  printf '%s\n' "$digest_line"
  if [ "$rc" -ne 0 ]; then
    printf 'team-audit findings (exit %s)\n' "$rc"
  fi
  printf 'summary: %s\n' "$summary"
} >>"$log" 2>&1
log_rc=$?

# After the log, so a brief stopped by Orca's 600 second cap loses no audit output.
brief_script="$DOTFILES/script/self-regression-daily-brief.py"
if [ -f "$brief_script" ]; then
  brief=$(printf '%s\n' "$output" | python3 "$brief_script" --audit-exit "$rc" 2>>"$log") || brief="brief=failed"
  set_trace_summary "$summary ${brief:-brief=failed}"
  printf '%s\n' "${brief:-brief=failed}" >>"$log"
else
  printf 'brief=missing %s\n' "$brief_script" >>"$log"
fi
exit "$log_rc"
