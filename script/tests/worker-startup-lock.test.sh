#!/usr/bin/env bash
# #2452: one start per <repo>#<issue>|<role>. Two parallel starts allow one and refuse the other with exit 2,
# a lock whose holder is dead (or with no pid and past the TTL) is reaped but a live holder never is, id: and path: for one
# repo share one lock while /work/a/b and /work/a_b do not, the lock is gone once Orca returns the dispatch, and after a failure.
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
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
# shellcheck source=lib/worker-startup-stubs.sh
STUBS_ONLY=1 . "$here/tests/lib/worker-startup-stubs.sh"
write_gh_stub "$tmp/bin"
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
  "terminal rename"*) printf '%s\n' "$(find "$WORKER_STARTUP_LOCK_DIR" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')" >>"$ORCA_LOG.rename_locks"; exit 0 ;;
  "repo list"*) printf '{"result":{"repos":[{"id":"repo_1","path":"%s"}]}}' "$WT_PATH"; exit 0 ;;
  "terminal close"*) printf '{"result":{}}'; exit 0 ;;
  "orchestration worker-start"*)
    if [ -n "${START_HOLD:-}" ]; then
      mkdir -p "$START_HOLD"
      : > "$START_HOLD/entered"
      _i=0
      while [ ! -f "$START_HOLD/release" ]; do
        _i=$((_i + 1))
        [ "$_i" -le 4000 ] || { echo "start hold timed out" >&2; exit 1; }
        sleep 0.05
      done
    fi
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
git init -q -b main "$tmp/dotfiles-origin"
git -C "$tmp/dotfiles-origin" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git clone -q "$tmp/dotfiles-origin" "$HOME/dotfiles"
export DOTFILES_DIR="$HOME/dotfiles"
printf 'Refs #7\n\nGrill approved: owner "go" 2026-12-02\n\n## Acceptance\n- done\n\n## Allowed files\n- src/example.sh\n\n## Out of scope\n- none\n\n## Verify\n`bash script/checks-local.sh`\n' >"$tmp/brief.md"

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
canon=$(cd "$tmp/wt" && pwd -P)
sha() { printf '%s' "$1" | shasum -a 256 | awk '{print $1}'; }
key=$(sha "$canon#7|fullstack-dev")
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

# 4. A live holder past the TTL is never reaped (a slow start is legitimate); a lock with no pid past the TTL is.
: >"$tmp/orca.log"
mkdir "$locks/$key"; printf '%s\n' "$$" >"$locks/$key/pid"
touch -t 202001010000 "$locks/$key"
start e; rc_e=$?
check "live holder past the TTL: refused with exit 2" "$rc_e" 2
check "live holder past the TTL: lock kept" "$([ -d "$locks/$key" ] && echo kept || echo gone)" kept
check "live holder past the TTL: not reported as reaped" "$(grep -c 'reaped stale' "$tmp/e.out")" 0
check "live holder past the TTL: no worker-start" "$(starts)" 0
rm -rf "$locks/$key"
mkdir "$locks/$key"
touch -t 202001010000 "$locks/$key"
start e2; rc_e2=$?
check "no pid past the TTL: start succeeds" "$rc_e2" 0
check "no pid past the TTL: no lock left" "$(nlocks)" 0
# A recorded pid of 0 is no pid: kill -0 0 tests the process group, so it must not read as a live holder.
mkdir "$locks/$key"; printf '0\n' >"$locks/$key/pid"
touch -t 202001010000 "$locks/$key"
start e3; rc_e3=$?
check "pid 0 past the TTL: start succeeds" "$rc_e3" 0
check "pid 0 past the TTL: no lock left" "$(nlocks)" 0

# 4b. A live pid whose start time differs from the recorded one (pid reuse) is a dead holder: reaped.
: >"$tmp/orca.log"
mkdir "$locks/$key"; printf '%s\n' "$$" >"$locks/$key/pid"; printf 'Mon Jan  1 00:00:00 2001\n' >"$locks/$key/started"
start e3; rc_e3=$?
check "reused pid: start succeeds" "$rc_e3" 0
check "reused pid: reap is reported" "$(grep -c 'reaped stale startup lock' "$tmp/e3.out")" 1

# 4c. An unwritable lock folder is reported as such, not as a held lock.
mkdir "$tmp/ro"; chmod 555 "$tmp/ro"
WORKER_STARTUP_LOCK_DIR="$tmp/ro" start e4; rc_e4=$?
check "unwritable lock folder: exit 1, not 2" "$rc_e4" 1
check "unwritable lock folder: not reported as held" "$(grep -c 'already held' "$tmp/e4.out")" 0
chmod 755 "$tmp/ro"

# 5. A live holder inside the TTL is never touched.
: >"$tmp/orca.log"
mkdir "$locks/$key"; printf '%s\n' "$$" >"$locks/$key/pid"
start f; rc_f=$?
check "live fresh lock: refused with exit 2" "$rc_f" 2
check "live fresh lock: not removed" "$([ -d "$locks/$key" ] && echo kept || echo gone)" kept
check "live fresh lock: no worker-start" "$(starts)" 0
rm -rf "$locks/$key"

# 5b. Several starts racing to reap one stale lock: exactly one wins, the rest are refused.
# The winner stays inside worker-start until four refusals are on disk, so a slow starter cannot arrive after the lock is gone.
: >"$tmp/orca.log"
mkdir "$locks/$key"; printf '%s\n' "$dead" >"$locks/$key/pid"
hold=$tmp/reap-hold
rm -rf "$hold"; mkdir "$hold"
pids=()
for n in 1 2 3 4 5; do START_HOLD=$hold start "r$n" & pids+=($!); done
_i=0
while [ "$_i" -lt 1200 ]; do
  _i=$((_i + 1))
  _ref=0
  for n in 1 2 3 4 5; do
    grep -q 'startup lock already held' "$tmp/r$n.out" 2>/dev/null && _ref=$((_ref + 1))
  done
  [ -f "$hold/entered" ] && [ "$_ref" -ge 4 ] && break
  sleep 0.05
done
: >"$hold/release"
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
# TERM between the mkdir of the lock and its pid write: a slow ps holds the start in that gap, and the lock still goes (#3051).
mkdir -p "$tmp/slow-ps"
printf '#!/bin/sh\nsleep 1\nexec /bin/ps "$@"\n' >"$tmp/slow-ps/ps"
chmod +x "$tmp/slow-ps/ps"
PATH="$tmp/slow-ps:$PATH" ORCA_CLI_COMMAND="$tmp/orca" ORCA_LOG="$tmp/orca.log" WT_PATH="$tmp/wt" USAGE_GATE_CLI="$tmp/gate.py" \
  bash "$here/worker-startup.sh" --run run_x --spec "$tmp/brief.md" --title '#7|fullstack-dev' \
  --agent claude --model m --from term_x --name n --repo path:"$tmp/wt" >"$tmp/p.out" 2>&1 &
pid_p=$!
for _ in $(seq 1 200); do [ "$(nlocks)" -ge 1 ] && break; sleep 0.05; done
check "the lock has no pid yet" "$([ -e "$locks/$key/pid" ] && echo pid || echo none)" none
kill -TERM "$pid_p" 2>/dev/null; wait "$pid_p" 2>/dev/null
check "lock is gone after TERM before its pid is written" "$(nlocks)" 0
rm -rf "$locks/$key"

# 7. One lock per repo: id: and path: for the same repo collide, /work/a/b and /work/a_b do not.
: >"$tmp/orca.log"
mkdir "$locks/$key"; printf '%s\n' "$$" >"$locks/$key/pid"
ORCA_CLI_COMMAND="$tmp/orca" ORCA_LOG="$tmp/orca.log" WT_PATH="$tmp/wt" USAGE_GATE_CLI="$tmp/gate.py" \
  bash "$here/worker-startup.sh" --run run_x --spec "$tmp/brief.md" --title '#7|fullstack-dev' \
  --agent claude --model m --from term_x --name n --repo id:repo_1 >"$tmp/i.out" 2>&1
check "id: for a path: repo's lock is refused with exit 2" "$?" 2
check "id: and path: share one lock (no start)" "$(starts)" 0
rm -rf "$locks/$key"
mkdir -p "$tmp/work/a"
for d in "$tmp/work/a/b" "$tmp/work/a_b"; do git clone -q "$tmp/origin" "$d"; done
kb=$(sha "$(cd "$tmp/work/a/b" && pwd -P)#7|fullstack-dev")
ka=$(sha "$(cd "$tmp/work/a_b" && pwd -P)#7|fullstack-dev")
check "/work/a/b and /work/a_b hash to different keys" "$([ "$ka" != "$kb" ] && echo differ || echo same)" differ
mkdir "$locks/$kb"; printf '%s\n' "$$" >"$locks/$kb/pid"
: >"$tmp/orca.log"
ORCA_CLI_COMMAND="$tmp/orca" ORCA_LOG="$tmp/orca.log" WT_PATH="$tmp/work/a_b" USAGE_GATE_CLI="$tmp/gate.py" \
  bash "$here/worker-startup.sh" --run run_x --spec "$tmp/brief.md" --title '#7|fullstack-dev' \
  --agent claude --model m --from term_x --name n --repo path:"$tmp/work/a_b" >"$tmp/j.out" 2>&1
check "/work/a_b is not blocked by a /work/a/b lock" "$?" 0
check "/work/a_b start ran" "$(starts)" 1
check "/work/a/b lock untouched" "$([ -d "$locks/$kb" ] && echo kept || echo gone)" kept
rm -rf "$locks/$kb"

# 7b. A leading ~ is the home folder: path:~/r and path:$HOME/r share one lock key and a held lock refuses both with exit 2.
git init -q -b main "$HOME/tilde-repo"
kt=$(sha "$(cd "$HOME/tilde-repo" && pwd -P)#7|fullstack-dev")
for sel in 'path:~/tilde-repo' "path:$HOME/tilde-repo"; do
  : >"$tmp/orca.log"
  mkdir "$locks/$kt"; printf '%s\n' "$$" >"$locks/$kt/pid"
  ORCA_CLI_COMMAND="$tmp/orca" ORCA_LOG="$tmp/orca.log" WT_PATH="$HOME/tilde-repo" USAGE_GATE_CLI="$tmp/gate.py" \
    bash "$here/worker-startup.sh" --run run_x --spec "$tmp/brief.md" --title '#7|fullstack-dev' \
    --agent claude --model m --from term_x --name n --repo "$sel" >"$tmp/t.out" 2>&1
  check "$sel hits the one lock: exit 2" "$?" 2
  check "$sel: no worker-start" "$(starts)" 0
  rm -rf "$locks/$kt"
done

# 8. The lock is already gone when Orca has returned the dispatch and post-dispatch work (terminal rename) runs.
: >"$tmp/orca.log"; rm -f "$tmp/orca.log.rename_locks"
start k; rc_k=$?
check "post-dispatch start succeeds" "$rc_k" 0
check "lock already gone at the post-dispatch terminal rename" "$(head -1 "$tmp/orca.log.rename_locks" 2>/dev/null)" 0

exit "$fail"
