#!/usr/bin/env bash
# Append team-audit.sh --report (checks, weekly metrics, digest-only domains) and emit a one-line summary plus digest.
set -uo pipefail
usage='Usage: automation-precheck-team-audit-weekly.sh [-h|--help]'
if [ $# -gt 0 ]; then
  if [ $# -eq 1 ] && { [ "$1" = -h ] || [ "$1" = --help ]; }; then echo "$usage"; exit 0; fi
  echo "$usage" >&2
  exit 2
fi
DOTFILES="${DOTFILES:-$HOME/dotfiles}"
log=${TEAM_AUDIT_WEEKLY_LOG:-$HOME/.local/state/agent-team/team-audit-weekly.log}
mkdir -p "$(dirname "$log")"

set_trace_summary() {
  if [ -n "${AUTOMATION_TRACE_SUMMARY_FILE:-}" ]; then
    printf '%s\n' "$1" >"$AUTOMATION_TRACE_SUMMARY_FILE"
  fi
}

# team-audit.sh --report runs unified checks and, with TEAM_AUDIT_RUN_METRICS=1,
# script/team-audit-metrics.ts --repo <owner/name> for each project.
skip_metrics=0
if [ -f "$DOTFILES/script/team-audit-metrics.ts" ] && command -v bun >/dev/null 2>&1; then
  run_metrics=1
  metrics_state=enabled
else
  run_metrics=0
  skip_metrics=1
  metrics_state=skipped
fi
script_path="$DOTFILES/script/team-audit.sh"
rc=0
output=$(TEAM_AUDIT_RUN_METRICS=$run_metrics DOTFILES="$DOTFILES" bash "$script_path" --report 2>&1) || rc=$?

findings=0
warns=0
receipt=0
digest_only=0
in_problems=0
if [ -n "$output" ]; then
  while IFS= read -r line; do
    case "$line" in
      '## Problems with evidence')
        in_problems=1
        continue
        ;;
      '## '*)
        in_problems=0
        continue
        ;;
    esac
    if [ "$in_problems" -eq 1 ]; then
      case "$line" in
        '- gap, not checked:'*)
          warns=$((warns + 1))
          ;;
        '- receipt:'*)
          findings=$((findings + 1))
          receipt=$((receipt + 1))
          digest_only=$((digest_only + 1))
          ;;
        '- '*': '*)
          findings=$((findings + 1))
          case "$line" in
            *'model-family'*|*'architecture hot spot'*)
              digest_only=$((digest_only + 1))
              ;;
          esac
          ;;
        *'model-family'*|*'architecture hot spot'*)
          digest_only=$((digest_only + 1))
          ;;
      esac
    else
      case "$line" in
        'FINDING receipt:'*)
          findings=$((findings + 1))
          receipt=$((receipt + 1))
          digest_only=$((digest_only + 1))
          ;;
        'FINDING '*)
          findings=$((findings + 1))
          case "$line" in
            *'model-family'*|*'architecture hot spot'*)
              digest_only=$((digest_only + 1))
              ;;
          esac
          ;;
        'WARN '*)
          warns=$((warns + 1))
          ;;
        'AUTO-FILE DIGEST-ONLY '*)
          digest_only=$((digest_only + 1))
          ;;
      esac
    fi
  done <<< "$output"
fi

digest_line="digest: findings=${findings} warns=${warns} receipt=${receipt} digest_only=${digest_only} metrics=${metrics_state} exit=${rc}"
if [ "$rc" -ne 0 ]; then
  summary="team-audit findings (exit ${rc}): findings=${findings} warns=${warns} receipt=${receipt} digest_only=${digest_only} metrics=${metrics_state}"
elif [ "$findings" -eq 0 ] && [ "$warns" -eq 0 ] && [ "$receipt" -eq 0 ] && [ "$digest_only" -eq 0 ]; then
  summary="clean: findings=0 warns=0 receipt=0 digest_only=0 metrics=${metrics_state}"
else
  summary="findings=${findings} warns=${warns} receipt=${receipt} digest_only=${digest_only} metrics=${metrics_state}"
fi

set_trace_summary "$summary"

{
  printf '%s team-audit-weekly\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')"
  if [ "$skip_metrics" -eq 1 ]; then
    printf 'skip: team-audit-metrics.ts or bun unavailable\n'
  fi
  if [ -n "$output" ]; then
    printf '%s\n' "$output"
  fi
  printf '%s\n' "$digest_line"
  if [ "$rc" -ne 0 ]; then
    printf 'team-audit findings (exit %s)\n' "$rc"
  fi
  printf 'summary: %s\n' "$summary"
} >>"$log" 2>&1
