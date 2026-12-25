#!/usr/bin/env bash
# #2997: team-audit.sh reports a P1 when workers are live and the last real fleet-watch pass (`pass ok`) is over 30 minutes old.
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
passed=0; failed=0
check() { if "${@:2}"; then printf 'ok %s\n' "$1"; passed=$((passed+1)); else printf 'FAIL %s\n%s\n' "$1" "$out"; failed=$((failed+1)); fi; }
has() { grep -Eq -- "$1" <<< "$out"; }
none() { [ -z "$out" ]; }

mkdir -p "$tmp/dot/templates/agent-team" "$tmp/dot/.agents/skills/orca-team" "$tmp/bin" "$tmp/home"
for helper in worker-pane-close.sh worker-pane-retry.sh worker-watch.sh role-colors.tsv; do
  : > "$tmp/dot/.agents/skills/orca-team/$helper"
done
printf '#!/usr/bin/env bash\necho "[]"\n' > "$tmp/bin/gh"
printf '#!/usr/bin/env bash\nexit 1\n' > "$tmp/bin/orca"
# check-fleet-status.py --count stand in: the live worker count, exit 1 when a host cannot be read.
printf '#!/usr/bin/env bash\ntouch "%s/counted"\ncat "%s/live"\nexit "$(cat "%s/live.rc")"\n' "$tmp" "$tmp" "$tmp" > "$tmp/bin/count"
chmod +x "$tmp/bin/"*
export HOME="$tmp/home" PATH="$tmp/bin:$PATH" TEAM_AUDIT_SKIP_LIVE_CHECKS=1 TEAM_AUDIT_LOG="$tmp/obs.tsv"
export TEAM_AUDIT_FLEET_WATCH_LOG="$tmp/fw.log" TEAM_AUDIT_LIVE_COUNT="$tmp/bin/count"
unset FLEET_WATCH_CONFIG ORCA_CLI_COMMAND
now=2026-12-26T12:00:00Z

live() { echo "$1" > "$tmp/live"; echo "${2:-0}" > "$tmp/live.rc"; }
audit() {
  rm -f "$tmp/counted"
  out=$(DOTFILES="$tmp/dot" bash "$here/team-audit.sh" --check --now "$now" "$tmp/dot" 2>&1 | grep -E '^(FINDING|WARN) fleet-watch:')
}
# An empty pass every 5 minutes up to now, after one real pass at the given time.
log_since() {
  printf '%s pass ok 30.0s; live=2; started=0\n' "$1" > "$tmp/fw.log"
  printf '%s\n' '2026-12-26T11:59:00Z no coordinator run live=0 started=0' \
    '2026-12-26T19:59:00+0800 host=h automation=fleet-watch run=1 phase=end exit=0 duration=1s summary=ok' >> "$tmp/fw.log"
}

live 2; log_since 2026-12-26T11:30:00Z; audit
check 'exactly 30 minutes is not old' none
check 'a fresh pass never counts the fleet' test ! -e "$tmp/counted"
log_since 2026-12-26T11:29:00Z; audit
check 'over 30 minutes with live workers is a P1, whatever empty passes ended since' \
  has '^FINDING fleet-watch: no real pass \(P1\): 2 live worker\(s\).*31 minutes'
live 0; audit
check 'no live worker is no finding' none
live 1 1; audit
check 'a live worker on a readable host counts when another host is down' has '^FINDING fleet-watch: no real pass \(P1\): 1 live'
live 0 1; audit
check 'zero with an unreadable host is a warning' has '^WARN fleet-watch: '
live 2; rm "$tmp/fw.log"; audit
check 'live workers and no log is a P1' has '^FINDING fleet-watch: no real pass \(P1\): 2 live'

dry() {
  out=$(DOTFILES="$tmp/dot" bash "$here/team-audit.sh" --auto-file --dry-run --now "$now" --state-file "$tmp/state.json" "$tmp/dot" 2>&1)
}
log_since 2026-12-26T11:00:00Z; dry
check 'auto-file uses one key that does not hold the age' has '^AUTO-FILE DRY-RUN FILE fleet-watch:no-real-pass: .*labels=P1,'

unset TEAM_AUDIT_FLEET_WATCH_LOG; audit
check 'live checks off skips it' has '^WARN fleet-watch: skipped \(TEAM_AUDIT_SKIP_LIVE_CHECKS=1\)'
fleet_audit() { # <fleet-watch config text>
  echo "$1" > "$tmp/fw.json"
  out=$(FLEET_WATCH_CONFIG="$tmp/fw.json" TEAM_AUDIT_SKIP_LIVE_CHECKS=0 TEAM_AUDIT_SLA_SNAPSHOT="$tmp/clean.json" \
    TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/clean.json" TEAM_AUDIT_WRAP_UP_HOSTS='' DOTFILES="$tmp/dot" \
    bash "$here/team-audit.sh" --check --now "$now" "$tmp/dot" 2>&1 | grep -E '^(FINDING|WARN) fleet-watch:')
}
echo '{}' > "$tmp/clean.json"
fleet_audit '{"repo_roots":{}}'; check 'a host with no fleet is a warning' has '^WARN fleet-watch: no fleet hosts configured'
fleet_audit '{"host_caps":{"alpha":1},"coordinator_watch":{}}'; check 'a backup host is a warning' has '^WARN fleet-watch: this is a backup host'
fleet_audit '{"host_caps":{"alpha":1}}'; check 'the coordinator reads the default log path' has '^FINDING fleet-watch: no real pass'

printf '%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
