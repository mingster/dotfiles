#!/usr/bin/env bash
# Tests for check-local-network.sh and its two callers, worker-startup.sh placement and fleet-watch.py (#3051).
# The probes, Orca and the OS name are stubs. No LAN host is contacted: the one real connect goes to 127.0.0.1.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
setup_shard_fixtures
set +e
check_script="$here/../check-local-network.sh"
unset AGENT_STATE_DIR
export FLEET_PULL_CONFIG="$tmp/lan.json" LAN_CHECK_OS=Darwin LAN_CHECK_SLEEP=0
want_line() { echo "local-network-tcc: host=$1 needs System Settings -> Privacy & Security -> Local Network toggle"; }
me=$(hostname -s | tr '[:upper:]' '[:lower:]')

check() { # <label> <command...>
  local label=$1; shift
  if "$@"; then ok; else bad "$label: $(cat "$tmp/lan.out" "$tmp/lan.err")"; fi
}
run() { bash "$check_script" "$@" >"$tmp/lan.out" 2>"$tmp/lan.err"; ec=$?; }
endpoints() { printf '{"repos": [], "lan_endpoints": %s}\n' "$1" >"$FLEET_PULL_CONFIG"; }

# --- the verdict: connect answers come from connect-answers, one line per call, the last one repeating ---
cat >"$tmp/connect" <<EOF
#!/bin/sh
echo "\$1:\$2" >>"$tmp/connect-calls"
head -1 "$tmp/connect-answers"
[ "\$(wc -l <"$tmp/connect-answers")" -le 1 ] || { sed 1d "$tmp/connect-answers" >"$tmp/a"; mv "$tmp/a" "$tmp/connect-answers"; }
EOF
printf '#!/bin/sh\nexit "$(cat "%s")"\n' "$tmp/nc-exit" >"$tmp/nc"
chmod +x "$tmp/connect" "$tmp/nc"
export LAN_CHECK_CONNECT="$tmp/connect" LAN_CHECK_NC="$tmp/nc"
probe() { # <nc exit> <connect answer>...
  echo "$1" >"$tmp/nc-exit"; shift
  printf '%s\n' "$@" >"$tmp/connect-answers"
  : >"$tmp/connect-calls"
  run
}

rm -f "$FLEET_PULL_CONFIG"; probe 0 EHOSTUNREACH
check "no config file exits 0" [ "$ec" = 0 ]
echo '{"repos": []}' >"$FLEET_PULL_CONFIG"; probe 0 EHOSTUNREACH
check "no lan_endpoints exits 0" [ "$ec" = 0 ]
check "no lan_endpoints probes nothing" [ ! -s "$tmp/connect-calls" ]
endpoints '["192.0.2.10:5432", "db.example:80"]'
probe 0 connected
check "every endpoint connects exits 0" [ "$ec" = 0 ]
check "every endpoint is probed" [ "$(tr '\n' ' ' <"$tmp/connect-calls")" = "192.0.2.10:5432 db.example:80 " ]
probe 0 EHOSTUNREACH
check "the permission fault exits 20" [ "$ec" = 20 ]
check "the permission fault prints the line" [ "$(cat "$tmp/lan.out")" = "$(want_line "$me")" ]
probe 0 connected EHOSTUNREACH
check "the fault on a later endpoint exits 20" [ "$ec" = 20 ]
probe 1 EHOSTUNREACH
check "a host nc cannot reach either is not the fault" [ "$ec" = 1 ]
check "and prints no local-network-tcc line" [ ! -s "$tmp/lan.out" ]
probe 0 EHOSTUNREACH connected
check "a host that woke up between the probes is reachable" [ "$ec" = 0 ]
for word in ECONNREFUSED ETIMEDOUT TimeoutError "no answer"; do
  probe 0 "$word"
  check "$word is not the fault" [ "$ec" = 1 ]
done
LAN_CHECK_OS=Linux probe 0 EHOSTUNREACH
check "Linux exits 0 without a probe" [ "$ec" = 0 -a ! -s "$tmp/connect-calls" ]
for bad_list in '["192.0.2.10"]' '["a b:80"]' '["x;id:80"]' '["-x:80"]' '"192.0.2.10:80"' '[80]'; do
  endpoints "$bad_list"; probe 0 connected
  check "lan_endpoints $bad_list exits 2" [ "$ec" = 2 ]
done
echo '{' >"$FLEET_PULL_CONFIG"; probe 0 connected
check "a config that is not JSON exits 2" [ "$ec" = 2 ]

# --- the real connect, on loopback only ---
real_python=$(dirname "$python3_real")
cat >"$tmp/listen.py" <<'EOF'
import os, socket, sys, time
s = socket.socket()
s.bind(('127.0.0.1', 0))
s.listen(5)
with open(sys.argv[1] + '.new', 'w') as f:
    f.write(str(s.getsockname()[1]))
os.rename(sys.argv[1] + '.new', sys.argv[1])
time.sleep(60)
EOF
"$python3_real" "$tmp/listen.py" "$tmp/port" & listener=$!
for _ in $(seq 50); do [ -s "$tmp/port" ] && break; sleep 0.1; done
port=$(cat "$tmp/port")
case "$real_python" in
  /usr/bin) echo "check-local-network: skip the real connect (no python3 outside /usr/bin)" >&2 ;;
  *)
    (unset LAN_CHECK_CONNECT; PATH="$real_python:/usr/bin:/bin" bash "$check_script" --endpoint "127.0.0.1:$port") >"$tmp/lan.out" 2>"$tmp/lan.err"; ec=$?
    check "a real connect to an open port exits 0" [ "$ec" = 0 ]
    kill "$listener"; wait "$listener" 2>/dev/null
    (unset LAN_CHECK_CONNECT; PATH="$real_python:/usr/bin:/bin" bash "$check_script" --endpoint "127.0.0.1:$port") >"$tmp/lan.out" 2>"$tmp/lan.err"; ec=$?
    check "a real connect to a closed port exits 1" [ "$ec" = 1 ]
    check "a real connect to a closed port names ECONNREFUSED" grep -q ECONNREFUSED "$tmp/lan.err" ;;
esac
kill "$listener" 2>/dev/null

# --- --host: the probe runs in an Orca terminal, which is always closed. Everything else goes to the shared Orca stub. ---
cat >"$tmp/lan-orca" <<EOF
#!/usr/bin/env bash
host=$me
prev=
for a in "\$@"; do [ "\$prev" != --environment ] || host=\$a; prev=\$a; done
case " \$* " in
  *" worktree list "*) echo '{"result":{"worktrees":[{"path":"/w/side","isMainWorktree":false},{"path":"/w/main","isMainWorktree":true}]}}' ;;
  *" --title local-network-check "*)
    echo "create \$host \$*" >>"$tmp/lan-terminals"
    echo '{"result":{"terminal":{"handle":"term_lan"}}}' ;;
  *" terminal read "*" term_lan "*)
    rc=\$(cat "$tmp/lan-rc-\$host" 2>/dev/null)
    echo '{"result":{"terminal":{"tail":["% bash ...; echo LAN_CHECK_RC=\$?"'"\${rc:+,\"LAN_CHECK_RC=\$rc\"}"']}}}' ;;
  *" terminal close "*" term_lan "*) echo "close \$host" >>"$tmp/lan-terminals" ;;
  *) exec "$orca_stub" "\$@" ;;
esac
EOF
chmod +x "$tmp/lan-orca"
endpoints '["192.0.2.10:5432"]'
terminals() { cut -d' ' -f1,2 "$tmp/lan-terminals" 2>/dev/null | tr '\n' ','; }
on_host() { : >"$tmp/lan-terminals"; ORCA_CLI_COMMAND="$tmp/lan-orca" LAN_CHECK_WAIT="${LAN_WAIT:-20}" run --host "$1"; }

echo 20 >"$tmp/lan-rc-mac-b"; on_host mac-b
check "a remote fault exits 20" [ "$ec" = 20 ]
check "a remote fault names the remote host" [ "$(cat "$tmp/lan.out")" = "$(want_line mac-b)" ]
check "the remote terminal is closed" [ "$(terminals)" = "create mac-b,close mac-b," ]
check "the main worktree is used" grep -q 'path:/w/main' "$tmp/lan-terminals"
check "the endpoints go with the command" grep -q -- '--endpoint 192.0.2.10:5432' "$tmp/lan-terminals"
echo 0 >"$tmp/lan-rc-mac-b"; on_host mac-b
check "a clean remote exits 0" [ "$ec" = 0 ]
echo 127 >"$tmp/lan-rc-mac-b"; on_host mac-b
check "a remote without the script gives no verdict" [ "$ec" = 1 ]
rm "$tmp/lan-rc-mac-b"; LAN_WAIT=1 on_host mac-b
check "a remote that never answers gives no verdict" [ "$ec" = 1 ]
check "its terminal is closed too" [ "$(terminals)" = "create mac-b,close mac-b," ]
echo 20 >"$tmp/lan-rc-$me"; on_host "$me"
check "this host is probed in a terminal without --environment" [ "$ec" = 20 ]
check "this host gets no --environment" [ "$(grep -c -- --environment "$tmp/lan-terminals")" = 0 ]
rm "$tmp/lan-rc-$me"
# A caller's timeout sends TERM while the terminal is open.
: >"$tmp/lan-terminals"
ORCA_CLI_COMMAND="$tmp/lan-orca" LAN_CHECK_SLEEP=0.1 bash "$check_script" --host mac-b >"$tmp/lan.out" 2>"$tmp/lan.err" & probe_pid=$!
for _ in $(seq 50); do [ -s "$tmp/lan-terminals" ] && break; sleep 0.1; done
sleep 0.3; kill -TERM "$probe_pid"; wait "$probe_pid"
check "a stopped probe closes its terminal" [ "$(terminals)" = "create mac-b,close mac-b," ]
echo '{"repos": []}' >"$FLEET_PULL_CONFIG"; on_host mac-b
check "no lan_endpoints opens no terminal" [ "$ec" = 0 -a ! -s "$tmp/lan-terminals" ]

# --- worker-startup.sh: placement leaves the host out and picks again ---
cp "$check_script" "$helper_dir/check-local-network.sh"
cp "$here/../agy-signin.py" "$here/../check-issue-overlap.sh" "$helper_dir/"
cat >"$helper_dir/start-remote-worker.sh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/remote-args"
echo '{"ok":true,"result":{"dispatchId":"ctx_r","taskId":"task_r","runId":"run_3051","state":"ready","terminal":"term_r"}}'
EOF
printf '#!/bin/sh\nfor h in mac-a mac-b mac-c; do echo "$h cores=8 load=$(cat "%s/load-$h") 0.5 0.5"; done\n' "$tmp" >"$tmp/lan-load.sh"
chmod +x "$helper_dir/start-remote-worker.sh" "$tmp/lan-load.sh"
echo 0.1 >"$tmp/load-mac-a"; echo 0.1 >"$tmp/load-mac-b"; echo 0.1 >"$tmp/load-mac-c"
recent="$tmp/lan-recent.json"
cat >"$tmp/lan-placement.json" <<EOF
{"local_host": "mac-c", "host_caps": {"mac-a": 4, "mac-b": 4, "mac-c": 0},
 "host_load_ceilings": {"mac-a": 12, "mac-b": 12, "mac-c": 12},
 "worker_placement": {"order": ["mac-a", "mac-b", "mac-c"], "load_sensor": "$tmp/lan-load.sh", "recent_file": "$recent",
   "repos": {"mac-a": {"$clean": "id:r-a"}, "mac-b": {"$clean": "id:r-b"}}}}
EOF
cp "$tmp/lan-placement.json" "$tmp/lan-placement.orig"
printf '{"repos": ["%s"], "lan_endpoints": ["192.0.2.10:5432"]}\n' "$clean" >"$FLEET_PULL_CONFIG"
start() { # <worker-startup args...>
  : >"$tmp/lan-terminals"; : >"$tmp/remote-args"; rm -f "$recent"
  env -u BASH_ENV PATH="$run_path" ORCA_CLI_COMMAND="$tmp/lan-orca" ORCA_STUB_LOG=/dev/null LAN_CHECK_WAIT=2 \
    FLEET_WATCH_CONFIG="$tmp/lan-placement.json" WORKER_PLACEMENT_RECENT_FILE="$recent" PYTHON="$PYTHON" \
    AGY_UNAVAILABLE_STATE="$tmp/lan-agy.json" WORKER_STARTUP_AGY_WAIT=0 WORKER_STARTUP_AGY_SETTLE=0 FLEET_WATCH=1 \
    bash --noprofile --norc "$helper_dir/worker-startup.sh" "$@" >"$tmp/lan.out" 2>"$tmp/lan.err"
  ec=$?
}
real_start() {
  start --run run_3051 --spec "$spec_file" --title "#42|fullstack-dev" --agent claude --model opus --route-override test \
    --from term_coord --name n3051 --repo "path:$clean" "$@"
}
claims() { jq -r '[.. | .host? // empty] | join(",")' "$recent" 2>/dev/null; }

echo 0 >"$tmp/lan-rc-mac-a"; echo 0 >"$tmp/lan-rc-mac-b"
start --pick-host-only --spec "$spec_file" --repo "path:$clean"
check "with no fault placement picks mac-a" grep -q 'worker-placement: host=mac-a' "$tmp/lan.out"
echo 20 >"$tmp/lan-rc-mac-a"
start --pick-host-only --spec "$spec_file" --repo "path:$clean"
check "a host with the fault is skipped" grep -q 'worker-placement: host=mac-b' "$tmp/lan.out"
check "the exact reason is logged" grep -Fxq "$(want_line mac-a)" "$tmp/lan.err"
real_start
check "a real start exits 0" [ "$ec" = 0 ]
check "a real start lands on the other host" grep -q -- '--on mac-b' "$tmp/remote-args"
check "only the other host keeps a claim" [ "$(claims)" = mac-b ]
check "the fleet config is unchanged" cmp -s "$tmp/lan-placement.json" "$tmp/lan-placement.orig"
rm "$tmp/lan-rc-mac-a"
start --pick-host-only --spec "$spec_file" --repo "path:$clean"
check "a host that gives no verdict is not skipped" grep -q 'worker-placement: host=mac-a' "$tmp/lan.out"
echo 20 >"$tmp/lan-rc-mac-a"; echo 20 >"$tmp/lan-rc-mac-b"
real_start
check "with the fault on every host the start is refused" [ "$ec" = 4 ]
check "a refused start starts nothing" [ ! -s "$tmp/remote-args" ]
check "a refused start keeps no claim" [ -z "$(claims)" ]
check "both reasons are logged" [ "$(grep -c '^local-network-tcc: host=mac-[ab] ' "$tmp/lan.err")" = 2 ]
real_start --on mac-a
check "a host named with --on still starts" grep -q -- '--on mac-a' "$tmp/remote-args"
check "and gets the warning line" grep -Fxq "$(want_line mac-a)" "$tmp/lan.err"

# --- fleet-watch.py: one line per host per outage ---
cat >"$tmp/watch.py" <<'EOF'
import importlib.util, sys
from unittest import mock
sys.path.insert(0, sys.argv[2])
import fleet_watch_test_env  # noqa: F401
spec = importlib.util.spec_from_file_location('fleet_watch', sys.argv[1])
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)
config, state, now, calls = {'host_caps': {'mac-a': 4, 'mac-b': 4}}, {}, 1_800_000_000, []
answers = {'mac-a': 20, 'mac-b': 0}


def fake_run(cmd, **_):
    calls.append(cmd[-1])
    code = answers[cmd[-1]]
    return mock.Mock(returncode=code, stdout='local-network-tcc: host=%s needs x\n' % cmd[-1] if code == 20 else '')


def one_pass():
    global now
    now += 300
    return fw.local_network_notices(config, state, now)


with mock.patch.object(fw.subprocess, 'run', side_effect=fake_run):
    assert one_pass() == ['local-network-tcc: host=mac-a needs x'], 'the fault gives one line'
    assert one_pass() == [] and one_pass() == [], 'a clean host and a pass with no host due are silent'
    assert calls == ['mac-a', 'mac-b'], calls
    assert not any(one_pass() for _ in range(24)), 'the same outage is not repeated'
    answers['mac-a'] = 1
    assert not any(one_pass() for _ in range(12))
    answers['mac-a'] = 20
    assert not any(one_pass() for _ in range(12)), 'a pass with no verdict does not re-arm the alert'
    answers['mac-a'] = 0
    assert not any(one_pass() for _ in range(12))
    answers['mac-a'] = 20
    assert sum((one_pass() for _ in range(24)), []) == ['local-network-tcc: host=mac-a needs x'], 'a new outage alerts once'
EOF
"$python3_real" "$tmp/watch.py" "$here/../fleet-watch.py" "$here" >"$tmp/lan.out" 2>"$tmp/lan.err"; ec=$?
check "fleet-watch alerts once per host and outage" [ "$ec" = 0 ]

echo "check-local-network: $pass passed, $fail failed"
[ "$fail" = 0 ]
