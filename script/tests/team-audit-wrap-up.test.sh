#!/usr/bin/env bash
# #2898: team-audit.sh --check flags a failed, stale or LOW_DISK wrap-up on any fleet host as P1 and stays quiet for healthy
# ones. A fake probe stands in for the local read and ssh, so no host is contacted.
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
passed=0; failed=0
check() { if "${@:2}"; then printf 'ok %s\n' "$1"; passed=$((passed+1)); else printf 'FAIL %s\n%s\n' "$1" "$out"; failed=$((failed+1)); fi; }
has() { grep -Eq -- "$1" <<< "$out"; }
hasnt() { ! has "$1"; }

# The audit runs on an empty dotfiles tree, so the only live check with data is wrap-up.
mkdir -p "$tmp/dot/templates/agent-team" "$tmp/dot/script" "$tmp/bin" "$tmp/hosts" "$tmp/home"
printf '#!/usr/bin/env bash\nexit 1\n' > "$tmp/bin/gh"
printf '#!/usr/bin/env bash\necho "$*" >> "%s/ssh.log"\nexit 255\n' "$tmp" > "$tmp/bin/ssh"
# Prints the host's fixture; a host with none is unreachable.
printf '#!/usr/bin/env bash\ncat "%s/hosts/$1" 2>/dev/null || { echo "ssh: connect to host $1: timed out" >&2; exit 255; }\n' "$tmp" > "$tmp/probe"
chmod +x "$tmp/bin/"* "$tmp/probe"
: > "$tmp/ssh.log"
export HOME="$tmp/home" PATH="$tmp/bin:$PATH" TEAM_AUDIT_SKIP_LIVE_CHECKS=1 TEAM_AUDIT_LOG="$tmp/obs.tsv"
unset TEAM_AUDIT_LOW_DISK_GB WRAP_UP_LOW_DISK_GB TEAM_AUDIT_WRAP_UP_HOSTS FLEET_WATCH_CONFIG
now=2026-12-24T06:30:00+08:00
gb() { echo $(($1 * 1048576)); }
host() { printf 'free_kb=%s\n%s\n' "$2" "$3" > "$tmp/hosts/$1"; } # <host> <free KB> <log>
ok_line='2026-12-23T22:05:28+0800 wrap-up-daily [38778] round ok: repos=3 seconds=231 weekly=ran:1.2G'
ok_end='2026-12-23T22:05:28+0800 host=h automation=wrap-up-daily run=38736 phase=end exit=0 duration=231s summary=round ok: repos=3'
run_audit() { # sets out (the wrap-up lines) and full
  full=$(DOTFILES="$tmp/dot" TEAM_AUDIT_WRAP_UP_PROBE="$tmp/probe" bash "$here/team-audit.sh" --check --now "$now" "$tmp/dot" 2>&1); code=$?
  out=$(grep -E '^(FINDING|WARN) wrap-up:' <<< "$full")
}
audit() { TEAM_AUDIT_WRAP_UP_HOSTS="$*"; export TEAM_AUDIT_WRAP_UP_HOSTS; run_audit; }

# Healthy: an Orca host (wrapper end line, then a late weekly line) and a Linux host (round line only).
host mac "$(gb 200)" "$ok_line
$ok_end
2026-12-23T22:33:19+0800 wrap-up-daily [38778] weekly-cache-clean: failed, freed 0.0G; retried next run"
host linux "$(gb 100)" "$ok_line"
audit mac linux
check 'healthy hosts give no finding and no warning' test -z "$out"
check 'the audit did run' grep -q '^team-audit: ' <<< "$full"

# Failed, with and without the wrapper's end line.
host mac "$(gb 200)" '2026-12-23T22:05:20+0800 wrap-up-daily [77612] round failed: weekly=ran:0.0G; repo /w/app exit 124
2026-12-23T22:05:20+0800 host=mac automation=wrap-up-daily run=77575 phase=end exit=1 duration=239s summary=round failed: weekly=ran:0.0G; repo /w/app exit 124'
host linux "$(gb 200)" '2026-12-23T22:08:21+0800 wrap-up-daily [38] round failed: repo /w/app exit 124
2026-12-23T22:08:21+0800 wrap-up-daily [38] issue: WRAP_UP_ISSUE_REPO is not set; no issue opened'
audit mac linux
check 'exit=1 is P1' has '^FINDING wrap-up: mac failed \(P1\): .*exit=1 .*repo /w/app exit 124'
check 'a failed Linux round without an end line is P1' has '^FINDING wrap-up: linux failed \(P1\): .*repo /w/app exit 124'
check 'one finding per failed host' test "$(grep -c '^FINDING' <<< "$out")" -eq 2
host mac "$(gb 200)" "$ok_line
2026-12-24T05:00:00+0800 host=mac automation=wrap-up-daily run=5 phase=end exit=143 duration=600s summary=failed inner exit 143"
audit mac
check 'a round killed before its own line is P1' has 'mac failed \(P1\): .*exit=143'
host mac "$(gb 200)" "2026-12-23T10:05:20+0800 wrap-up-daily [1] round failed: brew cleanup -s exit 1
2026-12-23T10:05:20+0800 host=mac automation=wrap-up-daily run=1 phase=end exit=1 duration=2s summary=round failed: brew
$ok_line
$ok_end"
audit mac
check 'an older failure is over once a newer round is ok' test -z "$out"

# Stale: the limit is 16 hours.
host edge "$(gb 200)" "${ok_line/2026-12-23T22:05:28/2026-12-23T14:30:00}"
host old "$(gb 200)" "${ok_line/2026-12-23T22:05:28/2026-12-23T14:29:00}"
host never "$(gb 200)" ''
host stuck "$(gb 200)" "${ok_line/2026-12-23T/2026-12-22T}
2026-12-24T06:00:00+0800 wrap-up-daily [9] skip: Orca not ready"
host busy "$(gb 200)" "${ok_line/2026-12-23T/2026-12-22T}
2026-12-23T22:01:00+0800 wrap-up-daily [9] skip: LOAD_SKIP host=busy load=9 cores=8"
audit edge old never stuck busy
check 'exactly 16 hours is not stale' hasnt 'edge'
check 'over 16 hours is P1' has '^FINDING wrap-up: old stale \(P1\)'
check 'no round in the log is P1' has '^FINDING wrap-up: never stale \(P1\)'
check 'a host that only skips on Orca not ready goes stale' has '^FINDING wrap-up: stuck stale \(P1\)'
check 'one allowed load skip is not stale' hasnt 'busy'

# LOW_DISK: by the disk now, or by the last result line.
host full "$(gb 69)" "$ok_line"
host said "$(gb 120)" "${ok_line/round ok:/round ok: LOW_DISK host=said free_gb=94 threshold_gb=100}"
host early "$(gb 120)" "2026-12-23T22:00:07+0800 wrap-up-daily [38778] priority: low, LOW_DISK host=early free_gb=90 threshold_gb=100
$ok_line"
audit full said early
check 'a disk under 100 GB is P1' has '^FINDING wrap-up: full LOW_DISK \(P1\): 69 GB free now \(limit 100\)'
check 'a round that ended with LOW_DISK is P1' has '^FINDING wrap-up: said LOW_DISK \(P1\): .*free_gb=94'
check 'a disk the round itself cleared is not flagged' hasnt 'early'
TEAM_AUDIT_LOW_DISK_GB=50 audit full
check 'the limit can be set' test -z "$out"

# Unknown is a warning, never clean and never a false P1.
host garbled '' "$ok_line"
audit gone garbled
check 'an unreachable host is a warning' has '^WARN wrap-up: gone could not be read \(ssh: connect'
check 'an unreadable disk is a warning' has '^WARN wrap-up: garbled disk space unreadable'
check 'neither is a finding' hasnt '^FINDING'
host broken "$(gb 200)" "${ok_line/2026-12-23T/2026-13-99T}"
audit broken full
check 'a bad timestamp is a warning for that host' has '^WARN wrap-up: broken .*unreadable time'
check 'and the hosts after it are still checked' has '^FINDING wrap-up: full LOW_DISK'
audit '-oProxyCommand=x'
check 'a host name that looks like an option is refused' has 'WARN wrap-up: bad host name'

# Hosts come from host_caps in the fleet-watch config.
unset TEAM_AUDIT_WRAP_UP_HOSTS
printf '{"host_caps":{"full":3,"mac":0}}' > "$tmp/fw.json"
FLEET_WATCH_CONFIG="$tmp/fw.json" run_audit
check 'host_caps names the hosts' has 'full LOW_DISK'
echo '{' > "$tmp/fw.json"
out=$(python3 "$here/lib/audit_wrap_up.py" --config "$tmp/fw.json" 2>&1); code=$?
check 'a broken config is an error, not a clean result' test "$code" -eq 2

# The real read, on this host: a log that just moved to .1 still counts.
mkdir -p "$HOME/.orca/logs"; echo "$ok_line" > "$HOME/.orca/logs/wrap-up-daily.log.1"
self=$(python3 -c 'import socket; print(socket.gethostname().split(".")[0])')
local_read() { out=$(TEAM_AUDIT_WRAP_UP_HOSTS="$self" TEAM_AUDIT_LOW_DISK_GB=0 python3 "$here/lib/audit_wrap_up.py" --now "$now" 2>&1); }
local_read
check 'a round in the rotated log counts' test -z "$out"
echo '2026-12-24T01:00:00+0800 wrap-up-daily [2] round failed: brew exit 1' > "$HOME/.orca/logs/wrap-up-daily.log"
local_read
check 'the newer log wins over the rotated one' has 'failed \(P1\): .*brew exit 1'

# The issue repo is public, so a finding with host names reaches the brief and never an issue.
out=$(TEAM_AUDIT_WRAP_UP_HOSTS=full DOTFILES="$tmp/dot" TEAM_AUDIT_WRAP_UP_PROBE="$tmp/probe" bash "$here/team-audit.sh" --auto-file --dry-run \
  --now "$now" --state-file "$tmp/state.json" "$tmp/dot" 2>&1)
check 'auto-file keeps it digest only' has '^AUTO-FILE DIGEST-ONLY wrap-up .*full LOW_DISK'
check 'auto-file files no wrap-up issue' hasnt 'AUTO-FILE (DRY-RUN )?(FILE|FILED|ESCALATE) wrap-up'
out=$(printf '%s\n' "$out" | PYTHONPATH="$here" python3 -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("brief", sys.argv[1]); brief = importlib.util.module_from_spec(spec)
sys.modules["brief"] = brief; spec.loader.exec_module(brief)
print([f[:2] for f in brief.parse_audit(sys.stdin.read(), 0).findings if f[0] == "wrap-up"])' "$here/self-regression-daily-brief.py")
check 'the daily brief reads it as a P1 wrap-up finding' test "$out" = "[('wrap-up', 'P1')]"

# Without the fake probe the skip switch holds, and no test above used ssh.
out=$(TEAM_AUDIT_WRAP_UP_HOSTS=full DOTFILES="$tmp/dot" bash "$here/team-audit.sh" --check --now "$now" "$tmp/dot" 2>&1)
check 'TEAM_AUDIT_SKIP_LIVE_CHECKS skips it' has '^WARN wrap-up: skipped'
check 'no ssh call was made' test ! -s "$tmp/ssh.log"

printf '%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
