#!/usr/bin/env bash
# prune-node-versions.sh with a fake asdf and ps (#2218, cases N1 to N4). Never touches the real asdf or HOME.
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'for _ in 1 2 3 4 5; do rm -rf "$tmp" 2>/dev/null && break; sleep 1; done' EXIT
pass=0; fail=0
check() { if [ "$2" = 0 ]; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; fi; }
mkdir -p "$tmp/bin" "$tmp/home"
cat > "$tmp/bin/asdf" <<'FAKE'
#!/usr/bin/env bash
case "$1 $2" in
  'list nodejs') for v in $FAKE_NODES; do printf '  %s\n' "$v"; done ;;
  'uninstall nodejs') echo "$3" >> "$FAKE_LOG" ;;
esac
FAKE
cat > "$tmp/bin/ps" <<'FAKE'
#!/usr/bin/env bash
[ -z "${FAKE_PS:-}" ] || echo "$FAKE_PS"
FAKE
chmod +x "$tmp/bin/"*
export HOME="$tmp/home" FAKE_LOG="$tmp/log" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export FAKE_NODES='18.20.0 20.17.0 20.18.0 22.11.0 22.12.0'
mk() { git init -q -b main "$1"; git -C "$1" -c user.name=T -c user.email=t@example.invalid commit -q --allow-empty -m c; }
mk "$tmp/a"; mk "$tmp/b"
echo 'nodejs 22.12.0' > "$tmp/a/.tool-versions"; echo 'nodejs 20.18.0' > "$tmp/b/.tool-versions"
run() { PATH="$tmp/bin:$PATH" bash "$here/prune-node-versions.sh" "$@"; }

: > "$tmp/log"; out=$(run --repo "$tmp/a" --repo "$tmp/b")
[ "$(cat "$tmp/log")" = 18.20.0 ]; check 'N1 uninstalls only 18.20.0' $?
[ "$(run --keep-set --repo "$tmp/a" --repo "$tmp/b" | paste -sd' ' -)" = '20.17.0 20.18.0 22.11.0 22.12.0' ]; check 'N1 keep set' $?
printf '%s\n' "$out" | grep -q 'keep 20.17.0 (previous pin of 20.18.0)'; check 'N1 logs each keep' $?
printf '%s\n' "$out" | grep -q 'uninstalled 18.20.0'; check 'N1 logs the uninstall' $?

: > "$tmp/log"; FAKE_PS='/h/.asdf/installs/nodejs/18.20.0/bin/node server.js' run --repo "$tmp/a" --repo "$tmp/b" >/dev/null
[ ! -s "$tmp/log" ]; check 'N2 a version a running process uses is kept' $?
# A long process list with the match first: grep stops early, which must not lose the match (#2907).
: > "$tmp/log"; FAKE_PS="/h/.asdf/installs/nodejs/18.20.0/bin/node server.js
$(awk 'BEGIN { for (i = 0; i < 4000; i++) print "/usr/bin/some-other-process --with-a-long-argument " i }')" run --repo "$tmp/a" --repo "$tmp/b" >/dev/null 2>&1
[ ! -s "$tmp/log" ]; check 'N2 the running version is kept with a long process list' $?

git -C "$tmp/a" worktree add -q "$tmp/wt" -b wt; echo 'nodejs 18.20.0' > "$tmp/wt/.tool-versions"
: > "$tmp/log"; run --repo "$tmp/a" --repo "$tmp/b" >/dev/null
[ ! -s "$tmp/log" ]; check 'N3 a version pinned only by a live worktree is kept' $?
git -C "$tmp/a" worktree remove --force "$tmp/wt"

mkdir "$tmp/nobin"; ln -s "$(command -v dirname)" "$tmp/nobin/dirname"
out=$(PATH="$tmp/nobin:/usr/bin:/bin" /bin/bash "$here/prune-node-versions.sh" --repo "$tmp/a"); rc=$?
{ [ "$rc" = 0 ] && printf '%s\n' "$out" | grep -q skipped; }; check 'N4 no asdf prints skipped, exits 0' $?

: > "$tmp/log"; out=$(run --dry-run --repo "$tmp/a" --repo "$tmp/b")
{ [ ! -s "$tmp/log" ] && printf '%s\n' "$out" | grep -q 'would uninstall 18.20.0'; }; check '--dry-run lists and uninstalls nothing' $?

echo 'nodejs 22' > "$tmp/b/.tool-versions"
[ "$(run --keep-set --repo "$tmp/b" | paste -sd' ' -)" = '22.11.0 22.12.0' ]; check 'prefix pin 22 resolves to 22.12.0 and its previous' $?
mkdir "$tmp/empty"; mk "$tmp/empty/r"; : > "$tmp/log"
out=$(run --repo "$tmp/empty/r"); { [ ! -s "$tmp/log" ] && printf '%s\n' "$out" | grep -q 'no node pin'; }; check 'no pin anywhere: nothing is uninstalled' $?
# A pin committed before its install keeps the highest installed version below it (the pin-bump window).
FAKE_NODES='26.13.0 26.13.1'; echo 'nodejs 26.13.2' > "$tmp/b/.tool-versions"; : > "$tmp/log"
run --repo "$tmp/b" >/dev/null; [ ! -s "$tmp/log" ] || [ "$(cat "$tmp/log")" = 26.13.0 ]; check 'uninstalled pin keeps the highest version below it' $?
[ "$(run --keep-set --repo "$tmp/b")" = 26.13.1 ]; check 'uninstalled pin: keep set is 26.13.1' $?
# The daily automation PATH has the stock macOS sort, which rejects -V: a fake sort that does so must not matter.
printf '#!/usr/bin/env bash\nfor a in "$@"; do case "$a" in *V*) echo "sort: illegal option -V" >&2; exit 2;; esac; done\nexec /usr/bin/sort "$@"\n' > "$tmp/bin/sort"; chmod +x "$tmp/bin/sort"
FAKE_NODES='16.0.0 18.20.0 20.18.0'; echo 'nodejs 20.18.0' > "$tmp/b/.tool-versions"; : > "$tmp/log"; run --repo "$tmp/b" >/dev/null
[ "$(cat "$tmp/log")" = 16.0.0 ]; check 'works when sort rejects -V' $?
rm -f "$tmp/bin/sort"
# A pin in a subdirectory of the repo counts, even when the home file pins a newer version (#2907).
mk "$tmp/n"; mkdir -p "$tmp/n/web" "$tmp/n/a/b" "$tmp/n/x/node_modules/dep"
echo 'nodejs 26.13.1' > "$tmp/n/web/.tool-versions"; echo 'nodejs 24.5.0' > "$tmp/n/a/b/.tool-versions"
echo 'nodejs 18.20.0' > "$tmp/n/x/node_modules/dep/.tool-versions"
git -C "$tmp/n" add -f .
echo 'nodejs 26.15.1' > "$HOME/.tool-versions"
FAKE_NODES='16.0.0 18.20.0 24.5.0 26.13.1 26.14.0 26.15.1'; : > "$tmp/log"
[ "$(run --keep-set --repo "$tmp/n" | paste -sd' ' -)" = '18.20.0 24.5.0 26.13.1 26.14.0 26.15.1' ]; check 'subdirectory pins are in the keep set' $?
run --repo "$tmp/n" >/dev/null
[ "$(cat "$tmp/log")" = 16.0.0 ]; check 'subdirectory pins stay, the unpinned older version is uninstalled' $?
# Without the a/b pin, 18.20.0 is pinned only inside node_modules, which does not count.
git -C "$tmp/n" rm -qf a/b/.tool-versions; : > "$tmp/log"; run --repo "$tmp/n" >/dev/null
[ "$(paste -sd' ' - < "$tmp/log")" = '16.0.0 18.20.0' ]; check 'a pin inside node_modules does not count' $?
# A subdirectory pin that only a live worktree has.
git -C "$tmp/n" worktree add -q "$tmp/nwt" -b nwt; mkdir "$tmp/nwt/web"; echo 'nodejs 18.20.0' > "$tmp/nwt/web/.tool-versions"; git -C "$tmp/nwt" add .
: > "$tmp/log"; run --repo "$tmp/n" >/dev/null
[ ! -s "$tmp/log" ]; check 'a subdirectory pin of a live worktree is kept' $?
rm -f "$HOME/.tool-versions"

# wrap-up.sh --daily passes direct git checkouts under ORCA_RH_DIR (default $HOME/orca-rh) to prune-node-versions.sh (#3298).
wu="$tmp/wrap-up-rh"
mkdir -p "$wu/bin" "$wu/home" "$wu/state" "$wu/logs" "$wu/agent-state" "$wu/scripts" "$wu/orca-rh"
printf 'coordinator other-host\n' > "$wu/agent-state/coordinator.conf"
printf '#!/usr/bin/env bash\nexit 0\n' > "$wu/noop.sh"
cat > "$wu/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'status --json') echo '{"ok":true,"result":{"runtime":{"state":"ready"}}}' ;;
  'repo list --json') cat "$FAKE_REPOS_JSON" ;;
  *) echo '{"ok":true,"result":{"workers":[],"worktrees":[],"terminals":[],"page":{"hasMore":false}}}' ;;
esac
FAKE
for tool in brew bun; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$wu/bin/$tool"
done
ln -s "$here/lib" "$wu/scripts/lib"
ln -s "$here/wrap-up.sh" "$wu/scripts/wrap-up.sh"
cat > "$wu/scripts/prune-node-versions.sh" <<FAKE
#!/usr/bin/env bash
printf '%s\n' "\$@" > "\$FAKE_PRUNE_ARGS"
exec "$here/prune-node-versions.sh" "\$@"
FAKE
chmod +x "$wu/noop.sh" "$wu/bin/"* "$wu/scripts/prune-node-versions.sh"

# Project repo in daily_repos (via orca repo list), plus checkouts under ORCA_RH_DIR.
mk "$wu/proj"
mkdir -p "$wu/proj/.agents"
: > "$wu/proj/.agents/head-checks.conf"
echo 'nodejs 22.12.0' > "$wu/proj/.tool-versions"
git -C "$wu/proj" add .tool-versions

mk "$wu/orca-rh/remote-app"
mkdir -p "$wu/orca-rh/remote-app/web"
echo 'nodejs 26.13.1' > "$wu/orca-rh/remote-app/web/.tool-versions"
git -C "$wu/orca-rh/remote-app" add web/.tool-versions

# A git worktree under ORCA_RH_DIR has a .git file (not a directory); it must also be detected.
mk "$wu/wt-origin"
git -C "$wu/wt-origin" worktree add -q "$wu/orca-rh/rh-wt" -b rh-wt
mkdir -p "$wu/orca-rh/rh-wt/web"
echo 'nodejs 24.5.0' > "$wu/orca-rh/rh-wt/web/.tool-versions"
git -C "$wu/orca-rh/rh-wt" add web/.tool-versions

# A checkout present in both daily_repos and ORCA_RH_DIR must not be passed twice.
mk "$wu/orca-rh/dup"
mkdir -p "$wu/orca-rh/dup/.agents"
: > "$wu/orca-rh/dup/.agents/head-checks.conf"

# Non-git directory and regular file under ORCA_RH_DIR must be skipped.
mkdir -p "$wu/orca-rh/not-a-git-dir"
: > "$wu/orca-rh/plain.lock"

jq -n --arg a "$wu/proj" --arg b "$wu/orca-rh/dup" \
  '{ok:true,result:{repos:[{path:$a,kind:"git"},{path:$b,kind:"git"}]}}' > "$wu/repos.json"

run_wrap_up_daily() {
  local rh_mode=$1 rh_val=${2:-} repos_json=$3
  : > "$tmp/log"
  : > "$wu/prune-args.log"
  (
    export PATH="$wu/bin:$tmp/bin:$PATH"
    export HOME="$wu/home"
    export FAKE_REPOS_JSON="$repos_json"
    export FAKE_PRUNE_ARGS="$wu/prune-args.log"
    export WRAP_UP_ORCA_APP_BIN="$wu/bin"
    export WRAP_UP_EXTRA_BIN=''
    export WRAP_UP_WORKSPACES_ROOT="$wu/workspaces"
    export AGENT_STATE_DIR="$wu/agent-state"
    export BOARD_DONE_COORDINATOR_CONF="$wu/agent-state/coordinator.conf"
    export WRAP_UP_SCHEDULED_LOAD_CMD='echo 0.1'
    export WRAP_UP_SCHEDULED_CORES_CMD='echo 4'
    export WRAP_UP_SCHEDULED_WRAP_UP="$wu/noop.sh"
    export WRAP_UP_WEEKLY_CLEAN="$wu/noop.sh"
    export WRAP_UP_NEXT_PRUNE="$wu/noop.sh"
    export WRAP_UP_GIT_CLEAR="$wu/noop.sh"
    export WRAP_UP_LOW_DISK_GB=0
    export WRAP_UP_STATE_DIR="$wu/state"
    export WRAP_UP_DAILY_LOG="$wu/logs/daily.log"
    unset WRAP_UP_ORCA_RH_ROOT
    if [ "$rh_mode" = set ]; then
      export ORCA_RH_DIR="$rh_val"
    else
      unset ORCA_RH_DIR
    fi
    bash "$wu/scripts/wrap-up.sh" --daily >/dev/null 2>&1
  )
}

repo_arg_count() {
  awk -v p="$1" 'prev == "--repo" && $0 == p { c++ } { prev = $0 } END { print c + 0 }' "$wu/prune-args.log"
}

FAKE_NODES='16.0.0 18.20.0 22.12.0 24.5.0 26.13.0 26.13.1' run_wrap_up_daily set "$wu/orca-rh" "$wu/repos.json"; rc=$?
[ "$rc" = 0 ]; check 'wrap-up --daily exits 0 with ORCA_RH_DIR checkouts' $?
[ "$(repo_arg_count "$wu/orca-rh/remote-app")" = 1 ]; check 'wrap-up --daily passes ORCA_RH_DIR git checkout via --repo' $?
[ "$(repo_arg_count "$wu/orca-rh/rh-wt")" = 1 ]; check 'wrap-up --daily passes ORCA_RH_DIR git worktree via --repo' $?
[ "$(repo_arg_count "$wu/orca-rh/dup")" = 1 ]; check 'wrap-up --daily does not duplicate checkout already in daily_repos' $?
! grep -Fq 'not-a-git-dir' "$wu/prune-args.log" && ! grep -Fq 'plain.lock' "$wu/prune-args.log"; check 'wrap-up --daily skips non-git dirs and files in ORCA_RH_DIR' $?
[ "$(cat "$tmp/log")" = 16.0.0 ]; check 'wrap-up --daily protects web/.tool-versions pinned Node in ORCA_RH_DIR checkout' $?

# Default path ($HOME/orca-rh) when ORCA_RH_DIR is unset and daily_repos is empty.
mkdir -p "$wu/home/orca-rh"
mk "$wu/home/orca-rh/default-app"
mkdir -p "$wu/home/orca-rh/default-app/web"
echo 'nodejs 26.13.1' > "$wu/home/orca-rh/default-app/web/.tool-versions"
git -C "$wu/home/orca-rh/default-app" add web/.tool-versions
printf '{"ok":true,"result":{"repos":[]}}\n' > "$wu/repos-empty.json"
FAKE_NODES='16.0.0 26.13.0 26.13.1' run_wrap_up_daily unset '' "$wu/repos-empty.json"; rc=$?
[ "$rc" = 0 ] && [ "$(repo_arg_count "$wu/home/orca-rh/default-app")" = 1 ] && [ "$(cat "$tmp/log")" = 16.0.0 ]; check 'wrap-up --daily defaults to $HOME/orca-rh when ORCA_RH_DIR is unset' $?

# Negative path: missing ORCA_RH_DIR succeeds cleanly without error.
FAKE_NODES='16.0.0 22.11.0 22.12.0' run_wrap_up_daily set "$wu/does-not-exist" "$wu/repos.json"; rc=$?
[ "$rc" = 0 ] && [ "$(cat "$tmp/log")" = 16.0.0 ]; check 'wrap-up --daily succeeds cleanly when ORCA_RH_DIR does not exist' $?

# Negative path: ORCA_RH_DIR with only non-git folders and files succeeds cleanly without error.
mkdir -p "$wu/non-git-only/scratch-dir"
: > "$wu/non-git-only/notes.txt"
FAKE_NODES='16.0.0 22.11.0 22.12.0' run_wrap_up_daily set "$wu/non-git-only" "$wu/repos.json"; rc=$?
[ "$rc" = 0 ] && ! grep -Fq 'scratch-dir' "$wu/prune-args.log" && ! grep -Fq 'notes.txt' "$wu/prune-args.log" && [ "$(cat "$tmp/log")" = 16.0.0 ]; check 'wrap-up --daily succeeds cleanly when ORCA_RH_DIR has only non-git folders' $?

[ "$fail" = 0 ] || { echo "$fail failed"; exit 1; }
echo "all $pass passed"
