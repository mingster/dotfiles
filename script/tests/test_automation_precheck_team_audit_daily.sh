#!/usr/bin/env bash
# The daily job with a hung check: the real precheck, team-audit.sh and brief run against fake gh and orca (#2969).
# The brief must still be written, whole, and marked incomplete. Run by team-audit.test.sh.
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
. "$here/tests/lib/asdf-pin.sh"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
export HOME="$work/home" DOTFILES="$work/dotfiles"
mkdir -p "$HOME/.local/state/agent-team" "$work/bin" "$DOTFILES/script" "$DOTFILES/templates/agent-team" "$work/proj"
unset TEAM_AUDIT_SKIP_LIVE_CHECKS TEAM_AUDIT_SLA_SNAPSHOT TEAM_AUDIT_CI_PERF_SNAPSHOT
printf '#!/usr/bin/env bash\necho "[]"\n' > "$work/bin/gh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$work/bin/orca"
chmod +x "$work/bin/gh" "$work/bin/orca"
export PATH="$work/bin:$PATH" ORCA_CLI_COMMAND="$work/bin/orca"
# team-audit.sh reads its projects from the file beside it, so it is copied, not linked.
cp "$here/team-audit.sh" "$here/automation-precheck-team-audit-daily.sh" "$here/self-regression-daily-brief.py" \
  "$here/check-pipeline-sla.py" "$here/brief-lint.sh" "$DOTFILES/script/"
echo "$work/proj" > "$DOTFILES/script/team-audit.local.conf"
printf '#!/usr/bin/env bash\nexit 0\n' > "$DOTFILES/script/agent-team.sh"
brief="$HOME/.local/state/agent-team/self-regression-daily.md"
export TEAM_AUDIT_DAILY_LOG="$work/daily.log" AUTOMATION_TRACE_SUMMARY_FILE="$work/summary" TEAM_AUDIT_CHECK_TIMEOUT_S=5

pass=0; fail=0
ok() { # <name> <command...>
  local name=$1; shift
  if "$@"; then pass=$((pass+1)); echo "ok   $name"; else fail=$((fail+1)); echo "FAIL $name"; fi
}
lacks() { ! grep -q "$1" "$2"; }
daily() { bash "$DOTFILES/script/automation-precheck-team-audit-daily.sh"; }

printf 'print("{}")\n' > "$DOTFILES/script/check-ci-perf.py"
daily; code=$?
ok "a finished audit exits 0" test "$code" = 0
ok "a finished audit writes a brief that is not marked incomplete" lacks 'audit incomplete' "$brief"

echo "yesterday" > "$brief"
printf 'import time\ntime.sleep(300)\n' > "$DOTFILES/script/check-ci-perf.py"
daily; code=$?
ok "a hung check does not stop the daily job" test "$code" = 0
ok "the log keeps the WARN" grep -q '^WARN ci-perf: timed out' "$work/daily.log"
ok "the summary is not clean" grep -q '^team-audit findings (exit 124)' "$work/summary"
ok "the brief is written again" lacks '^yesterday$' "$brief"
ok "the brief is marked incomplete" grep -q 'audit incomplete' "$brief"
ok "the brief says why" grep -q 'did not finish (exit 124)' "$brief"
ok "the brief is whole, down to its last line" grep -q '^Coordinator notice: ' "$brief"
ok "no partial brief file is left" test -z "$(find "$HOME/.local/state/agent-team" -name '*.tmp')"

[ "$fail" -eq 0 ] || cat "$work/daily.log"
echo "daily job: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
