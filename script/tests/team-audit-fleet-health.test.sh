#!/usr/bin/env bash
# #2906: team-audit.sh reads fleet-health-daily.json. Unhealthy hosts and a missing, broken or stale report are findings,
# reach the daily brief, and are filed at most once each in the public issue repo with no host name in the text.
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
passed=0; failed=0
check() { if "${@:2}"; then printf 'ok %s\n' "$1"; passed=$((passed+1)); else printf 'FAIL %s\n%s\n' "$1" "$out"; failed=$((failed+1)); fi; }
has() { grep -Eq -- "$1" <<< "$out"; }
hasnt() { ! has "$1"; }

# An empty dotfiles tree, so fleet-health is the only live check with data. The fake gh keeps the issue it is asked to
# create, lists it as open after that, and never leaves this folder.
mkdir -p "$tmp/dot/templates/agent-team" "$tmp/dot/.agents/skills/orca-team" "$tmp/bin" "$tmp/home"
for helper in worker-pane-close.sh worker-pane-retry.sh worker-watch.sh role-colors.tsv; do
  : > "$tmp/dot/.agents/skills/orca-team/$helper"
done
cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$1 $2" in
  'issue create')
    n=$(($(cat "$GH_DIR/count" 2>/dev/null || echo 0) + 1)); echo "$n" > "$GH_DIR/count"
    printf '%s\n' "$*" > "$GH_DIR/args.$n"; cat "${*: -1}" > "$GH_DIR/body.$n"
    echo "https://github.com/mingster/dotfiles/issues/$n" ;;
  'issue view') echo "{\"number\":$3,\"state\":\"OPEN\",\"closedAt\":null}" ;;
  *) echo '[]' ;;
esac
GH
printf '#!/usr/bin/env bash\nexit 1\n' > "$tmp/bin/orca"
chmod +x "$tmp/bin/"*
export HOME="$tmp/home" PATH="$tmp/bin:$PATH" GH_DIR="$tmp" TEAM_AUDIT_SKIP_LIVE_CHECKS=1 TEAM_AUDIT_LOG="$tmp/obs.tsv"
unset FLEET_WATCH_CONFIG ORCA_CLI_COMMAND
report="$tmp/fleet-health-daily.json"
export TEAM_AUDIT_FLEET_HEALTH_JSON="$report"
now=2026-12-24T06:30:00+08:00
fresh=2026-12-24T04:01:00+08:00

# write_report <generated_at> <host>=<check>:<level>[,<check>:<level>...]...
write_report() {
  python3 - "$report" "$@" <<'PY'
import json, sys
path, at, *rows = sys.argv[1:]
hosts = []
for row in rows:
    host, _, checks = row.partition("=")
    checks = [dict(zip(("name", "level"), c.split(":")), detail="token=PLANTEDSECRET on " + host) for c in checks.split(",")]
    hosts.append({"host": host, "checks": checks,
                  "status": "degraded" if any(c["level"] in ("P0", "P1") for c in checks) else "healthy"})
status = "degraded" if any(h["status"] == "degraded" for h in hosts) else "healthy"
json.dump({"schema": 1, "generated_at": at, "status": status, "hosts": hosts, "alerts": []}, open(path, "w"))
PY
}
audit() { # sets out (the fleet-health lines), full and code
  full=$(DOTFILES="$tmp/dot" bash "$here/team-audit.sh" --check --now "${1:-$now}" "$tmp/dot" 2>&1); code=$?
  out=$(grep -E '^(FINDING|WARN) fleet-health:' <<< "$full")
}
count_is() { [ "$(grep -c '^FINDING' <<< "$out")" -eq "$1" ]; }
auto_file() { # <extra flags>
  out=$(DOTFILES="$tmp/dot" bash "$here/team-audit.sh" --auto-file "$@" --now "$now" --state-file "$tmp/state.json" "$tmp/dot" 2>&1); code=$?
}

# Healthy, P2 notes and skipped checks included.
write_report "$fresh" alpha=ssh:ok,load:P2,db:skip beta=ssh:ok
audit
check 'a healthy report gives no finding and no warning' test -z "$out"
check 'and the audit is clean' test "$code" -eq 0

# Degraded: disk, sign in, runner and daemon.
write_report "$fresh" alpha=ssh:ok,disk:P0,claude:P1 beta=runners:P1,orca_daemon:P1,load:P2 gamma=ssh:ok
audit
check 'the audit exits 1' test "$code" -eq 1
check 'low disk keeps its P0' has '^FINDING fleet-health: disk \(P0\): alpha is unhealthy'
check 'a broken sign in is P1' has '^FINDING fleet-health: claude \(P1\): alpha '
check 'a dead runner is P1' has '^FINDING fleet-health: runners \(P1\): beta '
check 'a daemon mismatch is P1' has '^FINDING fleet-health: orca_daemon \(P1\): beta '
check 'one finding per failing check, none for a P2 or a healthy host' count_is 4
check 'the free text of the report is never printed' bash -c '! grep -q PLANTEDSECRET <<<"$1"' _ "$full"

# A host marked degraded with no failing check still counts, and so does a failing check on a host marked healthy.
write_report "$fresh" alpha=ssh:ok
edit() { python3 -c 'import json, sys; r = json.load(open(sys.argv[1])); exec(sys.argv[2]); json.dump(r, open(sys.argv[1], "w"))' "$report" "$1"; }
edit 'r["status"] = r["hosts"][0]["status"] = "degraded"'; audit
check 'a degraded host with no failing check is P1' has '^FINDING fleet-health: status \(P1\): alpha '
write_report "$fresh" alpha=ssh:P0; edit 'r["status"] = r["hosts"][0]["status"] = "healthy"'; audit
check 'a failing check wins over a healthy status' has '^FINDING fleet-health: ssh \(P0\): alpha '

# Stale: the limit is 26 hours, and an old report never names hosts as if it were news.
write_report 2026-12-23T04:30:00+08:00 alpha=disk:P1; audit
check 'exactly 26 hours is not stale' has '^FINDING fleet-health: disk \(P1\)'
write_report 2026-12-23T04:29:00+08:00 alpha=disk:P1; audit
check 'over 26 hours is stale' has '^FINDING fleet-health: report stale \(P1\): .*limit 26'
check 'a stale report gives only that finding' count_is 1
write_report 2026-12-23T04:03:00+08:00 alpha=ssh:ok; audit
check 'one missed 04:00 run shows at 06:30 the same morning' has 'report stale'

# Missing and broken files.
rm "$report"; audit
check 'a missing report is a finding' has '^FINDING fleet-health: report missing \(P1\)'
check 'and exits 1' test "$code" -eq 1
broken() { # <name> <python that changes r>
  write_report "$fresh" alpha=ssh:ok; edit "$2"; audit
  check "malformed: $1" has '^FINDING fleet-health: report malformed \(P1\)'
}
broken 'no hosts' 'r["hosts"] = []'
broken 'no time' 'del r["generated_at"]'
broken 'a time with no zone' 'r["generated_at"] = "2026-12-24T04:01:00"'
broken 'a time in the future' 'r["generated_at"] = "2027-01-01T00:00:00+08:00"'
broken 'not an object' 'r = [1]'
broken 'a host with no checks' 'r["hosts"][0]["checks"] = []'
broken 'an unknown level' 'r["hosts"][0]["checks"][0]["level"] = "P9"'
broken 'an unknown status' 'r["status"] = "fine"'
broken 'degraded with no reason' 'r["status"] = "degraded"'
broken 'a check name that is not one word' 'r["hosts"][0]["checks"][0].update(name="x\nFINDING y", level="P1")'
broken 'a host name with a line break' 'r["hosts"][0]["host"] = "a\nFINDING y: z"'
for text in '' '{"hosts": [' 'token=PLANTEDSECRET' $'\xff\xfe'; do
  printf '%s' "$text" > "$report"; audit
  check "not JSON (${#text} characters) is malformed" has '^FINDING fleet-health: report malformed \(P1\)'
  check 'and its content is not printed' bash -c '! grep -Eq "PLANTEDSECRET|Traceback" <<<"$1"' _ "$full"
done

# The daily brief shows it: the real precheck runs the audit, then the real brief script.
write_report "$fresh" alpha=disk:P0 beta=runners:P1
mkdir -p "$tmp/tree/templates/agent-team"; ln -s "$here" "$tmp/tree/script"
echo "$tmp/dot" > "$tmp/projects.conf"
out=$(DOTFILES="$tmp/tree" TEAM_AUDIT_NOW="$now" TEAM_AUDIT_AUTO_FILE_STATE="$tmp/brief-state.json" \
  TEAM_AUDIT_CONF="$tmp/projects.conf" bash "$here/automation-precheck-team-audit-daily.sh" 2>&1)
out=$(cat "$HOME/.local/state/agent-team/self-regression-daily.md")
check 'self-regression-daily.md has the P0 host' has '^- disk \(P0\): alpha is unhealthy'
check 'self-regression-daily.md has the P1 host' has '^- runners \(P1\): beta is unhealthy'
check 'self-regression-daily.md has no free text from the report' hasnt 'PLANTEDSECRET'

# Issues: one for hosts, never a second while it is open, and no host name in a public repo.
rm -f "$tmp/count" "$tmp"/args.* "$tmp"/body.* "$tmp/state.json"
write_report "$fresh" alpha=disk:P0,claude:P1 beta=disk:P1
auto_file --dry-run
check 'a dry run would file it' has '^AUTO-FILE DRY-RUN FILE fleet-health:hosts: .*labels=P0,ready-for-agent'
check 'a dry run creates nothing' test ! -e "$tmp/count"
auto_file
check 'unhealthy hosts are filed as one issue' has '^AUTO-FILE FILED fleet-health:hosts: '
write_report "$fresh" beta=runners:P1,disk:P1
auto_file
check 'the next day it is a duplicate, also with other hosts and checks' has '^AUTO-FILE DEDUP fleet-health:hosts: already open as #1'
rm "$report"; auto_file
check 'a missing report is its own issue' has '^AUTO-FILE FILED fleet-health:report: '
check 'two issues in all' test "$(cat "$tmp/count")" -eq 2
out=$(cat "$tmp"/args.* "$tmp"/body.*)
check 'the issue counts hosts per check' has '^disk \(P0\): unhealthy on 1 fleet host'
check 'no issue names a host or holds report text' hasnt 'alpha|beta|PLANTEDSECRET'

# Where the report is expected: only with fleet hosts in the config, and never with live checks off.
unset TEAM_AUDIT_FLEET_HEALTH_JSON
audit; check 'live checks off skips it' has '^WARN fleet-health: skipped'
fleet_audit() { # <fleet-watch config text>
  echo "$1" > "$tmp/fw.json"
  out=$(FLEET_WATCH_CONFIG="$tmp/fw.json" TEAM_AUDIT_SKIP_LIVE_CHECKS=0 TEAM_AUDIT_SLA_SNAPSHOT="$tmp/clean.json" \
    TEAM_AUDIT_CI_PERF_SNAPSHOT="$tmp/clean.json" TEAM_AUDIT_WRAP_UP_HOSTS='' DOTFILES="$tmp/dot" \
    bash "$here/team-audit.sh" --check --now "$now" "$tmp/dot" 2>&1 | grep fleet-health:)
}
echo '{}' > "$tmp/clean.json"
fleet_audit '{"repo_roots":{}}'; check 'no fleet hosts configured is a warning' has '^WARN fleet-health: no fleet hosts configured'
fleet_audit '{"host_caps":{"alpha":1}}'; check 'a fleet with no report at the default path is a finding' has '^FINDING fleet-health: report missing'
write_report "$fresh" alpha=disk:P1; cp "$report" "$HOME/.local/state/agent-team/fleet-health-daily.json"
fleet_audit '{"host_caps":{"alpha":1}}'; check 'the default path is read' has '^FINDING fleet-health: disk \(P1\): alpha '

printf '%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
