#!/usr/bin/env bash
# Settled worktree sweep (#2296): the decision table of the issue, one fixture worktree per row, run through the public
# wrap-up CLI with fake gh and orca. A settled worktree (PR merged or closed, or an ended dispatch with no open PR) goes at
# once, fresh files and a recent shell included; every other keep reason still holds. The fake orca rm runs a real git
# worktree remove. Each row prints ok or FAIL, so a run against an older wrap-up shows every red row.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
root=${SWEEP_TEST_ROOT:-$(cd "$here/../.." && pwd -P)}
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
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
if [ "$(cat "$f")" = fail ]; then echo 'gh: API rate limit exceeded' >&2; exit 1; fi
cat "$f"
FAKE
cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'worktree list --json') cat "$FAKE_DIR/wts.json" ;;
  'terminal list --json') cat "$FAKE_DIR/terms.json" ;;
  'orchestration worker-list'*) cat "$FAKE_DIR/workers.json" ;;
  'orchestration worker-show --dispatch d-a '*) echo '{"ok":true,"result":{"state":"succeeded"}}' ;;
  'orchestration worker-show'*) echo '{"ok":true,"result":{"state":"in_progress"}}' ;;
  'orchestration worker-release --dispatch '*) echo "$*" >> "$FAKE_DIR/release.log"; printf '{"ok":true,"result":{"dispatchId":"%s","state":"released"}}\n' "$4" ;;
  'terminal close '*) echo "${@: -1}" >> "$FAKE_DIR/close.log" ;;
  'terminal show '*) printf '{"ok":true,"result":{"terminal":{"handle":"%s","connected":false,"writable":false}}}\n' "$4" ;;
  'worktree rm --worktree id:'*)
    echo "$*" >> "$FAKE_DIR/rm.log"
    [ -z "${FAKE_RM_FAIL:-}" ] || exit 1
    p=$(jq -r --arg id "${4#id:}" '.result.worktrees[] | select(.id == $id) | .path' "$FAKE_DIR/wts.json")
    git -C "$FAKE_REPO" worktree remove -f -f "$p" 2>> "$FAKE_DIR/rm.err" ;;
  *) echo '{"ok":true,"result":{"workers":[],"terminals":[],"runs":[],"environments":[],"page":{"hasMore":false}}}' ;;
esac
FAKE
chmod +x "$tmp/bin/gh" "$tmp/bin/orca"
export PATH="$tmp/bin:$PATH" ORCA_CLI_COMMAND="$tmp/bin/orca" ORCA_TERMINAL_HANDLE=t-own
failed=0
row() { # <row> <expected line>: one decision table row, checked against the last run's output
  if grep -Fxq -- "$2" "$tmp/out"; then echo "ok $1: $2"; else echo "FAIL $1: missing line: $2"; grep -F -- "${2#* worktree }" "$tmp/out" | sed 's/^/  got: /' | head -2; failed=1; fi
}
row_re() { # <row> <regex> <label>
  if grep -Eq -- "$2" "$tmp/out"; then echo "ok $1: $3"; else echo "FAIL $1: $3"; failed=1; fi
}

repo="$tmp/repo"; export FAKE_REPO="$repo"
git init -q --bare "$tmp/origin"
git init -q -b main "$repo"
git -C "$repo" config user.email test@example.invalid
git -C "$repo" config user.name Test
git -C "$repo" commit -q --allow-empty -m initial
git -C "$repo" remote add origin "$tmp/origin"
git -C "$repo" push -q -u origin main
# A worktree on branch <name> with one pushed commit, all files fresh. Locked, so wrap-up's earlier pass leaves it to the sweep.
mk() {
  git -C "$repo" worktree add -qb "$1" "$tmp/wt/$1"
  echo "$1" > "$tmp/wt/$1/$1.txt"; git -C "$tmp/wt/$1" add "$1.txt"; git -C "$tmp/wt/$1" commit -qm "$1"
  git -C "$tmp/wt/$1" push -q origin "$1"
  git -C "$repo" worktree lock "$tmp/wt/$1"
}
pr() { printf '[{"number":%s,"headRefName":"%s","headRefOid":"%s","state":"%s"}]\n' "$2" "$1" "$(git -C "$tmp/wt/$1" rev-parse HEAD)" "$3" > "$FAKE_DIR/pr-$1.json"; }
stamp() { perl -MPOSIX -e 'print strftime("%Y%m%d%H%M", localtime(time - $ARGV[0] * 86400))' "$1"; }
old() { # files and git state 5 days old, so a keep green row passes on the old rules too
  local w="$tmp/wt/$1" gd
  find "$w" -exec touch -h -t "$(stamp 5)" {} +; git -C "$w" status --porcelain > /dev/null
  gd=$(git -C "$w" rev-parse --absolute-git-dir); touch -h -t "$(stamp 4)" "$gd/HEAD" "$gd/index" "$gd/logs/HEAD"
}
ms() { perl -e 'printf "%d", (time - $ARGV[0] * 3600) * 1000' "$1"; }

names=(w1 w2 w3 w4 w5 w6 w7 w8 w8id w9 w10 w11 w11c w12)
for n in "${names[@]}"; do mk "$n"; done
for n in w7 w8 w8id w11 w11c w12; do old "$n"; done
pr w1 201 MERGED; pr w2 202 CLOSED; pr w5 205 OPEN; pr w6 206 MERGED; pr w7 207 OPEN; pr w8 208 MERGED; pr w8id 209 MERGED
pr w10 210 MERGED; pr w11 211 MERGED; pr w11c 211 MERGED; echo fail > "$FAKE_DIR/pr-w12.json"
echo unpushed > "$tmp/wt/w5/more.txt"; git -C "$tmp/wt/w5" add more.txt; git -C "$tmp/wt/w5" commit -qm more
echo edit >> "$tmp/wt/w6/w6.txt"
{
  printf '{"ok":true,"result":{"worktrees":[{"id":"w-main","path":"%s","isMainWorktree":true}' "$repo"
  for n in "${names[@]}"; do printf ',{"id":"w-%s","path":"%s"}' "$n" "$tmp/wt/$n"; done
  printf ']}}\n'
} > "$FAKE_DIR/wts.json"
cat > "$FAKE_DIR/terms.json" <<EOF
{"ok":true,"result":{"terminals":[
  {"handle":"t-w10","worktreePath":"$tmp/wt/w10","lastOutputAt":$(ms 0.1),"agentIdentity":null},
  {"handle":"t-w11","worktreePath":"$tmp/wt/w11","lastOutputAt":$(ms 100),"agentIdentity":{"agent":"claude"}},
  {"handle":"t-own","worktreePath":"$tmp/wt/w11c","lastOutputAt":$(ms 100),"agentIdentity":null}
]}}
EOF
ws() { printf 'repo::%s' "$tmp/wt/$1"; }
jq -n --arg w1 "$(ws w1)" --arg w3 "$(ws w3)" --arg w5 "$(ws w5)" --arg w6 "$(ws w6)" --arg w7 "$(ws w7)" --arg w8 "$(ws w8)" \
  --arg w10 "$(ws w10)" --arg w11 "$(ws w11)" --arg w11c "$(ws w11c)" --arg w12 "$(ws w12)" --arg fa "$(ws fa)" --arg fb "$(ws fb)" '
  {ok: true, result: {page: {hasMore: false}, workers: [
    {dispatchId: "d-w1", state: "succeeded", terminalState: "released", workspace: $w1},
    {dispatchId: "d-w3", state: "failed", terminalState: "released", workspace: $w3},
    {dispatchId: "d-w4", state: "failed", terminalState: "released", worktreeId: "w-w4"},
    {dispatchId: "d-w5", state: "succeeded", terminalState: "released", workspace: $w5},
    {dispatchId: "d-w6", state: "succeeded", terminalState: "released", workspace: $w6},
    {dispatchId: "d-w7", state: "succeeded", terminalState: "released", workspace: $w7},
    {dispatchId: "d-w8", state: "in_progress", liveness: "live", workspace: $w8},
    {dispatchId: "d-w8id-old", state: "failed", terminalState: "released", worktreeId: "w-w8id"},
    {dispatchId: "d-w8id", state: "in_progress", liveness: "live", worktreeId: "w-w8id"},
    {dispatchId: "d-w10", state: "succeeded", terminalState: "released", workspace: $w10},
    {dispatchId: "d-w11", state: "succeeded", terminalState: "released", workspace: $w11},
    {dispatchId: "d-w11c", state: "succeeded", terminalState: "released", workspace: $w11c},
    {dispatchId: "d-w12", state: "succeeded", terminalState: "released", workspace: $w12},
    {dispatchId: "d-a", state: "succeeded", workspace: $fa},
    {dispatchId: "d-fb", state: "failed", terminalState: "released", workspace: $fb}]}}' > "$FAKE_DIR/workers.json"
: > "$FAKE_DIR/rm.log"; : > "$FAKE_DIR/close.log"; : > "$FAKE_DIR/release.log"
run() { bash "$root/script/wrap-up.sh" "$@" --worktrees-only --repo "$repo" > "$tmp/out" 2> "$tmp/err" || true; }
r() { printf '%s worktree %s' "$1" "$tmp/wt/$2"; }

# The preview lists every settled row as a removal and changes nothing.
run --dry-run
[ ! -s "$FAKE_DIR/rm.log" ] && [ ! -s "$FAKE_DIR/close.log" ] || { echo 'FAIL a dry run changed something'; failed=1; }
row W1 "$(r 'Remove finished' w1) (PR 201 MERGED, dispatch settled)"
row W2 "$(r 'Remove finished' w2) (PR 202 CLOSED)"
row W3 "$(r 'Remove finished' w3) (dispatch settled)"
row W4 "$(r 'Remove finished' w4) (dispatch settled)"
row W5 "$(r 'Kept finished' w5) (commits not on the remote)"
row W6 "$(r 'Kept finished' w6) (uncommitted or untracked files)"
row W7 "$(r 'Kept finished' w7) (open PR)"
row W8 "$(r 'Kept finished' w8) (unsettled dispatch)"
row W8id "$(r 'Kept finished' w8id) (unsettled dispatch)"
row_re W9 "^Kept finished worktree $tmp/wt/w9 \\(idle under 72 hours" 'no PR and no dispatch keeps the 72 hour rule'
row W10 "$(r 'Remove finished' w10) (PR 210 MERGED, dispatch settled; closes 1 idle terminals first)"
row W11 "$(r 'Kept finished' w11) (agent process)"
row W11c "$(r 'Kept finished' w11c) (coordinator or own terminal)"
row W12 "$(r 'Kept finished' w12) (PR lookup unavailable)"

# --apply removes exactly the settled rows, closing W10's shell first; branches stay.
run --apply
for n in w1 w2 w3 w4 w10; do
  if [ ! -e "$tmp/wt/$n" ] && grep -Fxq "worktree rm --worktree id:w-$n --force" "$FAKE_DIR/rm.log"; then echo "ok apply removes $n"
  else echo "FAIL apply did not remove $n"; failed=1; fi
done
for n in w5 w6 w7 w8 w8id w9 w11 w11c w12; do [ -d "$tmp/wt/$n" ] || { echo "FAIL apply removed $n"; failed=1; }; done
grep -Fxq t-w10 "$FAKE_DIR/close.log" && echo 'ok W10 shell closed before removal' || { echo 'FAIL W10 shell not closed'; failed=1; }
! grep -Fxq t-own "$FAKE_DIR/close.log" || { echo 'FAIL the own terminal was closed'; failed=1; }
! git -C "$repo" rev-parse -q --verify refs/heads/w1 > /dev/null || { echo 'FAIL merged branch w1 stays'; failed=1; }

# F1: --finish-worker on worktree A runs the sweep for its repo, so settled worktree B goes in the same run.
add() { # <name>: a fresh pushed worktree, added to the Orca list
  mk "$1"
  jq --arg id "w-$1" --arg p "$tmp/wt/$1" '.result.worktrees += [{id: $id, path: $p}]' "$FAKE_DIR/wts.json" > "$FAKE_DIR/wts.new" && mv "$FAKE_DIR/wts.new" "$FAKE_DIR/wts.json"
}
add fa; add fb; pr fb 220 MERGED
: > "$FAKE_DIR/rm.log"
bash "$root/script/wrap-up.sh" --finish-worker --worktree "$tmp/wt/fa" --dispatch d-a --skip-head-checks fixture > "$tmp/out" 2> "$tmp/err"
rc=$?
if [ "$rc" -eq 0 ] && [ ! -e "$tmp/wt/fb" ] && grep -Fxq 'worktree rm --worktree id:w-fb --force' "$FAKE_DIR/rm.log"; then echo 'ok F1 finish-worker removes settled worktree B'
else echo "FAIL F1 finish-worker did not remove B (exit $rc)"; tail -5 "$tmp/out" "$tmp/err"; failed=1; fi
# A failing sweep after the finish prints a warning and leaves the finish exit 0.
[ -d "$tmp/wt/fa" ] || add fa
add fc; pr fc 221 MERGED
FAKE_RM_FAIL=1 bash "$root/script/wrap-up.sh" --finish-worker --worktree "$tmp/wt/fa" --dispatch d-a --skip-head-checks fixture > "$tmp/out" 2> "$tmp/err"
rc=$?
if [ "$rc" -eq 0 ] && grep -Fxq 'worktree rm --worktree id:w-fc --force' "$FAKE_DIR/rm.log" && grep -Fq 'after finish-worker failed' "$tmp/err"; then echo 'ok F1 a failing sweep warns and the finish exits 0'
else echo "FAIL F1 failing sweep (exit $rc)"; tail -5 "$tmp/out" "$tmp/err"; failed=1; fi

[ "$failed" -eq 0 ] || { echo 'sweep-settled-worktrees: FAIL'; exit 1; }
echo 'sweep-settled-worktrees: all rows pass'
