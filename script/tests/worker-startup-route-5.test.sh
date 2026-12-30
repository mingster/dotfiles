#!/usr/bin/env bash
# Tests for worker-startup.sh, route shard 5: grok starts, and the antigravity sign-in and empty prompt screens.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
setup_shard_fixtures
set -e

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
  *"terminal create"*disk_preflight_probe*)
    printf '%s\n' '{"ok":true,"result":{"terminal":{"handle":"term_disk"}}}'
    ;;
  *"terminal close"*term_disk*)
    printf '%s\n' '{"ok":true,"result":{}}'
    ;;
  *"terminal read"*term_disk*)
    printf '%s\n' '{"ok":true,"result":{"terminal":{"handle":"term_disk","status":"running","tail":["DISK_PREFLIGHT_RC=0"]}}}'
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
# Pick stub for #3218: returns antigravity normally (with optional effort for Effort 8) and claude/sonnet when avoiding antigravity.
cat >"$tmp/agy-pick-stub.py" <<'EOS'
#!/usr/bin/env python3
import json, os, sys
if "--avoid-provider" in sys.argv and "antigravity" in sys.argv:
    print(json.dumps({"selected": {"provider": "claude", "model": "sonnet", "cli_args": ["--model", "sonnet"]}}))
    raise SystemExit(0)
effort = os.environ.get("AGY_PICK_EFFORT", "")
cli_args = ["--model", "gemini-4-neon-medium"] + (["--effort", effort] if effort else [])
print(json.dumps({"selected": {"provider": "antigravity", "model": "gemini-4-neon-medium", "cli_args": cli_args}}))
EOS
chmod +x "$tmp/agy-pick-stub.py"
agy_run() { # <screen file> <stderr>
  : >"$tmp/orca-agy.log"
  set +e
  unset -f python3 2>/dev/null || true
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$tmp/orca-agy" ORCA_STUB_LOG="$tmp/orca-agy.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" \
    PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" USAGE_GATE_PICK="${USAGE_GATE_PICK:-$tmp/agy-pick-stub.py}" \
    AGY_PICK_EFFORT="${AGY_PICK_EFFORT:-}" \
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
# Effort 8: the sign-in fallback picks claude/sonnet with no effort, so the antigravity pick's effort never follows it.
rm -f "$tmp/agy-unavailable.json"
AGY_PICK_EFFORT=high agy_run "$tmp/agy-login.txt" "$tmp/agy-effort.err"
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
export AGYX_LABELS_FILE="$tmp/agyx-labels.txt"
cat >"$agyx_gh/gh" <<'EOS'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >>"$ORCA_STUB_LOG"
if [ "${1:-} ${2:-}" = "issue edit" ] && [ -n "${AGYX_LABELS_FILE:-}" ] && [ -f "$AGYX_LABELS_FILE" ]; then
  shift 2
  add_csv='' rm_csv=''
  while [ $# -gt 0 ]; do
    case "$1" in
      --add-label) add_csv=$2; shift 2 ;;
      --remove-label) rm_csv=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  "$PYTHON" - "$AGYX_LABELS_FILE" "$add_csv" "$rm_csv" <<'PY'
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
exit 0
EOS
chmod +x "$agyx_gh/gh"
cat >"$agyx_gh/gh-rest" <<'EOS'
#!/usr/bin/env bash
printf 'gh-rest %s\n' "$*" >>"$ORCA_STUB_LOG"
case "$1" in
  get-issue)
    if [ -n "${AGYX_LABELS_FILE:-}" ] && [ -f "$AGYX_LABELS_FILE" ]; then
      jq -Rsc 'split("\n") | map(select(length > 0) | {name: .}) | {number: 7950, state: "OPEN", labels: ., title: ""}' "$AGYX_LABELS_FILE"
    else
      printf '%s\n' "${GH_LABELS:-}" | jq -Rsc 'split("\n") | map(select(length > 0) | {name: .}) | {number: 7950, state: "OPEN", labels: ., title: ""}'
    fi ;;
  *) printf '[]\n' ;;
esac
exit 0
EOS
chmod +x "$agyx_gh/gh-rest"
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
  *"terminal create"*disk_preflight_probe*) printf '%s\n' '{"ok":true,"result":{"terminal":{"handle":"term_disk"}}}' ;;
  *"terminal close"*term_disk*) printf '%s\n' '{"ok":true,"result":{}}' ;;
  *"terminal read"*term_disk*) printf '%s\n' '{"ok":true,"result":{"terminal":{"handle":"term_disk","status":"running","tail":["DISK_PREFLIGHT_RC=0"]}}}' ;;
  *"terminal read"*)
    python3 -c '
import json, os
print(json.dumps({"ok": True, "result": {"terminal": {"tail": open(os.environ["AGY_SCREEN"]).read().splitlines()}}}))' ;;
  *) printf 'unexpected orca: %s\n' "$*" >&2; exit 99 ;;
esac
EOS
chmod +x "$tmp/orca-agyx"
cp "$here/../agy-signin.py" "$helper_dir/agy-signin.py"
cp "$here/../issue_state.py" "$helper_dir/issue_state.py"
cp "$here/../check-issue-overlap.sh" "$helper_dir/check-issue-overlap.sh"
agyx_spec="$tmp/agyx-spec.txt"
printf 'Refs acme/app#7950\n\n# fullstack-dev - issue 7950\n\n%s\n' "$(cat "$spec_file")" >"$agyx_spec"
agyx_local() { # <title> [state file] (env WORKER_STARTUP_AGY_SIGNIN=exit unless AGY_X_NOENV)
  : >"$tmp/orca-agyx.log"
  set +e
  unset -f python3 2>/dev/null || true
  env -u BASH_ENV ${AGY_X_NOENV:-WORKER_STARTUP_AGY_SIGNIN=exit} \
    PATH="$agyx_gh:$run_path" GH_REST_CLI="$agyx_gh/gh-rest" ORCA_CLI_COMMAND="$tmp/orca-agyx" ORCA_STUB_LOG="$tmp/orca-agyx.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" \
    PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" USAGE_GATE_PICK="$tmp/agy-pick-stub.py" \
    GH_LABELS="${GH_LABELS:-}" AGYX_LABELS_FILE="$AGYX_LABELS_FILE" \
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
printf '%s\n' "$GH_LABELS" >"$AGYX_LABELS_FILE"
agyx_local "#7950|fullstack-dev"
[ "$agyx_ec" = 10 ] && ok || bad "1832: a signed out issue start exits 10 ($agyx_ec) $(cat "$tmp/agyx.err")"
[ "$(tail -n 1 "$tmp/agyx.err")" = "agy-signin: host=$host_label notify" ] && ok || bad "1832: last stderr line is the notify line ($(tail -n 2 "$tmp/agyx.err"))"
FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" AGY_UNAVAILABLE_STATE="$tmp/agyx-state.json" "$PYTHON" "$here/../agy-signin.py" unavailable "$host_label" && ok || bad "1832: the host is marked"
grep -q 'orchestration worker-stop --dispatch ctx_agy' "$tmp/orca-agyx.log" && ok || bad "1832: the dispatch is stopped"
grep -q 'orchestration worker-release --dispatch ctx_agy' "$tmp/orca-agyx.log" && ok || bad "1832: the dispatch is released"
grep 'worker-stop\|worker-release' "$tmp/orca-agyx.log" | grep -q -- '--environment' && bad "1832: a local start passes no --environment" || ok
grep -q 'worktree rm' "$tmp/orca-agyx.log" && ok || bad "1832: the worktree this start created is removed ($(cat "$tmp/orca-agyx.log"))"
grep -Fq 'issue edit 7950 --repo acme/app --add-label ready-for-agent --remove-label status:進行中' "$tmp/orca-agyx.log" && ok || bad "1832: the labels are put back ($(grep 'gh ' "$tmp/orca-agyx.log"))"
[ "$(grep -c 'orchestration worker-start' "$tmp/orca-agyx.log")" = 1 ] && ok || bad "1832: no second start in process"
# The next start sees the mark and starts on claude; the pre-marked host does not print notify.
printf '%s\n' "$GH_LABELS" >"$AGYX_LABELS_FILE"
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
printf '%s\n' "$GH_LABELS" >"$AGYX_LABELS_FILE"
agyx_local "#7950|fullstack-dev" "$tmp/agyx-state2.json"
[ "$agyx_ec" = 10 ] && ok || bad "1832: a host whose mark ran out exits 10 again ($agyx_ec)"
[ "$(tail -n 1 "$tmp/agyx.err")" = "agy-signin: host=$host_label known" ] && ok || bad "1832: a recently notified host prints known ($(tail -n 2 "$tmp/agyx.err"))"
# #3334: a role:qa issue start claims and restores ready-for-agent on exit 10; a verifier on an in-progress issue edits no label.
rm -f "$tmp/agyx-state.json"
printf 'Refs acme/app#7951\n\n# qa-sdet - issue 7951\n\n%s\n' "$(cat "$spec_file")" >"$agyx_spec"
printf 'ready-for-agent\nrole:qa\nP2\n' >"$AGYX_LABELS_FILE"
agyx_local "#7951|qa-sdet"
[ "$agyx_ec" = 10 ] && ok || bad "1832: a qa-sdet issue start exits 10 too ($agyx_ec)"
grep -Fq 'issue edit 7951 --repo acme/app --add-label ready-for-agent --remove-label status:進行中' "$tmp/orca-agyx.log" && ok || bad "3334: failed qa-sdet issue start restores ready-for-agent ($(grep 'gh ' "$tmp/orca-agyx.log"))"
rm -f "$tmp/agyx-state.json"
printf 'status:進行中\nP2\n' >"$AGYX_LABELS_FILE"
agyx_local "#7951|qa-sdet"
[ "$agyx_ec" = 10 ] && ok || bad "3334: a qa-sdet verifier start on in-progress issue exits 10 ($agyx_ec)"
grep -q 'issue edit' "$tmp/orca-agyx.log" && bad "3334: verifier on in-progress issue edits no label ($(grep 'gh ' "$tmp/orca-agyx.log"))" || ok
rm -f "$tmp/agyx-state.json"
printf 'Refs acme/app#7952\n\n# fullstack-dev - issue 7952\n\n%s\n' "$(cat "$spec_file")" >"$agyx_spec"
cp "$agyx_gh/gh-rest" "$agyx_gh/gh-rest.real"
cat >"$agyx_gh/gh-rest" <<'EOS'
#!/usr/bin/env bash
printf 'gh-rest %s\n' "$*" >>"$ORCA_STUB_LOG"
[ "$1" != "get-issue" ] || exit 1
printf '[]\n'
exit 0
EOS
AGY_X_EXTRA="labels unreadable" agyx_local "#7952|fullstack-dev"
[ "$agyx_ec" = 10 ] && ok || bad "1832: an unclaimed builder start exits 10 ($agyx_ec)"
grep -q 'issue edit' "$tmp/orca-agyx.log" && bad "1832: an unclaimed start edits no label" || ok
mv "$agyx_gh/gh-rest.real" "$agyx_gh/gh-rest"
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
    FLEET_PULL_CONFIG="$tmp/fleet-agyx.json" FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" USAGE_GATE_PICK="$tmp/agy-pick-stub.py" \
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
unset GH_LABELS AGYX_LABELS_FILE

# 1966: one swap rule. A verifier on antigravity never swaps to claude; a builder does.
agyv_spec="$tmp/agyv-spec.txt"
agyv_run() { # <title> <screen file> (env AGYV_PREMARK=1 marks agy-box first)
  : >"$tmp/orca-agyx.log"; rm -f "$tmp/agyv-state.json" "$tmp/agyx-remote.args"
  [ -z "${AGYV_PREMARK:-}" ] || FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" AGY_UNAVAILABLE_STATE="$tmp/agyv-state.json" \
    "$PYTHON" "$here/../agy-signin.py" mark agy-box >/dev/null
  set +e
  env -u BASH_ENV PATH="$agyx_gh:$run_path" ORCA_CLI_COMMAND="$tmp/orca-agyx" ORCA_STUB_LOG="$tmp/orca-agyx.log" \
    FLEET_PULL_CONFIG="$tmp/fleet-agyx.json" FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" USAGE_GATE_PICK="$tmp/agy-pick-stub.py" \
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

echo "worker-startup-route-5: $pass passed, $fail failed"
[ "$fail" = 0 ]
