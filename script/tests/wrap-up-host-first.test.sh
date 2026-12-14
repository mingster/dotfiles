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
trap 'for _ in 1 2 3 4 5; do rm -rf "$tmp" 2>/dev/null && break; sleep 1; done' EXIT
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

# No state file, then junk: the round still ends and says unknown.
rm -rf "$state"; daily; wait_weekly || true
check 'missing state file reads weekly=unknown' grep -q 'weekly=unknown' <<< "$(summary)"
check 'missing state file: the round ends ok' test "$rc" -eq 0
for junk in '' 'garbage' 'ran 2.5G' 'ran $(id) 2026-01-01T00:00:00+0000' 'done 1.0G 2026-01-01T00:00:00+0000'; do
  printf '%s\n' "$junk" > "$state"; daily; wait_weekly || true
  check "corrupt state '$junk' reads weekly=unknown" grep -q 'weekly=unknown' <<< "$(summary)"
done
rm -f "$state"; mkdir "$state"; daily; wait_weekly || true
check 'a directory as state file reads weekly=unknown' grep -q 'weekly=unknown' <<< "$(summary)"
check 'a directory as state file: the round ends ok' test "$rc" -eq 0
rm -rf "$state"

# One round persists the outcome, the next one reports it.
daily; wait_weekly || true
check 'the outcome is persisted with status, freed size and time' grep -Eqx 'ran 2\.5G [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}[+-][0-9]{4}' "$state"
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

# A save that fails must not leave the older outcome for the next round.
printf 'ran 9.0G 2026-01-01T00:00:00+0000\n' > "$state"
mkdir -p "$tmp/badmv"
printf '#!/usr/bin/env bash\ncase "${@: -1}" in */weekly-cache-clean.last) exit 1 ;; esac\nexec %q "$@"\n' "$(command -v mv)" > "$tmp/badmv/mv"
chmod +x "$tmp/badmv/mv"
PATH="$tmp/badmv:$PATH" daily
for _ in $(seq 1 100); do grep -Fq "] weekly-cache-clean: ran," "$tmp/round.log" && break; sleep 0.1; done
check 'a failed save is logged' grep -Fq 'weekly-cache-clean: cannot save the outcome' "$tmp/round.log"
check 'a failed save leaves no temp file' bash -c '! ls "$1".* >/dev/null 2>&1' _ "$state"
daily; wait_weekly || true
check 'after a failed save the next round reads weekly=unknown' grep -q 'weekly=unknown' <<< "$(summary)"

# A dry run reads the outcome and leaves it alone.
printf 'ran 9.0G 2026-01-01T00:00:00+0000\n' > "$state"
daily --dry-run
check 'a dry run reports the outcome' grep -q ' weekly=ran:9\.0G' <<< "$(summary)"
check 'a dry run does not rewrite the outcome' grep -q '^ran 9\.0G ' "$state"

printf '%s tests passed; %s failed\n' "$passed" "$failed"
test "$failed" -eq 0
