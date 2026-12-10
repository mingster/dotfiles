#!/usr/bin/env bash
# shellcheck disable=SC2209
# Prints "<tool> ok <version>", "<tool> missing" or "<tool> unreadable" for each fleet tool on this host.
# fleet-toolchain-check.sh sends this file over ssh; session-sync.sh runs it locally.
# Also prints "e2e_shard ok" or "e2e_shard missing" when this host has a regression runtime.conf,
# and nothing when it has none. It never prints the file's values.
# Also prints Orca daemon hygiene lines when mismatched or stale (fast, read only, silent when clean):
#   orca_daemon_mismatch <pty_host_hash> <agents_hash>   (macOS: live orca-terminal-host differs from live Orca Agents)
#   orca_stale_launchd <label>                           (macOS: unloaded com.stablyai.orca.terminal.*.v* != live v<N>)
#   orca_stale_daemon_file <name>                        (macOS: daemon-v<old>.* != live v<N>)
#   orca_unused_terminal_host <dir>                      (macOS: terminal-host-* dir with no live process referencing it)
#   orca_unused_orcad <dir>                              (Linux: ~/.orca-remote/orcad-* dir with no live process referencing it)
# Then the install drift lines (#2221, docs/agents/fleet-install.md), read only: drift_node_extra <version> (one per asdf
# node outside the keep set), drift_node_path <path> (first node on PATH is not asdf's, while asdf has a node),
# drift_brew_bun, drift_store_kb, drift_store_unused <count>, drift_nm_kb (store plus real folders; a clone or link to a
# store entry counts once, as the entry) and drift_free_kb. Only with FLEET_DRIFT=1, which fleet-toolchain-check.sh sets only with --drift;
# session-sync.sh runs this file at every session start and must not pay for the size scan.
[ -n "${ZSH_VERSION:-}" ] && emulate -L sh
orig_path=$PATH
export PATH="${FLEET_TOOLCHAIN_PATH:-$HOME/.local/bin:$HOME/.bun/bin:${ASDF_DATA_DIR:-$HOME/.asdf}/shims:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH}"
# Version managers read .tool-versions from the cwd; a checkout pinning a version this host lacks would break the shim
cd "$HOME" 2>/dev/null || true
# The sender prepends app-path.sh when it ships this file to a host; run in place it sits beside this file.
command -v app_path >/dev/null 2>&1 || . "$(dirname "$0")/app-path.sh"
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
        v=$("$orca_bin" --version 2>/dev/null | head -1 | ver_token)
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
        v=$(AGENT_CLI_CREDENTIAL_STORE=file "$bin" --version 2>/dev/null | head -1 | ver_token)
        [ -n "$v" ] && echo "agent ok $v" || echo "agent unreadable"
      fi
      ;;
    copilot) # "GitHub Copilot CLI 1.0.122." ends in a dot
      bin=$(PATH="$PATH:$HOME/.node_modules/bin" command -v copilot)
      if [ -z "$bin" ]; then
        echo "copilot missing"
      else
        v=$(COPILOT_AUTO_UPDATE=false "$bin" --version 2>/dev/null | head -1 | ver_token)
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
        v=$("$t" --version 2>/dev/null | ver_token)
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

# Orca daemon hygiene (#2430): fast read-only check; prints nothing when clean.
orca_probe_os="${FLEET_PROBE_OS:-$(uname -s)}"
orca_ps_cmd="${FLEET_PROBE_PS_CMD:-ps}"
orca_launchctl_cmd="${FLEET_PROBE_LAUNCHCTL_CMD:-launchctl}"
orca_support_dir="${FLEET_ORCA_SUPPORT_DIR:-$HOME/Library/Application Support/orca}"
orca_remote_dir="${FLEET_ORCA_REMOTE_DIR:-$HOME/.orca-remote}"
orca_ps_ok=0
orca_ps_out=""
if command -v "$orca_ps_cmd" >/dev/null 2>&1 && orca_ps_out=$("$orca_ps_cmd" -A -o pid=,args= 2>/dev/null); then
  orca_ps_ok=1
else
  echo "orca_probe_error ps failed"
fi

if [ "$orca_ps_ok" = 1 ] && [ "$orca_probe_os" = Darwin ]; then
  live_agents_hash=$(printf '%s\n' "$orca_ps_out" | awk '
    /terminal-host-/ && /Orca Agents\.app\/Contents\/MacOS\/Orca Agents/ {
      if (match($0, /terminal-host-[A-Za-z0-9_-]+/)) {
        print substr($0, RSTART, RLENGTH)
        exit
      }
    }
  ')
  live_pty_hash=$(printf '%s\n' "$orca_ps_out" | awk '
    /terminal-host-/ && /orca-terminal-host/ {
      if (match($0, /terminal-host-[A-Za-z0-9_-]+/)) {
        print substr($0, RSTART, RLENGTH)
        exit
      }
    }
  ')
  if [ -n "$live_agents_hash" ] && [ -n "$live_pty_hash" ] && [ "$live_agents_hash" != "$live_pty_hash" ]; then
    echo "orca_daemon_mismatch $live_pty_hash $live_agents_hash"
  fi

  orca_launchctl_out=""
  orca_launchctl_ok=0
  if command -v "$orca_launchctl_cmd" >/dev/null 2>&1; then
    if orca_launchctl_out=$("$orca_launchctl_cmd" list 2>/dev/null); then
      orca_launchctl_ok=1
    else
      echo "orca_probe_error launchctl list failed"
    fi
  fi
  live_daemon_vers=$({
    if [ "$orca_launchctl_ok" = 1 ]; then
      printf '%s\n' "$orca_launchctl_out" | awk '
        $1 ~ /^[0-9]+$/ && $3 ~ /^com\.stablyai\.orca\.terminal\..*\.v[0-9]+$/ {
          if (match($3, /\.v[0-9]+$/)) print substr($3, RSTART + 1, RLENGTH - 1)
        }
      '
    fi
    printf '%s\n' "$orca_ps_out" | awk '
      /Orca Agents\.app\/Contents\/MacOS\/Orca Agents/ && /daemon-v[0-9]+\.sock/ {
        if (match($0, /daemon-v[0-9]+\.sock/)) {
          print substr($0, RSTART + 7, RLENGTH - 12)
        }
      }
    '
  } | sort -u)

  if [ -n "$live_daemon_vers" ]; then
    if [ "$orca_launchctl_ok" = 1 ] && [ -n "$orca_launchctl_out" ]; then
      printf '%s\n' "$orca_launchctl_out" | awk '
        $1 == "-" && $3 ~ /^com\.stablyai\.orca\.terminal\..*\.v[0-9]+$/ {
          if (match($3, /\.v[0-9]+$/)) print substr($3, RSTART + 1, RLENGTH - 1) " " $3
        }
      ' | while IFS=' ' read -r ver label; do
        [ -n "$label" ] || continue
        printf '%s\n' "$live_daemon_vers" | grep -qxF "$ver" || echo "orca_stale_launchd $label"
      done
    fi
    if [ -d "$orca_support_dir/daemon" ]; then
      for f in "$orca_support_dir/daemon"/daemon-v*; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        base=$(basename "$f")
        ver=$(printf '%s\n' "$base" | sed -nE 's/^daemon-(v[0-9]+)\..*$/\1/p')
        [ -n "$ver" ] || continue
        printf '%s\n' "$live_daemon_vers" | grep -qxF "$ver" || echo "orca_stale_daemon_file $base"
      done
    fi
  fi

  if [ -d "$orca_support_dir/daemon-host/macos" ]; then
    for d in "$orca_support_dir/daemon-host/macos"/terminal-host-*; do
      [ -d "$d" ] && [ ! -L "$d" ] || continue
      base=$(basename "$d")
      printf '%s\n' "$orca_ps_out" | grep -qF "$base" || echo "orca_unused_terminal_host $base"
    done
  fi
elif [ "$orca_ps_ok" = 1 ] && [ "$orca_probe_os" = Linux ]; then
  if [ -d "$orca_remote_dir" ]; then
    for d in "$orca_remote_dir"/orcad-*; do
      [ -d "$d" ] && [ ! -L "$d" ] || continue
      base=$(basename "$d")
      printf '%s\n' "$orca_ps_out" | grep -qF "$base" || echo "orca_unused_orcad $base"
    done
  fi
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
if command -v brew >/dev/null 2>&1 && brew list --formula bun >/dev/null 2>&1; then echo drift_brew_bun; fi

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
