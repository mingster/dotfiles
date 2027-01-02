#!/usr/bin/env bash
# #3133, #3288: unit tests for wrap-up.sh --daily pruning of ~/.cache/agent-team/ (>7 days default)
# and the 7-day fallback prune of ~/.node-modules-store/retired/, including negative paths.
set -euo pipefail
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
root=$(cd "$(dirname "$0")/../.." && pwd -P)
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'chmod 755 "$tmp/home/.cache/agent-team/profiles/unreadable-subdir/locked" 2>/dev/null || true; chmod -R u+rwx "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/home/Library/Logs" "$tmp/state" "$tmp/one/.agents"
: > "$tmp/one/.agents/head-checks.conf"
cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'status --json') printf '{"ok":true,"result":{"runtime":{"state":"%s"}}}\n' "${FAKE_ORCA_STATE:-starting}" ;;
  'repo list --json') printf '{"ok":true,"result":{"repos":[{"path":"%s/one","kind":"git"}]}}\n' "$FAKE_DIR" ;;
  *) echo '{"ok":true,"result":{}}' ;;
esac
FAKE
cat > "$tmp/bin/lsof" <<'FAKE'
#!/usr/bin/env bash
printf 'p1\nn/\n'
if [ -n "${FAKE_LSOF_OPEN:-}" ]; then
  while IFS= read -r p; do
    [ -z "$p" ] || printf 'p99\nn%s\n' "$p"
  done <<< "$FAKE_LSOF_OPEN"
fi
FAKE
for tool in brew bun; do printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/$tool"; done
chmod +x "$tmp/bin/"*

unset AGENT_SCRATCH_ROOT NODE_MODULES_STORE NODE_MODULES_STORE_RETIRED_MINUTES WRAP_UP_DAILY_SCRATCH_DAYS WRAP_UP_DAILY_RETIRED_DAYS WRAP_UP_LSOF WRAP_UP_GEMINI_CLI_DIR WRAP_UP_GEMINI_TTL_DAYS
export FAKE_DIR="$tmp" PATH="$tmp/bin:$PATH" HOME="$tmp/home" ORCA_CLI_COMMAND="$tmp/bin/orca" ORCA_TERMINAL_HANDLE=t-own
export WRAP_UP_STATE_DIR="$tmp/state" WRAP_UP_DAILY_LOG="$tmp/round.log" WRAP_UP_EXTRA_BIN='' WRAP_UP_ORCA_APP_BIN="$tmp/no-app"
export WRAP_UP_WORKSPACES_ROOT="$tmp/workspaces" AGENT_STATE_DIR="$tmp/agent-state" WRAP_UP_LOW_DISK_GB=0
export WRAP_UP_SCHEDULED_LOAD_CMD='echo 0.1' WRAP_UP_SCHEDULED_CORES_CMD='echo 4'

passed=0
failed=0
check() {
  if "${@:2}"; then
    passed=$((passed + 1))
  else
    printf 'FAIL %s\n' "$1"
    failed=$((failed + 1))
    cat "$tmp/output" "$tmp/round.log" "$tmp/round-detail.log" 2>/dev/null || true
  fi
}
daily() {
  rm -f "$tmp/state/"*
  : > "$tmp/round.log"
  : > "$tmp/round-detail.log"
  bash "$root/script/wrap-up.sh" --daily "$@" > "$tmp/output" 2>&1 || true
}
ago_days() {
  local at stamp flag=()
  at=$(($(date +%s) - $1 * 86400))
  stamp=$(date -r "$at" +%Y%m%d%H%M.%S 2>/dev/null || date -d "@$at" +%Y%m%d%H%M.%S)
  [ ! -L "$2" ] || flag=(-h)
  touch "${flag[@]+"${flag[@]}"}" -t "$stamp" "$2"
}

scratch="$HOME/.cache/agent-team"
store="$HOME/.node-modules-store"

fixture() {
  chmod 755 "$scratch/profiles/unreadable-subdir/locked" 2>/dev/null || true
  chmod -R u+w "$scratch" "$store" 2>/dev/null || true
  chmod 755 "$scratch/profiles/unreadable-subdir/locked" 2>/dev/null || true
rm -rf "$scratch" "$store" "$HOME/keep-outside.txt" "$HOME/.claude" "$tmp/outside-target.txt"
  mkdir -p \
    "$scratch/briefs" \
    "$scratch/profiles/old-chrome" \
    "$scratch/profiles/new-chrome" \
    "$scratch/profiles/active-lock-dir" \
    "$scratch/profiles/live-singleton" \
    "$scratch/profiles/dead-singleton" \
    "$scratch/profiles/empty-lock-dir" \
    "$scratch/profiles/old-dir-recent-file" \
    "$scratch/profiles/unreadable-subdir/locked" \
    "$scratch/profiles/devtools-port-dir" \
    "$scratch/profiles/in-use-dir" \
    "$scratch/screenshots" \
    "$scratch/qa/old-qa" \
    "$scratch/qa/pkg-lock-harness" \
    "$scratch/tmp" \
    "$scratch/walks/slot-1/.claude" \
    "$scratch/walks/slot-1/2026-12-01-old-walk" \
    "$scratch/walks/slot-1/2026-12-27-recent-walk" \
    "$scratch/walks/slot-2/.claude" \
    "$scratch/walks/archive/2026-12-01-archived-old" \
    "$scratch/walks/archive/2026-12-27-archived-recent" \
    "$scratch/walks/archive/2026-12-01-open-walk" \
    "$HOME/.claude/state/screenshots/repo/1" \
    "$HOME/.claude/state/screenshots/repo/recent" \
    "$HOME/.claude/state/screenshots/repo/locked" \
    "$HOME/.claude/state/screenshots/repo/in-use" \
    "$store/retired/old-retired/node_modules/pkg" \
    "$store/retired/old-retired/node_modules/lockfile" \
    "$store/retired/recent-retired"

  echo old-brief > "$scratch/briefs/old.md"
  echo new-brief > "$scratch/briefs/new.md"
  echo old-shot > "$scratch/screenshots/old.png"
  echo old-qa > "$scratch/qa/old-qa/report.txt"
  echo '{}' > "$scratch/qa/pkg-lock-harness/bun.lock"
  echo '# yarn lockfile v1' > "$scratch/qa/pkg-lock-harness/yarn.lock"
  echo '{}' > "$scratch/qa/pkg-lock-harness/composer.lock"
  echo 'version = 3' > "$scratch/qa/pkg-lock-harness/Cargo.lock"
  echo recent-hidden > "$scratch/profiles/unreadable-subdir/locked/recent.txt"
  printf '%s\n/devtools/browser/abc\n' "$$" > "$scratch/profiles/devtools-port-dir/DevToolsActivePort"
  echo old-tmp > "$scratch/tmp/old.txt"
  echo old-top > "$scratch/old-top.txt"
  echo '{"hooks":{}}' > "$scratch/walks/slot-1/.claude/settings.json"
  echo '{"hooks":{}}' > "$scratch/walks/slot-2/.claude/settings.json"
  echo old-slot-walk > "$scratch/walks/slot-1/2026-12-01-old-walk/report.md"
  echo recent-slot-walk > "$scratch/walks/slot-1/2026-12-27-recent-walk/report.md"
  echo old-archived > "$scratch/walks/archive/2026-12-01-archived-old/report.md"
  echo recent-archived > "$scratch/walks/archive/2026-12-27-archived-recent/report.md"
  echo open-archived > "$scratch/walks/archive/2026-12-01-open-walk/report.md"
  echo bin > "$scratch/approval-keychain"
  echo sha > "$scratch/approval-keychain.sha256"
  echo outside > "$HOME/keep-outside.txt"
  echo shot > "$HOME/.claude/state/screenshots/repo/1/phone.png"
  echo recent-shot > "$HOME/.claude/state/screenshots/repo/recent/phone.png"
  echo locked-shot > "$HOME/.claude/state/screenshots/repo/locked/phone.png"
  echo "$$" > "$HOME/.claude/state/screenshots/repo/locked/run.lock"
  echo open-shot > "$HOME/.claude/state/screenshots/repo/in-use/phone.png"
  echo target > "$tmp/outside-target.txt"
  ln -s "$tmp/outside-target.txt" "$scratch/tmp/old-link"
  ln -s "$tmp/outside-target.txt" "$HOME/.claude/state/screenshots/repo/old-link.png"

  echo old-profile > "$scratch/profiles/old-chrome/data"
  echo new-profile > "$scratch/profiles/new-chrome/data"
  echo "$$" > "$scratch/profiles/active-lock-dir/run.lock"
  ln -s "testhost-$$" "$scratch/profiles/live-singleton/SingletonLock"
  ln -s "testhost-999999" "$scratch/profiles/dead-singleton/SingletonLock"
  : > "$scratch/profiles/empty-lock-dir/flock.lock"
  echo recent-inner > "$scratch/profiles/old-dir-recent-file/inner.txt"
  echo in-use > "$scratch/profiles/in-use-dir/data"
  echo "$$" > "$scratch/tmp/live.lock"
  echo 999999 > "$scratch/tmp/dead.lock"

  echo retired-old > "$store/retired/old-retired/node_modules/pkg/f"
  echo '{}' > "$store/retired/old-retired/node_modules/pkg/bun.lock"
  echo 'module.exports = {}' > "$store/retired/old-retired/node_modules/lockfile/index.js"
  chmod -R a-w "$store/retired/old-retired/node_modules"
  echo retired-new > "$store/retired/recent-retired/f"

  # Set old timestamps (15 days ago for scratch, 8 days ago for old-retired, 5 days ago for recent-retired)
  ago_days 15 "$scratch/briefs/old.md"
  ago_days 15 "$scratch/screenshots/old.png"
  ago_days 15 "$scratch/qa/old-qa/report.txt"
  ago_days 15 "$scratch/qa/old-qa"
  ago_days 15 "$scratch/qa/pkg-lock-harness/bun.lock"
  ago_days 15 "$scratch/qa/pkg-lock-harness/yarn.lock"
  ago_days 15 "$scratch/qa/pkg-lock-harness/composer.lock"
  ago_days 15 "$scratch/qa/pkg-lock-harness/Cargo.lock"
  ago_days 15 "$scratch/qa/pkg-lock-harness"
  ago_days 15 "$scratch/profiles/devtools-port-dir/DevToolsActivePort"
  ago_days 15 "$scratch/profiles/devtools-port-dir"
  ago_days 15 "$scratch/profiles/unreadable-subdir/locked"
  ago_days 15 "$scratch/profiles/unreadable-subdir"
  chmod 000 "$scratch/profiles/unreadable-subdir/locked"
  ago_days 15 "$scratch/tmp/old.txt"
  ago_days 15 "$scratch/old-top.txt"
  ago_days 20 "$scratch/walks/slot-1/.claude/settings.json"
  ago_days 20 "$scratch/walks/slot-1/.claude"
  ago_days 20 "$scratch/walks/slot-2/.claude/settings.json"
  ago_days 20 "$scratch/walks/slot-2/.claude"
  ago_days 15 "$scratch/walks/slot-1/2026-12-01-old-walk/report.md"
  ago_days 15 "$scratch/walks/slot-1/2026-12-01-old-walk"
  ago_days 2 "$scratch/walks/slot-1/2026-12-27-recent-walk/report.md"
  ago_days 2 "$scratch/walks/slot-1/2026-12-27-recent-walk"
  ago_days 15 "$scratch/walks/archive/2026-12-01-archived-old/report.md"
  ago_days 15 "$scratch/walks/archive/2026-12-01-archived-old"
  ago_days 2 "$scratch/walks/archive/2026-12-27-archived-recent/report.md"
  ago_days 2 "$scratch/walks/archive/2026-12-27-archived-recent"
  ago_days 15 "$scratch/walks/archive/2026-12-01-open-walk/report.md"
  ago_days 15 "$scratch/walks/archive/2026-12-01-open-walk"
  ago_days 20 "$scratch/walks/slot-2"
  ago_days 20 "$scratch/walks/slot-1"
  ago_days 20 "$scratch/walks/archive"
  ago_days 20 "$scratch/walks"
  ago_days 15 "$scratch/approval-keychain"
  ago_days 15 "$scratch/approval-keychain.sha256"
  ago_days 15 "$HOME/keep-outside.txt"
  ago_days 15 "$HOME/.claude/state/screenshots/repo/1/phone.png"
  ago_days 15 "$HOME/.claude/state/screenshots/repo/1"
  ago_days 5 "$HOME/.claude/state/screenshots/repo/recent/phone.png"
  ago_days 5 "$HOME/.claude/state/screenshots/repo/recent"
  ago_days 15 "$HOME/.claude/state/screenshots/repo/locked/phone.png"
  ago_days 15 "$HOME/.claude/state/screenshots/repo/locked/run.lock"
  ago_days 15 "$HOME/.claude/state/screenshots/repo/locked"
  ago_days 15 "$HOME/.claude/state/screenshots/repo/in-use/phone.png"
  ago_days 15 "$HOME/.claude/state/screenshots/repo/in-use"
  ago_days 15 "$HOME/.claude/state/screenshots/repo/old-link.png"
  ago_days 15 "$tmp/outside-target.txt"
  ago_days 15 "$scratch/profiles/old-chrome/data"
  ago_days 15 "$scratch/profiles/old-chrome"
  ago_days 15 "$scratch/profiles/active-lock-dir/run.lock"
  ago_days 15 "$scratch/profiles/active-lock-dir"
  ago_days 15 "$scratch/profiles/live-singleton/SingletonLock"
  ago_days 15 "$scratch/profiles/live-singleton"
  ago_days 15 "$scratch/profiles/dead-singleton/SingletonLock"
  ago_days 15 "$scratch/profiles/dead-singleton"
  ago_days 15 "$scratch/profiles/empty-lock-dir/flock.lock"
  ago_days 15 "$scratch/profiles/empty-lock-dir"
  ago_days 15 "$scratch/profiles/old-dir-recent-file"
  ago_days 15 "$scratch/profiles/in-use-dir/data"
  ago_days 15 "$scratch/profiles/in-use-dir"
  ago_days 15 "$scratch/tmp/live.lock"
  ago_days 15 "$scratch/tmp/dead.lock"

  ago_days 5 "$scratch/briefs/new.md"
  ago_days 5 "$scratch/profiles/new-chrome/data"
  ago_days 5 "$scratch/profiles/new-chrome"
  ago_days 2 "$scratch/profiles/old-dir-recent-file/inner.txt"

  chmod -R u+w "$store/retired/old-retired/node_modules"
  ago_days 8 "$store/retired/old-retired/node_modules/pkg/f"
  ago_days 8 "$store/retired/old-retired/node_modules/pkg/bun.lock"
  ago_days 8 "$store/retired/old-retired/node_modules/pkg"
  ago_days 8 "$store/retired/old-retired/node_modules/lockfile/index.js"
  ago_days 8 "$store/retired/old-retired/node_modules/lockfile"
  ago_days 8 "$store/retired/old-retired/node_modules"
  ago_days 8 "$store/retired/old-retired"
  chmod -R a-w "$store/retired/old-retired/node_modules"
  ago_days 5 "$store/retired/recent-retired/f"
  ago_days 5 "$store/retired/recent-retired"
}

# 1. Dry run prunes nothing and logs candidates.
fixture
NODE_MODULES_STORE_RETIRED_MINUTES=20000 FAKE_LSOF_OPEN="$scratch/profiles/in-use-dir/data" daily --dry-run
check 'dry-run keeps old brief' test -f "$scratch/briefs/old.md"
check 'dry-run keeps old retired entry' test -d "$store/retired/old-retired"
check 'dry-run keeps old legacy screenshot' test -f "$HOME/.claude/state/screenshots/repo/1/phone.png"
check 'dry-run lists old brief as would remove' grep -Fq "scratch: would remove $scratch/briefs/old.md" "$tmp/output"
check 'dry-run lists old retired entry as would remove' grep -Fq "scratch: would remove $store/retired/old-retired" "$tmp/output"
check 'dry-run lists old legacy screenshot as would remove' grep -Fq "scratch: would remove $HOME/.claude/state/screenshots/repo/1" "$tmp/output"

# 2. Apply prunes stale scratch (>7d default), stale legacy screenshots (>7d default), and stale retired (>7d), while skipping protected/recent/locked/open items.
fixture
NODE_MODULES_STORE_RETIRED_MINUTES=20000 FAKE_LSOF_OPEN="$scratch/profiles/in-use-dir/data"$'\n'"$HOME/.claude/state/screenshots/repo/in-use/phone.png"$'\n'"$scratch/walks/archive/2026-12-01-open-walk/report.md" daily
check 'old brief pruned' test ! -e "$scratch/briefs/old.md"
check 'old screenshot pruned' test ! -e "$scratch/screenshots/old.png"
check 'old qa dir pruned' test ! -e "$scratch/qa/old-qa"
check 'stale harness with package lockfiles pruned' test ! -e "$scratch/qa/pkg-lock-harness"
check 'stale profile with DevToolsActivePort pruned' test ! -e "$scratch/profiles/devtools-port-dir"
check 'old tmp file pruned' test ! -e "$scratch/tmp/old.txt"
check 'old top-level scratch file pruned' test ! -e "$scratch/old-top.txt"
check 'old chrome profile pruned' test ! -e "$scratch/profiles/old-chrome"
check 'dead SingletonLock profile pruned' test ! -e "$scratch/profiles/dead-singleton"
check 'dead pid lock file pruned' test ! -e "$scratch/tmp/dead.lock"
check 'retired entry older than 7 days pruned' test ! -e "$store/retired/old-retired"
check 'canonical container dirs kept' test -d "$scratch/briefs" -a -d "$scratch/profiles" -a -d "$scratch/screenshots" -a -d "$scratch/qa" -a -d "$scratch/tmp" -a -d "$scratch/walks" -a -d "$scratch/walks/archive" -a -d "$scratch/walks/slot-1" -a -d "$scratch/walks/slot-2"
check 'walks slot-1 .claude/ survives daily prune' test -f "$scratch/walks/slot-1/.claude/settings.json"
check 'walks slot-2 .claude/ survives daily prune' test -f "$scratch/walks/slot-2/.claude/settings.json"
check 'walks slot-1 expired walk pruned' test ! -e "$scratch/walks/slot-1/2026-12-01-old-walk"
check 'walks slot-1 recent walk kept' test -f "$scratch/walks/slot-1/2026-12-27-recent-walk/report.md"
check 'walks archive expired walk pruned' test ! -e "$scratch/walks/archive/2026-12-01-archived-old"
check 'walks archive recent walk kept' test -f "$scratch/walks/archive/2026-12-27-archived-recent/report.md"
check 'walks archive open walk kept' test -f "$scratch/walks/archive/2026-12-01-open-walk/report.md"

check 'recent brief (<7d) kept' test -f "$scratch/briefs/new.md"
check 'recent profile (<7d) kept' test -d "$scratch/profiles/new-chrome"
check 'old dir with recent inner file kept' test -d "$scratch/profiles/old-dir-recent-file"
check 'old dir with unreadable subdir kept (fails closed)' test -d "$scratch/profiles/unreadable-subdir"
check 'active pid lock dir kept' test -d "$scratch/profiles/active-lock-dir"
check 'live SingletonLock profile kept' test -d "$scratch/profiles/live-singleton"
check 'empty/flock lock dir kept' test -d "$scratch/profiles/empty-lock-dir"
check 'live pid lock file kept' test -f "$scratch/tmp/live.lock"
check 'lsof open dir kept' test -d "$scratch/profiles/in-use-dir"
check 'symlink skipped and target kept' test -L "$scratch/tmp/old-link" -a -f "$tmp/outside-target.txt"
check 'approval-keychain helper kept' test -f "$scratch/approval-keychain" -a -f "$scratch/approval-keychain.sha256"
check 'retired entry younger than 7 days kept (with nm_store_prune window raised)' test -d "$store/retired/recent-retired"
check 'file outside central root kept' test -f "$HOME/keep-outside.txt"
check 'legacy screenshot older than 7 days pruned' test ! -e "$HOME/.claude/state/screenshots/repo/1"
check 'recent legacy screenshot (<7d) kept' test -f "$HOME/.claude/state/screenshots/repo/recent/phone.png"
check 'active-lock legacy screenshot kept' test -f "$HOME/.claude/state/screenshots/repo/locked/phone.png"
check 'open legacy screenshot kept' test -f "$HOME/.claude/state/screenshots/repo/in-use/phone.png"
check 'symlink inside legacy screenshots skipped and target kept' test -L "$HOME/.claude/state/screenshots/repo/old-link.png" -a -f "$tmp/outside-target.txt"

# 3. Symlinked scratch root and symlinked legacy screenshot root are refused.
rm -rf "$tmp/real-scratch" "$tmp/real-legacy-shots"
mkdir -p "$tmp/real-scratch/tmp" "$tmp/real-legacy-shots/repo/1"
echo old > "$tmp/real-scratch/tmp/old.txt"
echo old > "$tmp/real-legacy-shots/repo/1/phone.png"
ago_days 20 "$tmp/real-scratch/tmp/old.txt"
ago_days 20 "$tmp/real-legacy-shots/repo/1/phone.png"
ago_days 20 "$tmp/real-legacy-shots/repo/1"
chmod 755 "$scratch/profiles/unreadable-subdir/locked" 2>/dev/null || true
rm -rf "$scratch" "$HOME/.claude/state/screenshots"
ln -s "$tmp/real-scratch" "$scratch"
ln -s "$tmp/real-legacy-shots" "$HOME/.claude/state/screenshots"
daily
check 'symlinked scratch root refused' test -f "$tmp/real-scratch/tmp/old.txt"
check 'symlinked legacy screenshots root refused' test -f "$tmp/real-legacy-shots/repo/1/phone.png"
check 'detail log explains symlink refusal' grep -Fq "is a link" "$tmp/round-detail.log"

# 4. SQLite .db / -wal / -shm files are kept or removed as one set (#3589).
rm -rf "$scratch" "$HOME/.claude/state/screenshots" "$HOME/.gemini"
conv_dir="$HOME/.gemini/antigravity-cli/conversations"
mkdir -p "$conv_dir"
make_sqlite_set() {
  local name=$1 db_days=$2 wal_days=$3 shm_days=$4
  echo db > "$conv_dir/$name.db"
  echo wal > "$conv_dir/$name.db-wal"
  echo shm > "$conv_dir/$name.db-shm"
  ago_days "$db_days" "$conv_dir/$name.db"
  ago_days "$wal_days" "$conv_dir/$name.db-wal"
  ago_days "$shm_days" "$conv_dir/$name.db-shm"
}
make_sqlite_set recent-db 2 15 15
make_sqlite_set recent-wal 15 2 15
make_sqlite_set recent-shm 15 15 2
make_sqlite_set open-db 15 15 15
make_sqlite_set open-wal 15 15 15
make_sqlite_set open-shm 15 15 15
make_sqlite_set stale-all 15 15 15

FAKE_LSOF_OPEN="$conv_dir/open-db.db"$'\n'"$conv_dir/open-wal.db-wal"$'\n'"$conv_dir/open-shm.db-shm" daily

for name in recent-db recent-wal recent-shm open-db open-wal open-shm; do
  check "sqlite $name keeps .db" test -f "$conv_dir/$name.db"
  check "sqlite $name keeps -wal" test -f "$conv_dir/$name.db-wal"
  check "sqlite $name keeps -shm" test -f "$conv_dir/$name.db-shm"
done
check 'sqlite stale-all removes .db' test ! -e "$conv_dir/stale-all.db"
check 'sqlite stale-all removes -wal' test ! -e "$conv_dir/stale-all.db-wal"
check 'sqlite stale-all removes -shm' test ! -e "$conv_dir/stale-all.db-shm"

echo "wrap-up scratch: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
