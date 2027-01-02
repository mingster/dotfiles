#!/usr/bin/env bash
# Unit tests for surface_antigravity_screen() bounded readiness polling in script/worker-startup.sh (#3305).
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"

pass=0 fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }

if ! command -v jq >/dev/null 2>&1; then
  echo "$(basename "$0"): skip — jq not on PATH" >&2
  exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Place a symlink to worker-startup.sh and lib/ beside a stub agy-signin.py so $here resolves to $stub_dir.
stub_dir="$tmp/stub-script"
mkdir -p "$stub_dir"
ln -s "$here/../worker-startup.sh" "$stub_dir/worker-startup.sh"
ln -s "$here/../lib" "$stub_dir/lib"

# Stub agy-signin.py: logs each call and exits 0 when stdin contains STUB_SIGNIN or real sign-in text.
cat >"$stub_dir/agy-signin.py" <<'EOS'
#!/usr/bin/env python3
import os, sys
raw = sys.stdin.read()
log = os.environ.get("AGY_SIGNIN_LOG")
if log:
    with open(log, "a") as f:
        f.write(" ".join(sys.argv[1:]) + "\n")
if sys.argv[1:2] == ["match"] and ("STUB_SIGNIN" in raw or "not signed in" in raw.lower()):
    raise SystemExit(0)
raise SystemExit(1)
EOS
chmod +x "$stub_dir/agy-signin.py"

# Stub orca: returns per-read screen sequences from ORCA_SCREEN_DIR/poll-<n>.txt (falling back to default.txt).
orca_stub="$tmp/orca-stub"
cat >"$orca_stub" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
log="${ORCA_STUB_LOG:-/dev/null}"
printf '%s\n' "$*" >>"$log"
case "$*" in
  *"orchestration worker-show"*)
    printf '%s\n' "${ORCA_SHOW_JSON:-{\"ok\":true,\"result\":{\"dispatchId\":\"ctx_1\",\"terminal\":\"term_from_show\"}}}"
    ;;
  *"orchestration worker-stop"*)
    printf '%s\n' '{"ok":true,"result":{"stopped":true}}'
    ;;
  *"orchestration dispatch-show"*)
    printf '%s\n' '{"ok":true,"result":{"preamble":"BRIEF-PREAMBLE"}}'
    ;;
  *"terminal send"*)
    printf '%s\n' '{"ok":true}'
    ;;
  *"terminal read"*)
    count_file="${ORCA_READ_COUNT:?}"
    n=0
    [ ! -f "$count_file" ] || n=$(cat "$count_file")
    n=$((n + 1))
    printf '%s\n' "$n" >"$count_file"
    if [ -f "${ORCA_SCREEN_DIR:?}/poll-${n}.fail" ]; then
      exit 1
    fi
    screen_file="${ORCA_SCREEN_DIR:?}/poll-${n}.txt"
    [ -f "$screen_file" ] || screen_file="${ORCA_SCREEN_DIR:?}/default.txt"
    jq -Rsc '{ok:true,result:{terminal:{tail:split("\n")}}}' "$screen_file"
    ;;
  *)
    printf 'unexpected orca: %s\n' "$*" >&2
    exit 99
    ;;
esac
EOS
chmod +x "$orca_stub"

start_json='{"ok":true,"result":{"dispatchId":"ctx_poll","taskId":"task_poll","terminal":"term_poll"}}'

run_surface() { # <screen_dir> <env_vars...> -- <surface_antigravity_screen args...>
  local sdir=$1
  shift
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do
    envs+=("$1")
    shift
  done
  [ "${1:-}" = "--" ] && shift
  : >"$tmp/orca.log"
  : >"$tmp/signin.log"
  : >"$tmp/surface.err"
  rm -f "$tmp/read.count"
  local t0=$SECONDS
  set +e
  (
    export WORKER_STARTUP_STATE="$tmp/state"
    export ORCA_CLI_COMMAND="$orca_stub"
    export ORCA_STUB_LOG="$tmp/orca.log"
    export ORCA_SCREEN_DIR="$sdir"
    export ORCA_READ_COUNT="$tmp/read.count"
    export AGY_SIGNIN_LOG="$tmp/signin.log"
    for kv in "${envs[@]+"${envs[@]}"}"; do
      export "${kv?}"
    done
    # shellcheck disable=SC1091
    . "$stub_dir/worker-startup.sh"
    surface_antigravity_screen "$@"
  ) 2>"$tmp/surface.err"
  surface_ec=$?
  set -e
  surface_elapsed=$((SECONDS - t0))
  surface_reads=$(cat "$tmp/read.count" 2>/dev/null || echo 0)
}

# 1. Active screen on poll 1 returns 0 immediately without sleeping the full max wait.
s1="$tmp/s1"; mkdir -p "$s1"
printf '%s\n' '⠋ Thinking' 'Running tests' '>' '  esc to interrupt   ctx: 12%' >"$s1/default.txt"
run_surface "$s1" WORKER_STARTUP_AGY_WAIT=30 WORKER_STARTUP_AGY_POLL=2 WORKER_STARTUP_AGY_SETTLE=0 -- \
  antigravity "$start_json"
[ "$surface_ec" = 0 ] && ok || bad "case 1: active screen exits 0 (ec=$surface_ec) $(cat "$tmp/surface.err")"
[ "$surface_reads" = 1 ] && ok || bad "case 1: active screen stops on poll 1 (reads=$surface_reads)"
[ "$surface_elapsed" -lt 5 ] && ok || bad "case 1: active screen returns immediately without sleeping max wait (${surface_elapsed}s)"
! grep -q 'terminal send' "$tmp/orca.log" && ok || bad "case 1: active screen does not resend brief"
! grep -q 'worker-stop' "$tmp/orca.log" && ok || bad "case 1: active screen does not stop worker"

# 2. Non-zero ctx alone (e.g. ctx: 15% with idle prompt and ANSI codes) counts as active on poll 1.
s2="$tmp/s2"; mkdir -p "$s2"
printf '  Antigravity CLI v1.4.2\n>\n  ? for shortcuts   \033[1mctx: 15%%\033[0m\n' >"$s2/default.txt"
run_surface "$s2" WORKER_STARTUP_AGY_WAIT=30 WORKER_STARTUP_AGY_POLL=2 WORKER_STARTUP_AGY_SETTLE=0 -- \
  antigravity "$start_json"
[ "$surface_ec" = 0 ] && [ "$surface_reads" = 1 ] && [ "$surface_elapsed" -lt 5 ] && ok \
  || bad "case 2: non-zero ctx counts as active on poll 1 (ec=$surface_ec reads=$surface_reads elapsed=${surface_elapsed}s)"

# 3. Sign-in screen on poll 1 returns 10 immediately and calls worker-stop.
s3="$tmp/s3"; mkdir -p "$s3"
printf '%s\n' 'STUB_SIGNIN: You are currently not signed in.' >"$s3/default.txt"
run_surface "$s3" WORKER_STARTUP_AGY_WAIT=30 WORKER_STARTUP_AGY_POLL=2 WORKER_STARTUP_AGY_SETTLE=0 -- \
  antigravity "$start_json"
[ "$surface_ec" = 10 ] && ok || bad "case 3: sign-in screen exits 10 (ec=$surface_ec)"
[ "$surface_reads" = 1 ] && ok || bad "case 3: sign-in screen stops on poll 1 (reads=$surface_reads)"
[ "$surface_elapsed" -lt 5 ] && ok || bad "case 3: sign-in screen returns immediately (${surface_elapsed}s)"
grep -q 'orchestration worker-stop --dispatch ctx_poll' "$tmp/orca.log" && ok \
  || bad "case 3: sign-in screen calls worker-stop ($(cat "$tmp/orca.log"))"
! grep -q 'terminal send' "$tmp/orca.log" && ok || bad "case 3: sign-in screen does not resend brief"

# 4. Sign-in screen with nostop returns 10 immediately and does NOT call worker-stop (remote env forwarded).
run_surface "$s3" WORKER_STARTUP_AGY_WAIT=30 WORKER_STARTUP_AGY_POLL=2 WORKER_STARTUP_AGY_SETTLE=0 -- \
  antigravity "$start_json" host-b nostop
[ "$surface_ec" = 10 ] && [ "$surface_reads" = 1 ] && [ "$surface_elapsed" -lt 5 ] && ok \
  || bad "case 4: nostop sign-in exits 10 on poll 1 (ec=$surface_ec reads=$surface_reads elapsed=${surface_elapsed}s)"
! grep -q 'worker-stop' "$tmp/orca.log" && ok || bad "case 4: nostop must not call worker-stop ($(cat "$tmp/orca.log"))"
grep -q 'terminal read --terminal term_poll --screen --json --environment host-b' "$tmp/orca.log" && ok \
  || bad "case 4: remote environment passed to terminal read ($(cat "$tmp/orca.log"))"

# 5. Active screen appearing on poll 2 returns 0 on poll 2 without sleeping the full max wait.
s5="$tmp/s5"; mkdir -p "$s5"
printf '%s\n' '  Antigravity CLI v1.4.2' '>' '  ? for shortcuts   ctx: 0%' >"$s5/poll-1.txt"
printf '%s\n' '  Antigravity CLI v1.4.2' 'Generating response...' '>' '  esc to cancel   ctx: 0%' >"$s5/default.txt"
run_surface "$s5" WORKER_STARTUP_AGY_WAIT=30 WORKER_STARTUP_AGY_POLL=1 WORKER_STARTUP_AGY_SETTLE=0 -- \
  antigravity "$start_json"
[ "$surface_ec" = 0 ] && ok || bad "case 5: poll-2 active screen exits 0 (ec=$surface_ec)"
[ "$surface_reads" = 2 ] && ok || bad "case 5: stops on poll 2 (reads=$surface_reads)"
[ "$surface_elapsed" -lt 10 ] && ok || bad "case 5: returns without sleeping full max wait (${surface_elapsed}s)"
! grep -q 'terminal send' "$tmp/orca.log" && ok || bad "case 5: poll-2 active screen does not resend brief"

# 6. Negative path: permanently unsent ctx: 0% screen polls up to max wait and invokes resend_agy_brief once.
s6="$tmp/s6"; mkdir -p "$s6"
printf '%s\n' '  Antigravity CLI v1.4.2' '>' '  ? for shortcuts   ctx: 0%' >"$s6/default.txt"
run_surface "$s6" WORKER_STARTUP_AGY_WAIT=2 WORKER_STARTUP_AGY_POLL=1 WORKER_STARTUP_AGY_SETTLE=0 -- \
  antigravity "$start_json"
[ "$surface_ec" = 0 ] && ok || bad "case 6: unsent prompt exits 0 after resend (ec=$surface_ec) $(cat "$tmp/surface.err")"
# Poll loop performs >= 2 reads across the 2s wait, plus 1 settle read inside resend_agy_brief.
[ "$surface_reads" -ge 3 ] && ok || bad "case 6: polled multiple times up to max wait plus resend settle read (reads=$surface_reads)"
[ "$(grep -c 'terminal send --terminal term_poll --text BRIEF-PREAMBLE --enter' "$tmp/orca.log")" = 1 ] && ok \
  || bad "case 6: resend_agy_brief invoked once ($(cat "$tmp/orca.log"))"
grep -q '^agy-brief: resent terminal=term_poll$' "$tmp/surface.err" && ok \
  || bad "case 6: resend logged on stderr ($(cat "$tmp/surface.err"))"

# 7. Sign-in screen appearing on poll 2 (after blank banner on poll 1) returns 10 immediately on poll 2.
s7="$tmp/s7"; mkdir -p "$s7"
printf '%s\n' '  Antigravity CLI v1.4.2' >"$s7/poll-1.txt"
printf '%s\n' 'STUB_SIGNIN: Authentication required' >"$s7/default.txt"
run_surface "$s7" WORKER_STARTUP_AGY_WAIT=20 WORKER_STARTUP_AGY_POLL=1 WORKER_STARTUP_AGY_SETTLE=0 -- \
  antigravity "$start_json"
[ "$surface_ec" = 10 ] && [ "$surface_reads" = 2 ] && [ "$surface_elapsed" -lt 10 ] && ok \
  || bad "case 7: poll-2 sign-in exits 10 on poll 2 (ec=$surface_ec reads=$surface_reads elapsed=${surface_elapsed}s)"
grep -q 'orchestration worker-stop --dispatch ctx_poll' "$tmp/orca.log" && ok \
  || bad "case 7: poll-2 sign-in calls worker-stop"

# 8. Missing terminal handle in start_json falls back to worker-show and still returns on poll 1.
no_term_json='{"ok":true,"result":{"dispatchId":"ctx_show","taskId":"task_show"}}'
run_surface "$s1" WORKER_STARTUP_AGY_WAIT=30 WORKER_STARTUP_AGY_POLL=2 WORKER_STARTUP_AGY_SETTLE=0 -- \
  antigravity "$no_term_json"
[ "$surface_ec" = 0 ] && [ "$surface_reads" = 1 ] && ok \
  || bad "case 8: worker-show fallback resolves handle on poll 1 (ec=$surface_ec reads=$surface_reads)"
grep -q 'orchestration worker-show --dispatch ctx_show' "$tmp/orca.log" && ok \
  || bad "case 8: worker-show called when start_json omits terminal"
grep -q 'terminal read --terminal term_from_show' "$tmp/orca.log" && ok \
  || bad "case 8: terminal read uses handle from worker-show"

# 9. WORKER_STARTUP_AGY_WAIT=0 polls once with zero sleeps and still runs resend_agy_brief for unsent prompt.
run_surface "$s6" WORKER_STARTUP_AGY_WAIT=0 WORKER_STARTUP_AGY_POLL=2 WORKER_STARTUP_AGY_SETTLE=0 -- \
  antigravity "$start_json"
[ "$surface_ec" = 0 ] && [ "$surface_reads" = 2 ] && ok \
  || bad "case 9: WAIT=0 does 1 poll + 1 resend settle read (ec=$surface_ec reads=$surface_reads)"
[ "$(grep -c 'terminal send --terminal term_poll --text BRIEF-PREAMBLE --enter' "$tmp/orca.log")" = 1 ] && ok \
  || bad "case 9: WAIT=0 still resends brief once"

# 10. Non-antigravity agent returns 0 immediately with no terminal reads; neutral non-unsent screen does not resend.
run_surface "$s6" WORKER_STARTUP_AGY_WAIT=30 WORKER_STARTUP_AGY_POLL=2 WORKER_STARTUP_AGY_SETTLE=0 -- \
  claude "$start_json"
[ "$surface_ec" = 0 ] && [ "$surface_reads" = 0 ] && ok \
  || bad "case 10: non-antigravity returns 0 with 0 reads (ec=$surface_ec reads=$surface_reads)"
s10="$tmp/s10"; mkdir -p "$s10"
printf '%s\n' '  Antigravity CLI v1.4.2' '  Ready' >"$s10/default.txt"
run_surface "$s10" WORKER_STARTUP_AGY_WAIT=1 WORKER_STARTUP_AGY_POLL=1 WORKER_STARTUP_AGY_SETTLE=0 -- \
  antigravity "$start_json"
[ "$surface_ec" = 0 ] && ok || bad "case 10: neutral screen exits 0 after max wait (ec=$surface_ec)"
! grep -q 'terminal send' "$tmp/orca.log" && ok || bad "case 10: neutral non-unsent screen does not resend brief"

# 11. Transient terminal read failure on poll 1 keeps polling and catches sign-in on poll 2.
s11="$tmp/s11"; mkdir -p "$s11"
: >"$s11/poll-1.fail"
printf '%s\n' 'STUB_SIGNIN: You are currently not signed in.' >"$s11/default.txt"
run_surface "$s11" WORKER_STARTUP_AGY_WAIT=20 WORKER_STARTUP_AGY_POLL=1 WORKER_STARTUP_AGY_SETTLE=0 -- \
  antigravity "$start_json"
[ "$surface_ec" = 10 ] && [ "$surface_reads" = 2 ] && [ "$surface_elapsed" -lt 10 ] && ok \
  || bad "case 11: transient read failure retries and catches sign-in on poll 2 (ec=$surface_ec reads=$surface_reads elapsed=${surface_elapsed}s)"
grep -q 'orchestration worker-stop --dispatch ctx_poll' "$tmp/orca.log" && ok \
  || bad "case 11: sign-in after transient read failure stops dispatch"

# 12. Last good unsent screen is kept if a later poll read fails transiently, so resend_agy_brief still runs on timeout.
s12="$tmp/s12"; mkdir -p "$s12"
printf '%s\n' '  Antigravity CLI v1.4.2' '>' '  ? for shortcuts   ctx: 0%' >"$s12/poll-1.txt"
: >"$s12/poll-2.fail"
printf '%s\n' '  Antigravity CLI v1.4.2' '>' '  ? for shortcuts   ctx: 0%' >"$s12/default.txt"
run_surface "$s12" WORKER_STARTUP_AGY_WAIT=1 WORKER_STARTUP_AGY_POLL=1 WORKER_STARTUP_AGY_SETTLE=0 -- \
  antigravity "$start_json"
[ "$surface_ec" = 0 ] && ok || bad "case 12: transient later read failure still exits 0 after resend (ec=$surface_ec)"
[ "$(grep -c 'terminal send --terminal term_poll --text BRIEF-PREAMBLE --enter' "$tmp/orca.log")" = 1 ] && ok \
  || bad "case 12: last good unsent screen triggers resend_agy_brief once ($(cat "$tmp/orca.log"))"

# 13. Path line containing 'running' (e.g. /Users/worker/fix-running-jobs) does not trigger false active progress before sign-in renders.
s13="$tmp/s13"; mkdir -p "$s13"
printf '%s\n' '  Antigravity CLI v1.4.2' '  /Users/worker/orca/workspaces/app/fix-running-jobs' >"$s13/poll-1.txt"
printf '%s\n' 'STUB_SIGNIN: You are currently not signed in.' >"$s13/default.txt"
run_surface "$s13" WORKER_STARTUP_AGY_WAIT=20 WORKER_STARTUP_AGY_POLL=1 WORKER_STARTUP_AGY_SETTLE=0 -- \
  antigravity "$start_json"
[ "$surface_ec" = 10 ] && [ "$surface_reads" = 2 ] && ok \
  || bad "case 13: path containing running does not short-circuit before sign-in (ec=$surface_ec reads=$surface_reads)"

# 14. Unsent prompt is still detected and resent when the worktree path holds running, working, thinking, or generating (#3578).
for path_line in \
  '  ~/w/fix-running-total' \
  '  /Users/worker/orca/workspaces/app/fix-working-dir' \
  '  ~/w/fix-thinking-bug' \
  '  /Users/worker/orca/workspaces/app/fix-generating-csv'; do
  s14="$tmp/s14-$(printf '%s' "$path_line" | tr -c '[:alnum:]' '_')"
  mkdir -p "$s14"
  printf '%s\n' '  Antigravity CLI v1.4.2' "$path_line" '>' '  ? for shortcuts   ctx: 0%' >"$s14/default.txt"
  run_surface "$s14" WORKER_STARTUP_AGY_WAIT=0 WORKER_STARTUP_AGY_POLL=1 WORKER_STARTUP_AGY_SETTLE=0 -- \
    antigravity "$start_json"
  [ "$surface_ec" = 0 ] && ok \
    || bad "case 14 ($path_line): unsent prompt with path word exits 0 (ec=$surface_ec)"
  [ "$(grep -c 'terminal send --terminal term_poll --text BRIEF-PREAMBLE --enter' "$tmp/orca.log")" = 1 ] && ok \
    || bad "case 14 ($path_line): brief resent once despite path word ($(cat "$tmp/orca.log"))"
  grep -q '^agy-brief: resent terminal=term_poll$' "$tmp/surface.err" && ok \
    || bad "case 14 ($path_line): resend logged on stderr ($(cat "$tmp/surface.err"))"
done

# 15. Negative path: a screen with a real busy line (even alongside a path word and ctx: 0%) is not treated as unsent (#3578).
for busy_line in \
  '  Thinking...' \
  '  Working on step 1' \
  '  Generating response...' \
  '  Running tests' \
  '  esc to interrupt'; do
  s15="$tmp/s15-$(printf '%s' "$busy_line" | tr -c '[:alnum:]' '_')"
  mkdir -p "$s15"
  printf '%s\n' '  Antigravity CLI v1.4.2' '  ~/w/fix-running-total' "$busy_line" '>' '  ? for shortcuts   ctx: 0%' >"$s15/default.txt"
  run_surface "$s15" WORKER_STARTUP_AGY_WAIT=30 WORKER_STARTUP_AGY_POLL=1 WORKER_STARTUP_AGY_SETTLE=0 -- \
    antigravity "$start_json"
  [ "$surface_ec" = 0 ] && [ "$surface_reads" = 1 ] && [ "$surface_elapsed" -lt 5 ] && ok \
    || bad "case 15 ($busy_line): real busy line stays active on poll 1 (ec=$surface_ec reads=$surface_reads elapsed=${surface_elapsed}s)"
  ! grep -q 'terminal send' "$tmp/orca.log" && ok \
    || bad "case 15 ($busy_line): real busy line must not resend brief ($(cat "$tmp/orca.log"))"
done
s15_spin="$tmp/s15-spinner"; mkdir -p "$s15_spin"
printf '%s\n' '  Antigravity CLI v1.4.2' '  ~/w/fix-running-total' '⠋ Reading files' '>' '  ? for shortcuts   ctx: 0%' >"$s15_spin/default.txt"
run_surface "$s15_spin" WORKER_STARTUP_AGY_WAIT=0 WORKER_STARTUP_AGY_POLL=1 WORKER_STARTUP_AGY_SETTLE=0 -- \
  antigravity "$start_json"
[ "$surface_ec" = 0 ] && ok || bad "case 15 (spinner): exits 0 (ec=$surface_ec)"
! grep -q 'terminal send' "$tmp/orca.log" && ok \
  || bad "case 15 (spinner): spinner line must not be treated as unsent ($(cat "$tmp/orca.log"))"

echo "worker-startup-agy-poll: $pass passed, $fail failed"
[ "$fail" = 0 ]
