#!/usr/bin/env bash
# Weekly npm, npx, Playwright, IDE, updater, bun and yay cache cleanup (#2215 5A, #2384), and on macOS Xcode DerivedData,
# CoreSimulator caches and shut down worker simulators (#2385), old /tmp DerivedData copies and agent scratch dirs (#2594,
# clean_tmp), and old node-modules-store entries (#2386, nm_store_prune
# in lib/node-modules-store.sh). wrap-up.sh --daily calls it; it acts only when the per host stamp
# is 7 or more days old, so a missed day runs next time. The last output line is the summary for the round log.
# Usage: weekly-cache-clean.sh [--dry-run|--apply]   (default: dry run)    Details: docs/agents/fleet-install.md
set -uo pipefail

dry=1
case "${1:-}" in
  ''|--dry-run) ;;
  --apply) dry=0 ;;
  *) echo 'Usage: weekly-cache-clean.sh [--dry-run|--apply]' >&2; exit 2 ;;
esac

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/node-modules-store.sh
. "$here/lib/node-modules-store.sh"
# shellcheck source=lib/find-orca-dir.sh
. "$here/lib/find-orca-dir.sh"

state=${WRAP_UP_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team}
stamp=$state/weekly-cache-clean.stamp
npm_cache=$HOME/.npm
# plain_caches are removed whole, bun_caches only while no bun install runs, and each folder in yay_cache only while neither
# yay nor pacman runs. Entries of derived_data (untouched for a day) and sim_caches only while no Xcode tool runs.
bun_caches=("$HOME/.bun/install/cache")
yay_cache=''
derived_data=''
sim_caches=''
case "$(uname -s)" in
  Darwin)
    pw_cache=$HOME/Library/Caches/ms-playwright
    bun_caches+=("$HOME/Library/Caches/bun")
    derived_data=$HOME/Library/Developer/Xcode/DerivedData
    sim_caches=$HOME/Library/Developer/CoreSimulator/Caches
    plain_caches=("$HOME/Library/Caches/cursor-compile-cache" "$HOME/Library/Caches/node-gyp"
      "$HOME/Library/Caches/orca-updater" "$HOME/Library/Caches/antigravity-updater") ;;
  *)
    pw_cache=$HOME/.cache/ms-playwright
    yay_cache=$HOME/.cache/yay
    plain_caches=("$HOME/.cache/cursor-compile-cache" "$HOME/.cache/node-gyp" "$HOME/.cache/drkonqi" "$HOME/.cache/go-build") ;;
esac
export PATH="$PATH:$HOME/.asdf/shims"
# PATH first, then the app and the other known places. Empty only on a host that has no Orca at all.
orca_cli=$(command -v orca) || { orca_cli=$(find_orca_dir) && orca_cli=$orca_cli/orca; } || orca_cli=''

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

# <path under $HOME>: prints the first link among $HOME, each folder on the way down and the path itself.
home_link() {
  local cur=$HOME rel=${1#"$HOME"/}
  while :; do
    [ ! -L "$cur" ] || { printf '%s\n' "$cur"; return 0; }
    [ -n "$rel" ] || return 1
    cur=$cur/${rel%%/*}
    case "$rel" in */*) rel=${rel#*/} ;; *) rel='' ;; esac
  done
}

cache_kb() {
  local dir dirs=("$npm_cache" "$pw_cache")
  for dir in "${bun_caches[@]}" "${plain_caches[@]}" ${yay_cache:+"$yay_cache"} ${derived_data:+"$derived_data" "$sim_caches"}; do
    home_link "$dir" >/dev/null || dirs+=("$dir")
  done
  home_link "$(nm_store_root)" >/dev/null || dirs+=("$(nm_store_root)")
  du -sck "${dirs[@]}" 2>/dev/null | awk 'END { print $1 + 0 }'
}
before=$(cache_kb)

# "<elapsed> <command>" per process. An unreadable list means nothing can be proven idle, so every part is skipped.
list_procs() { ps -axww -o etime=,command= 2>/dev/null; }
commands() { sed -E 's/^ *[0-9:-]+ +//' <<< "$1"; }
procs=$(list_procs) && ps_ok=1 || ps_ok=0
cmds=$(commands "$procs")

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

# Prints the first process that runs <bun|yay|xcode>: for bun an install, add or update; for yay any yay or pacman; for
# xcode any xcodebuild, simctl or xctest (not the CoreSimulator daemons, which always run). env, sudo, xcrun, VAR=val,
# flags and one word after a flag (its possible value) may come before the tool.
tool_busy() { # <bun|yay|xcode>
  awk -v want="$1" '
    function base(w) { sub(/.*\//, "", w); return w }
    function writes(i,   flag) {
      for (flag = 0; i <= NF; i++) {
        if ($i ~ /^(install|i|add|a|update)$/) return 1
        if ($i ~ /^-/) flag = 1; else if (flag) flag = 0; else return 0
      }
      return 0
    }
    # An app bundle name may hold spaces ("Xcode beta.app"), which the word scan below cannot follow.
    want == "xcode" && /^\/Applications\/[^\/]*\.app\/Contents\/Developer\/([^ ]*\/)?(xcodebuild|simctl|xctest)( |$)/ {
      print substr($0, 1, 120); found = 1; exit }
    { wrapped = 0; flag = 0
      for (i = 1; i <= NF; i++) {
        t = base($i)
        if (want == "bun") hit = t == "bun" && writes(i + 1)
        else if (want == "yay") hit = t == "yay" || t == "pacman"
        else hit = t == "xcodebuild" || t == "simctl" || t == "xctest"
        if (hit) {
          print substr($0, 1, 120); found = 1; exit }
        if (t == "env" || t == "sudo" || t == "xcrun") { wrapped = 1; flag = 0 }
        else if ($i ~ /^[A-Za-z_][A-Za-z0-9_]*=/) flag = 0
        else if (wrapped && $i ~ /^-/) flag = 1
        else if (flag) flag = 0
        else break
      } }
    END { exit !found }' <<< "$cmds"
}

skipped=''
failed=0
skip() { echo "Skip $1: $2"; skipped="${skipped:+$skipped, }$1 skipped"; }
stale_browsers=() # full paths of the browser folders clean_playwright chose to remove: the only ones remove() accepts there
# <path>: one of the listed cache folders, or something directly in yay_cache, derived_data or sim_caches.
listed_cache() {
  local dir
  for dir in "${bun_caches[@]}" "${plain_caches[@]}"; do [ "$dir" != "$1" ] || return 0; done
  for dir in "$yay_cache" "$derived_data" "$sim_caches"; do
    [ -z "$dir" ] || [ "${1%/*}" != "$dir" ] || [ -z "${1##*/}" ] || return 0
  done
  return 1
}
delete() { # <path>, already cleared by remove()
  [ -e "$1" ] || return 0
  if [ "$dry" = 1 ]; then echo "would remove $1 ($(du -sk "$1" 2>/dev/null | cut -f1) KB)"; return 0; fi
  echo "remove $1"
  rm -rf -- "$1"
}
# <path>: _npx or something strictly inside it, a stale browser folder the scan chose, or a listed cache. No "." or ".."
# segment. npm and Playwright: no link on the way down from the cache root, never a linked root. A listed cache: no link
# anywhere from $HOME down.
remove() {
  local root rel cur seg last s ok=0
  case "$1" in */../*|*/..|*/./*|*/.|*//*) return 1 ;; esac
  case "$1" in
    "$npm_cache/_npx"|"$npm_cache/_npx"/?*) root=$npm_cache ;;
    "$pw_cache"/?*)
      for s in ${stale_browsers[@]+"${stale_browsers[@]}"}; do [ "$s" = "$1" ] && ok=1; done
      [ "$ok" = 1 ] || return 1
      root=$pw_cache ;;
    *) listed_cache "$1" || return 1
      home_link "$1" >/dev/null && return 1
      delete "$1"; return ;;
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
  delete "$1"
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
  if [ -n "$orca_cli" ]; then
    repos=$("$orca_cli" repo list --json 2>/dev/null | jq -er '.result.repos | map(select(.kind == "git") | .path) | .[]') \
      || { echo 'cannot read orca repo list'; return 1; }
  else # no Orca on this host (#2406): the "prune-repo <path>" lines of coordinator.conf name the main checkouts
    repos=$(awk -v home="$HOME" '$1 == "prune-repo" { sub(/^[ \t]*prune-repo[ \t]+/, ""); print (/^\// ? $0 : home "/" $0) }' \
      "${AGENT_STATE_DIR:-$HOME/agent-state}/coordinator.conf" 2>/dev/null)
  fi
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
  if ! wanted=$(wanted_browsers); then
    # Without Orca, finding no Playwright is the host's normal state, not a part to retry: the stamp may still advance.
    if [ -z "$orca_cli" ] && [ "${wanted##*$'\n'}" = 'no main checkout has Playwright installed' ]; then
      echo 'Playwright browsers left alone: no orca, and no listed checkout has Playwright installed'; return
    fi
    skip Playwright "${wanted##*$'\n'}"; return
  fi
  for entry in "$pw_cache"/*; do
    name=${entry##*/}
    # Browser revision folders only. ffmpeg, MCP profiles and Playwright's own bookkeeping stay.
    [[ $name =~ ^(chromium|chromium_headless_shell|chromium_tip_of_tree|chromium_tip_of_tree_headless_shell|firefox|firefox_beta|webkit)(_[a-z0-9_.]+_special)?-[0-9]+$ ]] || continue
    if grep -qxF "$name" <<< "$wanted"; then echo "keep $entry"
    else stale_browsers+=("$entry"); remove "$entry" || { echo "could not remove $entry"; failed=1; }
    fi
  done
}

# Nothing in <path> changed in the last 24 hours. A tree that cannot be read counts as fresh.
day_old() {
  local new
  new=$(find "$1" -mmin -1440 -print 2>/dev/null) && [ -z "$new" ]
}

# <path> [bun|yay]: removes one listed cache, or what is in yay_cache, derived_data or sim_caches, unless a link or its owning
# tool is in the way.
clean_cache() {
  local name=${1#"$HOME"/} link who entry entries=("$1")
  [ -e "$1" ] || [ -L "$1" ] || return 0
  if link=$(home_link "$1"); then skip "$name" "$link is a link"; return; fi
  [ "$ps_ok" = 1 ] || { skip "$name" 'cannot list processes'; return; }
  if [ -n "${2:-}" ] && who=$(tool_busy "$2"); then skip "$name" "a process is running: $who"; return; fi
  [ "$1" != "$yay_cache" ] || entries=("$1"/*/)
  [ "$1" != "$derived_data" ] && [ "$1" != "$sim_caches" ] || entries=("$1"/*)
  for entry in "${entries[@]}"; do
    entry=${entry%/}
    [ -e "$entry" ] || continue
    if link=$(home_link "$entry"); then skip "${entry#"$HOME"/}" "$link is a link"; continue; fi
    [ "$1" != "$derived_data" ] || day_old "$entry" || continue
    remove "$entry" || { echo "could not remove $entry"; failed=1; }
  done
}

# Shutdown simulators as "<udid>\t<name>\t<stock|worker>\t<last boot epoch or empty>" rows. A stock device is one whose name
# is a device type simctl knows; any other name belongs to a worker (#2584). Malformed JSON, or an empty device type list,
# fails the whole listing, so nothing is classified or touched.
sim_rows() {
  local devs types stock
  devs=$(xcrun simctl list devices -j 2>/dev/null) || return 1
  types=$(xcrun simctl list devicetypes -j 2>/dev/null) || return 1
  stock=$(jq -ec '[.devicetypes[].name]' <<< "$types" 2>/dev/null) && [ "$stock" != '[]' ] || return 1
  jq -r --argjson stock "$stock" '
    .devices | if type == "object" then . else error("no devices") end
    | .[][] | select(.state == "Shutdown")
    | (.name | gsub("\t"; " ")) as $n
    | [.udid, $n, (if ($stock | any(. == $n)) then "stock" else "worker" end),
       (if .lastBootedAt then (.lastBootedAt | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) else "" end)]
    | @tsv' <<< "$devs" || return 1
}

# Worker simulators are deleted after 3 idle days, stock ones erased after 14 (erase keeps the device, drops its data).
# Idle time is lastBootedAt, or the device folder's modification time when simctl has no boot time. Neither known: kept.
clean_simulators() {
  local devices=$HOME/Library/Developer/CoreSimulator/Devices link rows udid name kind boot days min verb
  # No CoreSimulator folder, no devices of this user: simctl is not asked at all.
  [ -d "${devices%/*}" ] || [ -L "${devices%/*}" ] || return 0
  if link=$(home_link "$devices"); then skip simulators "$link is a link"; return; fi
  command -v xcrun >/dev/null 2>&1 && xcrun --find simctl >/dev/null 2>&1 || { echo 'no simctl, simulators left alone'; return 0; }
  rows=$(sim_rows) || { echo 'cannot list simulators'; failed=1; return; }
  if [ "$dry" = 1 ]; then echo 'would run: xcrun simctl delete unavailable'
  else xcrun simctl delete unavailable || { echo 'simctl delete unavailable failed'; failed=1; }
  fi
  while IFS=$'\t' read -r udid name kind boot; do
    [ -n "$udid" ] || continue
    [ -n "$boot" ] || boot=$(date -r "$devices/$udid" +%s 2>/dev/null) || continue
    days=$(( (now - boot) / 86400 ))
    if [ "$kind" = stock ]; then min=14; verb=erase; else min=3; verb=delete; fi
    [ "$days" -ge "$min" ] || continue
    if [ "$dry" = 1 ]; then echo "would $verb simulator $name ($udid), $kind, idle $days days"; continue; fi
    echo "$verb simulator $name ($udid), $kind, idle $days days"
    xcrun simctl "$verb" "$udid" || { echo "could not $verb simulator $udid"; failed=1; }
  done <<< "$rows"
}

# macOS only. The process list is read again here, because the parts before this one can take minutes.
clean_xcode() {
  local procs cmds who
  [ -n "$derived_data" ] || return 0
  [ -e "$HOME/Library/Developer" ] || [ -L "$HOME/Library/Developer" ] || return 0
  procs=$(list_procs) || { skip Xcode 'cannot list processes'; return; }
  cmds=$(commands "$procs")
  if who=$(tool_busy xcode); then skip Xcode "a process is running: $who"; return; fi
  clean_cache "$derived_data"
  clean_cache "$sim_caches"
  clean_simulators
}

# /tmp leftovers (#2594): <tmp>/*-dd (DerivedData copies) and <tmp>/claude-<uid>/* (agent scratch dirs). A candidate goes only when
# it is a plain directory this user owns, nothing in it changed for 3 days (find stops at the first fresh entry and never
# follows a link; an unreadable tree counts as fresh) and no open file or cwd lies in it. Links are kept, never followed.
# Own stamp (weekly-cache-clean-tmp.stamp), 7 days. A dry run lists the candidates and sizes and leaves the stamp alone.
clean_tmp() {
  local root scratch tmp_stamp last lsof_out lsof_rc cand dir fresh part_failed=0
  root=$(cd -P "${WEEKLY_CACHE_TMP_ROOT:-/tmp}" 2>/dev/null && pwd -P) || return 0
  scratch=$root/claude-$(id -u)
  tmp_stamp=$state/weekly-cache-clean-tmp.stamp
  last=$(cat "$tmp_stamp" 2>/dev/null); case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ "$dry" = 0 ] && [ $((now - last)) -lt $((7 * 86400)) ]; then echo 'tmp: not due'; return 0; fi
  [ "$ps_ok" = 1 ] || { skip tmp 'cannot list processes'; return; }
  command -v lsof >/dev/null 2>&1 || { skip tmp 'lsof is not installed'; return; }
  # A failed lsof may have listed only part of the processes, so nothing is removed on its output.
  lsof_out=$(lsof -nP -Fn 2>/dev/null); lsof_rc=$?
  [ "$lsof_rc" = 0 ] && [ -n "$lsof_out" ] || { skip tmp 'cannot list open files'; return; }
  cand=("$root"/*-dd)
  if [ -L "$scratch" ]; then echo "kept $scratch (a link)"
  elif [ -d "$scratch" ]; then cand+=("$scratch"/*)
  fi
  for dir in "${cand[@]}"; do
    [ -e "$dir" ] || [ -L "$dir" ] || continue
    if [ -L "$dir" ]; then echo "kept $dir (a link)"; continue; fi
    [ -d "$dir" ] && [ -O "$dir" ] || continue
    if ! fresh=$(find "$dir" -mmin -4320 -print -quit 2>/dev/null) || [ -n "$fresh" ]; then
      echo "kept $dir (changed in the last 3 days, or unreadable)"; continue
    fi
    if awk -v d="$dir" 'substr($0, 1, 1) == "n" { p = substr($0, 2); if (p == d || index(p, d "/") == 1) { f = 1; exit } } END { exit !f }' <<< "$lsof_out"; then
      echo "kept $dir (in use)"; continue
    fi
    delete "$dir" || { echo "could not remove $dir"; part_failed=1; }
  done
  if [ "$dry" = 0 ]; then
    [ "$part_failed" = 0 ] || { failed=1; return; }
    mkdir -p "$state" && echo "$now" > "$tmp_stamp" || { echo "weekly-cache-clean: failed, cannot write $tmp_stamp"; failed=1; }
  fi
}

clean_node_modules_store() {
  local rc=0 mode=--apply
  [ "$dry" = 0 ] || mode=--dry-run
  nm_store_prune "$mode" || rc=$?
  case "$rc" in
    0) ;;
    2) skipped="${skipped:+$skipped, }node-modules-store skipped" ;;
    *) failed=1 ;;
  esac
}

# Sourced by the tests to call remove() alone.
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0

clean_npm
clean_playwright
for dir in "${bun_caches[@]}"; do clean_cache "$dir" bun; done
for dir in "${plain_caches[@]}"; do clean_cache "$dir"; done
[ -z "$yay_cache" ] || clean_cache "$yay_cache" yay
clean_xcode
clean_tmp
clean_node_modules_store

if [ "$dry" = 1 ]; then
  echo "weekly-cache-clean: dry run${skipped:+; $skipped}"
  [ "$failed" = 0 ] || exit 1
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
