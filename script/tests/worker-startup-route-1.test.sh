#!/usr/bin/env bash
# Tests for worker-startup.sh, route shard 1: effort forwarding, builder refusals and overrides, and merged, delivered and overlapping issues.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
setup_shard_fixtures
set -e

# #2509: the pick's effort reaches the Orca command line, for Claude only. A start line that goes straight from
# the model to --worktree carries no --effort.
effort_line() { # <label> <text the start line must hold>
  [ "$route_ec" = 0 ] && grep -Fq -- "$2" "$tmp/orca-route.log" && ok || bad "$1 (ec=$route_ec): $(grep -F -- '--agent ' "$tmp/orca-route.log") $(cat "$tmp/route.err")"
}
PICK_STUB_MODE=raw PICK_STUB_FLAGS='--agent claude --model opus --effort high' route_run "#5|fullstack-dev" "" "" --sensitive
effort_line "effort 1: a sensitive auto-pick forwards the effort" '--agent claude --model opus --effort high --worktree'
PICK_STUB_MODE=raw PICK_STUB_FLAGS='--agent claude --model opus --effort high' route_run "#5|fullstack-dev" claude claude-opus-5-5 --sensitive
effort_line "effort 3: an explicit start on the picked model forwards the effort" '--agent claude --model claude-opus-5-5 --effort high --worktree'
PICK_STUB_MODE=raw PICK_STUB_FLAGS='--agent antigravity --model gemini-4-neon-high' route_run "#5|fullstack-dev" "" ""
effort_line "effort 6: antigravity cli_args with no effort start with none" '--agent antigravity --model gemini-4-neon-high --worktree'
PICK_STUB_MODE=raw PICK_STUB_FLAGS='--agent grok --model grok-4.7' route_run "#5|fullstack-dev" "" ""
effort_line "effort 7: grok's -m model pair reaches Orca as --model only" '--agent grok --model grok-4.7 --worktree'
# #2534: the start reads pick --json and forwards cli_args after the model pair as the gate wrote them, for any
# provider: the shell strips no effort and renames no model.
pick_json() { # <provider> <model> <cli_args json>
  printf '{"selected": {"provider": "%s", "model": "%s", "cli_args": %s}}' "$1" "$2" "$3"
}
PICK_STUB_MODE=json PICK_STUB_JSON=$(pick_json antigravity gemini-4-neon-high '["--model", "gemini-4-neon-high", "--effort", "high"]') \
  route_run "#5|fullstack-dev" "" ""
effort_line "2534: an antigravity pick's cli_args effort is not stripped" '--agent antigravity --model gemini-4-neon-high --effort high --worktree'
PICK_STUB_MODE=json PICK_STUB_JSON=$(pick_json claude claude-opus-5-5 '["--model", "claude-opus-5-5", "--effort", "xhigh"]') \
  route_run "#5|fullstack-dev" "" ""
effort_line "2534: a Claude pick runs the gate's model id and effort as is" '--agent claude --model claude-opus-5-5 --effort xhigh --worktree'
PICK_STUB_MODE=json PICK_STUB_JSON='{"selected": null}' route_run "#5|fullstack-dev" "" ""
[ "$route_ec" = 3 ] && grep -Fq 'no builder provider available' "$tmp/route.err" && ok || bad "2534: a null pick queues (ec=$route_ec) $(cat "$tmp/route.err")"
PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
effort_line "effort 9: a model id with an effort suffix gets no effort" '--agent claude --model claude-sonnet-5-5-medium --worktree'
PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-opus-5-5
effort_line "effort 10: a model that differs from the pick gets no effort" '--agent claude --model claude-opus-5-5 --worktree'

PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" cursor grok-4.7-high
[ "$route_ec" -ne 0 ] && ok || bad "fullstack-dev on cursor should be refused while claude is allowed (ec=$route_ec)"
grep -Fq -- '--agent claude --model sonnet' "$tmp/route.err" && ok || bad "refusal should print the pick ($(cat "$tmp/route.err"))"
grep -q 'worker-start' "$tmp/orca-route.log" && bad "refused builder must not reach worker-start" || ok
PICK_STUB_MODE=haiku route_run "#5|fullstack-dev-small" antigravity gemini-3.8-flash
[ "$route_ec" -ne 0 ] && ok || bad "light unit on antigravity should be refused while claude is allowed (ec=$route_ec)"
grep -Fq -- '--agent claude --model haiku' "$tmp/route.err" && ok || bad "light refusal should print the pick ($(cat "$tmp/route.err"))"
PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" grok grok-4.7
[ "$route_ec" -ne 0 ] && ok || bad "fullstack-dev on grok should be refused while claude is allowed (ec=$route_ec)"
rm -f "$route_state/route-override.log"
PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" cursor grok-4.7-high --route-override "claude is rate limited"
[ "$route_ec" = 0 ] && ok || bad "route override should let cursor through (ec=$route_ec) $(cat "$route_state/../route.err" 2>/dev/null)$(cat "$tmp/route.err")"
grep -Fq 'claude is rate limited' "$route_state/route-override.log" && ok || bad "route override should log the reason ($(cat "$route_state/route-override.log" 2>/dev/null))"
grep -q 'worker-start' "$tmp/orca-route.log" && ok || bad "route override should still start the worker"
PICK_STUB_MODE=cursor route_run "#5|fullstack-dev" cursor grok-4.7-high
[ "$route_ec" = 0 ] && ok || bad "cursor is allowed when pick says claude is blocked (ec=$route_ec) $(cat "$tmp/route.err")"
grep -q 'refused' "$tmp/route.err" && bad "claude-blocked pick must not refuse cursor" || ok
PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "claude builder passes when the pick is claude (ec=$route_ec) $(cat "$tmp/route.err")"

# A builder brief for a backlog line that a merged PR already carries is refused before worker-start.
ghbin="$tmp/ghbin"
mkdir -p "$ghbin"
cat >"$ghbin/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
EOS
chmod +x "$ghbin/gh"
cat >"$ghbin/gh-rest" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
case "$1" in
  get-issue) printf '{"labels":[],"title":""}\n' ;;
  search-issues) printf '[{"number":8111,"title":"release notes titles (#7298 L103)"},{"number":9,"title":"other (#7298 L1030)"}]\n' ;;
  *) printf '[]\n' ;;
esac
EOS
chmod +x "$ghbin/gh-rest"
spec_saved=$(cat "$spec_file")
printf 'Refs acme/app#7298\n\n# fullstack-dev - #7298 L103: titles\n\n%s\n' "$spec_saved" >"$spec_file"
run_path_saved=$run_path
run_path="$ghbin:$run_path"
export GH_REST_CLI="$ghbin/gh-rest"
export GH_STUB_LOG="$tmp/gh-stub.log"
: >"$GH_STUB_LOG"
PICK_STUB_MODE=sonnet route_run "#7298|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "merged backlog line should be refused (ec=$route_ec)"
grep -q 'L103 already merged in PR #8111' "$tmp/route.err" && ok || bad "refusal should name the merged PR ($(cat "$tmp/route.err"))"
grep -q 'repo:acme/app' "$GH_STUB_LOG" && ok || bad "lookup should use the Refs repo ($(cat "$GH_STUB_LOG"))"
grep -q 'worker-start' "$tmp/orca-route.log" && bad "refused builder must not reach worker-start" || ok
printf 'Refs acme/app#7298\n\n# fullstack-dev - #7298 L10: titles\n\n%s\n' "$spec_saved" >"$spec_file"
PICK_STUB_MODE=sonnet route_run "#7298|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "L10 is not L103 or L1030 (ec=$route_ec) $(cat "$tmp/route.err")"
: >"$GH_STUB_LOG"
printf 'Refs acme/app#7298\n\n# qa-sdet - verify #7298 L103\n\n%s\n' "$spec_saved" >"$spec_file"
PICK_STUB_MODE=sonnet route_run "#7298|qa-sdet" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a verifier for a merged line is not refused (ec=$route_ec) $(cat "$tmp/route.err")"
grep -q '^search-issues' "$GH_STUB_LOG" && bad "non-builder must not look up merged PRs" || ok

# A builder brief whose Refs issue a merged PR already closed is refused unless --allow-delivered REASON (#1158).
cat >"$ghbin/gh-rest" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
[ "$1" != "get-issue" ] || { printf '{"labels":[],"title":""}\n'; exit 0; }
[ "${GH_STUB_FAIL:-}" != 1 ] || exit 1
case "$1" in
  search-issues)
    case "$*" in
      *"is:merged"*)
        printf '[{"number":8280,"body":"Part one.\\nCloses #7880"},{"number":8288,"body":"Fixes acme/app#7880"},{"number":8349,"body":"Refs #7880 only"},{"number":9,"body":"Closes #78801"}]\n' ;;
      *) printf '[]\n' ;;
    esac ;;
  *) printf '[]\n' ;;
esac
EOS
printf 'Refs acme/app#7880\n\n# fullstack-dev - issue 7880\n\n%s\n' "$spec_saved" >"$spec_file"
: >"$GH_STUB_LOG"
PICK_STUB_MODE=sonnet route_run "#7880|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "an issue closed by merged PRs should be refused (ec=$route_ec)"
grep -q 'already delivered by merged PR #8280, #8288;' "$tmp/route.err" && ok || bad "refusal should name only the closing PRs, not a Refs only PR (#1811) ($(cat "$tmp/route.err"))"
grep -q '#9\b' "$tmp/route.err" && bad "a longer number must not count" || ok
grep -q 'worker-start' "$tmp/orca-route.log" && bad "refused delivered issue must not reach worker-start" || ok
PICK_STUB_MODE=sonnet route_run "#7880|fullstack-dev" claude claude-sonnet-5-5-medium --allow-delivered "follow-up slice"
[ "$route_ec" = 0 ] && ok || bad "--allow-delivered should start anyway (ec=$route_ec) $(cat "$tmp/route.err")"
grep -q 'allow-delivered.*follow-up slice' "$tmp/route.err" && ok || bad "the override reason should be logged ($(cat "$tmp/route.err"))"
GH_STUB_FAIL=1 PICK_STUB_MODE=sonnet route_run "#7880|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a failed gh call must not block the start (ec=$route_ec) $(cat "$tmp/route.err")"
# A child slice whose brief quotes its delivered parent first is checked as the child, the "#<n>|" title (#1811).
printf 'Refs acme/app#7880\n\n## Problem\n\nA child slice of the parent.\n\n%s\n' "$spec_saved" >"$spec_file"
: >"$GH_STUB_LOG"
PICK_STUB_MODE=sonnet route_run "#10099|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a child slice must not be refused for its delivered parent (ec=$route_ec) $(cat "$tmp/route.err")"
grep -q '10099 in:body' "$GH_STUB_LOG" && ok || bad "the delivered check should search the title issue ($(cat "$GH_STUB_LOG"))"
grep -q 'repo:acme/app' "$GH_STUB_LOG" && ok || bad "the child keeps the repo of the parent Refs line ($(cat "$GH_STUB_LOG"))"
grep -q 'get-issue --repo acme/app --number 10099' "$GH_STUB_LOG" && ok || bad "the claim should read the child issue ($(cat "$GH_STUB_LOG"))"
grep -Eq '(get-issue.*--number 7880|issue edit 7880|7880 in:body)' "$GH_STUB_LOG" && bad "the parent must not be checked or claimed ($(cat "$GH_STUB_LOG"))" || ok
# #2260: a brief with `Refs #n` (no repo) is checked against the --repo target's GitHub repo, not the folder the script runs in.
# The stub answers another repo's search with a closing PR and the repo:acme/dots search with none.
cat >"$ghbin/gh-rest" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
[ "$1" != "get-issue" ] || { printf '{"labels":[],"title":""}\n'; exit 0; }
case "$*" in
  *"repo:acme/dots"*) printf '[]\n' ;;
  *) printf '[{"number":77,"body":"Closes #7880"}]\n' ;;
esac
EOS
dots_repo="$tmp/dots-repo"
make_repo "$dots_repo" "$tmp/dots-repo.git"
git -C "$dots_repo" remote set-url origin git@github.com:acme/dots.git
git -C "$dots_repo" config url."$tmp/dots-repo.git".insteadOf git@github.com:acme/dots.git
printf 'Refs #7880\n\n# fullstack-dev - issue 7880\n\n%s\n' "$spec_saved" >"$spec_file"
: >"$GH_STUB_LOG"
PICK_STUB_MODE=sonnet route_run "#7880|fullstack-dev" claude claude-sonnet-5-5-medium --repo "path:$dots_repo"
[ "$route_ec" = 0 ] && ok || bad "another repo's PR that closes the same number must not refuse the start (ec=$route_ec) $(cat "$tmp/route.err")"
grep -q 'search-issues --query is:pr is:merged repo:acme/dots' "$GH_STUB_LOG" && ok || bad "the delivered check should list the --repo target's PRs ($(cat "$GH_STUB_LOG"))"
# A target whose GitHub repo cannot be resolved skips the check instead of reading the folder's PRs.
: >"$GH_STUB_LOG"
PICK_STUB_MODE=sonnet route_run "#7880|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "an unresolvable repo must skip the delivered check (ec=$route_ec) $(cat "$tmp/route.err")"
grep -q 'search-issues --query is:pr is:merged' "$GH_STUB_LOG" && bad "no merged PR list without a repo ($(cat "$GH_STUB_LOG"))" || ok
grep -q 'delivered-issue check skipped' "$tmp/route.err" && ok || bad "the skip should be said ($(cat "$tmp/route.err"))"
# A --worktree-path start names its repo through the worktree, so the check runs there too.
dots_wt="$tmp/dots-wt"
git -C "$dots_repo" worktree add -q -b wt-7880 "$dots_wt" main
: >"$GH_STUB_LOG"
PICK_STUB_MODE=sonnet route_run "#7880|fullstack-dev" claude claude-sonnet-5-5-medium --repo "" --worktree-path "$dots_wt"
[ "$route_ec" = 0 ] && ok || bad "a worktree path start must resolve its repo (ec=$route_ec) $(cat "$tmp/route.err")"
grep -q 'search-issues --query is:pr is:merged repo:acme/dots' "$GH_STUB_LOG" && ok || bad "the delivered check should use the worktree's repo ($(cat "$GH_STUB_LOG"))"
# A builder start whose Allowed files overlap other work is refused unless --allow-overlap REASON (#1678).
overlap_cli="$tmp/overlap-cli.sh"
printf '#!/usr/bin/env bash\necho "overlap: script/a.sh is also in open PR #5" >&2\necho "check-issue-overlap: overlap found. Bundle the overlapping work into one issue, or wait for the other to merge." >&2\nexit 1\n' >"$overlap_cli"
printf 'Refs acme/app#7880\n\n# fullstack-dev - issue 7880\n\n%s\n' "$spec_saved" >"$spec_file"
ISSUE_OVERLAP_CLI="$overlap_cli" PICK_STUB_MODE=sonnet route_run "#7880|fullstack-dev" claude claude-sonnet-5-5-medium --allow-delivered "slice"
[ "$route_ec" -ne 0 ] && ok || bad "an overlapping builder start should be refused (ec=$route_ec)"
grep -q 'overlap: script/a.sh' "$tmp/route.err" && grep -q 'allow-overlap REASON' "$tmp/route.err" && grep -Fq 'worker-startup: refused: ' "$tmp/route.err" && ok || bad "refusal should print the overlap and the override ($(cat "$tmp/route.err"))"
ISSUE_OVERLAP_CLI="$overlap_cli" PICK_STUB_MODE=sonnet route_run "#7880|fullstack-dev" claude claude-sonnet-5-5-medium --allow-delivered "slice" --allow-overlap "same file, rebased"
[ "$route_ec" = 0 ] && ok || bad "--allow-overlap should start anyway (ec=$route_ec) $(cat "$tmp/route.err")"
grep -q 'allow-overlap.*same file, rebased' "$tmp/route.err" && ok || bad "the overlap reason should be logged ($(cat "$tmp/route.err"))"
# #2260: the override prints a warning that the start goes on and never the word refused; without it the refusal stays.
grep -Fq 'worker-startup: warning: --allow-overlap: ' "$tmp/route.err" && ! grep -qi 'refused' "$tmp/route.err" && ok || bad "2260: an overridden overlap should warn and not say refused ($(cat "$tmp/route.err"))"
# The overlap check also runs when the brief has no Refs line and the title names the issue.
printf '# fullstack-dev - issue 7880\n\n%s\n' "$spec_saved" >"$spec_file"
ISSUE_OVERLAP_CLI="$overlap_cli" PICK_STUB_MODE=sonnet route_run "#7880|fullstack-dev" claude claude-sonnet-5-5-medium --allow-delivered "slice"
[ "$route_ec" -ne 0 ] && grep -q 'overlap: script/a.sh' "$tmp/route.err" && ok || bad "a brief with no Refs line should still be checked from the title (ec=$route_ec)"
# fleet-watch issue scan default title "builder - #<n>" is a builder too.
printf 'Refs acme/app#7880\n\n# builder - #7880\n\n%s\n' "$spec_saved" >"$spec_file"
PICK_STUB_MODE=sonnet route_run "#7880|builder" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "the scan default builder title should be refused (ec=$route_ec)"
printf 'Refs acme/app#7881\n\n# fullstack-dev - issue 7881\n\n%s\n' "$spec_saved" >"$spec_file"
PICK_STUB_MODE=sonnet route_run "#7881|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "an issue no merged PR closed should start (ec=$route_ec) $(cat "$tmp/route.err")"

echo "worker-startup-route-1: $pass passed, $fail failed"
[ "$fail" = 0 ]
