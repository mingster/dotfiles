#!/usr/bin/env bash
# #2999: team-audit.sh --check reports live workers that fleet-watch has not watched for 30 minutes. Only a `pass ok` line
# counts, a `no coordinator run` pass does not. The real check-fleet-status.py runs on a fake orca.
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
passed=0; failed=0
check() { if "${@:2}"; then printf 'ok %s\n' "$1"; passed=$((passed+1)); else printf 'FAIL %s\n%s\n' "$1" "$full"; failed=$((failed+1)); fi; }
has() { grep -Eq -- "$1" <<< "$out"; }

# An empty dotfiles tree, so fleet-watch is the only live check with data.
mkdir -p "$tmp/dot/templates/agent-team" "$tmp/dot/.agents/skills/orca-team" "$tmp/bin" "$tmp/home/.orca/logs"
for helper in worker-pane-close.sh worker-pane-retry.sh worker-watch.sh role-colors.tsv; do
  : > "$tmp/dot/.agents/skills/orca-team/$helper"
done
printf '#!/usr/bin/env bash\necho "[]"\n' > "$tmp/bin/gh"
# $WORKERS holds one word per live worker row: busy, idle or gone. "unread" makes the worker list fail.
cat > "$tmp/bin/orca" <<'ORCA'
#!/usr/bin/env bash
echo "$*" >> "$ORCA_CALLS"
case "$1 $2" in
  'orchestration worker-list')
    [ "$WORKERS" != unread ] || exit 1
    rows=""
    for w in $WORKERS; do
      rows="$rows${rows:+,}{\"host\":\"local\",\"liveness\":\"live\",\"outcome\":\"in_progress\",\"terminal\":\"$w\",\"dispatchId\":\"ctx_$w\"}"
    done
    echo "{\"result\":{\"workers\":[$rows]}}" ;;
  'terminal show')
    case "$4" in
      busy) echo '{"result":{"terminal":{"agentIdentity":"claude","preview":"esc to interrupt"}}}' ;;
      idle) echo '{"result":{"terminal":{"agentIdentity":"claude","lastOutputAt":1}}}' ;;
      *) exit 1 ;;
    esac ;;
  *) echo '{"result":{}}' ;;
esac
ORCA
chmod +x "$tmp/bin/"*
echo '{}' > "$tmp/clean.json"
echo '{"host_caps":{"host-a":1}}' > "$tmp/fw.json"
export HOME="$tmp/home" PATH="$tmp/bin:$PATH" ORCA_CALLS="$tmp/orca-calls" WORKERS="" TEAM_AUDIT_LOG="$tmp/obs.tsv" \
  FLEET_WATCH_CONFIG="$tmp/fw.json" TEAM_AUDIT_SLA_SNAPSHOT="$tmp/clean.json" TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/clean.json" \
  TEAM_AUDIT_WRAP_UP_HOSTS=''
unset FLEET_WATCH_LOG_PATH TEAM_AUDIT_SKIP_LIVE_CHECKS FLEET_LOAD_SCRIPT WORKER_PLACEMENT_LOAD_SCRIPT
log="$HOME/.orca/logs/fleet-watch.log"
now=2026-12-24T06:30:00+08:00 # 2026-12-23T22:30:00Z
ok='pass ok 30.0s; live=2 started=0'
empty='no coordinator run; stale_run=run_a terminal=term_a live_workers=2 live=0 started=0'

audit() { # sets out (the fleet-watch lines), full and code
  : > "$ORCA_CALLS"
  full=$(DOTFILES="$tmp/dot" bash "$here/team-audit.sh" --check --now "$now" "$tmp/dot" 2>&1); code=$?
  out=$(grep -E '^(FINDING|WARN) fleet-watch:' <<< "$full")
}
silent() { [ -z "$out" ] && grep -q '^team-audit: ' <<< "$full"; }
one_finding() { [ "$(grep -c '^FINDING' <<< "$out")" -eq 1 ] && [ "$code" -eq 1 ]; }

# No live workers.
echo "2026-12-23T20:00:00Z $ok" > "$log"
WORKERS="" audit
check 'an old pass with no live worker gives no finding' silent
check 'and the workers were read' grep -q 'worker-list' "$ORCA_CALLS"
rm "$log"; WORKERS="" audit
check 'no log and no live worker gives no finding' silent
echo "2026-12-23T20:00:00Z $ok" > "$log"
WORKERS="gone" audit
check 'a worker whose terminal is gone is not live' silent

# Live workers and a recent real pass.
{ echo "2026-12-23T22:01:00Z $ok"; echo "2026-12-23T22:25:00Z $empty"; } > "$log"
WORKERS="busy idle" audit
check 'a pass ok 29 minutes ago gives no finding' silent
echo "2026-12-23T22:00:00Z $ok" > "$log"; WORKERS="busy" audit
check 'exactly 30 minutes gives no finding' silent

# Live workers and no recent real pass.
echo "2026-12-23T21:59:00Z $ok" > "$log"; WORKERS="busy" audit
check 'a pass ok 31 minutes ago is a P1 finding' has '^FINDING fleet-watch: stale pass \(P1\): the newest pass ok is 31 minutes old \(limit 30\) with 1 live worker'
check 'one finding, and the audit exits 1' one_finding
{ echo "2026-12-23T21:45:00Z $ok"; for m in 05 10 15 20 25; do echo "2026-12-23T22:$m:00Z $empty"; done; } > "$log"
WORKERS="busy idle gone" audit
check 'empty passes do not hide an old pass ok' has '^FINDING fleet-watch: .*newest pass ok is 45 minutes old .* with 2 live worker'
{ echo "2026-12-23T22:25:00Z pass killed 280.0s; phases stall=1"; echo "2026-12-23T22:28:00Z ALERT no pass ok here"; echo "garbage pass ok 1.0s"; } > "$log"
WORKERS="idle" audit
check 'other lines and an unreadable time are not a pass, and an idle worker is live' has '^FINDING fleet-watch: stale pass \(P1\): no pass ok in the fleet-watch log .* with 1 live worker'
: > "$log"; WORKERS="busy" audit
check 'an empty log is a finding' has '^FINDING fleet-watch: .*no pass ok in the fleet-watch log'
rm "$log"; WORKERS="busy" audit
check 'a missing log is a finding' has '^FINDING fleet-watch: .*no pass ok in the fleet-watch log'
check 'the finding names no worker or host' bash -c '! grep -Eq "ctx_|host-a" <<<"$1"' _ "$out"

# What cannot be judged is a warning, never silence.
WORKERS="unread" audit
check 'unreadable workers with a stale log are a warning' has '^WARN fleet-watch: no pass ok in the fleet-watch log, and the workers of 1 host'
echo '{}' > "$tmp/fw.json"; WORKERS="busy" audit
check 'a host with no fleet config is a warning' has '^WARN fleet-watch: no fleet hosts configured'
echo '{"host_caps":{"host-a":1}}' > "$tmp/fw.json"
TEAM_AUDIT_SKIP_LIVE_CHECKS=1 WORKERS="busy" audit
check 'live checks off skips it' has '^WARN fleet-watch: skipped'

# Digest only.
out=$(DOTFILES="$tmp/dot" WORKERS="busy" bash "$here/team-audit.sh" --auto-file --dry-run --now "$now" --state-file "$tmp/state.json" "$tmp/dot" 2>&1); full=$out
check 'the finding is kept for the digest and never filed' has '^AUTO-FILE.*DIGEST.*fleet-watch'

printf '%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
