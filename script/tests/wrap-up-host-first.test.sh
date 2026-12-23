#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# #2589: the daily round runs the host-wide disk steps before the per repo children, and its summary line carries the last
# weekly cache cleanup outcome as weekly=<status>:<freed>. Disposable repos; fake orca, gh, brew, bun and cleaners only.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
# A detached weekly cleanup can still write here, so a failed remove is retried, never fatal.
trap 'chmod 700 "$tmp/state" 2>/dev/null; for _ in 1 2 3 4 5; do rm -rf "$tmp" 2>/dev/null && break; sleep 1; done' EXIT
mkdir -p "$tmp/bin" "$tmp/home/Library/Logs" "$tmp/state"
cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'status --json') echo '{"ok":true,"result":{"runtime":{"state":"ready"}}}' ;;
  'repo list --json') printf '{"ok":true,"result":{"repos":[{"path":"%s/one","kind":"git"},{"path":"%s/two","kind":"git"}]}}\n' "$FAKE_DIR" "$FAKE_DIR" ;;
  *) echo '{"ok":true,"result":{}}' ;;
esac
FAKE
for tool in brew bun; do printf '#!/usr/bin/env bash\necho %s >> "$FAKE_DIR/order"\n' "$tool" > "$tmp/bin/$tool"; done
# The fake repo child records its turn, then spends the rest of the round budget.
printf '#!/usr/bin/env bash\necho "child ${@: -1}" >> "$FAKE_DIR/order"\nsleep "${FAKE_CHILD_SLEEP:-0}"\n' > "$tmp/child.sh"
printf '#!/usr/bin/env bash\necho next >> "$FAKE_DIR/order"\n' > "$tmp/next.sh"
printf '#!/usr/bin/env bash\necho "${FAKE_WEEKLY_LINE:-weekly-cache-clean: ran, freed 2.5G}"\n' > "$tmp/weekly.sh"
chmod +x "$tmp/bin/"* "$tmp/child.sh" "$tmp/next.sh"
for r in one two; do mkdir -p "$tmp/$r/.agents"; : > "$tmp/$r/.agents/head-checks.conf"; done

export FAKE_DIR="$tmp" PATH="$tmp/bin:$PATH" HOME="$tmp/home" ORCA_CLI_COMMAND="$tmp/bin/orca" ORCA_TERMINAL_HANDLE=t-own
export WRAP_UP_STATE_DIR="$tmp/state" WRAP_UP_DAILY_LOG="$tmp/round.log" WRAP_UP_EXTRA_BIN='' WRAP_UP_ORCA_APP_BIN="$tmp/no-app"
export WRAP_UP_WORKSPACES_ROOT="$tmp/workspaces" AGENT_STATE_DIR="$tmp/agent-state" WRAP_UP_LOW_DISK_GB=0 WRAP_UP_DAILY_BIG_LOG_KB=1
export WRAP_UP_SCHEDULED_LOAD_CMD='echo 0.1' WRAP_UP_SCHEDULED_CORES_CMD='echo 4'
export WRAP_UP_SCHEDULED_WRAP_UP="$tmp/child.sh" WRAP_UP_NEXT_PRUNE="$tmp/next.sh" WRAP_UP_WEEKLY_CLEAN="$tmp/weekly.sh"
state="$tmp/state/weekly-cache-clean.last"

passed=0; failed=0
check() { if "${@:2}"; then printf 'ok %s\n' "$1"; passed=$((passed+1)); else printf 'FAIL %s\n' "$1"; failed=$((failed+1)); cat "$tmp/output" "$tmp/round.log" "$tmp/order" 2>/dev/null || true; fi; }
daily() { : > "$tmp/order"; : > "$tmp/round.log"; rc=0; bash "$root/script/wrap-up.sh" --daily "$@" > "$tmp/output" 2>&1 || rc=$?; }
summary() { grep -E 'round (ok|failed)' "$tmp/round.log" | tail -n1; }
# The detached weekly cleanup writes the state file, then its log line.
wait_weekly() { for _ in $(seq 1 100); do grep -Fq 'weekly-cache-clean:' "$tmp/round.log" && return 0; sleep 0.1; done; return 1; }
line_of() { grep -n -m1 -e "$1" "$tmp/order" | cut -d: -f1; }
before() { local a b; a=$(line_of "$1"); b=$(line_of "$2"); [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; }

# The first repo child eats the whole budget: the host-wide steps have already run and only the second repo is deferred.
FAKE_CHILD_SLEEP=26 WRAP_UP_SCHEDULED_ROUND_LIMIT=25 daily
wait_weekly || true
check 'brew cleanup ran before the first repo child' before '^brew$' '^child'
check 'bun cache cleanup ran before the first repo child' before '^bun$' '^child'
check '.next sweep ran before the first repo child' before '^next$' '^child'
check 'the second repo has no budget left' test "$(grep -c '^child' "$tmp/order")" -eq 1
check 'the deferred item is the second repo' grep -Fq "(repo $tmp/two: round budget spent)" "$tmp/round.log"

# The host-wide phase has its own cap, so it leaves the rest of the round to the repos.
WRAP_UP_DAILY_HOST_BUDGET=0 daily
wait_weekly || true
check 'a spent host budget skips the .next sweep' bash -c '! grep -qx next "$1"' _ "$tmp/order"
check 'a spent host budget leaves the repo children running' test "$(grep -c '^child' "$tmp/order")" -eq 2

# #2864: the search for old logs walks every worktree. At low I/O priority on a nearly full disk it took minutes, ran before the
# cleaners and had no limit, so it spent the whole host budget and most of the round. A find that hangs on the workspaces stands in.
mkdir -p "$tmp/workspaces" "$tmp/slow"
printf '#!/usr/bin/env bash\ncase "$1" in "$WRAP_UP_WORKSPACES_ROOT") echo scan >> "$FAKE_DIR/order"; sleep 60 ;; esac\nexec %q "$@"\n' "$(command -v find)" > "$tmp/slow/find"
printf '#!/usr/bin/env bash\nprintf "Filesystem 1024-blocks Used Available Capacity Mounted\\nfake 999999999 1 51380224 1%%%% /\\n"\n' > "$tmp/slow/df"
chmod +x "$tmp/slow/"*
mkdir -p "$HOME/Library/Logs"; : > "$HOME/Library/Logs/old.log"; touch -t 202601010000 "$HOME/Library/Logs/old.log"
SECONDS=0
PATH="$tmp/slow:$PATH" WRAP_UP_LOW_DISK_GB=100 WRAP_UP_DAILY_HOST_BUDGET=25 daily
took=$SECONDS
wait_weekly || true
check 'the round ran under LOW_DISK' grep -Fq 'free_gb=49 threshold_gb=100' "$tmp/round.log"
for step in brew bun next; do check "a slow log search leaves $step its time" before "^$step\$" '^scan$'; done
check 'the slow log search stops at the host budget' test "$took" -lt 50
check 'the repo children still run' test "$(grep -c '^child' "$tmp/order")" -eq 2
check 'the log search that ran out of time is deferred' grep -Fq 'old logs: timed out' "$tmp/round.log"
check 'the logs it found before that are removed' test ! -e "$HOME/Library/Logs/old.log"
# A cleaner that hangs leaves a share to each later step.
printf '#!/usr/bin/env bash\necho brew >> "$FAKE_DIR/order"\nsleep 60\n' > "$tmp/slow/brew"; rm "$tmp/slow/find"; chmod +x "$tmp/slow/brew"
cp -p "$tmp/bin/brew" "$tmp/quick-brew"; mv "$tmp/slow/brew" "$tmp/bin/brew"
PATH="$tmp/slow:$PATH" WRAP_UP_LOW_DISK_GB=100 WRAP_UP_DAILY_HOST_BUDGET=90 WRAP_UP_DAILY_STEP_RESERVE=15 daily
wait_weekly || true
check 'a hung brew is deferred' grep -Fq 'brew cleanup -s: timed out' "$tmp/round.log"
for step in bun next; do check "a hung brew leaves $step its time" grep -qx "$step" "$tmp/order"; done
mv "$tmp/quick-brew" "$tmp/bin/brew"

# No state file, then junk: the round still ends and says unknown.
# Every junk line carries the current launch id, so only its own fault can reject it.
launch="$tmp/state/weekly-cache-clean.launch"
plant() { printf '1-1\n' > "$launch"; printf '%s\n' "$1" > "$state"; }
rm -f "$state" "$launch"; daily; wait_weekly || true
check 'missing state file reads weekly=unknown' grep -q 'weekly=unknown' <<< "$(summary)"
check 'missing state file: the round ends ok' test "$rc" -eq 0
plant '1-1 ran 2.5G 1700000000'; daily; wait_weekly || true
check 'a planted valid line is read (control for the junk cases)' grep -q ' weekly=ran:2\.5G' <<< "$(summary)"
for junk in '' 'garbage' '1-1 ran 2.5G' '1-1 ran $(id) 1700000000' '1-1 done 1.0G 1700000000' \
  '1-1 ran 2.5G 2026-99-99T00:00:00+0000' '1-1 ran 2.5G 9999999999' '1-1 ran 2.5G 1700000000 extra' '2-2 ran 2.5G 1700000000'; do
  plant "$junk"; daily; wait_weekly || true
  check "corrupt state '$junk' reads weekly=unknown" grep -q 'weekly=unknown' <<< "$(summary)"
done
rm -f "$state"; mkdir "$state"; daily; wait_weekly || true
check 'a directory as state file reads weekly=unknown' grep -q 'weekly=unknown' <<< "$(summary)"
check 'a directory as state file: the round ends ok' test "$rc" -eq 0
rm -rf "$state"

# One round persists the outcome, the next one reports it.
daily; wait_weekly || true
check 'the outcome is persisted with launch id, status, freed size and epoch' grep -Eqx "$(cat "$launch") ran 2\.5G [0-9]{10}" "$state"
FAKE_WEEKLY_LINE='weekly-cache-clean: partial, freed 0.4G; bun skipped; retried next run' daily; wait_weekly || true
check 'the next summary reports the last outcome' grep -q ' weekly=ran:2\.5G' <<< "$(summary)"
FAKE_WEEKLY_LINE='weekly-cache-clean: failed, freed 0.0G; retried next run' daily; wait_weekly || true
check 'a partial run is reported' grep -q ' weekly=partial:0\.4G' <<< "$(summary)"
printf '#!/usr/bin/env bash\nsleep 5\n' > "$tmp/hung.sh"
WRAP_UP_WEEKLY_CLEAN="$tmp/hung.sh" WRAP_UP_WEEKLY_CLEAN_LIMIT=1 daily; wait_weekly || true
check 'a failed run is reported' grep -q ' weekly=failed:0\.0G' <<< "$(summary)"
# A failed round line carries it too, early enough for the 240 characters the automation summary keeps.
printf '#!/usr/bin/env bash\nexit 1\n' > "$tmp/bad.sh"; chmod +x "$tmp/bad.sh"
WRAP_UP_SCHEDULED_WRAP_UP="$tmp/bad.sh" daily; wait_weekly || true
check 'a timed out run is reported as failed with no size' grep -q 'round failed: weekly=failed:-; ' <<< "$(summary)"

# A dry run reads the outcome and leaves both files alone.
plant '1-1 ran 9.0G 1700000000'
daily --dry-run
check 'a dry run reports the outcome' grep -q ' weekly=ran:9\.0G' <<< "$(summary)"
check 'a dry run does not rewrite the outcome or the launch id' test "$(cat "$state" "$launch")" = "$(printf '1-1 ran 9.0G 1700000000\n1-1')"

# The state directory turns unwritable while the cleanup runs, so it cannot save: the older, valid outcome must not come back.
if [ "$(id -u)" -ne 0 ]; then
  rm -f "$state" "$launch"; daily; wait_weekly || true
  # Waits for the round to drop its lock, then closes the directory before the outcome is saved.
  printf '#!/usr/bin/env bash\nfor _ in $(seq 1 100); do [ -e "$WRAP_UP_STATE_DIR/wrap-up-daily.lock" ] || break; sleep 0.1; done\nchmod 500 "$WRAP_UP_STATE_DIR"\necho "weekly-cache-clean: partial, freed 0.1G; x; retried next run"\n' > "$tmp/lockout.sh"
  WRAP_UP_WEEKLY_CLEAN="$tmp/lockout.sh" daily
  check 'the outcome before the failed save is valid and reported' grep -q ' weekly=ran:2\.5G' <<< "$(summary)"
  for _ in $(seq 1 100); do grep -Fq 'weekly-cache-clean: partial, freed 0.1G' "$tmp/round.log" && break; sleep 0.1; done
  chmod 700 "$tmp/state"
  check 'a failed save is logged' grep -Fq 'weekly-cache-clean: cannot save the outcome' "$tmp/round.log"
  check 'the older outcome is still in the file' grep -q ' ran 2\.5G ' "$state"
  daily; wait_weekly || true
  check 'after a failed save the next round reads weekly=unknown' grep -q 'weekly=unknown' <<< "$(summary)"
  # A launch record that cannot be replaced keeps the cleanup from starting, so its old outcome stays the last one.
  chmod 400 "$launch"; old=$(cat "$launch"); daily
  check 'an unwritable launch record is logged' grep -Fq 'weekly-cache-clean: not started, cannot record the launch' "$tmp/round.log"
  check 'and the round still ends ok' test "$rc" -eq 0
  chmod 600 "$launch"
  check 'and the record is unchanged' test "$(cat "$launch")" = "$old"
fi

printf '%s tests passed; %s failed\n' "$passed" "$failed"
test "$failed" -eq 0
