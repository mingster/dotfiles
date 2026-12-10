#!/usr/bin/env bash
# Report fleet hosts whose tools are missing or differ from the coordinator, and the coordinator
# when it is below the latest release. Peers follow the coordinator, never the fleet maximum.
# Reuses .tool-versions via bootstrap-asdf-tools for node and python.
# --apply upgrades Orca to the coordinator's version (latest on the coordinator) on a host with no live
# claude, agent, agy or grok process, because the upgrade restarts Orca; a busy host is reported as skipped.
# --apply also installs the coordinator's Node on a peer below it (bootstrap-asdf-tools --pin), whatever the peer's own pin file says.
# --apply also runs `orca skills install --all` on each host, which installs and updates the bundled Orca skills.
# --apply never updates agy (#2323): a new agy binary loses the macOS keychain sign-in, and agy has no file credential store to
# switch to. --update-agy updates agy on each host, then probes each with `agy models` in an Orca terminal (an ssh probe says
# signed out on a signed in host), marks a signed out host agy-unavailable and prints one notice naming the hosts to sign in.
# --prune-orca-stale (also run safely for dead-only artifacts during --apply) removes unloaded stale
# com.stablyai.orca.terminal.*.v* launchd jobs, old daemon-v* files, and unreferenced terminal-host-* / orcad-* dirs
# without touching live processes or live daemon versions (#2430).
# Usage: fleet-toolchain-check.sh [--apply] [--drift] [--update-agy] [--prune-orca-stale]
# --drift adds the install drift report below (the size scan runs on every host). Only the wrap-up fleet round passes it; elon-startup.sh does not, because any output there counts as a problem.
# A host with a regression runtime.conf and no E2E_SHARD line fails the check, because the regression fleet skips it.
# Config: FLEET_PULL_CONFIG or fleet-pull.config.json (same hosts as fleet-pull).
# Install drift (#2221): per host node_modules, free disk and drift lines; an issue in FLEET_ISSUE_REPO (default WRAP_UP_ISSUE_REPO, private only) over FLEET_NM_LIMIT_GB (40) or under FLEET_FREE_MIN_GB (50). Reports only, deletes nothing.
# Tests: FLEET_ORCA_APP (Orca.app path), FLEET_TOOLCHAIN_RUN, FLEET_TOOLCHAIN_LATEST_{ORCA,BUN,NODE,PYTHON3}, FLEET_TOOLCHAIN_NODE_INDEX (path), FLEET_TOOLCHAIN_VERSIONS (json; a host may carry "drift": [...] and "orca_hygiene": [...]).
set -u
usage='Usage: fleet-toolchain-check.sh [--apply] [--drift] [--update-agy] [--prune-orca-stale]'
case "${1:-}" in -h | --help) [ $# -eq 1 ] && { echo "$usage"; exit 0; } ;; esac
apply=0 drift=0 update_agy=0 prune_orca_stale=0
for a in "$@"; do
  case "$a" in --apply) apply=1 ;; --drift) drift=1 ;; --update-agy) update_agy=1 ;; --prune-orca-stale) prune_orca_stale=1 ;; *) echo "$usage" >&2; exit 2 ;; esac
done
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=script/lib/find-orca-dir.sh disable=SC1091
. "$here/lib/find-orca-dir.sh"
dotfiles=${DOTFILES_DIR:-$HOME/dotfiles}
state_dir=${AGENT_STATE_DIR:-$HOME/agent-state}
if [ -n "${FLEET_PULL_CONFIG:-}" ]; then
  cfg=$FLEET_PULL_CONFIG
elif [ -f "$here/fleet-pull.config.json" ]; then
  cfg="$here/fleet-pull.config.json"
elif [ -f "$dotfiles/script/fleet-pull.config.json" ]; then
  cfg="$dotfiles/script/fleet-pull.config.json"
else
  cfg="$here/fleet-pull.config.json"
fi

baseline_host=${FLEET_TOOLCHAIN_BASELINE_HOST:-}
if [ -z "$baseline_host" ] && [ -f "$state_dir/coordinator.conf" ]; then
  baseline_host=$(awk '$1 == "coordinator" { print $2; exit }' "$state_dir/coordinator.conf")
fi
if [ -z "$baseline_host" ]; then
  echo "fleet-toolchain-check: missing coordinator in $state_dir/coordinator.conf" >&2
  exit 2
fi

command -v jq >/dev/null 2>&1 || { echo 'fleet-toolchain-check: jq required' >&2; exit 2; }
[ -f "$cfg" ] || { echo "fleet-toolchain-check: missing $cfg" >&2; exit 2; }

run="${FLEET_TOOLCHAIN_RUN:-ssh}"
me=$(hostname -s)
TOOLS="git gh jq python3 shellcheck bun node orca claude agent agy grok"

norm_ver() { printf '%s' "$1" | sed -E 's/^v//; s/^[[:space:]]+|[[:space:]]+$//g'; }
older() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" = "$1" ]; }
same_host() {
  [ "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" = "$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')" ]
}

read_pin() { awk -v t="$1" '$1 == t { print $2; exit }' "$dotfiles/.tool-versions" 2>/dev/null; }

latest_orca() {
  [ -n "${FLEET_TOOLCHAIN_LATEST_ORCA:-}" ] && { norm_ver "$FLEET_TOOLCHAIN_LATEST_ORCA"; return; }
  python3 - <<'PY'
import json, os, time, urllib.request, re
cache = os.path.join(os.environ.get("HOME", "/tmp"), ".cache", "fleet-toolchain-orca-latest.json")
ttl = 6 * 3600
if os.path.isfile(cache):
    try:
        data = json.load(open(cache))
        if time.time() - float(data.get("ts", 0)) < ttl:
            print(re.sub(r"^v", "", data.get("tag", "")))
            raise SystemExit(0)
    except (OSError, ValueError, KeyError, TypeError):
        pass
req = urllib.request.Request(
    "https://api.github.com/repos/stablyai/orca/releases/latest",
    headers={"Accept": "application/vnd.github+json", "User-Agent": "dotfiles-fleet-toolchain"},
)
with urllib.request.urlopen(req, timeout=15) as resp:
    data = json.loads(resp.read().decode())
tag = (data.get("tag_name") or "").lstrip("v")
print(tag)
os.makedirs(os.path.dirname(cache), exist_ok=True)
json.dump({"tag": tag, "ts": time.time()}, open(cache, "w"))
PY
}

latest_bun() {
  [ -n "${FLEET_TOOLCHAIN_LATEST_BUN:-}" ] && { norm_ver "$FLEET_TOOLCHAIN_LATEST_BUN"; return; }
  curl -fsSL https://bun.sh/latest 2>/dev/null | sed 's/^bun-v//'
}

latest_node() {
  [ -n "${FLEET_TOOLCHAIN_LATEST_NODE:-}" ] && { norm_ver "$FLEET_TOOLCHAIN_LATEST_NODE"; return; }
  # Newest LTS on the pinned major; a newer LTS major never raises the target.
  pin=$(read_pin nodejs)
  latest=$(python3 -c '
import json, sys, urllib.request
src, major = sys.argv[1], sys.argv[2].split(".")[0]
try:
    if src.startswith("/"):
        rows = json.load(open(src))
    else:
        req = urllib.request.Request(src, headers={"User-Agent": "dotfiles"})
        with urllib.request.urlopen(req, timeout=15) as r:
            rows = json.load(r)
    for row in rows:
        if row.get("lts") and row["version"].lstrip("v").split(".")[0] == major:
            print(row["version"].lstrip("v")); break
except (OSError, ValueError):
    pass
' "${FLEET_TOOLCHAIN_NODE_INDEX:-https://nodejs.org/dist/index.json}" "${pin:-0}" 2>/dev/null)
  norm_ver "${latest:-$pin}"
}

latest_python3() {
  if [ -n "${FLEET_TOOLCHAIN_LATEST_PYTHON3:-}" ]; then
    norm_ver "$FLEET_TOOLCHAIN_LATEST_PYTHON3"
    return
  fi
  norm_ver "$(read_pin python)"
}

probe_shell() { [ "$drift" = 1 ] && echo "FLEET_DRIFT=1"; cat "$here/lib/app-path.sh" "$here/lib/toolchain-probe.sh"; }

probe_dir=$(mktemp -d)
trap 'rm -rf "$probe_dir"' EXIT

probe_host() { # <host>
  local h=$1 f="$probe_dir/$1" t val out
  [ -f "$f" ] && return 0
  if [ -n "${FLEET_TOOLCHAIN_VERSIONS:-}" ] && jq -e --arg h "$h" 'has($h)' <<<"$FLEET_TOOLCHAIN_VERSIONS" >/dev/null 2>&1; then
    for t in $TOOLS; do
      if jq -e --arg h "$h" --arg t "$t" '.[$h] | has($t)' <<<"$FLEET_TOOLCHAIN_VERSIONS" >/dev/null 2>&1; then
        val=$(jq -r --arg h "$h" --arg t "$t" '.[$h][$t] // ""' <<<"$FLEET_TOOLCHAIN_VERSIONS")
        case "$val" in
          missing) echo "$t missing" ;;
          "" | unreadable) echo "$t unreadable" ;;
          *) echo "$t ok $(norm_ver "$val")" ;;
        esac
      else
        echo "$t missing"
      fi
    done >"$f"
    if jq -e --arg h "$h" '.[$h] | has("e2e_shard")' <<<"$FLEET_TOOLCHAIN_VERSIONS" >/dev/null 2>&1; then
      echo "e2e_shard $(jq -r --arg h "$h" '.[$h].e2e_shard' <<<"$FLEET_TOOLCHAIN_VERSIONS")" >>"$f"
    fi
    jq -r --arg h "$h" '.[$h].drift[]?' <<<"$FLEET_TOOLCHAIN_VERSIONS" >>"$f"
    jq -r --arg h "$h" '.[$h].orca_hygiene[]?' <<<"$FLEET_TOOLCHAIN_VERSIONS" >>"$f"
    return 0
  fi
  if same_host "$h" "$me"; then
    bash -c "$(probe_shell)" >"$f"
    return 0
  fi
  if out=$("$run" -o BatchMode=yes -o ConnectTimeout=8 "$h" "$(probe_shell)" 2>/dev/null) && [ -n "$out" ]; then
    printf '%s\n' "$out" >"$f"
  else
    echo "__host__ unreachable" >"$f"
  fi
}

host_tool_state() { # <host> <tool> -> prints "ok <ver>", "missing", "unreadable", or "unreachable"
  local h=$1 t=$2 f="$probe_dir/$1"
  probe_host "$h"
  if grep -q '^__host__ unreachable$' "$f" 2>/dev/null; then
    echo "unreachable"
    return 0
  fi
  awk -v t="$t" '$1 == t { $1 = ""; sub(/^ /, ""); print; exit }' "$f"
}

host_tool_ver() { # <host> <tool>
  local st
  st=$(host_tool_state "$1" "$2")
  case "$st" in
    ok\ *) printf '%s\n' "${st#ok }" ;;
  esac
}

cfg_hosts=$(jq -r '.hosts[]?' "$cfg")
hosts=""
seen_baseline=0
for h in $cfg_hosts; do
  [ -n "$h" ] || continue
  same_host "$h" "$baseline_host" && seen_baseline=1
done
if [ "$seen_baseline" -eq 0 ]; then
  hosts="$baseline_host"$'\n'"$cfg_hosts"
else
  hosts="$cfg_hosts"
fi

for h in $hosts; do
  [ -n "$h" ] || continue
  probe_host "$h"
done

# On the coordinator, record its versions as the fleet floor. sync.sh push carries the file to the
# other hosts, where session-sync.sh compares local tools against it at session start.
write_floor() {
  local t v tools='{}'
  same_host "$me" "$baseline_host" && [ -d "$state_dir" ] || return 0
  [ "$(host_tool_state "$baseline_host" git)" = unreachable ] && return 0
  # copilot is recorded for install-agent-clis.sh only; the per host check does not require it.
  for t in $TOOLS copilot; do
    v=$(host_tool_ver "$baseline_host" "$t")
    [ -n "$v" ] && tools=$(jq -c --arg t "$t" --arg v "$v" '.[$t] = $v' <<<"$tools")
  done
  jq -n --arg h "$baseline_host" --argjson tools "$tools" '{host: $h, tools: $tools}' >"$state_dir/fleet-floor.json.tmp" &&
    mv "$state_dir/fleet-floor.json.tmp" "$state_dir/fleet-floor.json"
}
write_floor

want_orca=$(latest_orca)
want_bun=$(latest_bun)
want_node=$(latest_node)
want_python3=$(latest_python3)

want_for() { # <tool>
  case "$1" in
    orca) printf '%s' "$want_orca" ;;
    bun) printf '%s' "$want_bun" ;;
    node) printf '%s' "$want_node" ;;
    python3) printf '%s' "$want_python3" ;;
  esac
}

floor_for() { # <tool>
  host_tool_ver "$baseline_host" "$1"
}

rc=0

check_host() { # <host>
  local h=$1 st have need floor t
  if [ "$(host_tool_state "$h" git)" = "unreachable" ]; then
    echo "fleet-toolchain-check: $h unreachable" >&2
    rc=1
    return 0
  fi
  if [ "$(host_tool_state "$h" e2e_shard)" = missing ]; then
    echo "fleet-toolchain-check: $h runtime.conf has no E2E_SHARD" >&2
    rc=1
  fi
  for t in $TOOLS; do
    st=$(host_tool_state "$h" "$t")
    case "$st" in
      missing)
        echo "fleet-toolchain-check: $h $t missing" >&2
        rc=1
        continue
        ;;
      unreadable | "")
        echo "fleet-toolchain-check: $h $t version unreadable" >&2
        rc=1
        continue
        ;;
      ok\ *)
        have="${st#ok }"
        ;;
      *)
        echo "fleet-toolchain-check: $h $t version unreadable" >&2
        rc=1
        continue
        ;;
    esac
    need=$(want_for "$t")
    floor=$(floor_for "$t")
    # The coordinator is measured against latest; peers only against the coordinator,
    # falling back to latest when the coordinator has no version for this tool.
    if same_host "$h" "$baseline_host" || [ -z "$floor" ]; then
      if [ -n "$need" ] && older "$have" "$need"; then
        echo "fleet-toolchain-check: $h $t $have is below latest $need"
      fi
    elif older "$have" "$floor"; then
      echo "fleet-toolchain-check: $h $t $have is below $baseline_host $floor"
    elif older "$floor" "$have"; then
      echo "fleet-toolchain-check: $h $t $have is above $baseline_host $floor"
    fi
  done
  orca_hygiene_host "$h"
}

orca_hygiene_val() { # <host> <key> -> the rest of each "orca_<key>" line
  awk -v k="orca_$2" '$1 == k { $1 = ""; sub(/^ /, ""); print }' "$probe_dir/$1" 2>/dev/null
}

orca_hygiene_host() { # <host>
  local h=$1 v pty agents err
  while IFS= read -r err; do
    [ -n "$err" ] || continue
    echo "fleet-toolchain-check: $h orca hygiene probe failed: $err" >&2
    rc=1
  done < <(orca_hygiene_val "$h" probe_error)
  while IFS=' ' read -r pty agents; do
    [ -n "$pty" ] && [ -n "$agents" ] || continue
    echo "fleet-toolchain-check: $h orca daemon mismatch: orca-terminal-host ($pty) differs from Orca Agents ($agents)"
  done < <(orca_hygiene_val "$h" daemon_mismatch)
  v=$(orca_hygiene_val "$h" stale_launchd | paste -sd' ' -)
  [ -z "$v" ] || echo "fleet-toolchain-check: $h stale Orca launchd jobs: $v"
  v=$(orca_hygiene_val "$h" stale_daemon_file | paste -sd' ' -)
  [ -z "$v" ] || echo "fleet-toolchain-check: $h stale Orca daemon files: $v"
  v=$(orca_hygiene_val "$h" unused_terminal_host | paste -sd' ' -)
  [ -z "$v" ] || echo "fleet-toolchain-check: $h unused Orca terminal-host dirs: $v"
  v=$(orca_hygiene_val "$h" unused_orcad | paste -sd' ' -)
  [ -z "$v" ] || echo "fleet-toolchain-check: $h unused Orca orcad dirs: $v"
}

for h in $hosts; do
  [ -n "$h" ] || continue
  check_host "$h"
done

# Install drift (#2221, docs/agents/fleet-install.md). Reads the probe's drift_ lines; deletes nothing on any host.
nm_limit_gb=${FLEET_NM_LIMIT_GB:-40}
free_min_gb=${FLEET_FREE_MIN_GB:-50}
drift_val() { # <host> <key> -> the rest of each "drift_<key>" line
  awk -v k="drift_$2" '$1 == k { $1 = ""; sub(/^ /, ""); print }' "$probe_dir/$1" 2>/dev/null
}
gb() { awk -v k="${1:-0}" 'BEGIN { printf "%.1f", k / 1048576 }'; }
below() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 < b + 0) }'; }
# One issue per host and condition, only in a private repo: the same guard as wrap-up's round_failed.
drift_issue() { # <title> <body>
  local repo=${FLEET_ISSUE_REPO:-${WRAP_UP_ISSUE_REPO:-}} open
  if [ -z "$repo" ]; then echo "fleet-toolchain-check: issue: no issue repo is set; no issue opened for \"$1\""; return 0; fi
  if ! open=$(gh issue list --repo "$repo" --state open --search "$1 in:title" --limit 100 --json title 2>/dev/null) ||
    ! open=$(printf '%s' "$open" | jq -r --arg t "$1" '[.[] | select(.title == $t)] | length' 2>/dev/null); then
    echo "fleet-toolchain-check: issue: cannot read open issues; retried next run"; return 0
  fi
  [ "$open" -eq 0 ] || return 0
  if [ "$(gh repo view "$repo" --json isPrivate --jq .isPrivate 2>/dev/null)" != true ]; then
    echo "fleet-toolchain-check: issue: $repo is not private or unreadable; no issue opened"; return 0
  fi
  gh issue create --repo "$repo" --title "$1" --body "$2" >/dev/null 2>&1 ||
    echo 'fleet-toolchain-check: issue: could not open the issue; retried next run'
}
drift_host() { # <host>
  local h=$1 v nm free
  [ "$(host_tool_state "$h" git)" = unreachable ] && return 0
  grep -q '^drift_' "$probe_dir/$h" 2>/dev/null || return 0
  v=$(drift_val "$h" node_extra | paste -sd' ' -)
  [ -z "$v" ] || echo "fleet-toolchain-check: $h node versions outside the keep set: $v"
  v=$(drift_val "$h" node_path | head -1)
  [ -z "$v" ] || echo "fleet-toolchain-check: $h first node on PATH is not from asdf: $v"
  ! grep -qx drift_brew_bun "$probe_dir/$h" || echo "fleet-toolchain-check: $h bun is installed by brew; it belongs in ~/.bun"
  nm=$(drift_val "$h" nm_kb | head -1)
  free=$(drift_val "$h" free_kb | head -1)
  echo "fleet-toolchain-check: $h node_modules $(gb "$nm")G (store $(gb "$(drift_val "$h" store_kb | head -1)")G, $(drift_val "$h" store_unused | head -1) entries no worktree uses), free disk $(gb "$free")G"
  if [ -n "$nm" ] && below "$nm_limit_gb" "$(gb "$nm")"; then
    echo "fleet-toolchain-check: $h node_modules is over ${nm_limit_gb}G"
    drift_issue "toolchain: node_modules over ${nm_limit_gb} GB on $h" "node_modules on $h is $(gb "$nm") GB, over the ${nm_limit_gb} GB limit (docs/agents/fleet-install.md). The check only reports; nothing was deleted."
  fi
  if [ -n "$free" ] && below "$(gb "$free")" "$free_min_gb"; then
    echo "fleet-toolchain-check: $h free disk is under ${free_min_gb}G"
    drift_issue "toolchain: free disk under ${free_min_gb} GB on $h" "$h has $(gb "$free") GB free, under the ${free_min_gb} GB floor (docs/agents/fleet-install.md). The check only reports; nothing was deleted."
  fi
}

if [ "$drift" = 1 ]; then
  for h in $hosts; do
    [ -n "$h" ] || continue
    drift_host "$h"
  done
fi

peer_pin() { # <host> <tool> -> coordinator version for a peer below it, "keep" for a peer level or above, empty to update to latest
  local h=$1 t=$2 floor have
  same_host "$h" "$baseline_host" && return 0
  floor=$(floor_for "$t")
  [ -n "$floor" ] || return 0
  have=$(host_tool_ver "$h" "$t")
  if [ -n "$have" ] && ! older "$have" "$floor"; then
    echo keep
  else
    echo "$floor"
  fi
}

orca_target() { # <host> -> the Orca version to install, empty when the host is current or has no Orca
  local h=$1 have pin
  have=$(host_tool_ver "$h" orca)
  [ -n "$have" ] || return 0
  pin=$(peer_pin "$h" orca)
  case "$pin" in
    keep) ;;
    '') [ -n "$want_orca" ] && older "$have" "$want_orca" && printf '%s\n' "$want_orca" ;;
    *) printf '%s\n' "$pin" ;;
  esac
}

apply_shell() { # <claude pin> <bun pin> <dotfiles path on the target> <orca target> <node pin>
  local claude_pin=$1 bun_pin=$2 dot=$3 orca_to=$4 node_pin=${5:-}
  # A peer's checkout can lag the coordinator, so its bootstrap may carry an old node pin: install the coordinator's node after it
  [ "$node_pin" = keep ] && node_pin=
  cat <<EOS
[ -n "\${ZSH_VERSION:-}" ] && emulate -L sh
export PATH="\${FLEET_TOOLCHAIN_PATH:-\$HOME/.local/bin:\$HOME/.bun/bin:\${ASDF_DATA_DIR:-\$HOME/.asdf}/shims:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\$PATH}"
try() { # <label> <command...>: print the label and the last output line when the command fails
  label=\$1
  shift
  if ! err=\$("\$@" 2>&1); then
    last=\$(printf '%s\n' "\$err" | sed '/^[[:space:]]*\$/d' | tail -1)
    echo "__apply_failed__ \$label failed: \${last:-no output}"
    return 1
  fi
}
if command -v brew >/dev/null 2>&1; then
  case "\$(jq --version 2>/dev/null)" in
    *apple*) try "brew install jq" brew install jq ;;
  esac
  try "brew upgrade" brew upgrade git gh jq shellcheck
fi
try bootstrap-asdf-tools bash "$dot/script/bootstrap-asdf-tools.sh" --dotfiles "$dot"
if [ -n '$node_pin' ] && command -v asdf >/dev/null 2>&1; then
  asdf list nodejs 2>/dev/null | tr -d ' *' | grep -qx '$node_pin' || try "asdf install nodejs $node_pin" asdf install nodejs '$node_pin'
  if grep -q '^nodejs ' "\$HOME/.tool-versions" 2>/dev/null; then
    sed -i.bak 's/^nodejs .*/nodejs $node_pin/' "\$HOME/.tool-versions" && rm -f "\$HOME/.tool-versions.bak"
  else
    echo 'nodejs $node_pin' >> "\$HOME/.tool-versions"
  fi
fi
if command -v bun >/dev/null 2>&1; then
  case '$bun_pin' in
    keep) ;;
    '') try "bun upgrade" bun upgrade ;;
    *) try "bun install $bun_pin" bash -c 'set -o pipefail; curl -fsSL https://bun.sh/install | bash -s bun-v$bun_pin' ;;
  esac
fi
if command -v claude >/dev/null 2>&1; then
  case '$claude_pin' in
    keep) ;;
    '') try "claude update" claude update ;;
    *) try "claude install $claude_pin" claude install '$claude_pin' ;;
  esac
fi
if command -v agent >/dev/null 2>&1; then
  try "agent update" env AGENT_CLI_CREDENTIAL_STORE=file agent update
elif command -v cursor-agent >/dev/null 2>&1; then
  try "cursor-agent update" env AGENT_CLI_CREDENTIAL_STORE=file cursor-agent update
fi
$(cat "$here/lib/app-path.sh")
orca_app="\${FLEET_ORCA_APP:-\$(app_path Orca.app)}"
orca_support_dir="\${FLEET_ORCA_SUPPORT_DIR:-\$HOME/Library/Application Support/orca}"
orca_mac() { # <version>: replace Orca.app from the release zip, putting the old one back on failure, and reopen it
  case "\$(uname -m)" in arm64) asset="Orca-\$1-arm64-mac.zip" ;; *) asset="Orca-\$1-mac.zip" ;; esac
  [ -d "\$orca_app" ] || { echo "no \$orca_app"; return 1; }
  dl=\$(mktemp -d) || return 1
  curl -fsSL -o "\$dl/orca.zip" "https://github.com/stablyai/orca/releases/download/v\$1/\$asset" &&
    ditto -x -k "\$dl/orca.zip" "\$dl" || { rm -rf "\$dl"; return 1; }
  [ -d "\$dl/Orca.app" ] || { rm -rf "\$dl"; echo "no Orca.app in \$asset"; return 1; }
  running=0
  pids=\$(pgrep -f "\$orca_app/Contents/MacOS/" || true)
  if pkill -f "\$orca_app/Contents/MacOS/"; then
    running=1
    n=0
    # wait by pid: a pgrep -f loop matches its own command line and never ends
    while [ "\$n" -lt 30 ] && (for pid in \$pids; do kill -0 "\$pid" 2>/dev/null && exit 0; done; exit 1); do sleep 1; n=\$((n + 1)); done
  fi
  daemon_pids=\$(pgrep -f "\$orca_support_dir/daemon-host/macos/terminal-host-.*(orca-terminal-host|Orca Agents)" 2>/dev/null || true)
  pkill -f "\$orca_support_dir/daemon-host/macos/terminal-host-.*orca-terminal-host" 2>/dev/null || true
  pkill -f "\$orca_support_dir/daemon-host/macos/terminal-host-.*Orca Agents" 2>/dev/null || true
  if [ -n "\$daemon_pids" ]; then
    n=0
    while [ "\$n" -lt 15 ] && (for pid in \$daemon_pids; do kill -0 "\$pid" 2>/dev/null && exit 0; done; exit 1); do sleep 1; n=\$((n + 1)); done
  fi
  rm -rf "\$orca_app.old"
  ok=0
  if ! { mv "\$orca_app" "\$orca_app.old" && mv "\$dl/Orca.app" "\$orca_app"; }; then
    [ -d "\$orca_app" ] || mv "\$orca_app.old" "\$orca_app"
    echo "could not replace \$orca_app"
    ok=1
  fi
  rm -rf "\$orca_app.old" "\$dl"
  [ "\$running" = 0 ] || env -u SSH_CONNECTION -u SSH_TTY -u SSH_CLIENT open -g "\$orca_app"
  return "\$ok"
}
orca_arch() { # <version>: install stably-orca-bin, only when the AUR has exactly this version
  aur=\$(yay -Si stably-orca-bin 2>/dev/null | awk -F': *' '/^Version/ { sub(/-[^-]*\$/, "", \$2); print \$2; exit }')
  [ "\$aur" = "\$1" ] || { echo "AUR has \${aur:-nothing}"; return 1; }
  yay -S --noconfirm --needed stably-orca-bin
}
inside_orca() { # true when this script runs under an Orca process, which the upgrade would kill
  p=\$\$
  while :; do
    case "\$p" in '' | *[!0-9]* | 0 | 1) return 1 ;; esac
    case "\$(ps -o comm= -p "\$p" 2>/dev/null)" in *[Oo]rca*) return 0 ;; esac
    p=\$(ps -o ppid= -p "\$p" 2>/dev/null | tr -d ' ')
  done
}
if [ -n '$orca_to' ]; then
  # Claude renames its process to its version, so match the first word of the command line too
  live=\$({ ps -A -o comm=; ps -A -o args= | awk '{ print \$1 }'; } 2>/dev/null | sed 's#.*/##' |
    grep -xE 'claude|agent|agy|grok' | sort -u | tr '\n' ' ')
  up=
  if [ -n "\$live" ]; then
    echo "__orca_skipped__ live agents: \${live% }"
  elif inside_orca; then
    echo "__orca_skipped__ running inside Orca"
  else
    case "\$(uname -s)" in
      Darwin) up=orca_mac ;;
      Linux) if command -v yay >/dev/null 2>&1; then up=orca_arch; else echo "__orca_skipped__ no yay on this host"; fi ;;
      *) echo "__orca_skipped__ no upgrade path for \$(uname -s)" ;;
    esac
  fi
  [ -n "\$up" ] && try "orca upgrade $orca_to" "\$up" '$orca_to' && echo "__orca_upgraded__ $orca_to"
fi
orca_bin="\${FLEET_ORCA_APP_BIN:-\${WRAP_UP_ORCA_APP_BIN:-\$orca_app/Contents/Resources/bin}}/orca"
[ -x "\$orca_bin" ] || orca_bin=\$(command -v orca 2>/dev/null || true)
[ -n "\$orca_bin" ] && try "orca skills install" "\$orca_bin" skills install --all
EOS
  orca_prune_snippet
  echo "true"
}

orca_prune_snippet() {
  cat <<'EOS'
orca_prune_os="${FLEET_PROBE_OS:-$(uname -s)}"
orca_prune_ps_cmd="${FLEET_PROBE_PS_CMD:-ps}"
orca_prune_launchctl_cmd="${FLEET_PROBE_LAUNCHCTL_CMD:-launchctl}"
orca_prune_support="${FLEET_ORCA_SUPPORT_DIR:-$HOME/Library/Application Support/orca}"
orca_prune_remote="${FLEET_ORCA_REMOTE_DIR:-$HOME/.orca-remote}"
orca_prune_ps_ok=0
orca_prune_ps=""
if command -v "$orca_prune_ps_cmd" >/dev/null 2>&1 && orca_prune_ps=$("$orca_prune_ps_cmd" -A -o pid=,args= 2>/dev/null); then
  orca_prune_ps_ok=1
else
  echo "__orca_prune_failed__ ps failed; skipping Orca stale prune"
fi
if [ "$orca_prune_ps_ok" = 1 ] && [ "$orca_prune_os" = Darwin ]; then
  orca_prune_uid=$(id -u)
  orca_prune_lctl=""
  orca_prune_lctl_ok=0
  if command -v "$orca_prune_launchctl_cmd" >/dev/null 2>&1; then
    if orca_prune_lctl=$("$orca_prune_launchctl_cmd" list 2>/dev/null); then
      orca_prune_lctl_ok=1
    else
      echo "__orca_prune_failed__ launchctl list failed; skipping launchd prune"
    fi
  fi
  orca_live_vers=$({
    if [ "$orca_prune_lctl_ok" = 1 ]; then
      printf '%s\n' "$orca_prune_lctl" | awk '
        $1 ~ /^[0-9]+$/ && $3 ~ /^com\.stablyai\.orca\.terminal\..*\.v[0-9]+$/ {
          if (match($3, /\.v[0-9]+$/)) print substr($3, RSTART + 1, RLENGTH - 1)
        }
      '
    fi
    printf '%s\n' "$orca_prune_ps" | awk '
      /Orca Agents\.app\/Contents\/MacOS\/Orca Agents/ && /daemon-v[0-9]+\.sock/ {
        if (match($0, /daemon-v[0-9]+\.sock/)) {
          print substr($0, RSTART + 7, RLENGTH - 12)
        }
      }
    '
  } | sort -u)
  if [ -n "$orca_live_vers" ]; then
    if [ "$orca_prune_lctl_ok" = 1 ] && [ -n "$orca_prune_lctl" ]; then
      printf '%s\n' "$orca_prune_lctl" | awk '
        $1 == "-" && $3 ~ /^com\.stablyai\.orca\.terminal\..*\.v[0-9]+$/ {
          if (match($3, /\.v[0-9]+$/)) print substr($3, RSTART + 1, RLENGTH - 1) " " $3
        }
      ' | while IFS=' ' read -r ver label; do
        [ -n "$label" ] || continue
        if ! printf '%s\n' "$orca_live_vers" | grep -qxF "$ver"; then
          if "$orca_prune_launchctl_cmd" bootout "gui/$orca_prune_uid/$label" 2>/dev/null ||
            "$orca_prune_launchctl_cmd" remove "$label" 2>/dev/null; then
            echo "__orca_pruned__ launchd $label"
          else
            echo "__orca_prune_failed__ launchctl bootout/remove failed for $label"
          fi
        fi
      done
    fi
    if [ -d "$orca_prune_support/daemon" ]; then
      for f in "$orca_prune_support/daemon"/daemon-v*; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        base=$(basename "$f")
        ver=$(printf '%s\n' "$base" | sed -nE 's/^daemon-(v[0-9]+)\..*$/\1/p')
        [ -n "$ver" ] || continue
        if ! printf '%s\n' "$orca_live_vers" | grep -qxF "$ver"; then
          if rm -f "$f" 2>/dev/null && [ ! -e "$f" ] && [ ! -L "$f" ]; then
            echo "__orca_pruned__ daemon_file $base"
          else
            echo "__orca_prune_failed__ failed to remove daemon file $base"
          fi
        fi
      done
    fi
  fi
  if [ -d "$orca_prune_support/daemon-host/macos" ]; then
    for d in "$orca_prune_support/daemon-host/macos"/terminal-host-*; do
      [ -d "$d" ] && [ ! -L "$d" ] || continue
      base=$(basename "$d")
      if ! printf '%s\n' "$orca_prune_ps" | grep -qF "$base"; then
        if rm -rf "$d" 2>/dev/null && [ ! -e "$d" ]; then
          echo "__orca_pruned__ terminal_host $base"
        else
          echo "__orca_prune_failed__ failed to remove terminal-host dir $base"
        fi
      fi
    done
  fi
elif [ "$orca_prune_ps_ok" = 1 ] && [ "$orca_prune_os" = Linux ]; then
  if [ -d "$orca_prune_remote" ]; then
    for d in "$orca_prune_remote"/orcad-*; do
      [ -d "$d" ] && [ ! -L "$d" ] || continue
      base=$(basename "$d")
      if ! printf '%s\n' "$orca_prune_ps" | grep -qF "$base"; then
        if rm -rf "$d" 2>/dev/null && [ ! -e "$d" ]; then
          echo "__orca_pruned__ orcad $base"
        else
          echo "__orca_prune_failed__ failed to remove orcad dir $base"
        fi
      fi
    done
  fi
fi
EOS
}

prune_orca_stale_shell() {
  cat <<'EOS'
[ -n "${ZSH_VERSION:-}" ] && emulate -L sh
export PATH="${FLEET_TOOLCHAIN_PATH:-$HOME/.local/bin:$HOME/.bun/bin:${ASDF_DATA_DIR:-$HOME/.asdf}/shims:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH}"
EOS
  orca_prune_snippet
  echo "true"
}

if [ "$apply" -eq 1 ]; then
  for h in $hosts; do
    [ -n "$h" ] || continue
    [ "$(host_tool_state "$h" git)" = "unreachable" ] && continue
    dot=$dotfiles
    # A peer keeps dotfiles at the same place under its own home, which differs across macOS and Linux
    if ! same_host "$h" "$me"; then
      case "$dotfiles" in
        "$HOME"/*) dot="\$HOME${dotfiles#"$HOME"}" ;;
      esac
    fi
    script=$(apply_shell "$(peer_pin "$h" claude)" "$(peer_pin "$h" bun)" "$dot" "$(orca_target "$h")" "$(peer_pin "$h" node)")
    apply_rc=0
    if same_host "$h" "$me"; then
      out=$(bash -c "$script" 2>"$probe_dir/apply-err") || apply_rc=$?
    else
      out=$("$run" -o BatchMode=yes -o ConnectTimeout=8 "$h" "$script" 2>"$probe_dir/apply-err") || apply_rc=$?
    fi
    # Only marked lines are failures, so a login banner on the host is not one
    while IFS= read -r line; do
      case "$line" in
        __apply_failed__\ *)
          echo "fleet-toolchain-check: $h apply: ${line#__apply_failed__ }"
          rc=1
          ;;
        __orca_skipped__\ *) echo "fleet-toolchain-check: $h apply: orca upgrade skipped, ${line#__orca_skipped__ }" ;;
        __orca_upgraded__\ *) echo "fleet-toolchain-check: $h apply: orca upgraded to ${line#__orca_upgraded__ }" ;;
        __orca_pruned__\ *) echo "fleet-toolchain-check: $h pruned: ${line#__orca_pruned__ }" ;;
        __orca_prune_failed__\ *)
          echo "fleet-toolchain-check: $h apply: ${line#__orca_prune_failed__ }"
          rc=1
          ;;
      esac
    done <<<"$out"
    if [ "$apply_rc" -ne 0 ]; then
      last=$(sed '/^[[:space:]]*$/d' "$probe_dir/apply-err" | tail -1)
      echo "fleet-toolchain-check: $h apply: stopped with exit $apply_rc: ${last:-no output}"
      rc=1
    fi
  done
fi

if [ "$prune_orca_stale" -eq 1 ] && [ "$apply" -eq 0 ]; then
  for h in $hosts; do
    [ -n "$h" ] || continue
    [ "$(host_tool_state "$h" git)" = "unreachable" ] && continue
    script=$(prune_orca_stale_shell)
    prune_rc=0
    if same_host "$h" "$me"; then
      out=$(bash -c "$script" 2>"$probe_dir/prune-err") || prune_rc=$?
    else
      out=$("$run" -o BatchMode=yes -o ConnectTimeout=8 "$h" "$script" 2>"$probe_dir/prune-err") || prune_rc=$?
    fi
    while IFS= read -r line; do
      case "$line" in
        __orca_pruned__\ *) echo "fleet-toolchain-check: $h pruned: ${line#__orca_pruned__ }" ;;
        __orca_prune_failed__\ *)
          echo "fleet-toolchain-check: $h prune-orca-stale: ${line#__orca_prune_failed__ }"
          rc=1
          ;;
      esac
    done <<<"$out"
    if [ "$prune_rc" -ne 0 ]; then
      last=$(sed '/^[[:space:]]*$/d' "$probe_dir/prune-err" | tail -1)
      echo "fleet-toolchain-check: $h prune-orca-stale: stopped with exit $prune_rc: ${last:-no output}"
      rc=1
    fi
  done
fi

# The agy CLI update, only on request (#2323): the update drops the keychain sign-in, so each host is probed right after it.
agy_update_shell() { # <dotfiles path on the target>
  cat <<EOS
[ -n "\${ZSH_VERSION:-}" ] && emulate -L sh
export PATH="\${FLEET_TOOLCHAIN_PATH:-\$HOME/.local/bin:\$HOME/.bun/bin:\${ASDF_DATA_DIR:-\$HOME/.asdf}/shims:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\$PATH}"
command -v agy >/dev/null 2>&1 || { echo __agy_none__; exit 0; }
if err=\$("$1/bin/agy" update 2>&1); then echo __agy_updated__; else echo "__agy_failed__ \$(printf '%s\n' "\$err" | sed '/^[[:space:]]*\$/d' | tail -1)"; fi
true
EOS
}

agy_probe() { # <host>: print in, out or nothing (no proof), from `agy models` in an Orca terminal on the host
  local h=$1 orca=${ORCA_CLI_COMMAND:-orca} env_args=() wt term out
  same_host "$h" "$me" || env_args=(--environment "$h")
  wt=$("$orca" worktree list ${env_args[@]+"${env_args[@]}"} --json 2>/dev/null | python3 -c '
import json, sys
rows = [r for r in json.load(sys.stdin)["result"]["worktrees"] if not r.get("isArchived") and r.get("path")]
rows.sort(key=lambda r: not r.get("isMainWorktree"))
print("path:" + rows[0]["path"] if rows else "")' 2>/dev/null) || wt=
  [ -n "$wt" ] || return 0
  term=$("$orca" terminal create ${env_args[@]+"${env_args[@]}"} --worktree "$wt" --title agy-update-probe \
    --command '"$HOME/dotfiles/bin/agy" models; exit' --json 2>/dev/null |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["result"]["terminal"]["handle"])' 2>/dev/null) || term=
  [ -n "$term" ] || return 0
  "$orca" terminal wait ${env_args[@]+"${env_args[@]}"} --terminal "$term" --for exit --timeout-ms 12000 --json >/dev/null 2>&1 || true
  out=$("$orca" terminal read ${env_args[@]+"${env_args[@]}"} --terminal "$term" --screen --json 2>/dev/null |
    python3 "$here/agy-signin.py" probe-result 2>/dev/null) || out=
  "$orca" terminal close ${env_args[@]+"${env_args[@]}"} --terminal "$term" --json >/dev/null 2>&1 || true
  printf '%s\n' "$out"
}

if [ "$update_agy" -eq 1 ]; then
  signed_out=""
  for h in $hosts; do
    [ -n "$h" ] || continue
    [ "$(host_tool_state "$h" agy)" = "missing" ] && continue
    [ "$(host_tool_state "$h" git)" = "unreachable" ] && continue
    dot=$dotfiles
    if ! same_host "$h" "$me"; then
      case "$dotfiles" in "$HOME"/*) dot="\$HOME${dotfiles#"$HOME"}" ;; esac
    fi
    script=$(agy_update_shell "$dot")
    if same_host "$h" "$me"; then out=$(bash -c "$script" 2>&1) || out="__agy_failed__ exit $?"
    else out=$("$run" -o BatchMode=yes -o ConnectTimeout=8 "$h" "$script" 2>&1) || out="__agy_failed__ ssh exit $?"; fi
    case "$out" in
      *__agy_failed__*) echo "fleet-toolchain-check: $h the agy CLI update failed: $(printf '%s\n' "$out" | sed -n 's/.*__agy_failed__ //p' | tail -1)"; rc=1; continue ;;
      *__agy_updated__*) ;;
      *) continue ;;
    esac
    case "$(agy_probe "$h")" in
      in) python3 "$here/agy-signin.py" clear "$h" || { echo "fleet-toolchain-check: $h agy is signed in but its agy-unavailable mark could not be cleared"; rc=1; } ;;
      out)
        python3 "$here/agy-signin.py" mark "$h" >/dev/null 2>&1 || { echo "fleet-toolchain-check: $h could not be marked agy-unavailable; workers may still start agy there"; rc=1; }
        signed_out="$signed_out $h" ;;
      *) echo "fleet-toolchain-check: $h the agy CLI updated, sign-in state unknown (probe gave no answer); run: bash $dotfiles/script/agy-signin-host.sh $h"; rc=1 ;;
    esac
  done
  if [ -n "$signed_out" ]; then
    echo "fleet-toolchain-check: the update signed agy out on:$signed_out. Sign in on each: bash $dotfiles/script/agy-signin-host.sh <host>"
    rc=1
  fi
fi

exit "$rc"
