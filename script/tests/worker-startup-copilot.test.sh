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

# --- #2299: the Copilot paste submit. Real screens captured on niteking (copilot 1.0.118, --model gpt-6-luna) are in
# fixtures/copilot-screen/ (pending, working, trust, idle). Other rows are built from them.
fx="$root/script/tests/fixtures/copilot-screen"
# shellcheck source=../lib/copilot-screen.sh
. "$root/script/lib/copilot-screen.sh"
screen_json() { jq -Rn --arg t "$1" '{result:{terminal:{handle:"term_w",tail:($t|split("\n"))}}}'; }
rows() { jq -r '.result.terminal.tail[]' "$fx/$1.json"; }
marker='[Paste #1 - 60 lines]'
stale=$(printf '%s\n' "$marker" 'old history line'; rows idle)            # a marker above an idle input box
menu=$(printf '%s\n' '  Requested action' '  ❯ 1. Allow' '  ↑/↓ to navigate · enter to select · esc to cancel')
trust_and_marker=$(rows trust; printf '│ ❯ %s\n' "$marker")
menu_and_marker=$(printf '%s\n' "$menu" '╻▄▄▄▄' "┃ $marker" '╹▀▀▀▀' ' Interactive')
live_and_working=$(printf '%s\n' ' ○ Working ctrl+c interrupt' '╻▄▄▄▄' "┃ $marker" '╹▀▀▀▀' ' Interactive · Manual Approval')
state_is() { # <expected> <label> <json>
  local got; got=$(copilot_screen_state "$3")
  [ "$got" = "$1" ] || fail "classifier $2: want $1, got $got"
}
state_is read-failed "empty read" ''
state_is read-failed "no screen rows" '{"result":{"terminal":{"tail":[]}}}'
state_is trust "real trust capture" "$(cat "$fx/trust.json")"
state_is trust "trust question that also shows a marker" "$(screen_json "$trust_and_marker")"
state_is question "permission menu" "$(screen_json "$menu")"
state_is question "menu that also shows a marker" "$(screen_json "$menu_and_marker")"
state_is working "real working capture" "$(cat "$fx/working.json")"
state_is pending "real pending capture" "$(cat "$fx/pending.json")"
state_is pending "live marker with Working elsewhere" "$(screen_json "$live_and_working")"
state_is other "real idle capture" "$(cat "$fx/idle.json")"
state_is other "stale marker above an idle input box" "$(screen_json "$stale")"
echo "copilot screen classifier: ok"

# The poll loop, through a fake orca. $tmp/reads/N is the Nth screen read (the last one repeats); a missing file means the read fails.
cat > "$tmp/orca" <<'F'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE/calls"
case "$1 $2" in
  "orchestration worker-start") echo "$FAKE_START_JSON" ;;
  "terminal read")
    n=$(($(cat "$FAKE/nreads" 2>/dev/null || echo 0) + 1)); echo "$n" > "$FAKE/nreads"
    [ -n "$(ls "$FAKE/reads" 2>/dev/null)" ] || exit 1
    f="$FAKE/reads/$n"; [ -f "$f" ] || f="$FAKE/reads/$(ls "$FAKE/reads" | sort -n | tail -1)"
    [ "$(cat "$f")" != FAIL ] || exit 1
    cat "$f" ;;
  "terminal send") [ ! -f "$FAKE/sendfail" ] || exit 1; echo '{"result":{}}' ;;
  "terminal rename"|"terminal set-pane-title"|"terminal list"|"terminal close") echo '{"result":{"terminals":[]}}' ;;
  *) echo "unexpected: $*" >&2; exit 99 ;;
esac
F
export FAKE_START_JSON='{"result":{"state":"ready","dispatchId":"ctx_9","terminal":{"handle":"term_w"}}}'
export WORKER_STARTUP_COPILOT_WAIT=0 WORKER_STARTUP_COPILOT_POLLS=6
pend=$(cat "$fx/pending.json"); work=$(cat "$fx/working.json"); trust=$(cat "$fx/trust.json"); idle=$(cat "$fx/idle.json")
menu_json=$(screen_json "$menu")
case_run() { # <label> <expected Enters> <expected stderr line> <screen 1> [screen 2 ...]; "FAIL" is a failed read, SENDFAIL first makes every send fail
  local label=$1 enters=$2 want=$3 n=0 s; shift 3
  rm -rf "$tmp/reads" "$tmp/nreads" "$tmp/sendfail"; mkdir "$tmp/reads"
  [ "${1:-}" != SENDFAIL ] || { touch "$tmp/sendfail"; shift; }
  for s in "$@"; do n=$((n + 1)); printf '%s\n' "$s" > "$tmp/reads/$n"; done
  start --title '#7|qa-sdet'
  got=$(grep -c '^terminal send --terminal term_w --enter' "$tmp/calls" || true)
  [ "$got" -eq "$enters" ] || { cat "$tmp/out" "$tmp/calls"; fail "$label: want $enters Enters, got $got"; }
  [ "$(grep -c '^copilot-submit:' "$tmp/out")" -eq 1 ] || { cat "$tmp/out"; fail "$label: want exactly one copilot-submit line"; }
  grep -qxF "$want" "$tmp/out" || { grep '^copilot-submit:' "$tmp/out"; fail "$label: want line '$want'"; }
  echo "copilot submit $label: ok"
}
case_run running 0 'copilot-submit: running terminal=term_w' "$work"
case_run submitted-after-one-enter 1 'copilot-submit: submitted terminal=term_w enters=1' "$pend" "$work"
case_run submitted-after-swallowed-enter 2 'copilot-submit: submitted terminal=term_w enters=2' "$pend" "$pend" "$work"
case_run stuck 2 'copilot-submit: stuck terminal=term_w enters=2; press Enter in the worker' "$pend"
case_run unconfirmed 1 'copilot-submit: unconfirmed terminal=term_w enters=1; check the worker' "$pend" "$idle"
case_run unreadable 0 'copilot-submit: unreadable terminal=term_w; press Enter if the brief sits unsent' FAIL
case_run unknown 0 'copilot-submit: unknown terminal=term_w; no paste and no work seen' "$idle"
# every send fails: one attempt per poll (6), none lands
case_run send-failed 6 'copilot-submit: send-failed terminal=term_w; Enter could not be sent, press it in the worker' SENDFAIL "$pend"
case_run trust 0 'copilot-submit: trust terminal=term_w; not answered (#2279)' "$trust"
case_run question 0 'copilot-submit: question terminal=term_w; not answered' "$menu_json"
# A start json with no terminal handle: nothing to read or press.
FAKE_START_JSON='{"result":{"state":"ready","dispatchId":"ctx_9"}}' case_run unreadable-no-handle 0 'copilot-submit: unreadable terminal=-; press Enter if the brief sits unsent' "$pend"
# A stale marker above an idle input box gets no Enter.
case_run stale-marker 0 'copilot-submit: unknown terminal=term_w; no paste and no work seen' "$(jq -c --arg m "$marker" '.result.terminal.tail |= [$m] + .' "$fx/idle.json")"
