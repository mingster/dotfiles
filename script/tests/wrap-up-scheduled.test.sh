#!/usr/bin/env bash
# wrap-up.sh --scheduled: lock, CLI lookup, Orca check, load check, per repo run, log, issue. Fake wrap-up, orca and gh only.
set -uo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
script="$root/script/wrap-up.sh"
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/nobin" "$tmp/app" "$tmp/home/.local/bin" "$tmp/home/.orca/cli/bin" "$tmp/state"
# #2585: a healthy disk by default (this Mac's data volume can be under the threshold), FAKE_FREE_KB sets the free KB, FAKE_DF_FAIL makes df unreadable.
cat > "$tmp/bin/df" <<'FAKE'
#!/usr/bin/env bash
[ -z "${FAKE_DF_LOG:-}" ] || echo "$*" >> "$FAKE_DF_LOG"
[ -z "${FAKE_DF_FAIL:-}" ] || exit 1
printf 'Filesystem 1024-blocks Used Available Capacity Mounted\nfake 999999999 1 %s 1%% /\n' "${FAKE_FREE_KB:-524288000}"
FAKE
# The priority tools log their arguments only.
for t in taskpolicy renice ionice; do printf '#!/usr/bin/env bash\necho "%s $*" >> "$FAKE_PRIO_LOG"\n' "$t" > "$tmp/bin/$t"; done
chmod +x "$tmp/bin/df" "$tmp/bin/taskpolicy" "$tmp/bin/renice" "$tmp/bin/ionice"
# jq alone: its real directory may hold a real orca, and the no CLI cases must not find one.
mkdir -p "$tmp/tools"; ln -s "$(command -v jq)" "$tmp/tools/jq"
# Fake orca: FAKE_ORCA picks ready (default), starting, fail or hang. FAKE_REPOS picks the repo list: ok (default), fail or refused.
cat > "$tmp/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'status --json')
    case "${FAKE_ORCA:-ready}" in
      ready) echo '{"ok":true,"result":{"runtime":{"state":"ready","reachable":true}}}' ;;
      starting) echo '{"ok":true,"result":{"runtime":{"state":"starting","reachable":false}}}' ;;
      hang) exec sleep 30 ;;
      *) exit 1 ;;
    esac ;;
  'environment list'*) exec sleep 30 ;; # board-clean's first call: a host that never answers
  'repo list --json')
    case "${FAKE_REPOS:-ok}" in
      ok) cat "$FAKE_REPO_LIST" ;;
      refused) echo '{"ok":false,"error":{"code":"nope"}}' ;;
      *) exit 1 ;;
    esac ;;
  *) exit 2 ;;
esac
FAKE
chmod +x "$tmp/orca"
cp "$tmp/orca" "$tmp/bin/orca"
# Fake gh: open issues live in a file, so a second round sees the first round's issue.
cat > "$tmp/bin/gh" <<'FAKE'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >> "$FAKE_GH_LOG"
case "$1 $2" in
  'issue list') [ -z "${FAKE_GH_LIST_FAIL:-}" ] || exit 1; cat "$FAKE_GH_OPEN" 2>/dev/null || echo '[]' ;;
  'repo view') [ "${FAKE_GH_PUBLIC:-}" = 1 ] && echo false || echo true ;;
  'issue create')
    while [ $# -gt 0 ]; do [ "$1" = --title ] && title=$2; shift; done
    jq -cn --arg t "$title" '[{title:$t}]' > "$FAKE_GH_OPEN" ;;
  *) exit 2 ;;
esac
FAKE
cp "$tmp/bin/gh" "$tmp/nobin/gh"
# Fake wrap-up: records its arguments, the env vars it must see and the orca it finds; FAKE_BLOCK waits for a release file.
cat > "$tmp/wrap-up.sh" <<'FAKE'
#!/usr/bin/env bash
printf 'child=%s args=%s fleet_config=%s orca_cmd=%s budget=%s orca=%s skip=[%s]\n' "${WRAP_UP_SCHEDULED_CHILD-<unset>}" "$*" "${WRAP_UP_FLEET_CONFIG-<unset>}" "${ORCA_CLI_COMMAND-<unset>}" "${WRAP_UP_TOTAL_TIMEOUT-<unset>}" "$(command -v orca)" "${WRAP_UP_SKIP_HOST_WIDE-}" >> "$FAKE_CALLS"
echo "Kept worktree $*-wt (unpushed commits)"
if [ -n "${FAKE_BLOCK:-}" ]; then
  : > "$FAKE_BLOCK.started"
  i=0; while [ ! -e "$FAKE_BLOCK.release" ] && [ "$i" -lt 2000000 ]; do i=$((i+1)); done
fi
[ -z "${FAKE_SLEEP:-}" ] || sleep "$FAKE_SLEEP"
case "$*" in *"--repo $FAKE_FAIL_REPO"*) exit "${FAKE_FAIL_CODE:-3}" ;; esac
exit 0
FAKE
chmod +x "$tmp/bin/orca" "$tmp/nobin/gh" "$tmp/bin/gh" "$tmp/wrap-up.sh"
jq -n --arg a "$tmp/home/repo-a" --arg b "$tmp/repo-b" --arg c "$tmp/repo-other" --arg f "$tmp/folder" \
  '{ok:true,result:{repos:[{path:$a,kind:"git"},{path:$b,kind:"git"},{path:$c,kind:"git"},{path:$f,kind:"folder"}]}}' > "$tmp/repos.json"
mkdir -p "$tmp/home/repo-a/.agents" "$tmp/repo-b/.agents" "$tmp/repo-other"
: > "$tmp/home/repo-a/.agents/head-checks.conf"; : > "$tmp/repo-b/.agents/head-checks.conf"
repo_a="$tmp/home/repo-a"; repo_b="$tmp/repo-b"
calls="$tmp/calls"; log="$tmp/home/round.log"; detail="$tmp/home/round-detail.log"; ghlog="$tmp/gh.log"
passed=0; failed=0
check() { if "${@:2}"; then printf 'ok %s\n' "$1"; passed=$((passed+1)); else printf 'FAIL %s\n' "$1"; failed=$((failed+1)); fi; }
has() { grep -Fq -- "$1" "$2"; }
not_has() { ! grep -Fq -- "$1" "$2"; }
lacks() { ! grep -Fq -- "$1" "$2" 2>/dev/null; }
ncalls() { [ -f "$calls" ] && wc -l < "$calls" | tr -d ' ' || echo 0; }
lines() { [ -f "$log" ] && wc -l < "$log" | tr -d ' ' || echo 0; }
nissues() { if [ -f "$ghlog" ]; then grep -c "^gh issue create" "$ghlog" || true; else echo 0; fi; }
# Bare environment, as a schedule gives it. The caller's ORCA_CLI_COMMAND and WRAP_UP_FLEET_CONFIG are planted on purpose.
round() {
  # shellcheck disable=SC2086
  env -i HOME="$tmp/home" PATH="${ROUND_PATH:-$tmp/bin}:$tmp/tools:/usr/bin:/bin" \
    WRAP_UP_STATE_DIR="$tmp/state" WRAP_UP_SCHEDULED_LOG="$log" WRAP_UP_ORCA_APP_BIN="${APP_BIN:-$tmp/noapp}" WRAP_UP_EXTRA_BIN= \
    WRAP_UP_SCHEDULED_LOAD_CMD="${LOAD_CMD-echo ${LOAD:-1}}" WRAP_UP_SCHEDULED_CORES_CMD="${CORES_CMD-echo 4}" \
    WRAP_UP_SCHEDULED_WRAP_UP="$tmp/wrap-up.sh" WRAP_UP_ISSUE_REPO="${ISSUE_REPO-o/r}" WRAP_UP_CALL_TIMEOUT="${CALL_TIMEOUT:-20}" \
    ${ROUND_LIMIT:+WRAP_UP_SCHEDULED_REPO_LIMIT="$ROUND_LIMIT"} ${KILL_GRACE:+WRAP_UP_SCHEDULED_KILL_GRACE="$KILL_GRACE"} \
    ${PRECHECK_TIMEOUT:+WRAP_UP_PRECHECK_TIMEOUT="$PRECHECK_TIMEOUT"} \
    WRAP_UP_SCHEDULED_LOAD_WAIT="${LOAD_WAIT:-0}" ${LOAD_RETRIES:+WRAP_UP_SCHEDULED_LOAD_RETRIES="$LOAD_RETRIES"} \
    FAKE_CALLS="$calls" FAKE_FAIL_CODE="${FAKE_FAIL_CODE:-3}" FAKE_FAIL_REPO="${FAIL_REPO:-none}" FAKE_ORCA="${FAKE_ORCA:-ready}" FAKE_BLOCK="${FAKE_BLOCK:-}" \
    FAKE_REPOS="${FAKE_REPOS:-ok}" FAKE_REPO_LIST="$tmp/repos.json" FAKE_SLEEP="${FAKE_SLEEP:-}" \
    FAKE_GH_LOG="$ghlog" FAKE_GH_OPEN="$tmp/gh-open.json" FAKE_GH_LIST_FAIL="${FAKE_GH_LIST_FAIL:-}" FAKE_GH_PUBLIC="${FAKE_GH_PUBLIC:-}" \
    ORCA_CLI_COMMAND=/nonexistent/orca WRAP_UP_FLEET_CONFIG=/caller/fleet.json \
    FAKE_FREE_KB="${FREE_KB:-}" FAKE_DF_FAIL="${DF_FAIL:-}" FAKE_DF_LOG="$tmp/df.log" FAKE_PRIO_LOG="$tmp/prio.log" \
    ${BOARD_DONE_COORDINATOR_CONF:+BOARD_DONE_COORDINATOR_CONF="$BOARD_DONE_COORDINATOR_CONF"} \
    ${WRAP_UP_BOARD_DONE:+WRAP_UP_BOARD_DONE="$WRAP_UP_BOARD_DONE"} \
    ${BOARD_DONE_CALLS:+BOARD_DONE_CALLS="$BOARD_DONE_CALLS"} \
    ${WRAP_UP_BOARD_CLEAN:+WRAP_UP_BOARD_CLEAN="$WRAP_UP_BOARD_CLEAN"} \
    ${BOARD_CLEAN_CALLS:+BOARD_CLEAN_CALLS="$BOARD_CLEAN_CALLS"} \
    ${BOARD_TIMEOUT:+WRAP_UP_SCHEDULED_BOARD_TIMEOUT="$BOARD_TIMEOUT"} \
    bash "$script" --scheduled "$@"
}
# Bounded wait on a file the other side creates (no sleeps: it ends the moment the file exists, or after ~20 s of polling).
waitfor() { local i=0; while [ ! -e "$1" ] && [ "$i" -lt 200000 ]; do i=$((i+1)); done; [ -e "$1" ]; }
reset() {
  rm -rf "$calls" "$log" "$detail" "$ghlog" "$tmp/gh-open.json" "$tmp/state"/* "$tmp/app"/* "$tmp/home/.local/bin"/* "$tmp/home/.orca/cli/bin"/* "$tmp/prio.log" "$tmp/df.log"
  FAKE_BLOCK=; FAKE_ORCA=ready; FAKE_REPOS=ok; FAKE_SLEEP=; LOAD=1; FAIL_REPO=none; ROUND_PATH=; APP_BIN=; ROUND_LIMIT=; CALL_TIMEOUT=; FAKE_GH_LIST_FAIL=; KILL_GRACE=; FAKE_GH_PUBLIC=; PRECHECK_TIMEOUT=; LOAD_WAIT=; LOAD_RETRIES=; FREE_KB=; DF_FAIL=; unset ISSUE_REPO
  unset LOAD_CMD CORES_CMD BOARD_DONE_COORDINATOR_CONF WRAP_UP_BOARD_DONE BOARD_DONE_CALLS WRAP_UP_BOARD_CLEAN BOARD_CLEAN_CALLS BOARD_TIMEOUT
}

reset
round; status=$?
check 'normal round exits 0' test "$status" -eq 0
check 'normal round runs the git repos Orca lists, and no folder' test "$(ncalls)" -eq 2
check 'a repo runs without --fleet and with the caller config cleared' has "args=--apply --repo $repo_b fleet_config=<unset>" "$calls"
check 'wrap-up runs with ORCA_CLI_COMMAND unset' test "$(grep -c 'orca_cmd=<unset>' "$calls")" -eq 2
check 'a round writes exactly one line' test "$(lines)" -eq 1
check 'the line is a summary' has 'round ok: repos=2' "$log"
check 'kept items with their reasons go to the detail log' has 'unpushed commits' "$detail"
check 'the summary log stays free of per item output' lacks 'unpushed commits' "$log"
check 'lock released after the round' test ! -e "$tmp/state/wrap-up-scheduled.lock"

reset
FAKE_BLOCK="$tmp/block" round & holder=$!
waitfor "$tmp/block.started"
round; status=$?
check 'overlapping round exits 0' test "$status" -eq 0
check 'overlapping round does no work' test "$(ncalls)" -eq 1
check 'overlapping round logs the live holder' has 'already running' "$log"
: > "$tmp/block.release"
wait "$holder"
check 'first round finished after release' test "$(ncalls)" -eq 2
check 'lock released after overlap' test ! -e "$tmp/state/wrap-up-scheduled.lock"

reset
( exit 0 ) & dead=$!; wait "$dead"
mkdir -p "$tmp/state/wrap-up-scheduled.lock"; echo "$dead" > "$tmp/state/wrap-up-scheduled.lock/pid"
round; status=$?
check 'stale lock round exits 0' test "$status" -eq 0
check 'stale lock is taken over and work runs' test "$(ncalls)" -eq 2
check 'stale lock takeover logged' has 'stale lock' "$log"
reset
sleep 30 & other=$!
mkdir -p "$tmp/state/wrap-up-scheduled.lock"; echo "$other" > "$tmp/state/wrap-up-scheduled.lock/pid"
round
check 'live pid of another program does not hold the lock' test "$(ncalls)" -eq 2
kill "$other" 2>/dev/null; wait "$other" 2>/dev/null

# A lock with no pid (a legacy directory, or an empty file) counts as live until it is old enough to be stale.
lockpath="$tmp/state/wrap-up-scheduled.lock"
reset
mkdir -p "$lockpath"
round; status=$?
check 'pid-less lock directory is treated as live' test "$status" -eq 0 -a "$(ncalls)" -eq 0
check 'pid-less lock directory logs the skip' has 'already running' "$log"
check 'pid-less lock directory is left alone' test -d "$lockpath"
reset
: > "$lockpath"
round
check 'pid-less lock file is treated as live' test "$(ncalls)" -eq 0
check 'pid-less lock file is left alone' test -e "$lockpath"
touch -t 202001010000 "$lockpath"
round
check 'an old pid-less lock file is taken over' test "$(ncalls)" -eq 2
check 'old pid-less takeover logged' has 'stale lock' "$log"
reset
mkdir -p "$lockpath"; touch -t 202001010000 "$lockpath"
round
check 'an old pid-less lock directory is taken over' test "$(ncalls)" -eq 2

# The lock never shows without its pid: a round that is held mid-run exposes a lock holding that round's pid.
reset
rm -f "$tmp/block.started" "$tmp/block.release"
FAKE_BLOCK="$tmp/block" round & holder=$!
waitfor "$tmp/block.started"
check 'the live lock holds a pid' test -s "$lockpath"
: > "$tmp/block.release"
wait "$holder"
rm -f "$tmp/block.started" "$tmp/block.release"

# Two rounds that both judge the lock stale leave exactly one owner.
race_ok=1
for i in 1 2 3 4 5 6 7 8 9 10; do
  reset
  rm -f "$tmp/block.started" "$tmp/block.release"
  ( exit 0 ) & dead=$!; wait "$dead"
  echo "$dead" > "$lockpath"
  FAKE_BLOCK="$tmp/block" round & r1=$!
  FAKE_BLOCK="$tmp/block" round & r2=$!
  FAKE_BLOCK="$tmp/block" round & r3=$!
  FAKE_BLOCK="$tmp/block" round & r4=$!
  waitfor "$tmp/block.started"
  j=0; while ! [ "$(grep -c 'skip' "$log" 2>/dev/null)" -ge 3 ] 2>/dev/null && [ "$j" -lt 200000 ]; do j=$((j+1)); done
  n=$(ncalls)
  : > "$tmp/block.release"
  wait "$r1" "$r2" "$r3" "$r4"
  [ "$n" -eq 1 ] && [ "$(ncalls)" -eq 2 ] || race_ok=0
done
check 'two racing takeovers of a stale lock leave one owner' test "$race_ok" -eq 1
check 'lock released after the race' test ! -e "$lockpath"

reset
FAKE_ORCA=fail round; status=$?
check 'orca unavailable exits 0' test "$status" -eq 0
check 'orca unavailable runs no wrap-up' test "$(ncalls)" -eq 0
check 'orca unavailable logs why' has 'Orca not ready' "$log"
reset
FAKE_ORCA=starting round; status=$?
check 'orca not ready runs no wrap-up' test "$status" -eq 0 -a "$(ncalls)" -eq 0

# A hung Orca must not hold the lock for ever.
reset
FAKE_ORCA=hang CALL_TIMEOUT=1 round; status=$?
check 'a hung orca status ends as a skip' test "$status" -eq 0 -a "$(ncalls)" -eq 0
check 'a hung orca status logs why' has 'Orca not ready' "$log"

# Load limit from cores: skip at 0.7 per core or more.
reset
LOAD=20 round; status=$?
check 'load above the limit exits 0' test "$status" -eq 0
check 'load above the limit runs nothing' test "$(ncalls)" -eq 0
check 'load above the limit logs why' has 'load 20' "$log"
check 'a load skip leaves a structured marker as the last log line' bash -c 'tail -n 1 "$1" | grep -Eq "skip: LOAD_SKIP host=[^ ]+ load=20 cores=4 retries=3 "' _ "$log"
# #2406: the load is rechecked a few times before the round is skipped.
reset
rm -f "$tmp/load-reads"
LOAD_CMD="echo x >> '$tmp/load-reads'; [ \$(wc -l < '$tmp/load-reads') -ge 3 ] && echo 1 || echo 20" round
check 'a load that drops during the rechecks runs the round' test "$(ncalls)" -eq 2
check 'a recovered load leaves no skip marker' lacks 'LOAD_SKIP' "$log"
reset
rm -f "$tmp/load-reads"
LOAD_RETRIES=1 LOAD_CMD="echo x >> '$tmp/load-reads'; echo 20" round
check 'the rechecks are bounded' test "$(wc -l < "$tmp/load-reads" | tr -d ' ')" -eq 2 -a "$(ncalls)" -eq 0
reset
reset
LOAD=2.8 round
check 'load at exactly 0.7 per core is skipped' test "$(ncalls)" -eq 0
reset
LOAD=2.79 round
check 'load just under 0.7 per core runs' test "$(ncalls)" -eq 2
reset
LOAD=6 CORES_CMD='echo 10' round
check 'the limit follows the core count' test "$(ncalls)" -eq 2
reset
LOAD_CMD='echo nonsense' round; status=$?
check 'unreadable load runs nothing and exits 0' test "$status" -eq 0 -a "$(ncalls)" -eq 0
check 'unreadable load is a failure line' has 'round failed: load unreadable' "$log"
reset
CORES_CMD='echo 0' round
check 'unreadable cores runs nothing' test "$(ncalls)" -eq 0
check 'unreadable cores is a failure line' has 'round failed: cores unreadable' "$log"
# The real load and core reads work in a bare environment: on macOS sysctl is outside /usr/bin:/bin.
reset
LOAD_CMD= CORES_CMD= round
check 'the real load and cores read in a bare environment' lacks 'unreadable' "$log"

# Repos come from orca repo list.
reset
FAKE_REPOS=fail round; status=$?
check 'unreadable repo list runs nothing and exits 0' test "$status" -eq 0 -a "$(ncalls)" -eq 0
check 'unreadable repo list is a failure line' has 'round failed: cannot read orca repo list' "$log"
reset
FAKE_REPOS=refused round
check 'a refused repo list is a failure line' has 'round failed: cannot read orca repo list' "$log"

# Lookup of the CLI. fake_cli <dir>: an orca in that directory. The wrap-up child must see the one the lookup chose first on PATH.
fake_cli() { cp "$tmp/orca" "$1/orca"; }
stale="$tmp/home/.orca/cli/bin"
reset
fake_cli "$tmp/app"; fake_cli "$stale"
APP_BIN="$tmp/app" ROUND_PATH="$stale:$tmp/nobin" round
check 'the app CLI wins, even over a stale CLI first on PATH' has "orca=$tmp/app/orca" "$calls"
reset
fake_cli "$stale"
round
check 'orca on PATH wins over the stale CLI' has "orca=$tmp/bin/orca" "$calls"
reset
fake_cli "$tmp/home/.local/bin"; fake_cli "$stale"
ROUND_PATH="$tmp/nobin" round
check '~/.local/bin wins over the stale CLI' has "orca=$tmp/home/.local/bin/orca" "$calls"
reset
fake_cli "$stale"
ROUND_PATH="$tmp/nobin" round
check '~/.orca/cli/bin is used when nothing else exists' has "orca=$stale/orca" "$calls"
reset
ROUND_PATH="$tmp/nobin" round; status=$?
check 'no CLI runs nothing and exits 0' test "$status" -eq 0 -a "$(ncalls)" -eq 0
check 'no CLI is a failure line, not a skip' has 'round failed: no orca CLI' "$log"
check 'no CLI writes no skip line' lacks 'skip:' "$log"

reset
FAIL_REPO="$repo_a" round; status=$?
check 'failing repo does not stop the next' test "$(ncalls)" -eq 2
check 'failing repo is a failure line with its exit code' has "round failed: repo $repo_a exit 3" "$log"
check 'a failed round writes one line' test "$(lines)" -eq 1
check 'round with a failing repo exits 0' test "$status" -eq 0

# Two failures in a row open one issue, and only one.
reset
FAIL_REPO="$repo_a" round
check 'one failed round opens no issue' test "$(nissues)" -eq 0
FAIL_REPO="$repo_a" round
check 'two failed rounds in a row open an issue' test "$(nissues)" -eq 1
check 'the issue goes to the issue repo' has 'issue create --repo o/r' "$ghlog"
check 'the issue body names the failure' has "repo ~/repo-a exit 3" "$ghlog"
check 'the issue body hides the home path' lacks "$tmp/home" "$ghlog"
FAIL_REPO="$repo_a" round
check 'a third failed round opens no duplicate' test "$(nissues)" -eq 1
reset
ISSUE_REPO= FAIL_REPO="$repo_a" round; ISSUE_REPO= FAIL_REPO="$repo_a" round
check 'no issue repo set opens no issue' test "$(nissues)" -eq 0
check 'no issue repo set never touches gh' lacks 'gh issue' "$ghlog"
check 'no issue repo set says so' has 'issue: WRAP_UP_ISSUE_REPO is not set' "$log"
reset
FAKE_GH_PUBLIC=1 FAIL_REPO="$repo_a" round; FAKE_GH_PUBLIC=1 FAIL_REPO="$repo_a" round
check 'a public issue repo opens no issue' test "$(nissues)" -eq 0
check 'a public issue repo says so' has 'issue: o/r is not private' "$log"
reset
FAIL_REPO="$repo_a" round; round; FAIL_REPO="$repo_a" round
check 'a good round resets the count' test "$(nissues)" -eq 0
reset
FAIL_REPO="$repo_a" round; LOAD=20 round; FAIL_REPO="$repo_a" round
check 'a skip neither counts nor resets' test "$(nissues)" -eq 1
reset
ROUND_PATH="$tmp/nobin" round; ROUND_PATH="$tmp/nobin" round
check 'no CLI counts as a failed round' test "$(nissues)" -eq 1
reset
FAIL_REPO="$repo_a" round
FAKE_GH_LIST_FAIL=1 FAIL_REPO="$repo_a" round
check 'an unreadable issue list opens nothing' test "$(nissues)" -eq 0
check 'an unreadable issue list is logged' has 'issue: cannot read open issues' "$log"
FAIL_REPO="$repo_a" round
check 'the next failed round opens the issue' test "$(nissues)" -eq 1
reset
echo '[{"title":"wrap-up: scheduled rounds failing on another-host-xx"}]' > "$tmp/gh-open.json"
FAIL_REPO="$repo_a" round; FAIL_REPO="$repo_a" round
check 'an issue with another title is no duplicate' test "$(nissues)" -eq 1

reset
# Headroom: the cap is round limit minus elapsed seconds, so a long enough round keeps a tick of the clock from lowering the default.
PRECHECK_TIMEOUT=3000 round
check 'each child gets the default per-repo budget' test "$(grep -c 'budget=900 ' "$calls")" -eq 2
reset
# No override and no time spent: the first child keeps the full default budget even though the round limit (540) is lower.
# SECONDS can tick over before the first repo, so allow a few tries; without the exemption every try gets 540 or less.
first_budget=0
for _ in 1 2 3; do
  reset; round
  first_budget=$(sed -n '1s/.* budget=\([0-9]*\) .*/\1/p' "$calls")
  [ "$first_budget" = 900 ] && break
done
check 'a fresh default round gives the first child the full default budget' test "$first_budget" = 900
reset
ROUND_LIMIT=10 FAKE_SLEEP=3 round; status=$?
check 'a round with slow repos exits 0' test "$status" -eq 0
check 'a slow first repo does not block the second' test "$(ncalls)" -eq 2
reset
ROUND_LIMIT=1 KILL_GRACE=1 FAKE_SLEEP=30 round; status=$?
check 'a hung repo run is killed and exits 0' test "$status" -eq 0
check 'a hung repo run is a failure line' has 'round failed:' "$log"
check 'a hung repo run names the killed repo' has "repo $repo_a exit 124" "$log"
check 'the repo after a hung one still runs' test "$(ncalls)" -eq 2
# A hung inner call has its own process group, so stopping the outer one must reach it too.
eval "$(sed -n '/^run_limited() {/,/^}/p' "$script")"
inner=$(declare -f run_limited)
run_limited 1 bash -c "$inner; run_limited 60 sleep 4711" || true
check 'stopping a run stops its inner bounded calls' test -z "$(pgrep -f 'sleep 4711' || true)"
reset
round
check 'a repo run knows it is a scheduled child' has 'child=1 ' "$calls"
check 'a repo without team files is left alone' lacks 'repo-other' "$calls"

reset
mkdir -p "$(dirname "$log")"
head -c 5300000 /dev/zero > "$log"
round
check 'big log is rotated once' test -f "$log.1" -a "$(wc -c < "$log.1" | tr -d ' ')" -gt 5000000
check 'new log starts small' test "$(wc -c < "$log" | tr -d ' ')" -lt 100000

# Child --apply must keep worker-pane-close sweep budget lines in the scheduled detail log (not /dev/null).
reset
real_git=$(command -v git)
pane_stub="$tmp/home/pane-sweep-stub"
mini="$tmp/home/mini-repo"
origin="$tmp/home/mini-origin"
detail="$tmp/home/round-detail.log"
mkdir -p "$mini/.agents" "$(dirname "$pane_stub")"
cat > "$pane_stub" <<'EOS'
#!/usr/bin/env bash
if [ "$#" -eq 0 ]; then
  echo 'sweep: deadline reached, 4 pane record(s) left'
fi
exit 0
EOS
chmod +x "$pane_stub"
"$real_git" init -q --bare "$origin"
"$real_git" init -q -b main "$mini"
git -C "$mini" config user.email 't@example.invalid'
git -C "$mini" config user.name T
git -C "$mini" commit -qm init --allow-empty
git -C "$mini" remote add origin "$origin"
git -C "$mini" push -q -u origin main
: > "$mini/.agents/head-checks.conf"
cat > "$tmp/bin/gh-apply" <<'FAKE'
#!/usr/bin/env bash
case "$1 $2 $3" in
  'repo view --json') echo '{"defaultBranchRef":{"name":"main"}}' ;;
  'api repos/{owner}/{repo}/pages') echo '{"source":null}' ;;
  'api --paginate repos/{owner}/{repo}/branches?protected=true&per_page=100') echo '[]' ;;
  'pr list') echo '[]' ;;
  *) exit 2 ;;
esac
FAKE
cat > "$tmp/bin/orca-apply" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'terminal list --json') echo '{"ok":true,"result":{"truncated":false,"hostScope":{"hostIds":["local"],"omittedHostIds":[]},"terminals":[]}}' ;;
  'environment list --json') echo '{"ok":true,"result":{"environments":[]}}' ;;
  *run-list*--json*) echo '{"ok":true,"result":{"runs":[]}}' ;;
  *worker-list*--json*) echo '{"ok":true,"result":{"workers":[],"scope":{"source":"flag"}}}' ;;
  *) exit 2 ;;
esac
FAKE
chmod +x "$tmp/bin/gh-apply" "$tmp/bin/orca-apply"
printf '#!/usr/bin/env bash\nexit 1\n' > "$tmp/bin/lsof"; chmod +x "$tmp/bin/lsof"
env -i HOME="$tmp/home" PATH="$tmp/bin/orca-apply:$tmp/bin/gh-apply:$tmp/tools:/usr/bin:/bin" \
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 WRAP_UP_RECENT_MIN=0 WRAP_UP_CALL_TIMEOUT=30 \
  WRAP_UP_STATE_DIR="$tmp/state" WRAP_UP_SCRATCH_ROOT="$tmp/no-scratch" WRAP_UP_LOOSE_ROOT="$tmp/no-loose" \
  WRAP_UP_CLONE_ROOT="$tmp/no-clones" ORCA_CLI_COMMAND="$tmp/bin/orca-apply" WORKER_PANE_CLOSE="$pane_stub" \
  bash "$script" --apply --repo "$mini" >>"$detail" 2>&1 || true
check 'scheduled child detail log keeps pane sweep budget line' has 'sweep: deadline reached, 4 pane record(s) left' "$detail"

# A hung worker-pane-close.sh must be cut off by run_limited using the time-left budget.
pane_hang="$tmp/home/pane-hang-stub"
cat > "$pane_hang" <<'EOS'
#!/usr/bin/env bash
sleep 30
EOS
chmod +x "$pane_hang"
: > "$detail"
p_start=$SECONDS
run_limited 5 env -i HOME="$tmp/home" PATH="$tmp/bin/orca-apply:$tmp/bin/gh-apply:$tmp/tools:/usr/bin:/bin" \
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 WRAP_UP_RECENT_MIN=0 WRAP_UP_CALL_TIMEOUT=30 \
  WRAP_UP_PANE_TIMEOUT=1 WRAP_UP_TOTAL_TIMEOUT=2 \
  WRAP_UP_STATE_DIR="$tmp/state" WRAP_UP_SCRATCH_ROOT="$tmp/no-scratch" WRAP_UP_LOOSE_ROOT="$tmp/no-loose" \
  WRAP_UP_CLONE_ROOT="$tmp/no-clones" ORCA_CLI_COMMAND="$tmp/bin/orca-apply" WORKER_PANE_CLOSE="$pane_hang" \
  bash "$script" --apply --repo "$mini" >>"$detail" 2>"$tmp/pane-stderr" || true; cat "$tmp/pane-stderr" >> "$detail"
p_elapsed=$((SECONDS - p_start))
check 'hung pane close is cut off by bounded helper within budget' test "$p_elapsed" -lt 4
check 'hung pane close is noted as a timeout, not a failure' has 'Warning: worker-pane-close timed out' "$detail"
check 'the timeout warning is written to stderr' grep -q 'Warning: worker-pane-close timed out' "$tmp/pane-stderr"
check 'hung pane close does not fail the repo' not_has 'worker panes: worker-pane-close exited' "$detail"

# Multi-repo scheduled round stops starting new repos when its budget is spent and logs which repos it skipped.
reset
b_start=$SECONDS
# SECONDS ticks in whole seconds, so setup before the repo loop can eat one second of the round budget at random.
# The budget is 3s (9 - 2 * 3), so a lost second still leaves the first repo room to start; its 4s run outlasts the
# budget and ends before the kill (child limit 2 to 3s + 3s grace), so the second repo is always the one skipped.
PRECHECK_TIMEOUT=9 KILL_GRACE=3 ROUND_LIMIT=5 FAKE_SLEEP=4 round; status=$?
b_elapsed=$((SECONDS - b_start))
check 'budgeted multi-repo round exits 0' test "$status" -eq 0
check 'budgeted multi-repo round finishes within precheck timeout' test "$b_elapsed" -le 9
check 'budgeted multi-repo round stops starting new repos when budget is spent' test "$(ncalls)" -eq 1
check 'budgeted multi-repo round logs skipped repo in summary log' has "skipped=$repo_b" "$log"
check 'budgeted multi-repo round logs skipped repo in detail log' has "skip repo $repo_b" "$detail"

reset
round --dry-run
check 'scheduled dry-run passes --dry-run to the child' has "args=--dry-run --repo $repo_a" "$calls"
check 'scheduled dry-run does not apply' lacks 'args=--apply' "$calls"
check 'scheduled dry-run records per-repo seconds' has "repo $repo_a seconds=" "$detail"

# The coordinator's round moves board cards on every host. Other hosts leave the board alone.
# fleet-watch stays out of it: that pass only alerts, and this round already owns the board.
reset
board_conf="$tmp/home/coordinator.conf"
board_stub="$tmp/board-done-stub"
clean_stub="$tmp/board-clean-stub"
export BOARD_DONE_CALLS="$tmp/board-done-calls" BOARD_CLEAN_CALLS="$tmp/board-clean-calls"
printf 'coordinator %s\n' "$(hostname -s)" > "$board_conf"
cat > "$board_stub" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$BOARD_DONE_CALLS"
exit 0
EOS
cat > "$clean_stub" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$BOARD_CLEAN_CALLS"
exit 0
EOS
chmod +x "$board_stub" "$clean_stub"
: > "$BOARD_DONE_CALLS"; : > "$BOARD_CLEAN_CALLS"
BOARD_DONE_COORDINATOR_CONF="$board_conf" WRAP_UP_BOARD_DONE="$board_stub" WRAP_UP_BOARD_CLEAN="$clean_stub" round
check 'coordinator round runs board-done across the fleet' has '--fleet --apply' "$BOARD_DONE_CALLS"
check 'coordinator round cleans Done cards across the fleet' has '--fleet --apply' "$BOARD_CLEAN_CALLS"
check 'coordinator round still records round ok' has 'round ok: repos=2' "$log"
: > "$BOARD_DONE_CALLS"; : > "$BOARD_CLEAN_CALLS"
BOARD_DONE_COORDINATOR_CONF="$board_conf" WRAP_UP_BOARD_DONE="$board_stub" WRAP_UP_BOARD_CLEAN="$clean_stub" round --dry-run
check 'coordinator dry run asks board-done not to set cards' has '--fleet --dry-run' "$BOARD_DONE_CALLS"
check 'coordinator dry run asks board-clean not to delete cards' has '--fleet --dry-run' "$BOARD_CLEAN_CALLS"
# The board steps share what is left of the precheck limit; with none left they are skipped and the round still ends itself.
: > "$BOARD_DONE_CALLS"; : > "$BOARD_CLEAN_CALLS"; rm -f "$log"
PRECHECK_TIMEOUT=30 KILL_GRACE=25 BOARD_DONE_COORDINATOR_CONF="$board_conf" WRAP_UP_BOARD_DONE="$board_stub" WRAP_UP_BOARD_CLEAN="$clean_stub" round
check 'spent round budget skips board-done' test ! -s "$BOARD_DONE_CALLS"
check 'spent round budget skips board-clean' test ! -s "$BOARD_CLEAN_CALLS"
check 'spent round budget is logged' has 'skip: board-done (round budget spent)' "$log"
check 'round still reports ok after skipping the board' has 'round ok: repos=' "$log"
printf 'coordinator someone-else\n' > "$board_conf"
: > "$BOARD_DONE_CALLS"; : > "$BOARD_CLEAN_CALLS"
BOARD_DONE_COORDINATOR_CONF="$board_conf" WRAP_UP_BOARD_DONE="$board_stub" WRAP_UP_BOARD_CLEAN="$clean_stub" round
check 'a non-coordinator round leaves the board alone' test ! -s "$BOARD_DONE_CALLS"
check 'a non-coordinator round leaves Done cards alone' test ! -s "$BOARD_CLEAN_CALLS"

# Host-wide sweeps run once per round: the first repo runs them, every later repo is told to skip them.
reset
round >/dev/null
check 'the first repo runs the host-wide sweeps' has "args=--apply --repo $repo_a fleet_config=<unset> orca_cmd=<unset> budget=" "$calls"
check 'the first repo is not asked to skip them' test "$(grep -F -- "--repo $repo_a" "$calls" | grep -c 'skip=\[\]')" -eq 1
check 'a later repo skips the host-wide sweeps' test "$(grep -F -- "--repo $repo_b" "$calls" | grep -c 'skip=\[1\]')" -eq 1
# A repo that held the lock (exit 75) did not run them, so the next repo still does.
reset
FAKE_FAIL_CODE=75 FAIL_REPO="$repo_a" round >/dev/null
check 'a locked first repo hands the host-wide sweeps to the next repo' test "$(grep -F -- "--repo $repo_b" "$calls" | grep -c 'skip=\[\]')" -eq 1
# One repo failing does not stop the board steps; the round is still recorded as failed.
reset
board_conf="$tmp/home/coordinator.conf"; board_stub="$tmp/board-done-stub"; clean_stub="$tmp/board-clean-stub"
export BOARD_DONE_CALLS="$tmp/board-done-calls" BOARD_CLEAN_CALLS="$tmp/board-clean-calls"
printf 'coordinator %s\n' "$(hostname -s)" > "$board_conf"
: > "$BOARD_DONE_CALLS"; : > "$BOARD_CLEAN_CALLS"
BOARD_DONE_COORDINATOR_CONF="$board_conf" WRAP_UP_BOARD_DONE="$board_stub" WRAP_UP_BOARD_CLEAN="$clean_stub" FAIL_REPO="$repo_a" round
check 'a failed repo still runs board-done' has '--fleet --apply' "$BOARD_DONE_CALLS"
check 'a failed repo still runs board-clean' has '--fleet --apply' "$BOARD_CLEAN_CALLS"
check 'a failed repo still logs a failed round' has 'round failed:' "$log"

# A board-clean that runs out of time stops itself: wrap-up passes it a budget under the step limit (#1922).
reset
rm -f "$log" "$detail"
printf 'coordinator %s\n' "$(hostname -s)" > "$board_conf"
BOARD_TIMEOUT=10 BOARD_DONE_COORDINATOR_CONF="$board_conf" WRAP_UP_BOARD_DONE="$board_stub" round
check 'an out of time board-clean logs the budget line' has 'board-clean: time budget spent; the cards left are cleaned next round' "$detail"
check 'an out of time board-clean exits 0, not 124' lacks 'board-clean exit' "$log"
check 'an out of time board-clean is not named as timed out' lacks 'board-clean timed out' "$log"
# A board step that is still killed leaves what it already printed in the detail log.
reset
rm -f "$log" "$detail"
printf 'coordinator %s\n' "$(hostname -s)" > "$board_conf"
printf 'import time\nprint("progress before the kill")\ntime.sleep(30)\n' > "$tmp/board-slow.py"
BOARD_TIMEOUT=10 BOARD_DONE_COORDINATOR_CONF="$board_conf" WRAP_UP_BOARD_DONE="$board_stub" WRAP_UP_BOARD_CLEAN="$tmp/board-slow.py" round
check 'the cut short step was killed' has 'board-clean exit 124' "$log"
check 'a cut short board step keeps its output in the detail log' has 'progress before the kill' "$detail"
# reset must clear BOARD_TIMEOUT so a later check never inherits the budget (set plainly here, so the check tests reset alone).
BOARD_TIMEOUT=10; reset
check 'reset clears BOARD_TIMEOUT' test -z "${BOARD_TIMEOUT-}"

# #2585: LOW_DISK is checked before load. One LOAD_SKIP in a row at most. A low disk, or a second busy round, runs at low priority.
low_prio_ok() { # renice on this process, then the tool this OS uses for I/O (taskpolicy on macOS, ionice on Linux)
  grep -Eq '^renice -n 19 -p [0-9]+$' "$tmp/prio.log" 2>/dev/null || return 1
  case "$OSTYPE" in darwin*) grep -Eq '^taskpolicy -b -p [0-9]+$' "$tmp/prio.log" ;; *) grep -Eq '^ionice -c 3 -p [0-9]+$' "$tmp/prio.log" ;; esac
}
probe_path_ok() { case "$OSTYPE" in darwin*) grep -Fqx -- '-Pk /System/Volumes/Data' "$tmp/df.log" ;; *) grep -Fqx -- '-Pk /' "$tmp/df.log" ;; esac; }
streak_file="$tmp/state/wrap-up-scheduled.load-skips"
reset
LOAD=20 round; status=$?
check 'a first busy round on a healthy disk is skipped' test "$status" -eq 0 -a "$(ncalls)" -eq 0
check 'the skip logs its streak' has 'skip: LOAD_SKIP' "$log"
check 'the skip streak is recorded as 1' test "$(cat "$streak_file")" = 1
check 'the skip does not lower priority' test ! -s "$tmp/prio.log"
check 'the disk probe reads the data volume on macOS' probe_path_ok
check 'a healthy disk logs no LOW_DISK' lacks 'LOW_DISK' "$log"
LOAD=20 round
check 'a second busy round in a row runs' test "$(ncalls)" -eq 2
check 'the second busy round runs at low CPU and I/O priority' low_prio_ok
check 'a completed round ends the streak' test ! -e "$streak_file"

reset
FREE_KB=$((56 * 1048576)) LOAD=20 round
check 'LOW_DISK at high load runs and does not skip' test "$(ncalls)" -eq 2
check 'LOW_DISK at high load logs the disk, not a skip' has 'LOW_DISK host=' "$log"
check 'LOW_DISK at high load lowers priority' low_prio_ok
check 'LOW_DISK at high load does not start the streak' test ! -e "$streak_file"

reset
FREE_KB=$((56 * 1048576)) LOAD=1 round
check 'LOW_DISK at normal load runs at low priority' test "$(ncalls)" -eq 2 -a -n "$(cat "$tmp/prio.log" 2>/dev/null)"

reset
DF_FAIL=1 LOAD=20 round
check 'an unreadable disk runs and does not skip' test "$(ncalls)" -eq 2
check 'an unreadable disk logs why, not LOW_DISK' lacks 'LOW_DISK' "$log"
check 'an unreadable disk lowers priority' low_prio_ok

reset
LOAD=20 round
LOAD=1 round
LOAD=20 round
check 'a normal round between two busy rounds resets the streak' has 'skip streak=1' "$log"
check 'the busy round after a normal one skips again' test "$(ncalls)" -eq 2

reset
echo garbled > "$streak_file"
LOAD=20 round
check 'a garbled streak file counts as skipped, so the round runs' test "$(ncalls)" -eq 2
check 'and the garbled streak is cleared at the end' test ! -e "$streak_file"

printf '%s tests passed; %s failed\n' "$passed" "$failed"
test "$failed" -eq 0
