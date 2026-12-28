#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# #3109: wrap-up.sh --daily state TTL pruning (default 14 days, WRAP_UP_STATE_TTL_DAYS) and idle muggle folder hide.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd -P)
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'chmod -R u+rwx "$tmp" 2>/dev/null || true; for _ in 1 2 3 4 5; do rm -rf "$tmp" 2>/dev/null && break; sleep 1; done' EXIT

passed=0
failed=0
check() {
  local label=$1; shift
  if "$@"; then
    echo "ok   $label"
    passed=$((passed + 1))
  else
    echo "FAIL $label" >&2
    failed=$((failed + 1))
  fi
}

hours_ago() {
  perl -MPOSIX -e 'print strftime("%Y%m%d%H%M.%S", localtime(time - $ARGV[0] * 3600))' "$1"
}

mkdir -p "$tmp/bin" "$tmp/home" "$tmp/agent-state" "$tmp/repo/.agents"
: > "$tmp/repo/.agents/head-checks.conf"
printf 'coordinator other-host\n' > "$tmp/agent-state/coordinator.conf"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/noop.sh"
chmod +x "$tmp/noop.sh"

cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'status --json')
    echo '{"ok":true,"result":{"runtime":{"state":"ready"}}}'
    ;;
  'repo list --json')
    cat "$FAKE_DIR/repos.json"
    ;;
  'terminal list --json')
    if [ -n "${FAKE_TERMINALS_FAIL:-}" ]; then exit 1; fi
    cat "$FAKE_DIR/terminals.json"
    ;;
  'repo hide '*)
    echo "$*" >> "$FAKE_DIR/hide.log"
    if [ -n "${FAKE_HIDE_FAIL:-}" ]; then exit 1; fi
    echo '{"ok":true,"result":{"hidden":true}}'
    ;;
  *)
    echo '{"ok":true,"result":{"workers":[],"worktrees":[],"page":{"hasMore":false}}}'
    ;;
esac
FAKE
cat > "$tmp/bin/lsof" <<'FAKE'
#!/usr/bin/env bash
if [ -n "${FAKE_LSOF_FAIL:-}" ]; then exit 1; fi
printf 'p1\nn/\n'
if [ -n "${FAKE_LSOF_OPEN:-}" ]; then
  while IFS= read -r p; do
    [ -z "$p" ] || printf 'p99\nn%s\n' "$p"
  done <<< "$FAKE_LSOF_OPEN"
fi
FAKE
for tool in brew bun; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/$tool"
done
chmod +x "$tmp/bin/"*

export FAKE_DIR="$tmp"
export PATH="$tmp/bin:$PATH"
export HOME="$tmp/home"
export WRAP_UP_ORCA_APP_BIN="$tmp/bin"
export WRAP_UP_EXTRA_BIN=''
export WRAP_UP_WORKSPACES_ROOT="$tmp/workspaces"
export AGENT_STATE_DIR="$tmp/agent-state"
export BOARD_DONE_COORDINATOR_CONF="$tmp/agent-state/coordinator.conf"
export WRAP_UP_SCHEDULED_LOAD_CMD='echo 0.1'
export WRAP_UP_SCHEDULED_CORES_CMD='echo 4'
export WRAP_UP_SCHEDULED_WRAP_UP="$tmp/noop.sh"
export WRAP_UP_WEEKLY_CLEAN="$tmp/noop.sh"
export WRAP_UP_NEXT_PRUNE="$tmp/noop.sh"
export WRAP_UP_GIT_CLEAR="$tmp/noop.sh"
export WRAP_UP_LOW_DISK_GB=0
export WRAP_UP_STATE_DIR="$tmp/state"
export WRAP_UP_DAILY_LOG="$tmp/logs/daily.log"

# --- Part 1: invalid WRAP_UP_STATE_TTL_DAYS exits non-zero before touching any directory ---
mkdir -p "$tmp/home/.claude/state/worker-budget"
echo old > "$tmp/home/.claude/state/worker-budget/must-stay.json"
touch -t "$(hours_ago 480)" "$tmp/home/.claude/state/worker-budget/must-stay.json"
untouched_state="$tmp/untouched-state"
untouched_log_dir="$tmp/untouched-logs"

for bad_ttl in '' '0' '00' '-5' 'abc' '1.5' '3651' '99999999999999999999'; do
  rc=0
  WRAP_UP_STATE_TTL_DAYS="$bad_ttl" \
    WRAP_UP_STATE_DIR="$untouched_state" \
    WRAP_UP_DAILY_LOG="$untouched_log_dir/daily.log" \
    bash "$root/script/wrap-up.sh" --daily > "$tmp/bad.out" 2>&1 || rc=$?
  check "invalid TTL '$bad_ttl' exits non-zero" test "$rc" -ne 0
  check "invalid TTL '$bad_ttl' does not create state dir" test ! -e "$untouched_state"
  check "invalid TTL '$bad_ttl' does not create log dir" test ! -e "$untouched_log_dir"
  check "invalid TTL '$bad_ttl' touches no state files" test -f "$tmp/home/.claude/state/worker-budget/must-stay.json"
done

rc=0
WRAP_UP_STATE_TTL_DAYS=0 WRAP_UP_STATE_DIR="$untouched_state" WRAP_UP_DAILY_LOG="$untouched_log_dir/daily.log" \
  bash "$root/script/wrap-up.sh" --daily --dry-run > "$tmp/bad-dry.out" 2>&1 || rc=$?
check 'invalid TTL under --dry-run also exits non-zero before touching dirs' bash -c '[ "$1" -ne 0 ] && [ ! -e "$2" ]' _ "$rc" "$untouched_state"
rm -f "$tmp/home/.claude/state/worker-budget/must-stay.json"

# --- Part 2: fixture for TTL boundary, protected files, symlinks, outside paths, and muggle folders ---
mkdir -p \
  "$tmp/home/.claude/state/worker-budget" \
  "$tmp/home/.claude/state/strikes" \
  "$tmp/home/.claude/state/briefs" \
  "$tmp/home/.claude/state/usage-gate" \
  "$tmp/workspaces/_ref/elon-briefs" \
  "$tmp/state/usage-gate" \
  "$tmp/state/post-push" \
  "$tmp/state/agent-state-untracked-20261201/nested" \
  "$tmp/state/self-regression-briefs" \
  "$tmp/state/startup-locks" \
  "$tmp/outside-dir" \
  "$tmp/muggle/walk-idle" \
  "$tmp/muggle/walk-busy-cwd" \
  "$tmp/home/.cache/agent-team/walks/slot-1" \
  "$tmp/home/.cache/agent-team/walks/slot-2" \
  "$tmp/home/.cache/agent-team/walks/archive" \
  "$tmp/muggle-scratch/ios-idle" \
  "$tmp/muggle-scratch/active-by-id" \
  "$tmp/muggle-web-idle" \
  "$tmp/muggle-delta-idle" \
  "$tmp/muggle-ios-idle" \
  "$tmp/muggle-web-hidden" \
  "$tmp/normal-folder" \
  "$tmp/muggle-scratch-git"

ts_expired=$(hours_ago $((14 * 24 + 2)))   # 14d + 2h: strictly past 14-day TTL
ts_twenty_days=$(hours_ago $((20 * 24)))   # 20d: well past 14-day TTL
ts_ancient=$(hours_ago $((30 * 24)))       # 30d: ancient
ts_fresh=$(hours_ago $((13 * 24 + 22)))    # 13d + 22h: strictly inside 14-day TTL

# Expired files in all 5 allowlisted directories.
expired_files=(
  "$tmp/home/.claude/state/worker-budget/old-worker.json"
  "$tmp/home/.claude/state/strikes/strikes-old.json"
  "$tmp/home/.claude/state/briefs/old-brief.md"
  "$tmp/workspaces/_ref/elon-briefs/old-elon-brief.md"
  "$tmp/state/fleet-watch.state.json.bak-20261119"
  "$tmp/state/fleet-health-state.json.bak-20261119"
  "$tmp/state/debug-dump-old.txt"
  "$tmp/state/post-push/old-dump.log"
  "$tmp/state/old-run.log.1"
  "$tmp/state/old-trace.dump"
  "$tmp/state/old-job.out"
  "$tmp/state/old-job.err"
)
for f in "${expired_files[@]}"; do
  echo expired > "$f"
  touch -t "$ts_expired" "$f"
done

# Fresh files in all 5 allowlisted directories (just inside the 14-day boundary).
fresh_files=(
  "$tmp/home/.claude/state/worker-budget/fresh-worker.json"
  "$tmp/home/.claude/state/strikes/strikes-fresh.json"
  "$tmp/home/.claude/state/briefs/fresh-brief.md"
  "$tmp/workspaces/_ref/elon-briefs/fresh-elon-brief.md"
  "$tmp/state/debug-dump-fresh.txt"
)
for f in "${fresh_files[@]}"; do
  echo fresh > "$f"
  touch -t "$ts_fresh" "$f"
done

# Protected active config, rescued agent-state backups, recovery logs, and unknown files (must NEVER be deleted).
protected_files=(
  "$tmp/home/.claude/state/fleet-watch-elon.json"
  "$tmp/home/.claude/state/fleet-load.sh"
  "$tmp/home/.claude/state/elon-owner-asks.md"
  "$tmp/home/.claude/state/usage-gate/state.json"
  "$tmp/state/fleet-watch-elon.json"
  "$tmp/state/fleet-watch-other.json"
  "$tmp/state/fleet-health-daily.json"
  "$tmp/state/fleet-health-state.json"
  "$tmp/state/support-bot-health-state.json"
  "$tmp/state/fleet-load.sh"
  "$tmp/state/elon-owner-asks.md"
  "$tmp/state/elon-wait.sh"
  "$tmp/state/elon-waiter.json"
  "$tmp/state/elon-open-work.md"
  "$tmp/state/answered-asks.txt"
  "$tmp/state/worktree-removals.log"
  "$tmp/state/usage-gate/pauses.json"
  "$tmp/state/host-telemetry.json"
  "$tmp/state/fleet-watch.state.json"
  "$tmp/state/self-regression-daily.md"
  "$tmp/state/self-regression-briefs/2026-12-01.md"
  "$tmp/state/startup-locks/lock.pid"
  "$tmp/state/wrap-up-gone-dispatches"
  "$tmp/state/weekly-cache-clean.last"
  "$tmp/state/agent-state-untracked-20261201/rescued.txt"
  "$tmp/state/agent-state-untracked-20261201/nested/old.log"
  "$tmp/state/agent-state-20261201.bundle"
  "$tmp/state/agent-state-20261201.patch"
  "$tmp/state/agent-state-sync.rounds"
  "$tmp/state/unknown-rescued-note.txt"
  "$tmp/state/custom-script.sh"
)
for f in "${protected_files[@]}"; do
  echo protected > "$f"
  touch -t "$ts_twenty_days" "$f"
done

# Files outside allowlisted directories and symlinks pointing to them (must NEVER be deleted).
echo outside > "$tmp/home/.claude/state/outside-active.json"
echo outside > "$tmp/workspaces/_ref/outside-ref.md"
echo target > "$tmp/outside-target.txt"
echo target > "$tmp/outside-dir/inside-outside.json"
touch -t "$ts_ancient" \
  "$tmp/home/.claude/state/outside-active.json" \
  "$tmp/workspaces/_ref/outside-ref.md" \
  "$tmp/outside-target.txt" \
  "$tmp/outside-dir/inside-outside.json"

ln -s "$tmp/outside-target.txt" "$tmp/home/.claude/state/briefs/link-file.md"
ln -s "$tmp/outside-dir" "$tmp/home/.claude/state/worker-budget/link-dir"
touch -h -t "$ts_ancient" "$tmp/home/.claude/state/briefs/link-file.md" "$tmp/home/.claude/state/worker-budget/link-dir" 2>/dev/null || true

# Orca repos fixture: 6 idle unhidden muggle folders (incl. walks/slot-1), 3 busy muggle folders (incl. walks/slot-2), 1 already hidden, 2 normal/archive folders, 2 git repos.
jq -n \
  --arg repo "$tmp/repo" \
  --arg walk_idle "$tmp/muggle/walk-idle" \
  --arg walk_busy "$tmp/muggle/walk-busy-cwd" \
  --arg slot_idle "$tmp/home/.cache/agent-team/walks/slot-1" \
  --arg slot_busy "$tmp/home/.cache/agent-team/walks/slot-2" \
  --arg walks_archive "$tmp/home/.cache/agent-team/walks/archive" \
  --arg scratch_idle "$tmp/muggle-scratch/ios-idle" \
  --arg scratch_busy "$tmp/muggle-scratch/active-by-id" \
  --arg web_idle "$tmp/muggle-web-idle" \
  --arg delta_idle "$tmp/muggle-delta-idle" \
  --arg ios_idle "$tmp/muggle-ios-idle" \
  --arg web_hidden "$tmp/muggle-web-hidden" \
  --arg normal "$tmp/normal-folder" \
  --arg muggle_git "$tmp/muggle-scratch-git" \
  '{
    ok: true,
    result: {
      repos: [
        {id: "g-main", kind: "git", path: $repo},
        {id: "g-muggle", kind: "git", path: $muggle_git},
        {id: "f-walk-idle", kind: "folder", path: $walk_idle},
        {id: "f-walk-busy", kind: "folder", path: $walk_busy},
        {id: "f-slot-idle", kind: "folder", path: $slot_idle},
        {id: "f-slot-busy", kind: "folder", path: $slot_busy},
        {id: "f-walks-archive", kind: "folder", path: $walks_archive},
        {id: "f-scratch-idle", kind: "folder", path: $scratch_idle},
        {id: "f-scratch-busy", kind: "folder", path: $scratch_busy},
        {id: "f-web-idle", kind: "folder", path: $web_idle},
        {id: "f-delta-idle", kind: "folder", path: $delta_idle},
        {id: "f-ios-idle", kind: "folder", path: $ios_idle},
        {id: "f-web-hidden", kind: "folder", path: $web_hidden, hiddenAt: 1798228163502},
        {id: "f-normal", kind: "folder", path: $normal}
      ]
    }
  }' > "$tmp/repos.json"

jq -n --arg walk_busy "$tmp/muggle/walk-busy-cwd" --arg slot_busy "$tmp/home/.cache/agent-team/walks/slot-2" '{
  ok: true,
  result: {
    terminals: [
      {handle: "term-folder-id", worktreeId: "folder:f-scratch-busy", ptyId: "folder:f-scratch-busy@@abc", worktreePath: "", verdict: "live"},
      {handle: "term-walk-cwd", worktreeId: "other", cwd: $walk_busy, verdict: "live"},
      {handle: "term-slot-cwd", worktreeId: "other", cwd: $slot_busy, verdict: "live"}
    ]
  }
}' > "$tmp/terminals.json"

# --- Part 3: --dry-run prints planned deletions and hides without mutating files or Orca repos ---
rm -f "$tmp/hide.log"
bash "$root/script/wrap-up.sh" --daily --dry-run > "$tmp/dry.out" 2>&1
check 'dry-run prints planned deletion for worker-budget' grep -Fq "[dry-run] Remove stale state file $tmp/home/.claude/state/worker-budget/old-worker.json" "$tmp/dry.out"
check 'dry-run prints planned deletion for elon-briefs' grep -Fq "[dry-run] Remove stale state file $tmp/workspaces/_ref/elon-briefs/old-elon-brief.md" "$tmp/dry.out"
check 'dry-run prints planned deletion for agent-team dump' grep -Fq "[dry-run] Remove stale state file $tmp/state/debug-dump-old.txt" "$tmp/dry.out"
check 'dry-run prints planned hide for idle muggle folder' grep -Fq "[dry-run] Hide muggle folder $tmp/muggle/walk-idle (orca repo hide --repo id:f-walk-idle --json)" "$tmp/dry.out"
check 'dry-run does not mention protected files for deletion' bash -c '! grep -Fq "Remove stale state file $1/state/host-telemetry.json" "$2"' _ "$tmp" "$tmp/dry.out"
check 'dry-run deletes zero expired files' bash -c 'for f in "$@"; do [ -f "$f" ] || exit 1; done' _ "${expired_files[@]}"
check 'dry-run calls orca repo hide zero times' test ! -e "$tmp/hide.log"

# --- Part 4: fail-closed when orca terminal list fails or is truncated ---
rm -f "$tmp/hide.log"
FAKE_TERMINALS_FAIL=1 bash "$root/script/wrap-up.sh" --daily --dry-run > "$tmp/term-fail.out" 2>&1
check 'failed terminal list skips muggle folder hide' grep -Fq 'Skip muggle folder hide: terminal inventory incomplete' "$tmp/term-fail.out"
check 'failed terminal list plans no muggle hide' bash -c '! grep -Fq "Hide muggle folder" "$1"' _ "$tmp/term-fail.out"

jq -n '{ok:true,result:{terminals:[],truncated:true}}' > "$tmp/terminals-trunc.json"
cp "$tmp/terminals.json" "$tmp/terminals-good.json"
cp "$tmp/terminals-trunc.json" "$tmp/terminals.json"
bash "$root/script/wrap-up.sh" --daily --dry-run > "$tmp/term-trunc.out" 2>&1
check 'truncated terminal list skips muggle folder hide' grep -Fq 'Skip muggle folder hide: terminal inventory incomplete' "$tmp/term-trunc.out"
cp "$tmp/terminals-good.json" "$tmp/terminals.json"

# --- Part 5: --apply prunes expired files, keeps fresh/protected/outside/symlinks, and hides only idle muggle folders ---
rm -f "$tmp/hide.log"
bash "$root/script/wrap-up.sh" --daily > "$tmp/apply.out" 2>&1

for f in "${expired_files[@]}"; do
  check "apply removes expired $(basename "$f")" test ! -e "$f"
done
for f in "${fresh_files[@]}"; do
  check "apply keeps fresh $(basename "$f")" test -f "$f"
done
for f in "${protected_files[@]}"; do
  check "apply preserves protected $(basename "$f")" test -f "$f"
done
check 'apply preserves file outside allowlist in .claude/state' test -f "$tmp/home/.claude/state/outside-active.json"
check 'apply preserves file outside allowlist in _ref' test -f "$tmp/workspaces/_ref/outside-ref.md"
check 'apply preserves file symlink in allowlist' test -L "$tmp/home/.claude/state/briefs/link-file.md"
check 'apply preserves target of file symlink' test -f "$tmp/outside-target.txt"
check 'apply preserves dir symlink in allowlist' test -L "$tmp/home/.claude/state/worker-budget/link-dir"
check 'apply preserves file inside symlinked dir target' test -f "$tmp/outside-dir/inside-outside.json"

for id in f-walk-idle f-slot-idle f-scratch-idle f-web-idle f-delta-idle f-ios-idle; do
  check "apply hides idle muggle folder $id" grep -Fxq "repo hide --repo id:$id --json" "$tmp/hide.log"
done
for id in f-walk-busy f-slot-busy f-walks-archive f-scratch-busy f-web-hidden f-normal g-main g-muggle; do
  check "apply does not hide $id" bash -c '! grep -Fq -- "id:$1" "$2"' _ "$id" "$tmp/hide.log"
done
check 'round log records state_ttl and muggle_hidden counts' grep -Eq 'round ok: .*state_ttl=12 .*muggle_hidden=6' "$tmp/logs/daily.log"

# --- Part 6: custom WRAP_UP_STATE_TTL_DAYS=3 boundary, upper bound 3650, symlinked allowlist root, and rm failure ---
echo old3 > "$tmp/home/.claude/state/worker-budget/five-days.json"
echo new3 > "$tmp/home/.claude/state/worker-budget/two-days.json"
touch -t "$(hours_ago $((5 * 24)))" "$tmp/home/.claude/state/worker-budget/five-days.json"
touch -t "$(hours_ago $((2 * 24)))" "$tmp/home/.claude/state/worker-budget/two-days.json"

rm -rf "$tmp/home/.claude/state/strikes"
mkdir -p "$tmp/outside-strikes"
echo keep > "$tmp/outside-strikes/ancient.json"
touch -t "$ts_ancient" "$tmp/outside-strikes/ancient.json"
ln -s "$tmp/outside-strikes" "$tmp/home/.claude/state/strikes"

WRAP_UP_STATE_TTL_DAYS=3 bash "$root/script/wrap-up.sh" --daily > "$tmp/ttl3.out" 2>&1
check 'TTL=3 removes 5-day-old file' test ! -e "$tmp/home/.claude/state/worker-budget/five-days.json"
check 'TTL=3 keeps 2-day-old file' test -f "$tmp/home/.claude/state/worker-budget/two-days.json"
check 'symlinked allowlist root is never traversed or deleted' bash -c '[ -L "$1/home/.claude/state/strikes" ] && [ -f "$1/outside-strikes/ancient.json" ]' _ "$tmp"

WRAP_UP_STATE_TTL_DAYS=3650 bash "$root/script/wrap-up.sh" --daily --dry-run > "$tmp/ttl3650.out" 2>&1
check 'TTL=3650 upper bound is accepted' grep -Eq 'round ok:' "$tmp/logs/daily.log"

if [ "$(id -u)" -ne 0 ]; then
  mkdir -p "$tmp/state/ro-dir"
  echo stale > "$tmp/state/ro-dir/unremovable.log"
  touch -t "$ts_twenty_days" "$tmp/state/ro-dir/unremovable.log"
  chmod 555 "$tmp/state/ro-dir"
  ro_rc=0
  bash "$root/script/wrap-up.sh" --daily > "$tmp/ro.out" 2>&1 || ro_rc=$?
  chmod 755 "$tmp/state/ro-dir"
  check 'failed rm leaves file in place' test -f "$tmp/state/ro-dir/unremovable.log"
  check 'failed rm exits non-zero' test "$ro_rc" -ne 0
  check 'failed rm is not logged as removed' bash -c '! grep -Fq "Remove stale state file $1/state/ro-dir/unremovable.log" "$2"' _ "$tmp" "$tmp/logs/daily-detail.log"
  check 'failed rm logs explicit failure' grep -Fq "Failed to remove stale state file $tmp/state/ro-dir/unremovable.log" "$tmp/logs/daily-detail.log"
fi

# --- Part 7: #3152 muggle walk-slot transcript TTL (default 3 days) under ~/.claude/projects/ ---
home_slug=$(printf '%s' "${HOME%/}" | sed -E 's/[^A-Za-z0-9-]/-/g')
proj_root="$HOME/.claude/projects"
ts_four_days=$(hours_ago $((4 * 24 + 2)))
ts_two_days=$(hours_ago $((2 * 24)))

muggle_walk1="$proj_root/${home_slug}-muggle-walk-1"
muggle_walk2="$proj_root/${home_slug}-muggle-walk-2"
muggle_slot1="$proj_root/${home_slug}--cache-agent-team-walks-slot-1"
muggle_legacy="$proj_root/${home_slug}--claude-state-muggle-scratch-web-abc"
muggle_tmp="$proj_root/-private-tmp-muggle-walk-2c7412dc"
builder_wt="$proj_root/${home_slug}-orca-workspaces-dotfiles-fix-df-3152"
builder_tricky="$proj_root/${home_slug}-orca-workspaces-dotfiles-muggle-walk-1"
builder_proj="$proj_root/${home_slug}-projects-muggle-web-app"

mkdir -p \
  "$muggle_walk1/old-session/subagents" \
  "$muggle_walk1/active-sub/subagents" \
  "$muggle_walk1/memory" \
  "$muggle_walk2" \
  "$muggle_slot1" \
  "$muggle_legacy" \
  "$muggle_tmp" \
  "$builder_wt" \
  "$builder_tricky" \
  "$builder_proj"

echo old1 > "$muggle_walk1/old-session.jsonl"
echo sub1 > "$muggle_walk1/old-session/subagents/agent-1.jsonl"
echo fresh1 > "$muggle_walk1/fresh-session.jsonl"
echo open1 > "$muggle_walk1/open-session.jsonl"
echo old-parent > "$muggle_walk1/active-sub.jsonl"
echo fresh-child > "$muggle_walk1/active-sub/subagents/agent-2.jsonl"
echo mem > "$muggle_walk1/memory/MEMORY.md"
echo old2 > "$muggle_walk2/walk2.jsonl"
echo slot1 > "$muggle_slot1/slot1.jsonl"
echo leg > "$muggle_legacy/legacy.jsonl"
echo tmps > "$muggle_tmp/tmpwalk.jsonl"
echo build1 > "$builder_wt/builder.jsonl"
echo build2 > "$builder_tricky/builder-branch.jsonl"
echo build3 > "$builder_proj/builder-proj.jsonl"
echo ext-target > "$tmp/transcript-outside.jsonl"
ln -s "$tmp/transcript-outside.jsonl" "$muggle_walk1/link-session.jsonl"

for f in \
  "$muggle_walk1/old-session.jsonl" \
  "$muggle_walk1/old-session/subagents/agent-1.jsonl" \
  "$muggle_walk1/old-session/subagents" \
  "$muggle_walk1/old-session" \
  "$muggle_walk1/open-session.jsonl" \
  "$muggle_walk1/active-sub.jsonl" \
  "$muggle_walk1/memory/MEMORY.md" \
  "$muggle_walk2/walk2.jsonl" \
  "$muggle_slot1/slot1.jsonl" \
  "$muggle_legacy/legacy.jsonl" \
  "$muggle_tmp/tmpwalk.jsonl" \
  "$builder_wt/builder.jsonl" \
  "$builder_tricky/builder-branch.jsonl" \
  "$builder_proj/builder-proj.jsonl" \
  "$tmp/transcript-outside.jsonl"; do
  touch -t "$ts_four_days" "$f"
done
touch -h -t "$ts_four_days" "$muggle_walk1/link-session.jsonl" 2>/dev/null || true
touch -t "$ts_two_days" "$muggle_walk1/fresh-session.jsonl" "$muggle_walk1/active-sub/subagents/agent-2.jsonl"

# Dry run lists expired muggle transcripts without deleting anything.
FAKE_LSOF_OPEN="$muggle_walk1/open-session.jsonl" bash "$root/script/wrap-up.sh" --daily --dry-run > "$tmp/muggle-tx-dry.out" 2>&1
check 'muggle transcript dry-run keeps 4-day walk-1 transcript' test -f "$muggle_walk1/old-session.jsonl"
check 'muggle transcript dry-run reports walk-1 candidate' grep -Fq "scratch: would remove $muggle_walk1/old-session.jsonl" "$tmp/muggle-tx-dry.out"
check 'muggle transcript dry-run does not mention builder transcript' bash -c '! grep -Fq "builder.jsonl" "$1"' _ "$tmp/muggle-tx-dry.out"

# Failing lsof fails closed and keeps expired muggle transcripts.
FAKE_LSOF_FAIL=1 bash "$root/script/wrap-up.sh" --daily > "$tmp/muggle-tx-nolsof.out" 2>&1
check 'failing lsof keeps 4-day muggle transcript (fail closed)' test -f "$muggle_walk1/old-session.jsonl"

# Apply prunes 4-day muggle walk-slot transcripts while keeping fresh, open, memory, symlink, and builder transcripts.
FAKE_LSOF_OPEN="$muggle_walk1/open-session.jsonl" bash "$root/script/wrap-up.sh" --daily > "$tmp/muggle-tx-apply.out" 2>&1
check '4-day muggle walk-1 transcript pruned' test ! -e "$muggle_walk1/old-session.jsonl"
check '4-day muggle walk-1 companion session dir pruned' test ! -e "$muggle_walk1/old-session"
check '4-day muggle walk-2 transcript pruned' test ! -e "$muggle_walk2/walk2.jsonl"
check '4-day cache walks slot-1 transcript pruned' test ! -e "$muggle_slot1/slot1.jsonl"
check '4-day legacy muggle-scratch transcript pruned' test ! -e "$muggle_legacy/legacy.jsonl"
check '4-day private-tmp muggle walk transcript pruned' test ! -e "$muggle_tmp/tmpwalk.jsonl"
check '2-day muggle walk-1 transcript kept' test -f "$muggle_walk1/fresh-session.jsonl"
check '4-day open muggle walk-1 transcript kept' test -f "$muggle_walk1/open-session.jsonl"
check '4-day muggle transcript with recent subagent file kept' test -f "$muggle_walk1/active-sub.jsonl"
check 'muggle walk-1 memory folder kept' test -f "$muggle_walk1/memory/MEMORY.md"
check 'muggle walk-1 symlink skipped and target kept' test -L "$muggle_walk1/link-session.jsonl" -a -f "$tmp/transcript-outside.jsonl"
check '4-day builder worktree transcript kept' test -f "$builder_wt/builder.jsonl"
check '4-day builder branch named muggle-walk-1 transcript kept' test -f "$builder_tricky/builder-branch.jsonl"
check '4-day builder project named muggle-web-app transcript kept' test -f "$builder_proj/builder-proj.jsonl"

# Symlinked ~/.claude/projects root is refused.
mkdir -p "$tmp/real-projects/${home_slug}-muggle-walk-1"
echo old > "$tmp/real-projects/${home_slug}-muggle-walk-1/sym.jsonl"
touch -t "$ts_four_days" "$tmp/real-projects/${home_slug}-muggle-walk-1/sym.jsonl"
rm -rf "$proj_root"
ln -s "$tmp/real-projects" "$proj_root"
bash "$root/script/wrap-up.sh" --daily > "$tmp/muggle-tx-sym.out" 2>&1
check 'symlinked claude projects root refused' test -f "$tmp/real-projects/${home_slug}-muggle-walk-1/sym.jsonl"

echo "wrap-up-state-ttl: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
