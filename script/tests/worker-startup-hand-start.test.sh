#!/usr/bin/env bash
# Tests for worker-startup.sh: a hand start waits for ready dotfiles issues.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
setup_shard_fixtures
setup_hand_start_fixtures
set -e

# Hand dispatch obeys the start order: a builder for another repo is refused while a ready dotfiles issue waits (#1286).
run_path="$ghbin:$run_path_saved"
export GH_REST_CLI="$ghbin/gh-rest"
printf 'Refs acme/app#7950\n\n# fullstack-dev - issue 7950\n\n%s\n' "$spec_saved" >"$spec_file"
: >"$GH_STUB_LOG"
GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "a project builder should be refused while a dotfiles issue is ready (ec=$route_ec)"
grep -Fq 'dotfiles issue #5 is ready and not started' "$tmp/route.err" && ok || bad "refusal should name the waiting issue ($(cat "$tmp/route.err"))"
grep -q 'worker-start' "$tmp/orca-route.log" && bad "refused start must not reach worker-start" || ok
grep -Fq -- 'list-issues --repo acme/dots --label ready-for-agent' "$GH_STUB_LOG" && ok || bad "the check should read the dotfiles repo ($(cat "$GH_STUB_LOG"))"
GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium --skip-dotfiles-first "owner asked for this one"
[ "$route_ec" = 0 ] && ok || bad "--skip-dotfiles-first should start anyway (ec=$route_ec) $(cat "$tmp/route.err")"
grep -Fq 'skip-dotfiles-first' "$tmp/route.err" && grep -Fq 'owner asked for this one' "$tmp/route.err" && ok || bad "the skip reason should be logged ($(cat "$tmp/route.err"))"
# 2047: a ready dotfiles issue with no acceptance criteria is never started by fleet-watch, so it does not hold a start back.
unaccepted='[{"number":5,"body":"no criteria","comments":1,"labels":[{"name":"ready-for-agent"},{"name":"P2"}]}]'
: >"$GH_STUB_LOG"
GH_STUB_COMMENTS='[{"body":"a note"}]' GH_STUB_ISSUES=$unaccepted DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "2047: a ready issue with no acceptance must not refuse a start (ec=$route_ec) $(cat "$tmp/route.err")"
grep -Fq -- 'list-comments --repo acme/dots --number 5' "$GH_STUB_LOG" && ok || bad "2047: the check should fetch REST comments when body lacks acceptance ($(cat "$GH_STUB_LOG"))"
commented='[{"number":5,"body":"no criteria","comments":1,"labels":[{"name":"ready-for-agent"},{"name":"P2"}]}]'
GH_STUB_COMMENTS='[{"body":"## Agent Brief\n\n**Acceptance criteria:**\n- [ ] x"}]' GH_STUB_ISSUES=$commented DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "2047: acceptance in a comment still goes first (ec=$route_ec)"
held='[{"number":5,"body":"## Acceptance\n- [ ] x","labels":[{"name":"ready-for-agent"},{"name":"blocked"}]},{"number":6,"labels":[{"name":"needs-triage"}]}]'
GH_STUB_ISSUES=$held DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a held or unready dotfiles issue must not block a start (ec=$route_ec) $(cat "$tmp/route.err")"
# 1823: a ready dotfiles issue whose `Blocked by #N` is open does not hold a start back; a closed blocker still does.
blocked='[{"number":5,"body":"Blocked by #4\n## Acceptance\n- [ ] x","labels":[{"name":"ready-for-agent"},{"name":"P2"}]}]'
GH_STUB_BLOCKER_STATE=OPEN GH_STUB_ISSUES=$blocked DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a ready issue with an open blocker must not refuse a start (ec=$route_ec) $(cat "$tmp/route.err")"
GH_STUB_BLOCKER_STATE=CLOSED GH_STUB_ISSUES=$blocked DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "a ready issue whose blocker is closed must still refuse (ec=$route_ec)"
GH_STUB_ISSUES='[]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "no ready dotfiles issue should let the start go on (ec=$route_ec) $(cat "$tmp/route.err")"
GH_STUB_VIEW='{"labels":[{"name":"P0"}],"title":"fix: x"}' GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude fable
[ "$route_ec" = 0 ] && ok || bad "a P0 or bug project issue starts before a waiting dotfiles P2 (ec=$route_ec) $(cat "$tmp/route.err")"
GH_STUB_VIEW_FAIL=1 GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a failed gh issue view must not block the start (ec=$route_ec) $(cat "$tmp/route.err")"
GH_STUB_VIEW='{"labels":[{"name":"P0"}],"title":"fix: x"}' GH_STUB_ISSUES='[{"number":5,"body":"## Acceptance\n- [ ] x","labels":[{"name":"ready-for-agent"},{"name":"P0"}]}]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "a waiting dotfiles P0 still goes before a project P0 (ec=$route_ec)"
# #1818: the red main and red gate tier ranks ahead of P0 and bug in any repo, as issue_scan_queue_key does.
GH_STUB_VIEW='{"labels":[{"name":"P1"}],"title":"main red: 123"}' GH_STUB_ISSUES='[{"number":5,"body":"## Acceptance\n- [ ] x","labels":[{"name":"ready-for-agent"},{"name":"P0"}],"title":"fix: y"}]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a project main red fixer starts before a waiting dotfiles P0 (ec=$route_ec) $(cat "$tmp/route.err")"
GH_STUB_VIEW='{"labels":[{"name":"P1"}],"title":"red gate: shellcheck"}' GH_STUB_ISSUES='[{"number":5,"body":"## Acceptance\n- [ ] x","labels":[{"name":"ready-for-agent"},{"name":"bug"}],"title":"fix: y"}]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a project red gate fixer starts before a waiting dotfiles bug (ec=$route_ec) $(cat "$tmp/route.err")"
GH_STUB_VIEW='{"labels":[{"name":"P0"}],"title":"fix: x"}' GH_STUB_ISSUES='[{"number":5,"body":"## Acceptance\n- [ ] x","labels":[{"name":"ready-for-agent"},{"name":"P1"}],"title":"red gate: shellcheck"}]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "a waiting dotfiles P1 red gate fixer goes before a project P0 (ec=$route_ec)"
GH_STUB_VIEW='{"labels":[{"name":"P1"}],"title":"main red: 456"}' GH_STUB_ISSUES='[{"number":5,"body":"## Acceptance\n- [ ] x","labels":[{"name":"ready-for-agent"},{"name":"P1"}],"title":"main red: 123"}]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "a waiting dotfiles main red fixer goes before a project main red fixer (ec=$route_ec)"
printf 'Refs acme/dots#9\n\n# fullstack-dev - issue 9\n\n%s\n' "$spec_saved" >"$spec_file"
GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#9|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a dotfiles builder is never refused by the order rule (ec=$route_ec) $(cat "$tmp/route.err")"
printf 'Refs acme/app#7950\n\n# qa-sdet - verify 7950\n\n%s\n' "$spec_saved" >"$spec_file"
GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|qa-sdet" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a non-builder start must not wait for dotfiles (ec=$route_ec) $(cat "$tmp/route.err")"
printf 'Refs acme/app#7950\n\n# fullstack-dev - issue 7950\n\n%s\n' "$spec_saved" >"$spec_file"
GH_STUB_FAIL=1 GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a failed gh call must not block the start (ec=$route_ec) $(cat "$tmp/route.err")"
# #1778: a dotfiles issue fleet-watch could not start (placement or host cap) in its last 15 minutes does not hold back other repos.
printf 'Refs acme/app#7950\n\n# fullstack-dev - issue 7950\n\n%s\n' "$spec_saved" >"$spec_file"
deferred_state="$tmp/fleet-watch-deferred.json"
printf '{"dotfiles_deferred":{"5":%s}}\n' "$(date +%s)" >"$deferred_state"
FLEET_WATCH_STATE=$deferred_state GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a dotfiles issue deferred this pass must not block another repo (ec=$route_ec) $(cat "$tmp/route.err")"
printf '{"dotfiles_deferred":{"5":%s}}\n' "$(( $(date +%s) - 3600 ))" >"$deferred_state"
FLEET_WATCH_STATE=$deferred_state GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "a deferral older than 15 minutes must not lift the dotfiles first rule (ec=$route_ec)"
printf '{"dotfiles_deferred":{"6":%s}}\n' "$(date +%s)" >"$deferred_state"
FLEET_WATCH_STATE=$deferred_state GH_STUB_ISSUES=$ready_issue DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "a deferral of another dotfiles issue must not lift the rule for issue 5 (ec=$route_ec)"

# P0 express lane (#3351): builder_is_p0 injects P0 test/E2E-seed ripple exemption even on rework, head-checks fix,
# and slice starts with explicit --agent/--model or --route-override (where refuse_large_issue returns early).
printf 'Refs acme/app#7950\nType: rework\nVerdict: https://github.com/acme/app/pull/99#issuecomment-1\n\n# fullstack-dev - rework 7950\n\n%s\n' "$spec_saved" | sed '/^## Acceptance/a\
- Self-check: confirm the rework fix.' >"$spec_file"
GH_STUB_VIEW='{"labels":[{"name":"P0"}],"title":"fix: x"}' GH_STUB_ISSUES='[]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude fable
[ "$route_ec" = 0 ] && ok || bad "P0 rework with explicit Strong model starts (ec=$route_ec) $(cat "$tmp/route.err")"
grep -qF 'P0 test/E2E-seed ripple exemption' "$tmp/orca-route.log" && ok || bad "P0 rework brief includes ripple exemption line"
grep -qF 'test_*.py' "$tmp/orca-route.log" && ok || bad "P0 rework ripple exemption includes test_*.py"

printf 'Refs acme/app#7950\nGrill approved: fleet-watch head-checks fix of acme/app#99\n\n# fullstack-dev - fix 7950\n\n%s\n' "$spec_saved" >"$spec_file"
GH_STUB_VIEW='{"labels":[{"name":"bug"}],"title":"fix: y"}' GH_STUB_ISSUES='[]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium --route-override "test override"
[ "$route_ec" = 0 ] && ok || bad "bug head-checks fix with --route-override starts (ec=$route_ec) $(cat "$tmp/route.err")"
grep -qF 'P0 test/E2E-seed ripple exemption' "$tmp/orca-route.log" && ok || bad "bug head-checks fix with --route-override includes ripple exemption line"

printf 'Refs acme/app#7950\n\n# fullstack-dev - #7950 L2 slice\n\n%s\n' "$spec_saved" >"$spec_file"
GH_STUB_VIEW='{"labels":[{"name":"P0"}],"title":"fix: z"}' GH_STUB_ISSUES='[]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude fable
[ "$route_ec" = 0 ] && ok || bad "P0 slice with explicit Strong model starts (ec=$route_ec) $(cat "$tmp/route.err")"
grep -qF 'P0 test/E2E-seed ripple exemption' "$tmp/orca-route.log" && ok || bad "P0 slice with explicit Strong model includes ripple exemption line"

# Negative path: P0/bug issue refuses a non-Strong model without --route-override.
printf 'Refs acme/app#7950\n\n# fullstack-dev - urgent 7950\n\n%s\n' "$spec_saved" >"$spec_file"
GH_STUB_VIEW='{"labels":[{"name":"P0"}],"title":"fix: x"}' GH_STUB_ISSUES='[]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "P0 issue must refuse non-Strong model without --route-override (ec=$route_ec)"
grep -qF 'refused complex (size:L or P0)' "$tmp/route.err" && ok || bad "P0 refusal names complex (size:L or P0) ($(cat "$tmp/route.err"))"

# Negative path: non-P0 rework brief must NOT include P0 ripple exemption line.
printf 'Refs acme/app#7950\nType: rework\nVerdict: https://github.com/acme/app/pull/99#issuecomment-2\n\n# fullstack-dev - rework 7950\n\n%s\n' "$spec_saved" | sed '/^## Acceptance/a\
- Self-check: confirm the rework fix.' >"$spec_file"
GH_STUB_VIEW='{"labels":[{"name":"P2"}],"title":"chore: normal"}' GH_STUB_ISSUES='[]' DOTFILES_REPO=acme/dots PICK_STUB_MODE=sonnet route_run "#7950|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "non-P0 rework starts (ec=$route_ec) $(cat "$tmp/route.err")"
grep -qF 'P0 test/E2E-seed ripple exemption' "$tmp/orca-route.log" && bad "non-P0 rework brief must not include P0 ripple exemption line" || ok

echo "worker-startup-hand-start: $pass passed, $fail failed"
[ "$fail" = 0 ]
