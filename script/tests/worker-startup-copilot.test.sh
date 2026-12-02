#!/usr/bin/env bash
# start-remote-worker.sh --agent copilot (#2237): the real usage gate reads the role from --title or --task-title and
# the host from --on. A reviewer or qa-sdet title on a copilot_hosts host reaches Orca; a builder title, or none, exits 2.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$root/script/tests/lib/asdf-pin.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

cat > "$tmp/orca" <<'F'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE/calls"
case "$1 $2" in
  "terminal create") echo '{"result":{"terminal":{"handle":"term_fixture"}}}' ;;
  "terminal wait") echo '{"result":{"wait":{"satisfied":true,"status":"exited","exitCode":0}}}' ;;
  "terminal close") echo '{"result":{}}' ;;
  "orchestration worker-start") echo '{"result":{"state":"ready"}}' ;;
  *) echo "unexpected: $*" >&2; exit 99 ;;
esac
F
chmod +x "$tmp/orca"
echo '{"copilot_hosts": ["niteking", "bluedevil"]}' > "$tmp/fleet-pull.json"

launch() { # <host> [worker-start flags]
  local host=$1; shift
  rm -f "$tmp/calls"
  rc=0
  env ORCA_CLI_COMMAND="$tmp/orca" FAKE="$tmp" FLEET_PULL_CONFIG="$tmp/fleet-pull.json" \
    USAGE_GATE_COPILOT_BLOCK="$tmp/copilot-blocked.json" USAGE_GATE_STATE="$tmp" USAGE_GATE_ORCA=false \
    AGENT_STATE_DIR="$tmp" \
    bash "$root/script/start-remote-worker.sh" --on "$host" --agent copilot --model gpt-6-luna \
    --worktree path:/srv/fixture "$@" >"$tmp/out" 2>&1 || rc=$?
}

launch bluedevil --title '#7|qa-sdet' --spec brief
[ "$rc" -eq 0 ] || { cat "$tmp/out"; fail "a qa-sdet title on bluedevil starts (rc=$rc)"; }
grep -q "^orchestration worker-start .*--title #7|qa-sdet" "$tmp/calls" || fail "the start reaches Orca with its title"
echo "copilot qa-sdet --title: ok"

launch BlueDevil --task-title '#7|reviewer' --spec brief
[ "$rc" -eq 0 ] || { cat "$tmp/out"; fail "a reviewer --task-title starts (rc=$rc)"; }
grep -q "^orchestration worker-start .*--task-title #7|reviewer" "$tmp/calls" || fail "the --task-title start reaches Orca"
echo "copilot reviewer --task-title: ok"

launch bluedevil --task-title '#7|fullstack-dev' --spec brief
[ "$rc" -eq 2 ] || fail "a builder title exits 2 (rc=$rc)"
grep -q "not fullstack-dev" "$tmp/out" || fail "the refusal names the role ($(cat "$tmp/out"))"
[ ! -e "$tmp/calls" ] || fail "a builder title never calls Orca"
echo "copilot builder title: ok"

launch bluedevil --spec brief
[ "$rc" -eq 2 ] || fail "no title exits 2 (rc=$rc)"
grep -q "needs a role" "$tmp/out" || fail "the refusal asks for a role ($(cat "$tmp/out"))"
[ ! -e "$tmp/calls" ] || fail "no title never calls Orca"
echo "copilot no title: ok"

launch miniu --title '#7|reviewer' --spec brief
[ "$rc" -eq 2 ] || fail "miniu exits 2 (rc=$rc)"
grep -q "host miniu not in copilot_hosts" "$tmp/out" || fail "the refusal names the host ($(cat "$tmp/out"))"
[ ! -e "$tmp/calls" ] || fail "miniu never calls Orca"
echo "copilot miniu: ok"

# worker-startup.sh passes the title and this host to the same gate (a --retry-of start, the shortest path to it).
git init -q "$tmp/repo"
jq -n --arg r "$tmp/repo" --arg h "$(hostname -s)" '{repos: [$r], copilot_hosts: [$h]}' > "$tmp/fleet-local.json"
start() { # [--title <title>]
  rm -f "$tmp/calls"
  rc=0
  env ORCA_CLI_COMMAND="$tmp/orca" PATH="$tmp:$PATH" FAKE="$tmp" FLEET_PULL_CONFIG="$tmp/fleet-local.json" AGENT_STATE_DIR="$tmp" \
    USAGE_GATE_COPILOT_BLOCK="$tmp/copilot-blocked.json" USAGE_GATE_STATE="$tmp" USAGE_GATE_ORCA=false \
    bash "$root/script/worker-startup.sh" --run run_1 --task task_1 --retry-of ctx_1 --agent copilot --model gpt-6-luna \
    --worktree-path "$tmp/repo" --from term_fixture "$@" >"$tmp/out" 2>&1 || rc=$?
}
start --title '#7|fullstack-dev'
[ "$rc" -eq 3 ] || { cat "$tmp/out"; fail "worker-startup refuses a builder title (rc=$rc)"; }
grep -q "not fullstack-dev" "$tmp/out" || fail "worker-startup names the role"
[ ! -e "$tmp/calls" ] || fail "a refused start never calls Orca"
start
[ "$rc" -eq 3 ] || fail "worker-startup refuses a start with no title (rc=$rc)"
grep -q "needs a role" "$tmp/out" || fail "worker-startup asks for a role"
start --title '#7|qa-sdet'
grep -q "^orchestration worker-start .*--agent copilot" "$tmp/calls" || { cat "$tmp/out"; fail "a qa-sdet start reaches Orca"; }
echo "worker-startup copilot gate: ok"

# A pasted brief that copilot leaves as "[Paste #N - M lines]" gets one Enter. A trust question never does (#2279 follow-up).
cat > "$tmp/orca" <<'F'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE/calls"
case "$1 $2" in
  "orchestration worker-start") echo '{"result":{"state":"ready","dispatchId":"ctx_9","terminal":{"handle":"term_w"}}}' ;;
  "terminal read") cat "$FAKE/screen" ;;
  "terminal send")
    echo send >> "$FAKE/sends"
    if [ -f "$FAKE/swallow" ] && [ "$(wc -l < "$FAKE/sends")" -le "$(cat "$FAKE/swallow")" ]; then :; elif [ -f "$FAKE/screen_after" ]; then cp "$FAKE/screen_after" "$FAKE/screen"; fi
    echo '{"result":{}}' ;;
  "terminal rename"|"terminal set-pane-title"|"terminal list"|"terminal close") echo '{"result":{"terminals":[]}}' ;;
  *) echo "unexpected: $*" >&2; exit 99 ;;
esac
F
screen_start() { # <screen text> [screen after Enter]
  rm -f "$tmp/sends" "$tmp/swallow" "$tmp/screen_after"
  printf '%s\n' "$1" > "$tmp/screen"
  [ -z "${2:-}" ] || printf '%s\n' "$2" > "$tmp/screen_after"
  start --title '#7|qa-sdet'
}
export WORKER_STARTUP_COPILOT_WAIT=0 WORKER_STARTUP_COPILOT_POLLS=2
screen_start '{"result":{"screen":"❯ [Paste #1 - 12 lines]"}}' '{"result":{"screen":"Thinking"}}'
[ "$(grep -c '^terminal send --terminal term_w --enter' "$tmp/calls")" -eq 1 ] || { cat "$tmp/out" "$tmp/calls"; fail "an unsubmitted paste gets exactly one Enter"; }
echo "copilot unsubmitted paste: ok"
screen_start '{"result":{"screen":"Do you trust the files in this folder? [Paste #1 - 12 lines]"}}'
! grep -q '^terminal send' "$tmp/calls" || fail "a trust question is never answered"
grep -q "not answered" "$tmp/out" || fail "the trust question is reported"
echo "copilot trust question: ok"
screen_start '{"result":{"screen":"Thinking about the brief"}}'
! grep -q '^terminal send' "$tmp/calls" || fail "a running worker gets no Enter"
echo "copilot running worker: ok"

# A stale marker in the history (not in the last lines) gets no Enter.
stale=$(printf 'line\n%.0s' 1 2 3 4 5 6 7 8)
screen_start "$(jq -cn --arg s "[Paste #1 - 12 lines]"$'\n'"$stale" '{result:{screen:$s}}')"
! grep -q '^terminal send' "$tmp/calls" || fail "a stale marker in the history gets no Enter"
echo "copilot stale marker: ok"

# A swallowed Enter is retried and the start is confirmed once the marker is gone.
export WORKER_STARTUP_COPILOT_POLLS=5
printf '1\n' > "$tmp/swallow"
printf '%s\n' '{"result":{"screen":"❯ [Paste #1 - 12 lines]"}}' > "$tmp/screen"
printf '%s\n' '{"result":{"screen":"Thinking about the brief"}}' > "$tmp/screen_after"
rm -f "$tmp/sends"
start --title '#7|qa-sdet'
[ "$(wc -l < "$tmp/sends")" -eq 2 ] || { cat "$tmp/out"; fail "a swallowed Enter is sent again (sends=$(wc -l < "$tmp/sends"))"; }
grep -q "took the pasted brief" "$tmp/out" || fail "the retried start is confirmed"
echo "copilot swallowed Enter: ok"

# An Enter that never works is bounded and reported.
printf '%s\n' '{"result":{"screen":"❯ [Paste #1 - 12 lines]"}}' > "$tmp/screen"
rm -f "$tmp/sends" "$tmp/screen_after"
printf '99\n' > "$tmp/swallow"
WORKER_STARTUP_COPILOT_POLLS=10 start --title '#7|qa-sdet'
[ "$(wc -l < "$tmp/sends")" -eq 3 ] || fail "Enter retries stop at three"
grep -q "not started" "$tmp/out" || fail "a brief that never starts is reported"
echo "copilot never starts: ok"
