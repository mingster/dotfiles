#!/usr/bin/env bash
# Weekly npm, npx, Playwright, IDE, updater, bun and yay cache cleanup (#2215 5A, #2384), and on macOS Xcode DerivedData,
# CoreSimulator caches and shut down worker simulators (#2385), old /tmp DerivedData copies and agent scratch dirs (#2594,
# clean_tmp), and old node-modules-store entries (#2386, nm_store_prune
# in lib/node-modules-store.sh) and on macOS stale Library/Caches entries (#2583 D). It also runs wrap-up.sh's merged worktree
# sweep once a week (#3053). wrap-up.sh --daily calls it. Each part
# has its own stamp (weekly-cache-clean-<part>.stamp) and runs when that stamp is 7 or more days old, so a missed day runs
# next time. Free space under WRAP_UP_LOW_DISK_GB shortens that to 1 day (24 hours). The node-modules-store prune runs every round.
# The last output line is the summary for the round log.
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
npm_cache=$HOME/.npm
# plain_caches are removed whole, bun_caches only while no bun install runs, and each folder in yay_cache only while neither
# yay nor pacman runs. Entries of derived_data (untouched for a day) and sim_caches only while no Xcode tool runs.
bun_caches=("$HOME/.bun/install/cache")
yay_cache=''
derived_data=''
sim_caches=''
library_caches=''
case "$(uname -s)" in
  Darwin)
    pw_cache=$HOME/Library/Caches/ms-playwright
    library_caches=$HOME/Library/Caches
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

# The data volume the free space is read from (the same one wrap-up.sh reads).
disk_probe_path() {
  local p=/
  case "$(uname -s)" in Darwin) [ ! -d /System/Volumes/Data ] || p=/System/Volumes/Data ;; esac
  printf '%s\n' "$p"
}

now=$(date +%s)
# Free space below WRAP_UP_LOW_DISK_GB (default 100) cuts the weekly interval from 7 days to 1 day (owner decision, #2583 D).
low_t=${WRAP_UP_LOW_DISK_GB:-100}
case "$low_t" in ''|*[!0-9]*) low_t=100 ;; esac
free_kb=$(df -Pk "$(disk_probe_path)" 2>/dev/null | awk 'NR == 2 { print $4 }')
low_disk=0
case "$free_kb" in ''|*[!0-9]*) ;; *) [ "$free_kb" -ge "$((10#$low_t * 1048576))" ] || low_disk=1 ;; esac
interval_days=7
[ "$low_disk" = 0 ] || interval_days=1
[ "$low_disk" = 0 ] || echo "weekly-cache-clean: LOW_DISK free_gb=$((free_kb / 1048576)) threshold_gb=$low_t; every part is due after 1 day instead of 7"
[ "$dry" = 0 ] || echo "dry run, nothing is removed"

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
skip_n=0 # counts every skip, so a part can tell whether it skipped anything
not_due=''
freed_kb=0 # KB removed by this run: each removed path is sized once, just before its removal
skip() { echo "Skip $1: $2"; skipped="${skipped:+$skipped, }$1 skipped"; skip_n=$((skip_n + 1)); }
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
  local kb
  [ -e "$1" ] || return 0
  kb=$(du -sk "$1" 2>/dev/null | cut -f1)
  if [ "$dry" = 1 ]; then echo "would remove $1 (${kb:-0} KB)"; return 0; fi
  echo "remove $1"
  rm -rf -- "$1" || return 1
  freed_kb=$((freed_kb + ${kb:-0}))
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
  local who kb=0
  [ -d "$npm_cache" ] || return 0
  [ ! -L "$npm_cache" ] || { skip npm "$npm_cache is a link"; return; }
  [ "$ps_ok" = 1 ] || { skip npm 'cannot list processes'; return; }
  if who=$(npm_busy); then skip npm "a process is running: $who"; return; fi
  if [ "$dry" = 1 ]; then
    echo "would run: npm cache clean --force --cache $npm_cache"
  elif command -v npm >/dev/null 2>&1; then
    kb=$(du -sk "$npm_cache/_cacache" 2>/dev/null | cut -f1) # sized once, counted only when the clean succeeds
    (cd "$HOME" && npm cache clean --force --cache "$npm_cache") || { echo 'npm cache clean failed'; failed=1; return; }
    freed_kb=$((freed_kb + ${kb:-0}))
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

# Nothing in <path> changed in the last <days> days (default 1). A tree that cannot be read counts as fresh.
quiet_for() {
  local new
  new=$(find "$1" -mmin -$((${2:-1} * 1440)) -print -quit 2>/dev/null) && [ -z "$new" ]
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
    [ "$1" != "$derived_data" ] || quiet_for "$entry" || continue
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
  [ -n "$derived_data" ] || return 0 # macOS only
  # No CoreSimulator folder, no devices of this user: simctl is not asked at all.
  [ -d "${devices%/*}" ] || [ -L "${devices%/*}" ] || return 0
  if link=$(home_link "$devices"); then skip simulators "$link is a link"; return; fi
  command -v xcrun >/dev/null 2>&1 && xcrun --find simctl >/dev/null 2>&1 || { echo 'no simctl, simulators left alone'; return 0; }
  xcode_idle simulators || return 0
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

# The process list is read again for each Xcode part, because the parts before it can take minutes.
# xcode_idle <part>: 0 when no Xcode tool runs. Otherwise the part is skipped and this returns 1. Reads cmds for tool_busy.
xcode_idle() {
  local procs cmds who
  procs=$(list_procs) || { skip "$1" 'cannot list processes'; return 1; }
  cmds=$(commands "$procs")
  if who=$(tool_busy xcode); then skip "$1" "a process is running: $who"; return 1; fi
}

# macOS only. DerivedData and the CoreSimulator caches.
clean_xcode() {
  [ -n "$derived_data" ] || return 0
  [ -e "$HOME/Library/Developer" ] || [ -L "$HOME/Library/Developer" ] || return 0
  xcode_idle Xcode || return 0
  clean_cache "$derived_data"
  clean_cache "$sim_caches"
}

# <dir> <lsof output>: 0 when an open file or a working directory lies in <dir>.
open_in() {
  awk -v d="$1" 'substr($0, 1, 1) == "n" { p = substr($0, 2); if (p == d || index(p, d "/") == 1) { f = 1; exit } } END { exit !f }' <<< "$2"
}

# /tmp leftovers (#2594): <tmp>/*-dd (DerivedData copies) and <tmp>/claude-<uid>/* (agent scratch dirs). A candidate goes only when
# it is a plain directory this user owns, nothing in it changed for 3 days (find stops at the first fresh entry and never
# follows a link; an unreadable tree counts as fresh) and no open file or cwd lies in it. Links are kept, never followed.
# Own stamp (weekly-cache-clean-tmp.stamp), 7 days. A dry run lists the candidates and sizes and leaves the stamp alone.
clean_tmp() {
  local root scratch lsof_out lsof_rc cand dir fresh
  root=$(cd -P "${WEEKLY_CACHE_TMP_ROOT:-/tmp}" 2>/dev/null && pwd -P) || return 0
  scratch=$root/claude-$(id -u)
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
    if open_in "$dir" "$lsof_out"; then
      echo "kept $dir (in use)"; continue
    fi
    delete "$dir" || { echo "could not remove $dir"; failed=1; }
  done
}

clean_bun() { local dir; for dir in "${bun_caches[@]}"; do clean_cache "$dir" bun; done; }
clean_yay() { [ -z "$yay_cache" ] || clean_cache "$yay_cache" yay; }
clean_caches() { # the named plain caches, then (macOS) the age rule for the rest of Library/Caches (#2583 D)
  local dir
  for dir in "${plain_caches[@]}"; do clean_cache "$dir"; done
  [ -z "$library_caches" ] || clean_library_caches
}

# macOS only. Entries of Library/Caches that no named part covers and that nothing in them changed for 30 days. A link,
# a folder a process runs from or holds open, and anything the named parts own (ms-playwright, bun, the plain caches) stay.
# Without lsof nothing can be proven unused, so the part is skipped.
clean_library_caches() {
  local lsof_out lsof_rc entry link
  [ -d "$library_caches" ] || return 0
  if link=$(home_link "$library_caches"); then skip Library/Caches "$link is a link"; return; fi
  [ "$ps_ok" = 1 ] || { skip Library/Caches 'cannot list processes'; return; }
  command -v lsof >/dev/null 2>&1 || { skip Library/Caches 'lsof is not installed'; return; }
  lsof_out=$(lsof -nP -Fn 2>/dev/null); lsof_rc=$?
  [ "$lsof_rc" = 0 ] && [ -n "$lsof_out" ] || { skip Library/Caches 'cannot list open files'; return; }
  for entry in "$library_caches"/* "$library_caches"/.[!.]*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    [ "$entry" != "$pw_cache" ] || continue
    listed_cache "$entry" && continue
    if link=$(home_link "$entry"); then echo "kept $entry (a link)"; continue; fi
    quiet_for "$entry" 30 || continue
    if grep -qF -- "$entry" <<< "$cmds" || open_in "$entry" "$lsof_out"; then echo "kept $entry (in use)"; continue; fi
    delete "$entry" || { echo "could not remove $entry"; failed=1; }
  done
}

# Merged worktrees of every repo in Orca (#3053). The rules live in one place, wrap-up.sh's finished worktree sweep, which covers
# the whole host from any one repo, so it runs from the first repo the daily round cleans. --sweep-only
# leaves out that repo's own, looser per repo rules, so every repo gets the same ones.
# WEEKLY_CLEAN_SWEPT: the caller's own round has just listed the same sweep.
clean_worktrees() {
  local repos path repo='' rc=0 mode=--apply
  [ "$dry" = 0 ] || mode=--dry-run
  [ -z "${WEEKLY_CLEAN_SWEPT:-}" ] || { echo 'worktrees: swept by this round already'; return 0; }
  [ -n "$orca_cli" ] || { echo 'worktrees: no Orca on this host'; return 0; }
  repos=$("$orca_cli" repo list --json 2>/dev/null | jq -r 'if .ok == false or .result.truncated == true then error("incomplete") else .result.repos[] end | select(.kind == "git") | .path' 2>/dev/null) \
    || { skip worktrees 'cannot read orca repo list'; return 0; }
  while IFS= read -r path; do
    if [ -n "$path" ] && [ -f "$path/.agents/head-checks.conf" ]; then repo=$path; break; fi
  done <<< "$repos"
  [ -n "$repo" ] || { echo 'worktrees: no configured repo on this host'; return 0; }
  WRAP_UP_TOTAL_TIMEOUT=600 bash "$here/wrap-up.sh" --sweep-only "$mode" --repo "$repo" || rc=$?
  case "$rc" in
    0) ;;
    75) skip worktrees 'another wrap-up run holds the lock' ;;
    *) echo "worktrees: wrap-up.sh exit $rc"; failed=1 ;;
  esac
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

# Per-part stamps (#2583 D). A part is due when its stamp is 7 or more days old, or 1 or more days old while the disk is low.
# A dry run lists every part. The node-modules-store prune is not weekly: it runs with every round.
part_stamp() { printf '%s\n' "$state/weekly-cache-clean-$1.stamp"; }
part_due() { # <part>
  local last
  [ "$dry" = 1 ] && return 0
  last=$(cat "$(part_stamp "$1")" 2>/dev/null); case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((now - last)) -ge $((interval_days * 86400)) ]
}
# <part> <function> [always]: runs one part. Only an apply stamps a weekly part, and only when the part finished with nothing
# skipped or failed. A part that is busy, skipped or failed keeps its old stamp, so the other parts stay stamped.
run_part() {
  local name=$1 fn=$2 mode=${3:-weekly} skips=$skip_n was_failed=$failed
  if [ "$mode" = weekly ] && ! part_due "$name"; then
    echo "$name: not due"; not_due="${not_due:+$not_due, }$name"; return
  fi
  failed=0
  "$fn"
  if [ "$mode" = weekly ] && [ "$dry" = 0 ] && [ "$failed" = 0 ] && [ "$skip_n" = "$skips" ]; then
    mkdir -p "$state" && echo "$now" > "$(part_stamp "$name")" || { echo "weekly-cache-clean: failed, cannot write $(part_stamp "$name")"; failed=1; }
  fi
  failed=$((failed | was_failed))
}

# Sourced by the tests to call remove() alone.
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0

run_part npm clean_npm
run_part playwright clean_playwright
run_part bun clean_bun
run_part caches clean_caches
run_part yay clean_yay
run_part xcode clean_xcode
run_part simulators clean_simulators
run_part tmp clean_tmp
run_part worktrees clean_worktrees # before the store prune: a removed worktree frees store entries
run_part node-modules-store clean_node_modules_store always

if [ "$dry" = 1 ]; then
  echo "weekly-cache-clean: dry run${skipped:+; $skipped}"
  [ "$failed" = 0 ] || exit 1
  exit 0
fi
freed=$(awk -v k="$freed_kb" 'BEGIN { printf "%.1fG", k / 1048576 }')
due=${not_due:+; not due: $not_due}
if [ "$failed" = 1 ]; then
  echo "weekly-cache-clean: failed, freed $freed${skipped:+; $skipped}; retried next run"
  exit 1
fi
if [ -n "$skipped" ]; then
  echo "weekly-cache-clean: partial, freed $freed; $skipped; retried next run$due"
  exit 0
fi
echo "weekly-cache-clean: ran, freed $freed$due"
