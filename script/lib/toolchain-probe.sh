#!/usr/bin/env bash
# shellcheck disable=SC2209
# Prints "<tool> ok <version>", "<tool> missing" or "<tool> unreadable" for each fleet tool on this host.
# fleet-toolchain-check.sh sends this file over ssh; session-sync.sh runs it locally.
# Also prints "e2e_shard ok" or "e2e_shard missing" when this host has a regression runtime.conf,
# and nothing when it has none. It never prints the file's values.
# Then the Orca daemon hygiene lines from orca-daemon.sh (read only, nothing on a clean host).
# Then the install drift lines (#2221, docs/agents/fleet-install.md), read only: drift_node_extra <version> (one per asdf
# node outside the keep set), drift_node_path <path> (first node on PATH is not asdf's, while asdf has a node),
# drift_brew_bun, drift_bun_path (~/.bun/bin is missing from the non-login PATH), drift_store_kb, drift_store_unused <count>,
# drift_nm_kb (store plus real folders; a clone or link to a store entry counts once, as the entry) and drift_free_kb. Only with FLEET_DRIFT=1, which fleet-toolchain-check.sh sets only with --drift;
# session-sync.sh runs this file at every session start and must not pay for the size scan.
[ -n "${ZSH_VERSION:-}" ] && emulate -L sh
orig_path=$PATH
lib_dir=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
export PATH="${FLEET_TOOLCHAIN_PATH:-$HOME/.local/bin:$HOME/.bun/bin:${ASDF_DATA_DIR:-$HOME/.asdf}/shims:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH}"
# Version managers read .tool-versions from the cwd; a checkout pinning a version this host lacks would break the shim
cd "$HOME" 2>/dev/null || true
# The sender prepends app-path.sh and orca-daemon.sh when it ships this file to a host; run in place they sit beside this file.
command -v app_path >/dev/null 2>&1 || . "$lib_dir/app-path.sh"
command -v orca_report >/dev/null 2>&1 || . "$lib_dir/orca-daemon.sh"
stale="$HOME/.orca/cli/bin"
orca_bin=""
list="${FLEET_ORCA_APP_BIN:-${WRAP_UP_ORCA_APP_BIN:-$(app_path Orca.app)/Contents/Resources/bin}}:$PATH:$HOME/.local/bin"
old_ifs=$IFS
IFS=:
for dir in $list; do
  if [ "$dir" != "$stale" ] && [ -x "$dir/orca" ]; then
    orca_bin="$dir/orca"
    break
  fi
done
IFS=$old_ifs
[ -z "$orca_bin" ] && [ -x "$stale/orca" ] && orca_bin="$stale/orca"

# A stalled --version call must not hang the SessionStart hook (#2565). GNU timeout is not on macOS, so a watchdog
# sleeps and kills the probe. TOOLCHAIN_PROBE_TIMEOUT_SEC sets the limit; an empty output reads as unreadable.
probe_descendants() { # <pid>: prints the pids below it, children first, so they can be killed after it is gone
  local c
  for c in $(pgrep -P "$1" 2>/dev/null); do
    echo "$c"
    probe_descendants "$c"
  done
}

probe_run() { # <cmd> [args]: prints the command's stdout, or nothing when it runs past the timeout
  local out pid watcher k kids
  out=$(mktemp) || return 0
  "$@" >"$out" 2>/dev/null &
  pid=$!
  (
    command -p sleep "${TOOLCHAIN_PROBE_TIMEOUT_SEC:-5}" # the system sleep: a PATH stub that returns at once would mark every probe stalled
    probe_descendants "$pid" >"$out.kids" # recorded before the kill, or the children are orphaned and lost
    : >"$out.stalled"
    kill "$pid" 2>/dev/null
  ) &
  watcher=$!
  wait "$pid" 2>/dev/null
  if [ -e "$out.stalled" ]; then
    while read -r k; do kill "$k" 2>/dev/null; done <"$out.kids"
  fi
  # Stop the watcher before its timer's sleep, or a finished probe would still be marked stalled.
  kids=$(probe_descendants "$watcher")
  kill "$watcher" 2>/dev/null
  for k in $kids; do kill "$k" 2>/dev/null; done
  wait "$watcher" 2>/dev/null
  [ -e "$out.stalled" ] || cat "$out"
  rm -f "$out" "$out.stalled" "$out.kids"
}

ver_token() {
  awk '{
    for (i = 1; i <= NF; i++) {
      if ($i ~ /^v?[0-9]+\.[0-9]+/) {
        sub(/^v/, "", $i)
        print $i
        exit
      }
    }
  }'
}

for t in git gh jq python3 shellcheck bun node orca claude agent agy grok copilot; do
  case $t in
    orca)
      if [ -z "$orca_bin" ]; then
        echo "orca missing"
      else
        v=$(probe_run "$orca_bin" --version | head -1 | ver_token)
        [ -n "$v" ] && echo "orca ok $v" || echo "orca unreadable"
      fi
      ;;
    agent)
      bin=""
      if command -v agent >/dev/null 2>&1; then bin=agent
      elif command -v cursor-agent >/dev/null 2>&1; then bin=cursor-agent
      fi
      if [ -z "$bin" ]; then
        echo "agent missing"
      else
        v=$(AGENT_CLI_CREDENTIAL_STORE=file probe_run "$bin" --version | head -1 | ver_token)
        [ -n "$v" ] && echo "agent ok $v" || echo "agent unreadable"
      fi
      ;;
    copilot) # "GitHub Copilot CLI 1.0.122." ends in a dot
      bin=$(PATH="$PATH:$HOME/.node_modules/bin" command -v copilot)
      if [ -z "$bin" ]; then
        echo "copilot missing"
      else
        v=$(COPILOT_AUTO_UPDATE=false probe_run "$bin" --version | head -1 | ver_token)
        [ -n "$v" ] && echo "copilot ok ${v%.}" || echo "copilot unreadable"
      fi
      ;;
    jq)
      if ! command -v jq >/dev/null 2>&1; then
        echo "jq missing"
      else
        raw=$(jq --version 2>/dev/null | head -1)
        v=$(printf '%s\n' "$raw" | sed -E 's/^jq-//; s/^jq[[:space:]]+(version[[:space:]]+)?//; s/^v//; s/^[[:space:]]+|[[:space:]]+$//g')
        if printf '%s\n' "$v" | grep -qE '^[0-9]+\.[0-9]+'; then
          echo "jq ok $v"
        else
          echo "jq unreadable"
        fi
      fi
      ;;
    *)
      if ! command -v "$t" >/dev/null 2>&1; then
        echo "$t missing"
      else
        v=$(probe_run "$t" --version | ver_token)
        [ -n "$v" ] && echo "$t ok $v" || echo "$t unreadable"
      fi
      ;;
  esac
done

rt=""
if [ -n "${FLEET_REGRESSION_HOME:-}" ]; then
  rt="$FLEET_REGRESSION_HOME/runtime.conf"
else
  for f in "$HOME"/.local/share/*-regression/runtime.conf; do
    [ -f "$f" ] && { rt=$f; break; }
  done
fi
if [ -n "$rt" ] && [ -f "$rt" ]; then
  if grep -qE '^[[:space:]]*(export[[:space:]]+)?E2E_SHARD=' "$rt" 2>/dev/null; then
    echo "e2e_shard ok"
  else
    echo "e2e_shard missing"
  fi
fi

if command -v orca_report >/dev/null 2>&1; then
  # A failed reading is its own orca_probe_error line, and a failure with no line must not read as a clean host.
  # This probe still exits 0, or the sender would call the host unreachable.
  orca_rc=0
  orca_lines=$(orca_report) || orca_rc=$?
  [ -z "$orca_lines" ] || printf '%s\n' "$orca_lines"
  case "$orca_rc:$orca_lines" in
    0:* | *orca_probe_error*) ;;
    *) echo "orca_probe_error the Orca report failed with exit $orca_rc" ;;
  esac
else
  echo "orca_probe_error orca-daemon.sh is not loaded"
fi

[ "${FLEET_DRIFT:-0}" = 1 ] || exit 0
dot=${DOTFILES_DIR:-$HOME/dotfiles}
asdf_dir=${ASDF_DATA_DIR:-$HOME/.asdf}
store=${NODE_MODULES_STORE:-$HOME/.node-modules-store}
ws=${FLEET_DRIFT_WORKSPACES:-$HOME/orca/workspaces}
if command -v asdf >/dev/null 2>&1 && [ -x "$dot/script/prune-node-versions.sh" ]; then
  repos=(--repo "$dot")
  for d in "$ws"/*/; do
    first=$(ls -d "$d"*/ 2>/dev/null | head -1)
    [ -n "$first" ] && repos+=(--repo "${first%/}")
  done
  keep=$(bash "$dot/script/prune-node-versions.sh" --keep-set "${repos[@]}" 2>/dev/null | grep -E '^[0-9]+(\.[0-9]+)*$')
  installed=$(asdf list nodejs 2>/dev/null | sed 's/^[ *]*//; s/[ ]*$//' | grep -E '^[0-9]+(\.[0-9]+)*$')
  if [ -n "$keep" ]; then
    for v in $installed; do
      printf '%s\n' "$keep" | grep -qx "$v" || echo "drift_node_extra $v"
    done
  fi
  if [ -n "$installed" ]; then
    first_node=$(PATH=$orig_path command -v node 2>/dev/null)
    case "$first_node" in
      "" | "$asdf_dir"/*) ;;
      *) echo "drift_node_path $first_node" ;;
    esac
  fi
fi
if command -v brew >/dev/null 2>&1 && { brew list --formula bun >/dev/null 2>&1 || [ -d "$(brew --prefix 2>/dev/null)/Cellar/bun" ]; }; then echo drift_brew_bun; fi
# A managed ~/.bun/bin that the non-login PATH (orig_path, not the one this probe sets) does not reach (#2588)
if [ -x "$HOME/.bun/bin/bun" ]; then
  case ":$orig_path:" in *":$HOME/.bun/bin:"*) ;; *) echo drift_bun_path ;; esac
fi

# A store clone carries this stamp. A stamped folder or a link into the store is the entry's own bytes, so it adds nothing.
stamp=.node-modules-store-key
used=$(mktemp)
store_kb=0 real_kb=0
if [ -d "$ws" ]; then
  while IFS= read -r nm; do
    if [ -L "$nm" ]; then
      t=$(readlink "$nm"); t=${t#"$store"/}; printf '%s\n' "${t%/node_modules}" >> "$used"
    elif [ -f "$nm/$stamp" ]; then
      { cat "$nm/$stamp"; echo; } >> "$used"
    elif [ -d "$nm" ]; then
      real_kb=$((real_kb + $(du -sk "$nm" 2>/dev/null | cut -f1)))
    fi
  done < <(find "$ws" -maxdepth 4 -name node_modules -prune -print 2>/dev/null)
fi
unused=0
if [ -d "$store" ]; then
  for e in "$store"/*/*; do
    [ -d "$e" ] || continue
    name=${e#"$store"/}
    case "$name" in retired/* | .*/* | */.*) continue ;; esac
    store_kb=$((store_kb + $(du -sk "$e" 2>/dev/null | cut -f1)))
    grep -qxF "$name" "$used" || unused=$((unused + 1))
  done
fi
rm -f "$used"
echo "drift_store_kb $store_kb"
echo "drift_store_unused $unused"
echo "drift_nm_kb $((store_kb + real_kb))"
echo "drift_free_kb $(df -Pk "$HOME" 2>/dev/null | awk 'NR == 2 { print $4 }')"
