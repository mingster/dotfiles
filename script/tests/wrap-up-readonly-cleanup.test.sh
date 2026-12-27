#!/usr/bin/env bash
# #2898: a dead worktree with a read only (0555) store clone is removed at the first try, a kept worktree is never touched,
# ~/orca-rh rules, the per repo time share, and WRAP_UP_ISSUE_REPO in the Linux timer. Disposable repos and fakes only.
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
set -uo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
wrap_up=${WRAP_UP_UNDER_TEST:-$root/script/wrap-up.sh}
tmp=$(mktemp -d); tmp=$(cd "$tmp" && pwd -P)
# A detached weekly cleanup can still write here, so a failed remove is retried.
bg_pids=() bg_logs=()
cleanup() {
  local pid
  for pid in ${bg_pids[@]+"${bg_pids[@]}"}; do kill "$pid" 2>/dev/null || true; done
  for pid in ${bg_pids[@]+"${bg_pids[@]}"}; do wait "$pid" 2>/dev/null || true; done
  for _ in 1 2 3; do chmod -R u+rwx "$tmp" 2>/dev/null; rm -rf "$tmp" 2>/dev/null && break; sleep 1; done
}
trap cleanup EXIT
passed=0; failed=0
check() { if "${@:2}"; then printf 'ok %s\n' "$1"; passed=$((passed+1)); else printf 'FAIL %s\n' "$1"; failed=$((failed+1)); cat "$d/out" 2>/dev/null; fi; }
not() { ! "$@"; }
# A folder's mode, on macOS and Linux.
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
has_mode() { [ "$(mode_of "$1")" = "$2" ]; }
age() { # <worktree>: everything in it and its git folder is 2 days old
  local gd; gd=$(git -C "$1" rev-parse --absolute-git-dir)
  find "$1" "$gd" -exec touch -h -t "$(date -v-2d +%Y%m%d%H%M 2>/dev/null || date -d '2 days ago' +%Y%m%d%H%M)" {} +
}
# Run a sleep-bound timeout group in its own isolated home, state dir and orca-rh root so it overlaps the fast cases.
bg_run() {
  local name=$1 fn=$2 log="$tmp/bg-$1.log"
  bg_logs+=("$log")
  (
    mkdir -p "$tmp/bg-$name/home" "$tmp/bg-$name/state" "$tmp/bg-$name/orca-rh"
    export HOME="$tmp/bg-$name/home" WRAP_UP_STATE_DIR="$tmp/bg-$name/state" WRAP_UP_ORCA_RH_ROOT="$tmp/bg-$name/orca-rh"
    case_prefix="bg-$name-" passed=0 failed=0 n=0
    "$fn" > "$log" 2>&1
    printf 'BG_COUNTS %s %s\n' "$passed" "$failed" >> "$log"
  ) &
  bg_pids+=("$!")
}
bg_collect() {
  local pid log counts p f
  for pid in ${bg_pids[@]+"${bg_pids[@]}"}; do wait "$pid" || true; done
  bg_pids=()
  for log in ${bg_logs[@]+"${bg_logs[@]}"}; do
    if [ -f "$log" ]; then
      grep -v '^BG_COUNTS ' "$log" || true
      counts=$(grep '^BG_COUNTS ' "$log" | tail -n 1 || true)
      if [ -n "$counts" ]; then
        read -r _ p f <<<"$counts"
        passed=$((passed + p)); failed=$((failed + f))
      else
        printf 'FAIL background group exited without counts: %s\n' "$log"; failed=$((failed + 1))
      fi
    else
      printf 'FAIL background group missing log: %s\n' "$log"; failed=$((failed + 1))
    fi
  done
}

mkdir -p "$tmp/bin" "$tmp/home"
cat > "$tmp/bin/gh" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'repo view --json defaultBranchRef') echo '{"defaultBranchRef":{"name":"main"}}' ;;
  'api repos/{owner}/{repo}/pages') echo '{"source":null}' ;;
  'api --paginate repos/{owner}/{repo}/branches?protected=true&per_page=100') echo '[]' ;;
  'pr list --state open '*) printf '%s' "${FAKE_PRS:-[]}" | jq '[.[] | select(.state == "OPEN")]' ;;
  *) printf '%s\n' "${FAKE_PRS:-[]}" ;;
esac
FAKE
# worktree rm acts like the app: a plain recursive delete that stops at a read only folder.
cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'worktree list --json') printf '{"ok":true,"result":{"worktrees":%s,"truncated":false}}\n' "${FAKE_WTS:-[]}" ;;
  'worktree rm --worktree id:'*) echo "$*" >> "$RM_LOG"; rm -rf "${4#id:}" ;;
  'worktree rm --worktree path:'*) echo "$*" >> "$RM_LOG"; [ ! -e "${4#path:}/web/.next" ] || echo 'build cache left' >> "$RM_LOG"
    case "${FAKE_ORCA_RM:-ok}" in ok) ;; slow) sleep 60 ;; *) exit 1 ;; esac; rm -rf "${4#path:}" 2>> "$RM_LOG" ;;
  'terminal list --json') echo '{"ok":true,"result":{"terminals":[]}}' ;;
  'environment list'*) echo '{"ok":true,"result":{"environments":[]}}' ;;
  *run-list*) echo '{"ok":true,"result":{"runs":[{"id":"run-1"}]}}' ;;
  *worker-list*) echo '{"ok":true,"result":{"workers":[],"page":{"hasMore":false}}}' ;;
  *) exit 1 ;;
esac
FAKE
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH" ORCA_CLI_COMMAND="$tmp/bin/orca" HOME="$tmp/home" AGENT_STATE_DIR="$tmp/agent-state"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 WRAP_UP_RECENT_MIN=0 WRAP_UP_STATE_DIR="$tmp/state"
export WRAP_UP_SCRATCH_ROOT="$tmp/no-scratch" WRAP_UP_LOOSE_ROOT="$tmp/no-loose" WRAP_UP_CLONE_ROOT="$tmp/no-clones" WRAP_UP_WORKSPACES_ROOT="$tmp/no-ws"
export WRAP_UP_ORCA_RH_ROOT="$tmp/orca-rh"

n=0
fixture() { # a repo with a shared store entry next to it
  n=$((n+1)); d="$tmp/${case_prefix:-}case$n"; mkdir -p "$d"
  export RM_LOG="$d/rm.log" FAKE_PRS='[]'; : > "$RM_LOG"
  git init -q --bare "$d/origin"
  git init -q -b main "$d/repo"
  git -C "$d/repo" config user.email t@example.invalid; git -C "$d/repo" config user.name T
  printf 'node_modules\n.next\n' > "$d/repo/.gitignore"; mkdir "$d/repo/web"; echo app > "$d/repo/web/app.ts"
  git -C "$d/repo" add -A; git -C "$d/repo" commit -qm initial
  git -C "$d/repo" remote add origin "$d/origin"; git -C "$d/repo" push -q -u origin main
  mkdir -p "$d/store/pkg"; echo x > "$d/store/pkg/index.js"; chmod 0444 "$d/store/pkg/index.js"; chmod 0555 "$d/store/pkg" "$d/store"
}
merged_worktree() { # <branch> <path>: at a commit already in main
  git -C "$d/repo" branch "$1"; git -C "$d/repo" push -q origin "$1"; git -C "$d/repo" worktree add -q "$2" "$1"
}
readonly_tree() { # <folder>: a store clone, folders 0555 and files 0444
  local i
  for i in 1 2 3; do mkdir -p "$1/pkg$i/lib"; echo x > "$1/pkg$i/lib/index.js"; chmod 0444 "$1/pkg$i/lib/index.js"; done
  chmod -R a-w "$1"
}
run_wrap() { rc=0; bash "$wrap_up" --repo "$d/repo" --apply > "$d/out" 2>&1 || rc=$?; }

# --- Timeout cases (sleep-bound; run concurrently in isolated homes while fast cases run) ---
# Out of time while the module folders go: tracked files are whole, so the next round can finish.
group_timeout_modules() {
  fixture; merged_worktree dead "$d/dead"; readonly_tree "$d/dead/node_modules"
  mkdir -p "$d/slow"; printf '#!/bin/sh\ncase "$*" in *node_modules*) sleep 60 ;; esac\nexec /bin/rm "$@"\n' > "$d/slow/rm"; chmod +x "$d/slow/rm"
  SECONDS=0; PATH="$d/slow:$PATH" WRAP_UP_TOTAL_TIMEOUT=12 run_wrap
  check 'a removal past the limit stops' test "$SECONDS" -lt 45
  check 'it is deferred, not failed' test "$rc" -eq 0
  check 'it says why' grep -q 'removal ran out of time' "$d/out"
  check 'the worktree is still clean' test -z "$(git -C "$d/dead" status --porcelain)"
  run_wrap
  check 'the next run removes it' test ! -e "$d/dead"
}
# Orca's remove uses up the time: git's own remove is not started after the deadline, so nothing is cut off mid delete.
group_timeout_orca() {
  fixture; merged_worktree dead "$d/dead"
  FAKE_ORCA_RM=slow WRAP_UP_CALL_TIMEOUT=60 WRAP_UP_TOTAL_TIMEOUT=12 run_wrap
  check 'past the deadline: the worktree is kept whole' test -f "$d/dead/web/app.ts"
  check 'past the deadline: still clean' test -z "$(git -C "$d/dead" status --porcelain 2>&1)"
  check 'past the deadline: deferred, not failed' test "$rc" -eq 0
  check 'past the deadline: it says why' grep -q 'removal ran out of time' "$d/out"
}
# git's remove itself times out: deferred too.
group_timeout_git() {
  local real_git
  fixture; merged_worktree dead "$d/dead"; real_git=$(command -v git)
  mkdir -p "$d/slow"; printf '#!/bin/sh\ncase "$*" in "worktree remove"*) sleep 60 ;; esac\nexec "%s" "$@"\n' "$real_git" > "$d/slow/git"; chmod +x "$d/slow/git"
  PATH="$d/slow:$PATH" FAKE_ORCA_RM=fail WRAP_UP_TOTAL_TIMEOUT=12 run_wrap
  check 'a git remove that times out is deferred, not failed' test "$rc" -eq 0
  check 'and it says so' grep -q 'removal ran out of time' "$d/out"
}
# Orca lists these worktrees too, so the finished worktree sweep sees them. A merged PR at the same commit makes both settled.
group_timeout_sweep() {
  local name head orca_rh="$WRAP_UP_ORCA_RH_ROOT"
  fixture; rm -rf "$orca_rh"
  for name in lead-train other wip; do git -C "$d/repo" worktree add -q --detach "$orca_rh/$name" main; done
  git -C "$orca_rh/wip" commit -qm wip --allow-empty
  readonly_tree "$orca_rh/other/node_modules"
  for name in lead-train other wip; do age "$orca_rh/$name"; done
  head=$(git -C "$d/repo" rev-parse main)
  # wrap-up walks this other repo, which has none of those commits, so only the sweep can reach the worktrees.
  git init -q -b main "$d/elsewhere"
  git -C "$d/elsewhere" -c user.name=T -c user.email=t@example.invalid commit -qm c --allow-empty
  git -C "$d/elsewhere" remote add origin "$d/origin2"; git init -q --bare "$d/origin2"; git -C "$d/elsewhere" push -q -u origin main
  FAKE_PRS="[{\"number\":7,\"headRefName\":\"gone\",\"headRefOid\":\"$head\",\"state\":\"MERGED\"}]"
  FAKE_WTS=$(for name in lead-train other wip; do printf '{"id":"%s","path":"%s"}\n' "$orca_rh/$name" "$orca_rh/$name"; done | jq -sc .); export FAKE_WTS
  run_elsewhere() { rc=0; bash "$wrap_up" --repo "$d/elsewhere" --apply > "$d/out" 2>&1 || rc=$?; }
  mkdir -p "$d/slow"; printf '#!/bin/sh\ncase "$*" in *node_modules*) sleep 60 ;; esac\nexec /bin/rm "$@"\n' > "$d/slow/rm"; chmod +x "$d/slow/rm"
  PATH="$d/slow:$PATH" WRAP_UP_TOTAL_TIMEOUT=12 run_elsewhere
  check 'sweep out of time: deferred, not failed' test "$rc" -eq 0
  check 'sweep out of time: the worktree is still clean' test -z "$(git -C "$orca_rh/other" status --porcelain 2>&1)"
  check 'sweep out of time: it says why' grep -q 'Kept finished worktree .*/other (removal ran out of time, next round)' "$d/out"
  check 'sweep out of time: the next one is not started' grep -q 'Kept finished worktree .*/wip (time limit reached, next round)' "$d/out"
  age "$orca_rh/other"
  run_elsewhere
  unset FAKE_WTS
  check 'sweep: one not merged in its own repo stays' test -d "$orca_rh/wip"
  check 'sweep: a merged idle one of another repo goes, 0555 node_modules included' test ! -e "$orca_rh/other"
  check 'sweep: lead-train is never swept' test -d "$orca_rh/lead-train"
  check 'sweep: lead-train is named' grep -q 'Kept finished worktree .*/lead-train (lead worktree)' "$d/out"
}
bg_run timeout-modules group_timeout_modules
bg_run timeout-orca group_timeout_orca
bg_run timeout-git group_timeout_git
bg_run timeout-sweep group_timeout_sweep

# --- Removal ---
for kind in plain strict prune; do
  fixture; merged_worktree dead "$d/dead"
  readonly_tree "$d/dead/web/.node_modules.store-tmp.123"
  readonly_tree "$d/dead/node_modules"
  ln -s "$d/store" "$d/dead/web/node_modules"
  mkdir "$d/dead/web/.next"; echo x > "$d/dead/web/.next/cache"
  case "$kind" in
    plain) run_wrap ;;
    strict) WRAP_UP_STRICT_KEEP=1 run_wrap ;;
    prune) WRAP_UP_STRICT_KEEP=1 WRAP_UP_DAILY_PRUNE=local run_wrap ;;
  esac
  check "$kind: a dead worktree with 0555 module folders is gone" test ! -e "$d/dead"
  check "$kind: the run ends ok" test "$rc" -eq 0
  check "$kind: no Permission denied line" not grep -q 'Permission denied' "$d/out" "$RM_LOG"
  check "$kind: one remove call" test "$(grep -c 'worktree rm' "$RM_LOG")" -eq 1
  check "$kind: the build cache goes before Orca's remove" not grep -q 'build cache left' "$RM_LOG"
  check "$kind: git no longer lists it" bash -c '! git -C "$1/repo" worktree list | grep -q "$1/dead"' _ "$d"
  check "$kind: the linked store keeps its mode" has_mode "$d/store/pkg" 555
  check "$kind: the linked store keeps its files" test -f "$d/store/pkg/index.js"
done

# Orca refuses: git's own remove finishes the job.
fixture; merged_worktree dead "$d/dead"; readonly_tree "$d/dead/web/.node_modules.store-tmp.9"
FAKE_ORCA_RM=fail run_wrap
check 'git removes it when Orca fails' test ! -e "$d/dead"
check 'and the run ends ok' test "$rc" -eq 0

# --- Kept worktrees are not touched ---
# <label> <path> <reason in the output>: the read only folder in <path> is still there with its mode.
kept_untouched() {
  check "$1: kept" test -f "$2/node_modules/pkg1/lib/index.js"
  check "$1: mode unchanged" has_mode "$2/node_modules/pkg1" 555
  check "$1: reason" grep -Eq "Kept worktree $2 \(.*$3" "$d/out"
}
for prune_mode in '' local; do
  tag=${prune_mode:+prune }
  fixture
  merged_worktree live-edit "$d/kept-edit"; readonly_tree "$d/kept-edit/node_modules"; echo edit >> "$d/kept-edit/web/app.ts"
  merged_worktree live-untracked "$d/kept-untracked"; readonly_tree "$d/kept-untracked/node_modules"; echo new > "$d/kept-untracked/web/new.ts"
  readonly_tree "$d/kept-untracked/web/.node_modules.store-tmp.5"
  merged_worktree live-proc "$d/kept-proc"; readonly_tree "$d/kept-proc/node_modules"
  merged_worktree live-pr "$d/kept-pr"; readonly_tree "$d/kept-pr/node_modules"
  (cd "$d/kept-proc" && exec sleep 120) & holder=$!
  FAKE_PRS='[{"headRefName":"live-pr","headRefOid":"x","state":"OPEN"}]'
  WRAP_UP_STRICT_KEEP=1 WRAP_UP_DAILY_PRUNE=$prune_mode run_wrap
  kill "$holder"; wait "$holder" 2>/dev/null
  kept_untouched "${tag}uncommitted edit" "$d/kept-edit" 'uncommitted changes'
  kept_untouched "${tag}untracked file beside a store-tmp folder" "$d/kept-untracked" 'uncommitted changes'
  check "${tag}its store-tmp folder keeps its mode" has_mode "$d/kept-untracked/web/.node_modules.store-tmp.5" 555
  kept_untouched "${tag}a process runs in it" "$d/kept-proc" '' # the reason differs by host tool: lsof, fuser or /proc
  kept_untouched "${tag}open PR" "$d/kept-pr" 'open PR'
done
fixture; merged_worktree live "$d/kept"; readonly_tree "$d/kept/node_modules"
rc=0; bash "$wrap_up" --repo "$d/repo" --dry-run > "$d/out" 2>&1 || rc=$?
check 'dry run: nothing is made writable' has_mode "$d/kept/node_modules/pkg1" 555

# --- ~/orca-rh ---
fixture
for name in stale fresh locked lead-train; do git -C "$d/repo" worktree add -q --detach "$tmp/orca-rh/$name" main; done
git -C "$d/repo" worktree add -q --detach "$tmp/orca-rh/unmerged" main
git -C "$tmp/orca-rh/unmerged" commit -qm wip --allow-empty
git -C "$d/repo" worktree add -q --detach "$tmp/orca-rh/squashed" main
git -C "$tmp/orca-rh/squashed" commit -qm part --allow-empty
part=$(git -C "$tmp/orca-rh/squashed" rev-parse HEAD)
merged_head=$(git -C "$d/repo" commit-tree -p "$part" -m last "$part^{tree}")
FAKE_PRS="[{\"headRefName\":\"gone\",\"headRefOid\":\"$merged_head\",\"state\":\"MERGED\"}]"
for name in stale locked lead-train unmerged squashed; do age "$tmp/orca-rh/$name"; done
mkdir "$tmp/orca-rh/locked.lock"
WRAP_UP_STRICT_KEEP=1 WRAP_UP_DAILY_PRUNE=local run_wrap
check 'orca-rh: a merged one idle for 2 days goes' test ! -e "$tmp/orca-rh/stale"
check 'orca-rh: a commit inside a merged PR counts as merged' test ! -e "$tmp/orca-rh/squashed"
check 'orca-rh: a fresh one stays' test -d "$tmp/orca-rh/fresh"
check 'orca-rh: one with a run lock stays' test -d "$tmp/orca-rh/locked"
check 'orca-rh: an unmerged one stays' test -d "$tmp/orca-rh/unmerged"
check 'orca-rh: lead-train stays' test -d "$tmp/orca-rh/lead-train"
check 'orca-rh: lead-train is named' grep -q 'orca-rh/lead-train (lead worktree)' "$d/out"

# --- Time share per repo ---
d="$tmp/share"; mkdir -p "$d/bin"
printf '#!/usr/bin/env bash\necho weekly >> "%s/order"\necho "weekly-cache-clean: ran, freed 0.0G"\n' "$d" > "$d/weekly.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$d/noop.sh"
printf '#!/usr/bin/env bash\necho "$(basename "${@: -1}") $WRAP_UP_TOTAL_TIMEOUT $WRAP_UP_WORKTREE_BUDGET" >> "%s/order"\n' "$d" > "$d/child.sh"
for r in big small tiny; do
  git init -q -b main "$d/$r"; git -C "$d/$r" -c user.name=T -c user.email=t@example.invalid commit -qm c --allow-empty
  mkdir "$d/$r/.agents"; : > "$d/$r/.agents/head-checks.conf"
done
for i in $(seq 1 20); do git -C "$d/big" worktree add -q --detach "$d/wt$i" main; done
cat > "$d/bin/orca" <<FAKE
#!/usr/bin/env bash
case "\$*" in
  'status --json') echo '{"ok":true,"result":{"runtime":{"state":"ready"}}}' ;;
  'repo list --json') printf '{"path":"$d/%s","kind":"git"}\n' \$REPO_ORDER | jq -sc '{ok: true, result: {repos: .}}' ;;
  *run-list*) echo '{"ok":true,"result":{"runs":[{"id":"run-1"}]}}' ;;
  *worker-list*) echo '{"ok":true,"result":{"workers":[],"page":{"hasMore":false}}}' ;;
  *) echo '{"ok":true,"result":{}}' ;;
esac
FAKE
for tool in brew bun; do cp "$d/noop.sh" "$d/bin/$tool"; done
chmod +x "$d/bin/"* "$d/"*.sh
daily_round() { # <repo order>
  rm -f "$d/order"
  REPO_ORDER=$1 PATH="$d/bin:$PATH" WRAP_UP_DAILY_LOG="$d/round.log" WRAP_UP_EXTRA_BIN='' WRAP_UP_ORCA_APP_BIN="$d/bin" WRAP_UP_LOW_DISK_GB=0 \
    WRAP_UP_SCHEDULED_LOAD_CMD='echo 0.1' WRAP_UP_SCHEDULED_CORES_CMD='echo 4' WRAP_UP_SCHEDULED_WRAP_UP="$d/child.sh" \
    WRAP_UP_NEXT_PRUNE="$d/noop.sh" WRAP_UP_WEEKLY_CLEAN="$d/weekly.sh" WRAP_UP_GIT_CLEAR="$d/noop.sh" WRAP_UP_SCHEDULED_ROUND_LIMIT=360 \
    bash "$wrap_up" --daily > "$d/out" 2>&1
  for _ in $(seq 1 50); do grep -q weekly "$d/order" && break; sleep 0.1; done
}
daily_round 'big small tiny'
share() { awk -v r="$1" '$1 == r { print $2 }' "$d/order"; }
# Equal shares gave 70 s here: (360 - 60) / 3 - 30.
check 'the repo with 21 worktrees gets most of the round' test "$(share big)" -ge 150
check 'half of that is for its worktrees' test "$(awk '$1 == "big" { print $3 }' "$d/order")" -eq "$(($(share big) / 2))"
check 'and still leaves the later repos their floor' test "$(share big)" -le 210
check 'the small repos keep at least 30 s' test "$(share small)" -ge 30 -a "$(share tiny)" -ge 30
check 'the weekly cleanup starts after the repos' test "$(tail -n 1 "$d/order")" = weekly
# The first repo also does the host-wide work, so a small one keeps the equal share (a second or two of the round is gone).
daily_round 'small big tiny'
check 'a small repo listed first gets at least the equal share' test "$(share small)" -ge 65
check 'and the big one still gets most of the rest' test "$(share big)" -ge 120
check 'and the last one its floor' test "$(share tiny)" -ge 30

# --- Linux timer ---
d="$tmp/linux"; mkdir -p "$d/bin" "$d/home/.orca/cli/bin"
printf '#!/bin/sh\necho Linux\n' > "$d/bin/uname"; printf '#!/bin/sh\nexit 0\n' > "$d/bin/systemctl"; cp "$d/bin/systemctl" "$d/home/.orca/cli/bin/orca"
chmod +x "$d/bin/"* "$d/home/.orca/cli/bin/orca"
service="$d/home/.config/systemd/user/dotfiles-wrap-up.service"
installer() { env -u ORCA_CLI_COMMAND -u XDG_CONFIG_HOME -u WRAP_UP_ISSUE_REPO FLEET_ORCA_APP_BIN="$d/no-app" HOME="$d/home" PATH="$d/bin:/usr/bin:/bin" DOTFILES_DIR="$root" bash "$root/script/install-fleet-automations.sh" "$@" > "$d/out" 2>&1; }
installer --install
check 'linux: with no setting the unit names the private default' grep -qx 'Environment=WRAP_UP_ISSUE_REPO=mingster/agent-state' "$service"
mkdir -p "$d/home/.config/fleet-watch"; echo 'WRAP_UP_ISSUE_REPO=owner/private-issues' > "$d/home/.config/fleet-watch/automations.env"
installer --status
check 'linux: a changed setting reads as outdated' grep -qx 'dotfiles-wrap-up.timer: outdated' "$d/out"
installer --install
check 'linux: the unit carries automations.env' grep -qx 'Environment=WRAP_UP_ISSUE_REPO=owner/private-issues' "$service"
check 'linux: it is set once, in [Service]' test "$(awk '/^\[/ { s = $0 } /WRAP_UP_ISSUE_REPO/ { print s }' "$service")" = '[Service]'
check 'linux: the PATH line is kept' grep -q '^Environment=PATH=' "$service"
installer --status
check 'linux: status reads installed' grep -qx 'dotfiles-wrap-up.timer: installed' "$d/out"
check 'linux: no other unit gets it' test "$(grep -rl WRAP_UP_ISSUE_REPO "$d/home/.config/systemd/user" | wc -l | tr -d ' ')" -eq 1
printf 'WRAP_UP_ISSUE_REPO="owner/x\nExecStart=/bin/false"\n' > "$d/home/.config/fleet-watch/automations.env"
cp "$service" "$d/before"
check 'linux: a value that is not owner/name is refused' not installer --install
check 'linux: and the unit stays as it was' cmp -s "$service" "$d/before"

bg_collect
printf '%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
