#!/usr/bin/env bash
# #3154: unit tests for script/muggle-walk-close.sh (archive walk folder, delete shared-screenshots/, negative paths).
set -euo pipefail
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"

root=$(cd "$(dirname "$0")/../.." && pwd -P)
script="$root/script/muggle-walk-close.sh"
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'chmod -R u+rwx "$tmp" 2>/dev/null || true; rm -rf "$tmp"' EXIT

export HOME="$tmp/home"
unset AGENT_SCRATCH_ROOT
walks="$HOME/.cache/agent-team/walks"
mkdir -p "$walks/slot-1/.claude" "$walks/slot-2/.claude" "$walks/archive"
echo '{"hooks":{}}' >"$walks/slot-1/.claude/settings.json"
echo '{"hooks":{}}' >"$walks/slot-2/.claude/settings.json"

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

# 1. Dry-run reports planned shared-screenshots removal and archive without mutating disk.
mkdir -p "$walks/slot-2/2026-12-28-audit-1/screenshots" "$walks/slot-2/2026-12-28-audit-1/shared-screenshots"
echo brief >"$walks/slot-2/2026-12-28-audit-1/brief.md"
echo report >"$walks/slot-2/2026-12-28-audit-1/report.md"
echo raw >"$walks/slot-2/2026-12-28-audit-1/screenshots/01-admin-live.png"
echo copy >"$walks/slot-2/2026-12-28-audit-1/shared-screenshots/01-admin-shared.png"

dry_out=$(bash "$script" --dry-run slot-2 2026-12-28-audit-1 2>&1)
check 'dry-run plans shared-screenshots removal' grep -Fq "would remove $walks/slot-2/2026-12-28-audit-1/shared-screenshots" <<<"$dry_out"
check 'dry-run plans walk archive' grep -Fq "would archive $walks/slot-2/2026-12-28-audit-1 -> $walks/archive/2026-12-28-audit-1" <<<"$dry_out"
check 'dry-run leaves walk folder in slot' test -d "$walks/slot-2/2026-12-28-audit-1"
check 'dry-run leaves shared-screenshots in place' test -f "$walks/slot-2/2026-12-28-audit-1/shared-screenshots/01-admin-shared.png"

# 2. Apply by short slot name deletes shared-screenshots/, archives walk folder, and keeps .claude/.
bash "$script" slot-2 2026-12-28-audit-1 >"$tmp/close2.out" 2>&1
check 'slot-2 walk folder moved out of slot' test ! -e "$walks/slot-2/2026-12-28-audit-1"
check 'slot-2 walk archived under walks/archive' test -d "$walks/archive/2026-12-28-audit-1"
check 'archived walk keeps brief.md and report.md' bash -c '[ -f "$1/brief.md" ] && [ -f "$1/report.md" ]' _ "$walks/archive/2026-12-28-audit-1"
check 'archived walk keeps raw screenshots' test -f "$walks/archive/2026-12-28-audit-1/screenshots/01-admin-live.png"
check 'shared-screenshots copies deleted' test ! -e "$walks/archive/2026-12-28-audit-1/shared-screenshots"
check 'slot-2 .claude/ survives close' test -f "$walks/slot-2/.claude/settings.json"

# 3. Apply by explicit slot path without shared-screenshots/ and with archive collision suffix.
mkdir -p "$walks/slot-1/2026-12-28-audit-1/screenshots"
echo report2 >"$walks/slot-1/2026-12-28-audit-1/report.md"
bash "$script" "$walks/slot-1" 2026-12-28-audit-1 >"$tmp/close1.out" 2>&1
check 'slot-1 walk moved out of slot' test ! -e "$walks/slot-1/2026-12-28-audit-1"
check 'first archived walk untouched on collision' grep -Fxq 'report' "$walks/archive/2026-12-28-audit-1/report.md"
check 'colliding second archived walk gets suffixed dir' bash -c '
  found=0
  for d in "$1"/2026-12-28-audit-1-*; do
    if [ -f "$d/report.md" ] && grep -Fxq "report2" "$d/report.md"; then found=1; fi
  done
  [ "$found" -eq 1 ]
' _ "$walks/archive"
check 'slot-1 .claude/ survives close' test -f "$walks/slot-1/.claude/settings.json"

# 4. Negative paths: bad args, missing walk, traversal, symlinks.
rc=0; bash "$script" slot-1 missing-walk >/dev/null 2>&1 || rc=$?
check 'missing walk folder fails non-zero' test "$rc" -ne 0

rc=0; bash "$script" slot-1 '../escape' >/dev/null 2>&1 || rc=$?
check 'traversal walk-id refused' test "$rc" -ne 0

rc=0; bash "$script" slot-1 .claude >/dev/null 2>&1 || rc=$?
check '.claude walk-id refused' test "$rc" -ne 0

rc=0; bash "$script" archive 2026-12-28-audit-1 >/dev/null 2>&1 || rc=$?
check 'archive as slot name refused' test "$rc" -ne 0

mkdir -p "$tmp/outside-shots" "$walks/slot-1/2026-12-28-sym"
echo keep >"$tmp/outside-shots/keep.png"
ln -s "$tmp/outside-shots" "$walks/slot-1/2026-12-28-sym/shared-screenshots"
rc=0; bash "$script" slot-1 2026-12-28-sym >/dev/null 2>&1 || rc=$?
check 'symlinked shared-screenshots refused' test "$rc" -ne 0
check 'symlinked shared-screenshots target untouched' test -f "$tmp/outside-shots/keep.png"
rm -rf "$walks/slot-1/2026-12-28-sym"

mkdir -p "$tmp/outside-walk"
ln -s "$tmp/outside-walk" "$walks/slot-1/2026-12-28-walklink"
rc=0; bash "$script" slot-1 2026-12-28-walklink >/dev/null 2>&1 || rc=$?
check 'symlinked walk folder refused' test "$rc" -ne 0
rm -f "$walks/slot-1/2026-12-28-walklink"

# 5. #3154 Fix round item 2: non-slot folders are refused with zero files deleted or moved.
mkdir -p "$tmp/work/repoA/shared-screenshots"
echo 'keep-x' >"$tmp/work/repoA/shared-screenshots/x.png"
rc=0; out=$(bash "$script" "$tmp/work" repoA 2>&1) || rc=$?
check 'arbitrary folder outside walks/ refused' test "$rc" -ne 0
check 'arbitrary folder refusal explains not a walk slot' grep -Fq 'not a walk slot' <<<"$out"
check 'arbitrary folder shared-screenshots/x.png stays in place' test -f "$tmp/work/repoA/shared-screenshots/x.png"
check 'arbitrary folder repoA not moved into archive' test ! -e "$walks/archive/repoA"

mkdir -p "$walks/notes/walk-notes/shared-screenshots"
echo 'keep-n' >"$walks/notes/walk-notes/shared-screenshots/n.png"
rc=0; out=$(bash "$script" "$walks/notes" walk-notes 2>&1) || rc=$?
check 'walks/notes non-slot folder refused' test "$rc" -ne 0
check 'walks/notes shared-screenshots/n.png stays in place' test -f "$walks/notes/walk-notes/shared-screenshots/n.png"
check 'walks/notes walk-notes not moved into archive' test ! -e "$walks/archive/walk-notes"

mkdir -p "$tmp/elsewhere/walks/slot-1/walk-else/shared-screenshots"
echo 'keep-e' >"$tmp/elsewhere/walks/slot-1/walk-else/shared-screenshots/e.png"
rc=0; out=$(bash "$script" "$tmp/elsewhere/walks/slot-1" walk-else 2>&1) || rc=$?
check 'slot-1 under wrong walks root refused' test "$rc" -ne 0
check 'elsewhere slot-1 shared-screenshots/e.png stays in place' test -f "$tmp/elsewhere/walks/slot-1/walk-else/shared-screenshots/e.png"
check 'elsewhere walks/archive not created' test ! -e "$tmp/elsewhere/walks/archive"
check 'real walks/archive does not receive walk-else' test ! -e "$walks/archive/walk-else"

# 6. #3183 R23: bad screenshot filename or incomplete Finding block refuses close with zero disk mutation.
mkdir -p "$walks/slot-1/2026-12-29-badshot/screenshots" "$walks/slot-1/2026-12-29-badshot/shared-screenshots"
echo bad >"$walks/slot-1/2026-12-29-badshot/screenshots/01-live.png"
echo keep >"$walks/slot-1/2026-12-29-badshot/shared-screenshots/01-admin-shared.png"
rc=0; out=$(bash "$script" slot-1 2026-12-29-badshot 2>&1) || rc=$?
check 'bad screenshot filename refused by muggle-walk-close' test "$rc" -ne 0
check 'bad screenshot filename keeps shared-screenshots intact' test -f "$walks/slot-1/2026-12-29-badshot/shared-screenshots/01-admin-shared.png"
check 'bad screenshot filename not archived' test ! -e "$walks/archive/2026-12-29-badshot"

echo "muggle-walk-close: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
