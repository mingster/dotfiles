#!/usr/bin/env bash
# elon-startup.sh section 0: may this host dispatch? Temp HOME, fixture state repo with a bare
# origin, fake hostname. Never touches the real state directories or the real fleet config.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
# shellcheck source=lib/asdf-pin.sh
. "$root/script/tests/lib/asdf-pin.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# shellcheck source=lib/git-identity.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/git-identity.sh"
use_test_git_identity "$work"
pass=0 fail=0
# An agent terminal exports these; the script would call the real orca (#2233).
unset ORCA_TERMINAL_HANDLE ORCA_CLI_COMMAND

mkdir -p "$work/bin" "$work/script" "$work/home/.claude/state" "$work/cwd"
cp "$root/script/elon-startup.sh" "$work/script/elon-startup.sh"
printf '#!/usr/bin/env bash\n[ "${1:-}" = -s ] && echo "$FAKE_HOST" || echo "$FAKE_HOST.local"\n' > "$work/bin/hostname"
printf '#!/usr/bin/env bash\necho load-stub\n' > "$work/home/.claude/state/fleet-load.sh"
printf 'print("[]")\n' > "$work/script/usage-gate.py"
chmod +x "$work/bin/hostname" "$work/home/.claude/state/fleet-load.sh"
echo '{"hosts":[],"repos":[]}' > "$work/fleet.json"

# Fresh fixture: bare origin with coordinator.conf, a clone as the state repo, a fresh .sync-ok.
setup() {
  rm -rf "$work/origin.git" "$work/seed" "$work/state"
  git init -q --bare -b main "$work/origin.git"
  git clone -q "$work/origin.git" "$work/seed" 2>/dev/null
  printf 'coordinator coordinator-a\nbackup backup-a\n' > "$work/seed/coordinator.conf"
  git -C "$work/seed" add -A && git -C "$work/seed" commit -qm init && git -C "$work/seed" push -q origin HEAD:main
  git clone -q "$work/origin.git" "$work/state"
  echo .sync-ok >> "$work/state/.git/info/exclude"
  touch "$work/state/.sync-ok"
}
age_sync() { python3 -c "import os,time,sys; t=time.time()-int(sys.argv[2])*60; os.utime(sys.argv[1],(t,t))" "$work/state/.sync-ok" "$1"; }

OUT=''
run() { # run <host>
  set +e
  OUT=$(cd "$work/cwd" && FAKE_HOST="$1" HOME="$work/home" PATH="$work/bin:$PATH" AGENT_STATE_DIR="$work/state" \
    FLEET_PULL_CONFIG="$work/fleet.json" GIT_TERMINAL_PROMPT=0 bash "$work/script/elon-startup.sh" --no-pull 2>&1)
  RC=$?
  set -e
}
check() { # check <name> <grep -F pattern, required> [absent pattern]
  local name=$1 want=$2 absent=${3:-}
  if grep -qF -- "$want" <<<"$OUT" && { [ -z "$absent" ] || ! grep -qF -- "$absent" <<<"$OUT"; } && [ "$RC" = 0 ]; then
    pass=$((pass + 1)); echo "ok   $name"
  else
    fail=$((fail + 1)); echo "FAIL $name (want: $want; absent: $absent; rc=$RC)"; echo "$OUT" | sed -n '1,12p' | sed 's/^/     /'
  fi
}

# #2873: run_limited, read from the real script, leaves no process behind that holds a piped stdout open.
eval "$(sed -n '/^run_limited() {/,/^}/p' "$root/script/elon-startup.sh")"
verdict() { # verdict <name> <command...>
  local name=$1; shift
  if "$@"; then pass=$((pass + 1)); echo "ok   $name"; else fail=$((fail + 1)); echo "FAIL $name (rc=$RC, ${took}s)"; fi
}
limited() { # limited <seconds> cmd... ; sets RC and took, reading through a pipe as a caller would
  local t0=$SECONDS
  RC=$( (run_limited "$@" && echo 0 || echo $?) | cat)
  took=$((SECONDS - t0))
}
no_nap() { ! pgrep -f "sleep $nap" >/dev/null; }
nap=47.$$ # a length only this test uses, so pgrep finds only its own sleeps
limited 20 sleep 0.5 # long enough for a watcher, if there is one, to start its own sleep
verdict "a fast command passes" [ "$RC" = 0 ]
verdict "a fast command does not hold the pipe until the limit" [ "$took" -lt 10 ]
limited 20 bash -c 'exit 3'
verdict "a failing command keeps its exit code" [ "$RC" = 3 ]
limited 1 bash -c "sleep $nap; true"
verdict "a timed out command exits non-zero" [ "$RC" -ne 0 ]
verdict "a timed out command stops near its limit" [ "$took" -lt 10 ]
verdict "a timed out command leaves no orphan sleep" no_nap

setup; run coordinator-a
check "all pass" "ok coordinator coordinator-a, state fresh" "NO DISPATCH"
case "$OUT" in "== 0 coordinator"*) pass=$((pass + 1)); echo "ok   section 0 comes first";; *) fail=$((fail + 1)); echo "FAIL section 0 comes first";; esac

setup; run backup-a
check "other host" "NO DISPATCH: this host is backup-a, coordinator is coordinator-a"
check "other host flagged" "PROBLEM" ""

setup; run Coordinator-A
check "case difference passes" "ok coordinator coordinator-a, state fresh" "NO DISPATCH"

setup
echo more >> "$work/seed/coordinator.conf"; git -C "$work/seed" commit -qam two; git -C "$work/seed" push -q origin HEAD:main
run coordinator-a
check "clean state repo fast-forwards to origin/main" "ok coordinator coordinator-a, state fresh" "NO DISPATCH"

setup
echo more >> "$work/seed/coordinator.conf"; git -C "$work/seed" commit -qam two; git -C "$work/seed" push -q origin HEAD:main
echo local-only >> "$work/state/local-diverge"; git -C "$work/state" add local-diverge; git -C "$work/state" commit -qm local
run coordinator-a
check "behind origin (diverged)" "NO DISPATCH: state repo is behind origin/main"

setup; age_sync 45; run coordinator-a
check "stale .sync-ok" "NO DISPATCH: .sync-ok is older than 30 minutes"

setup; age_sync 29; run coordinator-a
check "29 minute .sync-ok passes" "ok coordinator coordinator-a, state fresh" "NO DISPATCH"

setup; rm "$work/state/.sync-ok"; run coordinator-a
check "missing .sync-ok" "NO DISPATCH: no .sync-ok"

setup; mv "$work/state" "$work/state.gone"; run coordinator-a
check "missing state repo" "NO DISPATCH: no state repo"
rm -rf "$work/state.gone"

setup
git -C "$work/seed" rm -q coordinator.conf; echo "backup backup-a" > "$work/seed/coordinator.conf"
git -C "$work/seed" add -A; git -C "$work/seed" commit -qm nocoord; git -C "$work/seed" push -q origin HEAD:main
git -C "$work/state" pull -q
run coordinator-a
check "missing coordinator line" "NO DISPATCH: no coordinator line"

setup; git -C "$work/state" remote set-url origin "$work/nowhere.git"; run coordinator-a
check "fetch failure, local file still read" "NO DISPATCH: fetch of the state repo failed" "this host is"

# #1843: the waiter reads asks with --full, and the open work file that fleet-watch writes is printed at start.
setup; run coordinator-a
check "no open work file is named" "no open work file at $work/home/.local/state/agent-team/elon-open-work.md"
mkdir -p "$work/home/.local/state/agent-team"
printf '# Open asks and live claims\n\n## Open asks\n- question msg_1 from ctx_a, asked 2026-11-25T09:00:00Z: Which port?\n' \
  > "$work/home/.local/state/agent-team/elon-open-work.md"
echo '{"runs":[{"id":"run_t","terminal":"term_t"}]}' > "$work/home/.claude/state/fleet-watch-elon.json"
run coordinator-a
check "open work file is printed" "- question msg_1 from ctx_a, asked 2026-11-25T09:00:00Z: Which port?"
check "open work comes after the jobs" "== 7 open asks and live claims"
if grep -qF -- '--wait --timeout-ms 3600000 --full' "$work/home/.local/state/agent-team/elon-wait.sh"; then
  pass=$((pass + 1)); echo "ok   waiter reads asks with --full"
else
  fail=$((fail + 1)); echo "FAIL waiter reads asks with --full"
fi
rm -rf "$work/home/.local/state" "$work/home/.claude/state/fleet-watch-elon.json"

# #2233: a new coordinator binds the Run and rewrites runs[0].terminal; a live old terminal is named.
cat >"$work/bin/orca" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_ORCA_LOG"
case "$1 $2" in
  "terminal list") echo '{"result":{"terminals":[{"handle":"term_old"},{"handle":"term_new"}]}}' ;;
esac
STUB
chmod +x "$work/bin/orca"
export FAKE_ORCA_LOG="$work/orca.log"
fw="$work/home/.claude/state/fleet-watch-elon.json"
mkdir -p "$work/home/.local/state/agent-team"
setup; : >"$FAKE_ORCA_LOG"
echo '{"runs":[{"id":"run_t","terminal":"term_old"}],"keep":1}' >"$fw"
ORCA_TERMINAL_HANDLE=term_new run coordinator-a
check "takeover binds the run" "bound: this terminal term_new coordinates run run_t"
check "takeover prints old handle" "runs[0].terminal term_old -> term_new"
check "takeover names live old terminal" "TAKEOVER old coordinator terminal term_old still live"
if grep -qF -- "orchestration run-use --id run_t --from term_new" "$FAKE_ORCA_LOG" \
  && [ "$(jq -r '.runs[0].terminal' "$fw")" = term_new ] && [ "$(jq -r '.keep' "$fw")" = 1 ]; then
  pass=$((pass + 1)); echo "ok   run-use called and state rewritten, other keys kept"
else
  fail=$((fail + 1)); echo "FAIL run-use called and state rewritten"
fi
ORCA_TERMINAL_HANDLE=term_new run coordinator-a
check "same handle: bound, no rewrite, no takeover line" "bound: this terminal term_new" "TAKEOVER"
echo '{"runs":[{"id":"run_t","terminal":"term_gone"}]}' >"$fw"
ORCA_TERMINAL_HANDLE=term_new run coordinator-a
check "dead old terminal is not named" "term_gone -> term_new" "TAKEOVER"
rm -f "$fw" "$work/bin/orca"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
