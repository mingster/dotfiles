#!/usr/bin/env bash
# elon-tick.sh (#1790) against fake gh, orca, pgrep, worker-watch, fleet-watch automation status and log, and mailbox.
# Each case starts from a healthy fixture (prints OK), breaks one thing, and expects that check's ACTION line.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$root/script/tests/lib/asdf-pin.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
tests=0

mkdir -p "$work/bin"
# Fakes log every call. Any verb other than the reads elon-tick needs exits 9, so a write fails the case.
cat > "$work/bin/gh" <<'GH'
#!/usr/bin/env bash
echo "gh $*" >> "$FX/calls"
# pr view detail comes only from $FX/gh-view-<repo>-<n>.json, never from the list row; missing or .fail exits 1.
if [[ "$1 $2 $4" == "pr view -R" ]]; then
  f="$FX/gh-view-${5//\//_}-$3.json"
  [[ -e "$f" && ! -e "$f.fail" ]] || exit 1
  cat "$f"; exit 0
fi
[[ "$1 $2 $5 $6" == "pr list --state open" || "$1 $2 $5 $6" == "issue list --state open" ]] \
  || { echo "MUTATE gh $*" >> "$FX/calls"; exit 9; }
f="$FX/gh-$1-${4//\//_}.json"
[[ -e "$f.fail" ]] && exit 1
if [[ -e "$f" ]]; then cat "$f"; else echo '[]'; fi
GH
cat > "$work/bin/orca" <<'ORCA'
#!/usr/bin/env bash
echo "orca $*" >> "$FX/calls"
case "$1 $2" in
  "environment list") cat "$FX/envs.json" ;;
  "repo list") echo '{"ok":true,"result":{"repos":[]}}' ;;
  "orchestration task-list")
    if [[ " $* " == *" --full "* ]]; then cat "$FX/tasks-full.json"; else cat "$FX/tasks.json"; fi ;;
  "orchestration run-list")
    host=local
    [[ " $* " =~ \ --environment\ ([^ ]+) ]] && host=${BASH_REMATCH[1]}
    [[ -e "$FX/runs-$host.fail" ]] && exit 1
    if [[ -e "$FX/runs-$host.json" ]]; then cat "$FX/runs-$host.json"; else echo '{"ok":true,"result":{"runs":[]}}'; fi ;;
  "terminal list")
    echo '{"ok":true,"result":{"terminals":[],"truncated":false}}' ;;
  "orchestration worker-list")
    host=local run='' state=''
    [[ " $* " =~ \ --on\ ([^ ]+) ]] && host=${BASH_REMATCH[1]}
    [[ " $* " =~ \ --environment\ ([^ ]+) ]] && host=${BASH_REMATCH[1]}
    [[ " $* " =~ \ --run\ ([^ ]+) ]] && run=${BASH_REMATCH[1]}
    [[ " $* " =~ \ --terminal-state\ ([^ ]+) ]] && state=${BASH_REMATCH[1]}
    if [[ -n "$run" && -x "$FX/worker-list-$host-$run.sh" ]]; then exec "$FX/worker-list-$host-$run.sh"; fi
    f="$FX/workers-$host-$state.json"
    [[ " $* " == *" --full "* && -e "$FX/workers-$host-$state-full.json" ]] && f="$FX/workers-$host-$state-full.json"
    [[ " $* " =~ \ --cursor\ ([^ ]+) ]] && f="$FX/workers-$host-$state-${BASH_REMATCH[1]}.json"
    [[ -e "$FX/workers-$host.fail" ]] && exit 1
    if [[ -e "$f" ]]; then cat "$f"; else echo '{"ok":true,"result":{"workers":[]}}'; fi ;;
  *) echo "MUTATE orca $*" >> "$FX/calls"; exit 9 ;;
esac
ORCA
cat > "$work/bin/pgrep" <<'PGREP'
#!/usr/bin/env bash
echo "pgrep $*" >> "$FX/calls"
[[ -e "$FX/waiter" && "$*" == *"--run run_t"*"--wait"* ]]
PGREP
# bash -c (the protected-paths.sh lookup) exits 1 when $FX/gate.fail exists; every other bash is the real one.
real_bash=$(command -v bash)
cat > "$work/bin/bash" <<BASH
#!$real_bash
[[ \${1:-} == -c && -e "\$FX/gate.fail" ]] && exit 1
exec "$real_bash" "\$@"
BASH
chmod +x "$work/bin/"*

now=$(date +%s)

# Healthy fixture: one live owner on PR o/proj#50 (Closes #40) with Review PASS, nothing else waiting. It has no ready issue,
# so the backlog floor is off here; the #2920 cases turn it back on.
reset() {
  FX="$work/fx"
  rm -rf "$FX"; mkdir -p "$FX/root/.claude/bin"
  export FX
  cat > "$FX/config.json" <<EOF
{"pr_watch":{"repos":["o/proj","o/dot"]},"repo_roots":{"o/proj":"$FX/root"},"work_order":{"target_workers":1,"ready_floor":0}}
EOF
  mkdir -p "$FX/home/.local/state/agent-team"
  heavy_state "$now" '{}' '[]'

  echo '{"ok":true,"result":{"environments":[]}}' > "$FX/envs.json"
  echo '{"ok":true,"result":{"tasks":[{"id":"t1","status":"dispatched","title":"#40|fullstack-dev"}]}}' > "$FX/tasks.json"
  echo '{"ok":true,"result":{"tasks":[{"id":"t1","task_title":"#40|fullstack-dev","spec":"Refs o/proj#40\nRole: fullstack-dev"}]}}' > "$FX/tasks-full.json"
  worker live in_progress > "$FX/workers-local-active.json"
  echo '[{"number":50,"title":"fix 40","body":"Closes #40","headRefName":"mingster/issue-40","headRefOid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","comments":[{"body":"Review: PASS head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]}]' \
    > "$FX/gh-pr-o_proj.json"
  echo '[{"number":40,"title":"bug","body":"","labels":[]}]' > "$FX/gh-issue-o_proj.json"
  touch "$FX/waiter"
  view 50 '{"files":[{"path":"script/x.sh"}],"isDraft":false,"createdAt":"2026-12-02T01:00:00Z",'"$detail_rest"'}'
  # The fleet-watch automation (#1838): install-fleet-automations.sh --status output and the wrapper log, one finished pass now.
  printf 'fleet-watch: enabled\nwrap-up-daily: enabled\n' > "$FX/fw.status"
  fw_end 60
  printf '#!/usr/bin/env bash\necho "ctx_a term_a OK"\n' > "$FX/ww.sh"
  # check-fleet-status.py --count stand in (#2022): prints $FX/real (default 1, the one live row), exits 1 with $FX/real.fail.
  printf '#!/usr/bin/env bash\n[[ -e "$FX/real.fail" ]] && exit 1\ncat "$FX/real" 2>/dev/null || echo 1\n' > "$FX/rc.sh"
  printf '#!/usr/bin/env bash\necho "mailbox $*" >> "$FX/calls"\n' > "$FX/root/.claude/bin/support-mailbox.sh"
  : > "$FX/calls"
}

# The headRefOid, comments and statusCheckRollup a readable gh pr view answer carries (#2330).
detail_rest='"headRefOid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","comments":[],"statusCheckRollup":[]'

# view <n> <json>: the gh pr view answer for o/proj#<n>.
view() { printf '%s' "$2" > "$FX/gh-view-o_proj-$1.json"; }

# heavy_state <at> <hosts json> <unread json> [open_asks json]: the fleet-watch state with its heavy job report (#2068).
heavy_state() {
  # macOS bash 3.2 keeps the backslash in "${4:-{\}}", so the default is set here instead.
  local asks=${4:-}
  [[ -n $asks ]] || asks='{}'
  printf '{"open_asks":%s,"heavy_jobs":{"at":%s,"hosts":%s,"unread":%s}}' "$asks" "$1" "$2" "$3" \
    > "$FX/home/.local/state/agent-team/fleet-watch.state.json"
}

# worker <liveness> <outcome> [workspace]: a worker-list reply with one row for dispatch ctx_a, task t1.
worker() {
  printf '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_a","taskId":"t1","state":"ready","outcome":"%s","liveness":"%s","terminalState":"active","workspace":"%s"}]}}' \
    "$2" "$1" "${3:-/x/workspaces/proj/issue-40}"
}

# workers "<dispatch> <task> <outcome> <workspace>"...: a worker-list reply with one live row per argument.
workers() {
  local rows='' sep='' d t o ws
  for row in "$@"; do
    read -r d t o ws <<<"$row"
    rows+="$sep{\"dispatchId\":\"$d\",\"taskId\":\"$t\",\"state\":\"ready\",\"outcome\":\"$o\",\"liveness\":\"live\",\"terminalState\":\"active\",\"workspace\":\"$ws\"}"
    sep=,
  done
  printf '{"ok":true,"result":{"workers":[%s]}}' "$rows"
}

# fw_end <seconds ago> [message]: the log of one pass that ended then: fleet-watch's own UTC line (default `pass ok`), then
# the wrapper's phase=end line in local time.
fw_end() {
  python3 -c '
import sys, time
at, message = time.time() - int(sys.argv[1]), sys.argv[2]
print(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(at)), message)
print(time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(at)), "host=h automation=fleet-watch run=r phase=end exit=0 duration=30s summary=ok")
' "$1" "${2:-pass ok 30.0s; live=1; started=0}" > "$FX/fw.log"
}

tick() {
  set +e
  out=$(env -u FLEET_WATCH_STATE HOME="$FX/home" PATH="$work/bin:$PATH" ELON_TICK_FW_STATUS="cat $FX/fw.status" ELON_TICK_FW_LOG="$FX/fw.log" ELON_TICK_WORKER_WATCH="$FX/ww.sh" ELON_TICK_REAL_COUNT="bash $FX/rc.sh" \
    bash "$root/script/elon-tick.sh" --run run_t --config "$FX/config.json" 2>&1)
  rc=$?
  set -e
}

fail() { printf 'FAIL: %s\n%s\n' "$1" "$out" >&2; exit 1; }

expect() {
  local label=$1 want=$2
  tick
  [[ $out == *"$want"* ]] || fail "$label: expected \"$want\""
  [[ $rc -eq 1 ]] || fail "$label: exit $rc, want 1"
  [[ $out != *"OK nothing to do"* ]] || fail "$label: printed OK next to an action"
  ! grep -q MUTATE "$FX/calls" || fail "$label: a write call was made: $(grep MUTATE "$FX/calls")"
  tests=$((tests + 1))
}

reset; tick
[[ $out == "OK nothing to do" && $rc -eq 0 ]] || fail "healthy fixture prints OK"
tests=$((tests + 1))

# GitHub budget: one pr list and one issue list per repo, nothing else.
for kind in pr issue; do
  for repo in o/proj o/dot; do
    n=$(grep -c "^gh $kind list -R $repo " "$FX/calls" || true)
    [[ $n -eq 1 ]] || fail "budget: $n x gh $kind list $repo"
  done
done
[[ $(grep -c '^gh ' "$FX/calls") -eq 4 ]] || fail "budget: $(grep '^gh ' "$FX/calls")"
tests=$((tests + 1))

reset; printf 'fleet-watch: disabled\n' > "$FX/fw.status"
expect 'W1 automation disabled' '[W1] Orca automation fleet-watch is disabled'
reset; printf 'wrap-up-daily: enabled\n' > "$FX/fw.status"
expect 'W1 automation missing' '[W1] Orca automation fleet-watch is missing'
reset; fw_end 1200
expect 'W1 no pass for 10 minutes' '[W1] Orca automation fleet-watch finished no real pass (pass ok) in the last 10 minutes'
reset; rm "$FX/fw.log"
expect 'W1 no log' '[W1] Orca automation fleet-watch finished no real pass (pass ok) in the last 10 minutes'

# A pass that found no coordinator ends too, and watches nothing (#2997).
reset; fw_end 60 'no coordinator run live=0 started=0'
expect 'W1 only empty passes' '[W1] Orca automation fleet-watch finished no real pass (pass ok) in the last 10 minutes'
# One real pass inside the window keeps it healthy, whatever ended after it.
reset; fw_end 400; cp "$FX/fw.log" "$FX/fw.first"; fw_end 60 'no coordinator run live=0 started=0'
cat "$FX/fw.first" "$FX/fw.log" > "$FX/fw.both"; mv "$FX/fw.both" "$FX/fw.log"; tick
[[ $out == "OK nothing to do" && $rc -eq 0 ]] || fail "W1 a pass ok 400 seconds ago is still fresh"
tests=$((tests + 1))

# fleet-watch writes long head-checks receipts into the same log, after the pass lines (#2014).
reset; for i in $(seq 300); do echo "  receipt line $i"; done >> "$FX/fw.log"; tick
[[ $out == "OK nothing to do" && $rc -eq 0 ]] || fail "W1 fresh pass followed by 300 receipt lines is not stale"
tests=$((tests + 1))

reset; rm "$FX/waiter"
expect 'M6 no waiter' '[M6] no inbox waiter for run_t'

reset; printf '#!/usr/bin/env bash\necho "ctx_a term_a IDLE > "\nexit 4\n' > "$FX/ww.sh"
expect 'W2 idle worker' '[W2] worker ctx_a is IDLE'

reset; printf '#!/usr/bin/env bash\necho "ctx_a term_a OK"\necho "CONFLICTING_PR o/r#41 mingster/issue-41"\nexit 4\n' > "$FX/ww.sh"
expect 'W2 conflicting PR' '[W2] PR o/r#41 (mingster/issue-41) has merge conflicts; tell its builder to merge origin/main now'

# worker-watch checks the configured pr_watch repos for conflicts, not the folder the tick runs in.
reset; printf '#!/usr/bin/env bash\necho "ctx_a term_a OK"\necho "$WORKER_WATCH_PR_REPOS" > "%s/ww-repos"\n' "$FX" > "$FX/ww.sh"
tick; [[ "$(cat "$FX/ww-repos")" == "o/proj o/dot" ]] || fail "worker-watch gets pr_watch repos (got $(cat "$FX/ww-repos"))"
tests=$((tests + 1))

reset; heavy_state "$now" '{}' '[]' "{\"msg_1\":{\"at\":$((now - 3600)),\"dispatch\":\"ctx_a\",\"answered\":false}}"
expect 'W5 unanswered ask' '[W5] unanswered ask msg_1 from ctx_a for 60 minutes'

reset; heavy_state "$now" '{}' '[]' "{\"msg_1\":{\"at\":$((now - 60)),\"dispatch\":\"ctx_a\",\"answered\":false}}"
tick; [[ $out == "OK nothing to do" ]] || fail 'W5 a fresh ask is not an action'
tests=$((tests + 1))

reset; worker live in_progress /x/workspaces/proj/issue-41 > "$FX/workers-local-active.json"
echo '{"ok":true,"result":{"tasks":[{"id":"t1","title":"#41|fullstack-dev"}]}}' > "$FX/tasks.json"
echo '{"ok":true,"result":{"tasks":[]}}' > "$FX/tasks-full.json"
expect 'M1 orphan PR' '[M1] ORPHAN PR o/proj#50'

reset; rm "$FX/workers-local-active.json"
echo '{"ok":true,"result":{"environments":[{"id":"e1","name":"h1"}]}}' > "$FX/envs.json"
worker live in_progress > "$FX/workers-h1-active.json"
tick; [[ $out == "OK nothing to do" ]] || fail 'M1 a live owner on a paired host counts'
tests=$((tests + 1))

reset; touch "$FX/workers-h1.fail"
echo '{"ok":true,"result":{"environments":[{"id":"e1","name":"h1"}]}}' > "$FX/envs.json"
expect 'M1 unreadable host' '[M1] NOT CHECKED: host h1 worker list unreadable'

# A shared parent on a second Refs line (an epic) does not make a worker the owner of every PR under it.
reset; worker live in_progress /x/workspaces/proj/issue-41 > "$FX/workers-local-active.json"
echo '{"ok":true,"result":{"tasks":[{"id":"t1","title":"#41|fullstack-dev"}]}}' > "$FX/tasks.json"
echo '{"ok":true,"result":{"tasks":[{"id":"t1","spec":"Refs o/proj#41\nRefs #40\nRole: fullstack-dev"}]}}' > "$FX/tasks-full.json"
echo '[{"number":50,"title":"fix 45","body":"Refs #40","headRefName":"mingster/issue-45","comments":[]},{"number":41,"title":"x","body":"","headRefName":"b","comments":[]}]' \
  > "$FX/gh-pr-o_proj.json"
expect 'M1 epic Refs is not ownership' '[M1] ORPHAN PR o/proj#50'

# M5 reads the task's own Refs line only; a closed epic on a later Refs line is not a defect.
reset; echo '{"ok":true,"result":{"tasks":[{"id":"t1","spec":"Refs o/proj#40\nRefs #5, #6\nRole: fullstack-dev"}]}}' > "$FX/tasks-full.json"
tick; [[ $out == "OK nothing to do" ]] || fail 'M5 later Refs line is not checked'
tests=$((tests + 1))

reset; printf '#!/usr/bin/env bash\necho "ctx_a term_a UNKNOWN_COVERAGE"\nexit 4\n' > "$FX/ww.sh"
expect 'W2 unreadable screen' '[W2] NOT CHECKED: worker ctx_a screen unreadable'

# A worker on an unverifiable host link, or in a retained terminal still in progress, is live (as in fleet-watch.py).
reset; worker unverifiable in_progress > "$FX/workers-local-active.json"
tick; [[ $out == "OK nothing to do" ]] || fail 'M1 unverifiable owner is live'
tests=$((tests + 1))

# worker-list pages: the owner on page 2 is found.
reset; printf '{"ok":true,"result":{"workers":[],"nextCursor":"c1"}}' > "$FX/workers-local-active.json"
worker live in_progress > "$FX/workers-local-active-c1.json"
tick; [[ $out == "OK nothing to do" ]] || fail 'M1 owner on the second worker-list page'
tests=$((tests + 1))

reset; worker live succeeded > "$FX/workers-local-active.json"
expect 'M2 done worker owns open PR' '[M2] do not release ctx_a yet: it owns open PR o/proj#50'

reset; rm "$FX/workers-local-active.json"
worker live succeeded | sed 's/"terminalState":"active"/"terminalState":"retained"/' > "$FX/workers-local-retained.json"
expect 'M2 retained done worker' '[M2] do not release ctx_a yet: it owns open PR o/proj#50'

# M2 stays quiet once the PR has a new live owner: the finished ctx_a may be released.
reset; workers "ctx_a t1 succeeded /x/workspaces/proj/issue-40" "ctx_b t1 in_progress /x/workspaces/proj/issue-40-b" \
  > "$FX/workers-local-active.json"
tick; [[ $out == "OK nothing to do" ]] || fail 'M2 a PR with a new live owner is not flagged'
tests=$((tests + 1))

# A verifier (verify-* worktree) is not an owner: alone it leaves the PR orphaned, and done it is not M2.
reset; workers "ctx_v t1 in_progress /x/workspaces/proj/verify-40" > "$FX/workers-local-active.json"
expect 'M1 a live verifier is not an owner' '[M1] ORPHAN PR o/proj#50'
reset; workers "ctx_a t1 in_progress /x/workspaces/proj/issue-40" "ctx_v t1 succeeded /x/workspaces/proj/verify-40" \
  > "$FX/workers-local-active.json"
tick; [[ $out == "OK nothing to do" ]] || fail 'M2 a finished verifier is not an owner'
tests=$((tests + 1))

# M8: ctx_h runs ready issue #44 and fleet-watch did not start it. The next issue is the P0 #46 before the older P2 #45.
m8() {
  workers "ctx_a t1 in_progress /x/workspaces/proj/issue-40" "ctx_h t2 in_progress /x/workspaces/proj/issue-44" \
    > "$FX/workers-local-active.json"
  echo '{"ok":true,"result":{"tasks":[{"id":"t1","status":"dispatched","title":"#40|fullstack-dev"},{"id":"t2","status":"dispatched","title":"#44|fullstack-dev"}]}}' \
    > "$FX/tasks.json"
  local acc='## Acceptance\n- [ ] done'
  printf '[{"number":40,"title":"bug","body":"","labels":[]},
    {"number":44,"title":"a","body":"%s","labels":[{"name":"status:進行中"}],"createdAt":"2026-11-01T00:00:00Z"},
    {"number":45,"title":"b","body":"%s","labels":[{"name":"ready-for-agent"},{"name":"P2"}],"createdAt":"2026-11-02T00:00:00Z"},
    {"number":46,"title":"c","body":"%s","labels":[{"name":"ready-for-agent"},{"name":"P0"}],"createdAt":"2026-11-03T00:00:00Z"}]' \
    "$acc" "$acc" "$acc" > "$FX/gh-issue-o_proj.json"
}
reset; m8
expect 'M8 hand started ready issue' '[M8] ctx_h runs ready issue o/proj#44, which fleet-watch did not start'
[[ $out == *'[M8] next by the fleet-watch queue key: o/proj#46;'* ]] || fail 'M8 prints the next issue by the queue key'

# The next issue follows the configured repo order, then Web before Android, as fleet-watch does (#2915).
# o/dot #60 is P1 and older, but o/proj is configured first. With the repos swapped, #60 comes first.
m8_order() {
  m8
  printf '[{"number":40,"title":"bug","body":"","labels":[]},
    {"number":44,"title":"a","body":"## Acceptance\\n- [ ] done","labels":[{"name":"status:進行中"}]},
    {"number":45,"title":"feat(android): b","body":"## Acceptance\\n- [ ] done","labels":[{"name":"ready-for-agent"},{"name":"P2"}],"createdAt":"2026-11-02T00:00:00Z"},
    {"number":46,"title":"feat(web): c","body":"## Acceptance\\n- [ ] done","labels":[{"name":"ready-for-agent"},{"name":"P2"}],"createdAt":"2026-11-03T00:00:00Z"}]' \
    > "$FX/gh-issue-o_proj.json"
  printf '[{"number":60,"title":"d","body":"## Acceptance\\n- [ ] done","labels":[{"name":"ready-for-agent"},{"name":"P1"}],"createdAt":"2026-11-01T00:00:00Z"}]' \
    > "$FX/gh-issue-o_dot.json"
}
reset; m8_order
expect 'M8 next issue in configured repo and platform order' '[M8] next by the fleet-watch queue key: o/proj#46;'
reset; m8_order; sed -i.bak 's#"o/proj","o/dot"#"o/dot","o/proj"#' "$FX/config.json"
expect 'M8 next issue with the repos swapped' '[M8] next by the fleet-watch queue key: o/dot#60;'

reset; m8; printf '{"open_asks":{},"heavy_jobs":{"at":%d,"hosts":{},"unread":[]},"own_dispatches":{"ctx_h":{"kind":"issue"}}}' "$now" > "$FX/home/.local/state/agent-team/fleet-watch.state.json"
tick; [[ $out == "OK nothing to do" ]] || fail 'M8 a worker fleet-watch started is not flagged'
tests=$((tests + 1))

head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa old=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
# pr50 <comment body>...: PR o/proj#50 at $head with these comments, oldest first.
pr50() {
  local c='' sep='' b
  for b in "$@"; do c+="$sep{\"body\":\"$b\"}"; sep=,; done
  printf '[{"number":50,"title":"fix 40","body":"Closes #40","headRefName":"mingster/issue-40","headRefOid":"%s","comments":[%s]}]' \
    "$head" "$c" > "$FX/gh-pr-o_proj.json"
}

reset; pr50 "Review: PASS head=$head" "Verdict: FAIL head=$head\\nmissing test"
expect 'M7 Verdict FAIL' "[M7] o/proj#50 latest receipt is \"Verdict: FAIL head=$head\"; send the defect to ctx_a"

reset; pr50 "Review: FAIL head=$head" "Verdict: PASS head=$head"
expect 'M7 Review FAIL beside a Verdict PASS' "[M7] o/proj#50 latest receipt is \"Review: FAIL head=$head\""

reset; pr50 "Verdict: FAIL head=$old" "Review: PASS head=$head"
tick; [[ $out == "OK nothing to do" ]] || fail 'M7 a FAIL at an older head is not current'
tests=$((tests + 1))

reset; pr50 "Review: FAIL head=$head" "Review: PASS head=$head"
tick; [[ $out == "OK nothing to do" ]] || fail 'M7 a newer PASS of the same kind replaces the FAIL'
tests=$((tests + 1))

reset; echo '{"ok":true,"result":{"tasks":[{"id":"t1","spec":"Refs o/proj#40\nRole: fullstack-dev, rework PR 41"}]}}' > "$FX/tasks-full.json"
expect 'M5 closed PR in Role line' '[M5] brief of ctx_a names #41, which is closed or missing'

reset; echo '{"ok":true,"result":{"tasks":[{"id":"t1","spec":"Refs o/proj#39\nRole: fullstack-dev"}]}}' > "$FX/tasks-full.json"
expect 'M5 closed Refs issue' '[M5] brief of ctx_a names #39, which is closed or missing in o/proj'

reset; echo '[{"number":40,"title":"bug","body":"","labels":[]},{"number":42,"title":"b","body":"Blocked by #40","labels":[{"name":"ready-for-agent"}]}]' \
  > "$FX/gh-issue-o_proj.json"
expect 'M4 ready but blocked' '[M4] o/proj#42 is ready-for-agent but waits on open #40; do not start it until they close'

reset; echo '[{"number":40,"title":"bug","body":"","labels":[]},{"number":43,"title":"b","body":"## Blocked by\n- #7","labels":[{"name":"blocked"}]}]' \
  > "$FX/gh-issue-o_proj.json"
expect 'M4 blocked with closed blockers' '[M4] o/proj#43 is labeled blocked but every blocker closed; relabel it ready-for-agent'

# A range ("#38 through #41") covers the open #40 between its ends.
reset; echo '[{"number":40,"title":"bug","body":"","labels":[]},{"number":43,"title":"b","body":"- Blocked by: #38 through #41.","labels":[{"name":"blocked"}]}]' \
  > "$FX/gh-issue-o_proj.json"
tick; [[ $out == "OK nothing to do" ]] || fail 'M4 a blocker range holds an open issue'
tests=$((tests + 1))

reset; echo '[{"number":40,"title":"bug","body":"Waiting on: vendor@example.com since 2026-11-20","labels":[]}]' > "$FX/gh-issue-o_proj.json"
# The real search prints `uid | date | from | subject | read` rows, then a `support-mailbox: N mail(s) shown` line.
printf '#!/usr/bin/env bash\necho "mailbox $*" >> "$FX/calls"\necho "7 | Fri, 21 Nov 2026 | vendor@example.com | Re: review | unread"\necho "support-mailbox: 1 mail(s) shown from INBOX."\n' \
  > "$FX/root/.claude/bin/support-mailbox.sh"
expect 'M3 vendor mail' '[M3] o/proj#40 waits on a vendor and the mailbox has 1 match(es): 7 | Fri, 21 Nov 2026 | vendor@example.com | Re: review | unread'
grep -q '^mailbox search --from vendor@example.com --limit 10 --since 2026-11-20$' "$FX/calls" || fail 'M3 mailbox args'

reset; echo '[{"number":40,"title":"bug","body":"Waiting on: vendor@example.com since 2026-11-20","labels":[]}]' > "$FX/gh-issue-o_proj.json"
printf '#!/usr/bin/env bash\necho "support-mailbox: 0 mail(s) shown from INBOX."\n' > "$FX/root/.claude/bin/support-mailbox.sh"
tick; [[ $out == "OK nothing to do" ]] || fail 'M3 no mail is not an action'
tests=$((tests + 1))

reset; echo '[{"number":40,"title":"bug","body":"Waiting on: vendor@example.com since 2026-11-20","labels":[]}]' > "$FX/gh-issue-o_proj.json"
printf '#!/usr/bin/env bash\necho "support-mailbox: no credential" >&2\nexit 1\n' > "$FX/root/.claude/bin/support-mailbox.sh"
expect 'M3 mailbox unreadable' '[M3] NOT CHECKED: o/proj#40 mailbox: support-mailbox: no credential'

# #2260: W3 says why workers are below target, from what fleet-watch recorded. Every reason text below exists only in the fixture
# state file, so no elon-tick code can have produced it.
set_fw_state() { # <key> <json value>: add one key to the fleet-watch state fixture
  python3 - "$FX/home/.local/state/agent-team/fleet-watch.state.json" "$1" "$2" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d[sys.argv[2]] = json.loads(sys.argv[3])
json.dump(d, open(p, 'w'))
PY
}
under() { reset; sed -i.bak 's/"target_workers":1/"target_workers":3/' "$FX/config.json"; }
ready_issues() { # numbers of ready-for-agent issues, plus issue 47 (blocked label) and 48 (needs-triage)
  cat > "$FX/gh-issue-o_proj.json" <<'JSON'
[{"number":44,"title":"a","body":"## Acceptance\n- x","labels":[{"name":"ready-for-agent"}]},
 {"number":45,"title":"b","body":"## Acceptance\n- x","labels":[{"name":"ready-for-agent"}]},
 {"number":46,"title":"c","body":"## Acceptance\n- x","labels":[{"name":"ready-for-agent"}]},
 {"number":47,"title":"held","body":"## Acceptance\n- x","labels":[{"name":"ready-for-agent"},{"name":"blocked"}]}]
JSON
}

under
echo '[{"number":40,"title":"bug","body":"","labels":[]},{"number":44,"title":"b","body":"## Acceptance\n- x","labels":[{"name":"ready-for-agent"}]}]' \
  > "$FX/gh-issue-o_proj.json"
expect 'W3 underfill header' '[W3] underfill: 1 live of 3 target'
[[ $out == *'o/proj#44: not examined by fleet-watch yet (no recorded reason)'* ]] || fail 'W3 ready issue with no entry'
[[ $out != *'idle_seats_mean_grill'* ]] || fail 'W3 a ready issue exists, so no idle_seats line'

# #2022: W3 prints the real count (a live agent with recent activity), not Orca's rows. Orca lists 1 live row here.
under
echo '[{"number":44,"title":"b","body":"## Acceptance\n- x","labels":[{"name":"ready-for-agent"}]}]' > "$FX/gh-issue-o_proj.json"
echo 2 > "$FX/real"
expect 'W3 prints the real count' '[W3] underfill: 2 live of 3 target (Orca lists 1)'

reset; echo 0 > "$FX/real"
echo '[{"number":44,"title":"b","body":"## Acceptance\n- x","labels":[{"name":"ready-for-agent"}]}]' > "$FX/gh-issue-o_proj.json"
expect 'W3 real count below Orca rows' '[W3] underfill: 0 live of 1 target (Orca lists 1)'

under; touch "$FX/real.fail"
expect 'W3 falls back to Orca rows when the real count is unreadable' '[W3] underfill: 1 live of 3 target'

# Fresh recorded reasons print, old ones do not, a hold label issue is not "not examined".
under; ready_issues
set_fw_state issue_scan_skips "{\"o/proj\": {\"44\": {\"reason\": \"zz_recorded_by_fleet_watch\", \"at\": $now}, \"46\": {\"reason\": \"old reason\", \"at\": $((now - 1801))}}}"
expect 'W3 prints the recorded reason' 'o/proj#44: zz_recorded_by_fleet_watch'
[[ $out == *'o/proj#45: not examined by fleet-watch yet (no recorded reason)'* ]] || fail 'W3 ready issue with no entry'
[[ $out == *'o/proj#46: not examined by fleet-watch yet'* && $out != *'old reason'* ]] || fail 'W3 an entry older than 1800 s is not printed'
[[ $out != *'o/proj#47'* ]] || fail 'W3 a hold label issue is not ready and has no entry'

# A fresh stop prints its line and no "not examined" line.
under; ready_issues
set_fw_state issue_scan_stop "{\"reason\": \"zz_stop_reason\", \"at\": $now}"
expect 'W3 prints the scan stop' 'fleet-watch stopped the issue scan: zz_stop_reason'
[[ $out != *'not examined'* ]] || fail 'W3 a stop explains the unexamined issues'
under; ready_issues
set_fw_state issue_scan_stop "{\"reason\": \"zz_stop_reason\", \"at\": $((now - 1801))}"
expect 'W3 an old stop is ignored' 'o/proj#44: not examined by fleet-watch yet'
[[ $out != *'zz_stop_reason'* ]] || fail 'W3 an old stop must not print'

# No ready issue: the idle_seats line is added, and a fresh reason for a needs-triage issue still prints.
under
tick
[[ $out == *'[W3] underfill: 1 live of 3 target'* && $out == *'no ready-for-agent issue: run idle_seats_mean_grill (start architect-pm to brief or unblock issues)'* ]] || fail 'W3 no ready issue prints the idle_seats line'
under
echo '[{"number":48,"title":"lint","body":"x","labels":[{"name":"needs-triage"}]}]' > "$FX/gh-issue-o_proj.json"
set_fw_state issue_scan_skips "{\"o/proj\": {\"48\": {\"reason\": \"brief_lint: missing zz_section\", \"at\": $now}}}"
expect 'W3 reason for a relabelled issue' 'o/proj#48: brief_lint: missing zz_section'
[[ $out == *'run idle_seats_mean_grill'* ]] || fail 'W3 reason lines never replace the idle_seats line'

# Every ready issue has a live worker: no claim that none exists, no idle_seats line.
under
m8
echo '[{"number":44,"title":"a","body":"## Acceptance\n- x","labels":[{"name":"ready-for-agent"}]}]' > "$FX/gh-issue-o_proj.json"
tick
[[ $out == *'target (Orca lists 2); every ready-for-agent issue has a live worker'* ]] || fail 'W3 all ready issues live'
[[ $out != *'idle_seats_mean_grill'* ]] || fail 'W3 must not claim no ready issue exists'

# #2695: no work_order block in the private config: W3 counts against the fleet-watch.py default target 18.
reset; sed -i.bak 's/,"work_order":{[^}]*}//' "$FX/config.json"; ready_issues
expect 'W3 default target 18 without a work_order block' '[W3] underfill: 1 live of 18 target'
# work_order null turns the target off: no W3 line.
reset; sed -i.bak 's/"work_order":{[^}]*}/"work_order":null/' "$FX/config.json"; ready_issues
tick
[[ $out != *'[W3]'* ]] || fail 'W3 work_order null prints no underfill'
tests=$((tests + 1))

# #2920, #3340: fewer than twelve (work_order.ready_floor default) unblocked ready issues across the repos prints backlog_floor_low, even with every seat filled.
floor_on() { reset; sed -i.bak 's/,"ready_floor":0//' "$FX/config.json"; }
supply() { # <repo file> <count> <extra labels json> [body] [first number]: append ready-for-agent issues to a repo's list
  python3 - "$FX/gh-issue-$1.json" "$2" "$3" "${4:-}" "${5:-100}" <<'PY'
import json, os, sys
path, count, extra, body, first = sys.argv[1], int(sys.argv[2]), json.loads(sys.argv[3]), sys.argv[4], int(sys.argv[5])
rows = json.load(open(path)) if os.path.exists(path) else []
for n in range(first, first + count):
    issue_body = body if '## Allowed files' in body else (body + ('\n\n' if body else '') + '## Allowed files\n- src/file_%d.sh\n' % n)
    rows.append({'number': n, 'title': 'r', 'body': issue_body, 'labels': [{'name': l} for l in ['ready-for-agent'] + extra]})
json.dump(rows, open(path, 'w'))
PY
}
floor_on; supply o_proj 6 '[]'; supply o_dot 6 '[]'
tick
[[ $out == "OK nothing to do" ]] || fail 'W3 twelve ready issues across two repos meet the floor'
tests=$((tests + 1))
# #3259: twelve ready issues sharing one allowed file count as 1 non-overlapping issue.
floor_on; supply o_proj 12 '[]' $'## Allowed files\n- src/shared.sh\n'
expect 'W3 twelve overlapping ready issues count as one' '[W3] backlog_floor_low: ready_supply=1 floor=12'
floor_on; supply o_proj 6 '[]'; supply o_dot 5 '[]'
expect 'W3 eleven ready issues are under the floor' '[W3] backlog_floor_low: ready_supply=11 floor=12'
for label in blocked ready-for-human needs-triage status:進行中; do
  floor_on; supply o_proj 2 '[]'; supply o_proj 12 "[\"$label\"]" '' 200
  expect "W3 twelve $label issues do not count" '[W3] backlog_floor_low: ready_supply=2 floor=12'
done
# Issue 40 is open, 999 is not, so only the first blocker holds.
floor_on; supply o_proj 2 '[]'; supply o_proj 12 '[]' 'Blocked by #40' 200
expect 'W3 an open blocker does not count' '[W3] backlog_floor_low: ready_supply=2 floor=12'
floor_on; supply o_proj 12 '[]' 'Blocked by #999'
tick
[[ $out == "OK nothing to do" ]] || fail 'W3 a closed blocker counts as ready'
tests=$((tests + 1))
floor_on; sed -i.bak 's/"target_workers":1/"target_workers":1,"ready_floor":2/' "$FX/config.json"; supply o_proj 2 '[]'
tick
[[ $out == "OK nothing to do" ]] || fail 'W3 the configured floor wins over the default'
tests=$((tests + 1))
floor_on; touch "$FX/gh-issue-o_dot.json.fail"
expect 'W3 an unreadable list is not a low supply' '[W3] NOT CHECKED: backlog floor: o/dot issue or PR list unreadable'
[[ $out != *backlog_floor_low* ]] || fail 'W3 an unreadable list never reads as low supply'
floor_on; touch "$FX/gh-pr-o_proj.json.fail"
expect 'W3 an unreadable PR list is not a low supply' '[W3] NOT CHECKED: backlog floor: o/proj issue or PR list unreadable'
[[ $out != *backlog_floor_low* ]] || fail 'W3 an unreadable PR list never reads as low supply'

# #3485: check_backlog_floor passes claimed issues, open PRs, config and live workers to fw.ready_supply.
# An issue covered by an open PR is excluded from ready_supply (previously silent).
floor_on; sed -i.bak 's/"target_workers":1/"target_workers":1,"ready_floor":2/' "$FX/config.json"; supply o_proj 2 '[]'
cat > "$FX/gh-pr-o_proj.json" <<'JSON'
[{"number":50,"title":"fix 40","body":"Closes #40","headRefName":"mingster/issue-40","headRefOid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","state":"OPEN","comments":[{"body":"Review: PASS head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]},
 {"number":51,"title":"fix 101","body":"Closes #101","headRefName":"mingster/issue-101","headRefOid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","state":"OPEN","comments":[{"body":"Review: PASS head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]}]
JSON
view 51 '{"files":[{"path":"src/file_101.sh"}],"isDraft":false,"createdAt":"2026-12-02T01:00:00Z",'"$detail_rest"'}'
expect 'W3 ready issue covered by open PR lowers supply' '[W3] backlog_floor_low: ready_supply=1 floor=2'

# An issue whose Allowed files overlap an open PR's files is excluded from ready_supply.
floor_on; sed -i.bak 's/"target_workers":1/"target_workers":1,"ready_floor":2/' "$FX/config.json"; supply o_proj 2 '[]'
cat > "$FX/gh-pr-o_proj.json" <<'JSON'
[{"number":50,"title":"fix 40","body":"Closes #40","headRefName":"mingster/issue-40","headRefOid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","state":"OPEN","files":[{"path":"src/file_101.sh"}],"comments":[{"body":"Review: PASS head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]}]
JSON
expect 'W3 ready issue overlapping open PR files lowers supply' '[W3] backlog_floor_low: ready_supply=1 floor=2'

# A live status:進行中 claim (backed by live worker ctx_a on #40) excludes an overlapping ready issue.
floor_on; sed -i.bak 's/"target_workers":1/"target_workers":1,"ready_floor":2/' "$FX/config.json"
cat > "$FX/gh-issue-o_proj.json" <<'JSON'
[{"number":40,"title":"claimed","body":"## Allowed files\n- src/file_101.sh\n","labels":[{"name":"status:進行中"}]}]
JSON
supply o_proj 2 '[]'
expect 'W3 ready issue overlapping live claimed issue lowers supply' '[W3] backlog_floor_low: ready_supply=1 floor=2'

# A stale status:進行中 claim (no live worker, no open PR) is dropped when workers are readable.
floor_on; sed -i.bak 's/"target_workers":1/"target_workers":1,"ready_floor":2/' "$FX/config.json"
cat > "$FX/gh-issue-o_proj.json" <<'JSON'
[{"number":40,"title":"bug","body":"","labels":[]},
 {"number":41,"title":"stale claim","body":"## Allowed files\n- src/file_101.sh\n","labels":[{"name":"status:進行中"}]}]
JSON
supply o_proj 2 '[]'
tick
[[ $out == "OK nothing to do" ]] || fail "W3 stale claim with readable workers does not lower ready supply: $out"
tests=$((tests + 1))

# Negative path: when worker list is unreadable (local or paired host), claims fail closed and never raise the ready count.
floor_on; sed -i.bak 's/"target_workers":1/"target_workers":1,"ready_floor":2/' "$FX/config.json"
cat > "$FX/gh-issue-o_proj.json" <<'JSON'
[{"number":40,"title":"bug","body":"","labels":[]},
 {"number":41,"title":"stale claim","body":"## Allowed files\n- src/file_101.sh\n","labels":[{"name":"status:進行中"}]}]
JSON
supply o_proj 2 '[]'
touch "$FX/workers-local.fail"
expect 'W3 unreadable local workers never raises ready supply' '[W3] backlog_floor_low: ready_supply=1 floor=2'

floor_on; sed -i.bak 's/"target_workers":1/"target_workers":1,"ready_floor":2/' "$FX/config.json"
cat > "$FX/gh-issue-o_proj.json" <<'JSON'
[{"number":40,"title":"bug","body":"","labels":[]},
 {"number":41,"title":"stale claim","body":"## Allowed files\n- src/file_101.sh\n","labels":[{"name":"status:進行中"}]}]
JSON
supply o_proj 2 '[]'
echo '{"ok":true,"result":{"environments":[{"id":"e1","name":"h1"}]}}' > "$FX/envs.json"
touch "$FX/workers-h1.fail"
expect 'W3 unreadable paired-host workers never raises ready supply' '[W3] backlog_floor_low: ready_supply=1 floor=2'

# Config overlap_shared_paths is honored by check_backlog_floor (same as fleet-watch).
floor_on
cat > "$FX/config.json" <<EOF
{"pr_watch":{"repos":["o/proj","o/dot"]},"repo_roots":{"o/proj":"$FX/root"},"work_order":{"target_workers":1,"ready_floor":2},"overlap_shared_paths":["src/shared.sh"]}
EOF
supply o_proj 2 '[]' $'## Allowed files\n- src/shared.sh\n'
tick
[[ $out == "OK nothing to do" ]] || fail "W3 configured overlap_shared_paths keeps supply at 2: $out"
tests=$((tests + 1))

# #3485: W4 splits owner issues into ready-to-ask (first 10 + count, Autopilot 5m timer) vs Waiting on: outside party.
reset
cat > "$FX/gh-issue-o_proj.json" <<'JSON'
[{"number":40,"title":"bug","body":"","labels":[]},
 {"number":62,"title":"ask b","body":"Need owner choice","labels":[{"name":"owner"}]},
 {"number":61,"title":"ask a","body":"Need owner choice","labels":[{"name":"owner"}]},
 {"number":63,"title":"vendor","body":"Waiting on: vendor@example.com since 2026-11-20","labels":[{"name":"owner"}]}]
JSON
expect 'W4 owner ready-to-ask names issues and Autopilot timer' '[W4] o/proj has 2 owner issue(s) ready to ask (#61, #62); ask now with a recommended option and arm the 5 minute Autopilot timer in the same turn (reversible questions only)'
[[ $out == *'[W4] o/proj has 1 owner issue(s) waiting on an outside party (#63); monitor the outside reply'* ]] \
  || fail "W4 missing outside-party owner line: $out"
wait_line=$(printf '%s\n' "$out" | grep 'waiting on an outside party')
[[ $wait_line != *ask* && $wait_line != *timer* && $wait_line != *Autopilot* ]] \
  || fail "W4 outside-party line must not tell coordinator to ask or set a timer: $wait_line"
tests=$((tests + 1))

# First 10 issue numbers, then (+N more) count.
reset
python3 - <<'PY' > "$FX/gh-issue-o_proj.json"
import json
rows = [{'number': 40, 'title': 'bug', 'body': '', 'labels': []}]
for n in range(101, 113):
    rows.append({'number': n, 'title': 'q %d' % n, 'body': 'Need decision', 'labels': [{'name': 'owner'}]})
print(json.dumps(rows))
PY
expect 'W4 owner ready-to-ask truncates at 10 plus count' '[W4] o/proj has 12 owner issue(s) ready to ask (#101, #102, #103, #104, #105, #106, #107, #108, #109, #110 (+2 more)); ask now with a recommended option and arm the 5 minute Autopilot timer in the same turn (reversible questions only)'
[[ $out != *'#111'* && $out != *'#112'* ]] || fail "W4 printed issue numbers past first 10: $out"
tests=$((tests + 1))

# Negative path: with only outside-party owner issues, the ready-to-ask line does not print.
reset
cat > "$FX/gh-issue-o_proj.json" <<'JSON'
[{"number":40,"title":"bug","body":"","labels":[]},
 {"number":70,"title":"apple review","body":"Waiting on: Apple App Review since 2026-12-01","labels":[{"name":"owner"}]}]
JSON
expect 'W4 outside-party only prints outside-party line' '[W4] o/proj has 1 owner issue(s) waiting on an outside party (#70); monitor the outside reply'
[[ $out != *'ready to ask'* && $out != *'Autopilot'* ]] || fail "W4 outside-party only must not print ask line: $out"
tests=$((tests + 1))

# Negative path: with no owner issue, neither owner line prints (healthy fixture).
reset; tick
[[ $out == "OK nothing to do" && $out != *'owner issue(s)'* ]] || fail "W4 no owner issue must print neither owner line: $out"
tests=$((tests + 1))

# A fleet-watch with no recent pass has no fresh record: NOT CHECKED, and no reason line.
under; ready_issues; fw_end 3600
set_fw_state issue_scan_skips "{\"o/proj\": {\"44\": {\"reason\": \"zz_recorded_by_fleet_watch\", \"at\": $now}}}"
expect 'W3 stale fleet-watch' '[W3] NOT CHECKED: fleet-watch finished no recent pass'
[[ $out != *'zz_recorded_by_fleet_watch'* && $out != *'not examined'* ]] || fail 'W3 stale fleet-watch prints no reason'

# Unreadable state is NOT CHECKED.
under; printf 'not json' > "$FX/home/.local/state/agent-team/fleet-watch.state.json"
tick
[[ $out == *'[W3] NOT CHECKED'* ]] || fail 'W3 unreadable state is NOT CHECKED'
tests=$((tests + 1))

# W5 brief-lint lines (#2310): the fix queue settle_body_lint owns, and the three fresh lint skip reasons.
entry_line='the lint comment is on the issue'
reset; set_fw_state issue_scan_lint_fix '{"o/proj": {"51": {"hash": "h", "parts": ["Out of scope", "Allowed files"], "at": 1}}}'
expect 'W5 fix entry' '[W5] o/proj#51 issue body fails brief-lint: missing Out of scope and Allowed files; the lint comment is on the issue; start architect-pm to fix the body'
[[ $out == *'ACTION [W5] o/proj#51 '* ]] || fail 'W5 fix entry is an ACTION line'
reset; set_fw_state issue_scan_skips "{\"o/proj\": {\"52\": {\"reason\": \"brief_lint_comment_failed: missing Acceptance\", \"at\": $now}}}"
expect 'W5 comment failed (rows 5 and 11)' '[W5] o/proj#52 issue body fails brief-lint: missing Acceptance; the lint comment did not post, fleet-watch retries each pass'
[[ $out != *"$entry_line"* ]] || fail 'W5 rows 5 and 11 never print the entry line'
reset; set_fw_state issue_scan_skips "{\"o/proj\": {\"53\": {\"reason\": \"brief_lint_tool_failed\", \"at\": $now}}}"
expect 'W5 tool failed (row 7)' '[W5] o/proj#53 brief-lint did not run on the issue body; fleet-watch retries each pass'
[[ $out != *"$entry_line"* ]] || fail 'W5 row 7 never prints the entry line'
reset; set_fw_state issue_scan_skips "{\"o/proj\": {\"54\": {\"reason\": \"brief_lint: start brief missing Allowed files and Grill approved\", \"at\": $now}}}"
expect 'W5 start brief (row 12)' '[W5] o/proj#54 start brief from the newest Acceptance comment fails brief-lint: missing Allowed files and Grill approved; start architect-pm to fix that comment'
[[ $out != *"$entry_line"* ]] || fail 'W5 row 12 never prints the entry line'
# Four parts: a brief_lint reason is longer than 80 characters and prints whole.
reset; set_fw_state issue_scan_skips "{\"o/proj\": {\"57\": {\"reason\": \"brief_lint: start brief missing Out of scope and Verify and Allowed files and Grill approved\", \"at\": $now}}}"
expect 'W5 four part start brief' '[W5] o/proj#57 start brief from the newest Acceptance comment fails brief-lint: missing Out of scope and Verify and Allowed files and Grill approved; start architect-pm to fix that comment'
# An old lint reason, or the start path's own relabel reason, is no W5 line.
reset; set_fw_state issue_scan_skips "{\"o/proj\": {\"55\": {\"reason\": \"brief_lint_tool_failed\", \"at\": $((now - 1801))}, \"56\": {\"reason\": \"brief_lint: missing Acceptance\", \"at\": $now}}}"
tick; [[ $out == "OK nothing to do" ]] || fail 'W5 old or relabel lint reasons print nothing'
# A fleet-watch with no recent pass: NOT CHECKED, and no lint line.
reset; fw_end 3600; set_fw_state issue_scan_lint_fix '{"o/proj": {"51": {"hash": "h", "parts": ["zz_part"], "at": 1}}}'
expect 'W5 stale fleet-watch' '[W5] NOT CHECKED: fleet-watch finished no recent pass'
[[ $out != *'zz_part'* ]] || fail 'W5 stale fleet-watch prints no lint line'
tests=$((tests + 1))
# Owner sign-off (#2314): an orphan PR on an owner gated path asks the owner, not a builder.
# orphan: no live owner for o/proj#50 (the live worker is on issue 41).
orphan() {
  reset; worker live in_progress /x/workspaces/proj/issue-41 > "$FX/workers-local-active.json"
  echo '{"ok":true,"result":{"tasks":[{"id":"t1","title":"#41|fullstack-dev"}]}}' > "$FX/tasks.json"
  echo '{"ok":true,"result":{"tasks":[]}}' > "$FX/tasks-full.json"
}
signoff='[W4] owner sign-off: o/proj#50 (fix 40) waits for the owner'"'"'s signature since opened 2026-12-02T01:00:00Z; ask the owner once, citing any recorded owner decision first (owner-decisions.sh)'
no_orphan() { [[ $out != *"ORPHAN PR o/proj#50"* ]] || fail "$1: printed ORPHAN"; }

orphan
expect 'M1 orphan PR detail is read' '[M1] ORPHAN PR o/proj#50'
[[ $(grep -c '^gh pr view 50 -R o/proj --json files,isDraft,createdAt,headRefOid,comments,statusCheckRollup$' "$FX/calls") -eq 1 ]] \
  || fail "M1 view once per orphan PR: $(grep '^gh pr view' "$FX/calls")"
grep -q '^gh pr list -R o/proj --state open --limit 200 --json number,title,body,headRefName,headRefOid,labels,comments,isDraft,createdAt,files,statusCheckRollup,mergeable,mergeStateStatus,state$' "$FX/calls" \
  || fail "M1 pr list fields changed: $(grep '^gh pr list' "$FX/calls")"

orphan; view 50 '{"files":[{"path":"docs/intent/x/spec.md"}],"isDraft":true,"createdAt":"2026-12-02T01:00:00Z",'"$detail_rest"'}'
expect 'M1 draft intent PR waits for sign-off' "$signoff"; no_orphan 'M1 draft intent PR'

orphan; view 50 '{"files":[{"path":"README.md"},{"path":".claude/hooks/x.sh"}],"isDraft":false,"createdAt":"2026-12-02T01:00:00Z",'"$detail_rest"'}'
expect 'M1 hook PR waits for sign-off' "$signoff"; no_orphan 'M1 hook PR'

orphan; view 50 '{"files":[{"path":"docs/intent/x/spec.md"}],"isDraft":false,"createdAt":"2026-12-02T01:00:00Z",'"$detail_rest"'}'
expect 'M1 non-draft intent PR is ORPHAN (known limit)' '[M1] ORPHAN PR o/proj#50'
[[ $out != *"owner sign-off"* ]] || fail 'M1 non-draft intent PR printed sign-off'

for draft in true false; do
  orphan; view 50 '{"files":[{"path":"script/x.sh"}],"isDraft":'"$draft"',"createdAt":"2026-12-02T01:00:00Z",'"$detail_rest"'}'
  expect "M1 code PR draft=$draft is ORPHAN" '[M1] ORPHAN PR o/proj#50'
  [[ $out != *"owner sign-off"* ]] || fail "M1 code PR draft=$draft printed sign-off"
done

notchecked='[M1] NOT CHECKED: PR detail o/proj#50 (fix 40): '
hundred=$(python3 -c 'import json; print(json.dumps({"files": [{"path": "f%d" % i} for i in range(100)], "isDraft": False, "createdAt": "x", "headRefOid": "a" * 40, "comments": [], "statusCheckRollup": []}))')
for bad in FAIL '{}' 'not json' '{"files":[{}],"isDraft":false,"createdAt":"x",'"$detail_rest"'}' '{"files":[{"path":3}],"isDraft":false,"createdAt":"x",'"$detail_rest"'}' \
    "$hundred" '{"files":[{"path":".claude/hooks/x.sh"}],"createdAt":"x",'"$detail_rest"'}' '{"files":[{"path":".claude/hooks/x.sh"}],"isDraft":true,'"$detail_rest"'}'; do
  orphan
  if [[ $bad == FAIL ]]; then touch "$FX/gh-view-o_proj-50.json.fail"; else view 50 "$bad"; fi
  expect "M1 unreadable detail ${bad:0:40}" "$notchecked"
  [[ $out == *"; do not dispatch a PR owner until it reads"* ]] || fail "M1 unreadable detail ${bad:0:40}: no tail"
  no_orphan "M1 unreadable detail ${bad:0:40}"
  [[ $out != *"owner sign-off"* ]] || fail "M1 unreadable detail ${bad:0:40}: printed sign-off"
done

# A failed protected-paths.sh lookup is not "no gated path".
orphan; view 50 '{"files":[{"path":".claude/hooks/x.sh"}],"isDraft":false,"createdAt":"2026-12-02T01:00:00Z",'"$detail_rest"'}'
touch "$FX/gate.fail"
expect 'M1 gate lookup fails' "$notchecked"
no_orphan 'M1 gate lookup fails'
[[ $out != *"owner sign-off"* ]] || fail 'M1 gate lookup fails: printed sign-off'

# One PR's failed view does not stop the next orphan PR from classifying.
orphan
echo '[{"number":50,"title":"fix 40","body":"","headRefName":"x","comments":[]},{"number":51,"title":"other","body":"","headRefName":"y","comments":[]}]' \
  > "$FX/gh-pr-o_proj.json"
touch "$FX/gh-view-o_proj-50.json.fail"
view 51 '{"files":[{"path":"script/y.sh"}],"isDraft":false,"createdAt":"2026-12-02T01:00:00Z",'"$detail_rest"'}'
expect 'M1 one failed view, other PR still ORPHAN' '[M1] ORPHAN PR o/proj#51'
[[ $out == *"$notchecked"* ]] || fail 'M1 failed view next to a good one: no NOT CHECKED'
no_orphan 'M1 failed view next to a good one'

# Owner merge (#2330): a dotfiles orphan PR fleet-watch would ship (valid Verdict at the head, required checks SUCCESS) asks the owner to merge.
H=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
good_verdict="Verdict: PASS head=$H verifier=a author=b"
green='[{"name":"checks","status":"COMPLETED","conclusion":"SUCCESS"}]'
merge='ACTION [W4] owner merge: mingster/dotfiles#50 ready to merge'
# dot_orphan <repo> <draft> <comments json> <checks json> [head]: orphan PR #50 lives in <repo>, with this gh pr view detail.
dot_orphan() {
  orphan
  printf '{"pr_watch":{"repos":["%s"]},"repo_roots":{},"work_order":{"target_workers":1,"ready_floor":0}}' "$1" > "$FX/config.json"
  mv "$FX/gh-pr-o_proj.json" "$FX/gh-pr-${1//\//_}.json"
  printf '{"files":[{"path":"script/x.sh"}],"isDraft":%s,"createdAt":"2026-12-02T01:00:00Z","headRefOid":"%s","comments":%s,"statusCheckRollup":%s}' \
    "$2" "${5:-$H}" "$3" "$4" > "$FX/gh-view-${1//\//_}-50.json"
}
verdict_json() { printf '[{"body":"%s","createdAt":"2026-12-02T02:00:00Z"%s}]' "$1" "${2:-}"; }
no_merge() { [[ $out != *"owner merge"* ]] || fail "$1: printed the merge line"; }

dot_orphan mingster/dotfiles false "$(verdict_json "$good_verdict")" "$green"
expect 'W4 dotfiles PR ready to merge' "$merge"
[[ $out != *"ORPHAN PR"* ]] || fail 'W4 ready PR printed ORPHAN'
[[ $(grep -c '^gh pr view 50 -R mingster/dotfiles --json files,isDraft,createdAt,headRefOid,comments,statusCheckRollup$' "$FX/calls") -eq 1 ]] \
  || fail "W4 merge detail comes from one gh pr view: $(grep '^gh' "$FX/calls")"

orphan_dot='[M1] ORPHAN PR mingster/dotfiles#50'
while IFS='|' read -r label repo draft comments checks head; do
  dot_orphan "$repo" "$draft" "$comments" "$checks" "$head"
  if [[ $repo == mingster/dotfiles ]]; then expect "W4 no merge: $label" "$orphan_dot"; else expect "W4 no merge: $label" "[M1] ORPHAN PR $repo#50"; fi
  no_merge "W4 no merge: $label"
done <<EOF
red check|mingster/dotfiles|false|$(verdict_json "$good_verdict")|[{"name":"checks","status":"COMPLETED","conclusion":"FAILURE"}]|
no checks|mingster/dotfiles|false|$(verdict_json "$good_verdict")|[]|
neutral check|mingster/dotfiles|false|$(verdict_json "$good_verdict")|[{"name":"checks","status":"COMPLETED","conclusion":"NEUTRAL"}]|
draft|mingster/dotfiles|true|$(verdict_json "$good_verdict")|$green|
older head|mingster/dotfiles|false|$(verdict_json "Verdict: PASS head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb verifier=a author=b")|$green|
edited verdict|mingster/dotfiles|false|$(verdict_json "$good_verdict" ',"includesCreatedEdit":true')|$green|
minimized verdict|mingster/dotfiles|false|$(verdict_json "$good_verdict" ',"isMinimized":true')|$green|
verifier is author|mingster/dotfiles|false|$(verdict_json "Verdict: PASS head=$H verifier=a author=a")|$green|
bare verdict|mingster/dotfiles|false|$(verdict_json "Verdict: PASS head=$H")|$green|
review fail at head|mingster/dotfiles|false|[{"body":"$good_verdict","createdAt":"2026-12-02T02:00:00Z"},{"body":"Review: FAIL head=$H model=x","createdAt":"2026-12-02T03:00:00Z"}]|$green|
other repo|o/dot|false|$(verdict_json "$good_verdict")|$green|
EOF

dot_notchecked='[M1] NOT CHECKED: PR detail mingster/dotfiles#50 (fix 40): '
while IFS='|' read -r label comments checks head; do
  dot_orphan mingster/dotfiles false "$comments" "$checks" "$head"
  expect "W4 unreadable: $label" "$dot_notchecked"
  no_merge "W4 unreadable: $label"
  [[ $out != *"ORPHAN PR"* ]] || fail "W4 unreadable: $label: printed ORPHAN"
done <<EOF
empty check entry|$(verdict_json "$good_verdict")|[{}]|
comment with no body|[{"createdAt":"2026-12-02T02:00:00Z"}]|$green|
non-hex head|$(verdict_json "$good_verdict")|$green|zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz
EOF

# A fleet-watch.py that cannot load is NOT CHECKED, not ORPHAN. Run a copy of the scripts with a broken fleet-watch.py.
cp -R "$root/script" "$work/script-broken"
echo 'def broken(' > "$work/script-broken/fleet-watch.py"
dot_orphan mingster/dotfiles false "$(verdict_json "$good_verdict")" "$green"
set +e
out=$(env -u FLEET_WATCH_STATE HOME="$FX/home" PATH="$work/bin:$PATH" ELON_TICK_FW_STATUS="cat $FX/fw.status" ELON_TICK_FW_LOG="$FX/fw.log" ELON_TICK_WORKER_WATCH="$FX/ww.sh" ELON_TICK_REAL_COUNT="bash $FX/rc.sh" \
  bash "$work/script-broken/elon-tick.sh" --run run_t --config "$FX/config.json" 2>&1)
set -e
[[ $out == *"${dot_notchecked}fleet-watch.py"* ]] || fail 'W4 broken fleet-watch.py is NOT CHECKED'
no_merge 'W4 broken fleet-watch.py'
[[ $out != *"ORPHAN PR"* ]] || fail 'W4 broken fleet-watch.py printed ORPHAN'
tests=$((tests + 1))

reset; echo '[{"number":40,"title":"bug","body":"","labels":[{"name":"needs-triage"}]}]' > "$FX/gh-issue-o_proj.json"
expect 'W4 triage queue' '[W4] o/proj has 1 needs-triage issue(s)'

# Fail closed: a source that cannot be read prints NOT CHECKED, never OK.
reset; touch "$FX/gh-pr-o_dot.json.fail"
expect 'gh pr list fails' '[M1] NOT CHECKED: gh pr list'

reset; touch "$FX/workers-local.fail"
expect 'orca worker-list fails' '[M1] NOT CHECKED: orca orchestration worker-list'

reset; python3 -c 'import json; print(json.dumps([{"number": n, "title": "", "body": "", "labels": []} for n in range(1000)]))' \
  > "$FX/gh-issue-o_dot.json"
expect 'issue list cut off at the limit' '[M4] NOT CHECKED: o/dot issue or PR list unreadable'

# H1 (#2068): running heavy jobs and orphans, from the report fleet-watch writes into its state each pass.
reset; heavy_state "$now" '{"host-a":{"env":"","jobs":[{"worker":"ctx_a","kind":"build","minutes":12},{"worker":"head-checks","kind":"tsc","minutes":3}],"orphans":[]}}' '[]'
expect 'H1 running heavy job' '[H1] heavy job on host-a: ctx_a runs build for 12 minutes'
[[ $out == *'[H1] heavy job on host-a: head-checks runs tsc for 3 minutes'* ]] || fail 'H1 lists every job'
reset; heavy_state "$now" '{"host-a":{"env":"","jobs":[],"orphans":[{"type":"sim","name":"verify-10779-se","id":"AAAA-1","minutes":300},{"type":"dev","name":"next-server","id":"4242","minutes":90}]}}' '[]'
expect 'H1 orphan simulator' '[H1] orphan simulator verify-10779-se on host-a, up 300 minutes, no live worker owns it; clean it up on that host with: xcrun simctl shutdown AAAA-1'
[[ $out == *'[H1] orphan dev server next-server on host-a, up 90 minutes'*'with: kill 4242'* ]] || fail 'H1 orphan dev server names kill'
reset; heavy_state "$now" '{}' '["h1"]'
expect 'H1 unreadable host' '[H1] NOT CHECKED: host h1 heavy jobs unreadable'
reset; heavy_state "$((now - 3600))" '{}' '[]'
expect 'H1 stale report' '[H1] NOT CHECKED: fleet-watch wrote no heavy job report'
reset; echo '{"open_asks":{}}' > "$FX/home/.local/state/agent-team/fleet-watch.state.json"
expect 'H1 no report' '[H1] NOT CHECKED: fleet-watch wrote no heavy job report'
reset; fw_end 1200
expect 'H1 stale fleet-watch' '[H1] NOT CHECKED: fleet-watch finished no recent pass'

# 2434: an open tracking epic with no live worker and no open PR on it or a slice is flagged (W4).
epic() { # <epic labels json> [extra issues json]
  echo "[{\"number\":40,\"title\":\"bug\",\"body\":\"\",\"labels\":[]},{\"number\":90,\"title\":\"epic\",\"body\":\"\",\"labels\":[$1]}${2:+,$2}]" \
    > "$FX/gh-issue-o_proj.json"
}
idle='[W4] tracking epic o/proj#90 has no active slice; audit remaining slices or close'
reset; epic '{"name":"tracking"}'
expect 'W4 idle tracking epic' "$idle"
for held in deferred blocked; do
  reset; epic "{\"name\":\"tracking\"},{\"name\":\"$held\"}"; tick
  [[ $out == "OK nothing to do" ]] || fail "W4 a $held tracking epic is quiet"
  tests=$((tests + 1))
done
# Slice #40 names the epic; it has the live worker and the open PR of the healthy fixture.
reset; echo '[{"number":40,"title":"bug","body":"Part of #90","labels":[]},{"number":90,"title":"epic","body":"","labels":[{"name":"tracking"}]}]' \
  > "$FX/gh-issue-o_proj.json"; tick
[[ $out == "OK nothing to do" ]] || fail 'W4 a slice with a live worker and an open PR keeps the epic quiet'
tests=$((tests + 1))
reset; epic '{"name":"tracking"}'
echo '{"ok":true,"result":{"tasks":[{"id":"t1","task_title":"#40|fullstack-dev","spec":"Refs o/proj#40\nRefs o/proj#90\nRole: fullstack-dev"}]}}' > "$FX/tasks-full.json"; tick
[[ $out == "OK nothing to do" ]] || fail 'W4 a live worker whose brief refs the epic keeps it quiet'
tests=$((tests + 1))
reset; epic '{"name":"tracking"}'; touch "$FX/gh-pr-o_proj.json.fail"
expect 'W4 unreadable PR list is not OK' '[W4] NOT CHECKED: o/proj issue or PR list unreadable'
[[ $out != *"$idle"* ]] || fail 'W4 an unreadable list never reads as idle'
# Another repo's #90 in a PR body or an issue body does not keep the local epic quiet.
reset; epic '{"name":"tracking"}'
echo '[{"number":7,"title":"t","body":"Refs other/repo#90","headRefName":"x","headRefOid":"abc","labels":[],"comments":[]}]' > "$FX/gh-pr-o_proj.json"
expect "W4 a PR naming another repo's #90" "$idle"
reset; echo '[{"number":40,"title":"bug","body":"Part of other/repo#90","labels":[]},{"number":90,"title":"epic","body":"","labels":[{"name":"tracking"}]}]' \
  > "$FX/gh-issue-o_proj.json"
expect "W4 an issue naming another repo's #90 is no slice" "$idle"
# Same repo name under another owner is another repo.
reset; epic '{"name":"tracking"}'
twin="$FX/workspaces/proj/issue-90"; mkdir -p "$twin"; git -C "$twin" init -q; git -C "$twin" remote add origin https://github.com/other-owner/proj.git
workers "ctx_a t1 in_progress /x/workspaces/proj/issue-40" "ctx_b t2 in_progress $twin" > "$FX/workers-local-active.json"
echo '{"ok":true,"result":{"tasks":[{"id":"t1","task_title":"#40|fullstack-dev","spec":"Refs o/proj#40"},{"id":"t2","task_title":"#90|fullstack-dev","spec":"Refs other-owner/proj#90"}]}}' > "$FX/tasks-full.json"
expect "W4 another owner's same-named repo worker" "$idle"
# A live worker in another repo with the same issue number does not keep the epic quiet.
for ws in /x/workspaces/other/issue-90 /x/GitHub/other; do
  reset; epic '{"name":"tracking"}'; workers "ctx_a t1 in_progress /x/workspaces/proj/issue-40" "ctx_b t2 in_progress $ws" > "$FX/workers-local-active.json"
  echo '{"ok":true,"result":{"tasks":[{"id":"t1","task_title":"#40|fullstack-dev","spec":"Refs o/proj#40"},{"id":"t2","task_title":"#90|fullstack-dev","spec":"Refs o/other#90"}]}}' > "$FX/tasks-full.json"
  expect "W4 another repo's #90 worker ($ws)" "$idle"
done

# elon-tick check coverage and template guide contract (#3178):
# 1. Every check id emitted by script/elon-tick.py has a test case in this file (no duplicated 14-row prose table).
# 2. templates/agent-team/docs/agents/elon-mistakes.md points at script/elon-tick.py, keeps Checked stores:, and holds no duplicate table rows.
# 3. Parser-locked lines survive verbatim in deploy-facts.md and team-facts.md.
check_tick_coverage() {
  local py=$1 test_file=$2 id
  local ids
  ids=$(grep -oE "'\[[MWH][0-9]+\]" "$py" | tr -d "'[]" | sort -u)
  [[ -n $ids ]] || { echo 'no check ids found in elon-tick.py'; return 1; }
  for id in $ids; do
    grep -qE "[\"']\[$id\]" "$test_file" || { echo "check $id has no case in $test_file"; return 1; }
  done
}
check_parser_locked_lines() {
  local tpl=$1
  grep -Fxq '* Production data: production holds only test data' "$tpl/docs/agents/deploy-facts.md" \
    || { echo 'deploy-facts.md missing parser-locked Production data line'; return 1; }
  grep -Fxq '* `team {{PROJECT_NAME}}`.' "$tpl/docs/agents/team-facts.md" \
    || { echo 'team-facts.md missing parser-locked team shortcut line'; return 1; }
}

out=$(check_tick_coverage "$root/script/elon-tick.py" "$0" 2>&1) || fail "tick coverage: $out"
tpl_mistakes="$root/templates/agent-team/docs/agents/elon-mistakes.md"
grep -qF 'script/elon-tick.py' "$tpl_mistakes" || fail 'template elon-mistakes.md does not point at script/elon-tick.py'
grep -qF 'Checked stores:' "$tpl_mistakes" || fail 'template elon-mistakes.md dropped Checked stores: relay gate'
! grep -qE '^\| [MWH][0-9]+ \|' "$tpl_mistakes" || fail 'template elon-mistakes.md still duplicates the 14-row check table'
out=$(check_parser_locked_lines "$root/templates/agent-team" 2>&1) || fail "parser-locked: $out"

# Failure-path proof: an untested check id or a missing parser-locked line must fail.
fake_py="$work/elon-tick-extra.py"
synth_prefix="M"
printf "%s\n'[%s99] synthetic untested check'\n" "$(cat "$root/script/elon-tick.py")" "$synth_prefix" > "$fake_py"
! check_tick_coverage "$fake_py" "$0" >/dev/null 2>&1 || fail 'failure path: untested check id must fail coverage'

fake_tpl="$work/tpl-missing"
mkdir -p "$fake_tpl/docs/agents"
grep -vFx '* Production data: production holds only test data' "$root/templates/agent-team/docs/agents/deploy-facts.md" > "$fake_tpl/docs/agents/deploy-facts.md"
cp "$root/templates/agent-team/docs/agents/team-facts.md" "$fake_tpl/docs/agents/team-facts.md"
! check_parser_locked_lines "$fake_tpl" >/dev/null 2>&1 || fail 'failure path: missing Production data line must fail'

cp "$root/templates/agent-team/docs/agents/deploy-facts.md" "$fake_tpl/docs/agents/deploy-facts.md"
grep -vFx '* `team {{PROJECT_NAME}}`.' "$root/templates/agent-team/docs/agents/team-facts.md" > "$fake_tpl/docs/agents/team-facts.md"
! check_parser_locked_lines "$fake_tpl" >/dev/null 2>&1 || fail 'failure path: missing team shortcut line must fail'
tests=$((tests + 1))

# Paired-host sweep with coordinator-only run_not_found vs real RPC failure (#3461).
paired_cleanup_fixture() {
  reset
  echo '{"ok":true,"result":{"environments":[{"id":"e1","name":"h1"}]}}' > "$FX/envs.json"
  echo '{"ok":true,"result":{"runs":[{"id":"run_t","coordinator_handle":"term_coord"},{"id":"run_old_coord","coordinator_handle":"term_coord_old"}]}}' > "$FX/runs-local.json"
  echo '{"ok":true,"result":{"runs":[{"id":"run_h1","coordinator_handle":"term_coord_h1"}]}}' > "$FX/runs-h1.json"
  echo '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_far","taskId":"t_far","state":"succeeded","outcome":"succeeded","liveness":"exited","terminal":"term_far","terminalState":"retained","workspace":"repo::/w/far"}]}}' \
    > "$FX/workers-h1-retained.json"
  echo '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_far","workerState":"succeeded","dispatchStatus":"succeeded","resource":{"ownershipState":"owned","retainedReason":"default","terminalHandle":"term_far"},"projection":{"stage":{"activity":"unknown"}}}]}}' \
    > "$FX/workers-h1-retained-full.json"
}

paired_cleanup_fixture
cat > "$FX/worker-list-h1-run_old_coord.sh" <<'EOF'
#!/usr/bin/env bash
printf '{"ok":false,"error":{"code":"run_not_found","message":"Run run_old_coord was not found."}}\n'
printf 'error: run_not_found: Run run_old_coord was not found.\n' >&2
exit 1
EOF
chmod +x "$FX/worker-list-h1-run_old_coord.sh"
expect 'cleanup ignores coordinator-only run_not_found on paired host' '[cleanup] finished worker ctx_far on h1 still holds its terminal'
[[ $out != *'NOT CHECKED'* ]] || fail 'cleanup coordinator-only run_not_found must not print NOT CHECKED'
sweep_out=$(PATH="$work/bin:$PATH" python3 "$root/script/elon-tick.py" --run run_t --sweep-plan)
[[ $sweep_out == *'release'$'\t''h1'$'\t''ctx_far'* ]] || fail "sweep-plan missing release for h1: $sweep_out"
[[ $sweep_out != *'unread'$'\t''h1'* ]] || fail "sweep-plan marked h1 unread on coordinator-only run_not_found: $sweep_out"
tests=$((tests + 1))

paired_cleanup_fixture
cat > "$FX/worker-list-h1-run_old_coord.sh" <<'EOF'
#!/usr/bin/env bash
printf '{"ok":false,"error":{"code":"environment_unreachable","message":"connection refused"}}\n'
printf 'error: environment_unreachable: connection refused\n' >&2
exit 1
EOF
chmod +x "$FX/worker-list-h1-run_old_coord.sh"
expect 'cleanup fails closed on paired host RPC error' '[cleanup] NOT CHECKED: host h1'
[[ $out != *'ctx_far'* ]] || fail 'cleanup RPC failure must not release paired host worker'
sweep_out=$(PATH="$work/bin:$PATH" python3 "$root/script/elon-tick.py" --run run_t --sweep-plan)
[[ $sweep_out == *'unread'$'\t''h1'$'\t'* ]] || fail "sweep-plan missing unread for h1 RPC failure: $sweep_out"
[[ $sweep_out != *'release'$'\t''h1'$'\t''ctx_far'* ]] || fail "sweep-plan released h1 worker despite RPC failure: $sweep_out"
tests=$((tests + 1))

# Open-PR Ceiling (<=4) and 15-minute close SLA (#3459).
iso_ago() {
  python3 -c 'import datetime, sys, time; print(datetime.datetime.fromtimestamp(time.time() - int(sys.argv[1]) * 60, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$1"
}

# Clean: 4 fresh PRs (<15m) emit no open_pr_pileup.
reset
fresh_ts=$(iso_ago 5)
python3 - "$fresh_ts" <<'PY' > "$FX/gh-pr-o_proj.json"
import json, sys
ts = sys.argv[1]
head = 'a' * 40
print(json.dumps([
    {
        'number': 50 + i,
        'title': 'fresh %d' % i,
        'body': 'Closes #%d' % (40 + i),
        'headRefName': 'mingster/issue-%d' % (40 + i),
        'headRefOid': head,
        'state': 'OPEN',
        'isDraft': False,
        'createdAt': ts,
        'files': [{'path': 'src/f%d.py' % i}],
        'labels': [],
        'comments': [{'body': 'Review: PASS head=%s model=claude' % head, 'createdAt': ts}],
        'statusCheckRollup': [{'name': 'head-checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS', 'isRequired': True}],
    }
    for i in range(4)
]))
PY
workers "ctx_a t1 in_progress /x/workspaces/proj/issue-40" "ctx_b t2 in_progress /x/workspaces/proj/issue-41" \
        "ctx_c t3 in_progress /x/workspaces/proj/issue-42" "ctx_d t4 in_progress /x/workspaces/proj/issue-43" > "$FX/workers-local-active.json"
echo '{"ok":true,"result":{"tasks":[{"id":"t1","title":"#40|fullstack-dev"},{"id":"t2","title":"#41|fullstack-dev"},{"id":"t3","title":"#42|fullstack-dev"},{"id":"t4","title":"#43|fullstack-dev"}]}}' > "$FX/tasks.json"
echo '{"ok":true,"result":{"tasks":[]}}' > "$FX/tasks-full.json"
echo 4 > "$FX/real"
tick
[[ $out != *open_pr_pileup* ]] || fail "W3 four fresh PRs must not emit open_pr_pileup: $out"
tests=$((tests + 1))

# Ceiling breached: 5 fresh PRs emit [W3] open_pr_pileup: open=5 ceiling=4 overdue_15m=0.
reset
fresh_ts=$(iso_ago 5)
python3 - "$fresh_ts" <<'PY' > "$FX/gh-pr-o_proj.json"
import json, sys
ts = sys.argv[1]
head = 'a' * 40
print(json.dumps([
    {
        'number': 50 + i,
        'title': 'fresh %d' % i,
        'body': 'Closes #%d' % (40 + i),
        'headRefName': 'mingster/issue-%d' % (40 + i),
        'headRefOid': head,
        'state': 'OPEN',
        'isDraft': False,
        'createdAt': ts,
        'files': [{'path': 'src/f%d.py' % i}],
        'labels': [],
        'comments': [{'body': 'Review: PASS head=%s model=claude' % head, 'createdAt': ts}],
        'statusCheckRollup': [{'name': 'head-checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS', 'isRequired': True}],
    }
    for i in range(5)
]))
PY
expect 'W3 five open PRs breach ceiling' '[W3] open_pr_pileup: open=5 ceiling=4 overdue_15m=0'
[[ $out == *'drain open PRs before starting new builders (elon-dispatch.md, Open-PR ceiling)'* ]] || fail "W3 missing ceiling guidance: $out"
tests=$((tests + 1))

# SLA breached: 1 PR aged >= 15m emits open_pr_pileup with stage tag.
reset
old_ts=$(iso_ago 20)
python3 - "$old_ts" <<'PY' > "$FX/gh-pr-o_proj.json"
import json, sys
ts = sys.argv[1]
head = 'a' * 40
print(json.dumps([
    {
        'number': 50,
        'title': 'old 50',
        'body': 'Closes #40',
        'headRefName': 'mingster/issue-40',
        'headRefOid': head,
        'state': 'OPEN',
        'isDraft': False,
        'createdAt': ts,
        'files': [{'path': 'src/app.py'}],
        'labels': [],
        'comments': [
            {'body': 'Review: PASS head=%s model=claude' % head, 'createdAt': ts},
            {'body': 'Verdict: PASS head=%s verifier=qa author=dev' % head, 'createdAt': ts},
        ],
        'statusCheckRollup': [{'name': 'head-checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS', 'isRequired': True}],
    }
]))
PY
expect 'W3 one PR aged >=15m breaches SLA' '[W3] open_pr_pileup: open=1 ceiling=4 overdue_15m=1 (o/proj#50 20m needs-ship); drain open PRs before starting new builders (elon-dispatch.md, Open-PR ceiling)'

# Draft and owner-only PRs are excluded from both count and 15m SLA.
reset
old_ts=$(iso_ago 45)
python3 - "$old_ts" <<'PY' > "$FX/gh-pr-o_proj.json"
import json, sys
ts = sys.argv[1]
head = 'a' * 40
print(json.dumps([
    {
        'number': 50,
        'title': 'draft 50',
        'body': 'Closes #40',
        'headRefName': 'mingster/issue-40',
        'headRefOid': head,
        'state': 'OPEN',
        'isDraft': True,
        'createdAt': ts,
        'files': [{'path': 'src/app.py'}],
        'labels': [],
        'comments': [],
        'statusCheckRollup': [],
    },
    {
        'number': 51,
        'title': 'intent 51',
        'body': 'Closes #41',
        'headRefName': 'mingster/issue-41',
        'headRefOid': head,
        'state': 'OPEN',
        'isDraft': False,
        'createdAt': ts,
        'files': [{'path': 'docs/intent/foo/intent.md'}],
        'labels': [],
        'comments': [],
        'statusCheckRollup': [],
    },
    {
        'number': 52,
        'title': 'hook 52',
        'body': 'Closes #42',
        'headRefName': 'mingster/issue-42',
        'headRefOid': head,
        'state': 'OPEN',
        'isDraft': False,
        'createdAt': ts,
        'files': [{'path': '.claude/hooks/guard.sh'}],
        'labels': [],
        'comments': [],
        'statusCheckRollup': [],
    },
]))
PY
workers "ctx_a t1 in_progress /x/workspaces/proj/issue-40" "ctx_b t2 in_progress /x/workspaces/proj/issue-41" \
        "ctx_c t3 in_progress /x/workspaces/proj/issue-42" > "$FX/workers-local-active.json"
echo '{"ok":true,"result":{"tasks":[{"id":"t1","title":"#40|fullstack-dev"},{"id":"t2","title":"#41|fullstack-dev"},{"id":"t3","title":"#42|fullstack-dev"}]}}' > "$FX/tasks.json"
echo '{"ok":true,"result":{"tasks":[]}}' > "$FX/tasks-full.json"
echo 3 > "$FX/real"
tick
[[ $out != *open_pr_pileup* ]] || fail "W3 draft and owner-only PRs must not emit open_pr_pileup: $out"
tests=$((tests + 1))

# Negative path: unreadable PR list emits NOT CHECKED, never a false open_pr_pileup.
reset; touch "$FX/gh-pr-o_proj.json.fail"
expect 'W3 unreadable PR list fails safe' '[W3] NOT CHECKED: open PR ceiling: o/proj PR list unreadable'
[[ $out != *open_pr_pileup* ]] || fail "W3 unreadable PR list emitted false open_pr_pileup: $out"
tests=$((tests + 1))

# Small-lane size:S PR -> needs-ship, and non-money PR with linked issue `Secops: required` -> needs-secops (zero extra gh calls).
reset
old_ts=$(iso_ago 22)
python3 - "$old_ts" <<'PY' > "$FX/gh-pr-o_proj.json"
import json, sys
ts = sys.argv[1]
head = 'a' * 40
print(json.dumps([
    {
        'number': 50,
        'title': 'small 50',
        'body': 'Closes #40',
        'headRefName': 'mingster/issue-40',
        'headRefOid': head,
        'state': 'OPEN',
        'isDraft': False,
        'createdAt': ts,
        'files': [{'path': 'src/helper.py'}],
        'labels': [],
        'comments': [
            {'body': 'Review: PASS head=%s model=claude' % head, 'createdAt': ts},
        ],
        'statusCheckRollup': [{'name': 'head-checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS', 'isRequired': True}],
    },
    {
        'number': 51,
        'title': 'secops 51',
        'body': 'Closes #41',
        'headRefName': 'mingster/issue-41',
        'headRefOid': head,
        'state': 'OPEN',
        'isDraft': False,
        'createdAt': ts,
        'files': [{'path': 'src/normal.py'}],
        'labels': [],
        'comments': [
            {'body': 'Review: PASS head=%s model=claude' % head, 'createdAt': ts},
            {'body': 'Verdict: PASS head=%s verifier=qa author=dev' % head, 'createdAt': ts},
        ],
        'statusCheckRollup': [{'name': 'head-checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS', 'isRequired': True}],
    },
]))
PY
cat > "$FX/gh-issue-o_proj.json" <<'EOF'
[
  {"number":40,"title":"small","body":"## Acceptance\n- [ ] ok","labels":[{"name":"size:S"}]},
  {"number":41,"title":"secops","body":"Secops: required\n## Acceptance\n- [ ] ok","labels":[{"name":"size:M"}]}
]
EOF
workers "ctx_a t1 in_progress /x/workspaces/proj/issue-40" "ctx_b t2 in_progress /x/workspaces/proj/issue-41" > "$FX/workers-local-active.json"
echo '{"ok":true,"result":{"tasks":[{"id":"t1","title":"#40|fullstack-dev"},{"id":"t2","title":"#41|fullstack-dev"}]}}' > "$FX/tasks.json"
echo '{"ok":true,"result":{"tasks":[]}}' > "$FX/tasks-full.json"
echo 2 > "$FX/real"
expect 'W3 small-lane needs-ship and linked Secops: required needs-secops' '[W3] open_pr_pileup: open=2 ceiling=4 overdue_15m=2 (o/proj#50 22m needs-ship, o/proj#51 22m needs-secops)'
[[ $(grep -c '^gh ' "$FX/calls") -eq 4 ]] || fail "W3 stage lookup made extra gh calls: $(grep '^gh ' "$FX/calls")"
tests=$((tests + 1))

echo "elon-tick: $tests tests passed"
