#!/usr/bin/env bash
# Tests for worker-startup.sh: forced hosts, the coordinator host budget, and --local-only.
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
export FLEET_WATCH_LOG_PATH
# A claude start pins Claude settings (#2818): never the live Claude config of the shell running these tests.
export CLAUDE_CONFIG_DIR="$tmp/claude-config-unused"
setup_shard_fixtures
setup_remote_fixtures
write_bun_stub
write_thishost_stub
set -e

# Forced --on: load check, --force-host, coordinator host gate, live worker spread
cat >"$tmp/load-forced-hot.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=1.0 1.0 1.0\n'
printf 'host-overflow cores=8 load=9.0 9.0 9.0\n'
EOS
chmod +x "$tmp/load-forced-hot.sh"
forced_start() { # <load script> <--on host> [extra args...] -> sets forced_ec, stderr in $tmp/forced.err
  local load=$1 on=$2; shift 2
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-forced.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="${forced_cfg:-$tmp/fleet-placement.json}" FLEET_LOAD_SCRIPT="$load" \
    bash --noprofile --norc "$script" --run run_forced --spec "$spec_file" --title "${forced_title:-#1|fullstack-dev}" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --on "$on" --name n_forced --repo "path:$rem_app" "$@" 2>"$tmp/forced.err"
  forced_ec=$?
  set -e
}
: >"$tmp/orca-forced.log"
forced_start "$tmp/load-forced-hot.sh" host-overflow
[ "$forced_ec" = 4 ] && ok || bad "forced --on over the limit exits 4 ($forced_ec) $(cat "$tmp/forced.err")"
grep -q 'host-primary' "$tmp/forced.err" && ok || bad "refusal names the alternative host ($(cat "$tmp/forced.err"))"
grep -q 'orchestration worker-start' "$tmp/orca-forced.log" && bad "refused forced start must not reach worker-start" || ok
forced_start "$tmp/load-forced-ok.sh" host-overflow
[ "$forced_ec" = 0 ] && ok || bad "forced --on under the limit passes ($forced_ec) $(cat "$tmp/forced.err")"
forced_start "$tmp/load-forced-hot.sh" host-overflow --force-host "owner asked for this host"
[ "$forced_ec" = 0 ] && ok || bad "--force-host passes over the limit ($forced_ec) $(cat "$tmp/forced.err")"
grep -q 'force-host: owner asked for this host' "$tmp/forced.err" && ok || bad "--force-host logs the reason ($(cat "$tmp/forced.err"))"
# #2505: over twice its limit (load 20 on limit 8), --force-host alone is refused naming the least loaded host.
cat >"$tmp/load-forced-melt.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=1.0 1.0 1.0\n'
printf 'host-overflow cores=8 load=20.0 20.0 20.0\n'
EOS
chmod +x "$tmp/load-forced-melt.sh"
: >"$tmp/orca-forced.log"
forced_start "$tmp/load-forced-melt.sh" host-overflow --force-host "owner asked for this host"
[ "$forced_ec" = 4 ] && ok || bad "--force-host over twice the limit exits 4 ($forced_ec) $(cat "$tmp/forced.err")"
grep -q 'host-primary' "$tmp/forced.err" && ok || bad "2x refusal names the least loaded host ($(cat "$tmp/forced.err"))"
grep -q -- '--owner-named-host' "$tmp/forced.err" && ok || bad "2x refusal hints --owner-named-host ($(cat "$tmp/forced.err"))"
grep -q 'orchestration worker-start' "$tmp/orca-forced.log" && bad "2x refused start must not reach worker-start" || ok
forced_start "$tmp/load-forced-melt.sh" host-overflow --force-host "owner asked" --owner-named-host "owner named this host in chat"
[ "$forced_ec" = 0 ] && ok || bad "--owner-named-host lifts the 2x refusal ($forced_ec) $(cat "$tmp/forced.err")"
grep -q 'owner-named-host: owner named this host in chat' "$tmp/forced.err" && ok || bad "--owner-named-host logs the reason ($(cat "$tmp/forced.err"))"
# Review FAIL: --owner-named-host is not a general force reason. Alone it lifts neither a plain over limit refusal
# nor the over twice one (that still needs --force-host for the load refusal under it).
forced_start "$tmp/load-forced-hot.sh" host-overflow --owner-named-host "owner named this host in chat"
[ "$forced_ec" = 4 ] && ok || bad "--owner-named-host alone does not lift a plain over limit refusal ($forced_ec) $(cat "$tmp/forced.err")"
forced_start "$tmp/load-forced-melt.sh" host-overflow --owner-named-host "owner named this host in chat"
[ "$forced_ec" = 4 ] && ok || bad "--owner-named-host without --force-host stays refused ($forced_ec) $(cat "$tmp/forced.err")"
forced_start "$tmp/load-forced-melt.sh" host-overflow --owner-named-host ""
[ "$forced_ec" = 2 ] && ok || bad "--owner-named-host with an empty reason exits 2 ($forced_ec) $(cat "$tmp/forced.err")"
forced_start "$tmp/load-forced-melt.sh" host-overflow --owner-named-host
[ "$forced_ec" = 2 ] && ok || bad "--owner-named-host with no value exits 2 ($forced_ec) $(cat "$tmp/forced.err")"

# #1756: a release-manager or qa-sdet --on a host outside browser_hosts exits 4 naming browser_hosts; --force-host overrides.
jq '. + {browser_hosts: ["host-primary"]}' "$tmp/fleet-placement.json" >"$tmp/fleet-placement-browser.json"
for bh_title in '#1|release-manager' '#1|qa-sdet'; do
  : >"$tmp/orca-forced.log"
  forced_title=$bh_title forced_cfg="$tmp/fleet-placement-browser.json" forced_start "$tmp/load-forced-ok.sh" host-overflow
  [ "$forced_ec" = 4 ] && ok || bad "$bh_title --on a non-browser host exits 4 ($forced_ec) $(cat "$tmp/forced.err")"
  grep -q 'browser_hosts' "$tmp/forced.err" && ok || bad "$bh_title refusal names browser_hosts ($(cat "$tmp/forced.err"))"
  grep -q 'orchestration worker-start' "$tmp/orca-forced.log" && bad "$bh_title refused start must not reach worker-start" || ok
  forced_title=$bh_title forced_cfg="$tmp/fleet-placement-browser.json" forced_start "$tmp/load-forced-ok.sh" host-overflow --force-host "browser installed by hand"
  [ "$forced_ec" = 0 ] && ok || bad "$bh_title --force-host overrides browser_hosts ($forced_ec) $(cat "$tmp/forced.err")"
  # Review FAIL: --owner-named-host lifts only the over twice mark, never a browser_hosts refusal.
  forced_title=$bh_title forced_cfg="$tmp/fleet-placement-browser.json" forced_start "$tmp/load-forced-ok.sh" host-overflow --owner-named-host "owner named it"
  [ "$forced_ec" = 4 ] && ok || bad "$bh_title --owner-named-host alone does not lift browser_hosts ($forced_ec) $(cat "$tmp/forced.err")"
  # No browser_hosts key: unchanged.
  forced_title=$bh_title forced_start "$tmp/load-forced-ok.sh" host-overflow
  [ "$forced_ec" = 0 ] && ok || bad "$bh_title with no browser_hosts key is unchanged ($forced_ec) $(cat "$tmp/forced.err")"
done
# A role with no browser gate is not held to browser_hosts.
forced_title='#1|fullstack-dev' forced_cfg="$tmp/fleet-placement-browser.json" forced_start "$tmp/load-forced-ok.sh" host-overflow
[ "$forced_ec" = 0 ] && ok || bad "fullstack-dev is not held to browser_hosts ($forced_ec) $(cat "$tmp/forced.err")"

# #2229: the coordinator host takes work by workload (5 small or 1 heavy job), not by a fixed refusal. No reason is needed.
forced_start "$tmp/load-forced-ok.sh" thishost
[ "$forced_ec" = 0 ] && ok || bad "coordinator host with room takes a start without a reason ($forced_ec) $(cat "$tmp/forced.err")"
forced_start "$tmp/load-forced-ok.sh" thishost --force-host because
[ "$forced_ec" = 0 ] && ok || bad "coordinator host with any reason and room passes ($forced_ec) $(cat "$tmp/forced.err")"
forced_start "$tmp/load-forced-ok.sh" thishost --force-host line-desktop
[ "$forced_ec" = 0 ] && ok || bad "coordinator host with an allowed reason passes ($forced_ec) $(cat "$tmp/forced.err")"
grep -q 'refused forced host=thishost (the coordinator host)' "$tmp/forced.err" && bad "the old fixed coordinator refusal is gone ($(cat "$tmp/forced.err"))" || ok
# Over budget on the coordinator host exits 4: five recent small starts, then a heavy-free 6th small job.
now_s=$(date +%s)
printf '{"starts":[%s]}\n' "$(for i in 1 2 3 4 5; do printf '{"host":"thishost","at":%s},' "$now_s"; done | sed 's/,$//')" >"$tmp/recent-2229.json"
WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2229.json" forced_start "$tmp/load-forced-ok.sh" thishost
[ "$forced_ec" = 4 ] && grep -q '5 small jobs' "$tmp/forced.err" && ok || bad "6th small job on the coordinator host exits 4 ($forced_ec) $(cat "$tmp/forced.err")"
WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2229.json" forced_start "$tmp/load-forced-ok.sh" thishost --force-host because
[ "$forced_ec" = 0 ] && ok || bad "--force-host lifts the 5 small job limit ($forced_ec) $(cat "$tmp/forced.err")"
# --force-host never lifts the heavy rule: a heavy claim on the host holds even with a reason.
printf '{"starts":[{"host":"thishost","at":%s,"heavy":true}]}\n' "$now_s" >"$tmp/recent-2229.json"
WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2229.json" forced_start "$tmp/load-forced-ok.sh" thishost --force-host because
[ "$forced_ec" = 4 ] && grep -q 'does not lift the heavy rule' "$tmp/forced.err" && ok || bad "--force-host does not lift the heavy rule ($forced_ec) $(cat "$tmp/forced.err")"
grep -q 'worker-startup: live workers' "$tmp/forced.err" && ok || bad "start prints the live worker spread ($(cat "$tmp/forced.err"))"

# No --on: still goes through placement
: >"$tmp/orca-noon.log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-noon.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-forced-ok.sh" \
  bash --noprofile --norc "$script" --run run_noon --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n_noon --repo "path:$clean" >"$tmp/noon.out" 2>"$tmp/noon.err"
set -e
grep -q 'worker-placement: host=' "$tmp/noon.err" "$tmp/noon.out" && ok || bad "no --on goes through placement ($(cat "$tmp/noon.err"))"

# --force-host REASON picks the mapped host without --on
: >"$tmp/orca-reason.log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-reason.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-reasons.json" FLEET_LOAD_SCRIPT="$tmp/load-forced-ok.sh" \
  bash --noprofile --norc "$script" --run run_reason --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --force-host chrome-dev --name n_reason --repo "path:$rem_app" 2>"$tmp/reason.err"
ec_reason=$?
set -e
[ "$ec_reason" = 0 ] && ok || bad "--force-host chrome-dev without --on exits 0 ($ec_reason) $(cat "$tmp/reason.err")"
grep -q 'reason chrome-dev -> host=host-overflow' "$tmp/reason.err" && ok || bad "reason names the mapped host ($(cat "$tmp/reason.err"))"
grep -q 'worker-placement: host=' "$tmp/reason.err" && bad "reason start must not run placement" || ok

# #2699: --local-only, and --force-host host-file without --on, stay on this host and never consult the reason map.
local_start() { # <label> <worker-startup args...>; sets lo_ec; logs in $tmp/orca-local.log and $tmp/local.err
  shift
  : >"$tmp/orca-local.log"
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-local.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="$tmp/fleet-reasons.json" FLEET_LOAD_SCRIPT="$tmp/load-forced-ok.sh" \
    WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2699.json" \
    bash --noprofile --norc "$script" --run run_local --spec "$spec_file" --title "#1|fullstack-dev" --agent claude \
    --model claude-sonnet-5-5-medium --from term_coord --name n_local --repo "path:$clean" "$@" 2>"$tmp/local.err"
  lo_ec=$?
  set -e
}
for lo_case in "--local-only" "--force-host host-file" "--local-only --force-host chrome-dev" "--local-only --on thishost"; do
  # shellcheck disable=SC2086
  local_start "$lo_case" $lo_case
  [ "$lo_ec" = 0 ] && ok || bad "2699 $lo_case exits 0 ($lo_ec) $(cat "$tmp/local.err")"
  grep -q 'orchestration worker-start' "$tmp/orca-local.log" && ok || bad "2699 $lo_case reaches worker-start"
  grep -q -- '--environment' "$tmp/orca-local.log" && bad "2699 $lo_case must stay local ($(cat "$tmp/orca-local.log"))" || ok
  grep -Eq 'worker-placement: (host=|reason )' "$tmp/local.err" && bad "2699 $lo_case must not place ($(cat "$tmp/local.err"))" || ok
done
local_start "conflict" --local-only --on host-overflow
[ "$lo_ec" = 2 ] && ok || bad "2699 --local-only --on <remote> exits 2 ($lo_ec) $(cat "$tmp/local.err")"
grep -q -- '--local-only conflicts with --on host-overflow' "$tmp/local.err" && ok || bad "2699 conflict message ($(cat "$tmp/local.err"))"
[ ! -s "$tmp/orca-local.log" ] && ok || bad "2699 conflict must not reach orca ($(cat "$tmp/orca-local.log"))"

echo "worker-startup-forced-host: $pass passed, $fail failed"
[ "$fail" = 0 ]
