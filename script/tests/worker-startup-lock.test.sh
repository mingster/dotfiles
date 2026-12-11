#!/usr/bin/env bash
# #2452: one start per <repo>#<issue>|<role>. Two parallel starts allow one and refuse the other with exit 2,
# a stale lock (dead holder or past the TTL) is reaped, and the lock is gone after a success and after a failure.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$tmp"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1 (got '$2', want '$3')"; fail=1; fi; }

real_python=$(python3 -c "import sys; print(sys.executable)")
mkdir -p "$tmp/bin" "$tmp/home" "$tmp/state"
printf '#!/bin/sh\nexec %s "$@"\n' "$real_python" >"$tmp/bin/python3"
chmod +x "$tmp/bin/python3"
export PATH="$tmp/bin:$PATH"
export HOME="$tmp/home" XDG_STATE_HOME="$tmp/state" WORKER_STARTUP_STATE="$tmp/state/worker-startup" \
  FLEET_WATCH_CONFIG="$tmp/no-watch.json" FLEET_PLACEMENT_CONFIG="$tmp/no-placement.json" FLEET_PULL_CONFIG="$tmp/cfg.json" \
  TEAM_AUDIT_DISPATCHES="$tmp/dispatches.tsv" WORKER_PLACEMENT_RECENT_FILE="$tmp/recent.tsv" \
  AGENT_STATE_DIR="$tmp/agent-state" WORKER_STARTUP_LOCK_DIR="$tmp/locks"
locks="$tmp/locks"

cat >"$tmp/orca" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$ORCA_LOG"
case "$*" in
  "orchestration worker-list"*) printf '{"result":{"workers":[]}}'; exit 0 ;;
  "orchestration task-list"*) printf '{"ok":true,"result":{"tasks":[]}}'; exit 0 ;;
  "worktree create"*) printf '{"result":{"worktree":{"path":"%s"}}}' "$WT_PATH"; exit 0 ;;
  "worktree list"*) printf '{"result":{"worktrees":[{"path":"%s","isMainWorktree":true}]}}' "$WT_PATH"; exit 0 ;;
  "terminal create"*) printf '{"result":{"terminal":{"handle":"term_stub"}}}'; exit 0 ;;
  "terminal wait"*) printf '{"result":{"wait":{"satisfied":true,"status":"exited","exitCode":0}}}'; exit 0 ;;
  "terminal close"*) printf '{"result":{}}'; exit 0 ;;
  "orchestration worker-start"*)
    sleep "${START_SLEEP:-0}"
    [ "${START_FAIL:-0}" != 1 ] || { echo "boom" >&2; exit 1; }
    printf '{"result":{"dispatchId":"ctx_w","terminal":{"handle":"term_w"}}}'; exit 0 ;;
esac
exit 0
EOS
chmod +x "$tmp/orca"
printf 'import sys\nsys.exit(0)\n' >"$tmp/gate.py"
printf '{"hosts":[],"repos":["%s"]}' "$tmp/wt" >"$tmp/cfg.json"
git init -q -b main "$tmp/origin"
git -C "$tmp/origin" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git clone -q "$tmp/origin" "$tmp/wt"
printf 'Refs #7\n\nGrill approved: owner "go" 2026-12-02\n\n## Acceptance\n- done\n\n## Allowed files\n- script/example.sh\n\n## Out of scope\n- none\n\n## Verify\n`bash script/checks-local.sh`\n' >"$tmp/brief.md"

start() { # <log name> [title]: runs one start in the foreground, returns its exit code
  ORCA_CLI_COMMAND="$tmp/orca" ORCA_LOG="$tmp/orca.log" WT_PATH="$tmp/wt" USAGE_GATE_CLI="$tmp/gate.py" \
    bash "$here/worker-startup.sh" --run run_x --spec "$tmp/brief.md" --title "${2:-#7|fullstack-dev}" \
    --agent claude --model m --from term_x --name n --repo path:"$tmp/wt" >"$tmp/$1.out" 2>&1
}
nlocks() { find "$locks" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' '; }
starts() { grep -c '^orchestration worker-start' "$tmp/orca.log" || true; }

# 1. Two overlapping starts for the same key: exactly one starts, the other exits 2.
: >"$tmp/orca.log"
START_SLEEP=3 start a & pid_a=$!
for _ in $(seq 1 100); do [ "$(nlocks)" -ge 1 ] && break; sleep 0.1; done
start b; rc_b=$?
wait "$pid_a"; rc_a=$?
check "first start succeeds" "$rc_a" 0
check "second start is refused with exit 2" "$rc_b" 2
check "second start says the lock is held" "$(grep -c 'refused: .* startup lock already held' "$tmp/b.out")" 1
check "exactly one worker-start" "$(starts)" 1
check "lock is gone after the success" "$(nlocks)" 0

# 2. A different role for the same issue is not blocked by the lock.
: >"$tmp/orca.log"
mkdir -p "$locks"
key=$(printf '%s' "path:$tmp/wt#7|fullstack-dev" | sed 's/[^A-Za-z0-9._-]/_/g')
mkdir "$locks/$key"; printf '%s\n' "$$" >"$locks/$key/pid"
start c '#7|qa-sdet'; rc_c=$?
check "other role starts while fullstack-dev lock is held" "$rc_c" 0
rm -rf "$locks/$key"

# 3. A lock held by a dead process is reaped and the start goes ahead.
: >"$tmp/orca.log"
sleep 0 & dead=$!; wait "$dead"
mkdir "$locks/$key"; printf '%s\n' "$dead" >"$locks/$key/pid"
start d; rc_d=$?
check "dead holder: start succeeds" "$rc_d" 0
check "dead holder: reap is reported" "$(grep -c 'reaped stale startup lock' "$tmp/d.out")" 1
check "dead holder: one worker-start" "$(starts)" 1
check "dead holder: no lock left" "$(nlocks)" 0

# 4. A live holder past the TTL is reaped too.
: >"$tmp/orca.log"
mkdir "$locks/$key"; printf '%s\n' "$$" >"$locks/$key/pid"
touch -t 202001010000 "$locks/$key"
start e; rc_e=$?
check "expired lock: start succeeds" "$rc_e" 0
check "expired lock: no lock left" "$(nlocks)" 0

# 5. A live holder inside the TTL is never touched.
: >"$tmp/orca.log"
mkdir "$locks/$key"; printf '%s\n' "$$" >"$locks/$key/pid"
start f; rc_f=$?
check "live fresh lock: refused with exit 2" "$rc_f" 2
check "live fresh lock: not removed" "$([ -d "$locks/$key" ] && echo kept || echo gone)" kept
check "live fresh lock: no worker-start" "$(starts)" 0
rm -rf "$locks/$key"

# 5b. Several starts racing to reap one stale lock: exactly one wins, the rest are refused.
: >"$tmp/orca.log"
mkdir "$locks/$key"; printf '%s\n' "$dead" >"$locks/$key/pid"
pids=()
for n in 1 2 3 4 5; do START_SLEEP=3 start "r$n" & pids+=($!); done
ok=0; refused=0
for p in "${pids[@]}"; do wait "$p"; rc=$?; [ "$rc" -ne 0 ] || ok=$((ok + 1)); [ "$rc" -ne 2 ] || refused=$((refused + 1)); done
check "reap race: one start wins" "$ok" 1
check "reap race: the others exit 2" "$refused" 4
check "reap race: one worker-start" "$(starts)" 1
check "reap race: no lock or reap folder left" "$(nlocks)" 0

# 6. The lock is gone after a failed start, and after a start that dies on TERM.
: >"$tmp/orca.log"
START_FAIL=1 start g; rc_g=$?
check "failed start exits non-zero" "$([ "$rc_g" -ne 0 ] && echo yes || echo no)" yes
check "lock is gone after the failure" "$(nlocks)" 0
START_SLEEP=3 ORCA_CLI_COMMAND="$tmp/orca" ORCA_LOG="$tmp/orca.log" WT_PATH="$tmp/wt" USAGE_GATE_CLI="$tmp/gate.py" \
  bash "$here/worker-startup.sh" --run run_x --spec "$tmp/brief.md" --title '#7|fullstack-dev' \
  --agent claude --model m --from term_x --name n --repo path:"$tmp/wt" >"$tmp/h.out" 2>&1 &
pid_h=$!
for _ in $(seq 1 100); do [ "$(nlocks)" -ge 1 ] && break; sleep 0.1; done
kill -TERM "$pid_h" 2>/dev/null; wait "$pid_h" 2>/dev/null
check "lock is gone after TERM" "$(nlocks)" 0

exit "$fail"
