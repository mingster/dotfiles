#!/usr/bin/env bash
# #2383: wrap-up.sh --daily warns LOW_DISK when / stays under WRAP_UP_LOW_DISK_GB, and a round no longer re-reads the dispatch
# history once per repo or asks Orca about every coordinator-only dispatch (blueDevil ran out of time: exit 124). Disposable
# repos, fake orca, gh, df, lsof, ps; never the real HOME. Call counts are checked, never wall time.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$root/script/tests/lib/asdf-pin.sh"
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
# A detached weekly cache cleanup from the last round can still write here, so a failed remove is retried, never fatal.
trap 'for _ in 1 2 3 4 5; do rm -rf "$tmp" 2>/dev/null && break; sleep 1; done' EXIT
mkdir -p "$tmp/bin" "$tmp/home" "$tmp/state"
cat > "$tmp/bin/gh" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'repo view --json defaultBranchRef') echo '{"defaultBranchRef":{"name":"main"}}' ;;
  'api repos/{owner}/{repo}/pages') echo '{"source":null}' ;;
  'api --paginate '*) echo '[]' ;;
  'pr list '*) echo '[]' ;;
  *) exit 1 ;;
esac
FAKE
# One Run. Its per-Run list is the whole history; the unscoped list (newest first) also holds a dispatch started after it.
cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_DIR/orca.log"
page() { jq -c '{ok:true,result:{workers:.,page:{hasMore:false}}}' "$@"; }
case "$*" in
  'status --json') echo '{"ok":true,"result":{"runtime":{"state":"ready"}}}' ;;
  'repo list --json') jq -n --arg p "$FAKE_DIR/one" --arg q "$FAKE_DIR/two" '{ok:true,result:{repos:[$p,$q|{path:.,kind:"git"}]}}' ;;
  'environment list --json') echo '{"ok":true,"result":{"environments":[]}}' ;;
  'terminal list --json') echo '{"ok":true,"result":{"terminals":[]}}' ;;
  'orchestration run-list '*) echo '{"ok":true,"result":{"runs":[{"id":"run_1"}]}}' ;;
  'orchestration worker-list --run run_1 '*) page "$FAKE_DIR/history.json" ;;
  'orchestration worker-list --json') jq -s 'add' "$FAKE_DIR/newer.json" "$FAKE_DIR/history.json" | page ;;
  'orchestration worker-show --dispatch '*)
    jq -s --arg id "$4" 'add | map(select(.dispatchId == $id))[0] | {ok:true,result:.}' "$FAKE_DIR/newer.json" "$FAKE_DIR/history.json" ;;
  *) echo '{"ok":true,"result":{"workers":[],"worktrees":[],"page":{"hasMore":false}}}' ;;
esac
FAKE
cat > "$tmp/bin/df" <<'FAKE'
#!/usr/bin/env bash
[ -z "${FAKE_DF_FAIL:-}" ] || exit 1
printf 'Filesystem 1024-blocks Used Available Capacity Mounted\nfake 999999999 1 %s 1%% /\n' "${FAKE_FREE_KB:-524288000}"
FAKE
printf '#!/usr/bin/env bash\necho p1\necho n/dev/null\n' > "$tmp/bin/lsof"
for t in ps brew bun asdf; do printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/$t"; done
chmod +x "$tmp/bin/"*
export FAKE_DIR="$tmp" PATH="$tmp/bin:$PATH" HOME="$tmp/home" ORCA_CLI_COMMAND="$tmp/bin/orca"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export WRAP_UP_SCRATCH_ROOT="$tmp/no-scratch" WRAP_UP_LOOSE_ROOT="$tmp/no-loose" WRAP_UP_CLONE_ROOT="$tmp/no-clones"
export WRAP_UP_STATE_DIR="$tmp/state" WRAP_UP_EXTRA_BIN= WRAP_UP_ORCA_APP_BIN="$tmp/no-app" ORCA_TERMINAL_HANDLE=t-own
export WRAP_UP_DAILY_LOG="$tmp/round.log" WRAP_UP_WORKSPACES_ROOT="$tmp/workspaces" AGENT_STATE_DIR="$tmp/agent-state"
export WRAP_UP_SCHEDULED_LOAD_CMD='echo 0.1' WRAP_UP_SCHEDULED_CORES_CMD='echo 4' WRAP_UP_PS_CMD="$tmp/bin/ps"
printf '#!/usr/bin/env bash\nORCA_CLI_COMMAND=%q exec bash %q "$@"\n' "$tmp/bin/orca" "$root/script/wrap-up.sh" > "$tmp/child"
export WRAP_UP_SCHEDULED_WRAP_UP="$tmp/child"
for n in one two; do
  git init -q --bare "$tmp/$n.git"
  git init -q -b main "$tmp/$n"
  git -C "$tmp/$n" -c user.name=T -c user.email=t@example.invalid commit -qm c1 --allow-empty
  git -C "$tmp/$n" remote add origin "$tmp/$n.git"
  git -C "$tmp/$n" push -qu origin main
  mkdir -p "$tmp/$n/.agents"; : > "$tmp/$n/.agents/head-checks.conf"
done
# A merged, old, clean worktree in the second repo that a live dispatch names, and one that only a newer dispatch names.
for n in live newer; do git -C "$tmp/two" worktree add -q -b "b-$n" "$tmp/wt-$n" main; find "$tmp/wt-$n" "$tmp/two/.git/worktrees/wt-$n" -exec touch -t 202601010000 {} +; done
jq -n --arg p "id::$tmp/wt-live" '[{dispatchId:"ctx_live",state:"ready",liveness:"live",workspace:$p},
  {dispatchId:"ctx_bare1",state:"unsupervised",liveness:"unverifiable",terminal:"t-gone1"},
  {dispatchId:"ctx_bare2",state:"unsupervised",liveness:"unverifiable",terminal:"t-gone2"},
  {dispatchId:"ctx_done",state:"succeeded"}]' > "$tmp/history.json"
jq -n --arg p "id::$tmp/wt-newer" '[{dispatchId:"ctx_newer",state:"ready",liveness:"live",workspace:$p}]' > "$tmp/newer.json"

passed=0; failed=0
check() { if "${@:2}"; then echo "ok $1"; passed=$((passed+1)); else echo "FAIL $1"; failed=$((failed+1)); fi; }
calls() { grep -c -- "$1" "$tmp/orca.log" || true; }
log_has() { grep -Fq -- "$1" "$tmp/round.log"; }
log_lacks() { ! grep -Fq -- "$1" "$tmp/round.log"; }
round() { : > "$tmp/orca.log"; rm -f "$tmp/round.log"; rc=0; bash "$root/script/wrap-up.sh" --daily > "$tmp/output" 2>&1 || rc=$?; }
host=$(hostname -s 2>/dev/null || uname -n | cut -d. -f1)
gb() { echo $(($1 * 1048576)); }

FAKE_FREE_KB=$(gb 500) round
check 'round succeeds' test "$rc" = 0
check 'unscoped list is read once per repo, not paged again' test "$(calls '^orchestration worker-list --json$')" = 2
check 'coordinator-only dispatches are not asked about' test "$(calls 'worker-show --dispatch ctx_bare')" = 0
check 'the second repo reuses the first repo answer for a known dispatch' test "$(calls 'worker-show --dispatch ctx_live')" = 1
check 'a dispatch newer than the cached pages is asked about' test "$(calls 'worker-show --dispatch ctx_newer')" -ge 1
check 'the second repo keeps the worktree of a live dispatch' test -d "$tmp/wt-live"
check 'and of the newer dispatch' test -d "$tmp/wt-newer"
check 'quiet above the threshold' log_lacks LOW_DISK

FAKE_FREE_KB=$(gb 56) round
check 'below the default threshold warns on its own line' grep -Eq "\] LOW_DISK host=$host free_gb=56 threshold_gb=100$" "$tmp/round.log"
check 'and in the result line' log_has "round ok: LOW_DISK host=$host free_gb=56 threshold_gb=100 repos=2"
check 'the warning does not fail the round' test "$rc" = 0
FAKE_FREE_KB=$(gb 100) round
check 'quiet at the threshold' log_lacks LOW_DISK
FAKE_FREE_KB=$(($(gb 100) - 1)) round
check 'one KB under warns' log_has 'free_gb=99 threshold_gb=100'
FAKE_FREE_KB=$(gb 56) WRAP_UP_LOW_DISK_GB=40 round
check 'a lower custom threshold stays quiet' log_lacks LOW_DISK
FAKE_FREE_KB=$(gb 150) WRAP_UP_LOW_DISK_GB=200 round
check 'a higher custom threshold warns' log_has 'free_gb=150 threshold_gb=200'
FAKE_DF_FAIL=1 round
check 'quiet when df cannot be read' log_lacks LOW_DISK
printf '#!/usr/bin/env bash\nexit 1\n' > "$tmp/failing-child"
FAKE_FREE_KB=$(gb 56) WRAP_UP_SCHEDULED_WRAP_UP="$tmp/failing-child" round
check 'a failed round warns too' grep -Eq "round failed: LOW_DISK host=$host free_gb=56 threshold_gb=100; weekly=[^ ]+; repo" "$tmp/round.log"

# A scheduled child's optional step never gets time past the repo deadline.
eval "$(sed -n '/^begin_optional()/,/^}/p' "$root/script/wrap-up.sh")"
clamped() { ( SECONDS=0; deadline=$1; WRAP_UP_SCHEDULED_CHILD=1; begin_optional 120; test "$optional_deadline" = "$2" ); }
check 'optional step stops at the repo deadline' clamped 50 50
check 'optional step keeps its own shorter limit' clamped 900 120

printf '%s tests passed; %s failed\n' "$passed" "$failed"
test "$failed" -eq 0
