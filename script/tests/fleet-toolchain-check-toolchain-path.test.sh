#!/usr/bin/env bash
# fleet-toolchain-check.sh toolchain drift (#2588), with stubbed hosts and tools (no network, no real Orca):
# the host running the script is checked, brew bun is removed only when ~/.bun/bin/bun runs, ~/.bun/bin missing from the
# non-login PATH and /usr/bin/node ahead of asdf are reported exactly, and --drift never mutates the host.
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
. "$here/tests/lib/asdf-pin.sh"

# A temp HOME, stub ps, launchctl and kill, and no real Orca.app, as in fleet-toolchain-check.test.sh.
mkdir -p "$tmp/home/.bun/bin" "$tmp/state" "$tmp/ws-empty" "$tmp/store-empty" "$tmp/no-apps" "$tmp/safe-bin" "$tmp/log"
export HOME="$tmp/home" APP_PATH_DIRS="$tmp/no-apps" FLEET_ORCA_APP="$tmp/no-apps/Orca.app"
export FLEET_ORCA_SUPPORT_DIR="$tmp/safe-orca/support" FLEET_ORCA_REMOTE_DIR="$tmp/safe-orca/remote"
printf '#!/usr/bin/env bash\necho "    1     0 /sbin/launchd"\n' > "$tmp/safe-bin/ps"
printf '#!/usr/bin/env bash\necho "PID Status Label"\n' > "$tmp/safe-bin/launchctl"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/safe-bin/kill"
chmod +x "$tmp/safe-bin"/*
export FLEET_PROBE_OS=Linux FLEET_PROBE_PS_CMD="$tmp/safe-bin/ps" \
  FLEET_PROBE_LAUNCHCTL_CMD="$tmp/safe-bin/launchctl" FLEET_PROBE_KILL_CMD="$tmp/safe-bin/kill"
export FLEET_DRIFT_WORKSPACES="$tmp/ws-empty" NODE_MODULES_STORE="$tmp/store-empty"
unset FLEET_ISSUE_REPO WRAP_UP_ISSUE_REPO
printf 'coordinator coord-a\n' > "$tmp/state/coordinator.conf"
export AGENT_STATE_DIR="$tmp/state"
printf '%s\n' '{"hosts":["worker-a"],"repos":[]}' > "$tmp/fleet-peer.json"
printf '%s\n' '{"hosts":[],"repos":[]}' > "$tmp/fleet-local.json"
export DOTFILES_DIR="$(cd "$here/.." && pwd)"
export FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 FLEET_TOOLCHAIN_LATEST_BUN=1.4.4 \
  FLEET_TOOLCHAIN_LATEST_NODE=24.22.1 FLEET_TOOLCHAIN_LATEST_PYTHON3=3.15.2
export FLEET_TOOLCHAIN_RUN="$tmp/ssh-unused"
printf '#!/usr/bin/env bash\nexit 255\n' > "$tmp/ssh-unused"; chmod +x "$tmp/ssh-unused"

pass=0; fail=0
check() { if [ "$2" = 0 ]; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; fi; }
has_line() { grep -Fxq -- "$1" <<<"$2"; } # <line> <output>: the output has exactly this whole line

base_tools='"git":"2.56.0","gh":"2.103.3","jq":"1.8.2","python3":"3.15.2","shellcheck":"0.11.0","claude":"2.1.319","agent":"2026.11.05-86047df","agy":"1.5.3","grok":"0.1.0"'
# A bin dir whose `hostname -s` prints <name>, first on PATH
host_bin() { # <name>
  mkdir -p "$tmp/bin-$1"
  printf '#!/usr/bin/env bash\necho %s\n' "$1" > "$tmp/bin-$1/hostname"; chmod +x "$tmp/bin-$1/hostname"
  echo "$tmp/bin-$1"
}

# 1. The local host is checked even when the fleet config leaves it out (#2588). peer-x runs the script, worker-a is the only peer listed.
bin=$(host_bin peer-x)
out=$(PATH="$bin:$PATH" FLEET_PULL_CONFIG="$tmp/fleet-peer.json" \
  FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}, \"peer-x\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"drift\": [\"drift_node_path /usr/bin/node\"]}}" \
  "$here/fleet-toolchain-check.sh" --drift 2>&1)
has_line 'fleet-toolchain-check: peer-x first node on PATH is not from asdf: /usr/bin/node' "$out"
check "local host peer-x is checked though the fleet config omits it" $?

# 2. drift_brew_bun dry run: exact report line, and --drift never runs brew uninstall
bin_c=$(host_bin coord-a)
brew_log="$tmp/log/brew-drift.log"; : > "$brew_log"
printf '#!/usr/bin/env bash\necho "brew $*" >> "%s"\n[ "$*" = "list --formula bun" ] && exit 0\nexit 0\n' "$brew_log" > "$bin_c/brew"; chmod +x "$bin_c/brew"
printf '#!/bin/sh\necho "1.4.4"\n' > "$tmp/home/.bun/bin/bun"; chmod +x "$tmp/home/.bun/bin/bun"
out=$(PATH="$bin_c:$PATH" FLEET_PULL_CONFIG="$tmp/fleet-local.json" FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"drift\": [\"drift_brew_bun\"]}}" \
  "$here/fleet-toolchain-check.sh" --drift 2>&1)
has_line 'fleet-toolchain-check: coord-a bun is installed by brew; it belongs in ~/.bun' "$out"; check "--drift reports brew bun with the exact line" $?
check "--drift without --apply never runs brew uninstall" "$(grep -q 'uninstall' "$brew_log" && echo 1 || echo 0)"

# 3. ~/.bun/bin missing from the non-login PATH: exact report line (the peer's probe gives drift_bun_path)
out=$(PATH="$bin_c:$PATH" FLEET_PULL_CONFIG="$tmp/fleet-peer.json" FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}, \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"drift\": [\"drift_bun_path\"]}}" \
  "$here/fleet-toolchain-check.sh" --drift 2>&1)
has_line 'fleet-toolchain-check: worker-a ~/.bun/bin is not on the PATH of a non-login shell' "$out"; check "--drift reports missing ~/.bun/bin on a peer with the exact line" $?

# 4. --apply: brew bun is removed only when ~/.bun/bin/bun runs. coord-a is this host, so the apply runs here with stub tools.
fake_dot="$tmp/fake-dotfiles"; mkdir -p "$fake_dot/script"
printf '#!/usr/bin/env bash\necho "bootstrap-asdf-tools $*" >> "%s"\n' "$tmp/log/apply.log" > "$fake_dot/script/bootstrap-asdf-tools.sh"; chmod +x "$fake_dot/script/bootstrap-asdf-tools.sh"
cp "$here/fleet-toolchain-check.sh" "$fake_dot/script/"; mkdir -p "$fake_dot/script/lib"; cp "$here/lib/find-orca-dir.sh" "$here/lib/app-path.sh" "$here/lib/orca-daemon.sh" "$fake_dot/script/lib/"
printf '#!/usr/bin/env bash\n[ "${1:-}" = -m ] && { echo arm64; exit 0; }\nexec /usr/bin/uname "$@"\n' > "$bin_c/uname"; chmod +x "$bin_c/uname"
apply_log="$tmp/log/apply-brew.log"
run_apply() { # <extra args...>: --apply on this coord-a host with the stub brew and the managed bun in $HOME
  : > "$apply_log"; : > "$brew_log"
  PATH="$bin_c:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$bin_c:/usr/bin:/bin" FLEET_ORCA_APP_BIN="$bin_c" \
    DOTFILES_DIR="$fake_dot" FLEET_PULL_CONFIG="$tmp/fleet-local.json" \
    FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"drift\": [\"drift_brew_bun\"]}}" \
    "$fake_dot/script/fleet-toolchain-check.sh" "$@" 2>&1
}
out=$(run_apply --apply)
has_line 'fleet-toolchain-check: coord-a apply: brew bun removed; ~/.bun/bin/bun is the bun source' "$out"; check "--apply removes brew bun when ~/.bun/bin/bun runs" $?
grep -qx 'brew uninstall bun' "$brew_log"; check "--apply runs plain brew uninstall bun" $?
check "--apply never passes --force to brew" "$(grep -q -- '--force' "$brew_log" && echo 1 || echo 0)"

# 5. ~/.bun/bin/bun missing: brew bun kept, no uninstall, and the run names it as left for the owner
rm -f "$tmp/home/.bun/bin/bun"
out=$(run_apply --apply)
has_line 'fleet-toolchain-check: coord-a apply: brew bun kept, ~/.bun/bin/bun is missing or does not run' "$out"; check "--apply keeps brew bun when ~/.bun/bin/bun is missing" $?
check "--apply runs no brew uninstall without a managed bun" "$(grep -q 'uninstall' "$brew_log" && echo 1 || echo 0)"
grep -qF 'coord-a brew bun kept, ~/.bun/bin/bun is missing or does not run' <<<"$(tail -1 <<<"$out")"; check "--apply names the kept brew bun on the closing line" $?

# 5b. brew list fails (a transient error) while bun is still in the Cellar: the uninstall still runs (#2588 review)
mkdir -p "$tmp/prefix/Cellar/bun"
printf '#!/usr/bin/env bash\necho "brew $*" >> "%s"\n[ "$*" = "--prefix" ] && { echo "%s"; exit 0; }\n[ "$*" = "uninstall bun" ] && exit 0\nexit 1\n' "$brew_log" "$tmp/prefix" > "$bin_c/brew"; chmod +x "$bin_c/brew"
printf '#!/bin/sh\necho "1.4.4"\n' > "$tmp/home/.bun/bin/bun"; chmod +x "$tmp/home/.bun/bin/bun"
out=$(run_apply --apply)
has_line 'fleet-toolchain-check: coord-a apply: brew bun removed; ~/.bun/bin/bun is the bun source' "$out"; check "--apply removes brew bun when brew list fails but the Cellar still has bun" $?
grep -qx 'brew uninstall bun' "$brew_log"; check "--apply runs brew uninstall bun when only the Cellar shows it" $?

# 6. ~/.bun/bin/bun present but broken: same skip
printf '#!/bin/sh\nexit 1\n' > "$tmp/home/.bun/bin/bun"; chmod +x "$tmp/home/.bun/bin/bun"
out=$(run_apply --apply)
has_line 'fleet-toolchain-check: coord-a apply: brew bun kept, ~/.bun/bin/bun is missing or does not run' "$out"; check "--apply keeps brew bun when ~/.bun/bin/bun fails to run" $?
check "--apply runs no brew uninstall when ~/.bun/bin/bun fails" "$(grep -q 'uninstall' "$brew_log" && echo 1 || echo 0)"

echo "fleet-toolchain-check-toolchain-path: $pass passed, $fail failed"
[ "$fail" = 0 ]
