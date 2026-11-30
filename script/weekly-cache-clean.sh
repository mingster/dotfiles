#!/usr/bin/env bash
# Weekly npm, npx and Playwright cache cleanup (#2215 5A). wrap-up.sh --daily calls it; it acts only when the per host stamp
# is 7 or more days old, so a missed day runs next time. The last output line is the summary for the round log.
# Usage: weekly-cache-clean.sh [--apply|--dry-run]    Details: docs/agents/fleet-install.md
set -uo pipefail

dry=0
case "${1:-}" in
  ''|--apply) ;;
  --dry-run) dry=1 ;;
  *) echo 'Usage: weekly-cache-clean.sh [--apply|--dry-run]' >&2; exit 2 ;;
esac

state=${WRAP_UP_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team}
stamp=$state/weekly-cache-clean.stamp
npm_cache=$HOME/.npm
case "$(uname -s)" in
  Darwin) pw_cache=$HOME/Library/Caches/ms-playwright ;;
  *) pw_cache=$HOME/.cache/ms-playwright ;;
esac
export PATH="$PATH:$HOME/.asdf/shims"

now=$(date +%s)
last=$(cat "$stamp" 2>/dev/null)
case "$last" in ''|*[!0-9]*) last=0 ;; esac
if [ $((now - last)) -lt $((7 * 86400)) ]; then
  note="not due (last run $(((now - last) / 86400)) days ago)"
  [ "$dry" = 1 ] || { echo "weekly-cache-clean: $note"; exit 0; }
else
  note=due
fi
[ "$dry" = 0 ] || echo "dry run, nothing is removed; weekly step: $note"

cache_kb() { du -sck "$npm_cache" "$pw_cache" 2>/dev/null | awk 'END { print $1 + 0 }'; }
before=$(cache_kb)

# One command line per process. An unreadable list means nothing can be proven idle, so both parts are skipped.
procs=$(ps -axww -o command= 2>/dev/null) && ps_ok=1 || ps_ok=0

# npm sets its title to "npm ...", and a tool started by npx runs from the _npx folder, which is about to go.
npm_busy() {
  printf '%s\n' "$procs" | awk -v npx="$npm_cache/_npx/" '
    function tool(w) { sub(/.*\//, "", w); return w == "npm" || w == "npx" || w == "npm-cli.js" || w == "npx-cli.js" }
    tool($1) || tool($2) || index($1, npx) == 1 || index($2, npx) == 1 { print substr($0, 1, 120); found = 1; exit }
    END { exit !found }'
}
# A Playwright command, a test worker, or a browser started from the cache. Only launchers and flags may come before
# "playwright test", so a command that merely mentions it (an agent prompt) does not count.
playwright_busy() {
  printf '%s\n' "$procs" | awk -v cache="$pw_cache/" '
    index($0, cache) == 1 || $0 ~ /^[^ ]*node[^ ]* [^ ]*\/playwright(-core)?\/lib\// { print substr($0, 1, 120); found = 1; exit }
    { for (i = 1; i < NF; i++) {
        if (($i ~ /(^|\/)playwright(@[^\/]*)?$/ || $i ~ /\/playwright(-core)?\/cli\.js$/) &&
            $(i + 1) ~ /^(test|install|run-server|codegen|open)$/) { print substr($0, 1, 120); found = 1; exit }
        if ($i !~ /^-/ && $i !~ /(^|\/)(env|node|bun|bunx|npm|npx|pnpm|yarn|exec|x|run)$/) break
      } }
    END { exit !found }'
}

skipped=''
failed=0
skip() { echo "Skip $1: $2"; skipped="${skipped:+$skipped, }$1 skipped"; }
remove() { # <path>: a real folder inside one of the two caches, never a link
  case "$1" in "$npm_cache/_npx"|"$pw_cache"/?*) ;; *) return 1 ;; esac
  if [ -L "$1" ]; then echo "kept link $1"; return 0; fi
  [ -d "$1" ] || return 0
  if [ "$dry" = 1 ]; then echo "would remove $1 ($(du -sk "$1" 2>/dev/null | cut -f1) KB)"; return 0; fi
  echo "remove $1"
  rm -rf -- "$1"
}

clean_npm() {
  local who
  [ -d "$npm_cache" ] || return 0
  [ "$ps_ok" = 1 ] || { skip npm 'cannot list processes'; return; }
  if who=$(npm_busy); then skip npm "a process is running: $who"; return; fi
  if [ "$dry" = 1 ]; then
    echo "would run: npm cache clean --force --cache $npm_cache"
  elif command -v npm >/dev/null 2>&1; then
    (cd "$HOME" && npm cache clean --force --cache "$npm_cache") || { echo 'npm cache clean failed'; failed=1; return; }
  elif [ -d "$npm_cache/_cacache" ]; then
    skip npm 'npm is not on PATH'; return
  fi
  remove "$npm_cache/_npx" || { echo "could not remove $npm_cache/_npx"; failed=1; }
}

# Prints "<folder name>" for every browser revision the installed Playwright of each main checkout needs. Fails, with the
# reason on stdout, when that cannot be known for certain: then nothing is removed.
wanted_browsers() {
  local repos repo manifest dir json found=0
  repos=$(orca repo list --json 2>/dev/null | jq -er '.result.repos | map(select(.kind == "git") | .path) | .[]') \
    || { echo 'cannot read orca repo list'; return 1; }
  while IFS= read -r repo; do
    [ -d "$repo" ] || continue
    for manifest in "$repo"/package.json "$repo"/*/package.json "$repo"/*/*/package.json; do
      case "$manifest" in */node_modules/*) continue ;; esac
      [ -f "$manifest" ] || continue
      jq -e '[.dependencies, .devDependencies] | map(. // {} | keys[]) | any(test("^(@playwright/test|playwright(-core|-chromium|-firefox|-webkit)?)$"))' \
        "$manifest" >/dev/null 2>&1 || continue
      dir=${manifest%/package.json}
      compgen -G "$dir/node_modules/playwright*" >/dev/null || compgen -G "$dir/node_modules/@playwright/test" >/dev/null \
        || compgen -G "$repo/node_modules/playwright*" >/dev/null || compgen -G "$repo/node_modules/.bun/playwright*" >/dev/null \
        || { echo "Playwright is a dependency of $dir but not installed"; return 1; }
    done
    for json in "$repo"/{,*/,*/*/}node_modules/{,.bun/playwright-core@*/node_modules/}playwright-core/browsers.json; do
      [ -f "$json" ] || continue
      jq -er '.browsers[] | select(.name | test("^(chromium|firefox|webkit)")) | (.name | gsub("-"; "_")) as $n
        | "\($n)-\(.revision)", ((.revisionOverrides // {}) | to_entries[] | "\($n)_\(.key | gsub("-"; "_"))_special-\(.value)")' \
        "$json" || { echo "cannot read $json"; return 1; }
      found=1
    done
  done <<< "$repos"
  [ "$found" = 1 ] || { echo 'no main checkout has Playwright installed'; return 1; }
}

clean_playwright() {
  local who wanted entry name
  [ -d "$pw_cache" ] || return 0
  [ "$ps_ok" = 1 ] || { skip Playwright 'cannot list processes'; return; }
  if who=$(playwright_busy); then skip Playwright "a process is running: $who"; return; fi
  wanted=$(wanted_browsers) || { skip Playwright "$(printf '%s\n' "$wanted" | tail -n 1)"; return; }
  for entry in "$pw_cache"/*; do
    name=${entry##*/}
    # Browser revision folders only. ffmpeg, MCP profiles and Playwright's own bookkeeping stay.
    [[ $name =~ ^(chromium|chromium_headless_shell|chromium_tip_of_tree|chromium_tip_of_tree_headless_shell|firefox|firefox_beta|webkit)(_[a-z0-9_]+_special)?-[0-9]+$ ]] || continue
    if printf '%s\n' "$wanted" | grep -qxF "$name"; then echo "keep $entry"
    else remove "$entry" || { echo "could not remove $entry"; failed=1; }
    fi
  done
}

clean_npm
clean_playwright

if [ "$dry" = 1 ]; then
  echo "weekly-cache-clean: dry run${skipped:+; $skipped}"
  exit 0
fi
freed=$(awk -v b="$before" -v a="$(cache_kb)" 'BEGIN { printf "%.1fG", (b > a ? b - a : 0) / 1048576 }')
if [ "$failed" = 1 ]; then
  echo "weekly-cache-clean: failed, freed $freed${skipped:+; $skipped}; retried next run"
  exit 1
fi
if [ -n "$skipped" ]; then
  echo "weekly-cache-clean: partial, freed $freed; $skipped; retried next run"
  exit 0
fi
mkdir -p "$state" && echo "$now" > "$stamp" || { echo "weekly-cache-clean: failed, cannot write $stamp"; exit 1; }
echo "weekly-cache-clean: ran, freed $freed"
