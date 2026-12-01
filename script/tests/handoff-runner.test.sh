#!/usr/bin/env bash
# #2243: handoff-runner.sh runs a queued start once, drops a duplicate with a log line, and runs one loop at a time.
# Temp queue, log and stub start commands; the real worker-startup.sh is never called.
set -uo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
# shellcheck source=lib/asdf-pin.sh
. "$root/script/tests/lib/asdf-pin.sh"
runner="$root/script/handoff-runner.sh"
work=$(mktemp -d)
# Every runner this test starts runs in its own session (see grouped), so cleanup kills the whole group:
# the loop and the sleep it waits in, which a kill of the loop pid alone would leave behind.
grouped() { # <command words>...: run the command as the leader of a new session; record its group id
  python3 -c 'import os, sys; os.setsid(); open(sys.argv[1], "a").write("%d\n" % os.getpid()); os.execvp(sys.argv[2], sys.argv[2:])' "$work/pgids" "$@"
}
kill_groups() {
  local g
  for g in $(cat "$work/pgids" 2>/dev/null); do kill -TERM -- "-$g" 2>/dev/null; done
}
cleanup() {
  kill_groups
  rm -rf "$work"
}
trap cleanup EXIT
export HANDOFF_QUEUE_FILE="$work/q.jsonl" HANDOFF_RUNNER_LOG="$work/runner.log" HANDOFF_RUNNER_INTERVAL=1
pass=0 fail=0
ok_if() { # <name> <exit code>
  if [ "$2" = 0 ]; then pass=$((pass + 1)); echo "ok   $1"; else fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/     /' "$work/runner.log" 2>/dev/null; fi
}

# Stub starts: one records its call and FLEET_WATCH, one refuses as refuse_live_duplicate does.
cat >"$work/start.sh" <<'STUB'
#!/usr/bin/env bash
echo "$* FLEET_WATCH=${FLEET_WATCH:-}" >>"$(dirname "$0")/calls"
STUB
cat >"$work/dup.sh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$(dirname "$0")/dup-calls"
echo "worker-startup: refused: o/r#8 already has live qa-sdet worker ctx_v" >&2
exit 2
STUB
chmod +x "$work/start.sh" "$work/dup.sh"
entry() { # <key> <command words>...
  local key=$1; shift
  python3 -c 'import json, sys; print(json.dumps({"key": sys.argv[1], "kind": "verifier", "command": sys.argv[2:]}))' "$key" "$@"
}

entry 'verifier|o/r#7' "$work/start.sh" --title '#7|qa-sdet' --spec old >>"$work/q.jsonl"
entry 'verifier|o/r#7' "$work/start.sh" --title '#7|qa-sdet' --spec new >>"$work/q.jsonl"
entry 'verifier|o/r#8' "$work/dup.sh" --title '#8|qa-sdet' >>"$work/q.jsonl"
bash "$runner" --once >/dev/null
[ "$(wc -l <"$work/calls" | tr -d ' ')" = 1 ] && grep -q -- '--spec new FLEET_WATCH=1' "$work/calls"
ok_if "a queued verifier command runs once, the newest per key, with FLEET_WATCH=1" $?
grep -q 'key=verifier|o/r#7 exit=0 result=started' "$work/runner.log"; ok_if "the started entry is logged with its exit code" $?
grep -q 'key=verifier|o/r#8 exit=2 result=duplicate .*already has live qa-sdet' "$work/runner.log"
ok_if "a command for a PR with a live verifier is dropped with a log line" $?
[ ! -e "$work/q.jsonl" ] && [ ! -e "$work/q.jsonl.claimed" ]; ok_if "each entry it ran is removed" $?
bash "$runner" --once >/dev/null
[ "$(wc -l <"$work/calls" | tr -d ' ')" = 1 ] && [ "$(wc -l <"$work/dup-calls" | tr -d ' ')" = 1 ]; ok_if "a second run runs nothing again" $?

cat >"$work/cap.sh" <<'STUB'
#!/usr/bin/env bash
exit 4
STUB
chmod +x "$work/cap.sh"
entry 'issue|o/r#9' "$work/cap.sh" >>"$work/q.jsonl"
bash "$runner" --once >/dev/null
grep -q 'key=issue|o/r#9 exit=4 result=deferred' "$work/runner.log"; ok_if "a cap refusal is logged as deferred" $?

# One loop at a time; a stale pid file is replaced.
unset ORCA_TERMINAL_HANDLE
pidof_file() { cut -d' ' -f1 "$work/q.jsonl.runner.pid" 2>/dev/null; }
echo 999999 >"$work/q.jsonl.runner.pid"
first=$(grouped bash "$runner" --start); rc1=$?
pid=$(pidof_file)
[ "$rc1" = 0 ] && [ "$pid" != 999999 ] && grep -q "started pid $pid" <<<"$first"; ok_if "a stale pid file is replaced by a new loop" $?
second=$(grouped bash "$runner" --start); rc2=$?
[ "$rc2" = 0 ] && grep -q "running pid $pid" <<<"$second" && [ "$(pidof_file)" = "$pid" ]
ok_if "a second start exits without a second loop" $?
bash "$runner" --loop | grep -q "already running pid $pid"; ok_if "a second loop exits at once" $?
loops=$(pgrep -f "$runner --loop" | grep -c -x "$pid")
[ "$loops" = 1 ] && [ "$(pidof_file)" = "$pid" ]; ok_if "exactly one loop process" $?

entry 'verifier|o/r#10' "$work/start.sh" --title '#10|qa-sdet' >>"$work/q.jsonl"
for _ in $(seq 1 50); do grep -q 'o/r#10' "$work/runner.log" 2>/dev/null && break; sleep 0.1; done
grep -q 'key=verifier|o/r#10 exit=0 result=started' "$work/runner.log"; ok_if "the loop polls the queue and runs a new entry" $?
bash "$runner" --status | grep -q "running pid $pid"; ok_if "status names the live loop" $?

# A coordinator takeover (#2233): --start from another terminal replaces the loop, so starts carry the new --from handle.
third=$(ORCA_TERMINAL_HANDLE=term_new grouped bash "$runner" --start)
new_pid=$(pidof_file)
[ "$new_pid" != "$pid" ] && ! kill -0 "$pid" 2>/dev/null && grep -q "replaced pid $pid" <<<"$third" \
  && [ "$(cut -d' ' -f2 "$work/q.jsonl.runner.pid")" = term_new ]
ok_if "a start from a new coordinator terminal replaces the old loop" $?
pid=$new_pid
ORCA_TERMINAL_HANDLE=term_new grouped bash "$runner" --start | grep -q "running pid $pid"; ok_if "the same terminal keeps the loop" $?
kill "$pid"; for _ in $(seq 1 30); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
bash "$runner" --status >/dev/null; [ $? = 1 ]; ok_if "status reports not running after the loop stops" $?

# elon-startup.sh section 6 starts the runner and reports it; a second startup keeps the one loop.
fx="$work/fx"
mkdir -p "$fx/bin" "$fx/script" "$fx/home/.claude/state" "$fx/cwd" "$fx/agent-team"
cp "$root/script/elon-startup.sh" "$root/script/handoff-runner.sh" "$fx/script/"
printf '#!/usr/bin/env bash\n[ "${1:-}" = -s ] && echo coordinator-a || echo coordinator-a.local\n' >"$fx/bin/hostname"
printf '#!/usr/bin/env bash\necho load-stub\n' >"$fx/home/.claude/state/fleet-load.sh"
printf 'print("[]")\n' >"$fx/script/usage-gate.py"
printf '#!/usr/bin/env bash\necho "fleet-watch: enabled"\n' >"$fx/script/fw-status.sh"
chmod +x "$fx/bin/hostname" "$fx/home/.claude/state/fleet-load.sh" "$fx/script/fw-status.sh"
echo '{"hosts":[],"repos":[]}' >"$fx/fleet.json"
echo '{"runs":[{"id":"run_test_1"}]}' >"$fx/home/.claude/state/fleet-watch-elon.json"
# shellcheck source=lib/git-identity.sh
. "$root/script/tests/lib/git-identity.sh"
use_test_git_identity "$fx"
git init -q --bare -b main "$fx/origin.git"
git clone -q "$fx/origin.git" "$fx/seed" 2>/dev/null
printf 'coordinator coordinator-a\n' >"$fx/seed/coordinator.conf"
git -C "$fx/seed" add -A
git -C "$fx/seed" commit -qm init
git -C "$fx/seed" push -q origin HEAD:main
git clone -q "$fx/origin.git" "$fx/state" 2>/dev/null
echo .sync-ok >>"$fx/state/.git/info/exclude"
touch "$fx/state/.sync-ok"
startup() {
  (cd "$fx/cwd" && grouped env -u ORCA_TERMINAL_HANDLE -u ORCA_CLI_COMMAND HOME="$fx/home" PATH="$fx/bin:$PATH" \
    AGENT_STATE_DIR="$fx/state" ELON_STATE_DIR="$fx/agent-team" FLEET_AUTOMATION_STATUS_CMD="$fx/script/fw-status.sh" \
    FLEET_PULL_CONFIG="$fx/fleet.json" GIT_TERMINAL_PROMPT=0 bash "$fx/script/elon-startup.sh" --no-pull 2>&1)
}
out1=$(startup)
grep -q "job handoff runner: started pid" <<<"$out1"; ok_if "elon-startup starts the runner and reports it" $?
fx_pid=$(pidof_file)
out2=$(startup)
grep -q "job handoff runner: running pid $fx_pid" <<<"$out2" && ! grep -q "PROBLEM handoff" <<<"$out2"
ok_if "a second elon-startup keeps the one runner" $?
kill "$fx_pid" 2>/dev/null

# Cleanup leaves no child: a loop waiting in its sleep dies with its group, and no process of the group remains.
gq="$work/gq"; mkdir -p "$gq"
HANDOFF_QUEUE_FILE="$gq/q.jsonl" HANDOFF_RUNNER_INTERVAL=60 grouped bash "$runner" --start >/dev/null
gpg=$(tail -n 1 "$work/pgids")
for _ in $(seq 1 50); do pgrep -g "$gpg" -x sleep >/dev/null && break; sleep 0.1; done
pgrep -g "$gpg" -x sleep >/dev/null; ok_if "the loop waits in a sleep child of its own group" $?
kill_groups
for _ in $(seq 1 50); do pgrep -g "$gpg" >/dev/null || break; sleep 0.1; done
! pgrep -g "$gpg" >/dev/null; ok_if "cleanup leaves no process of the runner group" $?

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
