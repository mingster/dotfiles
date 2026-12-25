#!/usr/bin/env bash
# #2972: what wrap-up.sh --daily adds for disk space. The shared node_modules store is pruned at the start of the round, also when
# the round then stops at Orca, and the output cleaner gets the main checkout root. The rest of wrap-up.sh is covered by
# script/wrap-up.test.sh and the other wrap-up-*.test.sh files. Fake orca, brew, bun and children; never the real HOME.
set -euo pipefail
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
root=$(cd "$(dirname "$0")/../.." && pwd -P)
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
# A detached weekly cleanup can still write here, so a failed remove is retried, never fatal.
trap 'chmod -R u+w "$tmp" 2>/dev/null; for _ in 1 2 3 4 5; do rm -rf "$tmp" 2>/dev/null && break; sleep 1; done' EXIT
mkdir -p "$tmp/bin" "$tmp/home/Library/Logs" "$tmp/state" "$tmp/one/.agents"
: > "$tmp/one/.agents/head-checks.conf"
cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'status --json') printf '{"ok":true,"result":{"runtime":{"state":"%s"}}}\n' "${FAKE_ORCA_STATE:-ready}" ;;
  'repo list --json') printf '{"ok":true,"result":{"repos":[{"path":"%s/one","kind":"git"}]}}\n' "$FAKE_DIR" ;;
  *) echo '{"ok":true,"result":{}}' ;;
esac
FAKE
printf '#!/usr/bin/env bash\nprintf "p1\\nn/\\n"\n[ -z "${FAKE_LSOF_SLEEP:-}" ] || sleep "$FAKE_LSOF_SLEEP"\n' > "$tmp/bin/lsof"
for tool in brew bun; do printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/$tool"; done
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/noop.sh"
printf '#!/usr/bin/env bash\necho "$* projects=${WRAP_UP_PROJECTS_ROOT:-}" > "$FAKE_DIR/next-args"\n' > "$tmp/next.sh"
chmod +x "$tmp/bin/"* "$tmp/noop.sh" "$tmp/next.sh"

unset NODE_MODULES_STORE NODE_MODULES_STORE_RETIRED_MINUTES NM_STORE_LSOF WRAP_UP_PROJECTS_ROOT WRAP_UP_NEXT_ROOT
export FAKE_DIR="$tmp" PATH="$tmp/bin:$PATH" HOME="$tmp/home" ORCA_CLI_COMMAND="$tmp/bin/orca" ORCA_TERMINAL_HANDLE=t-own
export WRAP_UP_STATE_DIR="$tmp/state" WRAP_UP_DAILY_LOG="$tmp/round.log" WRAP_UP_EXTRA_BIN='' WRAP_UP_ORCA_APP_BIN="$tmp/no-app"
export WRAP_UP_WORKSPACES_ROOT="$tmp/workspaces" AGENT_STATE_DIR="$tmp/agent-state" WRAP_UP_LOW_DISK_GB=0
export WRAP_UP_SCHEDULED_LOAD_CMD='echo 0.1' WRAP_UP_SCHEDULED_CORES_CMD='echo 4'
export WRAP_UP_SCHEDULED_WRAP_UP="$tmp/noop.sh" WRAP_UP_NEXT_PRUNE="$tmp/next.sh" WRAP_UP_WEEKLY_CLEAN="$tmp/noop.sh"

passed=0; failed=0
check() { if "${@:2}"; then passed=$((passed+1)); else printf 'FAIL %s\n' "$1"; failed=$((failed+1)); cat "$tmp/output" "$tmp/round.log" "$tmp/round-detail.log" 2>/dev/null || true; fi; }
daily() { rm -f "$tmp/state/"*; : > "$tmp/round.log"; : > "$tmp/round-detail.log"; bash "$root/script/wrap-up.sh" --daily "$@" > "$tmp/output" 2>&1 || true; }
ago() { local at=$(($(date +%s) - $1 * 60)); touch -t "$(date -r "$at" +%Y%m%d%H%M.%S 2>/dev/null || date -d "@$at" +%Y%m%d%H%M.%S)" "$2"; }

store="$HOME/.node-modules-store"
newest=111111111111111111111111 used=222222222222222222222222 unused=333333333333333333333333
fixture() {
  chmod -R u+w "$store" 2>/dev/null || true; rm -rf "$store" "$tmp/workspaces"
  mkdir -p "$store/retired/old/node_modules/pkg" "$store/retired/new" "$store/app-web/$newest" "$store/app-web/$used" "$store/app-web/$unused"
  mkdir -p "$tmp/workspaces/app/feature/web/node_modules"
  echo "app-web/$used" > "$tmp/workspaces/app/feature/web/node_modules/.node-modules-store-key"
  echo x > "$store/retired/old/node_modules/pkg/f"; chmod -R a-w "$store/retired/old/node_modules"
  ago 20 "$store/retired/old"; ago 60 "$store/app-web/$newest"; ago 120 "$store/app-web/$used"; ago 90 "$store/app-web/$unused"
}
pruned() { [ ! -e "$store/retired/old" ] && [ ! -e "$store/app-web/$unused" ]; }
kept() { [ -d "$store/retired/new" ] && [ -d "$store/app-web/$newest" ] && [ -d "$store/app-web/$used" ]; }

fixture; FAKE_ORCA_STATE=starting daily
check 'the round stopped at Orca' grep -Fq 'skip: Orca not ready' "$tmp/round.log"
check 'the store was pruned before that' pruned
check 'the used, newest and just retired entries stay' kept
check 'the detail log names what went' grep -Fq "store: remove $store/retired/old" "$tmp/round-detail.log"

fixture; daily --dry-run
check 'a dry run prunes nothing' test -d "$store/retired/old" -a -d "$store/app-web/$unused"
check 'a dry run lists the entry' grep -Fq "store: would remove $store/app-web/$unused" "$tmp/output"

fixture; FAKE_LSOF_SLEEP=30 WRAP_UP_STORE_PRUNE_LIMIT=1 daily
check 'a prune out of time is deferred and the round goes on' grep -Eq 'round ok.*store prune: timed out' "$tmp/round.log"

chmod -R u+w "$store"; rm -rf "$store"; daily
check 'a host with no store is fine' grep -Fq 'round ok' "$tmp/round.log"
check 'the output cleaner gets ~/projects' grep -Fqx -- "--apply $tmp/workspaces projects=$HOME/projects" "$tmp/next-args"
WRAP_UP_PROJECTS_ROOT="$tmp/my projects" daily
check 'or the root the caller set' grep -Fqx -- "--apply $tmp/workspaces projects=$tmp/my projects" "$tmp/next-args"

echo "wrap-up: $passed passed, $failed failed"
[ "$failed" = 0 ]
