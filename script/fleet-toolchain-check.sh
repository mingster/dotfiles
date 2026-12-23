#!/usr/bin/env bash
# Report fleet hosts whose tools are missing or differ from the coordinator, and the coordinator
# when it is below the latest release. Peers follow the coordinator, never the fleet maximum.
# Reuses .tool-versions via bootstrap-asdf-tools for node and python.
# --apply upgrades Orca to the coordinator's version (latest on the coordinator) on a host with no live
# claude, agent, agy or grok process, because the upgrade restarts Orca; a busy host is reported as skipped.
# Node: --apply moves the coordinator to the latest Node (its own when latest is unknown) and each peer below it to the Node the
# coordinator ended on, never down. bootstrap-asdf-tools writes the repo pin into ~/.tool-versions, so every apply sets it again.
# --apply also runs `orca skills install --all` on each host, which installs and updates the bundled Orca skills.
# Orca daemon hygiene (#2430, lib/orca-daemon.sh, docs/agents/fleet-install.md): every run prints each host's orca_ lines and fails
# on orca_probe_error. --prune-orca-stale (also the last step of --apply) deletes only what that report proves unused.
# An idle macOS upgrade stops the old Orca daemons first, and a terminal running anything holds the upgrade back.
# --apply never updates agy (#2323): a new agy binary loses the macOS keychain sign-in, and agy has no file credential store to
# switch to. --update-agy updates agy on each host, then probes each with `agy models` in an Orca terminal (an ssh probe says
# signed out on a signed in host), marks a signed out host agy-unavailable and prints one notice naming the hosts to sign in.
# Usage: fleet-toolchain-check.sh [--apply] [--drift] [--update-agy] [--prune-orca-stale]
# --drift adds the install drift report below (the size scan runs on every host). Only the wrap-up fleet round passes it; elon-startup.sh does not, because any output there counts as a problem.
# A host with a regression runtime.conf and no E2E_SHARD line fails the check, because the regression fleet skips it.
# A host whose host_caps is 0 in agent-state/fleet-config.json never runs that regression, so a missing shard is not a failure.
# A host with a head checks checkout (_checks) fails the check when the Playwright installed there has no matching Chromium (#2866):
# head checks skip browser tests on that host, so nobody runs them. A host left out of browser_hosts in fleet-config.json lacks it on purpose.
# An action run (--apply, --prune-orca-stale, --update-agy) runs the coordinator first and probes it again, then, after all
# actions, probes every host again. Its last line is `fleet-toolchain-check: clean` (exit 0) or `fleet-toolchain-check: left
# for the owner: ...` (exit 1), built from that fresh reading and the failures of the actions. Every failure goes through
# fail(), the only place that sets the exit code, so the two cannot differ. A report-only run prints no closing line.
# A deferred upgrade (a peer behind the coordinator, or an Orca upgrade held back by running work) is listed as deferred=, exit 0.
# Config: FLEET_PULL_CONFIG or fleet-pull.config.json (same hosts as fleet-pull).
# Install drift (#2221): per host node_modules, free disk and drift lines; an issue in FLEET_ISSUE_REPO (default WRAP_UP_ISSUE_REPO, private only) over FLEET_NM_LIMIT_GB (40) or under FLEET_FREE_MIN_GB (50). Reports only, deletes nothing.
# Tests: FLEET_ORCA_APP (Orca.app path), FLEET_TOOLCHAIN_RUN, FLEET_TOOLCHAIN_LATEST_{ORCA,BUN,NODE,PYTHON3}, FLEET_TOOLCHAIN_NODE_INDEX (path), FLEET_TOOLCHAIN_VERSIONS (json; a host may carry "drift": ["drift_nm_kb 123", ...] and "orca_lines": ["orca_probe_error ...", ...], "browser_lines": ["playwright_browser missing ...", ...]),
# FLEET_TOOLCHAIN_VERSIONS_AFTER (same shape, read by the probes of an action run once its actions start).
set -u
usage='Usage: fleet-toolchain-check.sh [--apply] [--drift] [--update-agy] [--prune-orca-stale]'
case "${1:-}" in -h | --help) [ $# -eq 1 ] && { echo "$usage"; exit 0; } ;; esac
apply=0 drift=0 update_agy=0 prune_orca=0
for a in "$@"; do
  case "$a" in --apply) apply=1 ;; --drift) drift=1 ;; --update-agy) update_agy=1 ;; --prune-orca-stale) prune_orca=1 ;; *) echo "$usage" >&2; exit 2 ;; esac
done
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=script/lib/find-orca-dir.sh disable=SC1091
. "$here/lib/find-orca-dir.sh"
# shellcheck source=script/lib/orca-daemon.sh disable=SC1091
. "$here/lib/orca-daemon.sh"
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
  [ -n "$latest" ] # fails when the pin stands in for an unknown latest
}

latest_python3() {
  if [ -n "${FLEET_TOOLCHAIN_LATEST_PYTHON3:-}" ]; then
    norm_ver "$FLEET_TOOLCHAIN_LATEST_PYTHON3"
    return
  fi
  norm_ver "$(read_pin python)"
}

# Prints "playwright_browser ok|missing|unreadable <browser-revision> <app folder>" for each head checks checkout with Playwright.
# The question is the one run-scoped-tests.py asks before it skips a browser test, without the variables a head checks step never
# sees. It runs in a subshell before toolchain-probe.sh, in the host's login shell (zsh on a Mac). perl's alarm stops a stalled bun.
browser_probe() {
  cat <<'EOS'
(
[ -n "${ZSH_VERSION:-}" ] && emulate -L sh
export PATH="${FLEET_TOOLCHAIN_PATH:-$HOME/.local/bin:$HOME/.bun/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH}"
unset PLAYWRIGHT_BROWSERS_PATH XDG_CACHE_HOME
ws=${FLEET_DRIFT_WORKSPACES:-$HOME/orca/workspaces}
for d in "$ws"/*/_checks "$ws"/*/_checks/*; do
  [ -f "$d/node_modules/playwright/package.json" ] || continue
  cd "$d" || continue
  r=$(perl -e 'alarm 10; exec @ARGV' bun -e 'const {chromium}=await import("playwright"); const p=chromium.executablePath(); console.log(require("fs").existsSync(p)?"ok":"missing", p.match(/chromium[^\/\\]*-\d+/)?.[0]??"chromium")' 2>/dev/null)
  case "$r" in "ok "* | "missing "*) ;; *) r="unreadable -" ;; esac
  echo "playwright_browser $r $d"
done
)
EOS
}

probe_shell() { [ "$drift" = 1 ] && echo "FLEET_DRIFT=1"; browser_probe; cat "$here/lib/app-path.sh" "$here/lib/orca-daemon.sh" "$here/lib/toolchain-probe.sh"; }

probe_dir=$(mktemp -d)
trap 'rm -rf "$probe_dir"' EXIT

after_actions=0
probe_host() { # <host>
  local h=$1 f="$probe_dir/$1" t val out fake=${FLEET_TOOLCHAIN_VERSIONS:-}
  [ -f "$f" ] && return 0
  [ "$after_actions" = 0 ] || fake=${FLEET_TOOLCHAIN_VERSIONS_AFTER:-$fake}
  if [ -n "$fake" ] && jq -e --arg h "$h" 'has($h)' <<<"$fake" >/dev/null 2>&1; then
    for t in $TOOLS; do
      if jq -e --arg h "$h" --arg t "$t" '.[$h] | has($t)' <<<"$fake" >/dev/null 2>&1; then
        val=$(jq -r --arg h "$h" --arg t "$t" '.[$h][$t] // ""' <<<"$fake")
        case "$val" in
          missing) echo "$t missing" ;;
          "" | unreadable) echo "$t unreadable" ;;
          *) echo "$t ok $(norm_ver "$val")" ;;
        esac
      else
        echo "$t missing"
      fi
    done >"$f"
    if jq -e --arg h "$h" '.[$h] | has("e2e_shard")' <<<"$fake" >/dev/null 2>&1; then
      echo "e2e_shard $(jq -r --arg h "$h" '.[$h].e2e_shard' <<<"$fake")" >>"$f"
    fi
    jq -r --arg h "$h" '.[$h] | .drift[]?, .orca_lines[]?, .browser_lines[]?' <<<"$fake" >>"$f"
    return 0
  fi
  if same_host "$h" "$me"; then
    { bash -c "$(probe_shell)" >"$f" && [ -s "$f" ]; } || echo "__host__ unreachable" >"$f"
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
# The host running this script is checked too, even when the fleet config leaves it out (#2588). A fixture (FLEET_TOOLCHAIN_VERSIONS)
# names the fleet, so a fixture run never probes the real machine.
seen_me=0
for h in $hosts; do
  same_host "$h" "$me" && seen_me=1
done
if [ "$seen_me" -eq 0 ] && { [ -z "${FLEET_TOOLCHAIN_VERSIONS:-}" ] || jq -e --arg h "$me" 'has($h)' <<<"$FLEET_TOOLCHAIN_VERSIONS" >/dev/null 2>&1; }; then
  hosts="$hosts"$'\n'"$me"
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
  for t in $TOOLS; do
    v=$(host_tool_ver "$baseline_host" "$t")
    [ -n "$v" ] && tools=$(jq -c --arg t "$t" --arg v "$v" '.[$t] = $v' <<<"$tools")
  done
  jq -n --arg h "$baseline_host" --argjson tools "$tools" '{host: $h, tools: $tools}' >"$state_dir/fleet-floor.json.tmp" &&
    mv "$state_dir/fleet-floor.json.tmp" "$state_dir/fleet-floor.json"
}
write_floor

want_orca=$(latest_orca)
want_bun=$(latest_bun)
node_unknown=0
want_node=$(latest_node) || node_unknown=1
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
left='' verdict=0
fail() { left="${left:+$left; }$*"; rc=1; } # the only place that sets the exit code, so it and the closing line agree
# A deferred upgrade (#2586): a peer behind the coordinator, or an Orca upgrade held back by running work. Named, never exit 1.
late='' late_n=0 busy_orca=' '
defer() { case "; $late; " in *"; $*; "*) ;; *) late="${late:+$late; }$*"; late_n=$((late_n+1)) ;; esac; }
host_caps_text=''
if [ -f "$state_dir/fleet-config.json" ]; then
  host_caps_text=$(jq -r '(.host_caps // {}) | to_entries[] | "\(.key)\t\(.value)"' "$state_dir/fleet-config.json" 2>/dev/null || true)
fi
host_takes_no_workers() { # <host> true when host_caps is 0
  local name cap
  while IFS=$'\t' read -r name cap; do
    [ -n "$name" ] || continue
    if same_host "$name" "$1" && [ "${cap-}" = 0 ]; then
      return 0
    fi
  done <<<"$host_caps_text"
  return 1
}
browser_hosts_text=''
if [ -f "$state_dir/fleet-config.json" ]; then
  browser_hosts_text=$(jq -r '.browser_hosts[]?' "$state_dir/fleet-config.json" 2>/dev/null || true)
fi
host_needs_browser() { # <host> true when browser_hosts names it, or when there is no such list
  local name
  [ -n "$browser_hosts_text" ] || return 0
  while IFS= read -r name; do
    ! same_host "$name" "$1" || return 0
  done <<<"$browser_hosts_text"
  return 1
}
browser_host() { # <host>
  local h=$1 key state browser dir
  host_needs_browser "$h" || return 0
  while read -r key state browser dir; do
    [ "$key" = playwright_browser ] || continue
    case "$state" in
      missing)
        echo "fleet-toolchain-check: $h has no Playwright $browser for $dir; on that host run: cd $dir && bunx playwright install chromium" >&2
        fail "$h Playwright $browser missing" ;;
      unreadable)
        echo "fleet-toolchain-check: $h Playwright browser unreadable for $dir" >&2
        fail "$h Playwright browser unreadable" ;;
    esac
  done <"$probe_dir/$h"
}
# Drift fails only the verdict of an action run; a report-only run just prints it
drift_found() { # <host> <report text> <closing line entry>
  echo "fleet-toolchain-check: $1 $2"
  [ "$verdict" = 0 ] || fail "$1 $3"
}

check_host() { # <host>
  local h=$1 st have need floor t
  if [ "$(host_tool_state "$h" git)" = "unreachable" ]; then
    echo "fleet-toolchain-check: $h unreachable" >&2
    fail "$h unreachable"
    return 0
  fi
  if [ "$(host_tool_state "$h" e2e_shard)" = missing ] && ! host_takes_no_workers "$h"; then
    echo "fleet-toolchain-check: $h runtime.conf has no E2E_SHARD" >&2
    fail "$h E2E_SHARD missing"
  fi
  browser_host "$h"
  for t in $TOOLS; do
    st=$(host_tool_state "$h" "$t")
    case "$st" in
      missing)
        echo "fleet-toolchain-check: $h $t missing" >&2
        fail "$h $t missing"
        continue
        ;;
      unreadable | "")
        echo "fleet-toolchain-check: $h $t version unreadable" >&2
        fail "$h $t unreadable"
        continue
        ;;
      ok\ *)
        have="${st#ok }"
        ;;
      *)
        echo "fleet-toolchain-check: $h $t version unreadable" >&2
        fail "$h $t unreadable"
        continue
        ;;
    esac
    need=$(want_for "$t")
    floor=$(floor_for "$t")
    # The coordinator is measured against latest; peers only against the coordinator,
    # falling back to latest when the coordinator has no version for this tool.
    if same_host "$h" "$baseline_host" || [ -z "$floor" ]; then
      if [ -n "$need" ] && older "$have" "$need"; then
        if [ "$t" = orca ] && [[ $busy_orca == *" $h "* ]]; then echo "fleet-toolchain-check: $h $t $have is below latest $need"; defer "$h $t $have below latest $need"
        else drift_found "$h" "$t $have is below latest $need" "$t $have below latest $need"; fi
      fi
    elif older "$have" "$floor"; then
      echo "fleet-toolchain-check: $h $t $have is below $baseline_host $floor"
      [ "$verdict" = 0 ] || defer "$h $t $have below $baseline_host $floor"
    elif older "$floor" "$have"; then
      drift_found "$h" "$t $have is above $baseline_host $floor" "$t $have above $baseline_host $floor"
    fi
  done
}

for h in $hosts; do
  [ -n "$h" ] || continue
  check_host "$h"
done

# Orca daemon hygiene lines from the probe. A host whose reading failed is unknown, which fails the check.
orca_host() { # <host>
  local h=$1 line
  while IFS= read -r line; do
    case "$line" in
      orca_probe_error\ *) echo "fleet-toolchain-check: $h $line" >&2; fail "$h $line" ;;
      orca_daemon_mismatch\ *)
        echo "fleet-toolchain-check: $h $line. $(orca_mismatch_help "${line##* }")"
        [ "$verdict" = 0 ] || fail "$h orca_daemon_mismatch ${line##* }" ;;
      orca_stale_launchd\ * | orca_stale_daemon_file\ * | orca_unused_terminal_host\ * | orca_unused_orcad\ *)
        drift_found "$h" "$line" "$line" ;;
    esac
  done <"$probe_dir/$h"
}

for h in $hosts; do
  [ -n "$h" ] || continue
  orca_host "$h"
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
  ! grep -qx drift_bun_path "$probe_dir/$h" || echo "fleet-toolchain-check: $h ~/.bun/bin is not on the PATH of a non-login shell"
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

node_target() { # <host> -> the Node the host must end on, empty only when there is no version to name
  local h=$1 have floor
  have=$(host_tool_ver "$h" node)
  if same_host "$h" "$baseline_host"; then
    if [ -n "$have" ] && [ "$node_unknown" = 0 ] && older "$have" "$want_node"; then have=$want_node; fi
  else
    floor=$(floor_for node)
    if [ -n "$floor" ] && { [ -z "$have" ] || older "$have" "$floor"; }; then have=$floor; fi
  fi
  # A host with no node to read gets the latest (the repo pin when latest is unknown)
  printf '%s' "${have:-$want_node}"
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
  # Bootstrap writes the repo pin into ~/.tool-versions, so the node block after it runs on every apply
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
# On Intel, brew compiles any formula that has no bottle for this macOS (rustc did, for most of an hour). So install
# or upgrade only when the formula, and each dependency brew would install or upgrade with it, has one.
brew_get() { # <install|upgrade> <formula>
  if [ "\$(uname -s)" != Darwin ] || [ "\$(uname -m)" != x86_64 ]; then
    try "brew \$1 \$2" brew "\$1" "\$2"
    return
  fi
  case "\$(sw_vers -productVersion 2>/dev/null)" in
    11|11.*) tag=big_sur ;;
    12|12.*) tag=monterey ;;
    13|13.*) tag=ventura ;;
    14|14.*) tag=sonoma ;;
    15|15.*) tag=sequoia ;;
    26|26.*) tag=tahoe ;;
    *) echo "__brew_skipped__ \$2: unknown macOS version, not building from source"; return ;;
  esac
  checked=
  if deps=\$(brew deps "\$2" 2>/dev/null); then
    checked=\$(brew info --json=v2 --formula "\$2" \$deps 2>/dev/null | jq -r --arg tag "\$tag" --arg top "\$2" '
      def stale: .outdated or (.installed | length) == 0;
      [.formulae[] | select(.name == \$top or stale)
        | select(.bottle.stable.files // {} | has(\$tag) or has("all") | not) | .name] as \$bare
      | if (.formulae | length) == 0 then empty
        elif any(.formulae[]; .name == \$top and (stale | not)) then "current"
        elif \$bare == [] then "ok" else \$bare | join(" ") end')
  fi
  case "\$checked" in
    current) ;;
    ok) try "brew \$1 \$2" env HOMEBREW_NO_BOTTLE_SOURCE_FALLBACK=1 HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1 brew "\$1" "\$2" ;;
    '') echo "__brew_skipped__ \$2: could not check its bottles, not building from source" ;;
    *) echo "__brew_skipped__ \$2: no \$tag bottle for \$checked, not building from source" ;;
  esac
}
if command -v brew >/dev/null 2>&1; then
  # The Intel check reads formula data, so refresh it first and keep the upgrade from changing it.
  if [ "\$(uname -s)" = Darwin ] && [ "\$(uname -m)" = x86_64 ]; then
    try "brew update" brew update
  fi
  case "\$(jq --version 2>/dev/null)" in
    *apple*) brew_get install jq ;;
  esac
  if [ "\$(uname -s)" = Darwin ] && [ "\$(uname -m)" = x86_64 ]; then
    for formula in git gh jq shellcheck; do brew_get upgrade "\$formula"; done
  else
    try "brew upgrade" brew upgrade git gh jq shellcheck
  fi
fi
try bootstrap-asdf-tools bash "$dot/script/bootstrap-asdf-tools.sh" --dotfiles "$dot"
if [ -n '$node_pin' ]; then
  asdf_sh="\${ASDF_DIR:-\$HOME/.asdf}/asdf.sh"
  if ! command -v asdf >/dev/null 2>&1 && [ -f "\$asdf_sh" ]; then . "\$asdf_sh"; fi
  if ! command -v asdf >/dev/null 2>&1; then
    echo "__apply_failed__ node $node_pin not set: asdf not found"
  else
    node_listed() { asdf list nodejs 2>/dev/null | tr -d ' *' | grep -qxF '$node_pin'; }
    installed=
    node_listed || { try "asdf install nodejs $node_pin" asdf install nodejs '$node_pin' && installed=1; }
    if node_listed; then
      if grep -q '^nodejs ' "\$HOME/.tool-versions" 2>/dev/null; then
        sed -i.bak 's/^nodejs .*/nodejs $node_pin/' "\$HOME/.tool-versions" && rm -f "\$HOME/.tool-versions.bak"
      else
        echo 'nodejs $node_pin' >> "\$HOME/.tool-versions"
      fi
    fi
    if node_listed && [ "\$(awk '\$1 == "nodejs" { print \$2; exit }' "\$HOME/.tool-versions" 2>/dev/null)" = '$node_pin' ]; then
      [ -z "\$installed" ] || echo "__node_installed__ $node_pin"
    else
      echo "__apply_failed__ node $node_pin not set"
    fi
  fi
fi
if command -v bun >/dev/null 2>&1; then
  case '$bun_pin' in
    keep) ;;
    '') try "bun upgrade" bun upgrade ;;
    *) try "bun install $bun_pin" bash -c 'set -o pipefail; curl -fsSL https://bun.sh/install | bash -s bun-v$bun_pin' ;;
  esac
fi
# ~/.bun/bin is the only managed bun (#2588). Brew's copy goes only when the managed one runs, checked by its absolute path.
if command -v brew >/dev/null 2>&1 && { brew list --formula bun >/dev/null 2>&1 || [ -d "\$(brew --prefix 2>/dev/null)/Cellar/bun" ]; }; then
  if [ -x "\$HOME/.bun/bin/bun" ] && "\$HOME/.bun/bin/bun" --version >/dev/null 2>&1; then
    if brew uninstall bun >/dev/null 2>&1; then echo '__bun_removed__ brew bun removed'; else echo '__bun_skipped__ brew uninstall bun failed'; fi
  else
    echo '__bun_skipped__ ~/.bun/bin/bun is missing or does not run'
  fi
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
$(cat "$here/lib/app-path.sh" "$here/lib/orca-daemon.sh")
orca_app="\${FLEET_ORCA_APP:-\$(app_path Orca.app)}"
orca_mac() { # <version>: replace Orca.app from the release zip, putting the old one back on failure, and reopen it
  case "\$(uname -m)" in arm64) asset="Orca-\$1-arm64-mac.zip" ;; *) asset="Orca-\$1-mac.zip" ;; esac
  [ -d "\$orca_app" ] || { echo "no \$orca_app"; return 1; }
  dl=\$(mktemp -d) || return 1
  curl -fsSL -o "\$dl/orca.zip" "https://github.com/stablyai/orca/releases/download/v\$1/\$asset" &&
    ditto -x -k "\$dl/orca.zip" "\$dl" || { rm -rf "\$dl"; return 1; }
  [ -d "\$dl/Orca.app" ] || { rm -rf "\$dl"; echo "no Orca.app in \$asset"; return 1; }
  # Work may have started during the download, so look again before touching anything
  live=\$(live_agents)
  [ -z "\$live" ] || { rm -rf "\$dl"; echo "live agents: \$live"; return 1; }
  why=\$(orca_terminals_idle) || { rm -rf "\$dl"; echo "\$why"; return 1; }
  running=0
  orca_snapshot && [ -n "\$(orca_app_pids "\$orca_app")" ] && running=1
  pkill -f "\$orca_app/Contents/MacOS/" && running=1
  # The old daemons survive quitting Orca; replace the app only after a fresh reading shows everything gone
  if ! { why=\$(orca_wait_app_gone "\$orca_app" 30) && why=\$(orca_stop_daemons); }; then
    rm -rf "\$dl"
    [ "\$running" = 0 ] || env -u SSH_CONNECTION -u SSH_TTY -u SSH_CLIENT open -g "\$orca_app"
    echo "\$why"
    return 1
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
live_agents() { # the agent processes running now, space separated
  # Claude renames its process to its version, so match the first word of the command line too
  { ps -A -o comm=; ps -A -o args= | awk '{ print \$1 }'; } 2>/dev/null | sed 's#.*/##' |
    grep -xE 'claude|agent|agy|grok' | sort -u | tr '\n' ' ' | sed 's/ \$//'
}
orca_failed=0
if [ -n '$orca_to' ]; then
  live=\$(live_agents)
  up=
  if [ -n "\$live" ]; then
    echo "__orca_skipped__ live agents: \$live"
  elif inside_orca; then
    echo "__orca_skipped__ running inside Orca"
  else
    case "\$(uname -s)" in
      Darwin)
        # Checked here, not inside orca_mac, because try captures its output
        if why=\$(orca_terminals_idle); then
          up=orca_mac
        else
          case "\$why" in
            'live terminals: '*) echo "__orca_skipped__ \$why" ;;
            *) echo "__apply_failed__ orca upgrade $orca_to failed: \$why"; orca_failed=1 ;;
          esac
        fi
        ;;
      Linux) if command -v yay >/dev/null 2>&1; then up=orca_arch; else echo "__orca_skipped__ no yay on this host"; fi ;;
      *) echo "__orca_skipped__ no upgrade path for \$(uname -s)" ;;
    esac
  fi
  if [ -n "\$up" ]; then
    if try "orca upgrade $orca_to" "\$up" '$orca_to'; then echo "__orca_upgraded__ $orca_to"; else orca_failed=1; fi
  fi
fi
orca_bin="\${FLEET_ORCA_APP_BIN:-\${WRAP_UP_ORCA_APP_BIN:-\$orca_app/Contents/Resources/bin}}/orca"
[ -x "\$orca_bin" ] || orca_bin=\$(command -v orca 2>/dev/null || true)
[ -n "\$orca_bin" ] && try "orca skills install" "\$orca_bin" skills install --all
# A failed upgrade leaves the host as it is for a person to look at
[ "\$orca_failed" = 1 ] || orca_prune
true
EOS
}

prune_shell() {
  cat <<EOS
[ -n "\${ZSH_VERSION:-}" ] && emulate -L sh
export PATH="\${FLEET_TOOLCHAIN_PATH:-\$HOME/.local/bin:\$HOME/.bun/bin:\${ASDF_DATA_DIR:-\$HOME/.asdf}/shims:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\$PATH}"
$(cat "$here/lib/orca-daemon.sh")
orca_prune
true
EOS
}

run_on_host() { # <host> <apply or prune> <script>: run it there and print its marked lines
  local h=$1 verb=$2 script=$3 out line last host_rc=0
  if same_host "$h" "$me"; then
    out=$(bash -c "$script" 2>"$probe_dir/apply-err") || host_rc=$?
  else
    out=$("$run" -o BatchMode=yes -o ConnectTimeout=8 "$h" "$script" 2>"$probe_dir/apply-err") || host_rc=$?
  fi
  # Only marked lines are failures, so a login banner on the host is not one
  while IFS= read -r line; do
    case "$line" in
      __apply_failed__\ *)
        echo "fleet-toolchain-check: $h $verb: ${line#__apply_failed__ }"
        fail "$h $verb: ${line#__apply_failed__ }"
        ;;
      __brew_skipped__\ *)
        line=${line#__brew_skipped__ }
        echo "fleet-toolchain-check: $h $verb: $line"
        fail "$h ${line%%:*} not upgraded: ${line#*: }"
        ;;
      __orca_skipped__\ *)
        line=${line#__orca_skipped__ }
        echo "fleet-toolchain-check: $h $verb: orca upgrade skipped, $line"
        case "$line" in
          'live agents: '* | 'live terminals: '* | 'running inside Orca') busy_orca="$busy_orca$h "; defer "$h orca upgrade skipped, $line" ;;
          *) fail "$h orca upgrade skipped, $line" ;;
        esac
        ;;
      __bun_removed__\ *) echo "fleet-toolchain-check: $h $verb: ${line#__bun_removed__ }; ~/.bun/bin/bun is the bun source" ;;
      __bun_skipped__\ *)
        line=${line#__bun_skipped__ }
        echo "fleet-toolchain-check: $h $verb: brew bun kept, $line"
        fail "$h brew bun kept, $line"
        ;;
      __node_installed__\ *) echo "fleet-toolchain-check: $h $verb: node ${line#__node_installed__ } installed" ;;
      __orca_upgraded__\ *) echo "fleet-toolchain-check: $h $verb: orca upgraded to ${line#__orca_upgraded__ }" ;;
      __orca_prune__\ *)
        echo "fleet-toolchain-check: $h $verb: orca ${line#__orca_prune__ }"
        case "$line" in *"prune skipped, no live Orca Agents daemon"*) fail "$h orca prune skipped, no live Orca Agents daemon" ;; esac
        ;;
    esac
  done <<<"$out"
  if [ "$host_rc" -ne 0 ]; then
    last=$(sed '/^[[:space:]]*$/d' "$probe_dir/apply-err" | tail -1)
    echo "fleet-toolchain-check: $h $verb: stopped with exit $host_rc: ${last:-no output}"
    fail "$h $verb stopped with exit $host_rc"
  fi
}

# An action run's closing line describes the fleet after the run, so what the reading above found is forgotten
action=0
if [ "$apply" -eq 1 ] || [ "$prune_orca" -eq 1 ] || [ "$update_agy" -eq 1 ]; then
  action=1
  left='' rc=0
  after_actions=1
fi
# The coordinator goes first, so peers follow the versions it ends on
action_hosts="$baseline_host"$'\n'"$(printf '%s\n' $hosts | grep -vixF "$baseline_host")"

if [ "$apply" -eq 1 ]; then
  for h in $action_hosts; do
    [ -n "$h" ] || continue
    [ "$(host_tool_state "$h" git)" = "unreachable" ] && continue
    dot=$dotfiles
    # A peer keeps dotfiles at the same place under its own home, which differs across macOS and Linux
    if ! same_host "$h" "$me"; then
      case "$dotfiles" in
        "$HOME"/*) dot="\$HOME${dotfiles#"$HOME"}" ;;
      esac
    fi
    run_on_host "$h" apply "$(apply_shell "$(peer_pin "$h" claude)" "$(peer_pin "$h" bun)" "$dot" "$(orca_target "$h")" "$(node_target "$h")")"
    # Read the coordinator again, so peers aim at what it ended on
    if same_host "$h" "$baseline_host"; then rm -f "${probe_dir:?}/${baseline_host:?}"; fi
  done
elif [ "$prune_orca" -eq 1 ]; then
  for h in $action_hosts; do
    [ -n "$h" ] || continue
    [ "$(host_tool_state "$h" git)" = "unreachable" ] && continue
    run_on_host "$h" prune "$(prune_shell)"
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
  for h in $action_hosts; do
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
      *__agy_failed__*) msg="update failed: $(printf '%s\n' "$out" | sed -n 's/.*__agy_failed__ //p' | tail -1)"
        echo "fleet-toolchain-check: $h the agy CLI $msg"; fail "$h agy $msg"; continue ;;
      *__agy_updated__*) ;;
      *) continue ;;
    esac
    case "$(agy_probe "$h")" in
      in) python3 "$here/agy-signin.py" clear "$h" || { echo "fleet-toolchain-check: $h agy is signed in but its agy-unavailable mark could not be cleared"; fail "$h agy-unavailable mark not cleared"; } ;;
      out)
        python3 "$here/agy-signin.py" mark "$h" >/dev/null 2>&1 || { echo "fleet-toolchain-check: $h could not be marked agy-unavailable; workers may still start agy there"; fail "$h agy-unavailable mark not written"; }
        signed_out="$signed_out $h"; fail "$h agy signed out, sign in: agy-signin-host.sh $h" ;;
      *) echo "fleet-toolchain-check: $h the agy CLI updated, sign-in state unknown (probe gave no answer); run: bash $dotfiles/script/agy-signin-host.sh $h"; fail "$h agy sign-in unknown" ;;
    esac
  done
  if [ -n "$signed_out" ]; then
    echo "fleet-toolchain-check: the update signed agy out on:$signed_out. Sign in on each: bash $dotfiles/script/agy-signin-host.sh <host>"
  fi
fi

# The verdict: a fresh, silent reading of every host, so only what is still wrong reaches the closing line
if [ "$action" -eq 1 ]; then
  for h in $action_hosts $hosts; do rm -f "${probe_dir:?}/${h:?}"; done
  verdict=1
  [ -n "$want_orca" ] || fail 'latest orca unknown'
  [ -n "$want_bun" ] || fail 'latest bun unknown'
  [ "$node_unknown" = 0 ] || fail 'latest node unknown'
  for h in $hosts; do
    [ -n "$h" ] || continue
    probe_host "$h"
    # A group, not a pipe or $(...): fail must run in this shell
    { check_host "$h"; orca_host "$h"; } >/dev/null 2>&1
  done
  note=''; [ "$late_n" = 0 ] || note="deferred=$late_n ($late)"
  if [ "$rc" = 0 ]; then echo "fleet-toolchain-check: clean${note:+, $note}"; else echo "fleet-toolchain-check: left for the owner: $left${note:+; $note}"; fi
fi

exit "$rc"
