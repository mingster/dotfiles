#!/usr/bin/env bash
# Weekly npm, npx, Playwright and regenerable IDE cache cleanup (#2215 5A, #2384). wrap-up.sh --daily calls it; it acts
# only when the per host stamp is 7 or more days old, so a missed day runs next time. The last output line is the summary
# for the round log.
# Usage: weekly-cache-clean.sh [--dry-run|--apply]   (default: dry run)    Details: docs/agents/fleet-install.md
set -uo pipefail

dry=1
case "${1:-}" in
  ''|--dry-run) ;;
  --apply) dry=0 ;;
  *) echo 'Usage: weekly-cache-clean.sh [--dry-run|--apply]' >&2; exit 2 ;;
esac

state=${WRAP_UP_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team}
stamp=$state/weekly-cache-clean.stamp
npm_cache=$HOME/.npm
case "$(uname -s)" in
  Darwin) pw_cache=$HOME/Library/Caches/ms-playwright ;;
  *) pw_cache=$HOME/.cache/ms-playwright ;;
esac
# One row per regenerable cache: "<guard>\t<mode>\t<path>". guard is none, bun, or yay. mode is dir (remove that
# directory) or kids (remove its direct children and keep the directory). remove() allows a dir row and a direct
# child of a kids row, and nothing deeper.
regen_rows=()
case "$(uname -s)" in
  Darwin)
    regen_rows+=(
      $'none\tdir\t'"$HOME/Library/Caches/cursor-compile-cache"
      $'bun\tdir\t'"$HOME/Library/Caches/bun"
      $'none\tdir\t'"$HOME/Library/Caches/node-gyp"
      $'none\tdir\t'"$HOME/Library/Caches/orca-updater"
      $'none\tdir\t'"$HOME/Library/Caches/antigravity-updater"
      $'bun\tdir\t'"$HOME/.bun/install/cache"
    )
    ;;
  *)
    regen_rows+=(
      $'yay\tkids\t'"$HOME/.cache/yay"
      $'none\tdir\t'"$HOME/.cache/cursor-compile-cache"
      $'none\tdir\t'"$HOME/.cache/node-gyp"
      $'none\tdir\t'"$HOME/.cache/drkonqi"
      $'none\tdir\t'"$HOME/.cache/go-build"
      $'bun\tdir\t'"$HOME/.bun/install/cache"
    )
    ;;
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

# Sets guard, mode and path from one row. Callers declare those names local.
regen_fields() {
  guard=${1%%$'\t'*}
  local rest=${1#*$'\t'}
  mode=${rest%%$'\t'*}
  path=${rest#*$'\t'}
}
cache_kb() {
  local paths=("$npm_cache" "$pw_cache") row guard mode path
  for row in ${regen_rows[@]+"${regen_rows[@]}"}; do
    regen_fields "$row"
    paths+=("$path")
  done
  du -sck "${paths[@]}" 2>/dev/null | awk 'END { print $1 + 0 }'
}
before=$(cache_kb)

# "<elapsed> <command>" per process. An unreadable list means npm, Playwright, bun and yay cannot be proven idle, so
# those parts are skipped. Caches with no owning process still run.
procs=$(ps -axww -o etime=,command= 2>/dev/null) && ps_ok=1 || ps_ok=0
cmds=$(sed -E 's/^ *[0-9:-]+ +//' <<< "$procs")

# npm or npx at work: an install of any age, or any other npm or npx process younger than 10 minutes. An older one is a
# server (an MCP server started through npm exec), which would otherwise block this step for good.
npm_busy() {
  awk '
    function tool(w) { sub(/.*\//, "", w); return w == "npm" || w == "npx" || w == "npm-cli.js" || w == "npx-cli.js" }
    function secs(t,   a, n, d) {
      d = 0; if (split(t, a, "-") == 2) { d = a[1]; t = a[2] }
      n = split(t, a, ":"); return d * 86400 + (n == 3 ? a[1] * 3600 + a[2] * 60 + a[3] : a[1] * 60 + a[2])
    }
    function installs(w,   name, i) {
      name = $w; sub(/.*\//, "", name); if (name !~ /^npm/) return 0
      for (i = w + 1; i <= NF; i++) {
        if ($i == "exec" || $i == "x") return 0
        if ($i ~ /^(install|i|ci|add|update|up|upgrade|rebuild|uninstall|remove|dedupe|prune|link|audit|publish|pack|cache)$/) return 1
      }
      return 0
    }
    { w = tool($2) ? 2 : (tool($3) ? 3 : 0)
      if (w && (installs(w) || secs($1) < 600)) { print substr($0, 1, 120); found = 1; exit } }
    END { exit !found }' <<< "$procs"
}

# Package names that running npm exec and npx processes were asked for, one per line, versions cut off.
npx_names() {
  awk '
    { for (w = 1; w <= 2; w++) { t = $w; sub(/.*\//, "", t); if (t ~ /^(npm|npx|npm-cli\.js|npx-cli\.js)$/) break }
      if (w > 2) next
      for (i = w + 1; i <= NF; i++) {
        n = $i; sub(/^--package=/, "", n); if (n ~ /^-/ || n == "exec" || n == "x") continue
        if (n ~ /^.+@[^@\/]*$/) sub(/@[^@\/]*$/, "", n)
        print n } }' <<< "$cmds"
}
# An _npx entry is in use when a process runs from it, or a running npm exec or npx asked for one of its packages.
entry_in_use() { # <entry> <names>
  local dep
  grep -qF -- "$1/" <<< "$cmds" && return 0
  while IFS= read -r dep; do
    [ -n "$dep" ] && grep -qxF -- "$dep" <<< "$2" && return 0
  done < <(jq -r '.dependencies // {} | keys[]' "$1/package.json" 2>/dev/null)
  return 1
}
# A Playwright command, a test worker, or a browser started from the cache. Only launchers and flags may come before
# "playwright test", so a command that merely mentions it (an agent prompt) does not count.
playwright_busy() {
  awk -v cache="$pw_cache/" '
    index($0, cache) == 1 || $0 ~ /^[^ ]*node[^ ]* [^ ]*\/playwright(-core)?\/lib\// { print substr($0, 1, 120); found = 1; exit }
    { for (i = 1; i < NF; i++) {
        if (($i ~ /(^|\/)playwright(@[^\/]*)?$/ || $i ~ /\/playwright(-core)?\/cli\.js$/) &&
            $(i + 1) ~ /^(test|install|run-server|codegen|open)$/) { print substr($0, 1, 120); found = 1; exit }
        if ($i !~ /^-/ && $i !~ /(^|\/)(env|node|bun|bunx|npm|npx|pnpm|yarn|exec|x|run)$/) break
      } }
    END { exit !found }' <<< "$cmds"
}

# bun install, bun add, or bun update, at any age. sudo, env and command are wrappers: their flags, the arguments of
# flags that take one, and NAME=value words are not the program. bun run and a bun server do not count.
bun_busy() {
  awk '
    function base(w,   n) { n = w; sub(/.*\//, "", n); return n }
    function takes_arg(f) {
      return f ~ /^(--(user|group|host|prompt|close-from|chdir|role|type|other-user|command-timeout|unset|argv0|split-string)|-[ugphCDRTU])$/
    }
    function tool_at(   i) {
      i = 2
      while (i <= NF) {
        if (base($i) ~ /^(sudo|env|command)$/) { i++; continue }
        if ($i ~ /^[A-Za-z_][A-Za-z0-9_]*=/) { i++; continue }
        if ($i ~ /^-/) { i += takes_arg($i) ? 2 : 1; continue }
        return i
      }
      return 0
    }
    { i = tool_at(); if (base($i) != "bun") next
      for (i++; i <= NF; i++) if ($i !~ /^-/) {
        if ($i == "install" || $i == "add" || $i == "update") { print substr($0, 1, 120); found = 1; exit }
        break
      }
    }
    END { exit !found }' <<< "$procs"
}

# yay or pacman, at any age, including under sudo, env or command.
yay_busy() {
  awk '
    function base(w,   n) { n = w; sub(/.*\//, "", n); return n }
    function takes_arg(f) {
      return f ~ /^(--(user|group|host|prompt|close-from|chdir|role|type|other-user|command-timeout|unset|argv0|split-string)|-[ugphCDRTU])$/
    }
    function tool_at(   i) {
      i = 2
      while (i <= NF) {
        if (base($i) ~ /^(sudo|env|command)$/) { i++; continue }
        if ($i ~ /^[A-Za-z_][A-Za-z0-9_]*=/) { i++; continue }
        if ($i ~ /^-/) { i += takes_arg($i) ? 2 : 1; continue }
        return i
      }
      return 0
    }
    { if (base($(tool_at())) ~ /^(yay|pacman)$/) { print substr($0, 1, 120); found = 1; exit } }
    END { exit !found }' <<< "$procs"
}

# Prints the directory remove() may walk down for an allowed regen target: the parent of a dir row, or the kids row.
regen_walk_root() {
  local row guard mode path
  for row in ${regen_rows[@]+"${regen_rows[@]}"}; do
    regen_fields "$row"
    if [ "$mode" = dir ] && [ "$1" = "$path" ]; then printf '%s\n' "${path%/*}"; return 0; fi
    if [ "$mode" = kids ] && [ "${1%/*}" = "$path" ]; then printf '%s\n' "$path"; return 0; fi
  done
  return 1
}

skipped=''
failed=0
skip() { echo "Skip $1: $2"; skipped="${skipped:+$skipped, }$1 skipped"; }
stale_browsers=() # full paths of the browser folders clean_playwright chose to remove: the only ones remove() accepts there
# <path>: _npx or something strictly inside it, a stale browser folder the scan chose, one listed regenerable cache
# directory, or a direct child of a kids cache. No "." or ".." segment, no link on the way down from the cache root,
# never a linked root.
remove() {
  local root rel cur seg last s ok=0
  case "$1" in */../*|*/..|*/./*|*/.|*//*) return 1 ;; esac
  case "$1" in
    "$npm_cache/_npx"|"$npm_cache/_npx"/?*) root=$npm_cache ;;
    "$pw_cache"/?*)
      for s in ${stale_browsers[@]+"${stale_browsers[@]}"}; do [ "$s" = "$1" ] && ok=1; done
      [ "$ok" = 1 ] || return 1
      root=$pw_cache ;;
    *) root=$(regen_walk_root "$1") || return 1 ;;
  esac
  [ -L "$root" ] && return 1
  rel=${1#"$root"/}; cur=$root
  while [ -n "$rel" ]; do
    seg=${rel%%/*}; cur=$cur/$seg
    [ "$seg" = "$rel" ] && last=1 || last=0
    if [ -L "$cur" ]; then
      [ "$last" = 1 ] || return 1
      echo "kept link $1"; return 0
    fi
    [ "$last" = 1 ] && break
    rel=${rel#*/}
  done
  [ -e "$1" ] || return 0
  if [ "$dry" = 1 ]; then echo "would remove $1 ($(du -sk "$1" 2>/dev/null | cut -f1) KB)"; return 0; fi
  echo "remove $1"
  rm -rf -- "$1"
}

clean_npm() {
  local who
  [ -d "$npm_cache" ] || return 0
  [ ! -L "$npm_cache" ] || { skip npm "$npm_cache is a link"; return; }
  [ "$ps_ok" = 1 ] || { skip npm 'cannot list processes'; return; }
  if who=$(npm_busy); then skip npm "a process is running: $who"; return; fi
  if [ "$dry" = 1 ]; then
    echo "would run: npm cache clean --force --cache $npm_cache"
  elif command -v npm >/dev/null 2>&1; then
    (cd "$HOME" && npm cache clean --force --cache "$npm_cache") || { echo 'npm cache clean failed'; failed=1; return; }
  elif [ -d "$npm_cache/_cacache" ]; then
    skip npm 'npm is not on PATH'; return
  fi
  clean_npx
}

clean_npx() { # the whole folder when nothing in it is in use, else only the unused entries
  local dir=$npm_cache/_npx names entry unused=() used=0
  [ -d "$dir" ] && [ ! -L "$dir" ] || return 0
  names=$(npx_names)
  for entry in "$dir"/*; do
    [ -e "$entry" ] || continue
    if entry_in_use "$entry" "$names"; then echo "keep $entry (in use)"; used=1; else unused+=("$entry"); fi
  done
  [ "$used" = 1 ] || unused=("$dir")
  for entry in ${unused[@]+"${unused[@]}"}; do
    remove "$entry" || { echo "could not remove $entry"; failed=1; }
  done
}

# Prints "<folder name>" for every browser revision the installed Playwright of each main checkout needs. A checkout that
# has not installed it has no say. Fails, with the reason on stdout, when nothing can be known: then nothing is removed.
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
        || echo "Playwright is a dependency of $dir but not installed, ignored" >&2
    done
    # Folder names as Playwright builds them: <name>[_<platform>_special]-<revision>, every "-" before it made "_".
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
  [ ! -L "$pw_cache" ] || { skip Playwright "$pw_cache is a link"; return; }
  [ "$ps_ok" = 1 ] || { skip Playwright 'cannot list processes'; return; }
  if who=$(playwright_busy); then skip Playwright "a process is running: $who"; return; fi
  wanted=$(wanted_browsers) || { skip Playwright "$(printf '%s\n' "$wanted" | tail -n 1)"; return; }
  for entry in "$pw_cache"/*; do
    name=${entry##*/}
    # Browser revision folders only. ffmpeg, MCP profiles and Playwright's own bookkeeping stay.
    [[ $name =~ ^(chromium|chromium_headless_shell|chromium_tip_of_tree|chromium_tip_of_tree_headless_shell|firefox|firefox_beta|webkit)(_[a-z0-9_.]+_special)?-[0-9]+$ ]] || continue
    if grep -qxF "$name" <<< "$wanted"; then echo "keep $entry"
    else stale_browsers+=("$entry"); remove "$entry" || { echo "could not remove $entry"; failed=1; }
    fi
  done
}

clean_regen() {
  local row guard mode path child who
  local bun_checked=0 yay_checked=0 bun_why='' yay_why='' bun_said=0 yay_said=0
  for row in ${regen_rows[@]+"${regen_rows[@]}"}; do
    regen_fields "$row"
    if [ -L "$path" ]; then skip "${path##*/}" "$path is a link"; continue; fi
    [ -d "$path" ] || continue
    case $guard in
      bun)
        if [ "$bun_checked" = 0 ]; then
          bun_checked=1
          if [ "$ps_ok" != 1 ]; then bun_why='cannot list processes'
          elif who=$(bun_busy); then bun_why="a process is running: $who"; fi
        fi
        if [ -n "$bun_why" ]; then [ "$bun_said" = 1 ] || { skip bun "$bun_why"; bun_said=1; }; continue; fi
        ;;
      yay)
        if [ "$yay_checked" = 0 ]; then
          yay_checked=1
          if [ "$ps_ok" != 1 ]; then yay_why='cannot list processes'
          elif who=$(yay_busy); then yay_why="a process is running: $who"; fi
        fi
        if [ -n "$yay_why" ]; then [ "$yay_said" = 1 ] || { skip yay "$yay_why"; yay_said=1; }; continue; fi
        ;;
    esac
    if [ "$mode" = kids ]; then
      for child in "$path"/*; do
        [ -e "$child" ] || [ -L "$child" ] || continue
        remove "$child" || { echo "could not remove $child"; failed=1; }
      done
    else
      remove "$path" || { echo "could not remove $path"; failed=1; }
    fi
  done
}

# Sourced by the tests to call remove() alone.
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0

clean_npm
clean_playwright
clean_regen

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
