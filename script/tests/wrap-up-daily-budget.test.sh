#!/usr/bin/env bash
# Test fair per-repo budget allocation, wrap-up-fleet lsof snapshot batching, and batched squash-merge settlement.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
root=$(cd "$here/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

pass=0 fail=0
check() {
  local label=$1; shift
  if "$@"; then
    pass=$((pass + 1))
  else
    echo "FAIL: $label" >&2
    fail=$((fail + 1))
  fi
}

# --- Part 1: wrap-up-fleet.sh uses one lsof -nP -Fn snapshot instead of per-dir +D ---
mkdir -p "$tmp/fleet-ws/app-a/web/.next" "$tmp/fleet-ws/app-b/web/.next" "$tmp/fleet-ws/app-c/marketing/.next"
printf '#!/usr/bin/env bash\necho /sbin/launchd\n' > "$tmp/fake-ps"
cat > "$tmp/fake-lsof" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$LSOF_LOG"
# Simulate a process holding app-b/web/.next open.
echo "p1234"
echo "n$BUSY_CACHE/server.js"
EOF
chmod +x "$tmp/fake-ps" "$tmp/fake-lsof"
: > "$tmp/lsof.log"
LSOF_LOG="$tmp/lsof.log" BUSY_CACHE="$(cd "$tmp/fleet-ws/app-b/web/.next" && pwd -P)" \
  WRAP_UP_NEXT_PS="$tmp/fake-ps" WRAP_UP_NEXT_LSOF="$tmp/fake-lsof" \
  bash "$root/script/wrap-up-fleet.sh" --apply "$tmp/fleet-ws" > "$tmp/fleet.out" 2>&1
check 'wrap-up-fleet calls lsof exactly once across 3 caches' test "$(wc -l < "$tmp/lsof.log" | tr -d ' ')" -eq 1
check 'wrap-up-fleet uses -nP -Fn snapshot flags' grep -Fxq -- '-nP -Fn' "$tmp/lsof.log"
check 'wrap-up-fleet removes unused web/.next and marketing/.next' bash -c '[ ! -e "$1/app-a/web/.next" ] && [ ! -e "$1/app-c/marketing/.next" ]' _ "$tmp/fleet-ws"
check 'wrap-up-fleet keeps busy web/.next' test -d "$tmp/fleet-ws/app-b/web/.next"

# --- Part 2: fair per-repo budget in wrap-up.sh --daily ---
mkdir -p "$tmp/bin" "$tmp/state" "$tmp/logs" "$tmp/home" "$tmp/agent-state"
for name in repo-a repo-b repo-c; do
  mkdir -p "$tmp/$name/.agents"
  : > "$tmp/$name/.agents/head-checks.conf"
done

cat > "$tmp/bin/orca" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  'status --json') echo '{"ok":true,"result":{"runtime":{"state":"ready"}}}' ;;
  'repo list') printf '{"ok":true,"result":{"repos":[{"kind":"git","path":"%s/repo-a"},{"kind":"git","path":"%s/repo-b"},{"kind":"git","path":"%s/repo-c"}]}}\n' "$tmp" "$tmp" "$tmp" ;;
  *) echo '{"ok":true,"result":{}}' ;;
esac
EOF
chmod +x "$tmp/bin/orca"

# Child stand-in records its budget env vars and simulates repo-a hanging past its soft cap.
cat > "$tmp/child-probe.sh" <<'EOF'
#!/usr/bin/env bash
repo=''
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) repo=$2; shift 2 ;;
    *) shift ;;
  esac
done
printf '%s\ttotal=%s\tterm=%s\twt=%s\tcall=%s\n' \
  "$(basename "$repo")" "$WRAP_UP_TOTAL_TIMEOUT" "$WRAP_UP_TERMINAL_BUDGET" "$WRAP_UP_WORKTREE_BUDGET" "$WRAP_UP_CALL_TIMEOUT" >> "$PROBE_LOG"
if [ "$(basename "$repo")" = repo-a ]; then
  sleep 4
  exit 124
fi
exit 0
EOF
chmod +x "$tmp/child-probe.sh"

printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/noop.sh"
chmod +x "$tmp/noop.sh"
printf 'coordinator other-host\n' > "$tmp/agent-state/coordinator.conf"
: > "$tmp/probe.log"

HOME="$tmp/home" PATH="$tmp/bin:$PATH" PROBE_LOG="$tmp/probe.log" \
  WRAP_UP_STATE_DIR="$tmp/state" WRAP_UP_DAILY_LOG="$tmp/logs/daily.log" \
  WRAP_UP_ORCA_APP_BIN="$tmp/bin" WRAP_UP_EXTRA_BIN= \
  AGENT_STATE_DIR="$tmp/agent-state" BOARD_DONE_COORDINATOR_CONF="$tmp/agent-state/coordinator.conf" \
  WRAP_UP_SCHEDULED_LOAD_CMD='echo 0.1' WRAP_UP_SCHEDULED_CORES_CMD='echo 4' \
  WRAP_UP_SCHEDULED_WRAP_UP="$tmp/child-probe.sh" \
  WRAP_UP_WEEKLY_CLEAN="$tmp/noop.sh" WRAP_UP_NEXT_PRUNE="$tmp/noop.sh" WRAP_UP_GIT_CLEAR="$tmp/noop.sh" \
  WRAP_UP_SCHEDULED_ROUND_LIMIT=240 WRAP_UP_SCHEDULED_REPO_LIMIT=900 \
  WRAP_UP_SCHEDULED_KILL_GRACE=10 WRAP_UP_DAILY_REPO_RESERVE=30 WRAP_UP_DAILY_GIT_CLEAR_RESERVE=60 \
  WRAP_UP_DAILY_HOST_BUDGET=180 \
  bash "$root/script/wrap-up.sh" --daily --dry-run > "$tmp/daily.out" 2>&1 || true

check 'all 3 repos ran even when repo-a timed out' test "$(wc -l < "$tmp/probe.log" | tr -d ' ')" -eq 3
read_val() { awk -F'\t' -v r="$1" -v k="$2" '$1 == r { for (i = 2; i <= NF; i++) { split($i, a, "="); if (a[1] == k) print a[2] } }' "$tmp/probe.log"; }
a_total=$(read_val repo-a total); b_total=$(read_val repo-b total); c_total=$(read_val repo-c total)
a_term=$(read_val repo-a term); a_wt=$(read_val repo-a wt); a_call=$(read_val repo-a call)
# round=240, git_clear=60 -> avail=180; 3 repos -> fair_share = 180/3 - 10 = 50s (never greedy 170s).
check 'repo-a gets proportional fair share <= 60s (not greedy)' test "${a_total:-999}" -le 60
check 'repo-b is not starved (>= 30s floor)' test "${b_total:-0}" -ge 30
check 'repo-c is not starved (>= 30s floor)' test "${c_total:-0}" -ge 30
check 'repo-c leaves git_clear reserve intact' test "${c_total:-999}" -le 180
check 'repo-a terminal budget is scaled to <= total/3' test "${a_term:-999}" -le "$((a_total / 3))"
check 'repo-a worktree budget is scaled to <= total/2' test "${a_wt:-999}" -le "$((a_total / 2))"
check 'repo-a call timeout is scaled to <= total/3' test "${a_call:-999}" -le "$((a_total / 3))"

# --- Part 3: batched squash-merge settlement via gh pr list --state merged --limit 200 ---
mkdir -p "$tmp/squash-home" "$tmp/squash-state" "$tmp/squash-bin"
git init -q --bare -b main "$tmp/origin.git"
git init -q -b main "$tmp/repo"
gr() { git -C "$tmp/repo" -c user.name=Test -c user.email=test@example.invalid "$@"; }
gr commit -qm base --allow-empty
gr remote add origin "$tmp/origin.git"
gr push -q origin main

# Squash-merged worktree (remote branch deleted, HEAD not ancestor of origin/main).
gr worktree add -q -b feat-squash "$tmp/wt-squash" main
git -C "$tmp/wt-squash" -c user.name=Test -c user.email=test@example.invalid commit -qm 'squash commit' --allow-empty
squash_sha=$(git -C "$tmp/wt-squash" rev-parse HEAD)

# Dirty worktree whose HEAD matches a merged PR SHA (must be kept).
gr worktree add -q -b feat-dirty-merged "$tmp/wt-dirty-merged" main
git -C "$tmp/wt-dirty-merged" -c user.name=Test -c user.email=test@example.invalid commit -qm 'dirty merged' --allow-empty
echo wip > "$tmp/wt-dirty-merged/dirty.txt"
dirty_sha=$(git -C "$tmp/wt-dirty-merged" rev-parse HEAD)

# Clean worktree with unmerged commit not matching any merged PR (must be kept).
gr worktree add -q -b feat-unmerged "$tmp/wt-unmerged" main
git -C "$tmp/wt-unmerged" -c user.name=Test -c user.email=test@example.invalid commit -qm 'unmerged work' --allow-empty

# Clean worktree whose HEAD matches a merged PR SHA, but an OPEN PR exists on the same branch (must be kept).
gr worktree add -q -b feat-open "$tmp/wt-open" main
git -C "$tmp/wt-open" -c user.name=Test -c user.email=test@example.invalid commit -qm 'open reuses sha' --allow-empty
open_sha=$(git -C "$tmp/wt-open" rev-parse HEAD)

# Clean worktree whose HEAD matches a merged PR SHA, but a live terminal sits in it (must be kept).
gr worktree add -q -b feat-live "$tmp/wt-live" main
git -C "$tmp/wt-live" -c user.name=Test -c user.email=test@example.invalid commit -qm 'live merged' --allow-empty
live_sha=$(git -C "$tmp/wt-live" rev-parse HEAD)

# Backdate worktrees so WRAP_UP_RECENT_MIN=180 does not keep them as recently touched.
old_ts=202001010000
for wt in "$tmp/wt-squash" "$tmp/wt-dirty-merged" "$tmp/wt-unmerged" "$tmp/wt-open" "$tmp/wt-live"; do
  gd=$(git -C "$wt" rev-parse --absolute-git-dir)
  find "$wt" "$gd" -exec touch -t "$old_ts" {} +
  git -C "$wt" --no-optional-locks status --porcelain >/dev/null
  touch -t "$old_ts" "$gd/HEAD" "$gd/index"
done

jq -n --arg o "$open_sha" '[{headRefName:"feat-open",headRefOid:$o}]' > "$tmp/open-prs.json"
jq -n --arg s "$squash_sha" --arg d "$dirty_sha" --arg o "$open_sha" --arg l "$live_sha" \
  '[{headRefName:"feat-squash",headRefOid:$s},{headRefName:"feat-dirty-merged",headRefOid:$d},{headRefName:"feat-open",headRefOid:$o},{headRefName:"feat-live",headRefOid:$l}]' > "$tmp/merged-prs.json"

cat > "$tmp/squash-bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
case "$*" in
  'pr list --state all --limit 1000 --json headRefName,headRefOid,state') exit 1 ;;
  'pr list --state open --limit 1000 --json headRefName,headRefOid')
    [ -z "${FAIL_OPEN:-}" ] || exit 1
    cat "$OPEN_PRS_JSON" ;;
  'pr list --state merged --limit 200 --json headRefName,headRefOid')
    cat "$MERGED_PRS_JSON" ;;
  'repo view --json defaultBranchRef') echo '{"defaultBranchRef":{"name":"main"}}' ;;
  'api repos/{owner}/{repo}/pages') echo 'HTTP 404' >&2; exit 1 ;;
  'api --paginate repos/{owner}/{repo}/branches?protected=true&per_page=100') echo '[{"name":"main"}]' ;;
  *) exit 1 ;;
esac
EOF
cat > "$tmp/squash-bin/orca" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  'environment list') echo '{"ok":true,"result":{"environments":[]}}' ;;
  'orchestration run-list') echo '{"ok":true,"result":{"runs":[]}}' ;;
  'orchestration worker-list') echo '{"ok":true,"result":{"workers":[]}}' ;;
  'terminal list') printf '{"ok":true,"result":{"terminals":[{"handle":"t-live","cwd":"%s/wt-live"}]}}\n' "$tmp" ;;
  'terminal show') echo '{"ok":true,"result":{"terminal":{"handle":"t-live","connected":true,"writable":true,"liveness":"live"}}}' ;;
  'worktree list') echo '{"ok":true,"result":{"worktrees":[]}}' ;;
  *) echo '{"ok":true,"result":{}}' ;;
esac
EOF
chmod +x "$tmp/squash-bin/gh" "$tmp/squash-bin/orca"

: > "$tmp/gh.log"
HOME="$tmp/squash-home" PATH="$tmp/squash-bin:$PATH" \
  GH_LOG="$tmp/gh.log" OPEN_PRS_JSON="$tmp/open-prs.json" MERGED_PRS_JSON="$tmp/merged-prs.json" \
  ORCA_CLI_COMMAND="$tmp/squash-bin/orca" \
  WRAP_UP_STATE_DIR="$tmp/squash-state" WRAP_UP_SCRATCH_ROOT="$tmp/no-scratch" WRAP_UP_LOOSE_ROOT="$tmp/no-loose" \
  WRAP_UP_EXTRA_BIN= WRAP_UP_STRICT_KEEP=1 WRAP_UP_RECENT_MIN=180 WRAP_UP_LSOF_SNAPSHOT=1 \
  WORKER_PANE_CLOSE="$tmp/no-pane-close" \
  bash "$root/script/wrap-up.sh" --worktrees-only --apply --repo "$tmp/repo" > "$tmp/squash.out" 2>&1 || true

tmp_real=$(cd "$tmp" && pwd -P)
check 'batched merged PR lookup runs once per repo' test "$(grep -c '^pr list --state merged --limit 200 --json headRefName,headRefOid$' "$tmp/gh.log")" -eq 1
check 'clean squash-merged worktree is removed' test ! -d "$tmp/wt-squash"
check 'removal reason names merged PR commit' grep -Fq "Remove worktree $tmp_real/wt-squash (PR merged at this commit)" "$tmp/squash.out"
check 'dirty merged worktree is kept' test -f "$tmp/wt-dirty-merged/dirty.txt"
check 'dirty merged worktree reports uncommitted changes' grep -Fq "Kept worktree $tmp_real/wt-dirty-merged (uncommitted changes)" "$tmp/squash.out"
check 'unmerged worktree is kept' test -d "$tmp/wt-unmerged"
check 'open PR worktree sharing merged SHA is kept' test -d "$tmp/wt-open"
check 'live worker worktree sharing merged SHA is kept' test -d "$tmp/wt-live"
check 'main checkout is kept' test -d "$tmp/repo"

# --- Part 4: fail-closed when open PR list fails (cannot trust merged fallback alone) ---
gr worktree add -q -b feat-failclosed "$tmp/wt-failclosed" main
git -C "$tmp/wt-failclosed" -c user.name=Test -c user.email=test@example.invalid commit -qm 'failclosed' --allow-empty
fc_sha=$(git -C "$tmp/wt-failclosed" rev-parse HEAD)
gd=$(git -C "$tmp/wt-failclosed" rev-parse --absolute-git-dir)
find "$tmp/wt-failclosed" "$gd" -exec touch -t "$old_ts" {} +
git -C "$tmp/wt-failclosed" --no-optional-locks status --porcelain >/dev/null
touch -t "$old_ts" "$gd/HEAD" "$gd/index"
jq -n --arg f "$fc_sha" '[{headRefName:"feat-failclosed",headRefOid:$f}]' > "$tmp/merged-prs.json"
: > "$tmp/gh.log"

HOME="$tmp/squash-home" PATH="$tmp/squash-bin:$PATH" \
  GH_LOG="$tmp/gh.log" OPEN_PRS_JSON="$tmp/open-prs.json" MERGED_PRS_JSON="$tmp/merged-prs.json" FAIL_OPEN=1 \
  ORCA_CLI_COMMAND="$tmp/squash-bin/orca" \
  WRAP_UP_STATE_DIR="$tmp/squash-state" WRAP_UP_SCRATCH_ROOT="$tmp/no-scratch" WRAP_UP_LOOSE_ROOT="$tmp/no-loose" \
  WRAP_UP_EXTRA_BIN= WRAP_UP_STRICT_KEEP=1 WRAP_UP_RECENT_MIN=180 WRAP_UP_LSOF_SNAPSHOT=1 \
  WORKER_PANE_CLOSE="$tmp/no-pane-close" \
  bash "$root/script/wrap-up.sh" --worktrees-only --apply --repo "$tmp/repo" > "$tmp/failclosed.out" 2>&1 || true

check 'merged fallback is skipped when open PR list fails' test "$(grep -c '^pr list --state merged' "$tmp/gh.log")" -eq 0
check 'worktree is kept when open PR list is unreadable' test -d "$tmp/wt-failclosed"

echo "wrap-up-daily-budget: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
