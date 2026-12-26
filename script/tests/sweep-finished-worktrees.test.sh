#!/usr/bin/env bash
# Finished worktree sweep (#2220): one fixture worktree per rule R1 to R13 of #2215, each removable in every respect but
# the one its name tests, run through the public wrap-up CLI with fake gh and orca. The fake orca rm runs a real
# git worktree remove, so a removal is checked on disk.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
root=$(cd "$here/../.." && pwd -P)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
pids=()
cleanup() { local p; for p in ${pids[@]+"${pids[@]}"}; do kill "$p" 2>/dev/null || true; done; rm -rf "$tmp"; }
trap cleanup EXIT
export HOME="$tmp/home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 WRAP_UP_RECENT_MIN=0
export WRAP_UP_SCRATCH_ROOT="$tmp/no-scratch" WRAP_UP_LOOSE_ROOT="$tmp/no-loose" WRAP_UP_CLONE_ROOT="$tmp/no-clones"
export WRAP_UP_ORCA_APP_BIN="$tmp/no-app" WRAP_UP_STATE_DIR="$tmp/state" FAKE_DIR="$tmp/fake"
mkdir -p "$tmp/bin" "$HOME" "$FAKE_DIR" "$tmp/wt"
cat > "$tmp/bin/gh" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'repo view --json defaultBranchRef') echo '{"defaultBranchRef":{"name":"main"}}'; exit 0 ;;
  'pr list --state all --head '*|'pr list --state all --search '*) f="$FAKE_DIR/pr-$6.json" ;;
  *) echo '[]'; exit 0 ;;
esac
[ -f "$f" ] || { echo '[]'; exit 0; }
# Armed for one run: the worktree changes after the sweep checked it was clean, before it is removed.
[ "$6" != r6late ] || [ ! -e "$FAKE_DIR/late-armed" ] || echo late > "$FAKE_WT/r6late/late.txt"
if [ "$(cat "$f")" = fail ]; then echo 'gh: API rate limit exceeded' >&2; exit 1; fi
cat "$f"
FAKE
cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'worktree list --json') cat "$FAKE_DIR/wts.json" ;;
  'terminal list --json')
    if [ -n "${FAKE_TERMS_TRUNCATED:-}" ]; then echo '{"ok":true,"result":{"terminals":[],"truncated":true}}'; else cat "$FAKE_DIR/terms.json"; fi ;;
  'orchestration worker-list'*) [ -z "${FAKE_WORKERS_FAIL:-}" ] || exit 1; cat "$FAKE_DIR/workers.json" ;;
  'orchestration worker-show'*) cat "$FAKE_DIR/show.json" ;;
  'terminal close '*) echo "${@: -1}" >> "$FAKE_DIR/close.log"; [ "${@: -1}" != t-lead-closefail ] ;;
  'terminal show '*)
    live=false; [ "$4" != t-lead-closefail ] || live=true
    printf '{"ok":true,"result":{"terminal":{"handle":"%s","connected":%s,"writable":%s}}}\n' "$4" "$live" "$live" ;;
  'worktree rm --worktree id:'*)
    echo "$*" >> "$FAKE_DIR/rm.log"
    p=$(jq -r --arg id "${4#id:}" '.result.worktrees[] | select(.id == $id) | .path' "$FAKE_DIR/wts.json")
    git -C "$FAKE_REPO" worktree remove -f -f "$p" 2>> "$FAKE_DIR/rm.err" ;;
  *) echo '{"ok":true,"result":{"workers":[],"terminals":[],"runs":[],"environments":[],"page":{"hasMore":false}}}' ;;
esac
FAKE
chmod +x "$tmp/bin/gh" "$tmp/bin/orca"
export PATH="$tmp/bin:$PATH" ORCA_CLI_COMMAND="$tmp/bin/orca" ORCA_TERMINAL_HANDLE=t-own
fail() { echo "FAIL sweep-finished-worktrees: $1"; cat "$FAKE_DIR/rm.err" 2>/dev/null; tail -40 "$tmp/out" "$tmp/err" 2>/dev/null; exit 1; }
has() { grep -Fxq -- "$1" "$tmp/out" || fail "missing line: $1"; }

repo="$tmp/repo"; export FAKE_REPO="$repo" FAKE_WT="$tmp/wt"
git init -q --bare "$tmp/origin"
git init -q -b main "$repo"
git -C "$repo" config user.email test@example.invalid
git -C "$repo" config user.name Test
printf 'node_modules\n.next/\n*.log\n' > "$repo/.gitignore"
git -C "$repo" add .gitignore; git -C "$repo" commit -qm initial
git -C "$repo" remote add origin "$tmp/origin"
git -C "$repo" push -q -u origin main
# A worktree on branch <name> with one pushed commit. Locked, so wrap-up's earlier worktree pass leaves it to the sweep.
mk() {
  git -C "$repo" worktree add -qb "$1" "$tmp/wt/$1"
  echo "$1" > "$tmp/wt/$1/$1.txt"; git -C "$tmp/wt/$1" add "$1.txt"; git -C "$tmp/wt/$1" commit -qm "$1"
  git -C "$tmp/wt/$1" push -q origin "$1"
  git -C "$repo" worktree lock "$tmp/wt/$1"
}
pr() { # <name> <number> <state>
  printf '[{"number":%s,"headRefName":"%s","headRefOid":"%s","state":"%s"}]\n' "$2" "$1" "$(git -C "$tmp/wt/$1" rev-parse HEAD)" "$3" > "$FAKE_DIR/pr-$1.json"
}
stamp() { perl -MPOSIX -e 'print strftime("%Y%m%d%H%M", localtime(time - $ARGV[0] * 86400))' "$1"; }
# Files <file days> old, then HEAD, the index and the reflog <git days> old. Files older than the index, so nothing is
# racily clean and a later git status leaves the index alone.
age() { # <name> <file days> <git days>
  local w="$tmp/wt/$1" gd
  find "$w" -exec touch -h -t "$(stamp "$2")" {} +; git -C "$w" status --porcelain > /dev/null
  gd=$(git -C "$w" rev-parse --absolute-git-dir); touch -h -t "$(stamp "$3")" "$gd/HEAD" "$gd/index" "$gd/logs/HEAD"
}
ms() { perl -e 'printf "%d", (time - $ARGV[0] * 86400) * 1000' "$1"; }

for n in r1 r2 r3 r4 r5git r5file r6 r6idle r6late r6unknown r7 r8 r9 r10dispatch r10agent r11 r11shell r12 r12state r13link r13clone r4other r6nohandle r10own r10cwd lead-idle lead-closefail s1settled s2sleep; do mk "$n"; done
# R1 detached: HEAD on a pushed commit with no branch; its PR is found by head sha.
git -C "$repo" worktree add -q --detach "$tmp/wt/r1detached" r1
git -C "$repo" worktree lock "$tmp/wt/r1detached"
detached_sha=$(git -C "$tmp/wt/r1detached" rev-parse HEAD)
printf '[{"number":100,"headRefName":"r1","headRefOid":"%s","state":"MERGED"}]\n' "$detached_sha" > "$FAKE_DIR/pr-$detached_sha.json"
# r5git, r5file and r6 have no PR: only without a PR or dispatch does the 72 hour idle rule still decide (#2296).
for n in r1 r6idle r6late r6unknown r7 r8 r9 r10dispatch r10agent r11 r11shell r13link r13clone r6nohandle r10own r10cwd lead-idle lead-closefail s1settled s2sleep; do pr "$n" 101 MERGED; done
pr r2 102 CLOSED
# R3: an open PR wins over an older merged one for the same branch.
printf '[{"number":90,"headRefName":"r3","headRefOid":"old","state":"MERGED"},{"number":103,"headRefName":"r3","headRefOid":"%s","state":"OPEN"}]\n' \
  "$(git -C "$tmp/wt/r3" rev-parse HEAD)" > "$FAKE_DIR/pr-r3.json"
# Only PRs for another branch and head: none of them is this worktree's.
printf '[{"number":95,"headRefName":"other","headRefOid":"deadbeef","state":"MERGED"}]\n' > "$FAKE_DIR/pr-r4other.json"
echo fail > "$FAKE_DIR/pr-r12.json"
# A state that is neither open, merged nor closed proves nothing.
printf '[{"number":112,"headRefName":"r12state","state":"UNKNOWN"}]\n' > "$FAKE_DIR/pr-r12state.json"
echo changed >> "$tmp/wt/r7/r7.txt"
echo new > "$tmp/wt/r8/untracked.txt"
echo unpushed > "$tmp/wt/r9/more.txt"; git -C "$tmp/wt/r9" add more.txt; git -C "$tmp/wt/r9" commit -qm more
# R13: a legacy link to a store entry, and a copy on write clone stamped with its key. The store sits outside every worktree.
store="$HOME/.node-modules-store/proj/key1/node_modules"
mkdir -p "$store/pkg"; echo 'module.exports = 1' > "$store/pkg/index.js"; echo '{}' > "$store/pkg/package.json"
ln -s "$store" "$tmp/wt/r13link/node_modules"
mkdir -p "$tmp/wt/r13clone/node_modules/pkg"; echo key1 > "$tmp/wt/r13clone/node_modules/.node-modules-store-key"
store_sum() { find "$HOME/.node-modules-store" -type f | sort | while IFS= read -r f; do shasum "$f"; done | shasum; }
store_before=$(store_sum)
for n in r1 r2 r3 r4 r6 r6idle r6late r6unknown r7 r8 r9 r10dispatch r10agent r11 r11shell r12 r12state r13link r13clone r1detached r4other r6nohandle r10own r10cwd lead-idle lead-closefail s1settled s2sleep; do age "$n" 5 4; done
age r5git 5 2
age r5file 5 4; echo build > "$tmp/wt/r5file/out.log"; touch -t "$(stamp 2)" "$tmp/wt/r5file/out.log"
# Fresh build output under .next and node_modules does not count as activity.
mkdir -p "$tmp/wt/r1/.next/cache" "$tmp/wt/r13clone/node_modules/pkg"; echo x > "$tmp/wt/r1/.next/cache/a"; echo x > "$tmp/wt/r13clone/node_modules/pkg/b.js"
# R11: a process with its cwd inside. r11shell also has an idle terminal, so the check happens again after the close.
(cd "$tmp/wt/r11" && exec sleep 300) & pids+=($!)
(cd "$tmp/wt/r11shell" && exec sleep 300) & pids+=($!)

ghost="$tmp/wt/ghost"
all=(r1 r1detached r2 r3 r4 r5git r5file r6 r6idle r6late r6unknown r7 r8 r9 r10dispatch r10agent r11 r11shell r12 r12state r13link r13clone r4other r6nohandle r10own r10cwd lead-idle lead-closefail s1settled s2sleep)
{
  printf '{"ok":true,"result":{"worktrees":[{"id":"w-main","path":"%s","isMainWorktree":true},{"id":"w-ghost","path":"%s"}' "$repo" "$ghost"
  for n in "${all[@]}"; do printf ',{"id":"w-%s","path":"%s"}' "$n" "$tmp/wt/$n"; done
  printf ']}}\n'
} > "$FAKE_DIR/wts.json"
cat > "$FAKE_DIR/terms.json" <<EOF
{"ok":true,"result":{"terminals":[
  {"handle":"t-main","worktreePath":"$repo","lastOutputAt":$(ms 0)},
  {"handle":"t-r6","worktreePath":"$tmp/wt/r6","lastOutputAt":$(ms 1)},
  {"handle":"t-r6idle","worktreePath":"$tmp/wt/r6idle","cwd":"$tmp/wt/r6idle/sub","lastOutputAt":$(ms 4)},
  {"handle":"t-r6unknown","worktreePath":"$tmp/wt/r6unknown"},
  {"handle":"t-r10agent","worktreePath":"$tmp/wt/r10agent","lastOutputAt":$(ms 4),"agentIdentity":{"agent":"claude"}},
  {"handle":"t-r11shell","worktreePath":"$tmp/wt/r11shell","lastOutputAt":$(ms 4)},
  {"handle":"","worktreePath":"$tmp/wt/r6nohandle","lastOutputAt":$(ms 4)},
  {"handle":"t-own","worktreePath":"$tmp/wt/r10own","lastOutputAt":$(ms 4)},
  {"handle":"t-disp","worktreePath":"$tmp/wt/r10cwd","lastOutputAt":$(ms 4)},
  {"handle":"t-lead-idle","worktreePath":"$tmp/wt/lead-idle","lastOutputAt":$(ms 4)},
  {"handle":"t-lead-closefail","worktreePath":"$tmp/wt/lead-closefail","lastOutputAt":$(ms 4)}
]}}
EOF
printf '{"ok":true,"result":{"workers":[{"dispatchId":"d-1","state":"running","workspace":"repo::%s"},{"dispatchId":"d-2","state":"running","terminal":"t-disp"}],"page":{"hasMore":false}}}\n' "$tmp/wt/r10dispatch" > "$FAKE_DIR/workers.json"
# S1: a worker still marked in_progress whose liveness is settled has ended; S2: a sleeping one has not (it may await an ask reply).
jq --arg a "repo::$tmp/wt/s1settled" --arg b "repo::$tmp/wt/s2sleep" '.result.workers += [{dispatchId:"d-s1",state:"in_progress",liveness:"settled",workspace:$a},{dispatchId:"d-s2",state:"in_progress",liveness:"sleep",workspace:$b}]' "$FAKE_DIR/workers.json" > "$FAKE_DIR/workers.new" && mv "$FAKE_DIR/workers.new" "$FAKE_DIR/workers.json"
printf '{"ok":true,"result":{"state":"running","workspace":"repo::%s"}}\n' "$tmp/wt/r10dispatch" > "$FAKE_DIR/show.json"
: > "$FAKE_DIR/rm.log"; : > "$FAKE_DIR/close.log"
run() { bash "$root/script/wrap-up.sh" "$@" --worktrees-only --repo "$repo" > "$tmp/out" 2> "$tmp/err" || true; }
nothing_gone() {
  [ ! -s "$FAKE_DIR/rm.log" ] || fail "$1 removed: $(cat "$FAKE_DIR/rm.log")"
  for n in "${all[@]}"; do [ -d "$tmp/wt/$n" ] || fail "$1 deleted $n"; done
}
kept() { has "Kept finished worktree $tmp/wt/$1 ($2)"; }

# R14: the dry run names every worktree with its reason and changes nothing.
run --dry-run
nothing_gone 'a dry run'
[ ! -s "$FAKE_DIR/close.log" ] || fail "a dry run closed a terminal: $(cat "$FAKE_DIR/close.log")"
[ ! -e "$WRAP_UP_STATE_DIR/worktree-removals.log" ] || fail 'a dry run wrote the removal log'
has "Remove finished worktree $tmp/wt/r1 (PR 101 MERGED)"
has "Remove finished worktree $tmp/wt/r1detached (PR 100 MERGED)"
has "Remove finished worktree $tmp/wt/r2 (PR 102 CLOSED)"
has "Remove finished worktree $tmp/wt/r6idle (PR 101 MERGED; closes 1 idle terminals first)"
has "Remove finished worktree $tmp/wt/r11shell (PR 101 MERGED; closes 1 idle terminals first)"
has "Remove finished worktree $tmp/wt/r6late (PR 101 MERGED)"
has "Remove finished worktree $tmp/wt/r13link (PR 101 MERGED)"
has "Remove finished worktree $tmp/wt/r13clone (PR 101 MERGED)"
has "Remove finished worktree $tmp/wt/s1settled (PR 101 MERGED, dispatch settled)"
kept s2sleep 'unsettled dispatch'
# A lead worktree's shell outlives wrap-up's own close step; the sweep closes it.
has "Remove finished worktree $tmp/wt/lead-idle (PR 101 MERGED; closes 1 idle terminals first)"
has "Remove finished worktree $tmp/wt/lead-closefail (PR 101 MERGED; closes 1 idle terminals first)"
kept r3 'open PR'
kept r4 'no PR'
kept r4other 'no PR'
kept r6nohandle 'terminal with no handle'
kept r10own 'coordinator or own terminal'
kept r10cwd 'unsettled dispatch'
kept r5git 'idle under 72 hours (git)'
kept r5file 'idle under 72 hours (files)'
kept r6 'terminal output within 72 hours'
kept r6unknown 'terminal output age unknown'
kept r7 'uncommitted or untracked files'
kept r8 'uncommitted or untracked files'
kept r9 'commits not on the remote'
kept r10dispatch 'unsettled dispatch'
kept r10agent 'agent process'
kept r11 'held open by a running process'
kept r12 'PR lookup unavailable'
kept r12state 'PR lookup unavailable'
has "Kept finished worktree $ghost (missing)"
! grep -Fq "finished worktree $repo " "$tmp/out" || fail 'the main checkout was considered for removal'
grep -q '^finished worktrees: .*remove=11' "$tmp/out" || fail 'the per reason count line is missing or wrong'
echo 'ok R14 a dry run lists each worktree with its reason or remove, and changes nothing'

# An inventory this run could not read in full proves nothing: every worktree stays.
FAKE_TERMS_TRUNCATED=1 run --apply
nothing_gone 'a truncated terminal list'
grep -Fq 'Finished worktree sweep skipped: Orca terminal or dispatch inventory incomplete; all kept' "$tmp/out" || fail 'the truncated list was not reported'
FAKE_WORKERS_FAIL=1 run --apply
nothing_gone 'a failed dispatch list'
grep -Fq 'Finished worktree sweep skipped: Orca terminal or dispatch inventory incomplete; all kept' "$tmp/out" || fail 'the failed dispatch list was not reported'
echo 'ok a truncated terminal list or a failed dispatch list keeps every worktree'

# No removal without its log line: a log that cannot be written keeps the worktree.
mkdir -p "$WRAP_UP_STATE_DIR/worktree-removals.log"
run --apply
rmdir "$WRAP_UP_STATE_DIR/worktree-removals.log"
[ ! -s "$FAKE_DIR/rm.log" ] || fail "a removal ran without its log line: $(cat "$FAKE_DIR/rm.log")"
for n in "${all[@]}"; do [ -d "$tmp/wt/$n" ] || fail "a log write failure deleted $n"; done
kept r1 'removal log write failed'
echo 'ok a removal log that cannot be written keeps the worktree'

# R1, R2, R6, R11, R13: apply removes exactly the finished ones, closing their idle terminals first.
: > "$FAKE_DIR/close.log"
: > "$FAKE_DIR/late-armed"
r1_sha=$(git -C "$repo" rev-parse r1)
run --apply
sort "$FAKE_DIR/rm.log" > "$tmp/rm-got"
printf 'worktree rm --worktree id:w-%s --force\n' lead-idle r1 r1detached r13clone r13link r2 r6idle s1settled | sort > "$tmp/rm-want"
diff "$tmp/rm-want" "$tmp/rm-got" > /dev/null || fail "removed set differs: $(diff "$tmp/rm-want" "$tmp/rm-got")"
for n in r1 r1detached r2 r6idle r13link r13clone lead-idle s1settled; do
  [ ! -e "$tmp/wt/$n" ] || fail "$n is still on disk"; has "Removed finished worktree $tmp/wt/$n"
done
for n in r3 r4 r5git r5file r6 r6late r6unknown r7 r8 r9 r10dispatch r10agent r11 r11shell r12 r12state r4other r6nohandle r10own r10cwd lead-closefail s2sleep; do [ -d "$tmp/wt/$n" ] || fail "$n was deleted"; done
grep -Fxq t-r6idle "$FAKE_DIR/close.log" || fail 'the idle terminal was not closed before removal'
grep -Fxq t-r11shell "$FAKE_DIR/close.log" || fail 'the idle terminal of a busy worktree was not closed'
grep -Fxq t-lead-idle "$FAKE_DIR/close.log" || fail 'the sweep did not close the idle terminal the close step kept'
kept lead-closefail 'terminal still open after close: t-lead-closefail'
! grep -Fxq t-own "$FAKE_DIR/close.log" || fail 'this run closed its own terminal'
kept r11shell 'held open by a running process'
kept r6late 'changed before removal'
git -C "$repo" rev-parse -q --verify refs/heads/r2 > /dev/null || fail 'branch r2 (closed PR) was deleted'
for n in r1 r6idle r13link r13clone lead-idle; do ! git -C "$repo" rev-parse -q --verify "refs/heads/$n" > /dev/null || fail "merged branch $n stays"; done
echo 'ok R1 R2 R6 R11 merged or closed, idle, clean and pushed worktrees go, a merged one with its branch; a busy one stays after its shell closes, and one that changed after its checks stays'

log="$WRAP_UP_STATE_DIR/worktree-removals.log"
[ "$(wc -l < "$log" | tr -d ' ')" = 8 ] || fail "expected 8 removal log lines: $(cat "$log")"
awk -F '\t' -v p="$tmp/wt/r1" -v h="$r1_sha" '
  $2 == p && $3 == "r1" && $4 == h && $5 == "101" && $6 == "MERGED" && $1 ~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}T/ { f = 1 } END { exit !f }' "$log" \
  || fail "the r1 log line is wrong: $(cat "$log")"
awk -F '\t' -v p="$tmp/wt/r2" '$2 == p && $5 == "102" && $6 == "CLOSED" { f = 1 } END { exit !f }' "$log" || fail 'the r2 log line is wrong'
awk -F '\t' -v p="$tmp/wt/r1detached" -v h="$detached_sha" '$2 == p && $3 == "(detached)" && $4 == h { f = 1 } END { exit !f }' "$log" || fail 'the detached log line is wrong'
echo 'ok each removal logs time, path, branch, head, PR number and state'

[ -d "$store/pkg" ] || fail 'the store entry was deleted'
[ "$(store_sum)" = "$store_before" ] || fail 'the store entry changed'
echo 'ok R13 removing a linked or cloned worktree leaves the store entry intact'

rc=0; bash "$root/script/sweep-finished-worktrees.sh" > /dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] || fail "running the sweep on its own did not refuse (rc=$rc)"
echo 'ok the sweep refuses to run outside wrap-up'
