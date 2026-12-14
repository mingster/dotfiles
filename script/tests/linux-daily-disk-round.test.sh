#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# Tests for linux-daily-disk-round.sh in a temp HOME with fake df, journalctl and hostname.
set -uo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
script="$root/script/linux-daily-disk-round.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home"
unset NODE_MODULES_STORE WRAP_UP_LOW_DISK_GB LINUX_ROUND_BIG_LOG_KB AGENT_STATE_DIR BOARD_DONE_COORDINATOR_CONF WRAP_UP_STATE_DIR XDG_STATE_HOME
mkdir -p "$tmp/bin" "$HOME/.orca/logs"
export PATH="$tmp/bin:/usr/bin:/bin"
printf '#!/bin/sh\necho "$*" >>"%s/journal.log"\n' "$tmp" >"$tmp/bin/journalctl"
printf '#!/bin/sh\necho testlinux\n' >"$tmp/bin/hostname"
printf '#!/bin/sh\nprintf "h\\nfs 1 1 %%s 1%%%% /\\n" "${FAKE_FREE_KB:-10485760}"\n' >"$tmp/bin/df"
chmod +x "$tmp/bin/"*

pass=0 fail=0
check() {
  local desc=$1
  shift
  if "$@"; then pass=$((pass + 1)); echo "ok   $desc"; else fail=$((fail + 1)); echo "FAIL $desc"; fi
}
has() { grep -q -- "$2" <<<"$1"; }
managed_bun() { mkdir -p "$HOME/.bun/bin"; printf '#!/bin/sh\nexit %s\n' "$1" >"$HOME/.bun/bin/bun"; chmod +x "$HOME/.bun/bin/bun"; }
backup() { mkdir -p "$1/bin"; echo x >"$1/bin/bun"; find "$1" -exec touch -t 202001010000 {} +; }

old=$HOME/.bun-old
backup "$old"
out=$(bash "$script" --apply)
check 'missing managed bun keeps the backup' test -d "$old"
check 'missing managed bun says why' has "$out" 'version failed, backups kept'
managed_bun 1
bash "$script" --apply >/dev/null
check 'failing managed bun keeps the backup' test -d "$old"

managed_bun 0
: >"$tmp/journal.log"
printf 'x%.0s' $(seq 1 3000) >"$HOME/.orca/logs/big.log"
echo x >"$HOME/.orca/logs/gone.log.1"; touch -t 202001010000 "$HOME/.orca/logs/gone.log.1"
dry=$(LINUX_ROUND_BIG_LOG_KB=1 bash "$script")
check 'dry run changes nothing' test -d "$old" -a -f "$HOME/.orca/logs/big.log" -a -f "$HOME/.orca/logs/gone.log.1" -a ! -s "$tmp/journal.log"
check 'dry run lists the backup' has "$dry" "would remove $old"

fresh=$HOME/.bun-fresh
mkdir -p "$fresh"
used=$HOME/.bun-used
backup "$used"
printf '#!/bin/sh\nexit 0\n' >"$used/bin/bun"; chmod +x "$used/bin/bun"; touch -t 202001010000 "$used/bin/bun"
ln -sf "$used/bin/bun" "$HOME/.bun/bin/bun"
ln -s "$fresh" "$HOME/.bun-link"
rc=0
out=$(LINUX_ROUND_BIG_LOG_KB=1 bash "$script" --apply) || rc=$?
check 'apply exits 0' test "$rc" -eq 0
check 'stale backup is removed' test ! -e "$old"
check 'recent copy stays' test -d "$fresh"
check 'copy the managed bun links into stays' test -d "$used"
check 'link stays' test -L "$HOME/.bun-link"
check 'big log is rotated' test -f "$HOME/.orca/logs/big.log.1" -a ! -e "$HOME/.orca/logs/big.log"
check 'old rotated log is removed' test ! -e "$HOME/.orca/logs/gone.log.1"
check 'journal is vacuumed to 500M' grep -qx -- '--user --vacuum-size=500M' "$tmp/journal.log"
check 'LOW_DISK line under 100 GB' grep -qx 'LOW_DISK host=testlinux free_gb=10 threshold_gb=100' <<<"$out"
out=$(FAKE_FREE_KB=209715200 bash "$script" --apply)
check 'no LOW_DISK line above the threshold' bash -c '! grep -q LOW_DISK <<<"$1"' _ "$out"

printf '#!/bin/sh\nexit 1\n' >"$tmp/bin/journalctl"
rc=0; bash "$script" --apply >/dev/null || rc=$?
check 'failed vacuum fails the round' test "$rc" -eq 1
rc=0; bash "$script" --bogus >/dev/null 2>&1 || rc=$?
check 'unknown option is rejected' test "$rc" -eq 2


# #2592: the round starts with the checkout sync. A throwaway origin with an agent-state clone one change behind.
export GIT_CONFIG_GLOBAL="$tmp/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name t
git config --global user.email t@example.invalid
git init -q --bare "$tmp/origin.git"
git -C "$tmp/origin.git" symbolic-ref HEAD refs/heads/main
git clone -q "$tmp/origin.git" "$tmp/writer" 2>/dev/null
git -C "$tmp/writer" checkout -q -b main 2>/dev/null
publish() { echo "$1" >"$tmp/writer/file"; git -C "$tmp/writer" add file; git -C "$tmp/writer" commit -qm "$1"; git -C "$tmp/writer" push -q origin main; }
publish one
git clone -q "$tmp/origin.git" "$HOME/agent-state"
publish two
printf '#!/bin/sh\nexit 0\n' >"$tmp/bin/journalctl"
bash "$script" >/dev/null
check 'dry run does not move agent-state' grep -qx one "$HOME/agent-state/file"
rc=0; bash "$script" --apply >/dev/null || rc=$?
check 'apply fast forwards agent-state' test "$rc" -eq 0 -a "$(cat "$HOME/agent-state/file")" = two
echo local-edit >"$HOME/agent-state/file"
rc=0; out=$(bash "$script" --apply) || rc=$?
check 'a dirty agent-state is deferred, first round passes' test "$rc" -eq 0 -a "$(cat "$HOME/agent-state/file")" = local-edit
check 'the deferral is printed' has "$out" 'deferred agent-state dirty'
rc=0; bash "$script" --apply >/dev/null || rc=$?
check 'the second dirty round fails' test "$rc" -eq 1

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
