#!/usr/bin/env bash
# Tests for worker-startup.sh, route shard 4: builder order and picks, size:L and unreadable labels, and a start without --from.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
setup_shard_fixtures
set -e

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

# A gh stub dir ahead of run_path. The sections below overwrite $ghbin/gh and $ghbin/gh-rest, which stay executable.
ghbin="$tmp/ghbin"
write_gh_stub "$ghbin"
spec_saved=$(cat "$spec_file")
run_path_saved=$run_path
run_path="$ghbin:$run_path"
export GH_REST_CLI="$ghbin/gh-rest"
export GH_STUB_LOG="$tmp/gh-stub.log"
printf 'Refs acme/app#7900\n\n# fullstack-dev - issue 7900\n\n%s\n' "$spec_saved" >"$spec_file"
prior_spec=$(cat "$spec_file")

# #2434: a builder never starts on a size:L issue, nor on one whose labels cannot be read, unless --allow-large REASON.
cat >"$ghbin/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
exit 0
EOS
cat >"$ghbin/gh-rest" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
case "$1" in
  get-issue)
    [ -z "${GH_VIEW_FAIL:-}" ] || exit 1
    printf '%s\n' "${GH_LABELS:-P2}" | jq -Rsc 'split("\n") | map(select(length > 0) | {name: .}) | {labels: ., title: ""}' ;;
  *) printf '[]\n' ;;
esac
exit 0
EOS
views() { grep -c '^get-issue ' "$GH_STUB_LOG" || true; } # label reads; the overlap check reads the body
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

# No gh on PATH and no GH_TOKEN/GITHUB_TOKEN: real gh-rest.sh fails token resolution and refuses.
nogh_path="$bin:/usr/bin:/bin"
if [ -x /usr/bin/gh ] || [ -x /bin/gh ]; then
  mkdir -p "$tmp/nogh"
  # /bin is a link to /usr/bin on Linux, so most names come twice: the first link wins.
  for f in /usr/bin/* /bin/*; do [ "${f##*/}" = gh ] || ln -s "$f" "$tmp/nogh/${f##*/}" 2>/dev/null || true; done
  nogh_path="$bin:$tmp/nogh"
fi
run_path_gh=$run_path
run_path=$nogh_path
saved_rest_cli=$GH_REST_CLI
unset GH_REST_CLI
GH_TOKEN='' GITHUB_TOKEN='' large_run "#7960|fullstack-dev" $sonnet
export GH_REST_CLI="$saved_rest_cli"
[ "$route_ec" -ne 0 ] && grep -q 'refused: could not read the labels of acme/app#7960' "$tmp/route.err" && ! started && ok || bad "a start with no gh should refuse (ec=$route_ec) $(cat "$tmp/route.err")"
run_path=$run_path_gh

# Skipped starts. --tier strong keeps the Strong routing check from reading labels; verify does 0 reads, while rework does
# 1 cached read (prime_builder_issue_labels for P0 ripple injection) and is never refused by the size check on failure.
for btype in rework verify; do
  # brief-lint wants a Verdict link and a Self-check of a rework brief, and post-verdict.sh of a verify one
  printf 'Refs acme/app#7960\nType: %s\n\n# fullstack-dev - issue 7960\nVerdict: https://github.com/acme/app/pull/1#issuecomment-1\n\n%s\n' \
    "$btype" "${spec_saved/- \[ \] Do the task./- [ ] Do the task, add a Self-check, post with script\/post-verdict.sh.}" >"$spec_file"
  want_views=0; [ "$btype" != rework ] || want_views=1
  GH_VIEW_FAIL=1 large_run "#7960|fullstack-dev" $opus --tier strong
  [ "$route_ec" = 0 ] && [ "$(views)" = "$want_views" ] && ok || bad "a $btype brief is not size checked (ec=$route_ec views=$(views)) $(cat "$tmp/route.err")"
done
printf 'Refs acme/app#7960\n\n# qa-sdet - verify 7960\n\n%s\n' "$spec_saved" >"$spec_file"
GH_VIEW_FAIL=1 large_run "#7960|qa-sdet" $sonnet
[ "$route_ec" = 0 ] && [ "$(views)" = 1 ] && grep -q 'labels of acme/app#7960, not claimed' "$tmp/route.err" && ok \
  || bad "a non-builder is not size checked (ec=$route_ec views=$(views)) $(cat "$tmp/route.err")"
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

echo "worker-startup-route-4: $pass passed, $fail failed"
[ "$fail" = 0 ]
