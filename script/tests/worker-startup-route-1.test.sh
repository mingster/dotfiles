#!/usr/bin/env bash
# Tests for worker-startup.sh, route shard 1: builder routing, grok, delivered and claimed issues, and the antigravity start screen.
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
# Builder order (#2131): a claude start is refused while the pick is antigravity.
PICK_STUB_MODE=antigravity route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 1 ] && ok || bad "claude builder should be refused while pick is antigravity (ec=$route_ec)"
grep -Fq 'pick is antigravity' "$tmp/route.err" && ok || bad "refusal should name the picked agent ($(cat "$tmp/route.err"))"
grep -q 'worker-start' "$tmp/orca-route.log" && bad "refused claude builder must not reach worker-start" || ok
grep -q -- '--sensitive' "$tmp/pick-stub.log" && bad "plain start must not pass --sensitive to pick" || ok
PICK_STUB_MODE=antigravity route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium --sensitive
[ "$route_ec" = 1 ] && ok || bad "with a stub that ignores --sensitive the pick still refuses (ec=$route_ec)"
grep -Fq 'fullstack-dev --sensitive' "$tmp/pick-stub.log" && ok || bad "pick should get --sensitive ($(cat "$tmp/pick-stub.log"))"
PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium --on RemoteBox
grep -Fq 'host=RemoteBox' "$tmp/pick-stub.log" && ok || bad "a builder start --on a host should pick with that host ($(cat "$tmp/pick-stub.log") $(cat "$tmp/route.err"))"
PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
grep -Fq 'host=host-primary' "$tmp/pick-stub.log" && ok || bad "a placed builder start should pass --host <placed host> to pick ($(cat "$tmp/pick-stub.log"))"
PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium --sensitive
[ "$route_ec" = 0 ] && ok || bad "sensitive claude start passes when the pick is claude (ec=$route_ec) $(cat "$tmp/route.err")"
grep -Fq 'fullstack-dev --sensitive' "$tmp/pick-stub.log" && ok || bad "sensitive start should pass --sensitive to pick ($(cat "$tmp/pick-stub.log"))"
rm -f "$route_state/route-override.log"
PICK_STUB_MODE=antigravity route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium --route-override "agy is down"
[ "$route_ec" = 0 ] && ok || bad "route override should let claude through (ec=$route_ec) $(cat "$tmp/route.err")"
grep -Fq 'agy is down' "$route_state/route-override.log" && ok || bad "route override should log a row"
PICK_STUB_MODE=antigravity route_run "#5|fullstack-dev" antigravity gemini-4-neon-medium
[ "$route_ec" = 0 ] && ok || bad "antigravity start passes when the pick is antigravity (ec=$route_ec) $(cat "$tmp/route.err")"
PICK_STUB_MODE=noagent route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a pick with no agent line lets the start through (ec=$route_ec) $(cat "$tmp/route.err")"
PICK_STUB_MODE=antigravity route_run "#5|qa-sdet" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "qa-sdet on claude passes (ec=$route_ec) $(cat "$tmp/route.err")"
[ ! -s "$tmp/pick-stub.log" ] && ok || bad "qa-sdet start must not call pick ($(cat "$tmp/pick-stub.log"))"
: >"$tmp/pick-stub.log"
PICK_STUB_MODE=sonnet route_run "#5|elon" antigravity gemini-4-neon-high
[ "$route_ec" = 0 ] && ok || bad "strong role must not hit the builder gate (ec=$route_ec) $(cat "$tmp/route.err")"
grep -q '^elon$' "$tmp/pick-stub.log" && bad "strong role must not be asked to yield to claude" || ok

# Grok (#1097): grok starts locally and --on only for hosts the fleet config lists in grok_hosts.
PICK_STUB_MODE=grok route_run "#5|fullstack-dev" grok grok-4.7
[ "$route_ec" = 0 ] && ok || bad "local grok start exits 0 (ec=$route_ec) $(cat "$tmp/route.err")"
grep -Fq -- '--agent grok --model grok-4.7' "$tmp/orca-route.log" && ok || bad "local grok start should reach worker-start ($(cat "$tmp/orca-route.log"))"
grep -Fq "[folders.\"$(cd "$wt_proof" && pwd -P)\"]" "$GROK_HOME/trusted_folders.toml" && ok || bad "local grok start should trust the worktree (#1312) ($(cat "$GROK_HOME/trusted_folders.toml" 2>&1))"
: >"$tmp/grok-bad-home"
: >"$tmp/orca-route.log"
GROK_HOME="$tmp/grok-bad-home/x" PICK_STUB_MODE=grok route_run "#5|fullstack-dev" grok grok-4.7
[ "$route_ec" -ne 0 ] && ok || bad "grok start must fail when the worktree cannot be trusted (ec=$route_ec)"
grep -q 'worker-start' "$tmp/orca-route.log" && bad "untrusted grok start must not reach worker-start" || ok
cat >"$helper_dir/start-remote-worker.sh" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/grok-remote.args"
printf '%s\n' '{"ok":true,"result":{"dispatchId":"ctx_grok","state":"ready"}}'
exit 0
EOS
chmod +x "$helper_dir/start-remote-worker.sh"
cat >"$tmp/fleet-grok.json" <<EOF
{"hosts": ["grok-box", "plain-box"], "grok_hosts": ["grok-box"], "repos": ["$clean"]}
EOF
cat >"$tmp/fleet-nogrok.json" <<EOF
{"hosts": ["grok-box", "plain-box"], "repos": ["$clean"]}
EOF
grok_on() { # <fleet config> <environment>
  rm -f "$tmp/grok-remote.args"
  set +e
  env -u BASH_ENV \
    PATH="$helper_dir:$run_path" ORCA_CLI_COMMAND="$orca_stub" \
    FLEET_PULL_CONFIG="$1" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    bash --noprofile --norc "$helper_dir/worker-startup.sh" --run run_grok --spec "$spec_file" --title "#1|release-manager" --agent grok --model grok-4.7 \
    --from term_coord --on "$2" --worktree-path /abs/wt >"$tmp/grok-on.out" 2>"$tmp/grok-on.err"
  grok_ec=$?
  set -e
}
grok_on "$tmp/fleet-grok.json" grok-box
[ "$grok_ec" = 0 ] && ok || bad "grok --on a host with the CLI exits 0 ($grok_ec) $(cat "$tmp/grok-on.err")"
grep -Fq -- '--agent grok --model grok-4.7' "$tmp/grok-remote.args" 2>/dev/null && grep -Fq -- '--on grok-box' "$tmp/grok-remote.args" && ok || bad "grok --on should reach the remote start ($(cat "$tmp/grok-remote.args" 2>/dev/null))"
grok_on "$tmp/fleet-grok.json" plain-box
[ "$grok_ec" -ne 0 ] && ok || bad "grok --on a host listed without the CLI should be refused"
grep -q 'no grok CLI' "$tmp/grok-on.err" && ok || bad "grok refusal should name the missing CLI ($(cat "$tmp/grok-on.err"))"
[ -e "$tmp/grok-remote.args" ] && bad "refused grok start must not reach the remote start" || ok
grok_on "$tmp/fleet-nogrok.json" grok-box
[ "$grok_ec" -ne 0 ] && ok || bad "grok --on with no grok_hosts config should be refused"

# A builder brief for a backlog line that a merged PR already carries is refused before worker-start.
ghbin="$tmp/ghbin"
mkdir -p "$ghbin"
cat >"$ghbin/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
[ "$1 $2" != "issue view" ] || exit 0
printf '[{"number":8111,"title":"release notes titles (#7298 L103)"},{"number":9,"title":"other (#7298 L1030)"}]\n' \
  | jq -r "${@: -1}"
EOS
chmod +x "$ghbin/gh"
spec_saved=$(cat "$spec_file")
printf 'Refs acme/app#7298\n\n# fullstack-dev - #7298 L103: titles\n\n%s\n' "$spec_saved" >"$spec_file"
run_path_saved=$run_path
run_path="$ghbin:$run_path"
export GH_STUB_LOG="$tmp/gh-stub.log"
: >"$GH_STUB_LOG"
PICK_STUB_MODE=sonnet route_run "#7298|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "merged backlog line should be refused (ec=$route_ec)"
grep -q 'L103 already merged in PR #8111' "$tmp/route.err" && ok || bad "refusal should name the merged PR ($(cat "$tmp/route.err"))"
grep -q -- '-R acme/app' "$GH_STUB_LOG" && ok || bad "lookup should use the Refs repo ($(cat "$GH_STUB_LOG"))"
grep -q 'worker-start' "$tmp/orca-route.log" && bad "refused builder must not reach worker-start" || ok
printf 'Refs acme/app#7298\n\n# fullstack-dev - #7298 L10: titles\n\n%s\n' "$spec_saved" >"$spec_file"
PICK_STUB_MODE=sonnet route_run "#7298|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "L10 is not L103 or L1030 (ec=$route_ec) $(cat "$tmp/route.err")"
: >"$GH_STUB_LOG"
printf 'Refs acme/app#7298\n\n# qa-sdet - verify #7298 L103\n\n%s\n' "$spec_saved" >"$spec_file"
PICK_STUB_MODE=sonnet route_run "#7298|qa-sdet" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "a verifier for a merged line is not refused (ec=$route_ec) $(cat "$tmp/route.err")"
grep -q '^pr list' "$GH_STUB_LOG" && bad "non-builder must not look up merged PRs" || ok

# A builder brief whose Refs issue a merged PR already closed is refused unless --allow-delivered REASON (#1158).
cat >"$ghbin/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
[ "$1 $2" != "issue view" ] || exit 0
[ "${GH_STUB_FAIL:-}" != 1 ] || exit 1
printf '[{"number":8280,"body":"Part one.\\nCloses #7880"},{"number":8288,"body":"Fixes acme/app#7880"},{"number":8349,"body":"Refs #7880 only"},{"number":9,"body":"Closes #78801"}]\n' \
  | jq -r "${@: -1}"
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
grep -q -- '--search 10099 in:body' "$GH_STUB_LOG" && ok || bad "the delivered check should search the title issue ($(cat "$GH_STUB_LOG"))"
grep -q -- '-R acme/app' "$GH_STUB_LOG" && ok || bad "the child keeps the repo of the parent Refs line ($(cat "$GH_STUB_LOG"))"
grep -q 'issue view 10099 ' "$GH_STUB_LOG" && ok || bad "the claim should read the child issue ($(cat "$GH_STUB_LOG"))"
grep -Eq '(issue (view|edit)|in:body).*\b7880\b|7880 in:body' "$GH_STUB_LOG" && bad "the parent must not be checked or claimed ($(cat "$GH_STUB_LOG"))" || ok
# #2260: a brief with `Refs #n` (no repo) is checked against the --repo target's GitHub repo, not the folder the script runs in.
# The stub answers a repo-less `gh pr list` with another repo's closing PR (the cwd repo) and the -R acme/dots list with none.
cat >"$ghbin/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
[ "$1 $2" != "issue view" ] || exit 0
case " $* " in
  *" -R acme/dots "*) printf '[]\n' ;;
  *) printf '[{"number":77,"body":"Closes #7880"}]\n' ;;
esac | jq -r "${@: -1}"
EOS
dots_repo="$tmp/dots-repo"
git init -q "$dots_repo"
git -C "$dots_repo" remote add origin git@github.com:acme/dots.git
printf 'Refs #7880\n\n# fullstack-dev - issue 7880\n\n%s\n' "$spec_saved" >"$spec_file"
: >"$GH_STUB_LOG"
PICK_STUB_MODE=sonnet route_run "#7880|fullstack-dev" claude claude-sonnet-5-5-medium --repo "path:$dots_repo"
[ "$route_ec" = 0 ] && ok || bad "another repo's PR that closes the same number must not refuse the start (ec=$route_ec) $(cat "$tmp/route.err")"
grep -q -- 'pr list -R acme/dots' "$GH_STUB_LOG" && ok || bad "the delivered check should list the --repo target's PRs ($(cat "$GH_STUB_LOG"))"
# A target whose GitHub repo cannot be resolved skips the check instead of reading the folder's PRs.
: >"$GH_STUB_LOG"
PICK_STUB_MODE=sonnet route_run "#7880|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "an unresolvable repo must skip the delivered check (ec=$route_ec) $(cat "$tmp/route.err")"
grep -q 'pr list --state merged' "$GH_STUB_LOG" && bad "no merged PR list without a repo ($(cat "$GH_STUB_LOG"))" || ok
grep -q 'delivered-issue check skipped' "$tmp/route.err" && ok || bad "the skip should be said ($(cat "$tmp/route.err"))"
# A --worktree-path start names its repo through the worktree, so the check runs there too.
: >"$GH_STUB_LOG"
PICK_STUB_MODE=sonnet route_run "#7880|fullstack-dev" claude claude-sonnet-5-5-medium --repo "" --worktree-path "$dots_repo"
[ "$route_ec" = 0 ] && ok || bad "a worktree path start must resolve its repo (ec=$route_ec) $(cat "$tmp/route.err")"
grep -q -- 'pr list -R acme/dots' "$GH_STUB_LOG" && ok || bad "the delivered check should use the worktree's repo ($(cat "$GH_STUB_LOG"))"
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

# A builder start claims its issue before the worker starts (#1192, #1216, #1692). A verify or rework start leaves it.
cat >"$ghbin/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
case "$1 $2" in
  "pr list") printf '[]\n' | jq -r "${@: -1}" ;;
esac
EOS
printf 'Refs acme/app#7900\n\n# fullstack-dev - issue 7900\n\n%s\n' "$spec_saved" >"$spec_file"
: >"$GH_STUB_LOG"
PICK_STUB_MODE=sonnet route_run "#7900|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" = 0 ] && ok || bad "builder start for a ready issue should succeed (ec=$route_ec) $(cat "$tmp/route.err")"
grep -Fxq -- 'issue edit 7900 -R acme/app --remove-label ready-for-agent --add-label status:進行中 --remove-label needs-triage' "$GH_STUB_LOG" && ok || bad "started builder should drop ready-for-agent and set status:進行中 ($(cat "$GH_STUB_LOG"))"
: >"$GH_STUB_LOG"
PICK_STUB_MODE=sonnet route_run "#7900|qa-sdet" claude claude-sonnet-5-5-medium
grep -q '^issue edit' "$GH_STUB_LOG" && bad "a qa-sdet start must not edit issue labels (#1271)" || ok

# #1692: the claim lands before worker-start; a failed start puts back the labels it changed; an unreadable label set is not claimed.
prior_spec=$(cat "$spec_file")
cat >"$ghbin/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
case "$1 $2" in
  "issue view") [ -z "${GH_VIEW_FAIL:-}" ] || exit 1; printf '%s\n' "${GH_LABELS:-}" ;;
  "pr list") printf '[]\n' | jq -r "${@: -1}" ;;
esac
exit 0
EOS
chmod +x "$ghbin/gh"
printf 'Refs acme/app#7901\n\n# fullstack-dev - issue 7901\n\n%s\n' "$spec_saved" >"$spec_file"
export GH_LABELS=$'ready-for-agent\nP2'
: >"$tmp/orca-route.log"
saved_gh_log=$GH_STUB_LOG
export GH_STUB_LOG="$tmp/orca-route.log"
PICK_STUB_MODE=sonnet route_run "#7901|fullstack-dev" claude claude-sonnet-5-5-medium
export GH_STUB_LOG=$saved_gh_log
[ "$route_ec" = 0 ] && ok || bad "claim order: a builder start should succeed (ec=$route_ec) $(cat "$tmp/route.err")"
claim_line=$(grep -n '^issue edit 7901 -R acme/app --remove-label ready-for-agent --add-label status:進行中' "$tmp/orca-route.log" | head -1 | cut -d: -f1)
start_line=$(grep -n 'orchestration worker-start' "$tmp/orca-route.log" | head -1 | cut -d: -f1)
[ -n "$claim_line" ] && [ -n "$start_line" ] && [ "$claim_line" -lt "$start_line" ] && ok || bad "the claim must land before worker-start (claim=$claim_line start=$start_line)"

# A failed worker-start restores ready-for-agent and takes status:進行中 back off.
cat >"$tmp/orca-fail" <<EOS
#!/usr/bin/env bash
case " \$* " in *" orchestration worker-start "*) echo "worker-start refused" >&2; exit 1 ;; esac
exec "$tmp/orca" "\$@"
EOS
chmod +x "$tmp/orca-fail"
: >"$GH_STUB_LOG"
orca_stub="$tmp/orca-fail" PICK_STUB_MODE=sonnet route_run "#7901|fullstack-dev" claude claude-sonnet-5-5-medium
[ "$route_ec" -ne 0 ] && ok || bad "a refused worker-start must fail the start"
grep -Fxq -- 'issue edit 7901 -R acme/app --add-label ready-for-agent --remove-label status:進行中' "$GH_STUB_LOG" && ok || bad "a failed start must restore ready-for-agent and drop status:進行中 ($(cat "$GH_STUB_LOG"))"

# A label set that cannot be read is not claimed: no edit, and --allow-large lets the start go on.
export GH_VIEW_FAIL=1
: >"$GH_STUB_LOG"
PICK_STUB_MODE=sonnet route_run "#7901|fullstack-dev" claude claude-sonnet-5-5-medium --allow-large "gh is down"
unset GH_VIEW_FAIL GH_LABELS
grep -q '^issue edit' "$GH_STUB_LOG" && bad "an unreadable label set must not be claimed ($(cat "$GH_STUB_LOG"))" || ok
[ "$route_ec" = 0 ] && ok || bad "an unreadable label set must not block the start (ec=$route_ec)"
printf '%s\n' "$prior_spec" >"$spec_file"

# A complex builder start (#1396): fullstack-dev-strong, or a Refs issue labelled size:L, takes the Strong pick.
cat >"$ghbin/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
[ "${GH_STUB_FAIL:-}" != 1 ] || exit 1
case "$1 $2" in
  "pr list") printf '[]\n' | jq -r "${@: -1}" ;;
  "issue view") printf '{"labels":[{"name":"P2"},{"name":"%s"}]}\n' "${GH_STUB_SIZE:-size:S}" | jq -r "${@: -1}" ;;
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
grep -Fq 'issue view 7900 -R acme/app' "$GH_STUB_LOG" && ok || bad "size check should read the Refs issue ($(cat "$GH_STUB_LOG"))"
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

# #2434: a builder never starts on a size:L issue, nor on one whose labels cannot be read, unless --allow-large REASON.
cat >"$ghbin/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
case "$1 $2" in
  "pr list") printf '[]\n' | jq -r "${@: -1}" ;;
  "issue view") [ -z "${GH_VIEW_FAIL:-}" ] || exit 1; printf '%s\n' "${GH_LABELS:-P2}" ;;
esac
exit 0
EOS
views() { grep -c '^issue view .*--json labels' "$GH_STUB_LOG" || true; } # label reads; the overlap check reads the body
started() { grep -q 'orchestration worker-start' "$tmp/orca-route.log"; }
large_run() { # <title> <model> [extra args...]
  : >"$GH_STUB_LOG"
  PICK_STUB_MODE=sonnet route_run "$1" claude "$2" "${@:3}"
}
sonnet=claude-sonnet-5-5-medium opus=claude-fable-5-2-high
printf 'Refs acme/app#7960\n\n# fullstack-dev - issue 7960\n\n%s\n' "$spec_saved" >"$spec_file"
large_run "#7960|fullstack-dev" $sonnet
[ "$route_ec" = 0 ] && [ "$(views)" = 1 ] && ok || bad "a builder start reads the labels exactly once (ec=$route_ec views=$(views)) $(cat "$GH_STUB_LOG")"
GH_LABELS=size:L large_run "#7960|fullstack-dev" $opus
[ "$route_ec" -ne 0 ] && grep -q 'refused: acme/app#7960 is size:L' "$tmp/route.err" && ! started && ok || bad "a size:L builder start should be refused (ec=$route_ec) $(cat "$tmp/route.err")"
GH_LABELS=size:L large_run "#7960|fullstack-dev" $opus --allow-large "one seam"
[ "$route_ec" = 0 ] && grep -q 'allow-large: acme/app#7960 is size:L (one seam)' "$tmp/route.err" && [ "$(views)" = 1 ] && started && ok || bad "--allow-large should start size:L and log (ec=$route_ec views=$(views)) $(cat "$tmp/route.err")"
GH_VIEW_FAIL=1 large_run "#7960|fullstack-dev" $sonnet
[ "$route_ec" -ne 0 ] && grep -q 'refused: could not read the labels of acme/app#7960' "$tmp/route.err" && ! started && ok || bad "a failed label read should refuse (ec=$route_ec) $(cat "$tmp/route.err")"
# fleet-watch reads its reason from that real stderr and must call it a passing gate, not a bad brief.
"$python3_real" - "$here/../fleet-watch.py" "$tmp/route.err" <<'EOS' && ok || bad "fleet-watch should defer the unreadable refusal ($(cat "$tmp/route.err"))"
import importlib.util, sys
spec = importlib.util.spec_from_file_location("fw", sys.argv[1])
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)
sys.exit(0 if fw.start_gate_refusal(fw._start_reason(open(sys.argv[2]).read())) else 1)
EOS
GH_VIEW_FAIL=1 large_run "#7960|fullstack-dev" $sonnet --allow-large "gh is down"
[ "$route_ec" = 0 ] && grep -q 'allow-large: could not read the labels of acme/app#7960 (gh is down)' "$tmp/route.err" && [ "$(views)" = 1 ] && started && ok || bad "--allow-large should start an unreadable issue and log (ec=$route_ec views=$(views)) $(cat "$tmp/route.err")"

# No gh on PATH. Linux keeps gh in /usr/bin, so there the system tools are linked into a dir without it.
nogh_path="$bin:/usr/bin:/bin"
if [ -x /usr/bin/gh ] || [ -x /bin/gh ]; then
  mkdir -p "$tmp/nogh"
  # /bin is a link to /usr/bin on Linux, so most names come twice: the first link wins.
  for f in /usr/bin/* /bin/*; do [ "${f##*/}" = gh ] || ln -s "$f" "$tmp/nogh/${f##*/}" 2>/dev/null || true; done
  nogh_path="$bin:$tmp/nogh"
fi
run_path_gh=$run_path
run_path=$nogh_path
large_run "#7960|fullstack-dev" $sonnet
[ "$route_ec" -ne 0 ] && grep -q 'refused: could not read the labels of acme/app#7960' "$tmp/route.err" && ! started && ok || bad "a start with no gh should refuse (ec=$route_ec) $(cat "$tmp/route.err")"
run_path=$run_path_gh

# Skipped starts. --tier strong keeps the Strong routing check from reading the labels, so any read is the size check's.
for btype in rework verify; do
  # brief-lint wants a Verdict link and a Self-check of a rework brief, and post-verdict.sh of a verify one
  printf 'Refs acme/app#7960\nType: %s\n\n# fullstack-dev - issue 7960\nVerdict: https://github.com/acme/app/pull/1#issuecomment-1\n\n%s\n' \
    "$btype" "${spec_saved/- \[ \] Do the task./- [ ] Do the task, add a Self-check, post with script\/post-verdict.sh.}" >"$spec_file"
  GH_VIEW_FAIL=1 large_run "#7960|fullstack-dev" $opus --tier strong
  [ "$route_ec" = 0 ] && [ "$(views)" = 0 ] && ok || bad "a $btype brief is not size checked (ec=$route_ec views=$(views)) $(cat "$tmp/route.err")"
done
printf 'Refs acme/app#7960\n\n# qa-sdet - verify 7960\n\n%s\n' "$spec_saved" >"$spec_file"
GH_VIEW_FAIL=1 large_run "#7960|qa-sdet" $sonnet
[ "$route_ec" = 0 ] && [ "$(views)" = 0 ] && ok || bad "a non-builder is not size checked (ec=$route_ec views=$(views)) $(cat "$tmp/route.err")"
# A slice and a fleet-watch fix brief still claim the issue. With the labels unreadable they start, and the one read is the
# claim's: it says "not claimed", and the size check would have refused.
claim_only() { # <what> <title>
  GH_VIEW_FAIL=1 large_run "$2" $opus --tier strong
  [ "$route_ec" = 0 ] && [ "$(views)" = 1 ] && grep -q 'labels of acme/app#7960, not claimed' "$tmp/route.err" && ok \
    || bad "$1 is not size checked (ec=$route_ec views=$(views)) $(cat "$tmp/route.err")"
}
printf 'Refs acme/app#7960\n\n# fullstack-dev - #7960 L2: titles\n\n%s\n' "$spec_saved" >"$spec_file"
claim_only "a slice named in the heading" "#7960|fullstack-dev"
printf 'Refs acme/app#7960\n\n# fullstack-dev - issue 7960\n\n%s\n' "$spec_saved" >"$spec_file"
claim_only "a slice named in the title" "#7960|fullstack-dev|#7960 L2"
for kind in rework "head-checks fix"; do
  printf 'Refs acme/app#7960\n\n# fullstack-dev - issue 7960\n\n%s\n' "${spec_saved/Grill approved: owner \"go\" 2026-12-02/Grill approved: fleet-watch $kind of #9}" >"$spec_file"
  claim_only "a fleet-watch $kind brief" "#7960|fullstack-dev"
done
printf '%s\n' "$prior_spec" >"$spec_file"

# A handoff line has no --from: the coordinator's own handle is the sender (#1192).
: >"$tmp/orca-route.log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-route.log" ORCA_TERMINAL_HANDLE=term_coordinator_env \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  USAGE_GATE_PICK="$tmp/pick-stub.py" USAGE_GATE_PRESETS="$root/.orca/presets.json" \
  PICK_STUB_MODE=sonnet PICK_STUB_LOG="$tmp/pick-stub.log" WORKER_STARTUP_STATE="$route_state" \
  bash --noprofile --norc "$script" --run run_route --spec "$spec_file" --title "#7900|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --name nroute --repo "path:$clean" >"$tmp/route.out" 2>"$tmp/route.err"
route_ec=$?
set -e
[ "$route_ec" = 0 ] && ok || bad "a start without --from should use ORCA_TERMINAL_HANDLE (ec=$route_ec) $(cat "$tmp/route.err")"
grep -Fq -- '--from term_coordinator_env' "$tmp/orca-route.log" && ok || bad "worker-start should carry the env handle ($(cat "$tmp/orca-route.log"))"
run_path=$run_path_saved
printf '%s\n' "$spec_saved" >"$spec_file"

# Orca registers the physical checkout. A symlink selector must be rewritten before worktree create.
link_real="$tmp/link-real"
mkdir -p "$link_real"
git -C "$link_real" init -q
ln -s "$link_real" "$tmp/link-repo"
link_physical=$(cd "$tmp/link-repo" && pwd -P)
cat >"$tmp/orca-link" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${ORCA_STUB_LOG:?}"
case " $* " in
  *" worktree create "*)
    printf '%s\n' '{"ok":true,"result":{"worktree":{"path":"/tmp/wt-link"}}}'
    exit 0 ;;
  *" orchestration worker-start "*)
    printf '%s\n' '{"ok":true,"result":{"dispatchId":"ctx_link","taskId":"task_link","runId":"run_x","state":"ready","agent":"claude","model":"sonnet"}}'
    exit 0 ;;
  *" orchestration task-list "*|*" orchestration worker-list "*) printf '%s\n' '{"ok":true,"result":{"tasks":[],"workers":[]}}'; exit 0 ;;
esac
exit 99
EOS
chmod +x "$tmp/orca-link"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$tmp/orca-link" ORCA_STUB_LOG="$tmp/orca-link.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  WORKER_STARTUP_STATE="$tmp/link-state" \
  bash --noprofile --norc "$script" --run run_x --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model sonnet \
  --from term_coord --name nlink --repo "path:$tmp/link-repo" >"$tmp/link.out" 2>"$tmp/link.err"
ec_link=$?
set -e
[ "$ec_link" = 0 ] && ok || bad "symlink repo run exits 0 ($ec_link) $(cat "$tmp/link.err")"
grep -F "path:$link_physical" "$tmp/orca-link.log" >/dev/null && ok || bad "worktree create uses the physical repo ($link_physical) $(cat "$tmp/orca-link.log")"
grep -F "path:$tmp/link-repo" "$tmp/orca-link.log" >/dev/null && bad "worktree create kept the symlink repo" || ok

# Antigravity sign-in screen: the start check fails, and startup returns that on stderr.
# A normal Antigravity screen still exits 0.
cat >"$tmp/orca-agy" <<'EOS'
#!/usr/bin/env bash
set -e
log="${ORCA_STUB_LOG:-/dev/null}"
printf '%s\n' "$*" >>"$log"
case "$*" in
  *"worktree create"*)
    printf '%s\n' "{\"ok\":true,\"result\":{\"worktree\":{\"path\":\"${AGY_WT:?}\"}}}"
    ;;
  *"orchestration worker-start"*)
    printf '%s\n' '{"ok":true,"result":{"dispatchId":"ctx_agy","taskId":"task_agy","runId":"run_agy","state":"ready","agent":"antigravity","model":"gemini-4-neon-medium","terminal":"term_agy"}}'
    ;;
  *"orchestration worker-show"*)
    printf '%s\n' '{"ok":true,"result":{"dispatchId":"ctx_agy","state":"ready","liveness":"live","terminal":"term_agy"}}'
    ;;
  *"orchestration worker-stop"*)
    printf '%s\n' '{"ok":true,"result":{"stopped":true}}'
    ;;
  *"orchestration task-list"*|*"orchestration worker-list"*)
    printf '%s\n' '{"ok":true,"result":{"tasks":[],"workers":[]}}'
    ;;
  *"terminal read"*)
    python3 -c '
import json, os
tail = open(os.environ["AGY_SCREEN"]).read().splitlines()
print(json.dumps({"ok": True, "result": {"terminal": {"tail": tail}}}))
'
    ;;
  *)
    printf 'unexpected orca: %s\n' "$*" >&2
    exit 99
    ;;
esac
EOS
chmod +x "$tmp/orca-agy"
printf '%s\n' 'You are currently not signed in. Select login method' >"$tmp/agy-login.txt"
printf '%s\n' 'Working on the assigned task' 'Running the checks' '>' >"$tmp/agy-ok.txt"
agy_run() { # <screen file> <stderr>
  : >"$tmp/orca-agy.log"
  set +e
  unset -f python3 2>/dev/null || true
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$tmp/orca-agy" ORCA_STUB_LOG="$tmp/orca-agy.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" \
    PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    AGY_WT="$wt_proof" AGY_SCREEN="$1" WORKER_STARTUP_AGY_WAIT=0 AGY_UNAVAILABLE_STATE="$tmp/agy-unavailable.json" \
    bash --noprofile --norc "$script" --run run_agy --spec "$spec_file" --title "#1|fullstack-dev" \
    --agent antigravity --model gemini-4-neon-medium \
    --from term_coord --name nagy --repo "path:$clean" >"$tmp/agy.out" 2>"$2"
  agy_ec=$?
  set -e
}
# 1240: the sign-in screen stops the dispatch and restarts the same brief on claude; a working screen starts once.
agy_run "$tmp/agy-login.txt" "$tmp/agy-login.err"
[ "$agy_ec" = 0 ] && ok || bad "antigravity sign-in screen falls back and exits 0 ($agy_ec) $(cat "$tmp/agy-login.err")"
grep -q '^agy-signin: host=.* fell back to claude$' "$tmp/agy.out" && ok || bad "fallback line missing ($(cat "$tmp/agy.out"))"
grep -q 'orchestration worker-stop --dispatch ctx_agy' "$tmp/orca-agy.log" && ok || bad "sign-in worker is stopped ($(cat "$tmp/orca-agy.log"))"
[ "$(grep -c 'orchestration worker-start' "$tmp/orca-agy.log")" = 2 ] && ok || bad "sign-in start is repeated once ($(cat "$tmp/orca-agy.log"))"
grep -q -- '--agent antigravity --model' "$tmp/orca-agy.log" && grep -q -- '--agent claude --model sonnet' "$tmp/orca-agy.log" && ok || bad "restart is on claude sonnet after an antigravity start"
# Effort 8: the sign-in fallback writes claude sonnet by hand, so the antigravity pick's effort never follows it.
rm -f "$tmp/agy-unavailable.json"
USAGE_GATE_PICK="$tmp/pick-stub.py" PICK_STUB_LOG="$tmp/pick-stub.log" PICK_STUB_MODE=raw \
  PICK_STUB_FLAGS='--agent antigravity --model gemini-4-neon-medium --effort high' agy_run "$tmp/agy-login.txt" "$tmp/agy-effort.err"
[ "$agy_ec" = 0 ] && grep -Fq -- '--agent claude --model sonnet --worktree' "$tmp/orca-agy.log" && ok || bad "effort 8: the sign-in fallback start has no effort (ec=$agy_ec) $(grep -F -- '--agent ' "$tmp/orca-agy.log") $(cat "$tmp/agy-effort.err")"
# 1966: the sign-in screen marks the host first, so the next pick skips it.
FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" AGY_UNAVAILABLE_STATE="$tmp/agy-unavailable.json" "$PYTHON" "$here/../agy-signin.py" unavailable "$(hostname -s)" && ok || bad "1966: the sign-in screen marks the host"
rm -f "$tmp/agy-unavailable.json"
agy_run "$tmp/agy-ok.txt" "$tmp/agy-ok.err"
[ "$agy_ec" = 0 ] && ok || bad "normal antigravity screen should exit 0 ($agy_ec) $(cat "$tmp/agy-ok.err")"
grep -q 'agy-signin' "$tmp/agy.out" && bad "normal antigravity screen must not fall back" || ok
[ "$(grep -c 'orchestration worker-start' "$tmp/orca-agy.log")" = 1 ] && ok || bad "normal antigravity screen starts once"
grep -q 'worker-stop' "$tmp/orca-agy.log" && bad "normal antigravity screen must not stop the worker" || ok
# A host already marked agy-unavailable starts on claude without the first antigravity start.
agy_unavailable_run() {
  : >"$tmp/orca-agy.log"
  host_label=$(hostname -s | tr '[:upper:]' '[:lower:]')
  FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" AGY_UNAVAILABLE_STATE="$tmp/agy-unavailable.json" "$PYTHON" "$here/../agy-signin.py" mark "$host_label" >/dev/null
  agy_run "$tmp/agy-ok.txt" "$tmp/agy-unavailable.err"
}
agy_unavailable_run
[ "$agy_ec" = 0 ] && ok || bad "unavailable host start exits 0 ($agy_ec) $(cat "$tmp/agy-unavailable.err")"
grep -q 'is agy-unavailable, using claude' "$tmp/agy.out" && ok || bad "unavailable host line missing ($(cat "$tmp/agy.out"))"
[ "$(grep -c 'orchestration worker-start' "$tmp/orca-agy.log")" = 1 ] && ok || bad "unavailable host starts once"
grep -q -- '--agent claude --model sonnet' "$tmp/orca-agy.log" && ! grep -q -- '--agent antigravity' "$tmp/orca-agy.log" && ok || bad "unavailable host starts on claude only"

# 1832: WORKER_STARTUP_AGY_SIGNIN=exit. A signed out antigravity start marks the host, stops and releases the dispatch,
# puts the labels back, removes the worktree it made and exits 10; its last stderr line names the host and notify|known.
agyx_gh="$tmp/agyx-gh"
mkdir -p "$agyx_gh"
cat >"$agyx_gh/gh" <<'EOS'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >>"$ORCA_STUB_LOG"
case "$1 $2" in
  "issue view") printf '%s\n' "${GH_LABELS:-}" ;;
  "pr list") printf '[]\n' | jq -r "${@: -1}" ;;
esac
exit 0
EOS
chmod +x "$agyx_gh/gh"
cat >"$tmp/orca-agyx" <<'EOS'
#!/usr/bin/env bash
log="${ORCA_STUB_LOG:-/dev/null}"
printf '%s\n' "$*" >>"$log"
case "$*" in
  *"worktree create"*) printf '%s\n' "{\"ok\":true,\"result\":{\"worktree\":{\"path\":\"${AGY_WT:?}\"}}}" ;;
  *"worktree rm"*) printf '%s\n' '{"ok":true}' ;;
  *"orchestration worker-start"*) printf '%s\n' '{"ok":true,"result":{"dispatchId":"ctx_agy","taskId":"task_agy","runId":"run_agy","state":"ready","agent":"antigravity","terminal":"term_agy"}}' ;;
  *"orchestration worker-stop"*) printf '%s\n' '{"ok":true,"result":{"stopped":true}}' ;;
  *"orchestration worker-release --dispatch ctx_agy --environment"*)
    [ -z "${AGY_REMOTE_RELEASE_FAIL:-}" ] || { echo "remote release refused" >&2; exit 1; }
    printf '%s\n' '{"ok":true}' ;;
  *"orchestration worker-release"*) printf '%s\n' '{"ok":true}' ;;
  *"orchestration task-list"*|*"orchestration worker-list"*) printf '%s\n' '{"ok":true,"result":{"tasks":[],"workers":[]}}' ;;
  *"terminal read"*)
    python3 -c '
import json, os
print(json.dumps({"ok": True, "result": {"terminal": {"tail": open(os.environ["AGY_SCREEN"]).read().splitlines()}}}))' ;;
  *) printf 'unexpected orca: %s\n' "$*" >&2; exit 99 ;;
esac
EOS
chmod +x "$tmp/orca-agyx"
cp "$here/../agy-signin.py" "$helper_dir/agy-signin.py"
cp "$here/../check-issue-overlap.sh" "$helper_dir/check-issue-overlap.sh"
agyx_spec="$tmp/agyx-spec.txt"
printf 'Refs acme/app#7950\n\n# fullstack-dev - issue 7950\n\n%s\n' "$(cat "$spec_file")" >"$agyx_spec"
agyx_local() { # <title> [state file] (env WORKER_STARTUP_AGY_SIGNIN=exit unless AGY_X_NOENV)
  : >"$tmp/orca-agyx.log"
  set +e
  unset -f python3 2>/dev/null || true
  env -u BASH_ENV ${AGY_X_NOENV:-WORKER_STARTUP_AGY_SIGNIN=exit} \
    PATH="$agyx_gh:$run_path" ORCA_CLI_COMMAND="$tmp/orca-agyx" ORCA_STUB_LOG="$tmp/orca-agyx.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" \
    PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" GH_LABELS="${GH_LABELS:-}" \
    AGY_WT="$wt_proof" AGY_SCREEN="$tmp/agy-login.txt" WORKER_STARTUP_AGY_WAIT=0 \
    AGY_UNAVAILABLE_STATE="${2:-$tmp/agyx-state.json}" \
    bash --noprofile --norc "$script" --run run_agy --spec "$agyx_spec" --title "$1" \
    --agent antigravity --model gemini-4-neon-medium \
    --from term_coord --name nagyx --repo "path:$clean" ${AGY_X_EXTRA:+--allow-large "$AGY_X_EXTRA"} >"$tmp/agyx.out" 2>"$tmp/agyx.err"
  agyx_ec=$?
  set -e
}
host_label=$(hostname -s | tr '[:upper:]' '[:lower:]')
rm -f "$tmp/agyx-state.json"
export GH_LABELS=$'ready-for-agent\nP2'
agyx_local "#7950|fullstack-dev"
[ "$agyx_ec" = 10 ] && ok || bad "1832: a signed out issue start exits 10 ($agyx_ec) $(cat "$tmp/agyx.err")"
[ "$(tail -n 1 "$tmp/agyx.err")" = "agy-signin: host=$host_label notify" ] && ok || bad "1832: last stderr line is the notify line ($(tail -n 2 "$tmp/agyx.err"))"
FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" AGY_UNAVAILABLE_STATE="$tmp/agyx-state.json" "$PYTHON" "$here/../agy-signin.py" unavailable "$host_label" && ok || bad "1832: the host is marked"
grep -q 'orchestration worker-stop --dispatch ctx_agy' "$tmp/orca-agyx.log" && ok || bad "1832: the dispatch is stopped"
grep -q 'orchestration worker-release --dispatch ctx_agy' "$tmp/orca-agyx.log" && ok || bad "1832: the dispatch is released"
grep 'worker-stop\|worker-release' "$tmp/orca-agyx.log" | grep -q -- '--environment' && bad "1832: a local start passes no --environment" || ok
grep -q 'worktree rm' "$tmp/orca-agyx.log" && ok || bad "1832: the worktree this start created is removed ($(cat "$tmp/orca-agyx.log"))"
grep -Fq 'issue edit 7950 -R acme/app --add-label ready-for-agent --remove-label status:進行中' "$tmp/orca-agyx.log" && ok || bad "1832: the labels are put back ($(grep 'gh ' "$tmp/orca-agyx.log"))"
[ "$(grep -c 'orchestration worker-start' "$tmp/orca-agyx.log")" = 1 ] && ok || bad "1832: no second start in process"
# The next start sees the mark and starts on claude; the pre-marked host does not print notify.
agyx_local "#7950|fullstack-dev"
[ "$agyx_ec" = 0 ] && ok || bad "1832: the next start on a marked host exits 0 ($agyx_ec) $(cat "$tmp/agyx.err")"
grep -q -- '--agent claude --model sonnet' "$tmp/orca-agyx.log" && ! grep -q -- '--agent antigravity' "$tmp/orca-agyx.log" && ok || bad "1832: the next start is claude only"
# A host notified less than 6 hours ago but whose mark ran out prints known.
rm -f "$tmp/agyx-state2.json"
FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" AGY_UNAVAILABLE_STATE="$tmp/agyx-state2.json" "$PYTHON" "$here/../agy-signin.py" mark "$host_label" >/dev/null
"$PYTHON" -c "
import json,sys
p=sys.argv[1]; d=json.load(open(p));
for r in d.values(): r['until']=0
json.dump(d,open(p,'w'))" "$tmp/agyx-state2.json"
agyx_local "#7950|fullstack-dev" "$tmp/agyx-state2.json"
[ "$agyx_ec" = 10 ] && ok || bad "1832: a host whose mark ran out exits 10 again ($agyx_ec)"
[ "$(tail -n 1 "$tmp/agyx.err")" = "agy-signin: host=$host_label known" ] && ok || bad "1832: a recently notified host prints known ($(tail -n 2 "$tmp/agyx.err"))"
# qa-sdet and a start whose claim failed: exit 10, no label edited.
rm -f "$tmp/agyx-state.json"
printf 'Refs acme/app#7951\n\n# qa-sdet - verify\n\n%s\n' "$(cat "$spec_file")" >"$agyx_spec"
agyx_local "#7951|qa-sdet"
[ "$agyx_ec" = 10 ] && ok || bad "1832: a qa-sdet issue start exits 10 too ($agyx_ec)"
grep -q 'issue edit' "$tmp/orca-agyx.log" && bad "1832: a qa-sdet start edits no label" || ok
rm -f "$tmp/agyx-state.json"
printf 'Refs acme/app#7952\n\n# fullstack-dev - issue 7952\n\n%s\n' "$(cat "$spec_file")" >"$agyx_spec"
cp "$agyx_gh/gh" "$agyx_gh/gh.real"
cat >"$agyx_gh/gh" <<'EOS'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >>"$ORCA_STUB_LOG"
[ "$1 $2" != "issue view" ] || exit 1
exit 0
EOS
AGY_X_EXTRA="labels unreadable" agyx_local "#7952|fullstack-dev"
[ "$agyx_ec" = 10 ] && ok || bad "1832: an unclaimed builder start exits 10 ($agyx_ec)"
grep -q 'issue edit' "$tmp/orca-agyx.log" && bad "1832: an unclaimed start edits no label" || ok
mv "$agyx_gh/gh.real" "$agyx_gh/gh"
# Without the variable (a verifier, fixer, rework or hand start) the in process fallback is unchanged.
rm -f "$tmp/agyx-state.json"
AGY_X_NOENV=A=B agyx_local "#7952|fullstack-dev"
[ "$agyx_ec" = 0 ] && ok || bad "1832: without the variable the sign-in start falls back in process ($agyx_ec)"
grep -q 'worker-release' "$tmp/orca-agyx.log" && bad "1832: without the variable nothing is released" || ok
# Remote: the remote release fails, the coordinator release still runs, the start exits 10 and a reused worktree is kept.
cat >"$helper_dir/start-remote-worker.sh" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/agyx-remote.args"
printf '%s\n' '{"ok":true,"result":{"dispatchId":"ctx_agy","taskId":"task_agy","runId":"run_agy","state":"ready","agent":"antigravity","terminal":"term_agy"}}'
EOS
chmod +x "$helper_dir/start-remote-worker.sh"
cat >"$tmp/fleet-agyx.json" <<EOF
{"hosts": ["agy-box"], "repos": ["$clean"]}
EOF
agyx_remote() {
  : >"$tmp/orca-agyx.log"; rm -f "$tmp/agyx-state.json" "$tmp/agyx-remote.args"
  set +e
  env -u BASH_ENV WORKER_STARTUP_AGY_SIGNIN=exit PATH="$agyx_gh:$run_path" ORCA_CLI_COMMAND="$tmp/orca-agyx" ORCA_STUB_LOG="$tmp/orca-agyx.log" \
    FLEET_PULL_CONFIG="$tmp/fleet-agyx.json" FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    AGY_WT="$wt_proof" AGY_SCREEN="$tmp/agy-login.txt" WORKER_STARTUP_AGY_WAIT=0 AGY_UNAVAILABLE_STATE="$tmp/agyx-state.json" \
    AGY_REMOTE_RELEASE_FAIL="${AGY_REMOTE_RELEASE_FAIL:-}" GH_LABELS="$GH_LABELS" \
    bash --noprofile --norc "$helper_dir/worker-startup.sh" --run run_agy --spec "$agyx_spec" --title "#7952|fullstack-dev" --agent antigravity \
    --model gemini-4-neon-medium --from term_coord --on agy-box --worktree-path /abs/wt >"$tmp/agyx.out" 2>"$tmp/agyx.err"
  agyx_ec=$?
  set -e
}
AGY_REMOTE_RELEASE_FAIL=1 agyx_remote
[ "$agyx_ec" = 10 ] && ok || bad "1832: a failed remote release still exits 10 ($agyx_ec) $(cat "$tmp/agyx.err")"
grep -q 'worker-release --dispatch ctx_agy --environment agy-box' "$tmp/orca-agyx.log" && ok || bad "1832: the remote release runs with --environment"
grep -q 'worker-release --dispatch ctx_agy$' "$tmp/orca-agyx.log" && ok || bad "1832: the coordinator release still runs ($(grep release "$tmp/orca-agyx.log"))"
grep -q 'worker-stop --dispatch ctx_agy --environment agy-box' "$tmp/orca-agyx.log" && ok || bad "1832: the remote stop carries --environment"
[ "$(tail -n 1 "$tmp/agyx.err")" = "agy-signin: host=agy-box notify" ] && ok || bad "1832: remote last line names the remote host ($(tail -n 2 "$tmp/agyx.err"))"
grep -q 'worktree rm' "$tmp/orca-agyx.log" && bad "1832: a reused worktree (--worktree-path) is not removed" || ok
# The mark fails: no exit 10, the dispatch is still stopped and the start falls back to claude in process.
cp "$helper_dir/agy-signin.py" "$tmp/agy-signin.real.py"
cat >"$helper_dir/agy-signin.py" <<'EOS'
#!/usr/bin/env python3
import sys
if sys.argv[1:2] == ['mark']:
    raise SystemExit(1)
raise SystemExit(0 if sys.argv[1:2] in (['match'], ['usable']) else 1)
EOS
agyx_remote
[ "$agyx_ec" = 0 ] && ok || bad "1832: a failed mark does not exit 10 ($agyx_ec) $(cat "$tmp/agyx.err")"
grep -q 'could not mark' "$tmp/agyx.err" && ok || bad "1832: a failed mark is logged"
grep -q 'worker-stop --dispatch ctx_agy' "$tmp/orca-agyx.log" && ok || bad "1832: a failed mark still stops the antigravity dispatch"
grep -q -- '--agent claude' "$tmp/agyx-remote.args" && ok || bad "1832: a failed mark falls back to claude ($(cat "$tmp/agyx-remote.args"))"
cp "$tmp/agy-signin.real.py" "$helper_dir/agy-signin.py"
unset GH_LABELS

# 1966: one swap rule. A verifier on antigravity never swaps to claude; a builder does.
agyv_spec="$tmp/agyv-spec.txt"
agyv_run() { # <title> <screen file> (env AGYV_PREMARK=1 marks agy-box first)
  : >"$tmp/orca-agyx.log"; rm -f "$tmp/agyv-state.json" "$tmp/agyx-remote.args"
  [ -z "${AGYV_PREMARK:-}" ] || FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" AGY_UNAVAILABLE_STATE="$tmp/agyv-state.json" \
    "$PYTHON" "$here/../agy-signin.py" mark agy-box >/dev/null
  set +e
  env -u BASH_ENV PATH="$agyx_gh:$run_path" ORCA_CLI_COMMAND="$tmp/orca-agyx" ORCA_STUB_LOG="$tmp/orca-agyx.log" \
    FLEET_PULL_CONFIG="$tmp/fleet-agyx.json" FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    AGY_WT="$wt_proof" AGY_SCREEN="$2" WORKER_STARTUP_AGY_WAIT=0 AGY_UNAVAILABLE_STATE="$tmp/agyv-state.json" GH_LABELS= \
    bash --noprofile --norc "$helper_dir/worker-startup.sh" --run run_agy --spec "$agyv_spec" --title "$1" --agent antigravity \
    --model gemini-4-neon-medium --from term_coord --on agy-box --worktree-path /abs/wt >"$tmp/agyv.out" 2>"$tmp/agyv.err"
  agyv_ec=$?
  set -e
}
printf 'Refs acme/app#7953\nType: verify\n\n# qa-sdet - verify PR 7953\n\nPost the Verdict with script/post-verdict.sh.\n\n%s\n' "$(cat "$spec_file")" >"$agyv_spec"
AGYV_PREMARK=1 agyv_run "#7953|qa-sdet" "$tmp/agy-ok.txt"
[ "$agyv_ec" = 4 ] && ok || bad "1966: a verifier on a marked host exits 4 ($agyv_ec) $(cat "$tmp/agyv.err")"
[ ! -s "$tmp/agyx-remote.args" ] && ! grep -q 'worker-start' "$tmp/orca-agyx.log" && ok || bad "1966: a verifier on a marked host starts nothing"
grep -q 'using claude' "$tmp/agyv.out" && bad "1966: a verifier never prints the using claude line" || ok
printf 'Refs acme/app#7954\n\n# fullstack-dev - issue 7954\n\n%s\n' "$(cat "$spec_file")" >"$agyv_spec"
AGYV_PREMARK=1 agyv_run "#7954|fullstack-dev" "$tmp/agy-ok.txt"
[ "$agyv_ec" = 0 ] && ok || bad "1966: a builder on a marked host exits 0 ($agyv_ec) $(cat "$tmp/agyv.err")"
grep -q 'agy-signin: host=agy-box is agy-unavailable, using claude' "$tmp/agyv.out" && ok || bad "1966: builder using claude line ($(cat "$tmp/agyv.out"))"
grep -q -- '--agent claude --model sonnet' "$tmp/agyx-remote.args" && ! grep -q -- '--agent antigravity' "$tmp/agyx-remote.args" && ok || bad "1966: builder starts claude/sonnet only ($(cat "$tmp/agyx-remote.args"))"
# A verifier start whose start screen is the sign-in screen: marked, stopped and released, exit 4, no claude start.
printf 'Refs acme/app#7955\n\n# qa-sdet - verify PR 7955\n\n%s\n' "$(cat "$spec_file")" >"$agyv_spec"
agyv_run "#7955|qa-sdet" "$tmp/agy-login.txt"
[ "$agyv_ec" = 4 ] && ok || bad "1966: a signed out verifier start exits 4 ($agyv_ec) $(cat "$tmp/agyv.err")"
FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" AGY_UNAVAILABLE_STATE="$tmp/agyv-state.json" "$PYTHON" "$here/../agy-signin.py" unavailable agy-box && ok || bad "1966: the verifier sign-in screen marks the host"
grep -q 'worker-stop --dispatch ctx_agy --environment agy-box' "$tmp/orca-agyx.log" && ok || bad "1966: the verifier dispatch is stopped"
grep -q 'worker-release --dispatch ctx_agy --environment agy-box' "$tmp/orca-agyx.log" && grep -q 'worker-release --dispatch ctx_agy$' "$tmp/orca-agyx.log" && ok || bad "1966: the verifier dispatch is released on the host and here"
[ "$(grep -c -- '--agent' "$tmp/agyx-remote.args")" = 1 ] && ! grep -q -- '--agent claude' "$tmp/agyx-remote.args" && ok || bad "1966: no claude start follows ($(cat "$tmp/agyx-remote.args"))"
cat >"$helper_dir/agy-signin.py" <<'EOS'
#!/usr/bin/env python3
import sys
if sys.argv[1:2] == ['mark']:
    raise SystemExit(1)
raise SystemExit(0 if sys.argv[1:2] in (['match'], ['usable']) else 1)
EOS
agyv_run "#7955|qa-sdet" "$tmp/agy-login.txt"
[ "$agyv_ec" = 4 ] && ok || bad "1966: a verifier whose mark failed still exits 4 ($agyv_ec) $(cat "$tmp/agyv.err")"
grep -q 'could not mark agy-box' "$tmp/agyv.err" && ok || bad "1966: the failed mark is logged"
! grep -q -- '--agent claude' "$tmp/agyx-remote.args" && ok || bad "1966: a failed mark still starts no claude"
cp "$tmp/agy-signin.real.py" "$helper_dir/agy-signin.py"

# 2359: agy received its brief before the prompt rendered: an empty prompt at ctx 0% on two reads gets the brief once more.
cat >"$tmp/orca-agyp" <<'EOS'
#!/usr/bin/env bash
case "$*" in
  *"orchestration dispatch-show --task task_agy --preamble"*)
    printf '%s\n' "$*" >>"${ORCA_STUB_LOG:?}"; printf '%s\n' '{"ok":true,"result":{"preamble":"BRIEF-PREAMBLE"}}' ;;
  *"terminal send"*) printf '%s\n' "$*" >>"${ORCA_STUB_LOG:?}"; printf '%s\n' '{"ok":true}' ;;
  *) exec "${AGYP_BASE:?}" "$@" ;;
esac
EOS
chmod +x "$tmp/orca-agyp"
printf '%s\n' '  Antigravity CLI v1.4.2' '>' '  ? for shortcuts   ctx: 0%' >"$tmp/agy-empty.txt"
printf '%s\n' '⠋ Thinking' '>' '  esc to interrupt   ctx: 0%' >"$tmp/agy-busy0.txt"
agyp_run() { # <screen file>
  : >"$tmp/orca-agy.log"; rm -f "$tmp/agy-unavailable.json"
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$tmp/orca-agyp" AGYP_BASE="$tmp/orca-agy" ORCA_STUB_LOG="$tmp/orca-agy.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" \
    PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" WORKER_STARTUP_AGY_SETTLE=0 \
    AGY_WT="$wt_proof" AGY_SCREEN="$1" WORKER_STARTUP_AGY_WAIT=0 AGY_UNAVAILABLE_STATE="$tmp/agy-unavailable.json" \
    bash --noprofile --norc "$script" --run run_agy --spec "$spec_file" --title "#1|fullstack-dev" \
    --agent antigravity --model gemini-4-neon-medium \
    --from term_coord --name nagyp --repo "path:$clean" >"$tmp/agyp.out" 2>"$tmp/agyp.err"
  agyp_ec=$?
  set -e
}
agyp_run "$tmp/agy-empty.txt"
[ "$agyp_ec" = 0 ] && ok || bad "2359: an empty agy prompt start exits 0 ($agyp_ec) $(cat "$tmp/agyp.err")"
[ "$(grep -c 'terminal send --terminal term_agy --text BRIEF-PREAMBLE --enter' "$tmp/orca-agy.log")" = 1 ] && ok || bad "2359: the brief is sent once ($(cat "$tmp/orca-agy.log"))"
grep -q '^agy-brief: resent terminal=term_agy$' "$tmp/agyp.err" && ok || bad "2359: the resend is reported ($(cat "$tmp/agyp.err"))"
[ "$(grep -c 'orchestration worker-start' "$tmp/orca-agy.log")" = 1 ] && ok || bad "2359: no second worker start"
for screen in "$tmp/agy-busy0.txt" "$here/fixtures/agy/working-screen.txt" "$tmp/agy-ok.txt"; do
  agyp_run "$screen"
  grep -q 'terminal send' "$tmp/orca-agy.log" && bad "2359: $screen must not get a second brief" || ok
done
# 2359: the incident was on another host: the read, the preamble and the send carry --environment.
: >"$tmp/orca-agyx.log"; rm -f "$tmp/agyv-state.json" "$tmp/agyx-remote.args"
set +e
env -u BASH_ENV PATH="$agyx_gh:$run_path" ORCA_CLI_COMMAND="$tmp/orca-agyp" AGYP_BASE="$tmp/orca-agyx" ORCA_STUB_LOG="$tmp/orca-agyx.log" \
  FLEET_PULL_CONFIG="$tmp/fleet-agyx.json" FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  AGY_WT="$wt_proof" AGY_SCREEN="$tmp/agy-empty.txt" WORKER_STARTUP_AGY_WAIT=0 WORKER_STARTUP_AGY_SETTLE=0 \
  AGY_UNAVAILABLE_STATE="$tmp/agyv-state.json" GH_LABELS= \
  bash --noprofile --norc "$helper_dir/worker-startup.sh" --run run_agy --spec "$agyv_spec" --title "#7956|qa-sdet" --agent antigravity \
  --model gemini-4-neon-medium --from term_coord --on agy-box --worktree-path /abs/wt >"$tmp/agyp.out" 2>"$tmp/agyp.err"
agyp_ec=$?
set -e
[ "$agyp_ec" = 0 ] && ok || bad "2359: remote empty prompt start exits 0 ($agyp_ec) $(cat "$tmp/agyp.err")"
grep -q 'dispatch-show --task task_agy --preamble --json --environment agy-box' "$tmp/orca-agyx.log" && ok || bad "2359: remote preamble read ($(cat "$tmp/orca-agyx.log"))"
grep -q 'terminal send --terminal term_agy --text BRIEF-PREAMBLE --enter --environment agy-box' "$tmp/orca-agyx.log" && ok || bad "2359: remote resend ($(cat "$tmp/orca-agyx.log"))"

# #2524: a --run start within FLEET_PULL_TTL_SEC (default 180) of the last clean pull on this host skips the pull.
# A missing, malformed, future, expired or other-config stamp, FLEET_PULL_TTL_SEC=0 or --force-pull pulls again.
route_state_saved=$route_state
route_state="$tmp/route-state-ttl"
mkdir -p "$route_state"
ttl_stamp="$route_state/fleet-pull.stamp"
pulled() { grep -q "^ok   $clean " "$tmp/route.out"; }
skipped() { grep -q '^fleet-pull: skipped' "$tmp/route.err"; }
ttl_pulls() { # <label>
  [ "$route_ec" = 0 ] && pulled && ! skipped && ok || bad "$1: should pull (ec=$route_ec) $(cat "$tmp/route.out" "$tmp/route.err")"
}
ttl_skips() { # <label>
  [ "$route_ec" = 0 ] && ! pulled && skipped && ok || bad "$1: should skip the pull (ec=$route_ec) $(cat "$tmp/route.out" "$tmp/route.err")"
}
stamp_key() { cut -d' ' -f2 "$ttl_stamp" 2>/dev/null || true; }
PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
ttl_pulls "2524: no stamp"
grep -Eq '^[0-9]+ [0-9]+$' "$ttl_stamp" && ok || bad "2524: a clean pull writes '<epoch> <key>' ($(cat "$ttl_stamp" 2>&1))"
PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
ttl_skips "2524: second start inside the TTL"
grep -q 'orchestration worker-start' "$tmp/orca-route.log" && ok || bad "2524: a start that skips the pull still starts the worker"
FLEET_PULL_TTL_SEC=0 PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
ttl_pulls "2524: FLEET_PULL_TTL_SEC=0"
PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium --force-pull
ttl_pulls "2524: --force-pull"
key=$(stamp_key)
printf '%s %s\n' "$(( $(date +%s) - 181 ))" "$key" >"$ttl_stamp"
PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
ttl_pulls "2524: a stamp older than 180 s"
printf '%s %s\n' "$(( $(date +%s) - 100 ))" "$key" >"$ttl_stamp"
FLEET_PULL_TTL_SEC=60 PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
ttl_pulls "2524: a stamp older than a custom FLEET_PULL_TTL_SEC"
printf '%s %s\n' "$(( $(date +%s) - 100 ))" "$key" >"$ttl_stamp"
PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
ttl_skips "2524: a 100 s old stamp inside the default TTL"
for bad_stamp in 'garbage' "12x $key" '' "$(( $(date +%s) + 600 )) $key" "$(date +%s) 999"; do
  printf '%s\n' "$bad_stamp" >"$ttl_stamp"
  PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
  ttl_pulls "2524: stamp '$bad_stamp' is rejected"
done
rm -f "$ttl_stamp"
FLEET_PULL_TTL_SEC=abc PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
FLEET_PULL_TTL_SEC=abc PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
ttl_pulls "2524: a malformed FLEET_PULL_TTL_SEC always pulls"
route_state=$route_state_saved

# #2819: a qa-sdet or ux-uat brief that signs in as the admin stays on this host, where the Playground password
# is; --on still forces a host, and an anonymous-only brief places normally (here on host-remote).
cat >"$helper_dir/start-remote-worker.sh" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/signin-remote.args"
printf '%s\n' '{"ok":true,"result":{"dispatchId":"ctx_signin","state":"ready"}}'
exit 0
EOS
chmod +x "$helper_dir/start-remote-worker.sh"
cat >"$tmp/load-signin.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=15.0 15.0 15.0\n'
printf 'host-remote cores=8 load=1.0 1.0 1.0\n'
EOS
chmod +x "$tmp/load-signin.sh"
cat >"$tmp/fleet-signin.json" <<'EOF'
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 4, "host-remote": 4},
  "host_load_ceilings": {"host-primary": 12, "host-remote": 12},
  "worker_placement": {"order": ["host-primary", "host-remote"],
                       "repos": {"host-remote": {"repo_fx_clean": "id:remote-clean"}}}
}
EOF
signin_spec="$tmp/signin-spec.txt"
signin_start() { # <title> <brief text> [extra args...]; sets si_ec, logs in $tmp/orca-signin.log and $tmp/signin.err
  { printf '%s\n\n' "$2"; tail -n +2 "$spec_file"; } >"$signin_spec"
  : >"$tmp/orca-signin.log"
  rm -f "$tmp/signin-remote.args"
  set +e
  env -u BASH_ENV \
    PATH="$helper_dir:$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-signin.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="$tmp/fleet-signin.json" FLEET_LOAD_SCRIPT="$tmp/load-signin.sh" \
    WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2819.json" WORKER_STARTUP_STATE="$route_state" \
    bash --noprofile --norc "$helper_dir/worker-startup.sh" --run run_signin --spec "$signin_spec" --title "$1" \
    --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_signin --repo "path:$clean" "${@:3}" \
    >"$tmp/signin.out" 2>"$tmp/signin.err"
  si_ec=$?
  set -e
  rm -f "$tmp/recent-2819.json"
}
signin_local() { # <label>
  [ "$si_ec" = 0 ] && ok || bad "$1 exits 0 ($si_ec) $(cat "$tmp/signin.err")"
  grep -q 'orchestration worker-start' "$tmp/orca-signin.log" && [ ! -e "$tmp/signin-remote.args" ] && ok \
    || bad "$1 starts on this host ($(cat "$tmp/signin-remote.args" 2>/dev/null))"
  grep -q 'signed-in admin brief' "$tmp/signin.err" && ok || bad "$1 says why it stayed here ($(cat "$tmp/signin.err"))"
}
signin_remote() { # <label>
  [ "$si_ec" = 0 ] && ok || bad "$1 exits 0 ($si_ec) $(cat "$tmp/signin.err")"
  grep -q -- '--on host-remote' "$tmp/signin-remote.args" 2>/dev/null && ok \
    || bad "$1 starts on host-remote ($(cat "$tmp/signin-remote.args" 2>/dev/null)) $(cat "$tmp/signin.err")"
  grep -q 'signed-in admin brief' "$tmp/signin.err" && bad "$1 must not pin to this host" || ok
}
signin_start "#5|qa-sdet" "Staging smoke: run ~/dotfiles/script/playground-sign-in.sh, then walk the admin pages."
signin_local "2819: a qa-sdet brief naming playground-sign-in.sh"
signin_start "#5|ux-uat" "Walk staging as the Signed-in admin and check the store settings."
signin_local "2819: a ux-uat brief naming the signed-in admin"
signin_start "#5|qa-sdet" "Staging smoke, anonymous pages only: home, pricing, sign-up form."
signin_remote "2819: an anonymous-only qa-sdet brief"
signin_start "#5|qa-sdet" "Staging smoke, anonymous only, no signed-in admin and no playground-sign-in.sh."
signin_remote "2819: a qa-sdet brief that rules out the signed-in admin"
signin_start "#5|qa-sdet" "Staging smoke: run playground-sign-in.sh, then walk the admin pages." --on host-remote
signin_remote "2819: --on forces a signed-in qa-sdet brief onto another host"
signin_start "#5|fullstack-dev" "Fix the admin page; playground-sign-in.sh is how qa-sdet will check it."
grep -q 'signed-in admin brief' "$tmp/signin.err" && bad "2819: a builder brief is not pinned" || ok

echo "worker-startup-route-1: $pass passed, $fail failed"
[ "$fail" = 0 ]
