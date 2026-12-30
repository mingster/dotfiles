#!/usr/bin/env bash
# shellcheck source=tests/lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/tests/lib/asdf-pin.sh"
# Exercise the public CLI in disposable repositories only.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$tmp/bin"
export PATH="$tmp/bin:$PATH"
cat > "$tmp/bin/gh" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'repo view --json defaultBranchRef') echo '{"defaultBranchRef":{"name":"main"}}'; exit 0 ;;
  'api repos/{owner}/{repo}/pages') echo '{"source":null}'; exit 0 ;;
  'api --paginate repos/{owner}/{repo}/branches?protected=true&per_page=100') echo '[]'; exit 0 ;;
esac
printf '%s\n' "${FAKE_PRS:-[]}"
FAKE
cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'worktree list --json') echo '{"ok":true,"result":{"worktrees":[]}}' ;;
  'worktree rm --worktree path:'*) exit 0 ;;
  'terminal close'*) echo "$*" >> "$HOME/closes.log" ;;
  'terminal list --json') printf '{"ok":true,"result":{"terminals":%s}}\n' "${FAKE_TERMINALS:-[]}" ;;
  'orchestration worker-show'*) printf '%s\n' "$FAKE_SHOW" ;;
  'environment list'*) echo '{"ok":true,"result":{"environments":[]}}' ;;
  *run-list*) echo '{"ok":true,"result":{"runs":[{"id":"run-1"}]}}' ;;
  *) printf '{"ok":true,"result":{"workers":%s,"page":{"hasMore":false}}}\n' "${FAKE_WORKERS:-[]}" ;;
esac
FAKE
chmod +x "$tmp/bin/gh" "$tmp/bin/orca"
export ORCA_CLI_COMMAND="$tmp/bin/orca"
export WRAP_UP_CLONE_ROOT="$tmp/no-clones" WRAP_UP_ORCA_APP_BIN="$tmp/no-app"
export WRAP_UP_SCRATCH_ROOT="$tmp/no-scratch" WRAP_UP_LOOSE_ROOT="$tmp/no-loose"
# Fixture worktrees are all new; 0 turns the recent-activity guard off except in its own case.
export WRAP_UP_RECENT_MIN=0
git init -q --bare "$tmp/origin"
git init -q -b main "$tmp/repo"
cd "$tmp/repo"
git config user.email test@example.invalid
git config user.name Test
echo initial > file
git add file
git commit -qm initial
git remote add origin "$tmp/origin"
git push -q -u origin main
git branch merged
git push -q origin merged
bash "$here/wrap-up.sh" --apply > "$tmp/output"
if git show-ref --verify --quiet refs/heads/merged; then exit 1; fi
if git --git-dir="$tmp/origin" show-ref --verify --quiet refs/heads/merged; then exit 1; fi
echo 'ok merged branch removed locally and remotely'
git checkout -qb unmerged
echo change >> file
git commit -qam unmerged
git push -q origin unmerged
git checkout -q main
bash "$here/wrap-up.sh" --apply > "$tmp/output"
git show-ref --verify --quiet refs/heads/unmerged
git --git-dir="$tmp/origin" show-ref --verify --quiet refs/heads/unmerged
echo 'ok unmerged branch kept locally and remotely'
for branch in master staging production web2/topic feature/staging feature/production; do
  git branch "$branch"
  git push -q origin "$branch"
done
bash "$here/wrap-up.sh" --apply > "$tmp/output"
for branch in main master staging production web2/topic feature/staging feature/production; do
  git show-ref --verify --quiet "refs/heads/$branch"
  git --git-dir="$tmp/origin" show-ref --verify --quiet "refs/heads/$branch"
done
echo 'ok all protected branch patterns kept'
git worktree add -qb dirty "$tmp/dirty worktree"
git push -q origin dirty
echo dirty > "$tmp/dirty worktree/untracked"
bash "$here/wrap-up.sh" --apply > "$tmp/output"
test ! -d "$tmp/dirty worktree"
tar -xOf "$HOME/.claude/state/wt-archive/repo_dirty worktree/scratch.tgz" untracked | grep -Fxq dirty
echo 'ok dirty worktree on a remote branch is archived and removed'
git worktree add -qb stamped "$tmp/stamped worktree"
mkdir "$tmp/stamped worktree/web"
echo sum > "$tmp/stamped worktree/web/.remote-heavy-lock-sha"
bash "$here/wrap-up.sh" --apply > "$tmp/output"
test ! -e "$tmp/stamped worktree"
echo 'ok worktree holding only the install stamp removed'
git worktree add -qb finished "$tmp/finished worktree"
bash "$here/wrap-up.sh" --apply > "$tmp/output"
test ! -d "$tmp/finished worktree"
if git show-ref --verify --quiet refs/heads/finished; then exit 1; fi
# An automation "Run now" leaves an auto-*-run-* worktree with an idle agent terminal (#1946).
auto_case() { # <name> <ms since last output>: sets wt, br and FAKE_TERMINALS
  br="tester/auto-$1-run-1-100"; wt="$tmp/auto-$1-run-1-100"
  git worktree add -qb "$br" "$wt" main
  FAKE_TERMINALS=$(jq -nc --arg p "$(cd "$wt" && pwd -P)" --argjson at "$(( ($(date +%s) * 1000) - $2 ))" \
    '[{handle:"term-auto",worktreePath:$p,connected:true,writable:true,agentIdentity:"claude",lastOutputAt:$at,preview:"done"}]')
  export FAKE_TERMINALS
}
auto_kept() { # <label>
  bash "$here/wrap-up.sh" --apply > "$tmp/output"
  test -d "$wt" || { echo "removed: $1"; exit 1; }
  git show-ref --verify --quiet "refs/heads/$br"
  git worktree remove --force "$wt"; git branch -qD "$br"
}
auto_case idle 3600000
bash "$here/wrap-up.sh" --apply > "$tmp/output"
test ! -d "$wt" || { cat "$tmp/output"; echo 'idle automation worktree kept'; exit 1; }
if git show-ref --verify --quiet "refs/heads/$br"; then echo 'automation branch kept'; exit 1; fi
test "$(grep -c "^Cleaned automation run " "$tmp/output")" -eq 1
auto_case commit 3600000
git -C "$wt" commit -q --allow-empty -m work
auto_kept 'automation worktree with a commit'
auto_case dirty 3600000
echo dirty > "$wt/untracked"
auto_kept 'dirty automation worktree'
auto_case recent 60000
auto_kept 'automation worktree with recent output'
auto_case fresh 3600000
export FAKE_TERMINALS='[]'
WRAP_UP_RECENT_MIN=30 auto_kept 'new automation worktree with no terminal yet'
unset FAKE_TERMINALS
test "$(cat "$HOME/closes.log")" = 'terminal close --terminal term-auto' || { echo 'want exactly one stop, for the idle run'; exit 1; }
echo 'ok idle clean automation run worktree removed with its branch; commit, dirty, recent and new kept'
echo 'ok clean merged worktree removed'
git worktree add -qb active "$tmp/active"
export FAKE_TERMINALS="[{\"worktreePath\":\"$tmp/active\"}]"
bash "$here/wrap-up.sh" --apply > "$tmp/output"
test -d "$tmp/active"
git show-ref --verify --quiet refs/heads/active
echo 'ok active Orca worktree kept'
git branch closed unmerged
git branch reopened unmerged
git push -q origin closed reopened
export FAKE_PRS='[{"headRefName":"closed","state":"CLOSED"},{"headRefName":"reopened","state":"CLOSED"},{"headRefName":"reopened","state":"OPEN"}]'
bash "$here/wrap-up.sh" --apply > "$tmp/output"
if git show-ref --verify --quiet refs/heads/closed; then exit 1; fi
if git --git-dir="$tmp/origin" show-ref --verify --quiet refs/heads/closed; then exit 1; fi
echo 'ok closed PR allows deleting unmerged local and remote branches'
git show-ref --verify --quiet refs/heads/reopened
git --git-dir="$tmp/origin" show-ref --verify --quiet refs/heads/reopened
echo 'ok open PR overrides historical closed PR'
mkdir -p "$HOME/.claude/skills/orca-team"
cat > "$HOME/.claude/skills/orca-team/worker-pane-close.sh" <<'FAKE'
#!/usr/bin/env bash
test "$#" -eq 0
touch "$HOME/panes-closed"
FAKE
git branch preview
git push -q origin preview
git worktree add -qb preview-wt "$tmp/preview"
git show-ref > "$tmp/refs-before"
git --git-dir="$tmp/origin" show-ref > "$tmp/origin-before"
git worktree list --porcelain > "$tmp/trees-before"
bash "$here/wrap-up.sh" > "$tmp/output"
git show-ref > "$tmp/refs-after"
git --git-dir="$tmp/origin" show-ref > "$tmp/origin-after"
git worktree list --porcelain > "$tmp/trees-after"
cmp "$tmp/refs-before" "$tmp/refs-after"
cmp "$tmp/origin-before" "$tmp/origin-after"
cmp "$tmp/trees-before" "$tmp/trees-after"
test ! -f "$HOME/panes-closed"
echo 'ok default dry run preserves branches worktrees and panes'
bash "$here/wrap-up.sh" --dry-run > "$tmp/output"
test ! -f "$HOME/panes-closed"
echo 'ok explicit dry run preserves panes'
bash "$here/wrap-up.sh" --apply > "$tmp/output"
test -f "$HOME/panes-closed"
echo 'ok apply invokes pane cleanup without arguments'
# A pane sweep that runs out of time (timeout exit 124) is slow, not broken: the run still succeeds, says so, and goes on to update main.
cp "$HOME/.claude/skills/orca-team/worker-pane-close.sh" "$tmp/pane-ok.sh"
printf '#!/usr/bin/env bash\nexit 124\n' > "$HOME/.claude/skills/orca-team/worker-pane-close.sh"
bash "$here/wrap-up.sh" --apply > "$tmp/output" 2> "$tmp/pane-slow-err" || { cat "$tmp/pane-slow-err"; echo 'slow pane sweep failed the run'; exit 1; }
grep -Fq 'worker-pane-close timed out' "$tmp/output" "$tmp/pane-slow-err" || { echo 'slow pane sweep left no note'; exit 1; }
! grep -Fq 'worker-pane-close exited' "$tmp/output" "$tmp/pane-slow-err" || { echo 'slow pane sweep counted as a failure'; exit 1; }
printf '#!/usr/bin/env bash\nexit 3\n' > "$HOME/.claude/skills/orca-team/worker-pane-close.sh"
if bash "$here/wrap-up.sh" --apply > "$tmp/output" 2> "$tmp/pane-bad-err"; then echo 'a failing pane sweep passed the run'; exit 1; fi
grep -Fq 'worker-pane-close exited 3' "$tmp/output" "$tmp/pane-bad-err" || { echo 'a failing pane sweep was not reported'; exit 1; }
cp "$tmp/pane-ok.sh" "$HOME/.claude/skills/orca-team/worker-pane-close.sh"
echo 'ok a timed out pane sweep is a note, any other pane failure still fails'
git clone -q --branch main "$tmp/origin" "$tmp/updater"
git -C "$tmp/updater" config user.email test@example.invalid
git -C "$tmp/updater" config user.name Test
echo next >> "$tmp/updater/file"
git -C "$tmp/updater" commit -qam next
git -C "$tmp/updater" push -q origin main
before=$(git rev-parse HEAD)
echo dirty-main > dirty-main
bash "$here/wrap-up.sh" --apply > "$tmp/output"
test "$(git rev-parse HEAD)" = "$before"
echo 'ok dirty main checkout does not pull'
rm dirty-main
bash "$here/wrap-up.sh" --apply > "$tmp/output"
test "$(git rev-parse HEAD)" = "$(git --git-dir="$tmp/origin" rev-parse main)"
echo 'ok clean main fast forwards'
# Issue 548: the step that updates main also installs the merged preset.
mkdir -p "$tmp/updater/.orca"
echo '{"v":1}' > "$tmp/updater/.orca/presets.json"
git -C "$tmp/updater" add .orca/presets.json
git -C "$tmp/updater" commit -qm preset
git -C "$tmp/updater" push -q origin main
echo dirty-main > dirty-main
bash "$here/wrap-up.sh" --apply > "$tmp/output"
test ! -e "$HOME/.orca/presets.json"
grep -q 'Kept main update' "$tmp/output"
echo 'ok dirty main checkout is reported and no preset installed'
rm dirty-main
bash "$here/wrap-up.sh" --dry-run > "$tmp/output"
test ! -e "$HOME/.orca/presets.json"
bash "$here/wrap-up.sh" --apply > "$tmp/output"
cmp "$HOME/.orca/presets.json" .orca/presets.json
if compgen -G "$HOME/.orca/presets.json.bak*" >/dev/null; then echo 'unexpected backup on first install'; exit 1; fi
echo 'ok clean main update installs the merged preset'
bash "$here/wrap-up.sh" --apply > "$tmp/output"
if compgen -G "$HOME/.orca/presets.json.bak*" >/dev/null; then echo 'unexpected backup on rerun'; exit 1; fi
echo 'ok rerun leaves an identical preset alone'
rm -f "$HOME/.orca/presets.json" # the install is a symlink; writing through it would change the source too
echo '{"local":true}' > "$HOME/.orca/presets.json"
bash "$here/wrap-up.sh" --apply > "$tmp/output"
cmp "$HOME/.orca/presets.json" .orca/presets.json
grep -lq '"local":true' "$HOME"/.orca/presets.json.bak*
echo 'ok a differing preset is backed up before it is replaced'
# #3053: the folder name alone no longer keeps a worktree. Unmerged or unsaved work in a lead-* one still does.
git worktree add -qb lq-merged "$tmp/lead-queue"
git worktree add -qb lx-merged "$tmp/lead-x"
git worktree add -qb ly-dirty "$tmp/lead-y"; echo wip > "$tmp/lead-y/wip.txt"
git worktree add -qb lz-open "$tmp/lead-z"
echo z > "$tmp/lead-z/z.txt"; git -C "$tmp/lead-z" add z.txt; git -C "$tmp/lead-z" commit -qm z; git -C "$tmp/lead-z" push -q origin lz-open
bash "$here/wrap-up.sh" --apply > "$tmp/output"
test ! -e "$tmp/lead-queue"
test ! -e "$tmp/lead-x"
if git show-ref --verify --quiet refs/heads/lq-merged || git show-ref --verify --quiet refs/heads/lx-merged; then echo 'FAIL a merged lead-* branch stays'; exit 1; fi
test -f "$tmp/lead-y/wip.txt"
test -d "$tmp/lead-z"
grep -q 'lead-y (lead worktree with unmerged or unsaved work)' "$tmp/output"
grep -q 'lead-z (lead worktree with unmerged or unsaved work)' "$tmp/output"
git worktree remove --force "$tmp/lead-y"; git worktree remove --force "$tmp/lead-z"; git branch -qD ly-dirty lz-open; git push -q origin --delete lz-open
echo 'ok a merged and clean lead-* worktree goes with its branch, a dirty or unmerged one stays'
git worktree add -q --detach "$tmp/live-merge" HEAD
WRAP_UP_RECENT_MIN=30 bash "$here/wrap-up.sh" --apply > "$tmp/output"
test -d "$tmp/live-merge"
grep -q "live-merge (changed in the last 30 minutes)" "$tmp/output"
echo 'ok detached merged worktree with recent activity kept (a live lead may be editing)'
bash "$here/wrap-up.sh" --apply > "$tmp/output"
test ! -d "$tmp/live-merge"
echo 'ok same worktree removed once the guard window has passed'
git worktree add -qb settled "$tmp/settled"
export FAKE_TERMINALS="[{\"handle\":\"ended\",\"worktreePath\":\"$tmp/settled\"}]"
export FAKE_WORKERS='[{"agentTerminalHandle":"ended","dispatchId":"ctx_done","dispatchStatus":"completed"}]'
bash "$here/wrap-up.sh" --apply > "$tmp/output"
test ! -d "$tmp/settled"
echo 'ok settled dispatch terminal does not block cleanup'
git worktree add -qb live "$tmp/live"
export FAKE_TERMINALS='[]'
export FAKE_WORKERS='[{"dispatchId":"ctx_live","dispatchStatus":"dispatched"}]'
export FAKE_SHOW="{\"result\":{\"dispatch\":{\"status\":\"dispatched\"},\"terminal\":{\"cwd\":\"$tmp/live\"}}}"
bash "$here/wrap-up.sh" --apply > "$tmp/output"
test -d "$tmp/live"
echo 'ok active worker-show cwd blocks cleanup'
echo '15 tests passed'  
git branch leftover
git push -q origin leftover
bash "$here/wrap-up.sh" --apply > "$tmp/output"
git branch leftover2
bash "$here/wrap-up.sh" > "$tmp/output"
git worktree add -q --detach "$tmp/review" main
git worktree add -q --detach "$tmp/_checks" main
git worktree add -q --detach "$tmp/detached-dirty" main
echo dirty > "$tmp/detached-dirty/untracked"
git worktree add -q --detach "$tmp/detached-ahead" main
git -C "$tmp/detached-ahead" commit -q --allow-empty -m ahead
bash "$here/wrap-up.sh" --apply > "$tmp/output"
test ! -d "$tmp/review"
echo 'ok clean detached worktree at a merged commit removed'
test -d "$tmp/_checks"
echo 'ok script-owned _ worktree kept'
test ! -d "$tmp/detached-dirty"
test -f "$HOME/.claude/state/wt-archive/repo_detached-dirty/scratch.tgz"
echo 'ok dirty detached worktree at merged commit archived and removed'
test -d "$tmp/detached-ahead"
echo 'ok detached worktree with unmerged commits kept'
# Finished terminals close on the local host and every listed environment. The stub never touches a real terminal.
fake="$tmp/fake-orca"; mkdir -p "$fake"
cat > "$tmp/bin/orca-envs" <<'FAKE'
#!/usr/bin/env bash
env=local; args=("$@")
for i in "${!args[@]}"; do [ "${args[$i]}" = --environment ] && env=${args[$((i+1))]}; done
case "$*" in
  'environment list'*) printf '{"ok":true,"result":{"environments":[{"id":"env-a","name":"a"},{"id":"env-b","name":"b"}]}}\n' ;;
  *'terminal list'*) printf '{"ok":true,"result":{"terminals":%s}}\n' "$(cat "$FAKE_DIR/$env.terminals")" ;;
  *'terminal close'*)
    for i in "${!args[@]}"; do [ "${args[$i]}" = --terminal ] && h=${args[$((i+1))]}; done
    echo "$env $h" >> "$FAKE_DIR/closed.log"
    jq -c --arg h "$h" 'map(select(.handle != $h))' "$FAKE_DIR/$env.terminals" > "$FAKE_DIR/$env.tmp" && mv "$FAKE_DIR/$env.tmp" "$FAKE_DIR/$env.terminals" ;;
  *worker-release*) echo '{"ok":true,"result":{"released":true}}' ;;
  *worker-show*) printf '{"ok":true,"result":{"dispatch":{"status":"completed"}}}\n' ;;
  *run-list*) echo '{"ok":true,"result":{"runs":[{"id":"run-1"}]}}' ;;
  *worker-list*)
    if [[ "$*" == *--run* ]]; then
      jq -s '{ok:true,result:{workers:add,page:{hasMore:false}}}' "$FAKE_DIR/"*.workers
    else
      printf '{"ok":true,"result":{"workers":%s,"page":{"hasMore":false}}}\n' "$(cat "$FAKE_DIR/$env.workers")"
    fi ;;
  *'worktree list'*) echo '{"ok":true,"result":{"worktrees":[]}}' ;;
esac
FAKE
chmod +x "$tmp/bin/orca-envs"
export FAKE_DIR="$fake" ORCA_CLI_COMMAND="$tmp/bin/orca-envs" ORCA_TERMINAL_HANDLE=t-own
t() { printf '{"handle":"%s","worktreePath":"/nowhere/%s","connected":true,"writable":%s}' "$1" "$1" "${2:-true}"; }
w() { printf '{"agentTerminalHandle":"%s","dispatchId":"d-%s","dispatchStatus":"%s"}' "$1" "$1" "$2"; }
echo "[$(t t-own),$(t t-done),$(t t-live),$(t t-unknown),$(t t-exited false)]" > "$fake/local.terminals"
echo "[$(w t-own completed),$(w t-done completed),$(w t-live dispatched)]" > "$fake/local.workers"
echo "[$(t e1-done),$(t e1-unknown),$(t e1-exited false)]" > "$fake/env-a.terminals"
echo "[$(w e1-done failed)]" > "$fake/env-a.workers"
echo "[$(t e2-gone),$(t e2-live)]" > "$fake/env-b.terminals"
echo "[$(w e2-gone released),$(w e2-live dispatched)]" > "$fake/env-b.workers"
bash "$here/wrap-up.sh" --dry-run > "$tmp/output"
test ! -e "$fake/closed.log"
for want in 'Close terminal t-done (local, settled dispatch)' 'Close terminal t-exited (local, exited)' \
  'Close terminal e1-done (env-a, settled dispatch)' 'Close terminal e1-exited (env-a, exited)' 'Close terminal e2-gone (env-b, settled dispatch)' \
  'Close terminal t-unknown (local, no dispatch, no agent)'; do
  grep -Fxq "$want" "$tmp/output" || { echo "missing: $want"; exit 1; }
done
grep -q 'terminals closed=6 kept=' "$tmp/output"
echo 'ok dry run lists finished terminals on two environments and closes nothing'
bash "$here/wrap-up.sh" --apply > "$tmp/output"
sort "$fake/closed.log" > "$tmp/closed"
printf '%s\n' 'env-a e1-done' 'env-a e1-exited' 'env-b e2-gone' 'local t-done' 'local t-exited' 'local t-unknown' | cmp - "$tmp/closed"
for kept in t-own t-live e1-unknown e2-live; do
  grep -q "Kept terminal $kept" "$tmp/output" || { echo "not reported kept: $kept"; exit 1; }
done
grep -q 'terminals closed=6 kept=4' "$tmp/output"
echo 'ok apply closes settled, exited and unowned local terminals; own and live kept; unknown owner on another environment kept'
# A scheduled child caps the terminal step, so slow closes cannot starve the worktree prune that frees disk.
rm -f "$fake/closed.log"
echo "[$(t t-own),$(t t-done),$(t t-live),$(t t-unknown),$(t t-exited false)]" > "$fake/local.terminals"
echo "[$(t e1-done),$(t e1-unknown),$(t e1-exited false)]" > "$fake/env-a.terminals"
echo "[$(t e2-gone),$(t e2-live)]" > "$fake/env-b.terminals"
WRAP_UP_SCHEDULED_CHILD=1 WRAP_UP_TERMINAL_BUDGET=0 bash "$here/wrap-up.sh" --apply > "$tmp/output" 2>&1 || true
test ! -e "$fake/closed.log" || { echo 'terminal budget spent but a terminal was closed'; exit 1; }
grep -Fq 'terminal closes used their time limit' "$tmp/output" || { echo 'no terminal budget warning'; exit 1; }
echo 'ok a spent terminal budget closes nothing and leaves the rest for the next run'
# Real orca output differs from the cases above: a released dispatch has no agentTerminalHandle, its leftover terminals
# still report connected and writable with no agent identity, and a pane from worker-pane.sh is just such a terminal.
# So terminals are linked to dispatches by worktree path. Every worker-list page must be read.
rm -rf "$fake"; mkdir -p "$fake"
cat > "$tmp/bin/orca-real" <<'FAKE'
#!/usr/bin/env bash
args=("$@"); cursor=''
for i in "${!args[@]}"; do [ "${args[$i]}" = --cursor ] && cursor=${args[$((i+1))]}; done
case "$*" in
  'environment list'*) echo '{"ok":true,"result":{"environments":[]}}' ;;
  *'terminal list'*) printf '{"ok":true,"result":{"terminals":%s}}\n' "$(cat "$FAKE_DIR/terminals")" ;;
  *'terminal close'*)
    for i in "${!args[@]}"; do [ "${args[$i]}" = --terminal ] && echo "${args[$((i+1))]}" >> "$FAKE_DIR/closed.log"; done; true ;;
  *worker-show*) printf '{"ok":true,"result":{"dispatch":{"status":"completed"}}}\n' ;;
  *run-list*) echo '{"ok":true,"result":{"runs":[{"id":"run-1"}]}}' ;;
  *worker-list*)
    echo "$*" >> "$FAKE_DIR/list.log"
    case "$cursor" in
      '') page=1; more=true; next=c2 ;; c2) page=2; more=true; next=c3 ;; *) page=3; more=false; next=null ;;
    esac
    printf '{"ok":true,"result":{"workers":%s,"page":{"hasMore":%s,"nextCursor":"%s"}}}\n' "$(cat "$FAKE_DIR/workers$page")" "$more" "$next" ;;
  *'worktree list'*) echo '{"ok":true,"result":{"worktrees":[]}}' ;;
esac
FAKE
chmod +x "$tmp/bin/orca-real"
export ORCA_CLI_COMMAND="$tmp/bin/orca-real"
rt() { printf '{"handle":"%s","title":"%s","worktreePath":"/nowhere/%s","connected":true,"writable":true,"agentIdentity":%s,"lastOutputAt":1}' "$1" "$3" "$2" "${4:-null}"; }
rw() { printf '{"agentTerminalHandle":null,"dispatchId":"d-%s-%s","dispatchStatus":"%s","projection":{"workspace":{"id":"repo-1::/nowhere/%s"}}}' "$1" "$3" "$2" "$1"; }
# shellcheck disable=SC2088 # the quoted tilde is literal terminal cwd text that wrap-up must parse, not a path to expand
echo "[$(rt t-own p-own x),$(rt t-shell p-rel '~/p-rel'),$(rt t-pane p-rel 'worker-pane.sh d-p-rel-a'),$(rt t-agent p-rel claude '"claude"'),$(rt t-mixed p-mix '~/p-mix'),$(rt t-none p-none '~/p-none'),$(rt t-lead lead-x '~/lead-x'),$(rt t-late p-late '~/p-late')]" > "$fake/terminals"
echo "[$(rw p-own released a),$(rw p-rel released a),$(rw p-rel failed b),$(rw p-mix released a)]" > "$fake/workers1"
echo "[$(rw p-mix dispatched b),$(rw lead-x completed a)]" > "$fake/workers2"
echo "[$(rw p-late completed a)]" > "$fake/workers3"
bash "$here/wrap-up.sh" --apply > "$tmp/output"
sort "$fake/closed.log" > "$tmp/closed"
printf '%s\n' t-agent t-late t-none t-pane t-shell | cmp - "$tmp/closed"
for kept in t-own t-mixed t-lead; do
  grep -q "Kept terminal $kept" "$tmp/output" || { echo "not reported kept: $kept"; exit 1; }
done
grep -Fq 'Close terminal t-pane (local, settled worker pane)' "$tmp/output"
grep -Fq 'Close terminal t-none (local, no dispatch, no agent)' "$tmp/output"
grep -q 'terminals closed=5 kept=3' "$tmp/output"
WRAP_UP_SCHEDULED_CHILD=1 bash "$here/wrap-up.sh" --dry-run > "$tmp/output-child"
grep -Fq 'Close terminal t-none (local, no dispatch, no agent, idle)' "$tmp/output-child" \
  || { echo 'scheduled round left an idle shell'; exit 1; }
! grep -Fq 'Kept terminal t-none' "$tmp/output-child" || { echo 'scheduled round kept an idle shell'; exit 1; }
echo 'ok a scheduled round closes a shell nobody owns once it has been idle'
grep -q -- '--limit 100' "$fake/list.log"
echo 'ok released dispatch without a handle: terminals linked by path; panes and idle agents close; live, lead and unknown paths kept'
# #386: a dry run left every worktree with a leftover terminal on a released dispatch as "active or unknown", because
# the terminal it plans to close was still open when the worktree check ran. Apply closes it first, so the preview must agree.
for n in rel-shell rel-none live-term unk-term; do git worktree add -q --detach "$tmp/$n" main; done
git worktree add -q --detach "$tmp/live-disp" main
rm -rf "$fake"; mkdir -p "$fake"
echo "[{\"handle\":\"t-own\",\"title\":\"x\",\"worktreePath\":\"$tmp/own\",\"connected\":true,\"writable\":true,\"agentIdentity\":null},{\"handle\":\"t-rel\",\"title\":\"~/rel\",\"worktreePath\":\"$tmp/rel-shell\",\"connected\":true,\"writable\":true,\"agentIdentity\":null},{\"handle\":\"t-live\",\"title\":\"~/l\",\"worktreePath\":\"$tmp/live-term\",\"connected\":true,\"writable\":true,\"agentIdentity\":\"claude\",\"lastOutputAt\":1},{\"handle\":\"t-unk\",\"title\":\"~/u\",\"worktreePath\":\"$tmp/unk-term\",\"connected\":true,\"writable\":true,\"agentIdentity\":null}]" > "$fake/terminals"
rw2() { printf '{"agentTerminalHandle":null,"dispatchId":"d-%s","dispatchStatus":"%s","projection":{"workspace":{"id":"repo-1::%s/%s"}}}' "$1" "$2" "$tmp" "$1"; }
echo "[$(rw2 rel-shell released),$(rw2 rel-none released),$(rw2 live-term released),$(rw2 live-disp dispatched)]" > "$fake/workers1"
echo '[]' > "$fake/workers2"; echo '[]' > "$fake/workers3"
cat > "$tmp/bin/orca-real" <<'FAKE'
#!/usr/bin/env bash
args=("$@"); cursor=''
for i in "${!args[@]}"; do [ "${args[$i]}" = --cursor ] && cursor=${args[$((i+1))]}; done
case "$*" in
  'environment list'*) echo '{"ok":true,"result":{"environments":[]}}' ;;
  *'terminal list'*) printf '{"ok":true,"result":{"terminals":%s}}\n' "$(cat "$FAKE_DIR/terminals")" ;;
  *'terminal close'*) ;;
  *worker-show*) case "$*" in *d-pend*|*d-bad*) exit 1 ;; *d-live-disp*) printf '{"ok":true,"result":{"dispatch":{"status":"dispatched"},"terminal":{"cwd":"%s"}}}\n' "$FAKE_LIVE_CWD" ;; *) printf '{"ok":true,"result":{"dispatch":{"status":"completed"}}}\n' ;; esac ;;
  *run-list*) echo '{"ok":true,"result":{"runs":[{"id":"run-1"}]}}' ;;
  *worker-list*)
    case "$cursor" in '') page=1; more=false ;; esac
    [ ! -e "$FAKE_DIR/shape" ] || { cat "$FAKE_DIR/shape"; exit 0; }
    printf '{"ok":true,"result":{"workers":%s,"page":{"hasMore":false,"nextCursor":null}}}\n' "$(cat "$FAKE_DIR/workers1")" ;;
  *'worktree list'*) echo '{"ok":true,"result":{"worktrees":[]}}' ;;
esac
FAKE
real=$(cd "$tmp" && pwd -P)
export FAKE_LIVE_CWD="$tmp/live-disp"
bash "$here/wrap-up.sh" --dry-run > "$tmp/output"
grep -Fq "Remove worktree $real/rel-shell" "$tmp/output" || { echo 'released dispatch with a closable leftover terminal still kept in preview'; exit 1; }
grep -Fq "Remove worktree $real/rel-none" "$tmp/output" || { echo 'released dispatch with no terminal kept'; exit 1; }
grep -Fq "Remove worktree $real/live-term" "$tmp/output"
grep -Fq "Remove worktree $real/unk-term" "$tmp/output"
grep -Fq "Kept worktree $real/live-disp (active or unknown Orca terminal)" "$tmp/output"
echo 'ok preview frees a worktree whose only terminal is a finished one, idle agent included; unknown owner and live dispatch kept'
# A pending dispatch has no worker and no worktree, so a failed worker-show on it must not keep every worktree.
rw3() { printf '{"agentTerminalHandle":null,"dispatchId":"d-%s","dispatchStatus":"%s","projection":{"workspace":null}}' "$1" "$2"; }
echo "[$(rw2 rel-shell released),$(rw2 rel-none released),$(rw2 live-term released),$(rw2 live-disp dispatched),$(rw3 pend-1 pending)]" > "$fake/workers1"
bash "$here/wrap-up.sh" --dry-run > "$tmp/output" 2> "$tmp/stderr"
grep -Fq "Warning: worker-show failed for pending dispatch d-pend-1; skipped." "$tmp/stderr"
grep -Fq "Remove worktree $real/rel-none" "$tmp/output" || { echo 'pending dispatch with failed worker-show kept every worktree'; exit 1; }
grep -Fq "Kept worktree $real/live-disp (active or unknown Orca terminal)" "$tmp/output"
echo 'ok pending dispatch with failed worker-show is skipped with a warning'
# Any other worker-show failure still keeps everything, now with a warning.
echo "[$(rw2 rel-none released),$(rw3 bad-1 dispatched)]" > "$fake/workers1"
bash "$here/wrap-up.sh" --dry-run > "$tmp/output" 2> "$tmp/stderr" || true
grep -Fq "Warning: worker-show failed for d-bad-1; retaining all worktrees." "$tmp/stderr"
if grep -Fq "Remove worktree $real/rel-none" "$tmp/output"; then echo 'failed worker-show on a dispatched dispatch freed a worktree'; exit 1; fi
echo 'ok other worker-show failures keep all worktrees with a warning'
# A worker-list page of the wrong shape keeps everything and says so.
echo '{"ok":true,"result":{"workers":"x"}}' > "$fake/shape"
bash "$here/wrap-up.sh" --dry-run > "$tmp/output" 2> "$tmp/stderr" || true
grep -Fq "Warning: unexpected worker-list page shape; retaining all worktrees." "$tmp/stderr"
if grep -Fq "Remove worktree $real/rel-none" "$tmp/output"; then echo 'bad page shape freed a worktree'; exit 1; fi
rm -f "$fake/shape"
echo 'ok malformed worker-list page keeps all worktrees with a warning'
# #389: --fleet runs worktree and local branch cleanup on each configured host over a transport. The transport is a fake
# that runs the remote command on this machine; the test never opens a real ssh connection.
export ORCA_CLI_COMMAND="$tmp/bin/orca"
unset FAKE_TERMINALS FAKE_PRS FAKE_WORKERS
git init -q --bare "$tmp/origin2"
git clone -q "$tmp/origin2" "$tmp/rrepo" 2>/dev/null
git -C "$tmp/rrepo" config user.email test@example.invalid
git -C "$tmp/rrepo" config user.name Test
git -C "$tmp/rrepo" checkout -qb main
echo r > "$tmp/rrepo/file"; git -C "$tmp/rrepo" add file; git -C "$tmp/rrepo" commit -qm initial
git -C "$tmp/rrepo" push -q -u origin main
git -C "$tmp/rrepo" branch rdone; git -C "$tmp/rrepo" push -q origin rdone
git -C "$tmp/rrepo" worktree add -q "$tmp/rwt" rdone
git -C "$tmp/rrepo" worktree add -qb rdirty "$tmp/rwt-dirty"; echo x > "$tmp/rwt-dirty/untracked"
cat > "$tmp/bin/fake-ssh" <<'FAKE'
#!/usr/bin/env bash
# Drops ssh options, records the host, fails for the host named down, otherwise runs the remote command here.
while [ "${1:-}" = -o ]; do shift 2; done
host=$1; shift
echo "$host" >> "$FAKE_SSH_LOG"
[ "$host" != down ] || { echo 'ssh: connect to host down: No route to host' >&2; exit 255; }
# ssh joins its words and the remote login shell parses them. A real remote host has its own lock state.
export WRAP_UP_STATE_DIR="${WRAP_UP_STATE_DIR:-$HOME/.local/state/agent-team}-remote"
exec sh -c "$*"
FAKE
chmod +x "$tmp/bin/fake-ssh"
DOTFILES_DIR="$(cd "$here/.." && pwd)"
export WRAP_UP_FLEET_SSH="$tmp/bin/fake-ssh" FAKE_SSH_LOG="$tmp/ssh.log" DOTFILES_DIR
: > "$FAKE_SSH_LOG"
printf '{"hosts":[{"host":"down","repo_dir":"~/nowhere"},{"host":"alpha","repo_dir":"%s"}]}\n' "$tmp/rrepo" > "$tmp/fleet.json"
export WRAP_UP_FLEET_CONFIG="$tmp/fleet.json"
cd "$tmp/repo"
bash "$here/wrap-up.sh" --dry-run --fleet > "$tmp/output" 2> "$tmp/stderr" || true
grep -Fxq '== Fleet host alpha ==' "$tmp/output"
grep -Fq "Remove worktree $real/rwt " "$tmp/output" || { echo 'fleet preview did not propose the remote worktree'; exit 1; }
grep -Fq "Archive worktree $real/rwt-dirty" "$tmp/output"
grep -Fq "Remove worktree $real/rwt-dirty (archived scratch)" "$tmp/output"
test -d "$tmp/rwt"
echo 'ok fleet preview runs per host and changes nothing'
grep -Fq 'Warning: fleet host down unreachable or incomplete' "$tmp/stderr"
grep -Fxq down "$FAKE_SSH_LOG"
grep -Fq 'Fleet total (local plus 1 of 2 hosts reached)' "$tmp/output"
echo 'ok unreachable host only warns and is skipped'
bash "$here/wrap-up.sh" --apply --fleet > "$tmp/output" 2> "$tmp/stderr" || true
test ! -d "$tmp/rwt"
if git -C "$tmp/rrepo" show-ref --verify --quiet refs/heads/rdone; then echo 'remote host kept a merged local branch'; exit 1; fi
test ! -d "$tmp/rwt-dirty"
echo 'ok fleet apply removes the host worktree and local branch, archiving dirty scratch'
git --git-dir="$tmp/origin2" show-ref --verify --quiet refs/heads/rdone || { echo 'fleet host deleted a remote branch'; exit 1; }
grep -Fq 'removed worktrees=2 orca records=' "$tmp/output"
grep -Fq 'deleted local=2 deleted remote=0' "$tmp/output"
echo 'ok fleet host never deletes remote branches'
grep -Fq 'Fleet total' "$tmp/output"
grep -Fq 'Fleet total (local plus 1 of 2 hosts reached)' "$tmp/output" || { echo 'new fleet counts line with orca records was not counted'; exit 1; }
cat > "$tmp/bin/fake-ssh-old" <<'FAKE'
#!/usr/bin/env bash
while [ "${1:-}" = -o ]; do shift 2; done
shift
export WRAP_UP_STATE_DIR="${WRAP_UP_STATE_DIR:-$HOME/.local/state/agent-team}-remote"
sh -c "$*" | sed 's/ orca records=[0-9][0-9]*//'
FAKE
chmod +x "$tmp/bin/fake-ssh-old"
WRAP_UP_FLEET_SSH="$tmp/bin/fake-ssh-old" bash "$here/wrap-up.sh" --dry-run --fleet > "$tmp/output" 2> "$tmp/stderr" || true
grep -Fq 'Fleet total (local plus 1 of 2 hosts reached)' "$tmp/output" || { echo 'old fleet counts line without orca records was not counted'; exit 1; }
echo 'ok fleet host counts accept both old and new line shapes'
# Issue 548: each fleet host also fast forwards its clean main checkout and installs the merged preset; a dirty one is kept.
git clone -q --branch main "$tmp/origin2" "$tmp/rupdater" 2>/dev/null
git -C "$tmp/rupdater" config user.email test@example.invalid
git -C "$tmp/rupdater" config user.name Test
mkdir -p "$tmp/rupdater/.orca"; echo '{"fleet":1}' > "$tmp/rupdater/.orca/presets.json"
git -C "$tmp/rupdater" add .orca/presets.json; git -C "$tmp/rupdater" commit -qm preset; git -C "$tmp/rupdater" push -q origin main
rbefore=$(git -C "$tmp/rrepo" rev-parse HEAD)
echo dirty > "$tmp/rrepo/dirty-main"
bash "$here/wrap-up.sh" --apply --fleet > "$tmp/output" 2> "$tmp/stderr" || true
test "$(git -C "$tmp/rrepo" rev-parse HEAD)" = "$rbefore"
# The coordinator run installs its own preset first; the fleet preset must not follow it.
if grep -Fq fleet "$HOME/.orca/presets.json"; then echo 'dirty fleet host installed the preset'; exit 1; fi
awk '/^== Fleet host alpha ==/ { on = 1 } on' "$tmp/output" | grep -Fq 'Kept main update'
echo 'ok fleet host with a dirty main checkout is reported and unchanged'
rm "$tmp/rrepo/dirty-main"
bash "$here/wrap-up.sh" --dry-run --fleet > "$tmp/output" 2> "$tmp/stderr" || true
test "$(git -C "$tmp/rrepo" rev-parse HEAD)" = "$rbefore"
if grep -Fq fleet "$HOME/.orca/presets.json"; then echo 'dry run installed the fleet preset'; exit 1; fi
awk '/^== Fleet host alpha ==/ { on = 1 } on' "$tmp/output" | grep -Fq 'Fast forward main checkout'
bash "$here/wrap-up.sh" --apply --fleet > "$tmp/output" 2> "$tmp/stderr" || true
test "$(git -C "$tmp/rrepo" rev-parse HEAD)" = "$(git --git-dir="$tmp/origin2" rev-parse main)"
cmp "$HOME/.orca/presets.json" "$tmp/rrepo/.orca/presets.json"
grep -Fq fleet "$HOME/.orca/presets.json"
echo 'ok fleet host fast forwards main and installs the merged preset'
if bash "$here/wrap-up.sh" --main-update >/dev/null 2>&1; then echo '--main-update accepted without --worktrees-only'; exit 1; fi
if bash "$here/wrap-up.sh" --fleet --worktrees-only >/dev/null 2>&1; then echo '--fleet and --worktrees-only accepted together'; exit 1; fi
# #389 review: a fleet host without a usable Orca CLI must keep every worktree (fail safe), and orca in ~/.orca/cli/bin
# must be found by the remote command.
git -C "$tmp/rrepo" branch rdone2; git -C "$tmp/rrepo" push -q origin rdone2
git -C "$tmp/rrepo" worktree add -q "$tmp/rwt2" rdone2
(cd "$tmp/rrepo" && ORCA_CLI_COMMAND="$tmp/does-not-exist/orca" bash "$here/wrap-up.sh" --worktrees-only --apply --repo "$tmp/rrepo") > "$tmp/output" 2> "$tmp/stderr"
test -d "$tmp/rwt2"
grep -Fq 'Orca unavailable' "$tmp/stderr"
grep -Fq 'removed worktrees=0 orca records=' "$tmp/output"
echo 'ok --worktrees-only without orca keeps every worktree'
mkdir -p "$HOME/.orca/cli/bin"; cp "$tmp/bin/orca" "$HOME/.orca/cli/bin/orca"
mv "$tmp/bin/orca" "$tmp/bin/orca.off"
# Keep lookup isolated when the installed CLI is also on the caller's PATH.
# The fake transport must add the fixture CLI directory before this shim allows it.
cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case ":$PATH:" in
  *":$HOME/.orca/cli/bin:"*) exec "$HOME/.orca/cli/bin/orca" "$@" ;;
  *) exit 1 ;;
esac
FAKE
chmod +x "$tmp/bin/orca"
unset ORCA_CLI_COMMAND
printf '{"hosts":[{"host":"alpha","repo_dir":"%s"}]}\n' "$tmp/rrepo" > "$tmp/fleet.json"
bash "$here/wrap-up.sh" --dry-run --fleet > "$tmp/output" 2> "$tmp/stderr" || true
if grep -Fq 'Orca unavailable' "$tmp/stderr" "$tmp/output"; then echo 'remote PATH misses ~/.orca/cli/bin'; exit 1; fi
test -d "$tmp/rwt2"
rm -rf "$HOME/.orca"; mv -f "$tmp/bin/orca.off" "$tmp/bin/orca"
export ORCA_CLI_COMMAND="$tmp/bin/orca"
echo 'ok remote PATH includes ~/.orca/cli/bin'
rm "$tmp/fleet.json"
bash "$here/wrap-up.sh" --dry-run --fleet > "$tmp/output" 2> "$tmp/stderr"
grep -Fq 'fleet config' "$tmp/stderr"
echo 'ok missing fleet config warns and the local run still succeeds'
# Chrome clones live in the per-user temp dir (T) and in its sibling X dir. Both are scanned with the same lsof rule.
cat > "$tmp/bin/lsof" <<'FAKE'
#!/usr/bin/env bash
case "${*: -1}" in *held*) echo 4242 ;; esac
FAKE
chmod +x "$tmp/bin/lsof"
croot="$tmp/darwin/T"
mkdir -p "$croot/com.google.Chrome.code_sign_clone/code_sign_clone.t-free" \
  "$tmp/darwin/X/com.google.Chrome.code_sign_clone/code_sign_clone.x-free" \
  "$tmp/darwin/X/com.google.Chrome.dev.code_sign_clone/code_sign_clone.x-held"
WRAP_UP_CLONE_ROOT="$croot/" bash "$here/wrap-up.sh" --dry-run > "$tmp/output"
grep -Fq "Remove Chrome clone $tmp/darwin/X/com.google.Chrome.code_sign_clone/code_sign_clone.x-free" "$tmp/output"
grep -Fq "Kept Chrome clone $tmp/darwin/X/com.google.Chrome.dev.code_sign_clone/code_sign_clone.x-held (held open" "$tmp/output"
grep -Fq "chrome clones removed=2 kept=1" "$tmp/output" || { echo 'X dir clones not counted'; exit 1; }
WRAP_UP_CLONE_ROOT="$croot/" bash "$here/wrap-up.sh" --apply > "$tmp/output"
[ ! -d "$tmp/darwin/X/com.google.Chrome.code_sign_clone/code_sign_clone.x-free" ] || { echo 'free X clone not removed'; exit 1; }
[ ! -d "$croot/com.google.Chrome.code_sign_clone/code_sign_clone.t-free" ] || { echo 'free T clone not removed'; exit 1; }
[ -d "$tmp/darwin/X/com.google.Chrome.dev.code_sign_clone/code_sign_clone.x-held" ] || { echo 'held X clone removed'; exit 1; }
rm -f "$tmp/bin/lsof"
echo 'ok chrome clones in the sibling X dir are removed unless held open'

# #2836: dispatch discovery reads the states that are not released, never one list per past Run, asks each paired host once,
# and a paired host that hangs leaves this host's closes and worktree prune alone.
rm -rf "$fake"; mkdir -p "$fake"
git worktree add -q --detach "$tmp/idle-2836" main
cat > "$tmp/bin/orca-2836" <<'FAKE'
#!/usr/bin/env bash
printf '%s|%s\n' "${ORCA_TERMINAL_HANDLE:-}" "$*" >> "$FAKE_DIR/calls"
case "$*" in
  'environment list'*) echo '{"ok":true,"result":{"environments":[{"id":"env-a","name":"miniu"},{"id":"env-dup","name":"MiniU"},{"id":"local","name":"local"},{"id":"env-slow","name":"slow"}]}}' ;;
  *--environment\ env-slow*) exec sleep 30 ;;
  *'terminal list --environment'*) echo '{"ok":true,"result":{"terminals":[]}}' ;;
  *'terminal list'*) echo '{"ok":true,"result":{"terminals":[{"handle":"t-shell","worktreePath":"/nowhere/x","connected":true,"writable":true}]}}' ;;
  *'terminal show'*) exit 1 ;;
  *'terminal close'*) ;;
  *run-list*) echo '{"ok":true,"result":{"runs":[{"id":"run-1"},{"id":"run-2"},{"id":"run-3"}]}}' ;;
  *worker-list*--terminal-state*) [ -z "${FAKE_OLD_ORCA:-}" ] || { echo '{"ok":false,"error":{"code":"invalid_argument","message":"Unknown flag --terminal-state for command: orchestration worker-list"}}'; exit 1; }
    echo '{"ok":true,"result":{"workers":[],"scope":{"source":"all"}}}' ;;
  *worker-list*--cursor*) echo '{"ok":true,"result":{"workers":[],"scope":{"source":"all"}}}' ;;
  # The per-Run fallback ends on its first page. The unfiltered list has a next page: history that must not be followed.
  *worker-list*--run*) echo '{"ok":true,"result":{"workers":[],"scope":{"source":"flag"}}}' ;;
  *worker-list*) echo '{"ok":true,"result":{"workers":[{"dispatchId":"d-old","state":"released","terminalState":"released"}],"nextCursor":"c2","scope":{"source":"all"}}}' ;;
  *'worktree list'*) echo '{"ok":true,"result":{"worktrees":[]}}' ;;
esac
FAKE
chmod +x "$tmp/bin/orca-2836"
export ORCA_CLI_COMMAND="$tmp/bin/orca-2836" ORCA_TERMINAL_HANDLE=t-own
WRAP_UP_CALL_TIMEOUT=2 bash "$here/wrap-up.sh" --dry-run > "$tmp/output" 2> "$tmp/stderr" || true
! grep -q -- 'worker-list.*--run' "$fake/calls" || { echo 'FAIL looped over past Runs'; cat "$fake/calls"; exit 1; }
for state in active reclaimable retained release_pending release_unknown; do
  grep -q "^|orchestration worker-list --terminal-state $state " "$fake/calls" || { echo "FAIL $state not read, or read with a bound handle"; cat "$fake/calls"; exit 1; }
done
[ "$(grep -c 'run-list --environment env-a ' "$fake/calls")" -eq 1 ] || { echo 'FAIL paired host not read once'; cat "$fake/calls"; exit 1; }
! grep -Eq -- '--environment (env-dup|local)' "$fake/calls" || { echo 'FAIL read a duplicate or the local environment'; cat "$fake/calls"; exit 1; }
! grep -q -- '--cursor' "$fake/calls" || { echo 'FAIL paged the released history'; cat "$fake/calls"; exit 1; }
echo 'ok non-released workers are read without a Run loop, each paired host once'
grep -Fq 'closing no terminals there' "$tmp/stderr" || { echo 'FAIL no warning for the slow host'; cat "$tmp/stderr"; exit 1; }
grep -Fq "Remove worktree $real/idle-2836" "$tmp/output" || { echo 'FAIL a slow paired host stopped the local prune'; cat "$tmp/output" "$tmp/stderr"; exit 1; }
grep -Fq 'Close terminal t-shell (local, ' "$tmp/output" || { echo 'FAIL a slow paired host stopped the local closes'; cat "$tmp/output"; exit 1; }
echo 'ok a paired host that times out does not block the local worktree prune'
rm -f "$fake/calls"
FAKE_OLD_ORCA=1 WRAP_UP_CALL_TIMEOUT=2 bash "$here/wrap-up.sh" --dry-run > "$tmp/output" 2> "$tmp/stderr" || true
grep -q 'worker-list --run run-3 ' "$fake/calls" || { echo 'FAIL no per-Run fallback'; cat "$fake/calls"; exit 1; }
grep -Fq "Remove worktree $real/idle-2836" "$tmp/output" || { echo 'FAIL fallback kept the idle worktree'; cat "$tmp/output" "$tmp/stderr"; exit 1; }
echo 'ok an Orca without --terminal-state falls back to the per-Run read'

# #3275: orphan agent-browser daemons survive neither standing Chrome Dev (9223) nor unrelated active workers;
# stale old-hash orca-terminal-host binaries with zero children are reaped when a newer hash is active.
rm -rf "$fake"; mkdir -p "$fake/cwd" "$fake/active-wt" "$fake/other-wt"
cat > "$tmp/bin/orca-3275" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'environment list'*) echo '{"ok":true,"result":{"environments":[]}}' ;;
  'terminal list --json') echo '{"ok":true,"result":{"terminals":[]}}' ;;
  'orchestration worker-list'*)
    if [ -n "${FAKE_ACTIVE_WT:-}" ]; then
      echo '{"ok":true,"result":{"workers":[{"dispatchId":"d-active","dispatchStatus":"running"}],"page":{"hasMore":false}}}'
    else
      echo '{"ok":true,"result":{"workers":[],"page":{"hasMore":false}}}'
    fi ;;
  'orchestration worker-show --dispatch d-active --json')
    printf '{"ok":true,"result":{"dispatchId":"d-active","state":"running","liveness":"running","terminal":"term_a","workspace":"wt-id::%s"}}\n' "$FAKE_ACTIVE_WT" ;;
  'worktree list'*) echo '{"ok":true,"result":{"worktrees":[]}}' ;;
  *) echo '{"ok":true,"result":{"workers":[],"page":{"hasMore":false}}}' ;;
esac
FAKE
cat > "$tmp/ps-3275" <<'FAKE'
#!/usr/bin/env bash
case "$1" in
  list) cat "$FAKE_PS" ;;
  show) awk -F'\t' -v p="$2" '$1 == p' "$FAKE_PS" ;;
  cwd) [ -f "$FAKE_CWDS/$2" ] || exit 1; cat "$FAKE_CWDS/$2" ;;
esac
FAKE
cat > "$tmp/kill-3275" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_KILLS"
FAKE
chmod +x "$tmp/bin/orca-3275" "$tmp/ps-3275" "$tmp/kill-3275"
export FAKE_PS="$tmp/ps-3275-table" FAKE_CWDS="$fake/cwd" FAKE_KILLS="$tmp/kills-3275"
DEV3275='/Applications/Google Chrome Dev.app/Contents/MacOS/Google Chrome Dev'
ORCA_NEW='/Users/someone/Library/Application Support/orca/daemon-host/macos/terminal-host-ba643312a9b58d17e74225ed42721d4cd86fd205/app.noindex/Orca Agents.app/Contents/MacOS'
ORCA_OLD='/Users/someone/Library/Application Support/orca/daemon-host/macos/terminal-host-ab14416900000000000000000000000000000000/app.noindex/Orca Agents.app/Contents/Resources/daemon/bin'
ORCA_OLD_MACOS='/Users/someone/Library/Application Support/orca/daemon-host/macos/terminal-host-ab14416900000000000000000000000000000000/app.noindex/Orca Agents.app/Contents/MacOS'
p3275() { printf '%s\t%s\t%s\tstart-%s\t%s\n' "$1" "$2" "$3" "$1" "$4" >> "$FAKE_PS"; }
c3275() { printf '%s\n' "$2" > "$FAKE_CWDS/$1"; }
r3275() { (ORCA_CLI_COMMAND="$tmp/bin/orca-3275" WRAP_UP_PS_CMD="$tmp/ps-3275" WRAP_UP_KILL_CMD="$tmp/kill-3275" bash "$here/wrap-up.sh" --worktrees-only "$@" > "$tmp/output" 2>&1) || true; }

# Positive + negative paths with standing Chrome Dev 9223 AND an unrelated active worker.
: > "$FAKE_PS"; : > "$FAKE_KILLS"; rm -f "${FAKE_CWDS:?}"/*
p3275 9001 1 90000 "$DEV3275 --user-data-dir=/Users/someone/.cursor/chrome-dev-agent-profile --remote-debugging-port=9223"; c3275 9001 "$fake/other-wt"
p3275 9002 1 90000 "/opt/homebrew/lib/node_modules/agent-browser/bin/agent-browser-darwin-arm64 daemon"; c3275 9002 "$fake/other-wt"
p3275 9003 1 90000 "/opt/homebrew/lib/node_modules/agent-browser/bin/agent-browser-darwin-arm64 daemon"; c3275 9003 "$tmp/deleted-wt-3275"
p3275 9004 1 90000 "/opt/homebrew/lib/node_modules/agent-browser/bin/agent-browser-darwin-arm64 daemon --cdp 9223"; c3275 9004 "$fake/other-wt"
p3275 9005 1 90000 "/opt/homebrew/lib/node_modules/agent-browser/bin/agent-browser-darwin-arm64 daemon"; c3275 9005 "$fake/active-wt"
p3275 9006 1 3600 "/opt/homebrew/lib/node_modules/agent-browser/bin/agent-browser-darwin-arm64 daemon"; c3275 9006 "$fake/other-wt"
p3275 9007 1 90000 "/opt/homebrew/lib/node_modules/agent-browser/bin/agent-browser-darwin-arm64 daemon"; c3275 9007 "$fake/other-wt"
p3275 9008 9007 90000 "$DEV3275 --user-data-dir=/Users/someone/non-temp-profile"; c3275 9008 "$fake/other-wt"
FAKE_ACTIVE_WT="$fake/active-wt" r3275 --dry-run
[ ! -s "$FAKE_KILLS" ] || { echo 'FAIL dry-run killed a daemon or terminal-host'; cat "$FAKE_KILLS"; exit 1; }
grep -Fxq 'Close browser 9002 (stale agent-browser daemon)' "$tmp/output" || { echo 'FAIL dry-run missed orphan daemon 9002'; cat "$tmp/output"; exit 1; }
FAKE_ACTIVE_WT="$fake/active-wt" r3275 --apply
[ "$(sort "$FAKE_KILLS" | tr '\n' ' ')" = '9002 9003 ' ] || { echo "FAIL unexpected daemon kills: $(cat "$FAKE_KILLS")"; cat "$tmp/output"; exit 1; }
grep -Fxq 'Kept browser 9004 (drives a browser outside temp)' "$tmp/output" || { echo 'FAIL --cdp daemon 9004 not spared while dispatch active'; cat "$tmp/output"; exit 1; }
grep -Fxq 'Kept browser 9005 (inside an active dispatch path)' "$tmp/output" || { echo 'FAIL active-worktree daemon 9005 not spared'; cat "$tmp/output"; exit 1; }
grep -Fxq 'Kept browser 9006 (younger than 2 hours)' "$tmp/output" || { echo 'FAIL young daemon 9006 not spared'; cat "$tmp/output"; exit 1; }
grep -Fxq 'Kept browser 9007 (drives a browser outside temp)' "$tmp/output" || { echo 'FAIL daemon 9007 with non-temp child browser not spared'; cat "$tmp/output"; exit 1; }
! grep -Fq 'browser 9001' "$tmp/output" || { echo 'FAIL standing Chrome Dev 9001 became a candidate'; cat "$tmp/output"; exit 1; }
echo 'ok #3275 orphan agent-browser daemons reaped alongside Chrome Dev 9223 and active worker'

# With no active dispatch or gated run, a stale --cdp daemon outside active paths is reaped too.
: > "$FAKE_PS"; : > "$FAKE_KILLS"; rm -f "${FAKE_CWDS:?}"/*
p3275 9010 1 90000 "$DEV3275 --user-data-dir=/Users/someone/.cursor/chrome-dev-agent-profile --remote-debugging-port=9223"; c3275 9010 "$fake/other-wt"
p3275 9011 1 90000 "/opt/homebrew/lib/node_modules/agent-browser/bin/agent-browser-darwin-arm64 daemon --cdp 9223"; c3275 9011 "$fake/other-wt"
unset FAKE_ACTIVE_WT
r3275 --apply
[ "$(cat "$FAKE_KILLS")" = '9011' ] || { echo "FAIL expected only 9011 killed, got: $(cat "$FAKE_KILLS")"; cat "$tmp/output"; exit 1; }
echo 'ok #3275 idle --cdp daemon reaped when no run or dispatch is active'

# Stale old-hash orca-terminal-host sweep: positive and negative paths.
: > "$FAKE_PS"; : > "$FAKE_KILLS"; rm -f "${FAKE_CWDS:?}"/*
p3275 9101 1 26800 "$ORCA_NEW/Orca Agents --max-semi-space-size=4 daemon-entry.js"
p3275 9102 9101 26800 "$ORCA_NEW/orca-terminal-host --listen /tmp/pty-host-v2.sock"
p3275 9103 1 345600 "$ORCA_OLD/orca-terminal-host --listen /tmp/pty-host-old.sock"
p3275 9107 1 345600 "$ORCA_OLD_MACOS/orca-terminal-host --listen /tmp/pty-host-old-macos.sock"
p3275 9108 1 345600 "/usr/bin/grep $ORCA_OLD/orca-terminal-host"
p3275 9104 1 345600 "$ORCA_OLD/orca-terminal-host --listen /tmp/pty-host-busy.sock"
p3275 9105 9104 345600 "/bin/zsh -l"
p3275 9106 1 3600 "$ORCA_OLD/orca-terminal-host --listen /tmp/pty-host-young.sock"
r3275 --dry-run
[ ! -s "$FAKE_KILLS" ] || { echo 'FAIL dry-run killed a terminal-host'; cat "$FAKE_KILLS"; exit 1; }
grep -Fxq 'Close stale orca-terminal-host 9103 (hash ab14416900000000000000000000000000000000)' "$tmp/output" || { echo 'FAIL dry-run missed stale terminal-host 9103'; cat "$tmp/output"; exit 1; }
grep -Fxq 'Close stale orca-terminal-host 9107 (hash ab14416900000000000000000000000000000000)' "$tmp/output" || { echo 'FAIL dry-run missed stale macOS terminal-host 9107'; cat "$tmp/output"; exit 1; }
r3275 --apply
[ "$(sort "$FAKE_KILLS" | tr '\n' ' ')" = '9103 9107 ' ] || { echo "FAIL expected 9103 and 9107 killed, got: $(cat "$FAKE_KILLS")"; cat "$tmp/output"; exit 1; }
grep -Fxq 'Kept stale orca-terminal-host 9104 (has child processes)' "$tmp/output" || { echo 'FAIL old terminal-host 9104 with child not spared'; cat "$tmp/output"; exit 1; }
grep -Fxq 'Kept stale orca-terminal-host 9106 (younger than 2 hours)' "$tmp/output" || { echo 'FAIL young old-hash terminal-host 9106 not spared'; cat "$tmp/output"; exit 1; }
! grep -Eq 'orca-terminal-host 910[128]' "$tmp/output" || { echo 'FAIL active Orca Agents, active host, or grep command became a candidate'; cat "$tmp/output"; exit 1; }
grep -Fxq 'terminal-hosts closed=2 kept=2' "$tmp/output" || { echo 'FAIL unexpected terminal-hosts count'; cat "$tmp/output"; exit 1; }
echo 'ok #3275 stale old-hash orca-terminal-host with zero children reaped while active and busy hosts stay'

# Negative path: when only a single hash is running, old orca-terminal-host with zero children is spared.
: > "$FAKE_PS"; : > "$FAKE_KILLS"; rm -f "${FAKE_CWDS:?}"/*
p3275 9201 1 345600 "$ORCA_OLD/orca-terminal-host --listen /tmp/pty-host-only.sock"
r3275 --apply
[ ! -s "$FAKE_KILLS" ] || { echo 'FAIL killed sole terminal-host hash'; cat "$FAKE_KILLS"; exit 1; }
! grep -Fq 'orca-terminal-host' "$tmp/output" || { echo 'FAIL sole terminal-host became a candidate'; cat "$tmp/output"; exit 1; }
echo 'ok #3275 sole terminal-host hash spared when no newer hash is active'

# #3288: daily pruning of allowlisted agent/browser/regression/gradle disk-eaters and 7-day agent-team scratch TTL.
d3288="$tmp/d3288"
mkdir -p "$d3288/bin" "$d3288/home" "$d3288/state" "$d3288/outside"
cat > "$d3288/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'status --json') echo '{"ok":true,"result":{"runtime":{"state":"starting"}}}' ;;
  *) echo '{"ok":true,"result":{}}' ;;
esac
FAKE
cat > "$d3288/bin/lsof" <<'FAKE'
#!/usr/bin/env bash
[ -z "${FAKE_LSOF_FAIL:-}" ] || exit 1
printf 'p1\nn/\n'
if [ -n "${FAKE_LSOF_OPEN:-}" ]; then
  while IFS= read -r p; do
    [ -z "$p" ] || printf 'p99\nn%s\n' "$p"
  done <<< "$FAKE_LSOF_OPEN"
fi
FAKE
chmod +x "$d3288/bin/orca" "$d3288/bin/lsof"

ago3288() {
  local at stamp flag=()
  at=$(($(date +%s) - $1 * 86400))
  stamp=$(date -r "$at" +%Y%m%d%H%M.%S 2>/dev/null || date -d "@$at" +%Y%m%d%H%M.%S)
  [ ! -L "$2" ] || flag=(-h)
  touch "${flag[@]+"${flag[@]}"}" -t "$stamp" "$2"
}

h3288=$(cd "$d3288/home" && pwd -P)
out3288=$(cd "$d3288/outside" && pwd -P)

setup3288() {
  chmod -R u+rwx "$h3288" 2>/dev/null || true
  rm -rf "${h3288:?}"/* "${h3288:?}"/.[!.]* "$d3288/state/"* "$out3288/"*
  echo keep-target > "$out3288/target.txt"

  # 1. ~/.gemini/antigravity-cli and antigravity-browser-profile
  mkdir -p \
    "$h3288/.gemini/antigravity-cli/conversations" \
    "$h3288/.gemini/antigravity-cli/brain/old-brain" \
    "$h3288/.gemini/antigravity-cli/brain/mixed-brain/sub" \
    "$h3288/.gemini/antigravity-cli/brain/new-brain" \
    "$h3288/.gemini/antigravity-cli/log" \
    "$h3288/.gemini/antigravity-cli/bin" \
    "$h3288/.gemini/antigravity-cli/skills/my-skill" \
    "$h3288/.gemini/antigravity-cli/builtin" \
    "$h3288/.gemini/antigravity-cli/mcp" \
    "$h3288/.gemini/antigravity-browser-profile/GrShaderCache" \
    "$h3288/.gemini/antigravity-browser-profile/ShaderCache" \
    "$h3288/.gemini/antigravity-browser-profile/Default/Cache" \
    "$h3288/.gemini/antigravity-browser-profile/Default/Code Cache" \
    "$h3288/.gemini/antigravity-browser-profile/Default/GPUCache" \
    "$h3288/.gemini/antigravity-browser-profile/Default/Service Worker/CacheStorage" \
    "$h3288/.gemini/antigravity-browser-profile/Default/Local Storage"

  echo old > "$h3288/.gemini/antigravity-cli/conversations/old-conv.db"
  echo open > "$h3288/.gemini/antigravity-cli/conversations/open-conv.db"
  echo wal > "$h3288/.gemini/antigravity-cli/conversations/wal-conv.db"
  echo wal > "$h3288/.gemini/antigravity-cli/conversations/wal-conv.db-wal"
  echo new > "$h3288/.gemini/antigravity-cli/conversations/new-conv.db"
  echo old > "$h3288/.gemini/antigravity-cli/brain/old-brain/notes.md"
  echo old > "$h3288/.gemini/antigravity-cli/brain/mixed-brain/old.md"
  echo new > "$h3288/.gemini/antigravity-cli/brain/mixed-brain/sub/recent.md"
  echo new > "$h3288/.gemini/antigravity-cli/brain/new-brain/notes.md"
  echo old > "$h3288/.gemini/antigravity-cli/log/old.log"
  echo new > "$h3288/.gemini/antigravity-cli/log/new.log"
  ln -s "$out3288/target.txt" "$h3288/.gemini/antigravity-cli/log/link.log"
  echo db > "$h3288/.gemini/antigravity-cli/conversation_summaries.db"
  echo bin > "$h3288/.gemini/antigravity-cli/bin/agy"
  echo sk > "$h3288/.gemini/antigravity-cli/skills/my-skill/SKILL.md"
  echo bi > "$h3288/.gemini/antigravity-cli/builtin/core.md"
  echo mc > "$h3288/.gemini/antigravity-cli/mcp/server.json"
  echo cfg > "$h3288/.gemini/antigravity-cli/settings.json"
  echo c > "$h3288/.gemini/antigravity-browser-profile/GrShaderCache/s1"
  echo c > "$h3288/.gemini/antigravity-browser-profile/ShaderCache/s2"
  echo c > "$h3288/.gemini/antigravity-browser-profile/Default/Cache/d0"
  echo c > "$h3288/.gemini/antigravity-browser-profile/Default/Code Cache/js0"
  echo c > "$h3288/.gemini/antigravity-browser-profile/Default/GPUCache/g0"
  echo c > "$h3288/.gemini/antigravity-browser-profile/Default/Service Worker/CacheStorage/sw0"
  echo ck > "$h3288/.gemini/antigravity-browser-profile/Default/Cookies"
  echo pr > "$h3288/.gemini/antigravity-browser-profile/Default/Preferences"
  echo ls > "$h3288/.gemini/antigravity-browser-profile/Default/Local Storage/db"

  for f in \
    "$h3288/.gemini/antigravity-cli/conversations/old-conv.db" \
    "$h3288/.gemini/antigravity-cli/conversations/open-conv.db" \
    "$h3288/.gemini/antigravity-cli/conversations/wal-conv.db" \
    "$h3288/.gemini/antigravity-cli/brain/old-brain/notes.md" \
    "$h3288/.gemini/antigravity-cli/brain/old-brain" \
    "$h3288/.gemini/antigravity-cli/brain/mixed-brain/old.md" \
    "$h3288/.gemini/antigravity-cli/brain/mixed-brain" \
    "$h3288/.gemini/antigravity-cli/log/old.log" \
    "$h3288/.gemini/antigravity-cli/log/link.log" \
    "$h3288/.gemini/antigravity-cli/conversation_summaries.db" \
    "$h3288/.gemini/antigravity-cli/bin/agy" \
    "$h3288/.gemini/antigravity-cli/skills/my-skill/SKILL.md" \
    "$h3288/.gemini/antigravity-cli/builtin/core.md" \
    "$h3288/.gemini/antigravity-cli/mcp/server.json" \
    "$h3288/.gemini/antigravity-cli/settings.json"; do
    ago3288 10 "$f"
  done
  ago3288 2 "$h3288/.gemini/antigravity-cli/conversations/new-conv.db"
  ago3288 2 "$h3288/.gemini/antigravity-cli/conversations/wal-conv.db-wal"
  ago3288 2 "$h3288/.gemini/antigravity-cli/brain/mixed-brain/sub/recent.md"
  ago3288 2 "$h3288/.gemini/antigravity-cli/brain/new-brain/notes.md"
  ago3288 2 "$h3288/.gemini/antigravity-cli/brain/new-brain"
  ago3288 2 "$h3288/.gemini/antigravity-cli/log/new.log"

  # 2. ~/.claude/
  mkdir -p \
    "$h3288/.claude/projects/worker-proj/old-sess/subagents" \
    "$h3288/.claude/projects/worker-proj/memory" \
    "$h3288/.claude/file-history/old-fh" \
    "$h3288/.claude/file-history/new-fh" \
    "$h3288/.claude/debug" \
    "$h3288/.claude/state" \
    "$h3288/.claude/skills" \
    "$h3288/.claude/agents"

  echo old > "$h3288/.claude/projects/worker-proj/old-sess.jsonl"
  echo sub > "$h3288/.claude/projects/worker-proj/old-sess/subagents/a.jsonl"
  echo open > "$h3288/.claude/projects/worker-proj/open-sess.jsonl"
  echo new > "$h3288/.claude/projects/worker-proj/recent-sess.jsonl"
  echo mem > "$h3288/.claude/projects/worker-proj/memory/MEMORY.md"
  echo memj > "$h3288/.claude/projects/worker-proj/memory.jsonl"
  echo fh > "$h3288/.claude/file-history/old-fh/v1"
  echo fh > "$h3288/.claude/file-history/new-fh/v1"
  echo dbg > "$h3288/.claude/debug/old-debug.txt"
  echo dbg > "$h3288/.claude/debug/new-debug.txt"
  echo st > "$h3288/.claude/state/keep.json"
  echo sk > "$h3288/.claude/skills/keep.md"
  echo ag > "$h3288/.claude/agents/keep.md"
  echo cf > "$h3288/.claude/settings.json"

  for f in \
    "$h3288/.claude/projects/worker-proj/old-sess/subagents/a.jsonl" \
    "$h3288/.claude/projects/worker-proj/old-sess/subagents" \
    "$h3288/.claude/projects/worker-proj/old-sess" \
    "$h3288/.claude/projects/worker-proj/old-sess.jsonl" \
    "$h3288/.claude/projects/worker-proj/open-sess.jsonl" \
    "$h3288/.claude/projects/worker-proj/memory/MEMORY.md" \
    "$h3288/.claude/projects/worker-proj/memory" \
    "$h3288/.claude/projects/worker-proj/memory.jsonl" \
    "$h3288/.claude/file-history/old-fh/v1" \
    "$h3288/.claude/file-history/old-fh" \
    "$h3288/.claude/debug/old-debug.txt" \
    "$h3288/.claude/state/keep.json" \
    "$h3288/.claude/skills/keep.md" \
    "$h3288/.claude/agents/keep.md" \
    "$h3288/.claude/settings.json"; do
    ago3288 20 "$f"
  done
  ago3288 10 "$h3288/.claude/projects/worker-proj/recent-sess.jsonl"
  ago3288 10 "$h3288/.claude/file-history/new-fh/v1"
  ago3288 10 "$h3288/.claude/file-history/new-fh"
  ago3288 10 "$h3288/.claude/debug/new-debug.txt"

  # 3. ~/.grok/
  mkdir -p \
    "$h3288/.grok/bin" \
    "$h3288/.grok/sessions/old-workspace/s1" \
    "$h3288/.grok/sessions/mixed-workspace/old-s" \
    "$h3288/.grok/sessions/mixed-workspace/new-s" \
    "$h3288/.grok/downloads" \
    "$h3288/.grok/agent-host-daemon/logs" \
    "$h3288/.grok/agent-host-daemon/tmp/old-tmp" \
    "$h3288/.grok/agent-host-daemon/sessions/old-sess"

  echo s > "$h3288/.grok/sessions/old-workspace/s1/data"
  echo s > "$h3288/.grok/sessions/mixed-workspace/old-s/data"
  echo s > "$h3288/.grok/sessions/mixed-workspace/new-s/data"
  echo dl > "$h3288/.grok/downloads/grok-old.bin"
  echo dl > "$h3288/.grok/downloads/grok-live.bin"
  echo dl > "$h3288/.grok/downloads/grok-new.bin"
  ln -s "../downloads/grok-live.bin" "$h3288/.grok/bin/grok"
  echo log > "$h3288/.grok/agent-host-daemon/old-daemon.log"
  echo log > "$h3288/.grok/agent-host-daemon/open-daemon.log"
  echo log > "$h3288/.grok/agent-host-daemon/new-daemon.log"
  echo log > "$h3288/.grok/agent-host-daemon/logs/old-sub.log"
  echo tmp > "$h3288/.grok/agent-host-daemon/tmp/old-tmp/a"
  echo db > "$h3288/.grok/agent-host-daemon/sessions/old-sess/state.db"
  echo au > "$h3288/.grok/agent-host-daemon/auth.json"
  echo cf > "$h3288/.grok/agent-host-daemon/config.toml"
  echo au > "$h3288/.grok/auth.json"
  echo cf > "$h3288/.grok/config.toml"

  for f in \
    "$h3288/.grok/sessions/old-workspace/s1/data" \
    "$h3288/.grok/sessions/old-workspace/s1" \
    "$h3288/.grok/sessions/old-workspace" \
    "$h3288/.grok/sessions/mixed-workspace/old-s/data" \
    "$h3288/.grok/sessions/mixed-workspace/old-s" \
    "$h3288/.grok/downloads/grok-old.bin" \
    "$h3288/.grok/downloads/grok-live.bin" \
    "$h3288/.grok/agent-host-daemon/old-daemon.log" \
    "$h3288/.grok/agent-host-daemon/open-daemon.log" \
    "$h3288/.grok/agent-host-daemon/logs/old-sub.log" \
    "$h3288/.grok/agent-host-daemon/tmp/old-tmp/a" \
    "$h3288/.grok/agent-host-daemon/tmp/old-tmp" \
    "$h3288/.grok/agent-host-daemon/sessions/old-sess/state.db" \
    "$h3288/.grok/agent-host-daemon/sessions/old-sess" \
    "$h3288/.grok/agent-host-daemon/auth.json" \
    "$h3288/.grok/agent-host-daemon/config.toml" \
    "$h3288/.grok/auth.json" \
    "$h3288/.grok/config.toml"; do
    ago3288 10 "$f"
  done
  ago3288 2 "$h3288/.grok/sessions/mixed-workspace/new-s/data"
  ago3288 2 "$h3288/.grok/sessions/mixed-workspace/new-s"
  ago3288 2 "$h3288/.grok/downloads/grok-new.bin"
  ago3288 2 "$h3288/.grok/agent-host-daemon/new-daemon.log"

  # 4. ~/.cursor/chrome-dev-agent-profile
  mkdir -p \
    "$h3288/.cursor/chrome-dev-agent-profile/Default/Cache" \
    "$h3288/.cursor/chrome-dev-agent-profile/Default/Code Cache" \
    "$h3288/.cursor/chrome-dev-agent-profile/Default/GPUCache" \
    "$h3288/.cursor/chrome-dev-agent-profile/Default/Service Worker/CacheStorage" \
    "$h3288/.cursor/chrome-dev-agent-profile/Default/Extensions/ext1" \
    "$h3288/.cursor/chrome-dev-agent-profile/GrShaderCache"
  echo c > "$h3288/.cursor/chrome-dev-agent-profile/Default/Cache/c1"
  echo c > "$h3288/.cursor/chrome-dev-agent-profile/Default/Code Cache/c2"
  echo c > "$h3288/.cursor/chrome-dev-agent-profile/Default/GPUCache/c3"
  echo c > "$h3288/.cursor/chrome-dev-agent-profile/Default/Service Worker/CacheStorage/c4"
  echo c > "$h3288/.cursor/chrome-dev-agent-profile/GrShaderCache/c5"
  echo ck > "$h3288/.cursor/chrome-dev-agent-profile/Default/Cookies"
  echo pr > "$h3288/.cursor/chrome-dev-agent-profile/Default/Preferences"
  echo ex > "$h3288/.cursor/chrome-dev-agent-profile/Default/Extensions/ext1/manifest.json"
  ln -s "$out3288/target.txt" "$h3288/.cursor/chrome-dev-agent-profile/ShaderCache"

  # 5. ~/.local/share/*-regression/
  mkdir -p \
    "$h3288/.local/share/sample-regression/reports/old-run" \
    "$h3288/.local/share/sample-regression/reports/new-run" \
    "$h3288/.local/share/sample-regression/logs/open-run" \
    "$h3288/.local/share/sample-regression/traces/old-trace" \
    "$h3288/.local/share/sample-regression/checkout" \
    "$h3288/.local/share/other-tool"
  echo r > "$h3288/.local/share/sample-regression/reports/old-run/r.json"
  echo r > "$h3288/.local/share/sample-regression/reports/new-run/r.json"
  echo l > "$h3288/.local/share/sample-regression/logs/open-run/l.log"
  echo t > "$h3288/.local/share/sample-regression/traces/old-trace/t.zip"
  echo g > "$h3288/.local/share/sample-regression/checkout/README.md"
  echo d > "$h3288/.local/share/sample-regression/durations.json"
  echo c > "$h3288/.local/share/sample-regression/runtime.conf"
  echo o > "$h3288/.local/share/other-tool/keep.txt"
  for f in \
    "$h3288/.local/share/sample-regression/reports/old-run/r.json" \
    "$h3288/.local/share/sample-regression/reports/old-run" \
    "$h3288/.local/share/sample-regression/logs/open-run/l.log" \
    "$h3288/.local/share/sample-regression/logs/open-run" \
    "$h3288/.local/share/sample-regression/traces/old-trace/t.zip" \
    "$h3288/.local/share/sample-regression/traces/old-trace" \
    "$h3288/.local/share/sample-regression/checkout/README.md" \
    "$h3288/.local/share/sample-regression/durations.json" \
    "$h3288/.local/share/sample-regression/runtime.conf" \
    "$h3288/.local/share/other-tool/keep.txt"; do
    ago3288 10 "$f"
  done
  ago3288 2 "$h3288/.local/share/sample-regression/reports/new-run/r.json"
  ago3288 2 "$h3288/.local/share/sample-regression/reports/new-run"

  # 6. ~/.gradle/
  mkdir -p \
    "$h3288/.gradle/daemon/9.9.2" \
    "$h3288/.gradle/caches/build-cache-1" \
    "$h3288/.gradle/caches/8.10.2/transforms/stale-t" \
    "$h3288/.gradle/caches/9.9.2/transforms/old-t" \
    "$h3288/.gradle/caches/9.9.2/transforms/new-t" \
    "$h3288/.gradle/caches/modules-2" \
    "$h3288/.gradle/jdks/jdk-21" \
    "$h3288/.gradle/wrapper/dists"
  echo log > "$h3288/.gradle/daemon/9.9.2/daemon-1.out.log"
  echo log > "$h3288/.gradle/daemon/9.9.2/daemon-new.out.log"
  echo reg > "$h3288/.gradle/daemon/9.9.2/registry.bin"
  : > "$h3288/.gradle/daemon/9.9.2/registry.bin.lock"
  echo bc > "$h3288/.gradle/caches/build-cache-1/old-entry"
  echo bc > "$h3288/.gradle/caches/build-cache-1/new-entry"
  : > "$h3288/.gradle/caches/build-cache-1/build-cache-1.lock"
  echo gc > "$h3288/.gradle/caches/build-cache-1/gc.properties"
  echo st > "$h3288/.gradle/caches/8.10.2/transforms/stale-t/x"
  echo ot > "$h3288/.gradle/caches/9.9.2/transforms/old-t/x"
  echo nt > "$h3288/.gradle/caches/9.9.2/transforms/new-t/x"
  echo m2 > "$h3288/.gradle/caches/modules-2/dep.jar"
  echo jk > "$h3288/.gradle/jdks/jdk-21/release"
  echo wr > "$h3288/.gradle/wrapper/dists/gradle.zip"
  for f in \
    "$h3288/.gradle/daemon/9.9.2/daemon-1.out.log" \
    "$h3288/.gradle/daemon/9.9.2/registry.bin" \
    "$h3288/.gradle/daemon/9.9.2/registry.bin.lock"; do
    ago3288 10 "$f"
  done
  ago3288 2 "$h3288/.gradle/daemon/9.9.2/daemon-new.out.log"
  for f in \
    "$h3288/.gradle/caches/build-cache-1/old-entry" \
    "$h3288/.gradle/caches/build-cache-1/build-cache-1.lock" \
    "$h3288/.gradle/caches/build-cache-1/gc.properties" \
    "$h3288/.gradle/caches/8.10.2/transforms/stale-t/x" \
    "$h3288/.gradle/caches/8.10.2/transforms/stale-t" \
    "$h3288/.gradle/caches/8.10.2/transforms" \
    "$h3288/.gradle/caches/8.10.2" \
    "$h3288/.gradle/caches/9.9.2/transforms/old-t/x" \
    "$h3288/.gradle/caches/9.9.2/transforms/old-t" \
    "$h3288/.gradle/caches/modules-2/dep.jar" \
    "$h3288/.gradle/jdks/jdk-21/release" \
    "$h3288/.gradle/wrapper/dists/gradle.zip"; do
    ago3288 20 "$f"
  done
  ago3288 5 "$h3288/.gradle/caches/build-cache-1/new-entry"
  ago3288 5 "$h3288/.gradle/caches/9.9.2/transforms/new-t/x"
  ago3288 5 "$h3288/.gradle/caches/9.9.2/transforms/new-t"

  # 7. ~/.cache/agent-team/ default 7-day TTL
  mkdir -p "$h3288/.cache/agent-team/tmp"
  echo eig > "$h3288/.cache/agent-team/tmp/eight-days.txt"
  echo fiv > "$h3288/.cache/agent-team/tmp/five-days.txt"
  ago3288 8 "$h3288/.cache/agent-team/tmp/eight-days.txt"
  ago3288 5 "$h3288/.cache/agent-team/tmp/five-days.txt"
}

run3288() {
  rm -f "$d3288/state/"* "$d3288/round.log" "$d3288/round-detail.log"
  HOME="$h3288" PATH="$d3288/bin:$PATH" \
    WRAP_UP_ORCA_APP_BIN="$d3288/bin" WRAP_UP_EXTRA_BIN='' \
    WRAP_UP_STATE_DIR="$d3288/state" WRAP_UP_DAILY_LOG="$d3288/round.log" \
    WRAP_UP_LSOF="$d3288/bin/lsof" \
    AGENT_STATE_DIR="$d3288/no-agent-state" \
    WRAP_UP_LOW_DISK_GB=0 \
    WRAP_UP_SCHEDULED_LOAD_CMD='echo 0.1' WRAP_UP_SCHEDULED_CORES_CMD='echo 4' \
    bash "$here/wrap-up.sh" --daily "$@" > "$d3288/out" 2>&1 || true
}

# 3288-a: dry-run previews deletions and leaves every file intact.
setup3288
FAKE_LSOF_OPEN="$h3288/.gemini/antigravity-cli/conversations/open-conv.db" run3288 --dry-run
grep -Fq "scratch: would remove $h3288/.gemini/antigravity-cli/conversations/old-conv.db" "$d3288/out" || { echo 'FAIL dry-run missed gemini conv'; cat "$d3288/out"; exit 1; }
grep -Fq "scratch: would remove $h3288/.gemini/antigravity-browser-profile/Default/Cache" "$d3288/out" || { echo 'FAIL dry-run missed gemini browser cache'; cat "$d3288/out"; exit 1; }
grep -Fq "scratch: would remove $h3288/.claude/projects/worker-proj/old-sess.jsonl" "$d3288/out" || { echo 'FAIL dry-run missed claude transcript'; cat "$d3288/out"; exit 1; }
grep -Fq "scratch: would remove $h3288/.grok/downloads/grok-old.bin" "$d3288/out" || { echo 'FAIL dry-run missed grok download'; cat "$d3288/out"; exit 1; }
grep -Fq "scratch: would remove $h3288/.cursor/chrome-dev-agent-profile/Default/Cache" "$d3288/out" || { echo 'FAIL dry-run missed cursor cache'; cat "$d3288/out"; exit 1; }
grep -Fq "scratch: would remove $h3288/.local/share/sample-regression/reports/old-run" "$d3288/out" || { echo 'FAIL dry-run missed regression report'; cat "$d3288/out"; exit 1; }
grep -Fq "scratch: would remove $h3288/.gradle/daemon/9.9.2/daemon-1.out.log" "$d3288/out" || { echo 'FAIL dry-run missed gradle daemon log'; cat "$d3288/out"; exit 1; }
grep -Fq "scratch: would remove $h3288/.cache/agent-team/tmp/eight-days.txt" "$d3288/out" || { echo 'FAIL dry-run missed 8-day agent-team scratch'; cat "$d3288/out"; exit 1; }
test -f "$h3288/.gemini/antigravity-cli/conversations/old-conv.db" \
  && test -d "$h3288/.gemini/antigravity-browser-profile/Default/Cache" \
  && test -f "$h3288/.claude/projects/worker-proj/old-sess.jsonl" \
  && test -f "$h3288/.grok/downloads/grok-old.bin" \
  && test -d "$h3288/.cursor/chrome-dev-agent-profile/Default/Cache" \
  && test -d "$h3288/.local/share/sample-regression/reports/old-run" \
  && test -f "$h3288/.gradle/daemon/9.9.2/daemon-1.out.log" \
  && test -f "$h3288/.cache/agent-team/tmp/eight-days.txt" \
  || { echo 'FAIL dry-run deleted files'; exit 1; }
echo 'ok #3288 dry-run previews all 7 disk-eater areas without deleting files'

# 3288-b: failing lsof fails closed and leaves every expired entry intact.
FAKE_LSOF_FAIL=1 run3288 --apply
test -f "$h3288/.gemini/antigravity-cli/conversations/old-conv.db" \
  && test -d "$h3288/.gemini/antigravity-browser-profile/Default/Cache" \
  && test -f "$h3288/.claude/projects/worker-proj/old-sess.jsonl" \
  && test -f "$h3288/.grok/downloads/grok-old.bin" \
  && test -d "$h3288/.cursor/chrome-dev-agent-profile/Default/Cache" \
  && test -d "$h3288/.local/share/sample-regression/reports/old-run" \
  && test -f "$h3288/.gradle/daemon/9.9.2/daemon-1.out.log" \
  || { echo 'FAIL failing lsof deleted expired entries'; cat "$d3288/round-detail.log"; exit 1; }
echo 'ok #3288 failing lsof fails closed for all allowlisted disk-eater pruners'

# 3288-c: apply prunes expired items while keeping recent, in-use, symlinked, and protected items.
open_list="$h3288/.gemini/antigravity-cli/conversations/open-conv.db
$h3288/.claude/projects/worker-proj/open-sess.jsonl
$h3288/.grok/agent-host-daemon/open-daemon.log
$h3288/.local/share/sample-regression/logs/open-run/l.log"
FAKE_LSOF_OPEN="$open_list" run3288 --apply

# Verify expired entries were pruned across all 7 areas.
for gone_p in \
  "$h3288/.gemini/antigravity-cli/conversations/old-conv.db" \
  "$h3288/.gemini/antigravity-cli/brain/old-brain" \
  "$h3288/.gemini/antigravity-cli/log/old.log" \
  "$h3288/.gemini/antigravity-browser-profile/GrShaderCache" \
  "$h3288/.gemini/antigravity-browser-profile/ShaderCache" \
  "$h3288/.gemini/antigravity-browser-profile/Default/Cache" \
  "$h3288/.gemini/antigravity-browser-profile/Default/Code Cache" \
  "$h3288/.gemini/antigravity-browser-profile/Default/GPUCache" \
  "$h3288/.gemini/antigravity-browser-profile/Default/Service Worker/CacheStorage" \
  "$h3288/.claude/projects/worker-proj/old-sess.jsonl" \
  "$h3288/.claude/projects/worker-proj/old-sess" \
  "$h3288/.claude/file-history/old-fh" \
  "$h3288/.claude/debug/old-debug.txt" \
  "$h3288/.grok/sessions/old-workspace" \
  "$h3288/.grok/sessions/mixed-workspace/old-s" \
  "$h3288/.grok/downloads/grok-old.bin" \
  "$h3288/.grok/agent-host-daemon/old-daemon.log" \
  "$h3288/.grok/agent-host-daemon/logs/old-sub.log" \
  "$h3288/.grok/agent-host-daemon/tmp/old-tmp" \
  "$h3288/.cursor/chrome-dev-agent-profile/Default/Cache" \
  "$h3288/.cursor/chrome-dev-agent-profile/Default/Code Cache" \
  "$h3288/.cursor/chrome-dev-agent-profile/Default/GPUCache" \
  "$h3288/.cursor/chrome-dev-agent-profile/Default/Service Worker/CacheStorage" \
  "$h3288/.cursor/chrome-dev-agent-profile/GrShaderCache" \
  "$h3288/.local/share/sample-regression/reports/old-run" \
  "$h3288/.local/share/sample-regression/traces/old-trace" \
  "$h3288/.gradle/daemon/9.9.2/daemon-1.out.log" \
  "$h3288/.gradle/caches/build-cache-1/old-entry" \
  "$h3288/.gradle/caches/8.10.2" \
  "$h3288/.gradle/caches/9.9.2/transforms/old-t" \
  "$h3288/.cache/agent-team/tmp/eight-days.txt"; do
  test ! -e "$gone_p" || { echo "FAIL expected pruned: $gone_p"; cat "$d3288/round-detail.log"; exit 1; }
done

# Verify recent, in-use, symlinked, and protected files all survived.
for kept_p in \
  "$h3288/.gemini/antigravity-cli/conversations/open-conv.db" \
  "$h3288/.gemini/antigravity-cli/conversations/wal-conv.db" \
  "$h3288/.gemini/antigravity-cli/conversations/wal-conv.db-wal" \
  "$h3288/.gemini/antigravity-cli/conversations/new-conv.db" \
  "$h3288/.gemini/antigravity-cli/brain/mixed-brain/sub/recent.md" \
  "$h3288/.gemini/antigravity-cli/brain/new-brain/notes.md" \
  "$h3288/.gemini/antigravity-cli/log/new.log" \
  "$h3288/.gemini/antigravity-cli/log/link.log" \
  "$h3288/.gemini/antigravity-cli/conversation_summaries.db" \
  "$h3288/.gemini/antigravity-cli/bin/agy" \
  "$h3288/.gemini/antigravity-cli/skills/my-skill/SKILL.md" \
  "$h3288/.gemini/antigravity-cli/builtin/core.md" \
  "$h3288/.gemini/antigravity-cli/mcp/server.json" \
  "$h3288/.gemini/antigravity-cli/settings.json" \
  "$h3288/.gemini/antigravity-browser-profile/Default/Cookies" \
  "$h3288/.gemini/antigravity-browser-profile/Default/Preferences" \
  "$h3288/.gemini/antigravity-browser-profile/Default/Local Storage/db" \
  "$h3288/.claude/projects/worker-proj/open-sess.jsonl" \
  "$h3288/.claude/projects/worker-proj/recent-sess.jsonl" \
  "$h3288/.claude/projects/worker-proj/memory/MEMORY.md" \
  "$h3288/.claude/file-history/new-fh/v1" \
  "$h3288/.claude/debug/new-debug.txt" \
  "$h3288/.claude/state/keep.json" \
  "$h3288/.claude/skills/keep.md" \
  "$h3288/.claude/agents/keep.md" \
  "$h3288/.claude/settings.json" \
  "$h3288/.grok/sessions/mixed-workspace/new-s/data" \
  "$h3288/.grok/downloads/grok-live.bin" \
  "$h3288/.grok/downloads/grok-new.bin" \
  "$h3288/.grok/agent-host-daemon/open-daemon.log" \
  "$h3288/.grok/agent-host-daemon/new-daemon.log" \
  "$h3288/.grok/agent-host-daemon/sessions/old-sess/state.db" \
  "$h3288/.grok/agent-host-daemon/auth.json" \
  "$h3288/.grok/agent-host-daemon/config.toml" \
  "$h3288/.grok/auth.json" \
  "$h3288/.grok/config.toml" \
  "$h3288/.cursor/chrome-dev-agent-profile/Default/Cookies" \
  "$h3288/.cursor/chrome-dev-agent-profile/Default/Preferences" \
  "$h3288/.cursor/chrome-dev-agent-profile/Default/Extensions/ext1/manifest.json" \
  "$h3288/.cursor/chrome-dev-agent-profile/ShaderCache" \
  "$h3288/.local/share/sample-regression/reports/new-run/r.json" \
  "$h3288/.local/share/sample-regression/logs/open-run/l.log" \
  "$h3288/.local/share/sample-regression/checkout/README.md" \
  "$h3288/.local/share/sample-regression/durations.json" \
  "$h3288/.local/share/sample-regression/runtime.conf" \
  "$h3288/.local/share/other-tool/keep.txt" \
  "$h3288/.gradle/daemon/9.9.2/daemon-new.out.log" \
  "$h3288/.gradle/daemon/9.9.2/registry.bin" \
  "$h3288/.gradle/daemon/9.9.2/registry.bin.lock" \
  "$h3288/.gradle/caches/build-cache-1/new-entry" \
  "$h3288/.gradle/caches/build-cache-1/build-cache-1.lock" \
  "$h3288/.gradle/caches/build-cache-1/gc.properties" \
  "$h3288/.gradle/caches/9.9.2/transforms/new-t/x" \
  "$h3288/.gradle/caches/modules-2/dep.jar" \
  "$h3288/.gradle/jdks/jdk-21/release" \
  "$h3288/.gradle/wrapper/dists/gradle.zip" \
  "$h3288/.cache/agent-team/tmp/five-days.txt" \
  "$out3288/target.txt"; do
  test -e "$kept_p" || test -L "$kept_p" || { echo "FAIL expected kept: $kept_p"; cat "$d3288/round-detail.log"; exit 1; }
done
echo 'ok #3288 apply prunes expired entries across all 7 areas and preserves recent, in-use, symlink, and protected paths'

# 3288-d: active browser profile (lsof open or live SingletonLock) and active gradle (lsof lock) skip pruning completely.
setup3288
ln -s "testhost-$$" "$h3288/.cursor/chrome-dev-agent-profile/SingletonLock"
FAKE_LSOF_OPEN="$h3288/.gemini/antigravity-browser-profile/Default/Cookies
$h3288/.gradle/caches/build-cache-1/build-cache-1.lock" \
  WRAP_UP_DAILY_SCRATCH_DAYS=14 run3288 --apply
test -d "$h3288/.gemini/antigravity-browser-profile/Default/Cache" || { echo 'FAIL in-use gemini browser cache pruned'; exit 1; }
test -d "$h3288/.cursor/chrome-dev-agent-profile/Default/Cache" || { echo 'FAIL SingletonLock cursor browser cache pruned'; exit 1; }
test -f "$h3288/.gradle/daemon/9.9.2/daemon-1.out.log" || { echo 'FAIL in-use gradle daemon log pruned'; exit 1; }
test -f "$h3288/.gradle/caches/build-cache-1/old-entry" || { echo 'FAIL in-use gradle build-cache pruned'; exit 1; }
test -f "$h3288/.cache/agent-team/tmp/eight-days.txt" || { echo 'FAIL WRAP_UP_DAILY_SCRATCH_DAYS=14 override did not keep 8-day file'; exit 1; }
echo 'ok #3288 active browser profiles, busy gradle, and custom scratch TTL override all protect caches'

# 3288-e: unreadable ~/.grok/bin fails closed and preserves all ~/.grok/downloads entries.
setup3288
chmod 000 "$h3288/.grok/bin"
run3288 --apply
chmod 755 "$h3288/.grok/bin"
test -f "$h3288/.grok/downloads/grok-old.bin" && test -f "$h3288/.grok/downloads/grok-live.bin" \
  || { echo 'FAIL unreadable ~/.grok/bin did not fail closed for downloads'; cat "$d3288/round-detail.log"; exit 1; }
echo 'ok #3288 unreadable ~/.grok/bin fails closed and skips pruning ~/.grok/downloads'
