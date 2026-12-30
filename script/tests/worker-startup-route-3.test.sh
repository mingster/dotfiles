#!/usr/bin/env bash
# Tests for worker-startup.sh, route shard 3: issue claims, and the Strong and medium picks for a complex builder start.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
setup_shard_fixtures
set -e

# A gh stub dir ahead of run_path. The sections below overwrite $ghbin/gh and $ghbin/gh-rest, which stay executable.
ghbin="$tmp/ghbin"
write_gh_stub "$ghbin"
spec_saved=$(cat "$spec_file")
run_path="$ghbin:$run_path"
export GH_REST_CLI="$ghbin/gh-rest"
export GH_STUB_LOG="$tmp/gh-stub.log"

# Every role (including qa-sdet) claims a ready-for-agent or needs-triage issue through issue_state.py (#1192, #1216, #1692, #3334).
# A verifier start on an issue already in progress (or Type: verify) makes no label call.
export GH_LABELS_FILE="$tmp/gh-labels.txt"
cat >"$ghbin/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
if [ "${1:-} ${2:-}" = "issue edit" ] && [ -n "${GH_LABELS_FILE:-}" ] && [ -f "$GH_LABELS_FILE" ]; then
  shift 2
  add_csv='' rm_csv=''
  while [ $# -gt 0 ]; do
    case "$1" in
      --add-label) add_csv=$2; shift 2 ;;
      --remove-label) rm_csv=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  "$PYTHON" - "$GH_LABELS_FILE" "$add_csv" "$rm_csv" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
cur = [l for l in p.read_text(encoding='utf-8').splitlines() if l]
for lbl in [x for x in sys.argv[3].split(',') if x]:
    if lbl in cur:
        cur.remove(lbl)
for lbl in [x for x in sys.argv[2].split(',') if x]:
    if lbl not in cur:
        cur.append(lbl)
p.write_text('\n'.join(cur) + ('\n' if cur else ''), encoding='utf-8')
PY
fi
EOS
chmod +x "$ghbin/gh"
cat >"$ghbin/gh-rest" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
case "$1" in
  get-issue)
    [ -z "${GH_VIEW_FAIL:-}" ] || exit 1
    if [ -n "${GH_LABELS_FILE:-}" ] && [ -f "$GH_LABELS_FILE" ]; then
      jq -Rsc 'split("\n") | map(select(length > 0) | {name: .}) | {number: 7900, state: "OPEN", labels: ., title: ""}' "$GH_LABELS_FILE"
    else
      printf '%s\n' "${GH_LABELS:-}" | jq -Rsc 'split("\n") | map(select(length > 0) | {name: .}) | {number: 7900, state: "OPEN", labels: ., title: ""}'
    fi ;;
  get-pull)
    printf '%s\n' '{"number":7902,"state":"open","merged":false,"merged_at":null,"head":{"ref":"feat/fix-round-7902","sha":"aaaa1111","repo":{"full_name":"acme/app"}},"base":{"ref":"main","repo":{"full_name":"acme/app"}}}' ;;
  *) printf '[]\n' ;;
esac
exit 0
EOS
chmod +x "$ghbin/gh-rest"
printf 'Refs acme/app#7900\n\n# fullstack-dev - issue 7900\n\n%s\n' "$spec_saved" >"$spec_file"
printf 'ready-for-agent\nP2\n' >"$GH_LABELS_FILE"
: >"$GH_STUB_LOG"
PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "builder start for a ready issue should succeed (ec=$route_ec) $(cat "$tmp/route.err")"
grep -Fxq -- 'issue edit 7900 --repo acme/app --add-label status:進行中 --remove-label ready-for-agent' "$GH_STUB_LOG" && ok || bad "started builder should drop ready-for-agent and set status:進行中 ($(cat "$GH_STUB_LOG"))"
[ "$(sort "$GH_LABELS_FILE" | tr '\n' ',')" = "P2,status:進行中," ] && ok || bad "builder start leaves only status:進行中 ($(cat "$GH_LABELS_FILE"))"

# #3334: a role:qa issue start on ready-for-agent ends with only status:進行中.
printf 'ready-for-agent\nrole:qa\nP2\n' >"$GH_LABELS_FILE"
: >"$GH_STUB_LOG"
PICK_STUB_MODE=sonnet route_run "#7900|qa-sdet" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "3334: role:qa issue start should succeed (ec=$route_ec) $(cat "$tmp/route.err")"
grep -Fxq -- 'issue edit 7900 --repo acme/app --add-label status:進行中 --remove-label ready-for-agent' "$GH_STUB_LOG" && ok || bad "3334: role:qa issue start should claim status:進行中 ($(cat "$GH_STUB_LOG"))"
[ "$(sort "$GH_LABELS_FILE" | tr '\n' ',')" = "P2,role:qa,status:進行中," ] && ok || bad "3334: role:qa issue start leaves only status:進行中 ($(cat "$GH_LABELS_FILE"))"

# #3334: a verifier start on an issue already in progress makes no label call.
printf 'status:進行中\nP2\n' >"$GH_LABELS_FILE"
: >"$GH_STUB_LOG"
PICK_STUB_MODE=sonnet route_run "#7900|qa-sdet" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "3334: verifier start on in-progress issue should succeed (ec=$route_ec) $(cat "$tmp/route.err")"
grep -q '^issue edit' "$GH_STUB_LOG" && bad "3334: verifier start on in-progress issue must make no label call ($(cat "$GH_STUB_LOG"))" || ok

# #3334: a planned fix round (--pr N on a ready-for-agent issue) still claims status:進行中.
pr_fix_bare="$tmp/pr-fix.git"
pr_fix_co="$tmp/pr-fix-co"
make_repo "$pr_fix_co" "$pr_fix_bare"
git -C "$pr_fix_co" checkout -q -b feat/fix-round-7902
echo fix >"$pr_fix_co/fix.txt"
git -C "$pr_fix_co" add fix.txt
git -C "$pr_fix_co" commit -qm fix-7902
git -C "$pr_fix_co" push -q origin feat/fix-round-7902
git -C "$pr_fix_co" checkout -q main
git -C "$pr_fix_co" remote set-url origin git@github.com:acme/app.git
git -C "$pr_fix_co" config url."$pr_fix_bare".insteadOf git@github.com:acme/app.git
cat >"$tmp/orca-pr-fix" <<EOS
#!/usr/bin/env bash
case " \$* " in
  *" worktree list "*) printf '%s\n' '{"ok":true,"result":{"worktrees":[]}}'; exit 0 ;;
esac
exec "$orca_stub" "\$@"
EOS
chmod +x "$tmp/orca-pr-fix"
printf 'ready-for-agent\nP2\n' >"$GH_LABELS_FILE"
: >"$GH_STUB_LOG"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$tmp/orca-pr-fix" ORCA_STUB_LOG="$tmp/orca-route.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  USAGE_GATE_PICK="$tmp/pick-stub.py" USAGE_GATE_PRESETS="$root/.orca/presets.json" \
  PICK_STUB_MODE=sonnet PICK_STUB_LOG="$tmp/pick-stub.log" \
  WORKER_STARTUP_STATE="$route_state" WORKER_STARTUP_AGY_WAIT=0 \
  bash --noprofile --norc "$script" --run run_route --spec "$spec_file" --title "#7900|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name nprfix --repo "path:$pr_fix_co" --pr 7902 \
  >"$tmp/route.out" 2>"$tmp/route.err"
pr_fix_ec=$?
set -e
[ "$pr_fix_ec" = 0 ] && ok || bad "3334: --pr fix round on ready-for-agent issue should succeed (ec=$pr_fix_ec) $(cat "$tmp/route.err")"
grep -Fxq -- 'issue edit 7900 --repo acme/app --add-label status:進行中 --remove-label ready-for-agent' "$GH_STUB_LOG" \
  && ok || bad "3334: --pr fix round on ready-for-agent issue must claim status:進行中 ($(cat "$GH_STUB_LOG"))"
[ "$(sort "$GH_LABELS_FILE" | tr '\n' ',')" = "P2,status:進行中," ] \
  && ok || bad "3334: --pr fix round leaves only status:進行中 ($(cat "$GH_LABELS_FILE"))"

# #1692 / #3334: the claim lands before worker-start; a failed start puts back ready-for-agent for both builder and qa-sdet.
prior_spec=$(cat "$spec_file")
printf 'Refs acme/app#7901\n\n# fullstack-dev - issue 7901\n\n%s\n' "$spec_saved" >"$spec_file"
printf 'ready-for-agent\nP2\n' >"$GH_LABELS_FILE"
: >"$tmp/orca-route.log"
saved_gh_log=$GH_STUB_LOG
export GH_STUB_LOG="$tmp/orca-route.log"
PICK_STUB_MODE=sonnet route_run "#7901|fullstack-dev" claude claude-sonnet-5-5-medium
export GH_STUB_LOG=$saved_gh_log
[ "$route_ec" = 0 ] && ok || bad "claim order: a builder start should succeed (ec=$route_ec) $(cat "$tmp/route.err")"
claim_line=$(grep -n '^issue edit 7901 --repo acme/app --add-label status:進行中 --remove-label ready-for-agent' "$tmp/orca-route.log" | head -1 | cut -d: -f1)
start_line=$(grep -n 'orchestration worker-start' "$tmp/orca-route.log" | head -1 | cut -d: -f1)
[ -n "$claim_line" ] && [ -n "$start_line" ] && [ "$claim_line" -lt "$start_line" ] && ok || bad "the claim must land before worker-start (claim=$claim_line start=$start_line)"

# A failed worker-start restores ready-for-agent and takes status:進行中 back off (builder and qa-sdet).
cat >"$tmp/orca-fail" <<EOS
#!/usr/bin/env bash
case " \$* " in *" orchestration worker-start "*) echo "worker-start refused" >&2; exit 1 ;; esac
exec "$tmp/orca" "\$@"
EOS
chmod +x "$tmp/orca-fail"
printf 'ready-for-agent\nP2\n' >"$GH_LABELS_FILE"
: >"$GH_STUB_LOG"
orca_stub="$tmp/orca-fail" PICK_STUB_MODE=sonnet route_run "#7901|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "a refused worker-start must fail the start"
grep -Fxq -- 'issue edit 7901 --repo acme/app --add-label ready-for-agent --remove-label status:進行中' "$GH_STUB_LOG" && ok || bad "a failed start must restore ready-for-agent and drop status:進行中 ($(cat "$GH_STUB_LOG"))"
[ "$(sort "$GH_LABELS_FILE" | tr '\n' ',')" = "P2,ready-for-agent," ] && ok || bad "failed builder start restores only ready-for-agent ($(cat "$GH_LABELS_FILE"))"

printf 'ready-for-agent\nrole:qa\nP2\n' >"$GH_LABELS_FILE"
: >"$GH_STUB_LOG"
orca_stub="$tmp/orca-fail" PICK_STUB_MODE=sonnet route_run "#7901|qa-sdet" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "3334: refused qa-sdet worker-start must fail"
grep -Fxq -- 'issue edit 7901 --repo acme/app --add-label ready-for-agent --remove-label status:進行中' "$GH_STUB_LOG" && ok || bad "3334: failed role:qa start must put back ready-for-agent ($(cat "$GH_STUB_LOG"))"
[ "$(sort "$GH_LABELS_FILE" | tr '\n' ',')" = "P2,ready-for-agent,role:qa," ] && ok || bad "3334: failed role:qa start leaves only ready-for-agent ($(cat "$GH_LABELS_FILE"))"

# A label set that cannot be read is not claimed: no edit, and --allow-large lets the start go on.
export GH_VIEW_FAIL=1
: >"$GH_STUB_LOG"
PICK_STUB_MODE=sonnet route_run "#7901|fullstack-dev" claude claude-sonnet-5-5-medium --allow-large "gh is down"
unset GH_VIEW_FAIL GH_LABELS GH_LABELS_FILE
grep -q '^issue edit' "$GH_STUB_LOG" && bad "an unreadable label set must not be claimed ($(cat "$GH_STUB_LOG"))" || ok
[ "$route_ec" = 0 ] && ok || bad "an unreadable label set must not block the start (ec=$route_ec)"
printf '%s\n' "$prior_spec" >"$spec_file"

# A complex builder start (#1396): fullstack-dev-strong, or a Refs issue labelled size:L, takes the Strong pick.
cat >"$ghbin/gh-rest" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
[ "${GH_STUB_FAIL:-}" != 1 ] || exit 1
case "$1" in
  get-issue) printf '{"labels":[{"name":"P2"},{"name":"%s"}]}\n' "${GH_STUB_SIZE:-size:S}" ;;
  *) printf '[]\n' ;;
esac
EOS
PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev-strong" claude sonnet
[ "$route_ec" -ne 0 ] && ok || bad "fullstack-dev-strong on sonnet should be refused while fable is allowed (ec=$route_ec)"
grep -Fq -- '--agent claude --model fable --effort high' "$tmp/route.err" && ok || bad "strong refusal should print the Strong pick ($(cat "$tmp/route.err"))"
grep -Eq '^fullstack-dev-strong strong( |$)' "$tmp/pick-stub.log" && ok || bad "strong start should pick with --tier strong ($(cat "$tmp/pick-stub.log"))"
grep -q 'worker-start' "$tmp/orca-route.log" && bad "refused strong start must not reach worker-start" || ok
PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev-strong" claude fable
[ "$route_ec" = 0 ] && ok || bad "fullstack-dev-strong on fable should start (ec=$route_ec) $(cat "$tmp/route.err")"
PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev-strong" claude opus
[ "$route_ec" -ne 0 ] && ok || bad "fullstack-dev-strong on opus should be refused while fable is allowed (ec=$route_ec)"
PICK_STUB_MODE=sonnet PICK_STUB_STRONG=opus route_run "#7900|fullstack-dev-strong" claude opus
[ "$route_ec" = 0 ] && ok || bad "fullstack-dev-strong on opus should start when the pick falls to opus (ec=$route_ec) $(cat "$tmp/route.err")"
PICK_STUB_MODE=sonnet PICK_STUB_STRONG=neon route_run "#7900|fullstack-dev-strong" antigravity gemini-4-neon-medium
[ "$route_ec" -ne 0 ] && ok || bad "strong start on neon medium should be refused while neon high is allowed (ec=$route_ec)"
PICK_STUB_MODE=sonnet PICK_STUB_STRONG=neon route_run "#7900|fullstack-dev-strong" antigravity gemini-4-neon-high
[ "$route_ec" = 0 ] && ok || bad "strong start on neon high should start (ec=$route_ec) $(cat "$tmp/route.err")"
PICK_STUB_MODE=sonnet PICK_STUB_STRONG=none route_run "#7900|fullstack-dev-strong" claude sonnet
[ "$route_ec" = 0 ] && ok || bad "with no Strong model available a sonnet start is not refused (ec=$route_ec) $(cat "$tmp/route.err")"
rm -f "$route_state/route-override.log"
PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev-strong" claude sonnet --route-override "fable is slow today"
[ "$route_ec" = 0 ] && ok || bad "route override lets a strong start run on sonnet (ec=$route_ec) $(cat "$tmp/route.err")"
grep -Fq 'fable is slow today' "$route_state/route-override.log" && ok || bad "strong route override should log the reason"
GH_STUB_SIZE=size:L PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev" claude sonnet --allow-large "strong routing"
[ "$route_ec" -ne 0 ] && ok || bad "a size:L issue on sonnet should be refused while fable is allowed (ec=$route_ec)"
grep -Fq 'get-issue --repo acme/app --number 7900' "$GH_STUB_LOG" && ok || bad "size check should read the Refs issue ($(cat "$GH_STUB_LOG"))"
GH_STUB_SIZE=size:L PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev" claude claude-fable-5-2-high --allow-large "strong routing"
[ "$route_ec" = 0 ] && ok || bad "a size:L issue on a fable model id should start (ec=$route_ec) $(cat "$tmp/route.err")"
GH_STUB_SIZE=size:M PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev" claude sonnet
[ "$route_ec" -ne 0 ] && ok || bad "a size:M issue on sonnet should be refused while opus is the pick (ec=$route_ec)"
grep -Eq '^fullstack-dev medium( |$)' "$tmp/pick-stub.log" && ok || bad "size:M start should pick with --tier medium ($(cat "$tmp/pick-stub.log"))"
GH_STUB_SIZE=size:M PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev" claude opus
[ "$route_ec" = 0 ] && ok || bad "a size:M issue on opus should start (ec=$route_ec) $(cat "$tmp/route.err")"
GH_STUB_SIZE=size:S PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev" claude sonnet
[ "$route_ec" = 0 ] && ok || bad "a size:S issue keeps sonnet (ec=$route_ec) $(cat "$tmp/route.err")"
GH_STUB_SIZE=size:L PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev" claude fable --allow-large "strong routing"
[ "$route_ec" = 0 ] && grep -Fq -- '--agent claude --model fable --effort high --worktree' "$tmp/orca-route.log" && ok || bad "effort 5: a size:L start on the Strong model forwards the effort (ec=$route_ec) $(grep -F -- '--agent ' "$tmp/orca-route.log")"
# #2499 Fix round 1, test 12: the size:M refusal prints the gate's stderr, as the Strong and provider refusals do.
sed 's/^if tier == "medium":$/if tier == "medium":\n    print("gate note: opus has room", file=sys.stderr)/' "$tmp/pick-stub.py" >"$tmp/pick-stub-note.py"
chmod +x "$tmp/pick-stub-note.py"
cp "$tmp/pick-stub.py" "$tmp/pick-stub.saved"; cp "$tmp/pick-stub-note.py" "$tmp/pick-stub.py"
GH_STUB_SIZE=size:M PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev" claude sonnet
[ "$route_ec" -ne 0 ] && grep -Fq 'gate note: opus has room' "$tmp/route.err" && ok || bad "2499 test 12: the size:M refusal should print the gate stderr (ec=$route_ec) $(cat "$tmp/route.err")"
cp "$tmp/pick-stub.saved" "$tmp/pick-stub.py"
# Test 11: --tier medium on an issue with readable labels and no size label.
GH_STUB_SIZE=P3 PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev" claude sonnet --tier medium
[ "$route_ec" -ne 0 ] && ok || bad "2499 test 11: --tier medium refuses a sonnet start (ec=$route_ec)"
grep -Eq '^fullstack-dev medium( |$)' "$tmp/pick-stub.log" && ok || bad "2499 test 11: --tier medium reaches the pick ($(cat "$tmp/pick-stub.log"))"
GH_STUB_SIZE=P3 PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev" claude opus --tier medium
[ "$route_ec" = 0 ] && ok || bad "2499 test 11: --tier medium starts on opus (ec=$route_ec) $(cat "$tmp/route.err")"
GH_STUB_SIZE=size:L PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev" claude fable --tier medium --allow-large "strong routing"
[ "$route_ec" = 0 ] && grep -Eq '^fullstack-dev strong( |$)' "$tmp/pick-stub.log" && ok || bad "2499 test 11: size:L wins over --tier medium (ec=$route_ec) $(cat "$tmp/pick-stub.log")"
# Test 13: medium_start exported by the caller never reaches a start whose labels were not read (gh down, --allow-large).
medium_start=1 GH_STUB_FAIL=1 PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev" claude sonnet --allow-large "gh is down"
[ "$route_ec" = 0 ] && ok || bad "2499 test 13: a start with unread labels keeps sonnet (ec=$route_ec) $(cat "$tmp/route.err")"
grep -q ' medium' "$tmp/pick-stub.log" && bad "2499 test 13: an exported medium_start must not ask for the medium tier ($(cat "$tmp/pick-stub.log"))" || ok
GH_STUB_SIZE=size:L PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev-small" claude haiku --allow-large "light routing"
[ "$route_ec" -ne 0 ] && ok || bad "a size:L issue on a Light start should be refused (ec=$route_ec)"
PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev" claude sonnet
[ "$route_ec" = 0 ] && ok || bad "a simple issue keeps sonnet (ec=$route_ec) $(cat "$tmp/route.err")"
grep -Eq ' strong( |$)' "$tmp/pick-stub.log" && bad "a simple issue must not ask for the Strong pick" || ok
GH_STUB_FAIL=1 PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev" claude sonnet
[ "$route_ec" -ne 0 ] && grep -q 'could not read the labels of acme/app#7900' "$tmp/route.err" && ok || bad "a failed size lookup must refuse the start (ec=$route_ec) $(cat "$tmp/route.err")"

echo "worker-startup-route-3: $pass passed, $fail failed"
[ "$fail" = 0 ]
