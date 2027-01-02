#!/usr/bin/env bash
# fleet-health-heal.sh on a fake host: a home folder, stub commands and the real Orca helpers. The stubs log what they were
# asked to do, and print secret-looking text that must never come out.
# shellcheck disable=SC2016,SC2088 # the stubs, and the heal itself, expand these
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh" # before the unset below: the heal must not see the real ASDF_DATA_DIR
tmp=$(mktemp -d)
trap 'chmod -R u+rwx "$tmp" 2>/dev/null || true; rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; [ ! -f "$tmp/out" ] || cat "$tmp/out" >&2; exit 1; }

unset USAGE_GATE_STATE AGENT_STATE_DIR ASDF_DATA_DIR FLEET_ORCA_SUPPORT_DIR FLEET_ORCA_WAIT_SECS XDG_RUNTIME_DIR \
  FLEET_PROBE_PS_CMD FLEET_PROBE_LAUNCHCTL_CMD NODE_MODULES_STORE_ROOT
export PATH="/usr/bin:/bin:$PATH" # an asdf python3 finds no version in the fake home
export HOME="$tmp/home" LOG="$tmp/log" FLEET_HEALTH_DOTFILES="$tmp/dotfiles" FLEET_PROBE_OS=Darwin
export FLEET_HEALTH_PATH="$tmp/bin:/usr/bin:/bin" FLEET_ORCA_APP_BIN="$tmp/bin" APP_PATH_DIRS="$tmp/apps"
export FLEET_PROBE_KILL_CMD="$tmp/bin/fakekill"
mkdir -p "$tmp/bin" "$FLEET_HEALTH_DOTFILES/script"
cp -R "$root/script/lib" "$FLEET_HEALTH_DOTFILES/script/"

stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$tmp/bin/$1"; chmod +x "$tmp/bin/$1"; }
secret='ghp_PLANTEDSECRET1234567890 someone@private.test'
stub uname 'cat "$HOME/os"'
stub hostname 'echo thishost'
stub sleep ':' # waits are counted, not timed
stub orca '
case "$1 $2" in
  "account list") cat "$HOME/accounts" ;;
  "account select") echo "'"$secret"'"; echo "orca $*" >> "$LOG"; exit "$(cat "$HOME/select.rc" 2>/dev/null || echo 0)" ;;
  "orchestration worker-list") cat "$HOME/workers" ;;
  "terminal list") [ ! -f "$HOME/quit" ] || exit 1; cat "$HOME/terminals" ;;
esac'
stub asdf 'echo "'"$secret"'"; echo "asdf $*" >> "$LOG"; exit "$(cat "$HOME/asdf.rc" 2>/dev/null || echo 0)"'
stub launchctl 'if [ "$1" = list ]; then echo "PID Status Label"; exit; fi; echo "launchctl $*" >> "$LOG"; [ ! -f "$HOME/revive" ] || cat "$HOME/revive" >> "$HOME/ps"'
stub systemctl 'echo "systemctl $*" >> "$LOG"; cat "$HOME/revive" >> "$HOME/ps"'
stub osascript 'echo "osascript $*" >> "$LOG"; [ -f "$HOME/stuck" ] || { : > "$HOME/quit"; grep -v "Orca.app/Contents/MacOS" "$HOME/ps" > "$HOME/ps.new"; mv "$HOME/ps.new" "$HOME/ps"; }'
stub open 'echo "open $*" >> "$LOG"; rm -f "$HOME/quit"'
stub fakekill 'echo "kill $*" >> "$LOG"; [ -f "$HOME/unkillable" ] || { grep -v "^$1 " "$HOME/ps" > "$HOME/ps.new"; mv "$HOME/ps.new" "$HOME/ps"; }'
stub ps '
case "$*" in
  "-ww -o args= -p "*) awk -v p="${*: -1}" "\$1 == p { \$1 = \$2 = \"\"; sub(/^ +/, \"\"); print; f = 1 } END { exit !f }" "$HOME/ps" ;;
  *pid=*) cat "$HOME/ps" ;;
  *) sed -E "s/^[0-9]+ [0-9]+ //" "$HOME/ps" ;;
esac'
for tool in tmutil sudo security; do stub "$tool" "echo \"$tool \$*\" >> \"\$LOG\""; done

daemon="$HOME/Library/Application Support/orca/daemon-host/macos/terminal-host-old/bin/orca-terminal-host --listen x"
reset() { # a healthy idle Mac
  rm -rf "$HOME"; mkdir -p "$HOME/.orca/logs" "$HOME/.claude/state/usage-gate"
  : > "$LOG"
  echo Darwin > "$HOME/os"
  export FLEET_PROBE_OS=Darwin
  printf '%s\n' "1 0 /sbin/launchd" "42 1 $daemon" "43 1 $tmp/apps/Orca.app/Contents/MacOS/Orca" "44 1 /usr/bin/vim $daemon" > "$HOME/ps"
  echo '{"ok":true,"result":{"workers":[],"scope":{"source":"all"}}}' > "$HOME/workers"
  echo '{"ok":true,"result":{"terminals":[],"truncated":false}}' > "$HOME/terminals"
  printf '%s\n' 'echo "wrap-up $*" >> "$LOG"' 'echo "removed worktrees=2 orca records=0 deleted local=0"' > "$FLEET_HEALTH_DOTFILES/script/wrap-up.sh"
}
run() { bash "$root/script/fleet-health-heal.sh" "$@" > "$tmp/out" 2>&1 || fail "exit $? for $*"
  if grep -Eq 'PLANTEDSECRET|private.test' "$tmp/out"; then fail "a secret came out"; fi; }
got() { grep -Eq "^heal	$1	$2	.*$3" "$tmp/out" || fail "no line: $1 $2 $3"; } # <check> <status> <text>
logged() { grep -Fxq -- "$1" "$LOG" || { cat "$LOG" >&2; fail "not run: $1"; }; }
not_logged() { if grep -Eq -- "$1" "$LOG"; then cat "$LOG" >&2; fail "ran: $1"; fi; }

# --- claude
accounts() { # <active id or null> <system org> <system pct or null> <m1 org> <m1 pct> <m2 org> <m2 pct>
  python3 - "$@" > "$HOME/accounts" <<'PY'
import json, sys
active, *rest = [None if a == "null" else a for a in sys.argv[1:]]
used = {None: rest[1], "m1": rest[3], "m2": rest[5]}
row = lambda v: {"weekly": {"usedPercent": float(v)}} if v else {}
print(json.dumps({"ok": True, "result": {
    "claude": {"activeAccountId": active, "systemDefaultOrganizationUuid": rest[0],
               "accounts": [{"id": "m1", "email": "someone@private.test", "organizationUuid": rest[2]},
                            {"id": "m2", "email": "someone@private.test", "organizationUuid": rest[4]}]},
    "rateLimits": {"claude": row(used[active]),
                   "inactiveClaudeAccounts": [{"accountId": k, "rateLimits": row(v)} for k, v in used.items() if k != active]}}}))
PY
}
last_good="$HOME/.claude/state/usage-gate/claude-accounts.last-good.json"
now_s=$(date +%s)
fut_s=$((now_s + 3600))
past_s=$((now_s - 3600))
iso_s=$((now_s + 7200))
iso_str=$(python3 -c 'import datetime, sys; print(datetime.datetime.fromtimestamp(int(sys.argv[1]), tz=datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$iso_s")
obs_s=$((now_s - 60))
seed_last_good() {
  printf '{"system":{"pct":99.0,"resets_at":%s,"observed_at":%s},"m1":{"pct":100.0,"resets_at":%s,"observed_at":%s},"m2":{"pct":20.0,"observed_at":%s},"m3":{"pct":85.0,"resets_at":"%s","observed_at":%s},"m4":{"resets_at":%s}}\n' \
    "$fut_s" "$obs_s" "$past_s" "$((past_s - 60))" "$obs_s" "$iso_str" "$obs_s" "$((fut_s + 3600))" > "$last_good"
}
claude() { seed_last_good; run --org ORG --claude-reason "$1" claude; }

reset; accounts m1 ORG null other 10 ORG 20; claude mismatch
got claude healed "own sign in"; logged "orca account select --agent claude --account system"
[ -f "$last_good" ] || fail "heal deleted the saved reset times"
python3 - "$last_good" "$root/script/usage-gate.py" "$fut_s" "$past_s" "$iso_s" <<'PY' || fail "healed last-good lost reset times or kept percentages"
import importlib.util, json, os, sys
path, gate_path = sys.argv[1], sys.argv[2]
fut_s, past_s, iso_s = float(sys.argv[3]), float(sys.argv[4]), float(sys.argv[5])
with open(path, encoding="utf-8") as f:
    saved = json.load(f)
want = {
    "system": {"resets_at": fut_s},
    "m1": {"resets_at": past_s},
    "m3": {"resets_at": iso_s},
    "m4": {"resets_at": fut_s + 3600.0},
}
assert saved == want, f"got {saved!r}, want {want!r}"
spec = importlib.util.spec_from_file_location("usage_gate_check", gate_path)
ug = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ug)
ug.STATE = os.path.dirname(path)
carried = ug.carry_account_readings({k: None for k in ("system", "m1", "m2", "m3", "m4")})
assert carried == {}, f"old percentage readings were carried: {carried!r}"
with open(path, encoding="utf-8") as f:
    after = json.load(f)
assert after == want, f"carry_account_readings altered reset times: {after!r}"
PY
reset; accounts m1 other null other 10 ORG 20; rm -f "$last_good"; run --org ORG --claude-reason mismatch claude
got claude healed "a managed account"; logged "orca account select --agent claude --account m2"
[ ! -e "$last_good" ] || fail "heal created a last-good file when none existed"
reset; accounts null ORG 99 ORG 60 ORG 30; claude exhausted # the least used one
logged "orca account select --agent claude --account m2"
reset; accounts null ORG 99 ORG 99 other 5; claude exhausted
got claude failed "weekly limit"; not_logged "account select"
grep -Fq '"pct":99.0' "$last_good" || fail "a failed heal altered the usage reading"
reset; accounts null other 5 other 10 other 20; claude no-reading
got claude failed "a person must sign in"; not_logged "account select"
reset; accounts m1 ORG null other 10 other 20; echo 1 > "$HOME/select.rc"; claude mismatch
got claude failed "account select failed"
grep -Fq '"pct":99.0' "$last_good" || fail "a failed select altered the usage reading"
reset; accounts m1 ORG null other 10 ORG 20; printf '{broken' > "$last_good"
run --org ORG --claude-reason mismatch claude
got claude failed "could not be"
[ "$(cat "$last_good")" = '{broken' ] || fail "corrupt last-good was overwritten"
reset; accounts m1 ORG null other 10 ORG 20; mkdir -p "$last_good"
run --org ORG --claude-reason mismatch claude
got claude failed "could not be"
[ -d "$last_good" ] || fail "directory at last-good path was removed"
if [ "$(id -u)" != 0 ]; then
  reset; accounts m1 ORG null other 10 ORG 20; seed_last_good; chmod 000 "$last_good"
  run --org ORG --claude-reason mismatch claude
  chmod 644 "$last_good"
  got claude failed "could not be"
  grep -Fq '"pct":99.0' "$last_good" || fail "unreadable last-good was altered"
  reset; accounts m1 ORG null other 10 ORG 20; seed_last_good; chmod 444 "$last_good"
  run --org ORG --claude-reason mismatch claude
  chmod 644 "$last_good"
  got claude failed "could not be"
  grep -Fq '"pct":99.0' "$last_good" || fail "read-only last-good was altered"
  reset; accounts m1 ORG null other 10 ORG 20; seed_last_good; chmod 555 "$(dirname "$last_good")"
  run --org ORG --claude-reason mismatch claude
  chmod 755 "$(dirname "$last_good")"
  got claude failed "could not be"
  grep -Fq '"pct":99.0' "$last_good" || fail "last-good in read-only dir was altered"
  reset; accounts m1 ORG null other 10 ORG 20; seed_last_good; chmod 000 "$(dirname "$last_good")"
  run --org ORG --claude-reason mismatch claude
  chmod 755 "$(dirname "$last_good")"
  got claude failed "could not be"
  grep -Fq '"pct":99.0' "$last_good" || fail "last-good in unsearchable dir was altered"
fi
reset; echo "not json" > "$HOME/accounts"; claude mismatch; got claude failed "could not be read"
run claude; got claude failed "organization could not be read"
accounts m2 other null other 10 ORG 20
[ "$(bash "$root/script/fleet-health-heal.sh" --active-org)" = ORG ] || fail "--active-org is wrong"

# --- toolchain
reset; printf 'python 3.1\nnodejs 77.1.2\n' > "$HOME/.tool-versions"; run toolchain
got toolchain healed "Node 77.1.2"; logged "asdf install nodejs 77.1.2"
reset; printf 'python 3.1\nnodejs 77.1.2\n' > "$HOME/.tool-versions"; echo 1 > "$HOME/asdf.rc"; run toolchain; got toolchain failed "exit 1"
reset; echo 'nodejs latest; rm x' > "$HOME/.tool-versions"; run toolchain
got toolchain failed "pins no Node version"; not_logged asdf
reset; echo 'nodejs 77.1.2' > "$HOME/.tool-versions"; stub asdf 'exec /bin/sleep 30'
begin=$SECONDS; run --budget 1 toolchain; got toolchain failed "time limit"
[ $((SECONDS - begin)) -lt 20 ] || fail "asdf install is not bounded"
reset; mv "$tmp/bin/asdf" "$tmp/asdf.off"; run toolchain; got toolchain failed "asdf is not installed"
mv "$tmp/asdf.off" "$tmp/bin/asdf"

# --- runners
runner="$HOME/actions-runner-app"
reset; mkdir -p "$runner" "$HOME/Library/LaunchAgents"; : > "$runner/.runner"
run --runner actions-runner-app runners; got runners failed "no service is installed"
rm -f "$HOME/.local/state/agent-team/fleet-health-state.json"
echo "<string>$runner</string>" > "$HOME/Library/LaunchAgents/actions.runner.o-r.n.plist"
echo "<string>$runner-two</string>" > "$HOME/Library/LaunchAgents/actions.runner.a.plist" # a longer name is another runner
echo "50 1 $runner/bin.2/Runner.Listener run" > "$HOME/revive"
run --runner actions-runner-app runners
got runners healed "listener runs again"; logged "launchctl kickstart -k gui/$(id -u)/actions.runner.o-r.n"
reset; mkdir -p "$runner"; : > "$runner/.runner"; echo "/x/LaunchAgents/actions.runner.svc.plist" > "$runner/.service"
run --runner actions-runner-app runners
got runners failed "no listener came up"; logged "launchctl kickstart -k gui/$(id -u)/actions.runner.svc"
reset; echo Linux > "$HOME/os"; mkdir -p "$runner"; : > "$runner/.runner"; echo "actions.runner.o-r.n.service" > "$runner/.service"
echo "50 1 $runner/bin/Runner.Listener run" > "$HOME/revive"
run --runner actions-runner-app runners
got runners healed "listener runs again"; logged "systemctl --user restart actions.runner.o-r.n.service"

# --- orca_daemon: the restart, then every refusal, which must stop nothing.
untouched() { not_logged '^(kill|osascript|open) '; }
reset; run --daemon-pid 42 orca_daemon
got orca_daemon healed "PID 42 was ended"
[ "$(cat "$LOG")" = "$(printf '%s\n' 'osascript -e tell application "Orca" to quit' 'kill 42' 'open -a Orca')" ] || { cat "$LOG" >&2; fail "wrong restart order"; }
reset; run --coordinator --daemon-pid 42 orca_daemon; got orca_daemon deferred "coordinator"; untouched
reset; mkdir "$HOME/agent-state"; echo "coordinator ThisHost" > "$HOME/agent-state/coordinator.conf"
run --daemon-pid 42 orca_daemon; got orca_daemon deferred "coordinator"; untouched
for pid in 44 1 999; do # an editor that has the daemon path as an argument, launchd, and nothing
  reset; run --daemon-pid "$pid" orca_daemon; got orca_daemon deferred "PID $pid is not an Orca terminal daemon"; untouched
done
reset; run orca_daemon; got orca_daemon deferred "names no PID"; untouched
reset; echo '{"ok":true,"result":{"workers":[{}],"scope":{"source":"all"}}}' > "$HOME/workers"
run --daemon-pid 42 orca_daemon; got orca_daemon deferred "active workers: 1"; untouched
reset; echo '{"ok":true,"result":{"workers":[],"scope":{"source":"run"}}}' > "$HOME/workers" # not the whole list
run --daemon-pid 42 orca_daemon; got orca_daemon deferred "worker list could not be read"; untouched
reset; echo '{"ok":true,"result":{"terminals":[{"connected":true}],"truncated":false}}' > "$HOME/terminals"
run --daemon-pid 42 orca_daemon; got orca_daemon deferred "active terminals: 1"; untouched
reset; echo '{"ok":true,"result":{"terminals":[],"truncated":true}}' > "$HOME/terminals"
run --daemon-pid 42 orca_daemon; got orca_daemon deferred "terminal list could not be read"; untouched
reset; echo "45 42 /usr/local/bin/agent" >> "$HOME/ps" # held by the old daemon, unknown to Orca
run --daemon-pid 42 orca_daemon; got orca_daemon deferred "live terminals: agent"; untouched
reset; : > "$HOME/stuck"; run --daemon-pid 42 orca_daemon
got orca_daemon failed "did not quit"; not_logged '^kill '
reset; : > "$HOME/unkillable"; run --daemon-pid 42 orca_daemon; got orca_daemon failed "PID 42 did not end"; logged "open -a Orca"
reset; stub open 'exit 1'; run --daemon-pid 42 orca_daemon; got orca_daemon failed "did not answer"
reset; stub orca 'case "$1" in orchestration) cat "$HOME/workers" ;; *) [ ! -f "$HOME/opened" ] || exec /bin/sleep 30; cat "$HOME/terminals" ;; esac'
stub open ': > "$HOME/opened"'; begin=$SECONDS; run --daemon-pid 42 orca_daemon # an Orca that hangs
got orca_daemon failed "did not answer"; [ $((SECONDS - begin)) -lt 30 ] || fail "the wait after the reopen is not bounded"

# --- disk, worktrees, wrap_up
fake_wrap_up() { printf '%s\n' 'echo "wrap-up $*" >> "$LOG"' "$1" > "$FLEET_HEALTH_DOTFILES/script/wrap-up.sh"; }
round='[ "$1" != --daily ] || echo "$(date +%s)$RANDOM wrap-up-daily [7] round ok: repos=1" >> "$WRAP_UP_DAILY_LOG"; echo "removed worktrees=3 orca records=0"'
retired="$HOME/.node-modules-store/retired/snap"
cleanup() { run --repo '~/repo' --repo '~/other repo' --repo '~/absent' "$@"; }
repos() { mkdir -p "$HOME/repo/.git" "$HOME/other repo/.git" "$retired"; touch -t 202001010000 "$retired"; }

reset; repos; fake_wrap_up "$round"; echo keep > "$HOME/mine.txt"; cleanup disk worktrees wrap_up
got disk healed "no retired snapshot"; got worktrees healed "removed 6 worktrees, 2 of 2 repos"; got wrap_up healed "round finished"
[ ! -e "$retired" ] || fail "the retired snapshot stayed"
[ -f "$HOME/mine.txt" ] || fail "a user file is gone"
logged "wrap-up --worktrees-only --apply --repo $HOME/repo"; logged "wrap-up --worktrees-only --apply --repo $HOME/other repo"
logged "wrap-up --daily"; not_logged '^(tmutil|sudo|security) '
reset; repos; fake_wrap_up "$round"; cleanup worktrees # dead worktrees alone start no full round
got worktrees healed "2 of 2 repos"; not_logged "--daily"
reset; repos; fake_wrap_up 'exit 75'; cleanup worktrees; got worktrees deferred "0 of 2 repos finished, the next run"
reset; repos; fake_wrap_up 'exit 1'; cleanup wrap_up; got wrap_up failed "2 failed"; got wrap_up failed "round failed .exit 1."
reset; repos; fake_wrap_up 'exit 0'; cleanup wrap_up; got wrap_up deferred "round was skipped" # no new round line
reset; repos; echo "2026-01-01T00:00:00+0000 wrap-up-daily [7] round ok: repos=1" > "$HOME/.orca/logs/wrap-up-daily.log"
fake_wrap_up ': > "$WRAP_UP_DAILY_LOG"'; cleanup wrap_up; got wrap_up deferred "round was skipped" # the log was rotated, no round ran
reset; repos; fake_wrap_up "$round"; run --budget 60 --repo '~/repo' wrap_up; got wrap_up deferred "no time left"; not_logged "--daily"
reset; repos; fake_wrap_up 'echo "$WRAP_UP_STRICT_KEEP $WRAP_UP_SCHEDULED_CHILD $((WRAP_UP_WORKTREE_BUDGET < WRAP_UP_TOTAL_TIMEOUT))" >> "$LOG"'
cleanup worktrees; logged "1 1 1" # the strict keep rules, and a budget that ends before the limit

# --- persistent heal_attempts ledger (#3081): max 1 attempt per fingerprint until cleared, deferred does not consume.
reset; stub asdf 'echo "'"$secret"'"; echo "asdf $*" >> "$LOG"; exit "$(cat "$HOME/asdf.rc" 2>/dev/null || echo 0)"'
printf 'python 3.1\nnodejs 77.1.2\n' > "$HOME/.tool-versions"; echo 1 > "$HOME/asdf.rc"
run toolchain
got toolchain failed "exit 1"
[ "$(grep -c '^asdf install' "$LOG")" = 1 ] || fail "run 1 should call asdf once"
run toolchain
got toolchain escalate "heal already attempted once"
[ "$(grep -c '^asdf install' "$LOG")" = 1 ] || fail "run 2 on already-attempted fingerprint must perform 0 heals"
fp_tc=$(python3 "$FLEET_HEALTH_DOTFILES/script/lib/health-alert.py" fingerprint thishost fleet toolchain node_pin)
run --clear-fp "$fp_tc"
run toolchain
got toolchain failed "exit 1"
[ "$(grep -c '^asdf install' "$LOG")" = 2 ] || fail "after --clear-fp, heal should run once again"

# Concurrent claim-before-heal: two parallel runs on the same fingerprint invoke asdf exactly once.
reset
stub asdf 'sleep 1; echo "asdf $*" >> "$LOG"; exit 1'
printf 'python 3.1\nnodejs 77.1.2\n' > "$HOME/.tool-versions"
bash "$root/script/fleet-health-heal.sh" toolchain > "$tmp/race1" 2>&1 &
p1=$!
bash "$root/script/fleet-health-heal.sh" toolchain > "$tmp/race2" 2>&1 &
p2=$!
wait "$p1"; wait "$p2"
[ "$(grep -c '^asdf install' "$LOG")" = 1 ] || { cat "$LOG" "$tmp/race1" "$tmp/race2" >&2; fail "concurrent heal ran asdf more than once"; }
cat "$tmp/race1" "$tmp/race2" | grep -Fq 'heal already attempted once' || fail "concurrent loser did not escalate"

# Missing health-alert.py reports ledger unavailable, NOT "already attempted".
reset; printf 'python 3.1\nnodejs 77.1.2\n' > "$HOME/.tool-versions"
mkdir -p "$tmp/isolated"
cp "$root/script/fleet-health-heal.sh" "$tmp/isolated/fleet-health-heal.sh"
FLEET_HEALTH_DOTFILES="$tmp/isolated" bash "$tmp/isolated/fleet-health-heal.sh" toolchain > "$tmp/out" 2>&1 || fail "exit $? for isolated missing ledger"
got toolchain escalate "heal ledger unavailable"
if grep -Fq "already attempted" "$tmp/out"; then fail "missing ledger misreported as already attempted"; fi

# Deferred (busy host) does not burn the 1 attempt.
reset
stub orca '
case "$1 $2" in
  "account list") cat "$HOME/accounts" ;;
  "account select") echo "'"$secret"'"; echo "orca $*" >> "$LOG"; exit "$(cat "$HOME/select.rc" 2>/dev/null || echo 0)" ;;
  "orchestration worker-list") cat "$HOME/workers" ;;
  "terminal list") [ ! -f "$HOME/quit" ] || exit 1; cat "$HOME/terminals" ;;
esac'
stub open 'echo "open $*" >> "$LOG"; rm -f "$HOME/quit"'
echo '{"ok":true,"result":{"workers":[{}],"scope":{"source":"all"}}}' > "$HOME/workers"
run --daemon-pid 42 orca_daemon
got orca_daemon deferred "active workers: 1"; untouched
echo '{"ok":true,"result":{"workers":[],"scope":{"source":"all"}}}' > "$HOME/workers"
run --daemon-pid 42 orca_daemon
got orca_daemon healed "PID 42 was ended"

# --- usage
for bad in "" "nope" "--runner ../x runners" "--budget 0 disk" "--claude-reason x claude" "--org"; do
  rc=0
  # shellcheck disable=SC2086 # words on purpose
  bash "$root/script/fleet-health-heal.sh" $bad > "$tmp/out" 2>&1 || rc=$?
  [ "$rc" = 2 ] || fail "'$bad' exits $rc, expected 2"
done
bash "$root/script/fleet-health-heal.sh" --help | grep -F "Usage: fleet-health-heal.sh" >/dev/null || fail "--help prints no usage"
# The rules in one search: the script calls no snapshot tool and no sign in.
if grep -Ev '^ *#' "$root/script/fleet-health-heal.sh" | grep -E 'tmutil|deletelocalsnapshots|auth login|account add|security ' >/dev/null; then fail "a forbidden command is in the script"; fi

echo "PASS: fleet-health-heal"
