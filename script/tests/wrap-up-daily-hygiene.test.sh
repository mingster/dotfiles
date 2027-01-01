#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# #3511: wrap-up.sh --daily stale Orca daemon prune (every host) and settled worker/task sweep (coordinator host).
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd -P)
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'chmod -R u+rwx "$tmp" 2>/dev/null || true; for _ in 1 2 3 4 5; do rm -rf "$tmp" 2>/dev/null && break; sleep 1; done' EXIT

passed=0
failed=0
check() {
  local label=$1; shift
  if "$@"; then
    echo "ok   $label"
    passed=$((passed + 1))
  else
    echo "FAIL $label" >&2
    failed=$((failed + 1))
  fi
}

mkdir -p "$tmp/bin" "$tmp/home/.claude/state" "$tmp/agent-state" "$tmp/repo/.agents" "$tmp/state" "$tmp/logs"
: > "$tmp/repo/.agents/head-checks.conf"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/noop.sh"
chmod +x "$tmp/noop.sh"

cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'status --json') echo '{"ok":true,"result":{"runtime":{"state":"ready"}}}' ;;
  'repo list --json') jq -n --arg p "$FAKE_DIR/repo" '{ok:true,result:{repos:[{kind:"git",path:$p}]}}' ;;
  *) echo '{"ok":true,"result":{"workers":[],"worktrees":[],"terminals":[],"page":{"hasMore":false}}}' ;;
esac
FAKE
for tool in brew bun; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/$tool"
done
cat > "$tmp/bin/fake-ps" <<'FAKE'
#!/usr/bin/env bash
cat "$FAKE_DIR/ps.txt"
FAKE
cat > "$tmp/bin/fake-launchctl" <<'FAKE'
#!/usr/bin/env bash
case "${1:-}" in
  list)
    cat "$FAKE_DIR/launchctl.txt"
    ;;
  bootout)
    label=${2##*/}
    echo "bootout $2" >> "$FAKE_DIR/launchctl-calls.log"
    grep -Fv "$label" "$FAKE_DIR/launchctl.txt" > "$FAKE_DIR/launchctl.tmp" || true
    mv -f "$FAKE_DIR/launchctl.tmp" "$FAKE_DIR/launchctl.txt"
    ;;
  remove)
    echo "remove $2" >> "$FAKE_DIR/launchctl-calls.log"
    grep -Fv "$2" "$FAKE_DIR/launchctl.txt" > "$FAKE_DIR/launchctl.tmp" || true
    mv -f "$FAKE_DIR/launchctl.tmp" "$FAKE_DIR/launchctl.txt"
    ;;
  *) exit 1 ;;
esac
FAKE
cat > "$tmp/worker-pane-close-stub.sh" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_DIR/pane-close.log"
if [ -n "${FAKE_PANE_CLOSE_SLEEP:-}" ]; then exec sleep "$FAKE_PANE_CLOSE_SLEEP"; fi
exit "${FAKE_PANE_CLOSE_RC:-0}"
FAKE
cat > "$tmp/task-sweep-stub.sh" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_DIR/task-sweep.log"
if [ -n "${FAKE_TASK_SWEEP_SLEEP:-}" ]; then exec sleep "$FAKE_TASK_SWEEP_SLEEP"; fi
exit "${FAKE_TASK_SWEEP_RC:-0}"
FAKE
chmod +x "$tmp/bin/"* "$tmp/worker-pane-close-stub.sh" "$tmp/task-sweep-stub.sh"

export FAKE_DIR="$tmp"
export PATH="$tmp/bin:$PATH"
export HOME="$tmp/home"
export WRAP_UP_ORCA_APP_BIN="$tmp/bin"
export WRAP_UP_EXTRA_BIN=''
export WRAP_UP_WORKSPACES_ROOT="$tmp/workspaces"
export AGENT_STATE_DIR="$tmp/agent-state"
export BOARD_DONE_COORDINATOR_CONF="$tmp/agent-state/coordinator.conf"
export WRAP_UP_SCHEDULED_LOAD_CMD='echo 0.1'
export WRAP_UP_SCHEDULED_CORES_CMD='echo 4'
export WRAP_UP_SCHEDULED_WRAP_UP="$tmp/noop.sh"
export WRAP_UP_WEEKLY_CLEAN="$tmp/noop.sh"
export WRAP_UP_NEXT_PRUNE="$tmp/noop.sh"
export WRAP_UP_GIT_CLEAR="$tmp/noop.sh"
export WRAP_UP_BOARD_DONE="$tmp/noop.sh"
export WRAP_UP_BOARD_CLEAN="$tmp/noop.sh"
export WRAP_UP_LOW_DISK_GB=0
export WRAP_UP_STATE_DIR="$tmp/state"
export WRAP_UP_DAILY_LOG="$tmp/logs/daily.log"
export WORKER_PANE_CLOSE="$tmp/worker-pane-close-stub.sh"
export WRAP_UP_TASK_SWEEP="$tmp/task-sweep-stub.sh"
export WRAP_UP_FLEET_WATCH_CONFIG="$tmp/home/.claude/state/fleet-watch-elon.json"
export FLEET_PROBE_OS=Darwin
export FLEET_PROBE_PS_CMD="$tmp/bin/fake-ps"
export FLEET_PROBE_LAUNCHCTL_CMD="$tmp/bin/fake-launchctl"
export FLEET_ORCA_SUPPORT_DIR="$tmp/orca-support"

setup_orca_fixture() {
  rm -rf "$FLEET_ORCA_SUPPORT_DIR" "$tmp/launchctl-calls.log"
  mkdir -p \
    "$FLEET_ORCA_SUPPORT_DIR/daemon" \
    "$FLEET_ORCA_SUPPORT_DIR/daemon-host/macos/terminal-host-old" \
    "$FLEET_ORCA_SUPPORT_DIR/daemon-host/macos/terminal-host-new"
  : > "$FLEET_ORCA_SUPPORT_DIR/daemon/daemon-v1.sock"
  printf '{"run":"old"}\n' > "$FLEET_ORCA_SUPPORT_DIR/daemon/daemon-v1.automatic-work-run.json"
  printf '{"pid":200}\n' > "$FLEET_ORCA_SUPPORT_DIR/daemon/daemon-v2.pid"
  touch -t 202601010000 "$FLEET_ORCA_SUPPORT_DIR/daemon-host/macos/terminal-host-old"
  cat > "$tmp/ps.txt" <<EOF
    1     0 /sbin/launchd
  200     1 $FLEET_ORCA_SUPPORT_DIR/daemon-host/macos/terminal-host-new/Contents/MacOS/Orca Agents
  201     1 $FLEET_ORCA_SUPPORT_DIR/daemon-host/macos/terminal-host-new/bin/orca-terminal-host
EOF
  cat > "$tmp/launchctl.txt" <<'EOF'
PID	Status	Label
200	0	com.stablyai.orca.terminal.abc.v2
-	0	com.stablyai.orca.terminal.abc.v1
EOF
}

reset_logs() {
  rm -f "$tmp/logs/daily.log" "$tmp/logs/daily-detail.log" \
    "$tmp/pane-close.log" "$tmp/task-sweep.log" "$tmp/launchctl-calls.log" \
    "$tmp/state/wrap-up-daily.failures" "$tmp/state/wrap-up-daily.deferred" \
    "$tmp/out"
}

host_name=$(hostname -s 2>/dev/null || uname -n | cut -d. -f1)
runs_json='{"runs":[{"id":"run_one"},{"id":"run_two"},{"id":"run_one"},{"id":"-bad"}]}'

# --- 1. Non-coordinator host: --daily --dry-run ---
printf 'coordinator other-host\n' > "$BOARD_DONE_COORDINATOR_CONF"
printf '%s\n' "$runs_json" > "$WRAP_UP_FLEET_WATCH_CONFIG"
setup_orca_fixture
reset_logs
rc=0
bash "$root/script/wrap-up.sh" --daily --dry-run > "$tmp/out" 2>&1 || rc=$?
check 'non-coord dry-run exits 0' test "$rc" -eq 0
check 'non-coord dry-run reports stale counts' grep -Fq 'orca-daemon: dry-run would_prune=4 (launchd=1 files=2 folders=1' "$tmp/out"
check 'non-coord dry-run logs orca_daemon=would_prune(4)' grep -Fq 'orca_daemon=would_prune(4)' "$tmp/logs/daily.log"
check 'non-coord dry-run calls no launchctl bootout' test ! -e "$tmp/launchctl-calls.log"
check 'non-coord dry-run keeps stale daemon-v1.sock' test -e "$FLEET_ORCA_SUPPORT_DIR/daemon/daemon-v1.sock"
check 'non-coord dry-run keeps stale daemon-v1 json' test -e "$FLEET_ORCA_SUPPORT_DIR/daemon/daemon-v1.automatic-work-run.json"
check 'non-coord dry-run keeps unused terminal-host-old' test -d "$FLEET_ORCA_SUPPORT_DIR/daemon-host/macos/terminal-host-old"
check 'non-coord dry-run skips worker-pane-close' test ! -e "$tmp/pane-close.log"
check 'non-coord dry-run skips task-sweep' test ! -e "$tmp/task-sweep.log"

# --- 2. Non-coordinator host: --daily --apply ---
setup_orca_fixture
reset_logs
rc=0
bash "$root/script/wrap-up.sh" --daily --apply > "$tmp/out" 2>&1 || rc=$?
check 'non-coord apply exits 0' test "$rc" -eq 0
check 'non-coord apply logs pruned counts' grep -Fq 'orca-daemon: pruned=4 (launchd=1 files=2 folders=1)' "$tmp/logs/daily-detail.log"
check 'non-coord apply logs orca_daemon=pruned(4)' grep -Fq 'orca_daemon=pruned(4)' "$tmp/logs/daily.log"
check 'non-coord apply boots out stale launchd job' grep -Fq 'com.stablyai.orca.terminal.abc.v1' "$tmp/launchctl-calls.log"
check 'non-coord apply removes stale daemon-v1.sock' test ! -e "$FLEET_ORCA_SUPPORT_DIR/daemon/daemon-v1.sock"
check 'non-coord apply removes stale daemon-v1 json' test ! -e "$FLEET_ORCA_SUPPORT_DIR/daemon/daemon-v1.automatic-work-run.json"
check 'non-coord apply removes unused terminal-host-old' test ! -e "$FLEET_ORCA_SUPPORT_DIR/daemon-host/macos/terminal-host-old"
check 'non-coord apply keeps live terminal-host-new' test -d "$FLEET_ORCA_SUPPORT_DIR/daemon-host/macos/terminal-host-new"
check 'non-coord apply keeps live daemon-v2.pid' test -e "$FLEET_ORCA_SUPPORT_DIR/daemon/daemon-v2.pid"
check 'non-coord apply skips worker-pane-close' test ! -e "$tmp/pane-close.log"
check 'non-coord apply skips task-sweep' test ! -e "$tmp/task-sweep.log"

# --- 3. Coordinator host: --daily --dry-run ---
printf 'coordinator %s\n' "$host_name" > "$BOARD_DONE_COORDINATOR_CONF"
printf '%s\n' "$runs_json" > "$WRAP_UP_FLEET_WATCH_CONFIG"
setup_orca_fixture
reset_logs
rc=0
bash "$root/script/wrap-up.sh" --daily --dry-run > "$tmp/out" 2>&1 || rc=$?
check 'coord dry-run exits 0' test "$rc" -eq 0
check 'coord dry-run keeps stale daemon-v1.sock' test -e "$FLEET_ORCA_SUPPORT_DIR/daemon/daemon-v1.sock"
check 'coord dry-run calls no launchctl bootout' test ! -e "$tmp/launchctl-calls.log"
check 'coord dry-run skips worker-pane-close' test ! -e "$tmp/pane-close.log"
check 'coord dry-run logs skipped worker-pane-close' grep -Fq '[dry-run] worker-pane-close --sweep-settled run_one' "$tmp/out"
check 'coord dry-run runs task-sweep without --apply for run_one' grep -Fxq -- '--run run_one' "$tmp/task-sweep.log"
check 'coord dry-run runs task-sweep without --apply for run_two' grep -Fxq -- '--run run_two' "$tmp/task-sweep.log"
check 'coord dry-run never passes --apply to task-sweep' bash -c '! grep -Fq -- --apply "$1"' _ "$tmp/task-sweep.log"
check 'coord dry-run deduplicates run_one' test "$(grep -c '^--run run_one$' "$tmp/task-sweep.log")" -eq 1
check 'coord dry-run rejects invalid -bad run id' bash -c '! grep -Fq -- "-bad" "$1"' _ "$tmp/task-sweep.log"
check 'coord dry-run logs rejected run id' grep -Fq 'rejected (-bad)' "$tmp/logs/daily.log"

# --- 4. Coordinator host: --daily --apply ---
setup_orca_fixture
reset_logs
rc=0
bash "$root/script/wrap-up.sh" --daily --apply > "$tmp/out" 2>&1 || rc=$?
check 'coord apply exits 0' test "$rc" -eq 0
check 'coord apply prunes stale daemon-v1.sock' test ! -e "$FLEET_ORCA_SUPPORT_DIR/daemon/daemon-v1.sock"
check 'coord apply sweeps settled panes for run_one' grep -Fxq -- '--sweep-settled run_one' "$tmp/pane-close.log"
check 'coord apply sweeps settled panes for run_two' grep -Fxq -- '--sweep-settled run_two' "$tmp/pane-close.log"
check 'coord apply deduplicates pane-close run_one' test "$(grep -c '^--sweep-settled run_one$' "$tmp/pane-close.log")" -eq 1
check 'coord apply runs task-sweep --apply for run_one' grep -Fxq -- '--run run_one --apply' "$tmp/task-sweep.log"
check 'coord apply runs task-sweep --apply for run_two' grep -Fxq -- '--run run_two --apply' "$tmp/task-sweep.log"
check 'coord apply logs coordinator_sweep=2run(s)' grep -Fq 'coordinator_sweep=2run(s)' "$tmp/logs/daily.log"

# --- 5. Negative paths: missing/unreadable/invalid/empty fleet-watch-elon.json ---
setup_orca_fixture
reset_logs
rc=0
WRAP_UP_FLEET_WATCH_CONFIG="$tmp/missing-fleet-watch.json" \
  bash "$root/script/wrap-up.sh" --daily --apply > "$tmp/out" 2>&1 || rc=$?
check 'missing config exits 0' test "$rc" -eq 0
check 'missing config defers coordinator sweep' grep -Fq 'deferred=' "$tmp/logs/daily.log"
check 'missing config skips pane-close and task-sweep' bash -c '! test -e "$1" && ! test -e "$2"' _ "$tmp/pane-close.log" "$tmp/task-sweep.log"

if [ "$(id -u)" -ne 0 ]; then
  unreadable="$tmp/unreadable-fleet-watch.json"
  printf '%s\n' "$runs_json" > "$unreadable"
  chmod 000 "$unreadable"
  setup_orca_fixture
  reset_logs
  rc=0
  WRAP_UP_FLEET_WATCH_CONFIG="$unreadable" \
    bash "$root/script/wrap-up.sh" --daily --apply > "$tmp/out" 2>&1 || rc=$?
  chmod 600 "$unreadable"
  check 'unreadable config exits 0' test "$rc" -eq 0
  check 'unreadable config logs unreadable' grep -Fq 'unreadable' "$tmp/logs/daily.log"
  check 'unreadable config skips sweep scripts' bash -c '! test -e "$1" && ! test -e "$2"' _ "$tmp/pane-close.log" "$tmp/task-sweep.log"
fi

printf '{broken json\n' > "$tmp/bad-fleet-watch.json"
setup_orca_fixture
reset_logs
rc=0
WRAP_UP_FLEET_WATCH_CONFIG="$tmp/bad-fleet-watch.json" \
  bash "$root/script/wrap-up.sh" --daily --apply > "$tmp/out" 2>&1 || rc=$?
check 'invalid JSON config exits 0' test "$rc" -eq 0
check 'invalid JSON logs invalid' grep -Fq 'invalid fleet-watch-elon.json' "$tmp/logs/daily.log"
check 'invalid JSON skips sweep scripts' bash -c '! test -e "$1" && ! test -e "$2"' _ "$tmp/pane-close.log" "$tmp/task-sweep.log"

printf '{"runs":[]}\n' > "$tmp/empty-fleet-watch.json"
setup_orca_fixture
reset_logs
rc=0
WRAP_UP_FLEET_WATCH_CONFIG="$tmp/empty-fleet-watch.json" \
  bash "$root/script/wrap-up.sh" --daily --apply > "$tmp/out" 2>&1 || rc=$?
check 'empty runs config exits 0' test "$rc" -eq 0
check 'empty runs logs no active run ids' grep -Fq 'no active run ids' "$tmp/logs/daily.log"
check 'empty runs skips sweep scripts' bash -c '! test -e "$1" && ! test -e "$2"' _ "$tmp/pane-close.log" "$tmp/task-sweep.log"

# --- 6. Negative paths: missing lib/orca-daemon.sh and daemon timeout ---
reset_logs
rc=0
WRAP_UP_ORCA_DAEMON_LIB="$tmp/no-orca-daemon.sh" \
  bash "$root/script/wrap-up.sh" --daily --apply > "$tmp/out" 2>&1 || rc=$?
check 'missing orca-daemon.sh exits 0' test "$rc" -eq 0
check 'missing orca-daemon.sh logs skip and deferred' bash -c 'grep -Fq "missing orca-daemon.sh" "$1" && grep -Fq "orca_daemon=skipped" "$1"' _ "$tmp/logs/daily.log"

printf 'orca_prune() { sleep 5; }\norca_report() { sleep 5; }\n' > "$tmp/slow-orca-daemon.sh"
reset_logs
rc=0
WRAP_UP_ORCA_DAEMON_LIB="$tmp/slow-orca-daemon.sh" WRAP_UP_ORCA_DAEMON_LIMIT=1 \
  bash "$root/script/wrap-up.sh" --daily --apply > "$tmp/out" 2>&1 || rc=$?
check 'timed out orca-daemon exits 0' test "$rc" -eq 0
check 'timed out orca-daemon logs timeout and deferred' bash -c 'grep -Fq "orca_daemon=timeout" "$1" && grep -Fq "timed out" "$1"' _ "$tmp/logs/daily.log"

# --- 7. Negative paths: sweep timeout, sweep failure, and tight WRAP_UP_DAILY_PRECHECK_TIMEOUT ---
printf '{"runs":[{"id":"run_slow"}]}\n' > "$WRAP_UP_FLEET_WATCH_CONFIG"
setup_orca_fixture
reset_logs
rc=0
FAKE_PANE_CLOSE_RC=124 FAKE_TASK_SWEEP_RC=1 \
  bash "$root/script/wrap-up.sh" --daily --apply > "$tmp/out" 2>&1 || rc=$?
check 'sweep timeout/failure exits 0' test "$rc" -eq 0
check 'pane-close timeout logged and deferred' bash -c 'grep -Fq "worker-pane-close(run_slow) exit 124" "$1" && grep -Fq "worker-pane-close(run_slow) timed out" "$1"' _ "$tmp/logs/daily.log"
check 'task-sweep failure logged without failing round' bash -c 'grep -Fq "task-sweep(run_slow) exit 1" "$1" && grep -Fq "round ok:" "$1"' _ "$tmp/logs/daily.log"

# Budget spent before coordinator sweep: step_limit < 10 skips both sweep calls and records deferral.
setup_orca_fixture
reset_logs
rc=0
WRAP_UP_DAILY_PRECHECK_TIMEOUT=10 WRAP_UP_SCHEDULED_KILL_GRACE=5 \
  bash "$root/script/wrap-up.sh" --daily --apply > "$tmp/out" 2>&1 || rc=$?
check 'tight precheck budget exits 0' test "$rc" -eq 0
check 'tight precheck budget skips sweep scripts' bash -c '! test -e "$1" && ! test -e "$2"' _ "$tmp/pane-close.log" "$tmp/task-sweep.log"
check 'tight precheck budget records deferral' grep -Fq 'round budget spent' "$tmp/logs/daily.log"

echo "wrap-up-daily-hygiene: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
