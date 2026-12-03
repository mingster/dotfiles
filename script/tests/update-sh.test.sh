#!/usr/bin/env bash
# mac/bin/update.sh and arch/bin/update.sh leave Orca, agy (antigravity casks) and brew bun to
# fleet-toolchain-check.sh, reinstall only casks still outdated after the upgrade, and never restart Orca.
# Every outside command is a stub that records its arguments.
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
. "$ROOT/script/tests/lib/asdf-pin.sh"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
check() { if [ "$2" = 0 ]; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; fi; }
ok() { "$@" >/dev/null 2>&1 && echo 0 || echo 1; }
no() { "$@" >/dev/null 2>&1 && echo 1 || echo 0; }

mkdir -p "$TMP/bin" "$TMP/home" "$TMP/apps/iTerm.app"
ln -s "$ROOT" "$TMP/home/dotfiles"
apps="$TMP/apps"

for cmd in yay mas softwareupdate pgrep pkill osascript open nohup setsid; do
  # shellcheck disable=SC2016 # $* and $CALLS expand in the stub, not here
  printf '#!/bin/sh\necho "%s $*" >>"$CALLS"\n' "$cmd" >"$TMP/bin/$cmd"
done
cat >"$TMP/bin/brew" <<'STUB'
#!/bin/sh
echo "brew $*" >>"$CALLS"
case "$1 $2" in
  "outdated --formula")
    [ -z "$FAIL_OUTDATED" ] || exit 1
    printf 'git\nbun\n' ;;
  "outdated --cask")
    [ -z "$FAIL_OUTDATED" ] || exit 1
    if [ -f "$STATE/cask-upgraded" ]; then
      [ -z "$FAIL_RELIST" ] || exit 1
      [ -z "$STILL_OUTDATED" ] || echo iterm2
    else
      printf 'orca\nstablyai/orca/orca\nantigravity\nantigravity-ide\niterm2\n'
    fi ;;
  "upgrade --cask") touch "$STATE/cask-upgraded" ;;
  "info --cask") echo '{"casks":[{"artifacts":[{"app":["iTerm.app"]}]}]}' ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/"*

# run <mac|arch> [env assignments...] [-- script args...]: fresh state, then output in $out, stderr in $err.
n=0
run() {
  local os=$1; shift
  n=$((n+1)); STATE="$TMP/s$n"; mkdir -p "$STATE"; CALLS="$STATE/calls"; : >"$CALLS"
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "${1:-}" != -- ] || shift
  env HOME="$TMP/home" PATH="$TMP/bin:$PATH" APP_PATH_DIRS="$apps" CALLS="$CALLS" STATE="$STATE" "${envs[@]}" \
    bash "$ROOT/$os/bin/update.sh" "$@" >"$STATE/out" 2>"$STATE/err"
  out="$STATE/out"; err="$STATE/err"
}

run mac
check "1 mac upgrades formula git only (no bun)" "$(ok grep -qx 'brew upgrade --formula git' "$CALLS")"
check "1 mac upgrades cask iterm2 only" "$(ok grep -qx 'brew upgrade --cask --greedy iterm2' "$CALLS")"
check "1 mac makes exactly two brew upgrade calls" "$([ "$(grep -c '^brew upgrade' "$CALLS")" = 2 ] && echo 0 || echo 1)"
check "1 mac never names orca, antigravity or bun in an upgrade" "$(no grep -E '^brew upgrade.*(orca|antigravity|bun)' "$CALLS")"
check "2 mac has no bare brew upgrade --greedy" "$(no grep -qx 'brew upgrade --greedy' "$CALLS")"
check "3 mac clean upgrade reinstalls no cask" "$(no grep -q '^brew install --cask' "$CALLS")"
check "5 mac calls no osascript, pkill, open, nohup or pgrep" "$(no grep -E '^(osascript|pkill|open|nohup|pgrep) ' "$CALLS")"
check "8 mac output names fleet-toolchain-check.sh --apply" "$(ok grep -qF 'fleet-toolchain-check.sh --apply' "$out")"
check "8 mac output names --update-agy" "$(ok grep -qF -- '--update-agy' "$out")"

run mac STILL_OUTDATED=1
check "4 mac reinstalls exactly the cask still outdated" \
  "$([ "$(grep '^brew install --cask' "$CALLS")" = "brew install --cask --force --appdir=$apps iterm2" ] && echo 0 || echo 1)"

run mac FAIL_OUTDATED=1
check "6 mac makes no brew upgrade when outdated fails" "$(no grep -q '^brew upgrade' "$CALLS")"
check "6 mac reports the formula listing failure" "$(ok grep -qx 'update.sh: brew outdated --formula failed; no formulae upgraded' "$err")"
check "6 mac reports the cask listing failure" "$(ok grep -qx 'update.sh: brew outdated --cask failed; no casks upgraded' "$err")"
check "6 mac still runs softwareupdate" "$(ok grep -qx 'softwareupdate --all --install --force' "$CALLS")"

run mac FAIL_RELIST=1
check "6b mac reports a failed listing after the upgrade" \
  "$(ok grep -qx 'update.sh: brew outdated --cask failed after the upgrade; no casks reinstalled' "$err")"
check "6b mac reinstalls nothing when that listing fails" "$(no grep -q '^brew install --cask' "$CALLS")"
check "6b mac still runs softwareupdate" "$(ok grep -qx 'softwareupdate --all --install --force' "$CALLS")"

run arch -- --noconfirm
check "7 arch runs yay with Orca ignored" "$([ "$(grep '^yay' "$CALLS")" = "yay -Syu --ignore stably-orca-bin --noconfirm" ] && echo 0 || echo 1)"
check "7 arch calls no pkill, pgrep or setsid" "$(no grep -E '^(pkill|pgrep|setsid) ' "$CALLS")"
check "8 arch output names fleet-toolchain-check.sh --apply" "$(ok grep -qF 'fleet-toolchain-check.sh --apply' "$out")"
check "8 arch output names --update-agy" "$(ok grep -qF -- '--update-agy' "$out")"

echo "update-sh: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
