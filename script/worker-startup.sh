#!/usr/bin/env bash
# One entry for daily host health and for starting supervised workers after the host is ready.
# Config: FLEET_PULL_CONFIG or script/fleet-pull.config.json (copy from fleet-pull.config.example.json).
# Usage:
#   worker-startup.sh --host-check
#   worker-startup.sh --pick-host-only --spec FILE
#   worker-startup.sh --close-after-fails --repo owner/name --pr N --comment-file FILE
#   worker-startup.sh --run ID --spec FILE --title TEXT [--role ROLE] [--agent NAME --model ID] [--from HANDLE] [--on ENV]
#         [--route-override REASON] [--sensitive] [--bounded] [--no-ui] [--avoid-family FAMILY] [--avoid-provider PROVIDER] [--tier TIER]
#         [--allow-delivered REASON] [--allow-overlap REASON] [--allow-unreviewed REASON] [--skip-dotfiles-first REASON] [--force-over-cap REASON] [--allow-large REASON]
#         [--force-pull] [--local-only] [--walk-id ID]
#         (--worktree-path PATH | --name NAME --repo SELECTOR [--base-branch REF] | --name NAME --repo SELECTOR --pr N)
# One start per "<repo>#<issue>" (across build/ops roles) and "<repo>#<issue>|<role>" at a time: mkdir locks under
# WORKER_STARTUP_LOCK_DIR (default ~/.local/state/agent-team/startup-locks), taken before any other check and freed when
# Orca returns the dispatch id or on any earlier exit. Held: exit 2 (#2452, #3185).
# A --run start always strictly fast-forwards ~/dotfiles and the target project repo on the worker host under pull_lock,
# never letting the TTL cache bypass them (#3097). Other secondary repos honor FLEET_PULL_TTL_SEC; --host-check always pulls.
# Placed on another host it skips this host's pull and pin check: start-remote-worker.sh pulls that host or refuses the start (#2704).
# --force-pull always pulls here too.
# --pr N with --name and --repo checks out that open pull request's head branch (tracking origin) instead of a new branch (#2508),
# fetched in the remote host's checkout first when placed there. --repo owner/name is the Orca repo whose origin matches.
# A closed, merged, or fork PR is refused, and so is a branch a live worker has checked out (the refusal names that worker).
# --title must be "#<issue>|<role>" (a verifier uses its PR number), else exit 2. It is also set on the worker terminal and pane.
# A builder title without --route-override: this script is the single caller of usage-gate.py pick, once, after placement, with
# --host <placed host> and the task-fit flags (--bounded, --no-ui, --sensitive, --avoid-family, --avoid-provider, --tier; #2374).
# Omitting --agent/--model adopts the picked pair; an explicit pair that disagrees with the pick is refused.
# --tier strong (or a size:L issue) asks for the Strong pick and --tier medium (or a size:M issue) for the medium one;
# strong wins over medium. A size:M Claude start must run the model the pick names (#2499).
# --local-only, or --force-host host-file without --on, starts on this (coordinator) host without placement, for a task that needs
# a file that exists only here. It is judged like --on <this host>. With --on <another host> it exits 2 (#2699).
# A qa-sdet or ux-uat brief that names playground-sign-in.sh or the signed-in admin starts as --local-only (#2819). --on or
# --force-host still places it; a line that rules the sign-in out ("no signed-in admin") does not count.
# --on ENV over its load limit, or naming the coordinator host past its workload budget (5 small jobs or 1 heavy job,
# never both), exits 4 unless --force-host REASON is given; over twice the limit --owner-named-host REASON is needed too (#2505).
# Placement leaves out a macOS host where check-local-network.sh finds the Local Network permission fault and picks again; a host
# named with --on gets the warning line and still starts (#3051).
# An iOS release brief that skips placement onto a host outside ios_release_hosts exits 4; no flag lifts it (#2851).
# A fullstack-dev brief whose title issue a merged PR already closed is refused unless --allow-delivered REASON is given (#1158, #1811).
# A builder start for another repo is refused while a dotfiles issue labeled ready-for-agent (no hold label, with acceptance
# criteria) waits and zero dotfiles workers are active, unless at least one live dotfiles worker is running, FLEET_WATCH=1 is
# running a multi-lane fill with the dotfiles lane scheduled/active, or --skip-dotfiles-first REASON is given (#3185).
# A start whose issue already has a live worker or terminal of the same single-writer class (all build/ops roles share one
# class) or overlapping Allowed files / open PR exits 2 before worktree creation; --allow-overlap REASON overrides (#1839, #3185).
# A builder start whose issue's last closed PR has two FAILs exits 2 until ready-for-agent is added again. --close-after-fails
# closes such a PR and relabels its issues needs-triage.
# A start whose dispatch exists although a later step failed prints the dispatch id and exits 0.
# At work_order.max_workers live workers a hand start (not FLEET_WATCH=1) exits 2 unless --force-over-cap REASON is given (#1957).
# --route-override REASON logs the reason and allows that start. --agent grok --on ENV needs ENV under grok_hosts in the fleet config.
# WORKER_STARTUP_AGY_SIGNIN=exit (fleet watch issue starts only, #1832): an antigravity start that lands on the sign-in screen during
# the readiness poll is undone and exits 10, last stderr line "agy-signin: host=<h> notify" or "... known". Without the variable, or
# when marking the host fails, it falls back to claude in process. A verifier never swaps: it exits 4 (#1966, agy_host_rule).
# Every claude start first pins its permission settings on the worker's host; an unreadable or malformed settings.json exits 2
# (claude_settings_pin, #2818). An interactive Claude prompt after the start stops the dispatch and exits 11, last stderr line "claude-prompt: ...".
# A muggle start needs --worktree-path <slot folder>, outside any git repo (default slots under ~/.cache/agent-team/walks/slot-{1,2});
# before start it archives earlier walk folders, briefs, and reports into walks/archive/, writes <walk-id>/brief.md, and fails closed
# if any stray file remains outside .claude/ and <walk-id>/ (#2953, #3154). With --on ENV (also its ssh name) it runs on ENV.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/dotfiles-fresh.sh
. "$here/lib/dotfiles-fresh.sh"
# shellcheck disable=SC1091
. "$here/lib/pr-review-gates.sh"
# shellcheck source=lib/automation-path.sh
. "$here/lib/automation-path.sh"
# shellcheck source=lib/board-status.sh
. "$here/lib/board-status.sh"
# shellcheck source=lib/worker-role.sh
. "$here/lib/worker-role.sh"
# shellcheck source=lib/node-modules-store.sh
. "$here/lib/node-modules-store.sh"
orca=${ORCA_CLI_COMMAND:-orca}
python3=${PYTHON:-python3}
gh_rest_cli=${GH_REST_CLI:-$here/lib/gh-rest.sh}
agent_state_dir=${AGENT_STATE_DIR:-$HOME/agent-state}
state_dir=${WORKER_STARTUP_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/worker-startup}
mkdir -p "$state_dir"

gh_rest() {
  if [ -x "$gh_rest_cli" ]; then
    "$gh_rest_cli" "$@"
  else
    bash "$gh_rest_cli" "$@"
  fi
}

cwd_repo_slug() {
  git config --get remote.origin.url 2>/dev/null \
    | sed -nE 's#^(git@[^:/]+:|[A-Za-z+]+://[^/]+/)([^/]+/[^/]+)$#\2#p' | sed -E 's#\.git$##' || true
}

resolve_fleet_pull_config() {
  if [ -n "${FLEET_PULL_CONFIG:-}" ]; then
    printf '%s\n' "$FLEET_PULL_CONFIG"
    return
  fi
  if [ -f "$agent_state_dir/fleet-pull.json" ]; then
    printf '%s\n' "$agent_state_dir/fleet-pull.json"
    return
  fi
  if [ -f "$agent_state_dir/fleet-config.json" ] && jq -e 'has("repos") or has("hosts")' "$agent_state_dir/fleet-config.json" >/dev/null 2>&1; then
    printf '%s\n' "$agent_state_dir/fleet-config.json"
    return
  fi
  printf '%s\n' "$here/fleet-pull.config.json"
}

die() { echo "worker-startup: $*" >&2; exit 1; }

# Brief copies (finish block, refs line, preamble, role stamp) live in one folder that goes away when the start exits (#1631).
WORKER_BRIEF_DIR=$(mktemp -d "${TMPDIR:-/tmp}/worker-startup.XXXXXX") || die "cannot make the brief folder"
export WORKER_BRIEF_DIR
STARTUP_LOCK_DIRS=()
# A start's lock goes with the start, on a normal exit, an error, INT or TERM (#2452).
# A start that ends between its placement claim and its worker drops that claim (#2704, #2945).
claim_at_risk=
trap '[ -z "$claim_at_risk" ] || unrecord_placed_claim; release_startup_lock; rm -rf "$WORKER_BRIEF_DIR"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

this_host_name() {
  local name
  name=$(hostname -s 2>/dev/null || true)
  printf '%s' "$name" | tr '[:upper:]' '[:lower:]'
}

need_cmd() { command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"; }

# The usage gate check for one start.
is_other_host() { # <environment>: true when it names a host other than this one (case is kept, only the match ignores it)
  [ -n "$1" ] && [ "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" != "$(this_host_name)" ]
}

usage_gate_check() { # <agent> <model> <title> <environment, empty for this host>
  local extra=()
  # A start with --on naming another host is gated on that host's workers and Claude reading, not this one's (#2136, #2642).
  ! is_other_host "${4:-}" || extra=(--host "$4")
  "$python3" "${USAGE_GATE_CLI:-$here/usage-gate.py}" check --provider "$1" ${2:+--model "$2"} ${extra[@]+"${extra[@]}"} >&2
}

# --- pins (node via asdf in repo .tool-versions, bun via packageManager / engines.bun) ---

nodejs_pin_from_tool_versions() { # <file>
  awk '$1 == "nodejs" { print $2; exit }' "$1"
}

repo_node_tool_versions() { # <repo_dir> : prints first path or nothing
  find "$1" -maxdepth 2 -name .tool-versions -not -path "*/node_modules/*" 2>/dev/null | head -1
}

ensure_node_matches_pin() { # <repo_dir>
  [ -d "$1" ] || return 0
  local tv want have
  tv=$(repo_node_tool_versions "$1") || true
  [ -n "$tv" ] || return 0
  want=$(nodejs_pin_from_tool_versions "$tv")
  [ -n "$want" ] || return 0
  if ! command -v node >/dev/null 2>&1; then
    PATH="$(automation_tool_path):${PATH}"
    export PATH
  fi
  have=$(cd "$(dirname "$tv")" && node --version 2>/dev/null | tr -d v || true)
  have=${have:-}
  [ "$want" = "$have" ] && return 0
  if ! command -v asdf >/dev/null 2>&1; then
    die "asdf not on PATH; cannot align node with pin $want in $tv"
  fi
  if ! asdf list nodejs 2>/dev/null | tr -d ' *' | grep -qx "$want"; then
    asdf install nodejs "$want" >/dev/null || die "asdf install nodejs $want failed"
  fi
  (cd "$(dirname "$tv")" && asdf set nodejs "$want") || die "asdf set nodejs $want failed in $(dirname "$tv")"
  have=$(cd "$(dirname "$tv")" && node --version 2>/dev/null | tr -d v || true)
  [ "$want" = "$have" ] || die "node still ${have:-none} after pin fix, want $want in $1"
}

bun_pin_from_package_json() { # <path>
  python3 -c '
import json, re, sys
path = sys.argv[1]
d = json.load(open(path))
s = d.get("packageManager", "") if isinstance(d.get("packageManager"), str) else ""
s = s[4:] if s.startswith("bun@") else (d.get("engines") or {}).get("bun", "")
m = re.search(r"\d+(\.\d+){0,2}", s if isinstance(s, str) else "")
print(m.group(0) if m else "")
' "$1" 2>/dev/null || true
}

ensure_bun_matches_pin() { # <repo_dir>
  [ -d "$1" ] || return 0
  local pin f have
  pin=
  for f in "$1/package.json" "$1/web/package.json"; do
    [ -f "$f" ] || continue
    pin=$(bun_pin_from_package_json "$f")
    [ -n "$pin" ] && break
  done
  [ -n "$pin" ] || return 0
  export PATH="$HOME/.bun/bin:$PATH"
  have=$(bun --version 2>/dev/null | tr -d '[:space:]v' || true)
  [ -n "$have" ] || die "bun not on PATH; need pinned bun $pin (install bun or fix PATH)"
  [ "$have" = "$pin" ] && return 0
  need_cmd curl
  need_cmd unzip
  local tag="bun-v${pin}"
  if [[ "$pin" != *.* ]]; then
    die "unusable bun pin format: $pin"
  fi
  script_tmp=$(mktemp) || die "mktemp failed"
  curl_cmd=${CURL:-curl}
  "$curl_cmd" -fsSL https://bun.sh/install -o "$script_tmp" || {
    rm -f "$script_tmp"
    die "bun install fetch failed"
  }
  bash -s "$tag" <"$script_tmp" >/dev/null || {
    rm -f "$script_tmp"
    die "bun install $tag failed"
  }
  rm -f "$script_tmp"
  have=$(bun --version 2>/dev/null | tr -d '[:space:]v' || true)
  [ "$have" = "$pin" ] || die "bun still $have after install, want $pin"
}

lockfile_paths() { # <repo_dir>
  local p
  for p in "$1/bun.lockb" "$1/bun.lock" "$1/web/bun.lockb" "$1/web/bun.lock"; do
    [ -f "$p" ] && printf '%s\n' "$p"
  done
}

state_slug() { # path -> safe filename fragment
  printf '%s' "$1" | sed 's/[^A-Za-z0-9._-]/_/g'
}

lock_sha256() { # <file>
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

# The lockfile check: each package dir gets a clone of the shared store entry for its key (lib/node-modules-store.sh, #2217).
# A lockfile that changed since the last recorded check also moves a real node_modules folder aside and links it.
store_link_if_lock_changed() { # <repo_dir>
  [ -d "$1" ] || return 0
  export PATH="$HOME/.bun/bin:$PATH"
  local path slug h new pkgdir relink
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    slug=$(state_slug "$path")
    h=$(lock_sha256 "$path")
    new="$state_dir/bun-lock-${slug}.sha256"
    # Only a lockfile seen to change moves a real folder aside; no state yet is no evidence, so a real folder stays.
    relink=
    if [ -f "$new" ] && [ "$(cat "$new")" != "$h" ]; then relink=--relink-real; fi
    pkgdir=$(dirname "$path")
    [ -f "$pkgdir/package.json" ] || die "missing package.json for lockfile $path"
    nm_store_link ${relink:+"$relink"} "$pkgdir" || die "node_modules store link failed in $pkgdir"
    printf '%s' "$h" >"$new"
  done < <(lockfile_paths "$1")
}

# --- host check: fast-forward main on configured repos (this host only) ---

# One start at a time pulls or prepares a checkout (#2702). fd 9 holds a kernel lock on .git/fleet-pull.lock, the file
# start-remote-worker.sh locks too, so a dead holder frees it and nothing goes stale. Python takes it: macOS has no flock
# command. The shell keeps fd 9 open; commands run under the lock close it, so a background git gc never holds it on.
# All checkouts share one FLEET_PULL_LOCK_WAIT_SEC (default 30) from the first lock, then a held lock exits 4: the host is
# busy, fleet-watch tries again next pass.
pull_lock_end=''
pull_lock() { # <checkout>: frees the lock held before, then takes this one
  pull_unlock
  [ -d "$1/.git" ] || return 0
  pull_lock_end=${pull_lock_end:-$((SECONDS + ${FLEET_PULL_LOCK_WAIT_SEC:-30}))}
  exec 9>"$1/.git/fleet-pull.lock" || die "cannot open the pull lock in $1/.git"
  "$python3" -c '
import fcntl, sys, time
end = time.time() + float(sys.argv[1])
while True:
    try:
        fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
        break
    except BlockingIOError:
        if time.time() >= end:
            sys.exit(1)
        time.sleep(0.2)
' "$((pull_lock_end - SECONDS))" || { echo "worker-startup: refused: pull lock busy, another start is refreshing $1" >&2; exit 4; }
}
pull_unlock() { exec 9>&-; }

FLEET_PULL_SKIPPED=0
fleet_pull_local_repos() {
  local d b strict=${WORKER_STARTUP_STRICT_PULL:-0}
  FLEET_PULL_SKIPPED=0
  for d in "$@"; do
    d=${d/#\~/$HOME}
    pull_lock "$d"
    if [ ! -e "$d/.git" ]; then
      [ "$strict" = 1 ] && die "missing repo $d"
      FLEET_PULL_SKIPPED=1
      echo "skip $d (missing)" >&2
      continue
    fi
    b=$(git -C "$d" branch --show-current 2>/dev/null || true)
    if [ "$b" != main ]; then
      [ "$strict" = 1 ] && die "repo $d not on main (on ${b:-detached})"
      FLEET_PULL_SKIPPED=1
      echo "skip $d (on ${b:-detached})" >&2
      continue
    fi
    if [ -n "$(git -C "$d" status --porcelain --untracked-files=no)" ]; then
      [ "$strict" = 1 ] && die "repo $d is dirty"
      FLEET_PULL_SKIPPED=1
      echo "skip $d (dirty)" >&2
      continue
    fi
    git -C "$d" fetch -q origin 9>&- || die "fetch failed for $d"
    if git -C "$d" merge --ff-only -q origin/main >/dev/null 2>&1 9>&-; then
      behind=$(git -C "$d" rev-list --count HEAD..origin/main 2>/dev/null || echo 1)
      [ "${behind:-1}" = 0 ] || die "repo $d still behind origin/main after pull (not fast-forward)"
      echo "ok   $d $(git -C "$d" rev-parse --short HEAD)"
    else
      die "not fast-forward $d (fix manually; no merge/reset/stash here)"
    fi
  done
  pull_unlock
}

resolve_dotfiles_dir() {
  expand_tilde "${DOTFILES_DIR:-$HOME/dotfiles}"
}

canonical_dir_key() { # <path> -> physical path when it exists, else normalized path
  local p
  p=$(expand_tilde "$1")
  p=${p%/}
  if [ -d "$p" ]; then
    (cd "$p" 2>/dev/null && pwd -P) || printf '%s' "$p"
  else
    printf '%s' "$p"
  fi
}

dir_in_list() { # <dir> [dir...]
  local needle item
  needle=$(canonical_dir_key "$1")
  shift
  for item in "$@"; do
    [ "$(canonical_dir_key "$item")" != "$needle" ] || return 0
  done
  return 1
}

resolve_target_repo_dir() { # <repo_sel> <worktree_path> [role]
  local sel=${1:-} wt=${2:-} role=${3:-} dir='' json id path origin slug common
  if [ -n "${PR_GIT_DIR:-}" ]; then
    printf '%s\n' "$(expand_tilde "$PR_GIT_DIR")"
    return 0
  fi
  if [ -n "$sel" ]; then
    case "$sel" in
      id:*)
        id=${sel#id:}
        json=$("$orca" repo list --json 2>/dev/null) || json=
        dir=$(jq -r --arg id "$id" '.result.repos[]? | select(.id == $id) | .path // empty' <<<"$json" 2>/dev/null | head -1 || true)
        [ -n "$dir" ] || die "missing repo for --repo $sel"
        printf '%s\n' "$(expand_tilde "$dir")"
        return 0 ;;
      path:*)
        printf '%s\n' "$(expand_tilde "${sel#path:}")"
        return 0 ;;
      /*|.*|~*)
        printf '%s\n' "$(expand_tilde "$sel")"
        return 0 ;;
      */*)
        if [ -e "$sel" ]; then
          printf '%s\n' "$(expand_tilde "$sel")"
          return 0
        fi
        json=$("$orca" repo list --json 2>/dev/null) || json=
        while IFS=$'\t' read -r id path; do
          [ -n "$id" ] && [ -n "$path" ] && [ -d "$path" ] || continue
          origin=$(git -C "$path" config --get remote.origin.url 2>/dev/null) || continue
          slug=$(printf '%s' "$origin" | sed -nE 's#^(git@[^:/]+:|[A-Za-z+]+://[^/]+/)([^/]+/[^/]+)$#\2#p' | sed -E 's#\.git$##')
          [ "$slug" = "$sel" ] || continue
          printf '%s\n' "$(expand_tilde "$path")"
          return 0
        done < <(jq -r '.result.repos[]? | select(.id != null and .path != null) | [.id, .path] | @tsv' <<<"$json" 2>/dev/null || true)
        die "missing repo for --repo $sel" ;;
      *)
        if [[ "$sel" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
          json=$("$orca" repo list --json 2>/dev/null) || json=
          dir=$(jq -r --arg id "$sel" '.result.repos[]? | select(.id == $id) | .path // empty' <<<"$json" 2>/dev/null | head -1 || true)
          [ -n "$dir" ] || die "missing repo for --repo $sel"
          printf '%s\n' "$(expand_tilde "$dir")"
          return 0
        fi
        printf '%s\n' "$(expand_tilde "$sel")"
        return 0 ;;
    esac
  fi
  if [ "$role" != muggle ] && [ -n "$wt" ]; then
    wt=$(expand_tilde "$wt")
    if [ -e "$wt/.git" ]; then
      common=$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
      if [ -n "$common" ]; then
        printf '%s\n' "$(dirname "$common")"
        return 0
      fi
    fi
    printf '%s\n' "$wt"
    return 0
  fi
  return 0
}

repo_ready_for_tooling() { # <repo_dir> — same bar as fleet-pull: clean checkout on main
  [ -e "$1/.git" ] || return 1
  [ "$(git -C "$1" branch --show-current)" = main ] || return 1
  [ -z "$(git -C "$1" status --porcelain --untracked-files=no)" ] || return 1
  return 0
}

resolve_placement_config() {
  if [ -n "${FLEET_WATCH_CONFIG:-}" ]; then
    printf '%s\n' "${FLEET_WATCH_CONFIG/#\~/$HOME}"
    return
  fi
  if [ -n "${FLEET_PLACEMENT_CONFIG:-}" ]; then
    printf '%s\n' "${FLEET_PLACEMENT_CONFIG/#\~/$HOME}"
    return
  fi
  printf '%s\n' "${HOME}/.config/fleet-watch/config.json"
}

placement_line_from_json() { # <json>
  "$python3" -c '
import json, sys
r = json.load(sys.stdin)
if r.get("ok"):
    line = "worker-placement: host=%s load_1m=%s" % (r["host"], r["load_1m"])
    if r.get("workers") is not None:
        line += " workers=%s/%s" % (r["workers"], r["cap"])
    print(line)
else:
    reason = r.get("reason") or "unknown"
    loads = r.get("loads") or {}
    refusals = r.get("refusals") or {}
    if refusals:
        print("worker-placement: refused (%s) %s" % (reason, " ".join("%s=%s" % kv for kv in sorted(refusals.items()))))
    elif "worker cap" in reason and not loads:
        parts = " ".join("%s=%s" % (h, v) for h, v in sorted((r.get("workers") or {}).items()))
        print("worker-placement: refused (%s) %s" % (reason, parts))
    elif loads and "repo mapping" not in reason:
        parts = " ".join("%s=%s" % (h, loads[h]) for h in sorted(loads))
        print("worker-placement: refused %s" % parts)
    elif loads:
        parts = " ".join("%s=%s" % (h, loads[h]) for h in sorted(loads))
        print("worker-placement: refused (%s) %s" % (reason, parts))
    else:
        print("worker-placement: refused (%s)" % reason)
' <<<"$1"
}

# With an agent, a host that agent cannot start on is skipped. When that leaves no antigravity host it sets
# WORKER_STARTUP_PLACED_NO_AGY=1 and returns 0, so the caller applies agy_host_rule and picks again (#1966).
resolve_abs_local_path() { # <path> -> absolute path with ~ expanded and trailing / stripped
  local p=${1/#\~/$HOME}
  if [ -d "$p" ]; then
    p=$(cd "$p" && pwd)
  elif [[ "$p" != /* ]]; then
    p=$("$python3" -c 'import os, sys; print(os.path.abspath(sys.argv[1]))' "$p" 2>/dev/null || printf '%s' "$p")
  fi
  printf '%s\n' "${p%/}"
}

# Exit 0 when check-local-network.sh finds the macOS Local Network fault on the host, after logging its line (#3051).
# Any other answer (no lan_endpoints, an endpoint down, no terminal) never holds a host out.
lan_tcc_blocks() { # <host>
  local line ec=0
  [ -f "$here/check-local-network.sh" ] || return 1
  line=$(bash "$here/check-local-network.sh" --host "$1") || ec=$?
  [ "$ec" -eq 20 ] || return 1
  printf '%s\n' "$line" >&2
}

apply_worker_placement() { # <spec_file> [repo_selector] [--record] [agent] -> WORKER_STARTUP_PLACED_ENV, WORKER_STARTUP_PLACED_REPO
  local spec_file=$1 repo_sel=${2:-} record=${3:-} agent_sel=${4:-} json line env_name placed_repo pick_args=() cfg pick_cfg host
  WORKER_STARTUP_PLACED_ENV=
  WORKER_STARTUP_PLACED_REPO=
  WORKER_STARTUP_PLACED_HOST=
  WORKER_STARTUP_PLACED_CFG=
  WORKER_STARTUP_PLACED_CLAIM=
  WORKER_STARTUP_PLACED_NO_AGY=
  cfg=$(resolve_placement_config)
  if [ ! -f "$cfg" ]; then
    echo 'worker-placement: skipped (no fleet config)' >&2
    return 0
  fi
  local orig_repo_path=''
  if [[ "$repo_sel" == path:* ]]; then
    local repo_dir=${repo_sel#path:} repo_json repo_id
    repo_dir=$(resolve_abs_local_path "$repo_dir")
    orig_repo_path=$repo_dir
    if repo_json=$("$orca" repo list --json 2>/dev/null) && jq -e '.result.repos | type == "array"' >/dev/null 2>&1 <<<"$repo_json"; then
      repo_id=$(jq -r --arg p "$repo_dir" '.result.repos[] | select((.path | rtrimstr("/")) == $p) | .id // empty' <<<"$repo_json" | head -1)
      [ -n "$repo_id" ] || die "refused: no Orca repo id for $repo_sel (add it in Orca, or pass --repo id:<id>)"
      repo_sel="id:$repo_id"
    fi
  elif [[ "$repo_sel" == /* || "$repo_sel" == ~* || "$repo_sel" == .* ]]; then
    local repo_dir repo_json repo_id
    repo_dir=$(resolve_abs_local_path "$repo_sel")
    orig_repo_path=$repo_dir
    if repo_json=$("$orca" repo list --json 2>/dev/null) && jq -e '.result.repos | type == "array"' >/dev/null 2>&1 <<<"$repo_json"; then
      repo_id=$(jq -r --arg p "$repo_dir" '.result.repos[] | select((.path | rtrimstr("/")) == $p) | .id // empty' <<<"$repo_json" | head -1)
      [ -z "$repo_id" ] || repo_sel="id:$repo_id"
    fi
  fi
  pick_cfg=$cfg
  pick_args=(pick --spec "$spec_file" --json)
  [ -z "$repo_sel" ] || pick_args+=(--repo "$repo_sel")
  [ -z "$orig_repo_path" ] || pick_args+=(--repo-path "$orig_repo_path")
  # A real start records itself so the next pick counts it before its load shows.
  [ "$record" != --record ] || pick_args+=(--record)
  [ -z "$agent_sel" ] || pick_args+=(--agent "$agent_sel")
  # A strong builder start is heavy weight: it prefers a big host (#2671).
  [ -z "${tier:-}" ] || pick_args+=(--tier "$tier")
  while :; do
    set +e
    json=$("$python3" "$here/worker-placement.py" "${pick_args[@]}" --config "$pick_cfg")
    local ec=$?
    set -e
    [ "$ec" -eq 2 ] && die "worker-placement failed (fleet config unreadable or malformed)"
    [ -n "$json" ] || die "worker-placement failed"
    if [ "$(printf '%s' "$json" | jq -r '.skipped // false')" = true ]; then
      return 0
    fi
    host=$(printf '%s' "$json" | jq -r 'if .ok then .host // empty else empty end')
    if [ -n "$host" ] && [ "$record" = --record ]; then
      WORKER_STARTUP_PLACED_HOST=$host
      WORKER_STARTUP_PLACED_CFG=$cfg
      WORKER_STARTUP_PLACED_CLAIM=$(printf '%s' "$json" | jq -r '.claim // empty')
      claim_at_risk=1
    fi
    if [ -z "$host" ] || ! lan_tcc_blocks "$host"; then break; fi
    # Pick again without this host: cap 0 in a copy of the config is how placement leaves a host out (#3051).
    echo "worker-placement: skip $host (local-network-tcc)" >&2
    unrecord_placed_claim
    jq --arg h "$host" '.host_caps[$h] = 0' "$pick_cfg" >"$WORKER_BRIEF_DIR/placement.json.new"
    mv -f "$WORKER_BRIEF_DIR/placement.json.new" "$WORKER_BRIEF_DIR/placement.json"
    pick_cfg="$WORKER_BRIEF_DIR/placement.json"
  done
  line=$(placement_line_from_json "$json")
  if [ "$(printf '%s' "$json" | jq -r '.ok')" != true ]; then
    echo "$line" >&2
    if [ "$(printf '%s' "$json" | jq -r '.reason // empty')" = 'no eligible host is signed in to agy' ]; then
      WORKER_STARTUP_PLACED_NO_AGY=1
      return 0
    fi
    exit 4
  fi
  printf '%s\n' "$line"
  env_name=$(printf '%s' "$json" | jq -r '.environment // empty')
  WORKER_STARTUP_PLACED_ENV=$env_name
  placed_repo=$(printf '%s' "$json" | jq -r '.repo // empty')
  WORKER_STARTUP_PLACED_REPO=$placed_repo
}

# A start that names its host keeps the same claim a placed one does, so bind and unrecord treat both alike (#2945).
keep_forced_claim() { # <claim json: host, claim> <config>
  WORKER_STARTUP_PLACED_CLAIM=$(jq -r '.claim // empty' <<<"$1")
  [ -n "$WORKER_STARTUP_PLACED_CLAIM" ] || return 0
  WORKER_STARTUP_PLACED_HOST=$(jq -r '.host // empty' <<<"$1")
  WORKER_STARTUP_PLACED_CFG=$2
  claim_at_risk=1
}

# --on skips placement, so judge the named host by the same load rule (worker-placement.py owns it).
# Over its limit: exit 4 naming the host placement would pick, unless --force-host gave a reason.
# The coordinator host (the host this script runs on, read from hostname) is judged by its workload budget, up to 5 small
# jobs or exactly 1 heavy job, never both (#2229). Its refusal is also lifted by --force-host.
# An accepted host is claimed in the same call, and a forced one after its refusal is lifted, so later starts count this one (#2945).
# A host over twice its load limit (worker-placement.py marks it over_double) needs --owner-named-host REASON as well as --force-host; the owner flag lifts nothing else (#2505).
check_forced_host() { # <host> <spec_file> <repo_selector> <force_reason> [owner_reason]
  local host=$1 spec_file=$2 repo_sel=$3 reason=$4 owner=${5:-} cfg json ec check_args=() me orig_repo_path='' repo_dir repo_json repo_id
  me=$(this_host_name)
  cfg=$(resolve_placement_config)
  [ -f "$cfg" ] || return 0
  if [[ "$repo_sel" == path:* || "$repo_sel" == /* || "$repo_sel" == ~* || "$repo_sel" == .* ]]; then
    repo_dir=$(resolve_abs_local_path "${repo_sel#path:}")
    orig_repo_path=$repo_dir
    if repo_json=$("$orca" repo list --json 2>/dev/null) && jq -e '.result.repos | type == "array"' >/dev/null 2>&1 <<<"$repo_json"; then
      repo_id=$(jq -r --arg p "$repo_dir" '.result.repos[] | select((.path | rtrimstr("/")) == $p) | .id // empty' <<<"$repo_json" | head -1)
      [ -z "$repo_id" ] || repo_sel="id:$repo_id"
    fi
  fi
  check_args=(check-host --record --host "$host" --spec "$spec_file" --config "$cfg")
  # The coordinator host (the host this script runs on) is judged by its workload budget: 5 small jobs or 1 heavy job (#2229).
  [ -z "$me" ] || [ "$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')" != "$me" ] || check_args+=(--coordinator)
  [ -z "$repo_sel" ] || check_args+=(--repo "$repo_sel")
  [ -z "$orig_repo_path" ] || check_args+=(--repo-path "$orig_repo_path")
  [ -z "${tier:-}" ] || check_args+=(--tier "$tier")
  set +e
  json=$("$python3" "$here/worker-placement.py" "${check_args[@]}")
  ec=$?
  set -e
  [ "$ec" -eq 2 ] && die "worker-placement failed (fleet config unreadable or malformed)"
  [ -n "$json" ] || die "worker-placement failed"
  if [ "$(printf '%s' "$json" | jq -r '.ok')" = true ]; then
    keep_forced_claim "$json" "$cfg"
    return 0
  fi
  if [ "$(printf '%s' "$json" | jq -r '.over_double // false')" = true ] && [ "$(printf '%s' "$json" | jq -r '.heavy_rule // false')" != true ]; then
    if [ -z "$owner" ]; then
      printf '%s\n' "$(printf '%s' "$json" | jq -r '.line')" >&2
      echo "worker-startup: --force-host does not lift a load over twice the limit; start on $(printf '%s' "$json" | jq -r '.least_loaded // "another host"') or add --owner-named-host REASON to --force-host when the owner named this host" >&2
      exit 4
    fi
    # The owner flag lifts only the over twice mark; the refusal under it still needs --force-host.
    echo "worker-startup: owner-named-host: $owner ($(printf '%s' "$json" | jq -r '.line'))" >&2
  fi
  # --force-host lifts a load or small job limit, never the heavy rule (a heavy job runs alone on the coordinator host, #2229).
  if [ -n "$reason" ] && [ "$(printf '%s' "$json" | jq -r '.heavy_rule // false')" != true ]; then
    echo "worker-startup: force-host: $reason ($(printf '%s' "$json" | jq -r '.line'))" >&2
    json=$("$python3" "$here/worker-placement.py" record --host "$host" --spec "$spec_file" --config "$cfg" ${tier:+--tier "$tier"}) \
      || json='{}'
    keep_forced_claim "$json" "$cfg"
    return 0
  fi
  printf '%s\n' "$(printf '%s' "$json" | jq -r '.line')" >&2
  if [ "$(printf '%s' "$json" | jq -r '.heavy_rule // false')" = true ]; then
    echo 'worker-startup: --force-host does not lift the heavy rule (a heavy job runs alone there)' >&2
  else
    echo 'worker-startup: pass --force-host REASON to start there anyway' >&2
  fi
  exit 4
}

# An iOS release starts only on an ios_release_hosts host (worker-placement.py owns the rule, #2851). It covers every start
# that skips placement, a --worktree-path start included, and no flag lifts it: a reason cannot supply the certificate.
refuse_unsigned_ios_release() { # <host> <spec_file>
  local cfg json ec=0
  cfg=$(resolve_placement_config)
  [ -f "$cfg" ] || return 0
  json=$("$python3" "$here/worker-placement.py" check-host --ios-release-only --host "$1" --spec "$2" --config "$cfg") || ec=$?
  [ -n "$json" ] || die "worker-placement failed (fleet config unreadable or malformed)"
  [ "$ec" -ne 0 ] || return 0
  printf '%s\n' "$(jq -r '.line' <<<"$json")" >&2
  echo 'worker-startup: drop --on, --local-only, --force-host and --worktree-path to let placement pick a signing host; --force-host does not lift this' >&2
  exit 4
}

# One line per start: live workers per host, so the coordinator sees the spread. Never blocks a start.
print_worker_spread() {
  local me out
  me=$(this_host_name)
  out=$("$orca" orchestration worker-list --include-remote --terminal-state active --json --limit 100 2>/dev/null \
    | jq -r --arg me "${me:-local}" '[.result.workers[]? | select(.liveness == "live") | (if .host == "local" then $me else .host end)]
        | group_by(.) | map("\(.[0])=\(length)") | join(" ")' 2>/dev/null) || out=
  echo "worker-startup: live workers ${out:-none}" >&2
}

pick_host_only() {
  local spec='' repo=''
  while [ $# -gt 0 ]; do
    case "$1" in
      --spec)
        [ $# -ge 2 ] || die "need --spec FILE"
        spec=$2
        shift 2 ;;
      --repo)
        [ $# -ge 2 ] || die "need --repo SELECTOR"
        repo=$2
        shift 2 ;;
      *) die "usage: worker-startup.sh --pick-host-only --spec FILE [--repo SELECTOR]" ;;
    esac
  done
  [ -f "$spec" ] || die "spec file not found: $spec"
  refuse_short_repo_id "$repo"
  apply_worker_placement "$spec" "$repo"
}

# --- fleet-pull cache: a --run start within FLEET_PULL_TTL_SEC (default 180) of the last clean pull skips the pull (#2524) ---
# The stamp holds "<epoch> <key>"; the key covers the config path, its repo list and REMOTE_REPO. A missing,
# malformed, future or expired stamp, or another key, means a fresh pull. --force-pull or FLEET_PULL_TTL_SEC=0 always pulls.
fleet_pull_cache=
fleet_pull_age=
fleet_pull_stamp_file() { printf '%s\n' "$state_dir/fleet-pull.stamp"; }

fleet_pull_key() { # <config> -> checksum of what one pull covers
  { printf '%s\n%s\n' "$1" "${REMOTE_REPO:-}"; jq -r '(.repos // [])[]' "$1"; } | cksum | cut -d' ' -f1
}

fleet_pull_fresh() { # <key> -> exit 0 when the stamp for this key is younger than FLEET_PULL_TTL_SEC
  local ttl=${FLEET_PULL_TTL_SEC:-180} at='' key='' now
  case "$ttl" in ''|*[!0-9]*) return 1 ;; esac
  ttl=$((10#$ttl))
  [ "$ttl" -gt 0 ] || return 1
  read -r at key <"$(fleet_pull_stamp_file)" 2>/dev/null || return 1
  case "$at" in ''|*[!0-9]*) return 1 ;; esac
  [ "$key" = "$1" ] || return 1
  now=$(date +%s)
  at=$((10#$at))
  [ "$at" -le "$now" ] && [ $((now - at)) -lt "$ttl" ] || return 1
  fleet_pull_age=$((now - at))
}

fleet_pull_stamp() { # <key>: record a clean pull now
  local f
  f=$(fleet_pull_stamp_file)
  mkdir -p "$(dirname "$f")" && printf '%s %s\n' "$(date +%s)" "$1" >"$f.$$" && mv -f "$f.$$" "$f" || rm -f "$f.$$"
}

host_check() { # [required_repo...]
  need_cmd jq
  local cfg pull=1 req_in=("$@") req=() secondary=() repos=() tooling=() r any_skipped=0
  for r in "${req_in[@]+"${req_in[@]}"}"; do
    [ -n "$r" ] || continue
    if [ "${#req[@]}" -eq 0 ] || ! dir_in_list "$r" "${req[@]}"; then
      req+=("$r")
    fi
  done
  cfg=$(resolve_fleet_pull_config)
  [ -f "$cfg" ] || die "missing config $cfg (copy fleet-pull.config.example.json)"
  # Mandatory repos (~/dotfiles and the target project repo on every worker start) always strictly fast-forward,
  # bypassing the TTL cache (#3097).
  if [ "${#req[@]}" -gt 0 ]; then
    WORKER_STARTUP_STRICT_PULL=1 fleet_pull_local_repos "${req[@]}"
  fi
  if [ -n "$fleet_pull_cache" ] && [ "${WORKER_STARTUP_STRICT_PULL:-0}" != 1 ] \
    && fleet_pull_fresh "$(fleet_pull_key "$cfg")"; then
    pull=
  fi
  while IFS= read -r r; do
    [ -n "$r" ] && repos+=("$r")
  done < <(jq -r '(.repos // [])[]' "$cfg")
  if [ -n "${REMOTE_REPO:-}" ] && [ -e "${REMOTE_REPO/#\~/$HOME}/.git" ]; then
    repos+=("$REMOTE_REPO")
  fi
  [ "${#repos[@]}" -gt 0 ] || die "no repos in $cfg"
  for r in "${repos[@]}"; do
    if [ "${#req[@]}" -eq 0 ] || ! dir_in_list "$r" "${req[@]}"; then
      secondary+=("$r")
    fi
  done
  if [ -n "$pull" ]; then
    if { [ -z "${FLEET_PULL_CONFIG:-}" ] || [ -n "${AGENT_STATE_DIR:-}" ]; } && [ -e "$agent_state_dir/.git" ]; then
      if [ "${#req[@]}" -eq 0 ] || ! dir_in_list "$agent_state_dir" "${req[@]}"; then
        fleet_pull_local_repos "$agent_state_dir"
        [ "$FLEET_PULL_SKIPPED" = 0 ] || any_skipped=1
      fi
    fi
    if [ "${#secondary[@]}" -gt 0 ]; then
      fleet_pull_local_repos "${secondary[@]}"
      [ "$FLEET_PULL_SKIPPED" = 0 ] || any_skipped=1
    fi
    # Never stamp when any repo was skipped (#3097).
    if [ "$any_skipped" = 0 ]; then
      fleet_pull_stamp "$(fleet_pull_key "$cfg")"
    fi
  elif [ "${#secondary[@]}" -gt 0 ]; then
    echo "fleet-pull: skipped secondary repos, last clean pull ${fleet_pull_age}s ago (FLEET_PULL_TTL_SEC=${FLEET_PULL_TTL_SEC:-180}; --force-pull to pull)" >&2
  fi
  tooling=("${repos[@]}")
  for r in "${req[@]+"${req[@]}"}"; do
    dir_in_list "$r" "${tooling[@]}" || tooling+=("$r")
  done
  for r in "${tooling[@]}"; do
    r=${r/#\~/$HOME}
    pull_lock "$r"
    repo_ready_for_tooling "$r" || continue
    ensure_node_matches_pin "$r" 9>&-
    ensure_bun_matches_pin "$r" 9>&-
    store_link_if_lock_changed "$r" 9>&-
  done
  pull_unlock
}

# --- startup lock: one start per <repo>#<issue> (across build/ops roles) and <repo>#<issue>|<role> (#2452, #3185) ---

lock_mtime() { # <path> -> epoch seconds of the last change
  stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0 # GNU first: its `stat -f` is a different command
}

# Remove every lock owned by this process (in reverse acquisition order), never freeing another holder's lock.
release_startup_lock() {
  local idx d
  [ "${#STARTUP_LOCK_DIRS[@]}" -gt 0 ] || return 0
  for ((idx = ${#STARTUP_LOCK_DIRS[@]} - 1; idx >= 0; idx--)); do
    d=${STARTUP_LOCK_DIRS[$idx]}
    [ -n "$d" ] || continue
    case "$(cat "$d/pid" 2>/dev/null || true)" in
      "$$"|'') rm -rf "$d" ;; # no pid: this start ended between its mkdir and its pid write (#3051)
    esac
  done
  STARTUP_LOCK_DIRS=()
}

proc_started() { LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//' || true; } # <pid> -> its start time

# True when the lock may be reaped: its holder pid is dead (or reused by another process), or it records no usable pid and is older than the TTL.
# A live holder is never stale, because a slow worktree or install can legitimately run past the TTL.
startup_lock_stale() { # <lock dir>
  local d=$1 pid started ttl=${WORKER_STARTUP_LOCK_TTL_SEC:-180}
  pid=$(cat "$d/pid" 2>/dev/null || true)
  case "$pid" in
    ''|*[!0-9]*|0|00*) ;; # not a usable pid; 0 would make kill -0 test a whole process group
    *)
      kill -0 "$pid" 2>/dev/null || return 0
      # A live pid is the holder only while its start time matches the one recorded: a reused pid is not.
      started=$(cat "$d/started" 2>/dev/null || true)
      [ -n "$started" ] && [ "$started" != "$(proc_started "$pid")" ] && return 0
      return 1 ;;
  esac
  [ $(($(date +%s) - $(lock_mtime "$d"))) -gt "$ttl" ]
}

# A leading ~ or ~/ is the home folder, so path:~/r and path:$HOME/r name one repo (#2452).
expand_tilde() { # <path>
  case "$1" in
    "~") printf '%s' "$HOME" ;;
    "~/"*) printf '%s' "$HOME/${1#\~/}" ;;
    *) printf '%s' "$1" ;;
  esac
}

# One identity per repo: owner/repo from the remote when known, else the real path of its directory (an id: selector is
# looked up in Orca), else the raw text. So id:, path: and a plain path for one repo give one key (#2452).
canonical_repo_identity() { # <repo selector> <worktree path>
  local sel=${1:-} wt=${2:-} slug dir src
  slug=$(start_repo_slug "$sel" "$wt")
  if [ -n "$slug" ]; then printf '%s' "$slug"; return 0; fi
  for src in sel wt; do
    dir=
    if [ "$src" = wt ]; then
      dir=$wt
    else
      case "$sel" in
        id:*) dir=$("$orca" repo list --json 2>/dev/null | jq -r --arg id "${sel#id:}" '.result.repos[]? | select(.id == $id) | .path // empty' 2>/dev/null | head -1) || dir= ;;
        path:*) dir=${sel#path:} ;;
        /*|.*|~*) dir=$sel ;;
      esac
    fi
    dir=$(expand_tilde "$dir")
    if [ -n "$dir" ] && [ -d "$dir" ]; then (cd "$dir" && pwd -P); return 0; fi
  done
  printf '%s' "${sel:-$wt}"
}

startup_lock_hash() { # <text> -> sha256 hex
  if command -v shasum >/dev/null 2>&1; then
    printf '%s' "$1" | shasum -a 256 | awk '{print $1}'
  else
    printf '%s' "$1" | sha256sum | awk '{print $1}'
  fi
}

# Take the lock only through mkdir, which is atomic on macOS and Linux. A stale lock is reaped under a short-lived
# reap lock (a second mkdir) that rechecks staleness first, so two reapers never delete a lock the other just took.
# Acquisition is retried once after a reap. Exit 2 when a live holder owns it.
reap_stale_startup_lock() { # <lock dir>: true when it was stale and is gone
  local lock=$1 reap="$1.reap" ok=1 seen
  if [ -d "$reap" ] && startup_lock_stale "$reap"; then rm -rf "$reap"; fi
  mkdir "$reap" 2>/dev/null || return 1
  if startup_lock_stale "$lock"; then
    seen=$(cat "$lock/pid" 2>/dev/null || true)
    rm -rf "$lock" && ok=0
    echo "worker-startup: reaped stale startup lock $(basename "$lock") (holder ${seen:-unknown})" >&2
  fi
  rmdir "$reap" 2>/dev/null || true
  return "$ok"
}

acquire_one_startup_lock() { # <root> <key> [repo_slug]
  local root=$1 key=$2 repo_slug=${3:-} lock attempt
  lock="$root/$(startup_lock_hash "$key")"
  for attempt in 1 2; do
    if mkdir "$lock" 2>/dev/null; then
      STARTUP_LOCK_DIRS+=("$lock") # set first, so the exit trap frees it even when the pid write fails
      proc_started "$$" >"$lock/started" 2>/dev/null || true
      [ -z "$repo_slug" ] || printf '%s\n' "$repo_slug" >"$lock/repo" 2>/dev/null || true
      printf '%s\n' "$$" >"$lock/pid" || { release_startup_lock; echo "worker-startup: cannot write the startup lock pid" >&2; exit 1; }
      return 0
    fi
    # A lock gone since the mkdir failed was just reaped by another start: take it on the next attempt.
    if [ ! -d "$lock" ]; then [ "$attempt" = 1 ] && continue; release_startup_lock; die "cannot make the startup lock $lock"; fi
    [ "$attempt" = 1 ] && startup_lock_stale "$lock" && reap_stale_startup_lock "$lock" && continue
    break
  done
  release_startup_lock
  echo "worker-startup: refused: $key startup lock already held" >&2
  exit 2
}

acquire_startup_lock() { # <title> <repo selector> <worktree path or name>
  local root repo_id repo_slug role issue_num=''
  root=${WORKER_STARTUP_LOCK_DIR:-$HOME/.local/state/agent-team/startup-locks}
  repo_id=$(canonical_repo_identity "$2" "$3")
  repo_slug=$(start_repo_slug "$2" "$3")
  role=$(role_from_title "$1" || true)
  case "$1" in "#"[0-9]*"|"*) issue_num=${1#\#}; issue_num=${issue_num%%|*} ;; esac
  mkdir -p "$root" || die "cannot make the startup lock folder $root"
  # Role-agnostic issue lock across all build/ops roles so two writer roles can never race on one issue (#3185).
  if [ -n "$issue_num" ] && [ "$issue_num" -gt 0 ] 2>/dev/null && is_writer_role "$role"; then
    acquire_one_startup_lock "$root" "$repo_id#$issue_num" "$repo_slug"
  fi
  acquire_one_startup_lock "$root" "$repo_id#${1#\#}" "$repo_slug"
}

# --- --run: optional worktree create (non-cursor), then delegate ---

# Finish lines every builder brief carries (#1675, #1676). A builder cannot report done without a cold review at its head.
builder_review_line() {
  printf -- '- Before `worker_done`, run the cold review yourself: `bash ~/dotfiles/script/pr-review.sh <pr> <head sha>`. It starts a fresh reviewer, so a builder is allowed to. FAIL: fix, push, rerun until PASS.\n'
}
# The builder fixes Review and Checks in place, then hands the PR to fleet-watch, which owns the Verdict and the merge.
# The phrase "hand the PR to fleet-watch" marks the line; it replaced "stay on the PR until it merges" (#2245, #2361).
builder_stay_line() {
  printf -- '- After Review PASS, hand the PR to fleet-watch: fix Review and Checks failures in place until Checks are green and `Review: PASS` lands at your final head, then run `orca worktree set --worktree active --workspace-status in-review` and send `worker_done` at once. fleet-watch owns the Verdict and the merge, so never wait for them. Name any open stage (Verdict or Merge) in `worker_done`. This holds even where an earlier line says to wait for the merge.\n'
}
builder_sections_line() {
  printf -- '- PR body sections (checked by `bash ~/dotfiles/script/check-pr-body.sh <body file>` before the PR opens): at most 40 lines per `worker.md`, ordered `##` headings `Why`, `What changed`, `Scope`, `Tradeoffs`, `Blast Radius`, `Verification` (empty ones dropped), concise verify command and result in `## Verification` (put long logs and tables in a PR comment), plus the issue closing line, the `Builder:` line (agent and model), and required metadata (`Readers:`, `Perf:`, `Mobile parity:`, `Decisions:` when required).\n'
}
builder_p0_ripple_line() {
  printf -- '- P0 test/E2E-seed ripple exemption: directly broken consumer test and E2E seed files (`*.test.*`, `*.spec.*`, `*Tests.swift`, `*Test.kt`, `test_*.py`, `e2e/helpers/*`, `api/e2e/*`) are permitted alongside `Allowed files`. Unlisted production source files stay strictly forbidden.\n'
}
builder_is_p0() { # <spec_file> <title>
  [ -n "${labels_num:-}" ] && [ "${labels_rc:-1}" -eq 0 ] || return 1
  grep -qxE 'P0|bug' <<<"${labels_text:-}"
}
verifier_rule4_line() {
  printf -- '- Verification bar (`worker.md` Rule 4): hold only for regressions at this head or a bug a user would hit; report a pre-existing base failure in one line.\n'
}

# The fixed Finish steps are not the author's to write (#968). A brief with no "## Finish" heading gets the
# standard block appended in a copy; the original is untouched. Prints the spec path to use.
with_finish_block() { # <spec_file> <run_id> <agent> <model> [title]
  local spec_file=$1 agent=${3:-} model=${4:-} title=${5:-} out
  local builder_line="" is_verifier=0
  if [ -n "$agent" ] && [ -n "$model" ]; then
    builder_line="Builder: agent=$agent model=$model"
  fi
  if is_verifier_start "$spec_file" "$title" \
    || grep -qiE '^Role:[[:space:]]*(qa-sdet|secops-finops|reviewer)\b|^Type:[[:space:]]*(verify|review)\b' "$spec_file"; then
    is_verifier=1
  fi
  if grep -qE '^## Finish([[:space:]]|$)' "$spec_file"; then
    local need_builder=0 need_review=0 need_sections=0 need_stay=0 need_rule4=0 need_p0_ripple=0
    if grep -qi 'fullstack-dev' "$spec_file"; then
      [ -n "$builder_line" ] && ! grep -qF "$builder_line" "$spec_file" && need_builder=1
      grep -qF 'pr-review.sh' "$spec_file" || need_review=1
      grep -qF 'PR body sections' "$spec_file" || need_sections=1
      grep -qF 'hand the PR to fleet-watch' "$spec_file" || need_stay=1
      if ! grep -qF 'P0 test/E2E-seed ripple exemption' "$spec_file" && builder_is_p0 "$spec_file" "$title"; then
        need_p0_ripple=1
      fi
    fi
    if [ "$is_verifier" -eq 1 ]; then
      grep -qF 'hold only for regressions at this head' "$spec_file" || need_rule4=1
    fi
    if [ $((need_builder + need_review + need_sections + need_stay + need_rule4 + need_p0_ripple)) -gt 0 ]; then
      out=$(mktemp "$WORKER_BRIEF_DIR/spec.XXXXXX") || die "cannot write the spec copy"
      cp "$spec_file" "$out"
      [ "$need_builder" -eq 0 ] || printf -- '- Put the line `%s` in the PR body.\n' "$builder_line" >>"$out"
      [ "$need_review" -eq 0 ] || builder_review_line >>"$out"
      [ "$need_sections" -eq 0 ] || builder_sections_line >>"$out"
      [ "$need_stay" -eq 0 ] || builder_stay_line >>"$out"
      [ "$need_p0_ripple" -eq 0 ] || builder_p0_ripple_line >>"$out"
      [ "$need_rule4" -eq 0 ] || verifier_rule4_line >>"$out"
      printf '%s\n' "$out"
      return 0
    fi
    printf '%s\n' "$spec_file"
    return 0
  fi
  out=$(mktemp "$WORKER_BRIEF_DIR/spec.XXXXXX") || die "cannot write the spec copy"
  cp "$spec_file" "$out"
  {
    printf '\n## Finish\n'
    printf -- '- Self-review the diff before you hand off.\n'
    if grep -qi 'fullstack-dev' "$spec_file"; then
      printf -- '- Open a PR with the issue closing line, a line `%s`.\n' "${builder_line:-Builder: agent=<agent> model=<model>}"
      builder_sections_line
      printf -- '- Wait until `gh pr checks <n> --watch --fail-fast` (or `gh run list --branch <branch> --limit 3`) shows the checks passing at your final head. Never send worker_done with red or pending checks.\n'
      builder_review_line
      builder_stay_line
      ! builder_is_p0 "$spec_file" "$title" || builder_p0_ripple_line
    fi
    if [ "$is_verifier" -eq 1 ]; then
      verifier_rule4_line
    fi
    printf -- '- When this work has a pull request, run `orca worktree set --worktree active --workspace-status in-review` before `worker_done`. When it has no pull request, run `orca worktree set --worktree active --workspace-status completed` before `worker_done`. Then send `worker_done` with the send command from your preamble, without a `--run` flag. Never wait for a reply. Never contact the user.\n'
  } >>"$out"
  printf '%s\n' "$out"
}

# A title "#<issue>|<role>" names the started issue, so the brief copy carries "Refs #<issue>" as its first Refs line
# (#1201). guard-bash.py reads a builder's live Allowed files from that line, so a brief that quotes another issue first
# gets the started one put above it (#3430). A verifier title holds a PR number, so its brief gets the line only when it
# names no issue at all. Keeps any leading worker.md kickoff line on line 1. Prints the spec path to use.
with_refs_line() { # <spec_file> <title>
  local spec_file=$1 issue out first_line first_refs
  case "$2" in "#"[0-9]*"|"*) issue=${2#\#}; issue=${issue%%|*} ;; *) printf '%s\n' "$spec_file"; return 0 ;; esac
  case "$issue" in *[!0-9]*) printf '%s\n' "$spec_file"; return 0 ;; esac
  first_refs=$(grep -m1 -E '^Refs:?[[:blank:]]+([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+|dotfiles)?#[0-9]+' "$spec_file" \
    | sed -E 's/^[^#]*#([0-9]+).*/\1/' || true)
  if [ "$first_refs" = "$issue" ]; then
    printf '%s\n' "$spec_file"
    return 0
  fi
  if is_verifier_start "$spec_file" "$2" \
    && grep -qE '(Refs|Closes|Fixes|Resolves):?[[:space:]]+[A-Za-z0-9_./-]*#[0-9]+' "$spec_file"; then
    printf '%s\n' "$spec_file"
    return 0
  fi
  out=$(mktemp "$WORKER_BRIEF_DIR/spec.XXXXXX") || die "cannot write the spec copy"
  first_line=$(head -n 1 "$spec_file" 2>/dev/null || true)
  if grep -qE '^Read (.+/)?poteto-mode/worker\.md before anything else\.$' <<<"$first_line"; then
    {
      printf '%s\n\nRefs #%s\n' "$first_line" "$issue"
      tail -n +2 "$spec_file"
    } >"$out"
  else
    { printf 'Refs #%s\n' "$issue"; cat "$spec_file"; } >"$out"
  fi
  printf '%s\n' "$out"
}

usage_run() {
  echo "usage: worker-startup.sh --run ID --spec FILE --title TEXT [--role ROLE] [--agent NAME --model ID] [--from HANDLE] [--on ENV [--force-host REASON] [--owner-named-host REASON]] [--route-override REASON] [--sensitive] [--bounded] [--no-ui] [--avoid-family FAMILY] [--avoid-provider PROVIDER] [--tier TIER] [--allow-overlap REASON] [--allow-unreviewed REASON] [--skip-dotfiles-first REASON] [--force-over-cap REASON] [--allow-large REASON] [--force-pull] [--local-only]" >&2
  echo "          (--worktree-path PATH | --name NAME --repo SELECTOR [--base-branch REF] | --name NAME --repo SELECTOR --pr N)" >&2
  echo "       worker-startup.sh --run ID --task ID --retry-of DISPATCH_ID --worktree SELECTOR --agent NAME --from HANDLE [--model ID]" >&2
  exit 2
}

# R10 (#3181): sales-marketing is retired as a one-off worker role; route all sales work to bot:sales-agent.
refuse_retired_role() { # <explicit_role> <title>
  local r=${1:-} tr=''
  [ -z "${2:-}" ] || tr=$(role_from_title "$2" || true)
  if [ "$r" = sales-marketing ] || [ "$tr" = sales-marketing ]; then
    echo "worker-startup: refused: role sales-marketing is retired; send a handoff to bot:sales-agent instead (orca orchestration send --to bot:sales-agent --type handoff)" >&2
    exit 2
  fi
}

# Same model-family map as usage-gate.py family().
model_family_of() { # <agent> <model> -> claude|gpt|composer|grok|gemini|""
  local a=${1:-} m=${2:-}
  case "$m" in
    claude-*|sonnet*|opus*|fable*|haiku*) printf 'claude' ;;
    gpt-*) printf 'gpt' ;;
    composer*) printf 'composer' ;;
    grok*) printf 'grok' ;;
    gemini-*) printf 'gemini' ;;
    *) [ "$a" = claude ] && printf 'claude' || true ;;
  esac
}

# Resolve the coordinator's model family for cross-family architect-pm enforcement (R11, #3181).
resolve_coordinator_family() {
  if [ -n "${COORDINATOR_FAMILY:-}" ]; then
    printf '%s' "$COORDINATOR_FAMILY" | tr '[:upper:]' '[:lower:]'
    return 0
  fi
  if [ -n "${COORDINATOR_AGENT:-}" ] || [ -n "${COORDINATOR_MODEL:-}" ]; then
    model_family_of "${COORDINATOR_AGENT:-}" "${COORDINATOR_MODEL:-}"
    return 0
  fi
  if [ "${CLAUDECODE:-}" = 1 ] || [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] || [ -n "${CLAUDE_SESSION_ID:-}" ]; then
    printf 'claude'
    return 0
  fi
  if [ -n "${ANTIGRAVITY_AGENT:-}" ]; then
    printf 'gemini'
    return 0
  fi
}

# R11 (#3181): architect-pm must run on a different model family than the coordinator.
# Skips FLEET_WATCH=1 starts (fleet-watch avoids the author's family itself).
# Refuses same-family models on hand starts unless --route-override is given.
enforce_architect_pm_cross_family() { # <agent> <model> <route_override>
  local req_agent=$1 req_model=$2 override=${3:-} coord_fam req_fam
  if [ "${FLEET_WATCH:-}" = 1 ]; then
    echo "worker-startup: R11 cross-family check skipped for fleet-watch start ($req_agent/$req_model)" >&2
    return 0
  fi
  coord_fam=$(resolve_coordinator_family)
  req_fam=$(model_family_of "$req_agent" "$req_model")
  [ -n "$req_fam" ] || return 0
  if [ -n "$coord_fam" ] && [ "$req_fam" = "$coord_fam" ]; then
    if [ -n "$override" ]; then
      log_route_override "architect-pm" "$req_agent" "$override"
      return 0
    fi
    echo "worker-startup: refused: architect-pm model $req_agent/$req_model is in the same family ($req_fam) as coordinator ($coord_fam); pick a cross-family model with usage-gate.py pick --role architect-pm --avoid-family $coord_fam" >&2
    exit 2
  fi
  if [ -n "${avoid_family:-}" ] && [ "$req_fam" = "$avoid_family" ]; then
    if [ -n "$override" ]; then
      log_route_override "architect-pm" "$req_agent" "$override"
      return 0
    fi
    echo "worker-startup: refused: architect-pm model $req_agent/$req_model matches --avoid-family $avoid_family; pick a cross-family model with usage-gate.py pick --role architect-pm --avoid-family $avoid_family" >&2
    exit 2
  fi
}

# R12(3) (#3181): refuse --spec paths under /tmp/ (or /private/tmp/), requiring ~/agent-state/briefs/.
refuse_tmp_spec() { # <spec_path>
  local raw=$1 exp real_path dir base home_real home_parent is_tmp=0
  exp=$(expand_tilde "$raw")
  real_path=$exp
  if [ -e "$exp" ] || [ -L "$exp" ]; then
    real_path=$("$python3" -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$exp" 2>/dev/null || printf '%s' "$exp")
  else
    dir=$(dirname "$exp")
    base=$(basename "$exp")
    if [ -d "$dir" ]; then
      real_path="$(cd -P "$dir" 2>/dev/null && pwd -P)/$base"
    fi
  fi
  case "$exp" in /tmp|/tmp/*|/private/tmp|/private/tmp/*) is_tmp=1 ;; esac
  case "$real_path" in /tmp|/tmp/*|/private/tmp|/private/tmp/*) is_tmp=1 ;; esac
  [ "$is_tmp" = 1 ] || return 0
  if [ "${FLEET_WATCH:-}" = 1 ]; then
    case "$(basename "$exp")" in fleet-watch-spec-*) return 0 ;; esac
  fi
  if [ "${WORKER_STARTUP_STRICT_SPEC_DIR:-0}" != 1 ] && [ -n "${HOME:-}" ]; then
    home_real=$("$python3" -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$HOME" 2>/dev/null || printf '%s' "$HOME")
    home_parent=$(dirname "$home_real")
    case "$home_parent" in
      /tmp/?*|/private/tmp/?*)
        case "$real_path" in
          "$home_parent"/*) return 0 ;;
        esac ;;
    esac
  fi
  echo "worker-startup: refused: --spec $raw is under /tmp/; save briefs under ~/agent-state/briefs/ instead" >&2
  exit 2
}

# R12(4) (#3181): df disk-space preflight check on the target host/worktree root; fails closed below WORKER_STARTUP_MIN_FREE_MB (default 2048 MB).
disk_preflight_probe() { # <path> <min_mb>
  local target=$1 min_mb=$2 dir=$1 kb avail_mb
  while [ -n "$dir" ] && [ ! -d "$dir" ] && [ "$dir" != "/" ]; do
    dir=$(dirname "$dir")
  done
  [ -d "$dir" ] || dir=$HOME
  kb=$(df -Pk "$dir" 2>/dev/null | awk 'NR == 2 { print $4 }') || kb=''
  case "$kb" in
    ''|*[!0-9]*)
      echo "worker-startup: refused: disk-space preflight could not read free space on $dir" >&2
      return 4 ;;
  esac
  avail_mb=$((kb / 1024))
  if [ "$avail_mb" -lt "$min_mb" ]; then
    echo "worker-startup: refused: low disk space on $(hostname -s 2>/dev/null || echo host) ($dir): ${avail_mb}MB free < ${min_mb}MB minimum" >&2
    return 4
  fi
  return 0
}

check_disk_space_preflight() { # <target_dir> [environment]
  local target=${1:-$HOME} env=${2:-} min_mb=${WORKER_STARTUP_MIN_FREE_MB:-2048} rc=0
  case "$min_mb" in
    ''|*[!0-9]*)
      unrecord_placed_claim
      echo "worker-startup: refused: disk-space preflight invalid WORKER_STARTUP_MIN_FREE_MB=$min_mb" >&2
      exit 4 ;;
  esac
  min_mb=$((10#$min_mb))
  [ "$min_mb" -gt 0 ] || return 0
  if ! is_other_host "$env"; then
    disk_preflight_probe "$target" "$min_mb" || rc=$?
    if [ "$rc" -ne 0 ]; then
      unrecord_placed_claim
      exit "$rc"
    fi
    return 0
  fi
  local cmd rrc
  cmd="bash -c $(printf '%q' "$(declare -f disk_preflight_probe); disk_preflight_probe $(printf '%q' "$target") $min_mb")"
  cmd="$cmd; rc=\$?; echo DISK_PREFLIGHT_RC=\$rc; exit \$rc"
  rrc=$(remote_marker_rc "$env" "$target" "$cmd" DISK_PREFLIGHT_RC) || {
    echo "worker-startup: refused: disk-space preflight could not read free space on $env ($target)" >&2
    return 4
  }
  case "$rrc" in
    0) return 0 ;;
    *)
      echo "worker-startup: refused: disk-space preflight failed on $env ($target, exit $rrc)" >&2
      return 4 ;;
  esac
}

# R12(1) (#3181): before starting --pr <n> for a builder/rework worker, refuse if a live qa-sdet verifier still holds that PR.
refuse_pr_held_by_live_verifier() { # <run> <pr> <branch>
  local run=$1 pr=$2 branch=${3:-} workers='' tasks='' hit=''
  workers=$("$orca" orchestration worker-list --run "$run" --include-remote --json 2>/dev/null) || {
    echo "worker-startup: refused: cannot read live workers to check if a qa-sdet verifier holds PR #$pr" >&2
    exit 2
  }
  tasks=$("$orca" orchestration task-list --run "$run" --full --json 2>/dev/null) || tasks='{"result":{"tasks":[]}}'
  hit=$(WORKER_LIVENESS_PY=$worker_liveness_py "$python3" - "$pr" "$branch" 3<<<"$workers" 4<<<"$tasks" <<'PY'
import json, os, re, sys
exec(os.environ['WORKER_LIVENESS_PY'])
pr, branch = sys.argv[1], sys.argv[2]
def rows(fd, key):
    try:
        with os.fdopen(fd) as f:
            d = json.load(f)
        if not isinstance(d, dict) or d.get('ok') is False:
            return []
        r = d.get('result') if isinstance(d.get('result'), dict) else d
        return r.get(key) if isinstance(r.get(key), list) else []
    except Exception:
        return []
workers = rows(3, 'workers')
tasks = {t.get('id'): t for t in rows(4, 'tasks') if isinstance(t, dict) and t.get('id')}
dead = re.compile(r'^(completed|succeeded|failed|stopped|cancelled|abandoned|released|rejected)$')
pr_re = re.compile(r'(?:^|[^0-9A-Za-z/.-])(?:#|PRs?\s*#?|pull/|verify-?)' + re.escape(pr) + r'(?:[^0-9A-Za-z.-]|$)')
for w in workers:
    if dead.match(str(w.get('dispatchStatus') or w.get('workerState') or w.get('state') or '').lower()):
        continue
    if not worker_is_live(w):
        continue
    if re.match(r'^(released|release_unknown)$', str(w.get('terminalState') or 'active')):
        continue
    t = tasks.get(w.get('taskId')) or {}
    title = t.get('title') or t.get('task_title') or t.get('display_name') or w.get('title') or ''
    spec = t.get('spec') or ''
    is_qa = bool(re.match(r'^(?:#[0-9]+\|)?qa-sdet(?:\||$|\s)', title) or re.search(r'^Role:\s*qa-sdet\b', spec, re.M))
    if not is_qa:
        continue
    ws = str(w.get('workspace') or '')
    wb = str(w.get('branch') or '')
    wb_short = wb[len('refs/heads/'):] if wb.startswith('refs/heads/') else wb
    if (re.match(r'^#' + re.escape(pr) + r'\|qa-sdet(?:\||$)', title)
            or pr_re.search(title)
            or pr_re.search(spec)
            or (branch and wb_short and wb_short == branch)
            or re.search(r'(?:^|/|::)verify-?' + re.escape(pr) + r'(?:$|[^0-9])', ws)):
        print('%s\t%s' % (w.get('dispatchId') or w.get('taskId') or 'unknown', title))
        break
PY
  ) || hit=''
  [ -n "$hit" ] || return 0
  local vid vtitle
  IFS=$'\t' read -r vid vtitle <<<"$hit"
  echo "worker-startup: refused: live qa-sdet verifier $vid (${vtitle:-PR #$pr}) still holds PR #$pr; release it first with ~/dotfiles/script/release-worker.sh --live $vid" >&2
  exit 2
}

# R12(2) (#3181): before starting a manual verifier (qa-sdet --pr <n>), refuse unless the PR head already has a passing cold Review: PASS.
refuse_unreviewed_verifier_pr() { # <pr> <repo_slug> <allow_unreviewed_reason>
  local pr=$1 slug=$2 allow=${3:-} pr_json comments_json status head_oid
  if [ -n "$allow" ]; then
    echo "worker-startup: --allow-unreviewed: starting qa-sdet on PR #$pr without Review: PASS ($allow)" >&2
    return 0
  fi
  if ! pr_json=$(gh_rest get-pull --repo "$slug" --number "$pr" 2>/dev/null) \
    || ! comments_json=$(gh_rest list-comments --repo "$slug" --number "$pr" 2>/dev/null); then
    echo "worker-startup: refused: cannot read PR #$pr comments in $slug to confirm Review: PASS; pass --allow-unreviewed REASON for walk/repro" >&2
    exit 2
  fi
  status=$("$python3" - 3<<<"$pr_json" 4<<<"$comments_json" <<'PY'
import json, os, re
try:
    with os.fdopen(3) as handle:
        pr_doc = json.load(handle)
    with os.fdopen(4) as handle:
        comments_doc = json.load(handle)
except Exception:
    print("ERROR\t")
    raise SystemExit(0)
if not isinstance(pr_doc, dict) or not isinstance(comments_doc, list):
    print("ERROR\t")
    raise SystemExit(0)
head_obj = pr_doc.get("head")
head = ((head_obj.get("sha") if isinstance(head_obj, dict) else None) or pr_doc.get("headRefOid") or "").strip().lower()
if not head:
    print("NOHEAD\t")
    raise SystemExit(0)
latest = None
for c in comments_doc:
    body = (c.get("body") or "").strip() if isinstance(c, dict) else ""
    first = body.splitlines()[0].strip() if body else ""
    m = re.match(r"^Review:\s+(PASS|FAIL)\b(.*)$", first)
    if not m:
        continue
    verdict, rest = m.group(1), m.group(2)
    if re.search(r"\bmodel=none\b", rest):
        continue
    hm = re.search(r"\bhead=([0-9a-fA-F]{7,40})\b", rest)
    if not hm:
        continue
    ch = hm.group(1).lower()
    if head.startswith(ch) or ch.startswith(head):
        latest = verdict
print("%s\t%s" % (latest or "NONE", head))
PY
  ) || status="ERROR	"
  head_oid=${status#*$'\t'}
  status=${status%%$'\t'*}
  if [ "$status" = PASS ]; then
    return 0
  fi
  echo "worker-startup: refused: PR #$pr head ${head_oid:0:12} has no passing cold Review: PASS (found: ${status:-NONE}); run ~/dotfiles/script/pr-review.sh $pr ${head_oid:-<head>} first, or pass --allow-unreviewed REASON for walk/repro" >&2
  exit 2
}

# Deferred fix (#3181): verify branch ancestry when reusing an existing PR branch so stale or diverged refs fail early.
check_pr_branch_ancestry() { # <git_dir> <branch> <pr_number>
  local dir=$1 branch=$2 pr=$3 remote_sha local_sha
  remote_sha=$(git -C "$dir" rev-parse --verify -q "refs/remotes/origin/$branch" 2>/dev/null || true)
  [ -n "$remote_sha" ] || die "cannot verify origin/$branch after fetch for PR #$pr"
  if local_sha=$(git -C "$dir" rev-parse --verify -q "refs/heads/$branch" 2>/dev/null); then
    if [ "$local_sha" != "$remote_sha" ]; then
      if git -C "$dir" merge-base --is-ancestor "$local_sha" "$remote_sha" 2>/dev/null; then
        echo "worker-startup: refused: local branch $branch (${local_sha:0:7}) is stale behind origin/$branch (${remote_sha:0:7}) for PR #$pr; fast-forward or delete the stale local branch before reusing it" >&2
        exit 2
      elif git -C "$dir" merge-base --is-ancestor "$remote_sha" "$local_sha" 2>/dev/null; then
        echo "worker-startup: refused: local branch $branch (${local_sha:0:7}) is ahead of origin/$branch (${remote_sha:0:7}) for PR #$pr; push or clean up the local branch before reusing it" >&2
        exit 2
      else
        echo "worker-startup: refused: local branch $branch (${local_sha:0:7}) has diverged from origin/$branch (${remote_sha:0:7}) for PR #$pr; inspect or delete the diverged branch before reusing it" >&2
        exit 2
      fi
    fi
  fi
  if git -C "$dir" rev-parse --verify -q refs/remotes/origin/main >/dev/null 2>&1; then
    if ! git -C "$dir" merge-base "$remote_sha" refs/remotes/origin/main >/dev/null 2>&1; then
      echo "worker-startup: refused: origin/$branch (${remote_sha:0:7}) for PR #$pr shares no common ancestor with origin/main" >&2
      exit 2
    fi
  fi
}

check_worktree_branch_ancestry() { # <worktree_dir>
  local wt=$1 branch remote_sha local_sha
  [ -e "$wt/.git" ] || return 0
  branch=$(git -C "$wt" branch --show-current 2>/dev/null || true)
  [ -n "$branch" ] && [ "$branch" != main ] && [ "$branch" != master ] || return 0
  git -C "$wt" rev-parse --verify -q "refs/remotes/origin/$branch" >/dev/null 2>&1 || return 0
  git -C "$wt" fetch --quiet origin "$branch" 2>/dev/null || true
  remote_sha=$(git -C "$wt" rev-parse --verify -q "refs/remotes/origin/$branch" 2>/dev/null || true)
  local_sha=$(git -C "$wt" rev-parse --verify -q HEAD 2>/dev/null || true)
  [ -n "$remote_sha" ] && [ -n "$local_sha" ] && [ "$local_sha" != "$remote_sha" ] || return 0
  if git -C "$wt" merge-base --is-ancestor "$local_sha" "$remote_sha" 2>/dev/null; then
    echo "worker-startup: refused: worktree branch $branch (${local_sha:0:7}) is stale behind origin/$branch (${remote_sha:0:7}); pull or reset before reusing it" >&2
    exit 2
  elif ! git -C "$wt" merge-base --is-ancestor "$remote_sha" "$local_sha" 2>/dev/null; then
    echo "worker-startup: refused: worktree branch $branch (${local_sha:0:7}) has diverged from origin/$branch (${remote_sha:0:7}); inspect or reset before reusing it" >&2
    exit 2
  fi
}

# Deferred fix (#3181): when bootstrapping a JS/Bun worktree whose web/package.json defines a postinstall script
# (e.g. Prisma generate), run bun run postinstall if generated client files are absent.
dir_has_files() { # <dir>
  [ -d "$1" ] && [ -n "$(find "$1" -maxdepth 2 -type f 2>/dev/null | head -1)" ]
}

prisma_output_dir() { # <pkg_dir>: prints resolved generator output dir from prisma/schema.prisma, or empty
  local schema="$1/prisma/schema.prisma" raw
  [ -f "$schema" ] || return 0
  raw=$("$python3" - "$schema" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8", errors="replace").read()
for m in re.finditer(r"generator\s+\w+\s*\{([^}]*)\}", text, re.S):
    om = re.search(r'\boutput\s*=\s*"([^"]+)"', m.group(1))
    if om:
        print(om.group(1))
        break
PY
  ) || raw=''
  [ -n "$raw" ] || return 0
  case "$raw" in
    /*) printf '%s\n' "$raw" ;;
    *) "$python3" -c 'import os, sys; print(os.path.normpath(os.path.join(sys.argv[1], sys.argv[2])))' "$1/prisma" "$raw" 2>/dev/null || printf '%s/%s\n' "$1/prisma" "$raw" ;;
  esac
}

ensure_worktree_postinstall() { # <worktree_dir>
  local wt=$1 pkg_dir="$1/web" out_dir log rc=0 need=0
  [ -f "$pkg_dir/package.json" ] || return 0
  jq -e '(.scripts.postinstall // "") | (type == "string" and length > 0)' "$pkg_dir/package.json" >/dev/null 2>&1 || return 0
  if [ -f "$pkg_dir/prisma/schema.prisma" ]; then
    out_dir=$(prisma_output_dir "$pkg_dir")
    if [ -n "$out_dir" ]; then
      dir_has_files "$out_dir" || need=1
    else
      dir_has_files "$pkg_dir/node_modules/.prisma/client" || need=1
    fi
  else
    if ! dir_has_files "$pkg_dir/src/generated" \
      && ! dir_has_files "$pkg_dir/node_modules/.prisma/client" \
      && [ ! -f "$pkg_dir/node_modules/.postinstall-done" ]; then
      need=1
    fi
  fi
  [ "$need" = 1 ] || return 0
  export PATH="$HOME/.bun/bin:$PATH"
  command -v bun >/dev/null 2>&1 || { echo "worker-startup: bun not on PATH; cannot run postinstall in $pkg_dir" >&2; return 1; }
  log=$(mktemp) || return 1
  (cd "$pkg_dir" && DATABASE_URL="${DATABASE_URL:-postgresql://placeholder:x@127.0.0.1:5432/placeholder}" \
    bun run postinstall) >"$log" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "worker-startup: bun run postinstall failed in $pkg_dir (exit $rc)" >&2
    tail -20 "$log" >&2
    rm -f "$log"
    return "$rc"
  fi
  rm -f "$log"
  if [ -d "$pkg_dir/node_modules" ]; then
    : >"$pkg_dir/node_modules/.postinstall-done" 2>/dev/null || true
  fi
  return 0
}

# Owner rule 2026-11-18: every worker title is "#<issue>|<role>".
require_title_form() { # <title> [<spec_file>]
  if ! [[ $1 =~ ^#[0-9]+\|[a-z][a-z-]*(\|.+)?$ ]]; then
    local issue='' role='' hint=''
    if [ -n "${2:-}" ] && [ -f "$2" ]; then
      issue=$(grep -m1 -oE '^#+[[:space:]].*#[0-9]+|^(Refs|Closes|Fixes|Resolves):?[[:space:]]+[A-Za-z0-9_./-]*#[0-9]+' "$2" | grep -oE '#[0-9]+$' | head -n 1 | tr -d '#' || true)
      role=$(sed -n 's/^Role:[[:space:]]*\([a-z][a-z-]*\).*/\1/p' "$2" | head -n 1)
    fi
    [ -n "$role" ] || role=$(grep -oE '[a-z]+(-[a-z]+)+' <<<"$1" | head -n 1 || true)
    [ -n "$role" ] || role=fullstack-dev
    [ -z "$issue" ] || hint="; did you mean '#$issue|$role'?"
    echo "worker-startup: refused: --title '$1' must look like '#<issue>|<role>', for example '#123|qa-sdet' (a verifier uses its PR number)$hint" >&2
    exit 2
  fi
}

# Set the worker terminal and pane title (best effort; the task title is already set).
apply_terminal_title() { # <title> <worker-start json> [environment]
  local title=$1 start_json=$2 env=${3:-} handle
  handle=$(jq -r '.result.terminal | if type == "object" then .handle else . end // empty' <<<"$start_json" 2>/dev/null || true)
  [ -n "$handle" ] || return 0
  "$orca" terminal rename --terminal "$handle" --title "$title" ${env:+--environment "$env"} >/dev/null 2>&1 \
    || echo "worker-startup: could not rename terminal $handle" >&2
  "$orca" terminal set-pane-title --terminal "$handle" --title "$title" ${env:+--environment "$env"} >/dev/null 2>&1 \
    || echo "worker-startup: could not set pane title on $handle" >&2
}

# Close the extra terminals Orca opens beside the worker (a plain shell, a setup shell) so only the worker
# terminal stays in its worktree (#1653). Best effort: a failure warns and never fails the start.
close_extra_terminals() { # <worker-start json> <worktree path> [environment]
  local start_json=$1 wt_path=$2 env=${3:-} handle list_json extra h
  handle=$(jq -r '.result.terminal | if type == "object" then .handle else . end // empty' <<<"$start_json" 2>/dev/null || true)
  { [ -n "$handle" ] && [ -n "$wt_path" ]; } || return 0
  list_json=$("$orca" terminal list --json ${env:+--environment "$env"} 2>/dev/null) \
    || { echo "worker-startup: could not list terminals to close extras in $wt_path" >&2; return 0; }
  extra=$(jq -r --arg wt "$wt_path" --arg keep "$handle" \
    '.result.terminals[]? | select(.worktreePath == $wt and .handle != $keep) | .handle' <<<"$list_json" 2>/dev/null) \
    || { echo "worker-startup: could not read the terminal list for $wt_path" >&2; return 0; }
  for h in $extra; do
    "$orca" terminal close --terminal "$h" ${env:+--environment "$env"} >/dev/null 2>&1 \
      || echo "worker-startup: could not close extra terminal $h" >&2
  done
  return 0
}

# Resolve a local repo directory for worker-preamble.py --repo without dying on remote-only selectors (#3185).
resolve_preamble_repo_dir() { # <repo_sel> <worktree_path> -> local repo directory or empty
  local sel=${1:-} wt=${2:-} dir='' json id path origin slug
  if [ -n "${PR_GIT_DIR:-}" ] && [ -d "$PR_GIT_DIR" ]; then
    printf '%s\n' "$(expand_tilde "$PR_GIT_DIR")"
    return 0
  fi
  if [ -n "$wt" ]; then
    dir=$(expand_tilde "$wt")
    if [ -d "$dir" ]; then
      printf '%s\n' "$dir"
      return 0
    fi
    dir=''
  fi
  case "$sel" in
    id:*)
      dir=$("$orca" repo list --json 2>/dev/null | jq -r --arg id "${sel#id:}" '.result.repos[]? | select(.id == $id) | .path // empty' 2>/dev/null | head -1 || true) ;;
    path:*) dir=${sel#path:} ;;
    /*|.*|~*) dir=$sel ;;
    */*)
      if [ -d "$sel" ]; then
        dir=$sel
      else
        json=$("$orca" repo list --json 2>/dev/null) || json=
        while IFS=$'\t' read -r id path; do
          [ -n "$id" ] && [ -n "$path" ] && [ -d "$path" ] || continue
          origin=$(git -C "$path" config --get remote.origin.url 2>/dev/null) || continue
          slug=$(printf '%s' "$origin" | sed -nE 's#^(git@[^:/]+:|[A-Za-z+]+://[^/]+/)([^/]+/[^/]+)$#\2#p' | sed -E 's#\.git$##')
          [ "$slug" = "$sel" ] || continue
          dir=$path
          break
        done < <(jq -r '.result.repos[]? | select(.id != null and .path != null) | [.id, .path] | @tsv' <<<"$json" 2>/dev/null || true)
      fi ;;
    *)
      if [[ "$sel" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
        dir=$("$orca" repo list --json 2>/dev/null | jq -r --arg id "$sel" '.result.repos[]? | select(.id == $id) | .path // empty' 2>/dev/null | head -1 || true)
      elif [ -d "$sel" ]; then
        dir=$sel
      fi ;;
  esac
  if [ -n "$dir" ]; then
    dir=$(expand_tilde "$dir")
    [ -d "$dir" ] && printf '%s\n' "$dir"
  fi
  return 0
}

# Resolved poteto-mode worker.md (line 1), SKILL.md, ORCA-ADAPTER, and role-file paths ahead of the brief.
# Fail-closed when worker-preamble.py exits non-zero; passes --repo so repo-relative .agents/skills/... paths resolve (#3185).
prepend_role_preamble() { # <spec_file> <title> [repo_dir]
  local spec_file=$1 title=$2 repo_dir=${3:-} role out preamble worker_line first_para
  local has_worker_line=0 has_skill_header=0 preamble_args=()
  role=$(role_from_title "$title" || true)
  if [ -z "$role" ]; then
    role=$(sed -n 's/^Role:[[:space:]]*\([a-z0-9-]*\).*/\1/p' "$spec_file" | head -n 1)
  fi
  [ -n "$role" ] || role=fullstack-dev
  preamble_args=(--role "$role")
  [ -z "$repo_dir" ] || [ ! -d "$repo_dir" ] || preamble_args+=(--repo "$repo_dir")
  if [ -z "${DOTFILES:-}" ] && [ ! -d "$HOME/dotfiles/templates/agent-team" ] && [ -d "$here/../templates/agent-team" ]; then
    preamble_args+=(--dotfiles "$here/..")
  fi
  preamble=$("$python3" "$here/worker-preamble.py" "${preamble_args[@]}") || return $?
  worker_line=$(printf '%s\n' "$preamble" | head -n 1)
  if head -n 1 "$spec_file" | grep -qE '^Read (.+/)?poteto-mode/worker\.md before anything else\.$'; then
    has_worker_line=1
  fi
  first_para=$(awk 'NF == 0 { exit } { print }' "$spec_file")
  if grep -qE '^-[[:space:]]+.*poteto-mode/SKILL\.md[[:space:]]*$' <<<"$first_para" \
    && grep -qE '^-[[:space:]]+.*ORCA-ADAPTER\.md[[:space:]]*$' <<<"$first_para"; then
    has_skill_header=1
  fi
  if [ "$has_worker_line" = 1 ]; then
    local rest_para
    rest_para=$(tail -n +2 "$spec_file" | awk 'NF == 0 && seen { exit } NF > 0 { seen = 1; print }')
    if grep -qE '^-[[:space:]]+.*poteto-mode/SKILL\.md[[:space:]]*$' <<<"$rest_para" \
      && grep -qE '^-[[:space:]]+.*ORCA-ADAPTER\.md[[:space:]]*$' <<<"$rest_para"; then
      printf '%s\n' "$spec_file"
      return 0
    fi
    out=$(mktemp "$WORKER_BRIEF_DIR/preamble.XXXXXX") || { echo "worker-startup: cannot write the spec copy" >&2; return 1; }
    {
      head -n 1 "$spec_file"
      printf '%s\n\n' "$(printf '%s\n' "$preamble" | tail -n +2)"
      tail -n +2 "$spec_file"
    } >"$out" || return 1
    printf '%s\n' "$out"
    return 0
  fi
  out=$(mktemp "$WORKER_BRIEF_DIR/preamble.XXXXXX") || { echo "worker-startup: cannot write the spec copy" >&2; return 1; }
  if [ "$has_skill_header" = 1 ]; then
    {
      printf '%s\n\n' "$worker_line"
      cat "$spec_file"
    } >"$out" || return 1
  else
    {
      printf '%s\n\n' "$preamble"
      cat "$spec_file"
    } >"$out" || return 1
  fi
  printf '%s\n' "$out"
}

is_writer_role() { # <role>: true for build/ops implementation roles sharing single-writer issue/file ownership (#3185)
  local role=${1:-} kind
  [ -n "$role" ] || return 1
  case "$role" in
    release-manager|release-manager-*|role:dev|role:ops|dev|ops|devops|builder|fullstack-dev|fullstack-dev-*) return 0 ;;
    qa-sdet|muggle|architect-pm|ux-uat) return 1 ;;
  esac
  kind=$(role_class "$role" 2>/dev/null) || return 1
  [ "$kind" = builder ]
}

role_class() { # <role> -> builder|other; exit 2 when presets cannot be read
  "$python3" - "$here/usage-gate.py" "$1" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("usage_gate_route", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
try:
    builder = sys.argv[2] == "builder" or mod.is_builder_role(sys.argv[2])
except Exception as exc:
    print("worker-startup: cannot classify role:", type(exc).__name__, file=sys.stderr)
    sys.exit(2)
print("builder" if builder else "other")
PY
}

log_route_override() { # <role> <agent> <reason>
  mkdir -p "$state_dir"
  "$python3" - "$state_dir/route-override.log" "$1" "$2" "$3" <<'PY'
import json, sys
from datetime import datetime, timezone
path, role, agent, reason = sys.argv[1:]
with open(path, "a") as handle:
    handle.write(json.dumps({
        "at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "role": role,
        "agent": agent,
        "reason": reason,
    }) + "\n")
PY
  echo "worker-startup: route override for $1: $3" >&2
}

log_force_over_cap() { # <title> <live> <cap> <reason>
  mkdir -p "$state_dir"
  "$python3" - "$state_dir/force-over-cap.log" "$1" "$2" "$3" "$4" <<'PY'
import json, sys
from datetime import datetime, timezone
path, title, live, cap, reason = sys.argv[1:]
with open(path, "a") as handle:
    handle.write(json.dumps({
        "at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "title": title,
        "live": int(live),
        "max_workers": int(cap),
        "reason": reason,
    }) + "\n")
PY
  echo "worker-startup: force-over-cap for $1 ($2 live, max_workers $3): $4" >&2
}

# work_order.max_workers is the fleet ceiling (#1957). A missing or invalid key takes the fleet-watch.py default,
# 18 or the explicit target_workers or min_active when higher (#2695); work_order null or false: no check. An
# unreadable worker list lets the start go on with a warning, since the ceiling guards cost, not correctness.
refuse_over_max_workers() { # <title> <force reason>
  local cfg cap live
  [ "${FLEET_WATCH:-}" != 1 ] || return 0
  cfg=$(resolve_placement_config)
  [ -f "$cfg" ] || return 0
  cap=$(jq -r 'def pos: select(type == "number" and . >= 1 and . == floor);
    if has("work_order") and (.work_order == null or .work_order == false) then empty
    else (.work_order | if type == "object" then . else {} end) as $w
      | ([$w.max_workers | pos] | first) // ([18, ([$w.target_workers | pos] | first // 0), ([$w.min_active | pos] | first // 0)] | max)
    end' "$cfg" 2>/dev/null) || cap=
  [ -n "$cap" ] || return 0
  live=$("$orca" orchestration worker-list --include-remote --terminal-state active --json --limit 100 2>/dev/null \
    | jq -er 'select(.ok == true) | [.result.workers[]? | select(.liveness == "live")] | length' 2>/dev/null) || live=
  if [ -z "$live" ]; then
    echo "worker-startup: cannot read the live worker list; max_workers $cap not checked" >&2
    return 0
  fi
  [ "$live" -ge "$cap" ] || return 0
  if [ -n "$2" ]; then
    log_force_over_cap "$1" "$live" "$cap" "$2"
    return 0
  fi
  echo "worker-startup: refused: $live workers live, at max_workers $cap; pass --force-over-cap REASON to start anyway" >&2
  exit 2
}

# A placed start that now has a dispatch: tie its recent-start claim to it. Placement then stops counting the
# claim once the inventory lists the dispatch, so a started worker is not counted twice (#1411).
bind_placed_claim() { # <worker-start json>
  local dispatch
  [ -n "${WORKER_STARTUP_PLACED_CLAIM:-}" ] || return 0
  dispatch=$(jq -r '.result.dispatchId // empty' <<<"$1" 2>/dev/null || true)
  [ -n "$dispatch" ] || return 0
  "$python3" "$here/worker-placement.py" bind --claim "$WORKER_STARTUP_PLACED_CLAIM" --dispatch "$dispatch" \
    ${WORKER_STARTUP_PLACED_CFG:+--config "$WORKER_STARTUP_PLACED_CFG"} >/dev/null 2>&1 || true
}

unrecord_placed_claim() { # drop the recent-start claim if placement recorded one
  [ -n "${WORKER_STARTUP_PLACED_HOST:-}" ] || return 0
  "$python3" "$here/worker-placement.py" unrecord --host "$WORKER_STARTUP_PLACED_HOST" \
    ${WORKER_STARTUP_PLACED_CLAIM:+--claim "$WORKER_STARTUP_PLACED_CLAIM"} \
    ${WORKER_STARTUP_PLACED_CFG:+--config "$WORKER_STARTUP_PLACED_CFG"} >/dev/null 2>&1 || true
  WORKER_STARTUP_PLACED_HOST=
  WORKER_STARTUP_PLACED_CLAIM=
  claim_at_risk=
}

fail_after_claim() { # <exit_code>: unrecord placed claim while preserving the original non-zero exit code (#3185)
  local rc=${1:-1}
  unrecord_placed_claim
  exit "$rc"
}

# The start line of the worker duration log (#1978). title and agent come from run_mode. Never fails a start.
log_worker_start() { # <worker-start json>
  local dispatch
  dispatch=$(jq -r '.result.dispatchId // empty' <<<"$1" 2>/dev/null || true)
  [ -n "$dispatch" ] || return 0
  "$python3" "$here/worker-durations.py" start --dispatch "$dispatch" --title "${title:-}" --agent "${agent:-}" \
    >/dev/null 2>&1 || true
}

run_captured() { # command... ; print its stdout, return its status. start_out is the caller's variable.
  local ec=0
  start_out=$("$@") || ec=$?
  printf '%s\n' "$start_out"
  bind_placed_claim "$start_out"
  [ "$ec" -ne 0 ] || claim_at_risk= # the worker exists, so its claim stays
  log_worker_start "$start_out"
  return "$ec"
}

# A worker that vanishes at startup (terminal_exited at agent_readiness, agent_not_in_foreground at dispatch_input)
# is started once more in the same worktree before the start counts as failed (#1221).
STARTUP_EXIT_RE='terminal_exited|agent_not_in_foreground|agent_readiness|dispatch_input'

# True when the dispatch failed at startup. Orca reports state=ready from the first second, before agent_readiness and
# dispatch_input finish, so keep reading worker-show through the readiness wait while the stage is still a startup
# stage (#1270). A failed state matches the startup errors, or a timeout at a startup stage.
# Saves the matching worker-show JSON in STARTUP_SHOW_OUT so callers can inspect the exact error.
STARTUP_SHOW_OUT=''
startup_exit_failure() { # <dispatch id>
  local d=$1 end out state stage
  STARTUP_SHOW_OUT=''
  end=$((SECONDS + ${WORKER_STARTUP_READINESS_WAIT:-6}))
  while :; do
    out=$("$orca" orchestration worker-show --dispatch "$d" --json 2>/dev/null) || out=
    state=$(jq -r '.result.state // .result.dispatch.state // empty' <<<"$out" 2>/dev/null || true)
    stage=$(jq -r '(.result.stage // .result.projection.stage // .result.dispatch.stage) | if type == "object" then (.detail // .name // "") else (. // "") end' <<<"$out" 2>/dev/null || true)
    case "$state" in
      failed|stopped|abandoned|rejected)
        if grep -Eq "$STARTUP_EXIT_RE" <<<"$out"; then
          STARTUP_SHOW_OUT=$out
          return 0
        fi
        case "$stage" in
          agent_readiness|dispatch_input)
            if grep -q 'timeout' <<<"$out"; then
              STARTUP_SHOW_OUT=$out
              return 0
            fi ;;
        esac
        return 1 ;;
      running|succeeded|completed) return 1 ;;
      ready|accepted|pending|'')
        case "$stage" in agent_readiness|dispatch_input|server_record) ;; *) return 1 ;; esac ;;
      *) return 1 ;;
    esac
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 1
  done
}

# The same worker-start command, aimed at the task that already exists: no new task is created (#1270).
same_task_retry_command() { # <task id> <failed dispatch id> command... ; sets retry_cmd
  local task_id=$1 failed=$2 skip=0 arg
  shift 2
  retry_cmd=()
  for arg in "$@"; do
    if [ "$skip" = 1 ]; then skip=0; continue; fi
    case "$arg" in
      --spec|--task-title) skip=1 ;;
      *) retry_cmd+=("$arg") ;;
    esac
  done
  retry_cmd+=(--task "$task_id" --retry-of "$failed")
}

STARTUP_FAILURE_KIND=''
classify_startup_retry_result() { # <retry_ec> <first_fg> <errf2>; sets STARTUP_FAILURE_KIND and returns final ec
  local ec=$1 first_fg=$2 errf2=$3 retry_text dispatch2
  retry_text="$start_out"$'\n'"$(cat "$errf2")"
  if [ "$ec" -ne 0 ]; then
    if grep -q 'agent_not_in_foreground' <<<"$retry_text" \
      || { [ "$first_fg" = 1 ] && grep -Eq "$STARTUP_EXIT_RE" <<<"$retry_text"; }; then
      STARTUP_FAILURE_KIND=agent_not_in_foreground
    fi
    return "$ec"
  fi
  dispatch2=$(jq -r '.result.dispatchId // empty' <<<"$start_out" 2>/dev/null || true)
  if [ -n "$dispatch2" ] && startup_exit_failure "$dispatch2"; then
    "$orca" orchestration worker-release --dispatch "$dispatch2" ${environment:+--environment "$environment"} >/dev/null 2>&1 \
      || echo "worker-startup: could not release $dispatch2 after retry startup failure" >&2
    start_out=''
    if grep -q 'agent_not_in_foreground' <<<"$STARTUP_SHOW_OUT" || [ "$first_fg" = 1 ]; then
      STARTUP_FAILURE_KIND=agent_not_in_foreground
    fi
    return 1
  fi
  return 0
}

start_with_startup_retry() { # worker-start wrapper args...; sets start_out like run_captured, STARTUP_FAILURE_KIND
  local ec=0 errf errf2 dispatch task_id first_text first_fg=0
  local -a retry_cmd=()
  STARTUP_FAILURE_KIND=''
  errf=$(mktemp "$WORKER_BRIEF_DIR/retry-err.XXXXXX")
  errf2=$(mktemp "$WORKER_BRIEF_DIR/retry-err2.XXXXXX")
  run_captured "$@" 2>"$errf" || ec=$?
  cat "$errf" >&2
  first_text="$start_out"$'\n'"$(cat "$errf")"
  if [ "$ec" -ne 0 ] && grep -Eq "$STARTUP_EXIT_RE" <<<"$first_text"; then
    ! grep -q 'agent_not_in_foreground' <<<"$first_text" || first_fg=1
    echo "worker-startup: worker-start failed at startup, retrying once" >&2
    ec=0
    run_captured "$@" 2>"$errf2" || ec=$?
    cat "$errf2" >&2
    classify_startup_retry_result "$ec" "$first_fg" "$errf2" || ec=$?
  elif [ "$ec" -eq 0 ]; then
    dispatch=$(jq -r '.result.dispatchId // empty' <<<"$start_out" 2>/dev/null || true)
    task_id=$(jq -r '.result.taskId // empty' <<<"$start_out" 2>/dev/null || true)
    if [ -n "$dispatch" ] && startup_exit_failure "$dispatch"; then
      ! grep -q 'agent_not_in_foreground' <<<"$STARTUP_SHOW_OUT" || first_fg=1
      echo "worker-startup: $dispatch failed at startup, retrying once" >&2
      ec=0
      if [ -n "$task_id" ]; then
        "$orca" orchestration worker-release --dispatch "$dispatch" ${environment:+--environment "$environment"} >/dev/null 2>&1 \
          || echo "worker-startup: could not release $dispatch before the retry" >&2
        same_task_retry_command "$task_id" "$dispatch" "$@"
        run_captured "${retry_cmd[@]}" 2>"$errf2" || ec=$?
      else
        run_captured "$@" 2>"$errf2" || ec=$?
      fi
      cat "$errf2" >&2
      classify_startup_retry_result "$ec" "$first_fg" "$errf2" || ec=$?
    fi
  fi
  rm -f "$errf" "$errf2"
  return "$ec"
}

# Extract terminal screen text from `orca terminal read --screen --json`, stripping ANSI escape sequences.
agy_screen_text() { # <orca terminal read json>
  jq -r '
    (.result.terminal |
      if type == "object" then
        if (.tail | type) == "array" then (.tail | map(tostring) | join("\n"))
        elif (.screen | type) == "string" then .screen
        else empty
        end
      elif type == "string" then .
      else empty
      end)
    | gsub("\u001b\\[[0-9;]*[A-Za-z]"; "")
  ' <<<"${1:-}" 2>/dev/null || true
}

# True when the agy screen shows an empty ">" prompt at ctx 0% and no sign of work: the brief never reached it (#2359).
agy_prompt_unsent() { # <orca terminal read json>
  local text non_path
  text=$(agy_screen_text "${1:-}")
  grep -qE '^[[:space:]]*>[[:space:]]*$' <<<"$text" || return 1
  grep -qE 'ctx:[[:space:]]*0%' <<<"$text" || return 1
  non_path=$(grep -vE '^[[:space:]]*(/|~/)' <<<"$text" || true)
  ! grep -qiE 'esc to (interrupt|cancel)|(^|[^[:alnum:]_])(thinking|working|generating|running)([^[:alnum:]_]|$)|⠋|⠙|⠹|⠸|⠼|⠴|⠦|⠧|⠇|⠏|⣾|⣽|⣻|⢿|⡿|⣟|⣯|⣷' <<<"$non_path"
}

# True when the agy screen shows active agent progress (not an unsent prompt, and active markers or non-zero ctx; #3305).
agy_screen_active() { # <orca terminal read json>
  local text non_path
  ! agy_prompt_unsent "${1:-}" || return 1
  text=$(agy_screen_text "${1:-}")
  [ -n "$text" ] || return 1
  non_path=$(grep -vE '^[[:space:]]*(/|~/)' <<<"$text" || true)
  [ -n "$non_path" ] || return 1
  grep -qiE 'esc to (interrupt|cancel)|(^|[^[:alnum:]_])(thinking|working|generating|running)([^[:alnum:]_]|$)|ctx:[[:space:]]*[1-9]' <<<"$non_path"
}

# agy can take its brief at 0.0s, before its prompt renders, and drop it (#2359). When the screen still shows an unsent
# prompt after a short settle, send the dispatch preamble once more. Never fails the start; one "agy-brief:" stderr line.
resend_agy_brief() { # <worker-start json> <terminal handle> <first screen json> [environment]
  local start_json=$1 handle=$2 screen=$3 env=${4:-} task preamble
  agy_prompt_unsent "$screen" || return 0
  sleep "${WORKER_STARTUP_AGY_SETTLE:-2}"
  screen=$("$orca" terminal read --terminal "$handle" --screen --json ${env:+--environment "$env"} 2>/dev/null) || return 0
  agy_prompt_unsent "$screen" || return 0
  task=$(jq -r '.result.taskId // empty' <<<"$start_json" 2>/dev/null || true)
  preamble=
  [ -z "$task" ] || preamble=$("$orca" orchestration dispatch-show --task "$task" --preamble --json ${env:+--environment "$env"} 2>/dev/null \
    | jq -r '.result.preamble // empty' 2>/dev/null) || preamble=
  if [ -n "$preamble" ] && "$orca" terminal send --terminal "$handle" --text "$preamble" --enter ${env:+--environment "$env"} >/dev/null 2>&1; then
    echo "agy-brief: resent terminal=$handle" >&2
  else
    echo "agy-brief: empty prompt and the brief could not be resent, check terminal=$handle" >&2
  fi
}

# Poll the worker screen after an antigravity start (every WORKER_STARTUP_AGY_POLL s, default 2, up to
# WORKER_STARTUP_AGY_WAIT s, default 30). A sign-in screen stops the dispatch and returns 10 so the caller
# restarts the same brief on claude (#1240). Active agent progress returns 0 immediately (#3305).
# If the wait expires without active progress, an unsent prompt gets the brief once more (resend_agy_brief, #2359).
# A 4th argument `nostop` leaves the dispatch running: the caller undoes the start itself (agy_signin_hold).
AGY_SIGNIN_EXIT=10
surface_antigravity_screen() { # <agent> <worker-start json> [environment] [nostop]
  local agent=$1 start_json=$2 env=${3:-} nostop=${4:-} dispatch handle shown screen='' read_screen max_wait poll end rem step
  [ "$agent" = antigravity ] || return 0
  dispatch=$(jq -r '.result.dispatchId // empty' <<<"$start_json" 2>/dev/null || true)
  [ -n "$dispatch" ] || die "antigravity start returned no dispatch"
  max_wait=${WORKER_STARTUP_AGY_WAIT:-30}
  case "$max_wait" in ''|*[!0-9]*) max_wait=30 ;; esac
  max_wait=$((10#$max_wait))
  poll=${WORKER_STARTUP_AGY_POLL:-2}
  case "$poll" in ''|*[!0-9]*) poll=2 ;; esac
  poll=$((10#$poll))
  [ "$poll" -gt 0 ] || poll=1
  handle=$(jq -r '.result.terminal | if type == "object" then (.handle // .id // empty) else (. // empty) end' <<<"$start_json" 2>/dev/null || true)
  end=$((SECONDS + max_wait))
  while :; do
    if [ -z "$handle" ]; then
      shown=$("$orca" orchestration worker-show --dispatch "$dispatch" --json ${env:+--environment "$env"} 2>/dev/null) || shown=
      handle=$(jq -r '.result.terminal | if type == "object" then (.handle // .id // empty) else (. // empty) end' <<<"$shown" 2>/dev/null || true)
    fi
    if [ -n "$handle" ] && read_screen=$("$orca" terminal read --terminal "$handle" --screen --json ${env:+--environment "$env"} 2>/dev/null); then
      screen=$read_screen
      if "$python3" "$here/agy-signin.py" match <<<"$screen"; then
        [ "$nostop" = nostop ] || agy_stop_dispatch "$dispatch" "$env"
        return "$AGY_SIGNIN_EXIT"
      fi
      if agy_screen_active "$screen"; then
        return 0
      fi
    fi
    rem=$((end - SECONDS))
    [ "$rem" -gt 0 ] || break
    step=$poll
    [ "$step" -le "$rem" ] || step=$rem
    sleep "$step"
  done
  [ -n "$handle" ] && [ -n "$screen" ] || return 0
  resend_agy_brief "$start_json" "$handle" "$screen" "$env"
  return 0
}

agy_stop_dispatch() { # <dispatch> [environment]
  "$orca" orchestration worker-stop --dispatch "$1" ${2:+--environment "$2"} >/dev/null 2>&1 \
    || echo "worker-startup: could not stop $1 after the agy sign-in screen" >&2
}

# Claude workers run unattended with bypass permissions (owner 2026-12-21, so the PreToolUse hooks stay the only gate).
# After a CLI upgrade Claude can open a modal ("Yes, set auto mode as my default permission mode / No, keep bypass
# permissions") that takes the injected brief and leaves the worker idle at ctx 0% (#2818).
#
# claude_settings_pin writes the two keys that keep that choice. It needs only bash, jq and mktemp, because
# claude_settings_ready ships its source to a remote host: the same code runs on every host.
# Exit 0: settled, written, or skipped (no claude CLI, no config dir, a linked settings.json, each with a warning).
# Exit 2: unreadable or malformed, left byte for byte. Exit 1: the write failed, temp file removed, original kept.
claude_settings_pin() { # [extra PATH for the claude lookup]
  local dir f t keys='.permissions.defaultMode = "bypassPermissions" | .skipDangerousModePermissionPrompt = true'
  PATH="$PATH:${1:-$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin}" command -v claude >/dev/null 2>&1 \
    || { echo "claude-settings: no claude CLI on this host, settings left unchanged" >&2; return 0; }
  dir=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
  f=$dir/settings.json
  [ -d "$dir" ] || { echo "claude-settings: no $dir, settings left unchanged" >&2; return 0; }
  if [ -L "$f" ]; then
    jq -e '.permissions.defaultMode == "bypassPermissions"' "$f" >/dev/null 2>&1 \
      || echo "claude-settings: $f is a link and is never written; its permissions.defaultMode is not bypassPermissions" >&2
    return 0
  fi
  if [ -e "$f" ]; then
    [ -r "$f" ] || { echo "claude-settings: $f is unreadable, fix it before a Claude start" >&2; return 2; }
    jq -e 'type == "object" and ((.permissions // {}) | type == "object")' "$f" >/dev/null 2>&1 \
      || { echo "claude-settings: $f is not a JSON object with an object permissions, fix it before a Claude start" >&2; return 2; }
    jq -e '.permissions.defaultMode == "bypassPermissions" and .skipDangerousModePermissionPrompt == true' "$f" >/dev/null \
      && return 0
  fi
  t=$(mktemp "$dir/.settings.json.XXXXXX") || { echo "claude-settings: cannot create a temp file in $dir" >&2; return 1; }
  if [ -e "$f" ]; then
    cp -p "$f" "$t" && jq "$keys" "$f" >"$t" && mv -f "$t" "$f"
  else
    jq -n "$keys" >"$t" && mv -f "$t" "$f"
  fi || { rm -f "$t"; echo "claude-settings: could not write $f, left as it was" >&2; return 1; }
  echo "claude-settings: set permissions.defaultMode=bypassPermissions and skipDangerousModePermissionPrompt in $f" >&2
}

# Pin the Claude settings on the host the worker runs on. --on ENV runs claude_settings_pin there in a terminal at the
# worktree; the result is the CLAUDE_SETTINGS_RC line, else the terminal's exit code. Returns the pin's code; a remote
# result that cannot be read only warns (returns 0), and the screen check below still catches a prompt.
claude_settings_ready() { # <environment, empty for this host> <worktree path>
  local env=${1:-} wt=$2 cmd term_json handle wait_json read_json rc
  [ -n "$env" ] || { claude_settings_pin "$(automation_tool_path)"; return; }
  cmd="bash -c $(printf '%q' "$(declare -f claude_settings_pin); claude_settings_pin")"
  cmd="$cmd; rc=\$?; echo CLAUDE_SETTINGS_RC=\$rc; exit \$rc"
  term_json=$("$orca" terminal create --environment "$env" --worktree "path:$wt" --json --command "$cmd" 2>/dev/null) || term_json=
  handle=$(jq -r '.result.terminal.handle // empty' <<<"$term_json" 2>/dev/null || true)
  if [ -z "$handle" ]; then
    echo "worker-startup: could not open a terminal on $env to pin the Claude settings" >&2
    return 0
  fi
  wait_json=$("$orca" terminal wait --environment "$env" --terminal "$handle" --for exit --timeout-ms 30000 --json 2>/dev/null) || wait_json=
  read_json=$("$orca" terminal read --environment "$env" --terminal "$handle" --json 2>/dev/null) || read_json=
  rc=$(jq -r '[.result.terminal.tail[]? | capture("^CLAUDE_SETTINGS_RC=(?<rc>[0-9]+)$").rc] | first // empty' <<<"$read_json" 2>/dev/null || true)
  [ -n "$rc" ] || rc=$(jq -r '.result.wait | select(.satisfied == true and .status == "exited") | .exitCode // empty' <<<"$wait_json" 2>/dev/null || true)
  "$orca" terminal close --environment "$env" --terminal "$handle" --json >/dev/null 2>&1 || true
  case "$rc" in
    ''|*[!0-9]*) echo "worker-startup: Claude settings pin on $env reported no result" >&2; return 0 ;;
  esac
  [ "$rc" = 0 ] || echo "worker-startup: Claude settings on $env refused the start (claude_settings_pin exit $rc)" >&2
  return "$rc"
}

# After a Claude start, read the worker screen. Prompt markers are checked first: an interactive prompt's own footer
# ("Enter to confirm · Esc to cancel") is never a sign of work. Only "esc to interrupt" (a running turn) is. A prompt must
# still show on a second read WORKER_STARTUP_CLAUDE_SETTLE seconds later (default 2), so a dialog Orca answers itself is
# left alone. An empty screen is read again for up to WORKER_STARTUP_CLAUDE_WAIT seconds (default 0: worker-start
# returns after the brief is typed, so Claude has drawn by then); a failed read ends the check. A stuck prompt stops and releases the dispatch and returns CLAUDE_PROMPT_EXIT, with
# the matched line in CLAUDE_PROMPT_SHOWN. Nothing is typed into the prompt: answering it stays a person's step.
CLAUDE_PROMPT_EXIT=11
# Option and footer lines only (a pointer, border or number may lead), so a brief that quotes the wording inside a
# sentence does not match.
CLAUDE_PROMPT_RE='^[^[:alnum:]]*([0-9]+\.[[:space:]]*)?(yes, set auto mode|yes, use auto mode|no, keep bypass|yes, i accept|yes, proceed|yes, i trust|claude account with subscription|anthropic console account|enter to confirm[^[:alnum:]]+esc to (cancel|exit)|do you trust the files in this folder|choose the text style that looks best|select login method)'
claude_screen_text() { # <terminal handle> [environment]: the screen tail as text; fails when the read fails
  local screen
  screen=$("$orca" terminal read --terminal "$1" --screen --json ${2:+--environment "$2"} 2>/dev/null) || return 1
  jq -r '(.result.terminal.tail // []) | if type == "array" then join("\n") else empty end' <<<"$screen" 2>/dev/null || true
}
claude_prompt_check() { # <agent> <worker-start json> [environment]
  local agent=$1 start_json=$2 env=${3:-} dispatch handle shown text end
  [ "$agent" = claude ] || return 0
  CLAUDE_PROMPT_SHOWN=
  dispatch=$(jq -r '.result.dispatchId // empty' <<<"$start_json" 2>/dev/null || true)
  [ -n "$dispatch" ] || return 0
  handle=$(jq -r '.result.terminal | if type == "object" then (.handle // .id // empty) else (. // empty) end' <<<"$start_json" 2>/dev/null || true)
  if [ -z "$handle" ]; then
    shown=$("$orca" orchestration worker-show --dispatch "$dispatch" --json ${env:+--environment "$env"} 2>/dev/null) || shown=
    handle=$(jq -r '.result.terminal | if type == "object" then (.handle // .id // empty) else (. // empty) end' <<<"$shown" 2>/dev/null || true)
  fi
  [ -n "$handle" ] || return 0
  end=$((SECONDS + ${WORKER_STARTUP_CLAUDE_WAIT:-0}))
  while :; do
    text=$(claude_screen_text "$handle" "$env") || return 0
    [ -z "$text" ] || break
    [ "$SECONDS" -lt "$end" ] || return 0
    sleep 1
  done
  grep -qiE "$CLAUDE_PROMPT_RE" <<<"$text" || return 0
  sleep "${WORKER_STARTUP_CLAUDE_SETTLE:-2}"
  text=$(claude_screen_text "$handle" "$env") || return 0
  CLAUDE_PROMPT_SHOWN=$(grep -iE "$CLAUDE_PROMPT_RE" <<<"$text" | head -1 | sed -E 's/^[^[:alnum:]]+//; s/[^[:alnum:]]+$//' || true)
  [ -n "$CLAUDE_PROMPT_SHOWN" ] || return 0
  "$orca" orchestration worker-stop --dispatch "$dispatch" ${env:+--environment "$env"} >/dev/null 2>&1 \
    || echo "worker-startup: could not stop $dispatch after the Claude prompt" >&2
  if [ -n "$env" ]; then
    "$orca" orchestration worker-release --dispatch "$dispatch" --environment "$env" >/dev/null 2>&1 \
      || echo "worker-startup: could not release $dispatch on $env after the Claude prompt" >&2
  fi
  "$orca" orchestration worker-release --dispatch "$dispatch" >/dev/null 2>&1 \
    || echo "worker-startup: could not release $dispatch after the Claude prompt" >&2
  return "$CLAUDE_PROMPT_EXIT"
}
claude_prompt_line() { # <environment>: the last stderr line for a stopped Claude start
  echo "claude-prompt: terminal shows \"$CLAUDE_PROMPT_SHOWN\" instead of the brief, dispatch stopped. Answer it once on $(agy_host_label "$1") (keep bypass permissions), then start again"
}

agy_host_label() { # <environment> -> the host the worker runs on
  local h=${1:-}
  [ -n "$h" ] || h=$(this_host_name)
  printf '%s\n' "${h:-local}"
}

agy_usable() { # <host>: exit 0 when antigravity may start there (agy-signin.py usable, #1966)
  "$python3" "$here/agy-signin.py" usable --agent antigravity --host "$1"
}

needs_admin_sign_in() { # <spec_file> <role>: a qa-sdet or ux-uat brief that signs in as the Playground admin (#2819)
  case "$2" in qa-sdet|ux-uat) ;; *) return 1 ;; esac
  local hit='playground-sign-in\.sh|signed[- ]in admin'
  grep -iE "$hit" "$1" | grep -ivqE "(no|not|without|never)[[:space:]]+(a[[:space:]]+|the[[:space:]]+)?($hit)"
}

is_verifier_start() { # <spec_file> <title>: role qa-sdet or a Type: verify brief
  [ "$(role_from_title "${2:-}")" = qa-sdet ] && return 0
  [ -f "${1:-}" ] && [ "$(sed -n 's/^Type:[[:space:]]*//p' "$1" | head -1)" = verify ]
}

# Pick a backup provider/model through usage-gate.py pick (#3218), preserving role/tier/sensitive/avoid-family flags.
# mode: "avoid-provider" (--avoid-provider <target>) or "failed" (--failed <provider>:<model>).
# On success, sets caller's agent, model, effort_args and effort_for and returns 0.
# Fails closed (returns non-zero, 3 when pick exits 3 or returns no alternate) with no hard-coded fallback.
pick_backup_model() { # <avoid-provider|failed> <target> <host> <spec_file> <title>
  local mode=$1 target=$2 host=${3:-} spec_file=${4:-} title=${5:-}
  local role pick_role kind='' strong='' medium='' medium_start='' eff_avoid_family=''
  local pick_py pick_err pick_out pick_ec=0 want_agent='' want_model='' flag
  local -a pick_args=() want_extra=()

  role=$(role_from_title "$title" || true)
  [ -n "$role" ] || role=${explicit_role:-}
  [ -n "$role" ] || role=fullstack-dev
  if [ "$role" != qa-sdet ]; then
    kind=$(role_class "$role" 2>/dev/null || true)
  fi
  if [ "${tier:-}" = strong ]; then
    strong=1
  elif [ "$kind" = builder ] && [ -n "$spec_file" ] && [ -f "$spec_file" ] && builder_is_complex "$role" "$spec_file" "$title"; then
    strong=1
  elif [ "${tier:-}" = medium ] || [ -n "$medium_start" ]; then
    medium=1
  fi

  pick_role=$role
  [ "$pick_role" != builder ] || pick_role=fullstack-dev
  eff_avoid_family=${avoid_family:-}
  if [ -z "$eff_avoid_family" ] && [ "$pick_role" = architect-pm ] && [ "${FLEET_WATCH:-}" != 1 ]; then
    eff_avoid_family=$(resolve_coordinator_family || true)
  fi

  pick_py=${USAGE_GATE_PICK:-${USAGE_GATE_CLI:-$here/usage-gate.py}}
  pick_err="$WORKER_BRIEF_DIR/pick-backup.err"
  pick_args=(pick --role "$pick_role" --json)
  [ -z "$strong" ] || pick_args+=(--tier strong)
  [ -z "$medium" ] || pick_args+=(--tier medium)
  [ -z "${sensitive:-}" ] || pick_args+=(--sensitive)
  [ -z "${bounded:-}" ] || pick_args+=(--bounded)
  [ -z "${no_ui:-}" ] || pick_args+=(--no-ui)
  [ -z "$eff_avoid_family" ] || pick_args+=(--avoid-family "$eff_avoid_family")
  if [ "$mode" = avoid-provider ]; then
    pick_args+=(--avoid-provider "$target")
  else
    pick_args+=(--failed "$target")
    [ -z "${avoid_provider:-}" ] || pick_args+=(--avoid-provider "$avoid_provider")
  fi
  if [ -n "$host" ] && [ "$host" != all ]; then
    pick_args+=(--host "$host")
  fi
  [ "${FLEET_WATCH:-}" != 1 ] || pick_args+=(--auto)

  pick_out=$("$python3" "$pick_py" "${pick_args[@]}" 2>"$pick_err") || pick_ec=$?
  if [ "$pick_ec" -ne 0 ]; then
    [ ! -s "$pick_err" ] || cat "$pick_err" >&2
    return "$pick_ec"
  fi

  want_agent=$(jq -r '.selected.provider // empty' <<<"$pick_out" 2>/dev/null) || want_agent=''
  want_model=$(jq -r '.selected.model // empty' <<<"$pick_out" 2>/dev/null) || want_model=''
  while IFS= read -r flag; do [ -z "$flag" ] || want_extra+=("$flag"); done < <(jq -r '.selected.cli_args[2:][]?' <<<"$pick_out" 2>/dev/null)

  if [ -z "$want_agent" ] || [ -z "$want_model" ]; then
    [ ! -s "$pick_err" ] || cat "$pick_err" >&2
    return 3
  fi
  if [ "$mode" = avoid-provider ] && [ "$want_agent" = "$target" ]; then
    echo "worker-startup: backup pick returned excluded provider $want_agent ($want_model); failing closed" >&2
    return 3
  fi
  if [ "$mode" = failed ] && [ "$want_agent:$want_model" = "$target" ]; then
    echo "worker-startup: backup pick returned the same failed pair $target; failing closed" >&2
    return 3
  fi
  if [ "$want_agent" = grok ] && [ -n "${environment:-}" ] && ! fleet_pull_has_grok_hosts; then
    echo "worker-startup: backup pick returned grok on $environment with no grok_hosts; failing closed" >&2
    return 3
  fi

  agent=$want_agent
  model=$want_model
  effort_args=(${want_extra[@]+"${want_extra[@]}"})
  effort_for="$agent/$model"
  return 0
}

# The one antigravity swap rule (#1966, #3218). It reads and sets the caller's agent, model, effort_args, effort_for, and AGY_RULE_MARK.
#   before <host> <spec> <title>: nothing started yet. A verifier exits 4, so the next pass picks again and skips the
#     marked host. A muggle uses roles.muggle.chain. Any other start asks usage-gate.py pick --avoid-provider antigravity
#     and fails closed when no backup provider/model is available.
#   after <host> <spec> <title>: the start hit the sign-in screen. The host is marked first. Returns 10 for an issue start
#     with WORKER_STARTUP_AGY_SIGNIN=exit whose mark worked (#1832, unchanged), 4 for any other verifier (the caller undoes
#     the start and exits 4, even when the mark failed), else asks usage-gate.py pick --avoid-provider antigravity (or
#     muggle_claude_fallback for muggle) and fails closed if no backup provider/model is available.
agy_host_rule() { # before|after <host> <spec_file> <title>
  local phase=$1 host=$2 spec_file=${3:-} title=${4:-} pick_rc=0
  AGY_RULE_MARK=
  if [ "$phase" = before ]; then
    if is_verifier_start "$spec_file" "$title"; then
      echo "agy-signin: refused: $host is not signed in to agy, and a verifier never swaps to claude" >&2
      unrecord_placed_claim
      exit 4
    fi
    if [ "$(role_from_title "$title" || true)" = muggle ]; then
      echo "agy-signin: host=$host is agy-unavailable, using claude"
      muggle_claude_fallback
      return 0
    fi
    pick_backup_model avoid-provider antigravity "$host" "$spec_file" "$title" || pick_rc=$?
    if [ "$pick_rc" -ne 0 ]; then
      echo "agy-signin: refused: $host is agy-unavailable and no backup provider/model is available (pick exit $pick_rc)" >&2
      unrecord_placed_claim
      exit "$pick_rc"
    fi
    echo "agy-signin: host=$host is agy-unavailable, using $agent"
    return 0
  fi
  AGY_RULE_MARK=$("$python3" "$here/agy-signin.py" mark "$host" 2>/dev/null) || AGY_RULE_MARK=
  if [ "${WORKER_STARTUP_AGY_SIGNIN:-}" = exit ] && [ -n "$AGY_RULE_MARK" ]; then
    return "$AGY_SIGNIN_EXIT"
  fi
  if is_verifier_start "$spec_file" "$title"; then
    [ -n "$AGY_RULE_MARK" ] || echo "worker-startup: could not mark $host agy-unavailable" >&2
    return 4
  fi
  if [ "$(role_from_title "$title" || true)" = muggle ]; then
    [ -n "$AGY_RULE_MARK" ] || echo "worker-startup: could not mark $host agy-unavailable, falling back to claude in process" >&2
    echo "agy-signin: host=$host fell back to claude"
    muggle_claude_fallback
    return 0
  fi
  pick_backup_model avoid-provider antigravity "$host" "$spec_file" "$title" || pick_rc=$?
  if [ "$pick_rc" -ne 0 ]; then
    [ -n "$AGY_RULE_MARK" ] || echo "worker-startup: could not mark $host agy-unavailable" >&2
    echo "agy-signin: refused: $host hit sign-in screen and no backup provider/model is available (pick exit $pick_rc)" >&2
    return "$pick_rc"
  fi
  [ -n "$AGY_RULE_MARK" ] || echo "worker-startup: could not mark $host agy-unavailable, falling back to $agent in process" >&2
  echo "agy-signin: host=$host fell back to $agent"
  return 0
}

# The brief copy a worker gets: finish block and Builder line for this agent and model, refs line, role preamble.
# Antigravity and Grok load no MEMORY.md and run no owner-decisions-stop.py hook, so a decided item gets asked again (checked
# with a read only agy run, #1940). Their brief carries the owner decisions on its issue. Best effort: no issue, no repo, no
# decision or a failed gh read adds nothing.
with_owner_decisions() { # <spec_file> <title> <agent>
  local spec_file=$1 title=$2 agent=$3 ref repo num decisions out
  case "$agent" in antigravity|grok) ;; *) printf '%s\n' "$spec_file"; return 0 ;; esac
  ref=$(started_issue_ref "$spec_file" "$title")
  repo=${ref%%#*} num=${ref##*#}
  case "$num" in ''|*[!0-9]*) printf '%s\n' "$spec_file"; return 0 ;; esac
  [ -n "$repo" ] && [ "$repo" != "$ref" ] || { printf '%s\n' "$spec_file"; return 0; }
  decisions=$(bash "$here/owner-decisions.sh" "$repo" "$num" 2>/dev/null) || decisions=""
  if [ -z "$decisions" ]; then printf '%s\n' "$spec_file"; return 0; fi
  out=$(mktemp "$WORKER_BRIEF_DIR/spec.XXXXXX") || die "cannot write the spec copy"
  cp "$spec_file" "$out"
  printf '\n## Owner decisions (already decided; do not ask them again)\n%s\n' "$decisions" >>"$out"
  printf '%s\n' "$out"
}

# PR branch notice for a --pr brief; keeps any leading worker.md kickoff line on line 1 (#3185).
with_pr_branch_line() { # <spec_file> <pr number> <branch>
  local spec_file=$1 out first_line
  if grep -qF "You are on PR #$2's branch $3." "$spec_file"; then
    printf '%s\n' "$spec_file"
    return 0
  fi
  out=$(mktemp "$WORKER_BRIEF_DIR/spec.XXXXXX") || die "cannot write the spec copy"
  first_line=$(head -n 1 "$spec_file" 2>/dev/null || true)
  if grep -qE '^Read (.+/)?poteto-mode/worker\.md before anything else\.$' <<<"$first_line"; then
    {
      printf '%s\n\nYou are on PR #%s'\''s branch %s. Push to that branch. Do not open a new PR.\n' "$first_line" "$2" "$3"
      tail -n +2 "$spec_file"
    } >"$out"
  else
    {
      printf 'You are on PR #%s'\''s branch %s. Push to that branch. Do not open a new PR.\n\n' "$2" "$3"
      cat "$spec_file"
    } >"$out"
  fi
  printf '%s\n' "$out"
}

# A muggle walks the product with no code in reach (#2878), so its brief is the dispatcher's text under two lines.
# It gets no Finish block, issue reference, owner decisions or pstack preamble: each of those names code or a PR.
muggle_walk_id=''
muggle_resolve_walk_id() { # <title> [explicit_walk_id]
  local title=$1 explicit=${2:-} issue_num
  if [ -n "$explicit" ]; then
    case "$explicit" in
      .|..|.claude|archive|*/*) die "invalid --walk-id: $explicit" ;;
    esac
    [[ "$explicit" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "invalid --walk-id: $explicit"
    muggle_walk_id=$explicit
    return 0
  fi
  issue_num=$(printf '%s' "$title" | sed -nE 's/^#([0-9]+)\|.*$/\1/p')
  muggle_walk_id="$(date +%Y-%m-%d)-${issue_num:-walk}"
}

muggle_brief_spec() { # <spec_file> <title> -> prints the brief copy's path
  local out
  out=$(mktemp "${WORKER_BRIEF_DIR:-${TMPDIR:-/tmp}}/worker-startup-muggle.XXXXXX") || { echo "cannot write the spec copy" >&2; return 1; }
  {
    printf 'Read %s before anything else. It is the only file outside this folder you may open.\n' "${muggle_home:-$HOME}/.claude/agents/muggle.md"
    if [ -n "${muggle_walk_id:-}" ]; then
      printf 'This folder is your scratch folder: your walk folder is %s/ (brief at %s/brief.md). Save your screenshots in %s/screenshots/ and your report at %s/report.md.\n\n' \
        "$muggle_walk_id" "$muggle_walk_id" "$muggle_walk_id" "$muggle_walk_id"
    else
      printf 'This folder is your scratch folder: save your screenshots and report.md here.\n\n'
    fi
    cat "$1"
  } >"$out"
  stamp_worker_role "$out" "$2"
}

# brief-lint.sh checks a code brief (Refs, Allowed files, Verify). A muggle brief is checked for the opposite: it
# must stay blind, so a link to the code host, an issue or PR reference line, or a diff is refused.
muggle_brief_lint() { # <spec_file>: prints the offending lines and returns 1
  local hits rc=0
  # No pipe: under pipefail a `| head` that closes early kills grep, and a failed pipeline must not read as "blind".
  # grep exits 1 only when nothing matched; a hit (0) or an unreadable brief (2) both refuse.
  hits=$(grep -m 5 -n -i -E 'github\.com|gitlab\.com|/pull/[0-9]|^(Refs|Closes|Fixes|Resolves) |^```diff|^diff --git|^@@ ' "$1") || rc=$?
  [ "$rc" -ne 1 ] || return 0
  printf 'muggle brief is not blind: name the screens and the jobs only, no PR, issue, diff or code link\n%s\n' "$hits"
  return 1
}

# Runs one of the muggle helper functions below on another host. The function and its arguments go over stdin, so that
# host needs no new script and its login shell never reads the arguments.
muggle_ssh() { # <host> <function> <arg>...
  local host=$1 fn=$2
  shift 2
  ssh -o BatchMode=yes -o ConnectTimeout=10 -- "$host" bash -s <<<"$(declare -f muggle_prepare_slot "$fn"); $fn$(printf ' %q' "$@")"
}

# Clean earlier walk folders, briefs, and reports out of a muggle slot into walks/archive/,
# write the new brief at <slot>/<walk-id>/brief.md, and fail closed if any stray file remains
# outside .claude/ and <walk-id>/ (#3154). Runs locally or over ssh (muggle_ssh exports it).
muggle_prepare_slot() { # <slot> <walk_id> <brief_b64>
  local slot=$1 walk_id=$2 brief_b64=$3
  local scratch_root walks_root walks_real slot_real parent_dir archive_dir slot_base stamp loose_dir='' entry base child cbase _s staged=0
  local dest suffix tmp_brief
  case "$walk_id" in
    ''|.|..|.claude|archive|*/*) echo "refused: invalid muggle walk-id: $walk_id" >&2; return 1 ;;
  esac
  [[ "$walk_id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { echo "refused: invalid muggle walk-id: $walk_id" >&2; return 1; }
  [ -d "$slot" ] && [ ! -L "$slot" ] || { echo "refused: muggle slot is missing or a symlink: $slot" >&2; return 1; }
  slot_real=$(cd -P "$slot" 2>/dev/null && pwd -P) || { echo "refused: cannot resolve muggle slot: $slot" >&2; return 1; }
  scratch_root=${AGENT_SCRATCH_ROOT:-$HOME/.cache/agent-team}
  scratch_root=${scratch_root%/}
  walks_root="$scratch_root/walks"
  walks_real=$(cd -P "$walks_root" 2>/dev/null && pwd -P) || walks_real=''
  parent_dir=$(dirname "$slot_real")
  slot_base=$(basename "$slot_real")
  case "$slot_base" in
    slot-?*) ;;
    *) slot_base='' ;;
  esac
  if [ -z "$walks_real" ] || [ -L "$walks_root" ] || [ "$parent_dir" != "$walks_real" ] || [ -z "$slot_base" ]; then
    echo "refused: $slot_real is not a walk slot (expected a slot-* folder under $walks_root)" >&2
    return 1
  fi
  slot=$slot_real
  [ ! -L "$slot/.claude" ] || { echo "refused: $slot/.claude is a symlink" >&2; return 1; }
  archive_dir="$walks_real/archive"
  [ ! -L "$archive_dir" ] || { echo "refused: walks archive is a symlink: $archive_dir" >&2; return 1; }

  # Remove plain Finder .DS_Store files at the slot top, walk folder, and screenshots/ so they neither block
  # start nor spoil a pre-staged walk folder. A symlink named .DS_Store is left intact and refused below.
  if [ -f "$slot/.DS_Store" ] && [ ! -L "$slot/.DS_Store" ]; then
    rm -f -- "$slot/.DS_Store" || { echo "refused: cannot remove $slot/.DS_Store" >&2; return 1; }
  fi
  if [ -d "$slot/$walk_id" ] && [ ! -L "$slot/$walk_id" ]; then
    if [ -f "$slot/$walk_id/.DS_Store" ] && [ ! -L "$slot/$walk_id/.DS_Store" ]; then
      rm -f -- "$slot/$walk_id/.DS_Store" || { echo "refused: cannot remove $slot/$walk_id/.DS_Store" >&2; return 1; }
    fi
    if [ -d "$slot/$walk_id/screenshots" ] && [ ! -L "$slot/$walk_id/screenshots" ] \
      && [ -f "$slot/$walk_id/screenshots/.DS_Store" ] && [ ! -L "$slot/$walk_id/screenshots/.DS_Store" ]; then
      rm -f -- "$slot/$walk_id/screenshots/.DS_Store" || { echo "refused: cannot remove $slot/$walk_id/screenshots/.DS_Store" >&2; return 1; }
    fi
  fi

  # Preserve a pre-staged Muggle #2 walk folder when it holds shared-screenshots/ (plus optionally empty screenshots/
  # and/or a brief.md left by an earlier failed start, with no report.md or live screenshots yet).
  if [ -d "$slot/$walk_id" ] && [ ! -L "$slot/$walk_id" ]; then
    staged=1
    for child in "$slot/$walk_id"/* "$slot/$walk_id"/.[!.]* "$slot/$walk_id"/..?*; do
      [ -e "$child" ] || [ -L "$child" ] || continue
      cbase=${child##*/}
      if [ -L "$child" ]; then
        staged=0; break
      fi
      case "$cbase" in
        shared-screenshots)
          [ -d "$child" ] || { staged=0; break; }
          ;;
        screenshots)
          [ -d "$child" ] || { staged=0; break; }
          for _s in "$child"/* "$child"/.[!.]* "$child"/..?*; do
            if [ -e "$_s" ] || [ -L "$_s" ]; then staged=0; break 2; fi
          done
          ;;
        brief.md)
          [ -f "$child" ] || { staged=0; break; }
          ;;
        *) staged=0; break ;;
      esac
    done
    [ -d "$slot/$walk_id/shared-screenshots" ] && [ ! -L "$slot/$walk_id/shared-screenshots" ] || staged=0
  fi

  # Pass 1: fail closed before mutating if any symlink or unrecognized stray file sits in the slot.
  for entry in "$slot"/* "$slot"/.[!.]* "$slot"/..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    base=${entry##*/}
    [ "$base" != .claude ] || continue
    if [ -L "$entry" ]; then
      echo "refused: stray symlink in muggle slot $slot outside .claude/ and $walk_id/: $base" >&2
      return 1
    fi
    if [ "$base" = "$walk_id" ] && [ "$staged" -eq 1 ]; then
      continue
    fi
    if [ -d "$entry" ]; then
      continue
    fi
    if [ -f "$entry" ]; then
      case "$base" in
        brief.md|brief-*.md|*-brief.md|report.md|report-*.md|*-report.md|manifest.tsv|*.png)
          continue ;;
      esac
    fi
    echo "refused: stray file in muggle slot $slot outside .claude/ and $walk_id/: $base" >&2
    return 1
  done

  # Pass 2: move earlier walk folders, briefs, and reports into walks/archive/.
  stamp=$(date +%Y%m%dT%H%M%S)
  for entry in "$slot"/* "$slot"/.[!.]* "$slot"/..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    base=${entry##*/}
    [ "$base" != .claude ] || continue
    if [ "$base" = "$walk_id" ] && [ "$staged" -eq 1 ]; then
      continue
    fi
    mkdir -p "$archive_dir" || { echo "refused: cannot create walks archive $archive_dir" >&2; return 1; }
    if [ -d "$entry" ]; then
      dest="$archive_dir/$base"
      if [ -e "$dest" ] || [ -L "$dest" ]; then
        dest="$archive_dir/${base}-${stamp}"
        suffix=0
        while [ -e "$dest" ] || [ -L "$dest" ]; do
          suffix=$((suffix + 1))
          dest="$archive_dir/${base}-${stamp}-${suffix}"
        done
      fi
      mv -- "$entry" "$dest" || { echo "refused: cannot archive earlier walk folder $entry to $dest" >&2; return 1; }
    else
      if [ -z "$loose_dir" ]; then
        loose_dir="$archive_dir/${slot_base}-prewalk-${stamp}"
        suffix=0
        while [ -e "$loose_dir" ] || [ -L "$loose_dir" ]; do
          suffix=$((suffix + 1))
          loose_dir="$archive_dir/${slot_base}-prewalk-${stamp}-${suffix}"
        done
        mkdir -p "$loose_dir" || { echo "refused: cannot create archive folder $loose_dir" >&2; return 1; }
      fi
      mv -- "$entry" "$loose_dir/$base" || { echo "refused: cannot archive earlier file $entry to $loose_dir/$base" >&2; return 1; }
    fi
  done

  # Pass 3: create the new walk folder and write brief.md inside it.
  mkdir -p "$slot/$walk_id/screenshots" || { echo "refused: cannot create muggle walk folder $slot/$walk_id" >&2; return 1; }
  tmp_brief="$slot/$walk_id/.brief.md.tmp.$$"
  python3 -c 'import base64, sys; sys.stdout.buffer.write(base64.b64decode(sys.argv[1]))' "$brief_b64" >"$tmp_brief" \
    && mv -f -- "$tmp_brief" "$slot/$walk_id/brief.md" \
    || { rm -f -- "$tmp_brief"; echo "refused: cannot write $slot/$walk_id/brief.md" >&2; return 1; }

  # Pass 4: fail closed if any stray entry remains outside .claude/ and <walk-id>/.
  for entry in "$slot"/* "$slot"/.[!.]* "$slot"/..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    base=${entry##*/}
    case "$base" in
      .claude|"$walk_id") ;;
      *)
        echo "refused: stray entry remains in muggle slot $slot outside .claude/ and $walk_id/: $base" >&2
        return 1 ;;
    esac
  done
}

# The checks of muggle_scratch_check on the host itself. Prints its home and the folder's real path.
muggle_remote_check() { # <scratch>
  local real git_says
  real=$(cd "$1" 2>/dev/null && pwd -P) || { echo "the muggle scratch folder does not exist there: $1" >&2; return 1; }
  if git_says=$(LC_ALL=C git -C "$real" rev-parse --git-dir 2>&1); then
    echo "refused: the muggle scratch folder $real is inside a git repo, where the code is in reach" >&2
    return 1
  fi
  # Only this answer means "no repo": a missing git or a repo another user owns also fails.
  case "$git_says" in
    *"not a git repository"*) ;;
    *) echo "refused: git could not tell whether $real is inside a repo: $git_says" >&2; return 1 ;;
  esac
  if [ ! -f "$HOME/.claude/agents/muggle.md" ] || [ ! -f "$HOME/.claude/hooks/guard-bash.py" ]; then
    echo "no $HOME/.claude/agents/muggle.md or guard-bash.py there: run ~/dotfiles/script/agent-team.sh machine on that host first" >&2
    return 1
  fi
  printf 'muggle-home=%s\nmuggle-scratch=%s\n' "$HOME" "$real"
}

# Cleans the slot, writes brief.md, writes the hook entry, then runs it on two searches: / must be denied and the folder
# itself must not. A host with no python3 or an older guard-bash.py would let everything through, and a wrong folder in
# the entry would block all work.
muggle_remote_write() { # <scratch> <settings json> <hook command> <walk_id> <brief_b64>
  local outside inside
  muggle_prepare_slot "$1" "$4" "$5" || return 1
  mkdir -p "$1/.claude" && printf '%s\n' "$2" >"$1/.claude/settings.json" || return 1
  outside=$(cd "$1" && echo '{"tool_name":"Grep","tool_input":{"pattern":"x","path":"/"}}' | sh -c "$3")
  inside=$(cd "$1" && echo '{"tool_name":"Grep","tool_input":{"pattern":"x","path":"."}}' | sh -c "$3")
  case "$inside" in
    *'"permissionDecision": "deny"'*) echo "the hook entry there blocks its own folder $1" >&2; return 1 ;;
  esac
  case "$outside" in
    *'"permissionDecision": "deny"'*) ;;
    *) echo "the hook entry does not hold a muggle there: check python3 and pull ~/dotfiles on that host" >&2; return 1 ;;
  esac
}

# Presets file for role chains (mirrors usage-gate.py load_presets, falling back to this repo's copy).
resolve_presets_file() {
  if [ -n "${USAGE_GATE_PRESETS:-}" ]; then
    printf '%s\n' "$USAGE_GATE_PRESETS"
  elif [ -f "$HOME/.orca/presets.json" ]; then
    printf '%s\n' "$HOME/.orca/presets.json"
  else
    printf '%s\n' "$here/../.orca/presets.json"
  fi
}

# Validate a muggle's (agent, model) against roles.muggle.chain in .orca/presets.json (#3149),
# and populate effort_args / effort_for when that entry names an effort (e.g. Claude Opus medium).
resolve_muggle_preset() {
  local presets chain matched effort allowed
  presets=$(resolve_presets_file)
  [ -f "$presets" ] || die "muggle presets file not found: $presets"
  chain=$(jq -ce '.roles.muggle.chain | select(type == "array" and length > 0)' "$presets" 2>/dev/null) \
    || die "cannot read roles.muggle.chain from $presets"
  matched=$(jq -ce --arg a "$agent" --arg m "$model" \
    '[.[] | select(.provider == $a and .model == $m)] | .[0] // empty' <<<"$chain" 2>/dev/null) || matched=''
  if [ -z "$matched" ]; then
    allowed=$(jq -r 'map("\(.provider)/\(.model)" + (if .effort then " (effort \(.effort))" else "" end)) | join(", ")' <<<"$chain")
    echo "worker-startup: refused: muggle does not allow --agent $agent --model $model (allowed in roles.muggle.chain: $allowed)" >&2
    exit 2
  fi
  effort=$(jq -r '.effort // empty' <<<"$matched")
  if [ -n "$effort" ]; then
    effort_args=(--effort "$effort")
    effort_for="$agent/$model"
  else
    effort_args=()
    effort_for=''
  fi
}

# When an Antigravity muggle falls back to Claude via agy_host_rule, take the Claude entry from roles.muggle.chain.
muggle_claude_fallback() {
  local presets entry
  presets=$(resolve_presets_file)
  [ -f "$presets" ] || die "muggle presets file not found: $presets"
  entry=$(jq -ce '[.roles.muggle.chain[]? | select(.provider == "claude")] | .[0] // empty' "$presets" 2>/dev/null) \
    || die "cannot find a claude fallback in roles.muggle.chain ($presets)"
  agent=claude
  model=$(jq -r '.model // empty' <<<"$entry")
  [ -n "$model" ] || die "missing claude model in roles.muggle.chain ($presets)"
  resolve_muggle_preset
}

# Refuse a non-muggle start whose worktree path is a main checkout (or subdirectory of one, or a configured remote main checkout, #3156).
refuse_main_checkout_worktree() { # <worktree_path> [environment]
  local raw=${1:-} env_name=${2:-} p git_dir common_dir cfg p_cfg candidate cand_key p_key is_wt=0
  [ -n "$raw" ] || return 0
  p=$(expand_tilde "$raw")
  p=${p%/}
  if [ -z "$env_name" ] && [ -d "$p" ]; then
    if [ -f "$p/.git" ]; then
      is_wt=1
    elif [ -d "$p/.git" ]; then
      echo "worker-startup: refused: worktree path $raw is a main checkout; pass a linked worktree or use --name/--repo" >&2
      exit 2
    else
      git_dir=$(git -C "$p" rev-parse --path-format=absolute --git-dir 2>/dev/null || true)
      common_dir=$(git -C "$p" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
      if [ -n "$git_dir" ] && [ -n "$common_dir" ]; then
        git_dir=$(canonical_dir_key "$git_dir")
        common_dir=$(canonical_dir_key "$common_dir")
        if [ "$git_dir" = "$common_dir" ]; then
          echo "worker-startup: refused: worktree path $raw is inside a main checkout; pass a linked worktree or use --name/--repo" >&2
          exit 2
        fi
        is_wt=1
      fi
    fi
  fi
  [ "$is_wt" -eq 0 ] || return 0
  p_key=$(canonical_dir_key "$p")
  local -a main_candidates=()
  main_candidates+=("$(resolve_dotfiles_dir)")
  cfg=$(resolve_fleet_pull_config)
  if [ -f "$cfg" ]; then
    while IFS= read -r candidate; do
      [ -n "$candidate" ] && main_candidates+=("$candidate")
    done < <(jq -r '(.repos // [])[]' "$cfg" 2>/dev/null || true)
  fi
  p_cfg=$(resolve_placement_config)
  if [ -f "$p_cfg" ]; then
    while IFS= read -r candidate; do
      [ -n "$candidate" ] && main_candidates+=("$candidate")
    done < <(jq -r '
      (.worker_placement.repo_roots // {} | .. | strings),
      (.worker_placement.repos // {} | .. | strings | sub("^path:"; ""))
    ' "$p_cfg" 2>/dev/null | grep -E '^(~|/)' || true)
  fi
  for candidate in "${main_candidates[@]+"${main_candidates[@]}"}"; do
    [ -n "$candidate" ] || continue
    cand_key=$(canonical_dir_key "$candidate")
    [ -n "$cand_key" ] && [ "$cand_key" != "/" ] || continue
    if [ "$p_key" = "$cand_key" ] || [[ "$p_key" == "$cand_key/"* ]]; then
      echo "worker-startup: refused: worktree path $raw matches configured main checkout $candidate; pass a linked worktree or use --name/--repo" >&2
      exit 2
    fi
  done
}

# The scratch folder a muggle starts in: existing and outside every git repo, on this host or on the --on host (#2953).
# A remote check sets muggle_home and muggle_scratch to that host's own paths.
muggle_home='' muggle_scratch=''
muggle_scratch_check() { # <scratch> <environment>
  local scratch=$1 role_file="$HOME/.claude/agents/muggle.md" guard="$HOME/.claude/hooks/guard-bash.py"
  [ -n "$scratch" ] || die "a muggle starts in a scratch folder outside any repo: pass --worktree-path <folder>"
  case "$scratch" in /*) ;; *) die "worktree path must be absolute" ;; esac
  if [ -n "$2" ]; then
    local seen
    seen=$(muggle_ssh "$2" muggle_remote_check "$scratch") || die "the muggle scratch folder check failed on $2 (over ssh)"
    muggle_home=$(sed -n 's/^muggle-home=//p' <<<"$seen")
    muggle_scratch=$(sed -n 's/^muggle-scratch=//p' <<<"$seen")
    case "$muggle_home:$muggle_scratch" in /*:/*) return 0 ;; esac
    die "the muggle scratch folder check on $2 gave no clear answer"
  fi
  [ -d "$scratch" ] || die "the muggle scratch folder does not exist: $scratch"
  ! git -C "$scratch" rev-parse --git-dir >/dev/null 2>&1 \
    || die "refused: the muggle scratch folder $scratch is inside a git repo, where the code is in reach"
  [ -f "$role_file" ] && [ -f "$guard" ] \
    || die "no $role_file or $guard on this host: run ~/dotfiles/script/agent-team.sh machine first"
}

# The folder gets its own hook entry: the host's entry covers Bash and the file tools only, and the muggle policy must
# also see Glob, Grep and every other tool. MUGGLE_SCRATCH makes guard-bash.py apply that policy whatever the brief
# says. Before writing the hook entry, muggle_prepare_slot archives earlier walk folders/briefs/reports into
# walks/archive/, writes <walk-id>/brief.md, and fails closed if any stray file remains outside .claude/ and <walk-id>/.
# Orca takes the folder as a folder workspace (adding it twice is fine), then hides it from the sidebar. Only Claude runs these hooks (#1940, #3154, #3506).
muggle_scratch_setup() { # <scratch> <agent> <environment> <spec_file> <walk_id>
  local scratch=$1 agent_name=$2 env_name=$3 spec_file=$4 walk_id=$5 cmd json brief_b64 hide_rc=0
  brief_b64=$(base64 <"$spec_file" | tr -d '\r\n') || die "cannot encode muggle brief $spec_file"
  # jq quotes the paths: printf %q in macOS bash 3.2 breaks a Chinese character (#2953).
  cmd=$(jq -rn --arg dir "$scratch" --arg guard "${muggle_home:-$HOME}/.claude/hooks/guard-bash.py" \
    '"MUGGLE_SCRATCH=\($dir | @sh) python3 \($guard | @sh)"') || die "cannot build the muggle hook entry"
  json=$(jq -n --arg cmd "$cmd" '{hooks: {PreToolUse: [{matcher: "*", hooks: [{type: "command", command: $cmd}]}]}}') \
    || die "cannot build the muggle hook entry"
  if [ -n "$env_name" ]; then
    muggle_ssh "$env_name" muggle_remote_write "$scratch" "$json" "$cmd" "$walk_id" "$brief_b64" >&2 \
      || die "cannot set up the muggle slot and hook entry in $scratch on $env_name"
  else
    muggle_prepare_slot "$scratch" "$walk_id" "$brief_b64" \
      || die "cannot prepare muggle slot $scratch"
    mkdir -p "$scratch/.claude" || die "cannot write $scratch/.claude"
    printf '%s\n' "$json" >"$scratch/.claude/settings.json" || die "cannot write $scratch/.claude/settings.json"
  fi
  "$orca" repo add --path "$scratch" --kind folder ${env_name:+--environment "$env_name"} --json >/dev/null 2>&1 \
    || die "Orca did not take $scratch as a folder workspace (orca repo add --kind folder)"
  "$orca" repo hide --repo "path:$scratch" ${env_name:+--environment "$env_name"} --json >/dev/null 2>&1 || hide_rc=$?
  [ "$hide_rc" -eq 0 ] \
    || echo "worker-startup: WARNING: could not hide muggle folder workspace $scratch (orca repo hide exit $hide_rc)" >&2
  [ "$agent_name" = claude ] || echo "worker-startup: WARNING: a $agent_name muggle is not held by the read hook (only Claude runs it, #1940)" >&2
}

build_brief_spec() { # <orig_spec> <run> <title> <agent> <model> [repo_dir]
  local s repo_dir=${6:-} lint_s
  if [ "$(role_from_title "$3" || true)" = muggle ]; then
    muggle_brief_spec "$1" "$3"
    return
  fi
  [ -n "$repo_dir" ] || repo_dir=$(resolve_preamble_repo_dir "${claim_repo_sel:-${repo:-}}" "${wt:-}")
  s=$(with_finish_block "$1" "$2" "$4" "$5" "$3") || return $?
  s=$(with_owner_decisions "$s" "$3" "$4") || return $?
  s=$(with_refs_line "$s" "$3") || return $?
  if [ -n "${PR_START_NUMBER:-}" ] && [ -n "${PR_START_BRANCH:-}" ]; then
    s=$(with_pr_branch_line "$s" "$PR_START_NUMBER" "$PR_START_BRANCH") || return $?
  fi
  # Save a pre-preamble stamped copy for brief-lint so system-injected $HOME/.agents paths under /tmp on CI
  # never trigger R16 /tmp/ scratch directive false positives while author-written /tmp/ paths are still caught (#3185).
  if [ -n "${LINT_SPEC_OUT:-}" ]; then
    lint_s=$(stamp_worker_role "$s" "$3") || return $?
    cp "$lint_s" "$LINT_SPEC_OUT" || return $?
  fi
  s=$(prepend_role_preamble "$s" "$3" "$repo_dir") || return $?
  s=$(stamp_worker_role "$s" "$3") || return $?
  printf '%s\n' "$s"
}

# A builder brief for a backlog line ("#<issue> L<n>" in the title or the brief's first heading) is refused
# when a merged PR title already carries that line. Skipped when the lookup fails.
refuse_merged_backlog_line() { # <spec_file> <title>
  local spec_file=$1 title=$2 role kind key repo raw merged
  role=$(role_from_title "$title")
  [ -n "$role" ] || return 0
  [ "$role" = qa-sdet ] && return 0 # a verifier start never edits the issue labels (#1271)
  kind=$(role_class "$role") || return 0
  [ "$kind" = builder ] || return 0
  key=$({ printf '%s\n' "$title"; grep -m1 '^# ' "$spec_file"; } | grep -oE '#[0-9]+ L[0-9]+' | head -1 || true)
  [ -n "$key" ] || return 0
  repo=$(grep -m1 -oE '^Refs [A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#' "$spec_file" | sed -e 's/^Refs //' -e 's/#$//' || true)
  [ -n "$repo" ] || repo=$(cwd_repo_slug)
  [ -n "$repo" ] || return 0
  raw=$(gh_rest search-issues --query "is:pr is:merged repo:$repo ${key#\#} in:title" --limit 30 2>/dev/null || true)
  [ -n "$raw" ] || return 0
  merged=$(jq -r --arg key "$key" '[.[] | select((.title // "") | test($key + "\\b"))][0].number // empty' <<<"$raw" 2>/dev/null || true)
  [ -z "$merged" ] || die "refused: $key already merged in PR #$merged; check the backlog before building it again"
}

# A builder brief whose issue (started_issue_ref) a merged PR already closed with Closes, Fixes or Resolves is refused (#1158, #1811).
# A Refs link does not count: a spec PR refs its issue without delivering it. A failed REST call lets the start go on.
refuse_delivered_issue() { # <spec_file> <title> <allow_reason> [<repo_sel> <worktree>]
  local spec_file=$1 title=$2 allow=$3 start_repo=${4:-} start_wt=${5:-} role kind ref repo num raw prs btype
  role=$(role_from_title "$title")
  [ -n "$role" ] || return 0
  [ "$role" = qa-sdet ] && return 0 # a verifier start never edits the issue labels (#1271)
  kind=$(role_class "$role") || return 0
  [ "$kind" = builder ] || return 0
  btype=$(sed -n 's/^Type:[[:space:]]*//p' "$spec_file" | head -1)
  case "$btype" in rework|verify) return 0 ;; esac
  ref=$(started_issue_ref "$spec_file" "$title")
  [ -n "$ref" ] || return 0
  num=${ref##*#}
  repo=${ref%%#*}
  # A brief that names no repo (`Refs #n`) belongs to the --repo target, not to the folder this script runs in, whose
  # merged PRs may close the same number in another repo (#2260). Unresolved: skip the check.
  [ -n "$repo" ] || repo=$(start_repo_slug "$start_repo" "$start_wt")
  if [ -z "$repo" ]; then
    echo "worker-startup: delivered-issue check skipped: repo of $ref unknown" >&2
    return 0
  fi
  if ! raw=$(gh_rest search-issues --query "is:pr is:merged repo:$repo $num in:body" --limit 30 2>/dev/null) \
    || ! prs=$(jq -r --arg num "$num" '[.[] | select((.body // "") | test("(?i)\\b(close[sd]?|fix(e[sd])?|resolve[sd]?):?\\s+([A-Za-z0-9_./-]+)?#" + $num + "\\b")) | .number] | map("#" + tostring) | join(", ")' <<<"$raw" 2>/dev/null); then
    echo "worker-startup: delivered-issue check skipped: gh failed" >&2
    return 0
  fi
  [ -n "$prs" ] || return 0
  if [ -n "$allow" ]; then
    echo "worker-startup: --allow-delivered: $ref already delivered by $prs ($allow)" >&2
    return 0
  fi
  die "refused: $ref already delivered by merged PR $prs; close the issue, or pass --allow-delivered REASON"
}

# A builder start whose Allowed files overlap an in-progress issue or an open PR is refused (#1678).
# --allow-overlap REASON overrides. A missing gh or a failed lookup lets the start go on (check-issue-overlap.sh exits 0 then).
# One liveness filter for both worker scans (#2453): a worker is not live when its top-level liveness or its
# projection.liveness.verdict says exited, sleep or settled. Each scan loads this source with exec(os.environ[...]).
worker_liveness_py='
def worker_is_live(w):
    proj = (w.get("projection") or {}).get("liveness") or {}
    for v in (w.get("liveness"), proj.get("verdict") if isinstance(proj, dict) else None):
        if re.match(r"^(exited|sleep|settled)$", str(v or "live")):
            return False
    return True
'

# Read every page of fleet-wide non-released workers (limit 100, following nextCursor up to 50 pages per state) with
# ORCA_TERMINAL_HANDLE cleared so Orca does not scope results to the caller's run (#3185, #3210). Also read page 1 of
# the unfiltered --include-remote query to capture remote rows whose terminalState is null or empty (#1271), following
# nextCursor only while a page contains a null/empty terminalState or live/non-terminal state (capped at 5 pages so
# closed released history never hits the page cap). Merges and deduplicates by dispatchId, keeping non-empty fields.
# Prints one {"ok":true,"result":{"workers":[...]}} on stdout; returns non-zero with no partial output on any failure,
# bad JSON, ok:false, missing workers list, non-string or repeating cursor, or a filtered state exceeding 50 pages.
fleet_worker_pages() {
  "$python3" - "$orca" <<'PY'
import json, os, subprocess, sys

orca = sys.argv[1]
env = dict(os.environ, ORCA_TERMINAL_HANDLE='')
states = ('active', 'reclaimable', 'retained', 'release_pending', 'release_unknown')
live_states = frozenset(('ready', 'running', 'starting', 'queued', 'waiting', 'pending', 'active', 'dispatched'))
all_workers = []
seen_dispatches = {}
max_pages = 50
max_unfiltered_pages = 5

def fetch_page(label, extra_args, cursor, page_num):
    cmd = [
        orca, 'orchestration', 'worker-list',
        '--include-remote', *extra_args,
        '--limit', '100', '--json',
    ]
    if cursor:
        cmd.extend(['--cursor', cursor])
    try:
        proc = subprocess.run(cmd, env=env, capture_output=True, text=True)
    except Exception as exc:
        print(f'worker-startup: fleet worker-list ({label}) page {page_num} failed: {exc}', file=sys.stderr)
        sys.exit(1)
    if proc.returncode != 0:
        print(f'worker-startup: fleet worker-list ({label}) page {page_num} exited {proc.returncode}', file=sys.stderr)
        sys.exit(1)
    try:
        data = json.loads(proc.stdout)
    except Exception:
        print(f'worker-startup: fleet worker-list ({label}) page {page_num} returned invalid JSON', file=sys.stderr)
        sys.exit(1)
    if not isinstance(data, dict) or data.get('ok') is False:
        print(f'worker-startup: fleet worker-list ({label}) page {page_num} returned ok:false or non-object', file=sys.stderr)
        sys.exit(1)
    res = data.get('result') if isinstance(data.get('result'), dict) else data
    workers = res.get('workers')
    if not isinstance(workers, list):
        print(f'worker-startup: fleet worker-list ({label}) page {page_num} missing workers list', file=sys.stderr)
        sys.exit(1)
    page_obj = res.get('page') if isinstance(res.get('page'), dict) else {}
    next_cursor = res.get('nextCursor')
    if next_cursor is None or next_cursor == '':
        next_cursor = page_obj.get('nextCursor')
    if next_cursor is not None and next_cursor != '' and not isinstance(next_cursor, str):
        print(f'worker-startup: fleet worker-list ({label}) page {page_num} returned non-string nextCursor', file=sys.stderr)
        sys.exit(1)
    return workers, next_cursor or ''

def record_workers(workers):
    for w in workers:
        did = w.get('dispatchId') if isinstance(w, dict) else None
        if isinstance(did, str) and did:
            existing = seen_dispatches.get(did)
            if existing is not None:
                for k, v in w.items():
                    cur = existing.get(k)
                    if v is not None and v != '' and (cur is None or cur == ''):
                        existing[k] = v
                continue
            seen_dispatches[did] = w
        all_workers.append(w)

def page_needs_more_unfiltered(workers):
    for w in workers:
        if not isinstance(w, dict):
            continue
        tstate = w.get('terminalState')
        if tstate is None or str(tstate).strip() == '':
            return True
        for field in ('state', 'workerState', 'dispatchStatus'):
            val = w.get(field)
            if isinstance(val, str) and val.strip().lower() in live_states:
                return True
    return False

for state in states:
    cursor = ''
    seen_cursors = set()
    for page_num in range(1, max_pages + 1):
        workers, next_cursor = fetch_page(state, ['--terminal-state', state], cursor, page_num)
        record_workers(workers)
        if not next_cursor:
            break
        if next_cursor in seen_cursors:
            print(f'worker-startup: fleet worker-list ({state}) cursor repeated on page {page_num}', file=sys.stderr)
            sys.exit(1)
        if page_num == max_pages:
            print(f'worker-startup: fleet worker-list ({state}) exceeded {max_pages} pages', file=sys.stderr)
            sys.exit(1)
        seen_cursors.add(next_cursor)
        cursor = next_cursor

cursor = ''
seen_cursors = set()
for page_num in range(1, max_unfiltered_pages + 1):
    workers, next_cursor = fetch_page('unfiltered', [], cursor, page_num)
    record_workers(workers)
    if not next_cursor or not page_needs_more_unfiltered(workers):
        break
    if next_cursor in seen_cursors:
        print(f'worker-startup: fleet worker-list (unfiltered) cursor repeated on page {page_num}', file=sys.stderr)
        sys.exit(1)
    if page_num == max_unfiltered_pages:
        break
    seen_cursors.add(next_cursor)
    cursor = next_cursor

print(json.dumps({'ok': True, 'result': {'workers': all_workers}}, separators=(',', ':')))
PY
}

# <run> is optional: with it, the issues that have a live worker or live terminal go to --live-issues (#2453, #3185) so a stale label
# does not block. An unreadable task or worker list passes no flag, so every in-progress issue still counts.
live_issue_numbers() { # <run>: comma list of issue numbers with a live worker or terminal; fails when the run cannot be read
  local run=$1 tasks workers fleet_workers terminals
  tasks=$("$orca" orchestration task-list --run "$run" --full --json 2>/dev/null) || return 1
  workers=$("$orca" orchestration worker-list --run "$run" --include-remote --json 2>/dev/null) || return 1
  fleet_workers=$(fleet_worker_pages 2>/dev/null) || return 1
  terminals=$("$orca" terminal list --json 2>/dev/null) || terminals='{"ok":true,"result":{"terminals":[]}}'
  WORKER_LIVENESS_PY=$worker_liveness_py "$python3" - 3<<<"$tasks" 4<<<"$workers" 5<<<"$fleet_workers" 6<<<"$terminals" <<'PY'
import json, os, re, sys
exec(os.environ['WORKER_LIVENESS_PY'])
def load(fd, key, strict=True):
    try:
        with os.fdopen(fd) as f:
            d = json.load(f)
        if not isinstance(d, dict) or d.get('ok') is False:
            raise ValueError
        v = (d.get('result') if isinstance(d.get('result'), dict) else d).get(key)
        if not isinstance(v, list):
            raise ValueError
        return v
    except Exception:
        if strict:
            sys.exit(3)
        return []
by_id = {t.get('id'): t for t in load(3, 'tasks', strict=True)}
seen = set()
workers = []
for w in load(4, 'workers', strict=True) + load(5, 'workers', strict=True):
    did = w.get('dispatchId')
    if did and did in seen:
        continue
    if did:
        seen.add(did)
    workers.append(w)
dead = re.compile(r'^(completed|succeeded|failed|stopped|cancelled|abandoned|released|rejected)$')
def worker_term_handle(w):
    res = w.get('resource') if isinstance(w.get('resource'), dict) else {}
    proj = w.get('projection') if isinstance(w.get('projection'), dict) else {}
    proj_term = proj.get('terminal') if isinstance(proj.get('terminal'), dict) else {}
    for cand in (
        w.get('agentTerminalHandle'),
        res.get('terminalHandle'),
        w.get('terminalHandle'),
        proj_term.get('handle'),
        proj_term.get('id'),
        w.get('terminal'),
    ):
        if isinstance(cand, dict):
            h = cand.get('handle') or cand.get('id') or ''
            if h:
                return str(h)
        elif isinstance(cand, str) and cand.strip():
            return cand.strip()
    return ''
nums = set()
live_handles, dead_handles = set(), set()
for w in workers:
    is_dead = (
        bool(dead.match(str(w.get('dispatchStatus') or w.get('workerState') or w.get('state') or '').lower()))
        or not worker_is_live(w)
        or bool(re.match(r'^(released|release_unknown)$', str(w.get('terminalState') or 'active')))
    )
    th = worker_term_handle(w)
    if is_dead:
        if th:
            dead_handles.add(th)
        continue
    if th:
        live_handles.add(th)
    t = by_id.get(w.get('taskId')) or {}
    title = t.get('title') or t.get('task_title') or t.get('display_name') or w.get('title') or ''
    m = re.match(r'^#([0-9]+)\|', title)
    if m:
        nums.add(m.group(1))
    in_section = False
    for line in (t.get('spec') or '').splitlines():
        line = line.strip()
        if re.match(r'^#{1,6}[ \t]*Issues[ \t]*:?$', line):
            in_section = True
            continue
        if re.match(r'^#{1,6}\s', line):
            in_section = False
        if in_section or re.match(r'^(?:#{1,6}[ \t]*)?(Issues|Refs):?\s', line):
            nums.update(re.findall(r'#([0-9]+)', line))
    for name in (str(w.get('workspace') or '').split('::')[-1], str(w.get('branch') or '')):
        b = re.search(r'(?:^|/)(?:[bw]|issue-)([0-9]+)$', name.rstrip('/'))
        if b:
            nums.add(b.group(1))
dead_handles -= live_handles
dead_term = re.compile(r'^(exited|closed|stopped|terminated|dead)$')
dead_live = re.compile(r'^(exited|sleep|settled|closed|dead|stopped)$')
for term in load(6, 'terminals', strict=False):
    if term.get('connected') is False:
        continue
    if dead_term.match(str(term.get('status') or '').lower()):
        continue
    if dead_live.match(str(term.get('liveness') or '').lower()):
        continue
    proj = (term.get('projection') or {}).get('liveness') or {}
    if isinstance(proj, dict) and dead_live.match(str(proj.get('verdict') or '').lower()):
        continue
    th = term.get('handle') or term.get('id') or ''
    if th and th in dead_handles:
        continue
    ttitle = term.get('title') or term.get('paneTitle') or term.get('name') or term.get('displayName') or ''
    tm = re.search(r'#([0-9]+)\|', str(ttitle))
    if tm:
        nums.add(tm.group(1))
print(','.join(sorted(nums, key=int)))
PY
}

# Intersect candidate brief's Allowed files directly against every live writer worker's task spec Allowed files
# in the same repo so file overlaps fail closed (exit 2) before GitHub labels even propagate (#3185).
check_live_worker_file_overlap() { # <spec_file> <num> <repo> <run> -> prints overlap lines and returns 1 on hit
  local spec_file=$1 num=$2 repo=$3 run=$4 tasks workers fleet_workers cfg
  [ -n "$run" ] || return 0
  tasks=$("$orca" orchestration task-list --run "$run" --full --json 2>/dev/null) || return 0
  workers=$("$orca" orchestration worker-list --run "$run" --include-remote --json 2>/dev/null) || return 0
  fleet_workers=$("$orca" orchestration worker-list --include-remote --terminal-state active --json --limit 100 2>/dev/null) || fleet_workers='{"ok":true,"result":{"workers":[]}}'
  cfg=$(resolve_placement_config)
  WORKER_LIVENESS_PY=$worker_liveness_py "$python3" - "$here/usage-gate.py" "$spec_file" "$num" "$repo" "$cfg" \
    3<<<"$tasks" 4<<<"$workers" 5<<<"$fleet_workers" <<'PY'
import fnmatch, importlib.util, json, os, re, sys
exec(os.environ['WORKER_LIVENESS_PY'])
gate, spec_file, cand_num, cand_repo, cfg_path = sys.argv[1:6]
spec_mod = importlib.util.spec_from_file_location("usage_gate_ov", gate)
mod = importlib.util.module_from_spec(spec_mod)
spec_mod.loader.exec_module(mod)
WRITER_ROLES = {"release-manager", "role:dev", "role:ops", "dev", "ops", "devops", "builder"}
def is_writer(r):
    if not r:
        return True
    if r in WRITER_ROLES or r.startswith("release-manager-"):
        return True
    try:
        return bool(mod.is_builder_role(r))
    except Exception:
        return False

def load(fd, key):
    try:
        with os.fdopen(fd) as f:
            d = json.load(f)
        if not isinstance(d, dict) or d.get('ok') is False:
            return []
        v = (d.get('result') if isinstance(d.get('result'), dict) else d).get(key)
        return v if isinstance(v, list) else []
    except Exception:
        return []

def strip_token(tok):
    while True:
        prev = tok
        tok = re.sub(r'[.;:]+$', '', tok)
        while tok.startswith('(') and tok.endswith(')'):
            depth, wraps = 0, True
            for i, ch in enumerate(tok):
                if ch == '(':
                    depth += 1
                elif ch == ')':
                    depth -= 1
                    if depth == 0 and i < len(tok) - 1:
                        wraps = False
                        break
            if wraps and depth == 0:
                tok = tok[1:-1]
            else:
                break
        while tok.endswith(')'):
            opens = 0
            for ch in tok[:-1]:
                if ch == '(':
                    opens += 1
                elif ch == ')' and opens > 0:
                    opens -= 1
            if opens == 0:
                tok = tok[:-1]
            else:
                break
        while tok.startswith('('):
            opens = 0
            for ch in tok:
                if ch == '(':
                    opens += 1
                elif ch == ')':
                    opens -= 1
                    if opens == 0:
                        break
            if opens > 0:
                tok = tok[1:]
            else:
                break
        if tok == prev:
            return tok

def allowed_files(text):
    lines = []
    sec = False
    for raw in (text or '').splitlines():
        line = raw.rstrip('\r')
        if re.match(r'^## Allowed files', line):
            sec = True
            continue
        m = re.match(r'^(?:\*\*Allowed files:\*\*|Allowed files:)(.*)', line)
        if m:
            sec = True
            lines.append(m.group(1))
            continue
        if re.match(r'^#+ |^\*\*[^*]+:\*\*', line):
            sec = False
        if sec:
            lines.append(line)
    out, seen = [], set()
    for l in lines:
        l = re.sub(r'locales/\{[^}]*\}/translation\.json', 'locales/*/translation.json', l)
        for tok in re.split(r'\s+', re.sub(r'[`",\']', ' ', l)):
            tok = strip_token(tok)
            if tok.startswith('./'):
                tok = tok[2:]
            if not tok or '<issue>' in tok:
                continue
            if '/' in tok or re.search(r'\.[A-Za-z0-9]+$', tok):
                if tok not in seen:
                    seen.add(tok)
                    out.append(tok)
    return out

shared = ['locales/*/translation.json', '*/locales/*/translation.json', 'changelog.d/', '*/changelog.d/']
if cfg_path and os.path.isfile(cfg_path):
    try:
        shared.extend(p for p in (json.load(open(cfg_path)).get('overlap_shared_paths') or []) if isinstance(p, str))
    except Exception:
        pass

def is_shared(path):
    return any(fnmatch.fnmatchcase(path, g) for g in shared)

def covers(a, b):
    if a == b:
        return True
    if a.endswith('/') and b.startswith(a):
        return True
    if b.endswith('/') and a.startswith(b):
        return True
    return False

REF = re.compile(r'([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#([0-9]+)')
def spec_repo(text):
    for line in (text or '').splitlines():
        if re.match(r'^(Refs|Closes|Fixes|Resolves|Issues):?\s', line):
            for r, _ in REF.findall(line):
                if r:
                    return r
    return ''

mine = allowed_files(open(spec_file, encoding='utf-8').read())
if not mine:
    sys.exit(0)
tasks = load(3, 'tasks')
by_id = {t.get('id'): t for t in tasks}
seen = set()
workers = []
for w in load(4, 'workers') + load(5, 'workers'):
    did = w.get('dispatchId')
    if did and did in seen:
        continue
    if did:
        seen.add(did)
    workers.append(w)
dead = re.compile(r'^(completed|succeeded|failed|stopped|cancelled|abandoned|released|rejected)$')
hits = []
for w in workers:
    if dead.match(str(w.get('dispatchStatus') or w.get('workerState') or w.get('state') or '').lower()):
        continue
    if not worker_is_live(w):
        continue
    if re.match(r'^(released|release_unknown)$', str(w.get('terminalState') or 'active')):
        continue
    t = by_id.get(w.get('taskId')) or {}
    ttitle = t.get('title') or t.get('task_title') or t.get('display_name') or w.get('title') or ''
    tm = re.match(r'^#([0-9]+)\|([A-Za-z0-9_:-]+)', ttitle)
    tnum = tm.group(1) if tm else ''
    trole = tm.group(2) if tm else ''
    if not is_writer(trole):
        continue
    if tnum and tnum == cand_num:
        continue
    tspec = t.get('spec') or ''
    trepo = w.get('repo') or w.get('repoSlug') or t.get('repo') or spec_repo(tspec)
    if cand_repo and trepo and cand_repo.lower() != trepo.lower():
        continue
    theirs = allowed_files(tspec)
    if not theirs:
        continue
    for a in mine:
        if is_shared(a):
            continue
        for b in theirs:
            if is_shared(b):
                continue
            if covers(a, b):
                who = '#%s|%s' % (tnum, trole) if tnum else (ttitle or 'live-worker')
                did = w.get('dispatchId') or w.get('taskId') or '?'
                hits.append('overlap: %s is also in the Allowed files of live worker %s (%s)' % (a, did, who))
                break
if hits:
    for line in hits:
        print(line)
    sys.exit(10)
PY
}

refuse_overlapping_issue() { # <spec_file> <title> <allow_reason> [<run> <repo_sel> <worktree>]
  local spec_file=$1 title=$2 allow=$3 run=${4:-} start_repo=${5:-} start_wt=${6:-} role ref repo num btype out ov_rc=0 live live_args=()
  role=$(role_from_title "$title")
  [ -n "$role" ] || return 0
  is_writer_role "$role" || return 0
  btype=$(sed -n 's/^Type:[[:space:]]*//p' "$spec_file" | head -1)
  case "$btype" in rework|verify) return 0 ;; esac
  ref=$(started_issue_ref "$spec_file" "$title")
  [ -n "$ref" ] || return 0
  num=${ref##*#}
  repo=${ref%%#*}
  [ -n "$repo" ] || repo=$(start_repo_slug "$start_repo" "$start_wt")
  # 1. Direct live-worker Allowed files check (in-memory across live builder/ops workers in the same repo).
  out=$(check_live_worker_file_overlap "$spec_file" "$num" "$repo" "$run" 2>&1) || ov_rc=$?
  if [ "$ov_rc" -eq 10 ]; then
    if [ -n "$allow" ]; then
      printf '%s\n' "$out" >&2
      echo "worker-startup: warning: --allow-overlap: $ref starts despite the overlap ($allow)" >&2
    else
      printf '%s\n' "$out" >&2
      echo "worker-startup: refused: $ref overlaps other work in flight; bundle it into one issue, or pass --allow-overlap REASON" >&2
      exit 2
    fi
  elif [ "$ov_rc" -ne 0 ]; then
    echo "worker-startup: warning: live-worker file-overlap helper exited $ov_rc; falling back to GitHub overlap check" >&2
    [ -z "$out" ] || printf '%s\n' "$out" >&2
  fi
  # 2. GitHub live status:進行中 issues + open PRs changed files check.
  local overlap_cli=${ISSUE_OVERLAP_CLI:-$here/check-issue-overlap.sh}
  [ -f "$overlap_cli" ] || return 0
  command -v gh >/dev/null 2>&1 || return 0
  if [ -n "$run" ] && live=$(live_issue_numbers "$run"); then live_args=(--live-issues "$live"); fi
  local overlap_rc=0
  out=$(bash "$overlap_cli" ${repo:+--repo "$repo"} ${live_args[@]+"${live_args[@]}"} --spec "$spec_file" "$num" 2>&1) || overlap_rc=$?
  if [ "$overlap_rc" -eq 0 ]; then
    return 0
  fi
  if [ -n "$allow" ]; then
    printf '%s\n' "$out" >&2
    if [ "$overlap_rc" -eq 1 ]; then
      echo "worker-startup: warning: --allow-overlap: $ref starts despite the overlap ($allow)" >&2
    else
      echo "worker-startup: warning: --allow-overlap: $ref starts despite overlap check error exit $overlap_rc ($allow)" >&2
    fi
    return 0
  fi
  printf '%s\n' "$out" >&2
  if [ "$overlap_rc" -eq 1 ]; then
    echo "worker-startup: refused: $ref overlaps other work in flight; bundle it into one issue, or pass --allow-overlap REASON" >&2
  else
    echo "worker-startup: refused: overlap check for $ref could not run (exit $overlap_rc); fix the check, or pass --allow-overlap REASON" >&2
  fi
  exit 2
}

# Single-writer per (repo, issue) across all implementation roles (builder + ops: fullstack-dev, release-manager,
# role:dev, role:ops) and per non-writer role (#1839, #3185). Also scans live Orca terminals (`#N|...`) and checks
# whether the issue already carries status:進行中 with a live fleet dispatch atomically before worktree creation.
# A fullstack-dev start is also refused while an architect-pm worker is live on the same issue or one it bundles (#3417).
# Fails closed (exit 2) on any hit or unreadable task/worker list. --allow-overlap REASON overrides on a hand start.
# A muggle is never refused here (#2878): the Audit runs two on one issue and a Walk one per platform, each in its own folder.
refuse_live_duplicate() { # <spec_file> <title> <run> <allow_reason> [<repo_sel> <worktree> <environment>]
  local spec_file=$1 title=$2 run=$3 allow=$4 start_repo=${5:-} start_wt=${6:-} env_name=${7:-}
  local role kind tasks='' workers='' fleet_workers='' terminals='' remote_terminals='' hit=''
  local ref='' cand_repo=''
  role=$(role_from_title "$title")
  [ -n "$role" ] || return 0
  [ "$role" != muggle ] || return 0
  if is_writer_role "$role"; then
    kind=writer
  else
    kind=$role
  fi
  ref=$(started_issue_ref "$spec_file" "$title")
  cand_repo=${ref%%#*}
  [ -n "$cand_repo" ] || cand_repo=$(start_repo_slug "$start_repo" "$start_wt")
  # Query non-released terminal states plus a bounded unfiltered pass for null terminalState remote rows while skipping closed released history (#3185, #3210).
  if ! fleet_workers=$(fleet_worker_pages); then
    if [ -n "$allow" ] && [ "${FLEET_WATCH:-}" != 1 ]; then
      echo "worker-startup: --allow-overlap: cannot read the fleet worker list, checking active run and terminals only ($allow)" >&2
      fleet_workers='{"ok":true,"result":{"workers":[]}}'
    else
      echo "worker-startup: refused: cannot read the live task list or fleet worker list of $run; pass --allow-overlap REASON on a hand start" >&2
      exit 2
    fi
  fi
  terminals=$("$orca" terminal list --json 2>/dev/null) || terminals='{"ok":true,"result":{"terminals":[]}}'
  if [ -n "$env_name" ] && is_other_host "$env_name"; then
    remote_terminals=$("$orca" terminal list --environment "$env_name" --json 2>/dev/null) || remote_terminals='{"ok":true,"result":{"terminals":[]}}'
  else
    remote_terminals='{"ok":true,"result":{"terminals":[]}}'
  fi
  if ! tasks=$("$orca" orchestration task-list --run "$run" --full --json) \
    || ! workers=$("$orca" orchestration worker-list --run "$run" --include-remote --json) \
    || ! hit=$(WORKER_LIVENESS_PY=$worker_liveness_py "$python3" - "$here/usage-gate.py" "$spec_file" "$title" "$kind" "$role" "$cand_repo" <<'PY' 3<<<"$tasks" 4<<<"$workers" 5<<<"$fleet_workers" 6<<<"$terminals" 7<<<"$remote_terminals"
import importlib.util, json, os, re, subprocess, sys
exec(os.environ['WORKER_LIVENESS_PY'])
gate, spec_file, title, kind, role, cand_repo_arg = sys.argv[1:7]
spec = importlib.util.spec_from_file_location("usage_gate_dup", gate)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
REF = re.compile(r'([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#([0-9]+)')
WRITER_ROLES = {"release-manager", "role:dev", "role:ops", "dev", "ops", "devops", "builder"}
def klass(r):
    if r in WRITER_ROLES or r.startswith("release-manager-"):
        return "writer"
    try:
        return "writer" if mod.is_builder_role(r) else r
    except Exception:
        return r
ISSUES_LINE = re.compile(r'^(?:#{1,6}[ \t]*)?Issues(?::|(?=[ \t]+#))(.*)$')
ISSUES_HEADING = re.compile(r'^#{1,6}[ \t]*Issues[ \t]*:?[ \t]*$')
def bundle_text(text):
    """The text on a brief's Issues: lines and under its ## Issues heading, as fleet-watch issue_bundle_numbers reads it (#2104)."""
    listed, in_section = [], False
    for line in (text or '').splitlines():
        line = line.strip()
        if ISSUES_HEADING.match(line):
            in_section = True
            continue
        if re.match(r'^#{1,6}\s', line):
            in_section = False
        match = ISSUES_LINE.match(line)
        if match:
            listed.append(match.group(1))
        elif in_section:
            listed.append(line)
    return listed
def parse(t, text):
    """(title issue, its repo, set of (repo, n)) from a title and brief text.

    A titled brief covers its title issue and its bundle only. Refs lines give it the repo fallback, not an issue (#2104)."""
    m = re.match(r'^#([0-9]+)\|', t or '')
    lines = [l for l in (text or '').splitlines() if re.match(r'^(Issues|Refs):?\s', l)]
    pairs = [(r or '', n) for l in lines for r, n in REF.findall(l)]
    first = next((r for r, _ in pairs if r), '')
    refs = {(r or first, n) for r, n in pairs}
    if not m:
        return None, '', refs
    n = m.group(1)
    repo = next((r for r, x in pairs if x == n and r), first)
    bundle = {(r or first, x) for item in bundle_text(text) for r, x in REF.findall(item)}
    return n, repo, bundle | {(repo, n)}
def covers(refs, repo, n):
    return any(x == n and (not r or not repo or r.lower() == repo.lower()) for r, x in refs)
def load(fd, key, strict=True):
    """The list under result.<key>; anything else (bad JSON, ok false, no list) exits 3 when strict."""
    try:
        with os.fdopen(fd) as f:
            d = json.load(f)
        if not isinstance(d, dict) or d.get('ok') is False:
            raise ValueError
        v = (d.get('result') if isinstance(d.get('result'), dict) else d).get(key)
        if not isinstance(v, list):
            raise ValueError
        return v
    except Exception:
        if strict:
            print('worker-startup: the %s list is not readable JSON' % key, file=sys.stderr)
            sys.exit(3)
        return []
def dir_repo_slug(path):
    if not path or not os.path.isdir(path):
        return ''
    try:
        url = subprocess.check_output(
            ['git', '-C', path, 'config', '--get', 'remote.origin.url'],
            stderr=subprocess.DEVNULL, text=True
        ).strip()
    except Exception:
        return ''
    m = re.match(r'^(?:git@[^:/]+:|[A-Za-z+]+://[^/]+/)([^/]+/[^/]+?)(?:\.git)?$', url)
    return m.group(1) if m else ''

def ws_repo_hint(ws):
    raw = str(ws or '').strip()
    if not raw:
        return '', ''
    full = ''
    if '::' in raw:
        prefix, path = raw.split('::', 1)
        if '/' in prefix and not prefix.startswith('/'):
            full = prefix
    else:
        path = raw
    m = re.search(r'(?:^|/)workspaces/([^/]+)/[^/]+/?$', path.rstrip('/'))
    return full, (m.group(1) if m else '')

def same_repo_compat(cand_repo, other_repo, other_ws, allow_unknown=True):
    if not cand_repo:
        return True
    ws_full, ws_name = ws_repo_hint(other_ws)
    eff_repo = other_repo or ws_full
    if eff_repo:
        return cand_repo.lower() == eff_repo.lower()
    if ws_name:
        cand_name = cand_repo.rsplit('/', 1)[-1]
        return cand_name.lower() == ws_name.lower()
    return allow_unknown

def worker_term_handle(w):
    res = w.get('resource') if isinstance(w.get('resource'), dict) else {}
    proj = w.get('projection') if isinstance(w.get('projection'), dict) else {}
    proj_term = proj.get('terminal') if isinstance(proj.get('terminal'), dict) else {}
    for cand in (
        w.get('agentTerminalHandle'),
        res.get('terminalHandle'),
        w.get('terminalHandle'),
        proj_term.get('handle'),
        proj_term.get('id'),
        w.get('terminal'),
    ):
        if isinstance(cand, dict):
            h = cand.get('handle') or cand.get('id') or ''
            if h:
                return str(h)
        elif isinstance(cand, str) and cand.strip():
            return cand.strip()
    return ''

tasks = load(3, 'tasks', strict=True)
run_workers = load(4, 'workers', strict=True)
fleet_workers = load(5, 'workers', strict=True)
local_terminals = load(6, 'terminals', strict=False)
remote_terminals = load(7, 'terminals', strict=False)
by_id = {t.get('id'): t for t in tasks}
num, spec_repo, mine = parse(title, open(spec_file, encoding='utf-8').read())
repo = spec_repo or cand_repo_arg
if repo and not spec_repo:
    mine = {(r or repo, n) for r, n in mine}
seen_dispatches = set()
workers = []
for is_cross, lst in ((False, run_workers), (True, fleet_workers)):
    for w in lst:
        did = w.get('dispatchId')
        if did and did in seen_dispatches:
            continue
        if did:
            seen_dispatches.add(did)
        workers.append((w, is_cross))
dead_state = re.compile(r'^(completed|succeeded|failed|stopped|cancelled|abandoned|released|rejected)$')
live_term_handles, dead_term_handles = set(), set()
for w, _ in workers:
    is_dead = (
        bool(dead_state.match(str(w.get('dispatchStatus') or w.get('workerState') or w.get('state') or '').lower()))
        or not worker_is_live(w)
        or bool(re.match(r'^(released|release_unknown)$', str(w.get('terminalState') or 'active')))
    )
    th = worker_term_handle(w)
    if th:
        (dead_term_handles if is_dead else live_term_handles).add(th)
dead_term_handles -= live_term_handles

for w, is_cross in workers:
    if dead_state.match(str(w.get('dispatchStatus') or w.get('workerState') or w.get('state') or '').lower()):
        continue
    if not worker_is_live(w):
        continue
    if re.match(r'^(released|release_unknown)$', str(w.get('terminalState') or 'active')):
        continue
    t = by_id.get(w.get('taskId')) or {}
    ttitle = t.get('title') or t.get('task_title') or t.get('display_name') or w.get('title') or ''
    tm = re.match(r'^#[0-9]+\|([A-Za-z0-9_:-]+)', ttitle)
    ws_str = str(w.get('workspace') or '')
    ws_path = ws_str.split('::')[-1]
    w_repo = w.get('repo') or w.get('repoSlug') or w.get('repository') or t.get('repo') or dir_repo_slug(ws_path)
    if not tm:
        # A hand start or cross-run worker with no "#N|role" title counts as a writer only when its role is not a
        # known non-writer role and its repo is compatible (cross-run untitled workers require a repo match so
        # unrelated projects never block this one, #3185).
        if kind != 'writer' or not num:
            continue
        w_role = str(w.get('role') or t.get('role') or '').strip()
        if w_role and klass(w_role) != 'writer':
            continue
        base_wt = os.path.basename(ws_path.rstrip('/'))
        if re.match(r'^(verify|vd|v)-?[0-9]+', base_wt, re.I):
            continue
        if not same_repo_compat(repo, w_repo, ws_str, allow_unknown=not is_cross):
            continue
        _, _, theirs = parse('', t.get('spec') or '')
        if w_repo:
            theirs = {(r or w_repo, x) for r, x in theirs}
        for name in (ws_path, str(w.get('branch') or '')):
            bm = re.search(r'(?:^|/)(?:[bw]|issue-)([0-9]+)$', name.rstrip('/'))
            if bm:
                theirs = theirs | {(w_repo, bm.group(1))}
        if covers(theirs, repo, num):
            print('%s\tbuilder\t%s\tuntitled\t' % ((repo or '') + '#' + num, w.get('dispatchId') or w.get('taskId') or '?'))
            sys.exit(0)
        continue
    trole = tm.group(1)
    plans_mine = trole == 'architect-pm' and role.startswith('fullstack-dev')
    if klass(trole) != kind and not plans_mine:
        continue
    tnum, trepo, theirs = parse(ttitle, t.get('spec') or '')
    if not trepo and w_repo:
        trepo = w_repo
        theirs = {(r or trepo, x) for r, x in theirs}
    if not same_repo_compat(repo, trepo, ws_str, allow_unknown=True):
        continue
    if plans_mine:
        # #3417: a builder that starts while architect-pm still plans the issue builds a design the Fix round replaces.
        # A "#0|architect-pm" backlog sweep holds no single issue.
        if tnum != '0' and covers(mine, trepo, tnum):
            print('%s\tarchitect-pm\t%s\tpm\t' % ((repo or trepo or '') + '#' + tnum, w.get('dispatchId') or w.get('taskId') or '?'))
            sys.exit(0)
        continue
    if (num and covers(theirs, repo, num)) or (tnum and covers(mine, trepo, tnum)):
        label = (repo or trepo or '') + '#' + (num or tnum)
        print('%s\t%s\t%s\tworker\t' % (label, trole, w.get('dispatchId') or w.get('taskId') or '?'))
        sys.exit(0)

# Live terminal title scan (#<issue>|<role>) to prevent duplicates even before worker-list reflects a concurrent start (#3185).
# Skip disconnected, exited/settled, or finished-worker terminals and terminals belonging to a different repo.
dead_term = re.compile(r'^(exited|closed|stopped|terminated|dead)$')
dead_live = re.compile(r'^(exited|sleep|settled|closed|dead|stopped)$')
for term in local_terminals + remote_terminals:
    if term.get('connected') is False:
        continue
    if dead_term.match(str(term.get('status') or '').lower()):
        continue
    if dead_live.match(str(term.get('liveness') or '').lower()):
        continue
    proj = (term.get('projection') or {}).get('liveness') or {}
    if isinstance(proj, dict) and dead_live.match(str(proj.get('verdict') or '').lower()):
        continue
    handle = term.get('handle') or term.get('id') or ''
    if handle and handle in dead_term_handles:
        continue
    ttitle = str(term.get('title') or term.get('paneTitle') or term.get('name') or term.get('displayName') or '').strip()
    tm = re.search(r'#([0-9]+)\|([A-Za-z0-9_:-]+)', ttitle)
    if not tm:
        continue
    tnum, trole = tm.group(1), tm.group(2)
    if klass(trole) != kind:
        continue
    t_wt = term.get('worktreePath') or ''
    term_repo = term.get('repo') or term.get('repoSlug') or term.get('repository') or dir_repo_slug(t_wt)
    if not same_repo_compat(repo, term_repo, t_wt, allow_unknown=False):
        continue
    if (num and tnum == num) or covers(mine, term_repo, tnum):
        label = (repo or term_repo or '') + '#' + tnum
        print('%s\t%s\t%s\tterminal\t%s' % (label, trole, handle or '?', ttitle))
        sys.exit(0)
PY
  ); then
    [ -z "${workers:-$tasks}" ] || printf '%s\n' "${workers:-$tasks}" | head -5 >&2 # orca prints its error as JSON on stdout
    if [ -n "$allow" ] && [ "${FLEET_WATCH:-}" != 1 ]; then
      echo "worker-startup: --allow-overlap: cannot read the live task list, starting anyway ($allow)" >&2
      return 0
    fi
    echo "worker-startup: refused: cannot read the live task list of $run; pass --allow-overlap REASON on a hand start" >&2
    exit 2
  fi
  [ -n "$hit" ] || return 0
  local hit_ref live_role dispatch hit_kind term_title
  IFS=$'\t' read -r hit_ref live_role dispatch hit_kind term_title <<<"$hit"
  if [ "$hit_kind" = untitled ] && [ "$kind" = writer ] && [ -n "$ref" ]; then
    if read_issue_labels "$ref" "$start_repo" "$start_wt" && grep -qx 'status:進行中' <<<"$labels_text"; then
      hit_kind=claimed
    fi
  fi
  if [ -n "$allow" ]; then
    case "$hit_kind" in
      terminal) echo "worker-startup: --allow-overlap: $hit_ref already has live terminal $dispatch ($term_title), starting anyway ($allow)" >&2 ;;
      pm) echo "worker-startup: --allow-overlap: architect-pm is still live for #${hit_ref##*#} ($dispatch), starting anyway ($allow)" >&2 ;;
      claimed) echo "worker-startup: --allow-overlap: $hit_ref carries status:進行中 and already has live $live_role dispatch $dispatch, starting anyway ($allow)" >&2 ;;
      *) echo "worker-startup: --allow-overlap: $hit_ref already has live $live_role worker $dispatch, starting anyway ($allow)" >&2 ;;
    esac
    return 0
  fi
  case "$hit_kind" in
    terminal) echo "worker-startup: refused: $hit_ref already has live terminal $dispatch ($term_title)" >&2 ;;
    pm) echo "worker-startup: refused: architect-pm is still live for #${hit_ref##*#}; wait for its Fix round before starting rework (live dispatch $dispatch in $hit_ref; --allow-overlap REASON starts anyway)" >&2 ;;
    claimed) echo "worker-startup: refused: $hit_ref carries status:進行中 and already has live $live_role dispatch $dispatch" >&2 ;;
    *) echo "worker-startup: refused: $hit_ref already has live $live_role worker $dispatch" >&2 ;;
  esac
  exit 2
}

# After two failed Reviews and a close the issue goes to needs-triage, never back to a builder (#1839, owner Q5 A).
# A builder start is refused (exit 2) when the issue's most recent closed, unmerged PR (one whose body Closes, Fixes,
# or Resolves it) has two or more comments that open with "Review: FAIL" or "Verdict: FAIL" (pr-review.sh counts the same),
# unless ready-for-agent was added to the issue after that close. A missing tool or a failed lookup lets the start go on.
refuse_after_two_fails() { # <spec_file> <title>
  local spec_file=$1 title=$2 role kind ref repo num raw last pr closed comments_raw fails relabeled api_repo
  role=$(role_from_title "$title")
  [ -n "$role" ] || return 0
  kind=$(role_class "$role") || return 0
  [ "$kind" = builder ] || return 0
  ref=$(started_issue_ref "$spec_file" "$title")
  [ -n "$ref" ] || return 0
  num=${ref##*#}
  repo=${ref%%#*}
  [ -n "$repo" ] || repo=$(cwd_repo_slug)
  [ -n "$repo" ] || return 0
  if ! raw=$(gh_rest search-issues --query "is:pr is:closed is:unmerged repo:$repo $num in:body" --limit 30 2>/dev/null) \
    || ! last=$(jq -r --arg num "$num" '[.[] | select(((.pull_request.merged_at // .merged_at // .mergedAt // "") == "") and ((.closed_at // .closedAt // "") != "") and ((.body // "") | test("(?i)\\b(close[sd]?|fix(e[sd])?|resolve[sd]?):?\\s+([A-Za-z0-9_./-]+)?#" + $num + "\\b")))] | sort_by(.closed_at // .closedAt) | last | if . then "\(.number) \(.closed_at // .closedAt)" else empty end' <<<"$raw" 2>/dev/null); then
    echo "worker-startup: two-FAIL check skipped: gh failed" >&2
    return 0
  fi
  [ -n "$last" ] || return 0
  pr=${last%% *}
  closed=${last#* }
  if ! comments_raw=$(gh_rest list-comments --repo "$repo" --number "$pr" 2>/dev/null) \
    || ! fails=$(jq -r '[.[] | (.body // "" | split("\n")[0]) | select(test("^(Review|Verdict): FAIL(\\s|$)"))] | length' <<<"$comments_raw" 2>/dev/null); then
    echo "worker-startup: two-FAIL check skipped: gh failed" >&2
    return 0
  fi
  [ "${fails:-0}" -ge 2 ] 2>/dev/null || return 0
  command -v gh >/dev/null 2>&1 || return 0
  api_repo=${repo:-"{owner}/{repo}"} # gh fills these from the current checkout
  relabeled=$(gh api "repos/$api_repo/issues/$num/events" --paginate \
    --jq ".[] | select(.event == \"labeled\" and .label.name == \"ready-for-agent\" and .created_at > \"$closed\") | .created_at" 2>/dev/null) || {
    echo "worker-startup: two-FAIL check skipped: gh failed" >&2
    return 0
  }
  [ -z "$relabeled" ] || return 0
  echo "worker-startup: refused: last PR #$pr closed after two FAILs; relabel needs-triage" >&2
  exit 2
}

# The labels of the started issue, read once per start and shared by refuse_large_issue, builder_is_complex and claim_issue
# (#2434). Sets labels_ref (repo resolved from the start's --repo or worktree when the ref names none) and labels_text.
# Returns 1 when the REST lookup fails; the failure is kept too. Call it in this shell, never inside $(...).
labels_num='' labels_ref='' labels_text='' labels_rc=0
read_issue_labels() { # <ref> [<repo_sel> <worktree>]
  local num=${1##*#} repo=${1%%#*} query_repo issue_json
  [ "$num" != "$labels_num" ] || return "$labels_rc"
  if [ -z "$repo" ] && { [ -n "${2:-}" ] || [ -n "${3:-}" ]; }; then
    repo=$(start_repo_slug "${2:-}" "${3:-}")
  fi
  labels_num=$num labels_ref="$repo#$num" labels_text='' labels_rc=0
  query_repo=$repo
  [ -n "$query_repo" ] || query_repo=$(cwd_repo_slug)
  if ! issue_json=$(gh_rest get-issue --repo "$query_repo" --number "$num" 2>/dev/null) \
    || ! labels_text=$(jq -r '(.labels // [])[] | .name // empty' <<<"$issue_json" 2>/dev/null); then
    labels_rc=1
  fi
  return "$labels_rc"
}

# A builder never starts on a size:L issue (#2434): it is sliced first. A slice named "#<n> L<k>" (title or first heading),
# a rework or verify brief, and a fleet-watch rework or head-checks fix brief are not checked. Labels that cannot be read
# refuse the start too. --allow-large REASON starts in both cases.
refuse_large_issue() { # <spec_file> <title> <allow_reason> [<repo_sel> <worktree>]
  local spec_file=$1 title=$2 allow=$3 role kind ref btype
  role=$(role_from_title "$title")
  [ -n "$role" ] && [ "$role" != qa-sdet ] || return 0
  kind=$(role_class "$role") || die "cannot classify role $role"
  [ "$kind" = builder ] || return 0
  btype=$(sed -n 's/^Type:[[:space:]]*//p' "$spec_file" | head -1)
  case "$btype" in rework|verify) return 0 ;; esac
  ! grep -qE '^Grill approved:[[:space:]]*fleet-watch (head-checks fix|rework) of' "$spec_file" || return 0
  ! { printf '%s\n' "$title"; grep -m1 '^# ' "$spec_file" || true; } | grep -qE '#[0-9]+ L[0-9]+' || return 0
  ref=$(started_issue_ref "$spec_file" "$title")
  [ -n "$ref" ] || return 0
  if ! read_issue_labels "$ref" "${4:-}" "${5:-}"; then
    [ -n "$allow" ] || die "refused: could not read the labels of $labels_ref; fix gh, or pass --allow-large REASON"
    echo "worker-startup: --allow-large: could not read the labels of $labels_ref ($allow)" >&2
    return 0
  fi
  grep -qx 'size:L' <<<"$labels_text" || return 0
  [ -n "$allow" ] || die "refused: $labels_ref is size:L; slice it (needs-triage for architect-pm, or tracking with child issues), or pass --allow-large REASON"
  echo "worker-startup: --allow-large: $labels_ref is size:L ($allow)" >&2
}

# A complex builder start (#1396): a fullstack-dev-strong title, or a started issue (started_issue_ref) labelled size:L or P0/bug.
# Unreadable labels count as not complex; refuse_large_issue has already refused or logged that start.
builder_is_complex() { # <role> <spec_file> <title>
  local ref
  [ "$1" != fullstack-dev-strong ] || return 0
  ref=$(started_issue_ref "$2" "$3")
  [ -n "$ref" ] || return 1
  read_issue_labels "$ref" "${claim_repo_sel:-$repo}" "$wt" || return 1
  # The same read tells a size:M start (#2499): on Claude it takes Opus, then Sonnet.
  if grep -qx 'size:M' <<<"$labels_text"; then medium_start=1; else medium_start=''; fi
  grep -qxE 'size:L|P0|bug' <<<"$labels_text"
}

# Ensure issue labels are loaded before build_brief_spec so builder_is_p0 injects the P0 ripple line even on
# rework, head-checks fix, and slice starts where refuse_large_issue returns early.
prime_builder_issue_labels() { # <spec_file> <title> [<repo_sel> <worktree>]
  local spec_file=$1 title=$2 role kind btype ref
  role=$(role_from_title "$title")
  [ -n "$role" ] && [ "$role" != qa-sdet ] || return 0
  kind=$(role_class "$role" 2>/dev/null) || return 0
  [ "$kind" = builder ] || return 0
  btype=$(sed -n 's/^Type:[[:space:]]*//p' "$spec_file" | head -1)
  [ "$btype" != verify ] || return 0
  ref=$(started_issue_ref "$spec_file" "$title")
  [ -n "$ref" ] || return 0
  read_issue_labels "$ref" "${3:-}" "${4:-}" || true
}

# An explicit start on the picked model takes the pick's cli_args after its model pair, unless its model id already
# ends in an effort (claude-sonnet-5-5-medium, -high-fast).
adopt_pick_effort() { # reads agent, model and want_extra; sets effort_args and effort_for
  case "${model%-fast}" in *-low|*-medium|*-high|*-xhigh|*-max) return 0 ;; esac
  effort_args=(${want_extra[@]+"${want_extra[@]}"}) effort_for="$agent/$model"
}

# Single-point builder provider pick, run once after placement with --host <placed host> (#2374).
# Reads and (when --agent was omitted) updates run_mode's agent, model and spec variables.
resolve_builder_provider() { # <placed_host> <agy_swapped>
  local placed_host=$1 agy_swapped=${2:-} role pick_role kind pick_py pick_out pick_err flags strong='' want_agent want_model
  local want_extra=() flag
  local effective_avoid_provider=$avoid_provider effective_bounded=$bounded pick_args=() pick_ec=0 medium='' medium_start=''
  role=$(role_from_title "$title")
  [ -n "$role" ] || return 0
  [ "$role" = qa-sdet ] && return 0 # a verifier start never edits the issue labels (#1271)
  kind=$(role_class "$role") || { unrecord_placed_claim; die "cannot classify role $role"; }
  [ "$kind" = builder ] || return 0
  if [ "$tier" = strong ] || builder_is_complex "$role" "$spec" "$title"; then
    strong=1
  elif [ "$tier" = medium ] || [ -n "$medium_start" ]; then
    medium=1
  fi
  if [ -n "$route_override" ]; then
    log_route_override "$role" "$agent" "$route_override"
    return 0
  fi
  # usage-gate.py's is_builder_role recognizes fullstack-dev*, not the legacy "builder" title alias.
  pick_role=$role
  [ "$pick_role" != builder ] || pick_role=fullstack-dev
  # On a host signed out of agy (or after an agy swap), exclude antigravity in the single pick call.
  if [ -z "$effective_avoid_provider" ] && { [ -n "$agy_swapped" ] || { [ -z "$agent" ] && [ -n "$placed_host" ] && ! agy_usable "$placed_host"; }; }; then
    effective_avoid_provider=antigravity
  fi
  # When auto-picking on a remote host and fleet pull config omits grok_hosts, require_grok_host fails closed
  # while usage-gate.py treats absent grok_hosts as unrestricted; exclude grok here so pick falls back cleanly.
  # Grok is offered to a bounded unit (first) and to broad fullstack-dev work (last, #2509).
  local grok_offered=$effective_bounded
  [ "$pick_role" != fullstack-dev ] || [ -n "$sensitive" ] || [ -n "$strong" ] || grok_offered=1
  if [ -z "$agent" ] && [ -n "$environment" ] && [ -n "$grok_offered" ] && ! fleet_pull_has_grok_hosts; then
    if [ -z "$effective_avoid_provider" ]; then
      effective_avoid_provider=grok
    else
      effective_bounded=
    fi
  fi
  pick_py=${USAGE_GATE_PICK:-${USAGE_GATE_CLI:-$here/usage-gate.py}}
  pick_err="$WORKER_BRIEF_DIR/pick-route.err" # per start: overlapping starts must not read each other's text (#2702)
  pick_args=(pick --role "$pick_role" --json)
  [ -z "$strong" ] || pick_args+=(--tier strong)
  [ -z "$medium" ] || pick_args+=(--tier medium)
  [ -z "$sensitive" ] || pick_args+=(--sensitive)
  [ -z "$effective_bounded" ] || pick_args+=(--bounded)
  [ -z "$no_ui" ] || pick_args+=(--no-ui)
  [ -z "$avoid_family" ] || pick_args+=(--avoid-family "$avoid_family")
  [ -z "$effective_avoid_provider" ] || pick_args+=(--avoid-provider "$effective_avoid_provider")
  [ -z "$placed_host" ] || pick_args+=(--host "$placed_host")
  [ "${FLEET_WATCH:-}" != 1 ] || pick_args+=(--auto)
  pick_out=$("$python3" "$pick_py" "${pick_args[@]}" 2>"$pick_err") || pick_ec=$?
  # #2534: the pick's provider, model and cli_args come as is. Orca names the model with --model, so the start passes
  # the selected model and every cli_args flag after its model pair (a Claude effort); nothing is stripped or renamed.
  want_agent=$(jq -r '.selected.provider // empty' <<<"$pick_out" 2>/dev/null) || want_agent=''
  want_model=$(jq -r '.selected.model // empty' <<<"$pick_out" 2>/dev/null) || want_model=''
  while IFS= read -r flag; do [ -z "$flag" ] || want_extra+=("$flag"); done < <(jq -r '.selected.cli_args[2:][]?' <<<"$pick_out" 2>/dev/null)
  flags=''
  [ -z "$want_agent" ] || flags="--agent $want_agent --model $want_model"
  [ "${#want_extra[@]}" -eq 0 ] || flags+=$(printf ' %s' "${want_extra[@]}")
  if [ -z "$agent" ]; then
    # Another provider was already excluded, so the pick could still end on Grok for a host with no grok_hosts key: queue.
    if [ "$want_agent" = grok ] && [ -n "$environment" ] && ! fleet_pull_has_grok_hosts; then
      want_agent='' pick_ec=3
    fi
    if [ -z "$want_agent" ] || [ -z "$want_model" ]; then
      echo "worker-startup: no builder provider available on ${placed_host:-local} (pick exit $pick_ec)" >&2
      [ ! -s "$pick_err" ] || cat "$pick_err" >&2
      unrecord_placed_claim
      exit 3
    fi
    agent=$want_agent
    model=$want_model
    effort_args=(${want_extra[@]+"${want_extra[@]}"}) effort_for="$agent/$model"
    spec=$(build_brief_spec "$orig_spec" "$run" "$title" "$agent" "$model") || fail_after_claim "$?"
    return 0
  fi
  # The swap before placement wrote claude/sonnet with no pick to ask (agy_host_rule). The pick now names the Claude model
  # for this unit's size, so the start takes it instead of being refused for the sonnet the swap wrote (#2499).
  if [ -n "$agy_swapped" ] && [ "$agent" = claude ] && [ "$want_agent" = claude ] && [ -n "$want_model" ]; then
    model=$want_model
    effort_args=(${want_extra[@]+"${want_extra[@]}"}) effort_for="$agent/$model"
    spec=$(build_brief_spec "$orig_spec" "$run" "$title" "$agent" "$model") || fail_after_claim "$?"
    return 0
  fi
  if [ -n "$strong" ]; then
    [ -n "$want_model" ] || return 0 # no Strong model is available, so the start keeps its tier
    if [ "$agent" = "$want_agent" ]; then
      case "$model" in *"$want_model"*) adopt_pick_effort; return 0 ;; esac
    fi
    echo "worker-startup: refused complex (size:L or P0) $role on $agent $model while the Strong pick is allowed: $flags; pass --route-override REASON to keep it" >&2
    [ ! -s "$pick_err" ] || cat "$pick_err" >&2
    unrecord_placed_claim
    exit 1
  fi
  [ -n "$want_agent" ] || return 0 # gate error or queue: the start goes through
  if [ -n "$medium" ] && [ "$agent" = claude ] && [ "$want_agent" = claude ] && [ -n "$want_model" ]; then
    case "$model" in *"$want_model"*) adopt_pick_effort; return 0 ;; esac
    echo "worker-startup: refused size:M $role on $agent $model while the pick is $flags; pass --route-override REASON to keep it" >&2
    [ ! -s "$pick_err" ] || cat "$pick_err" >&2
    unrecord_placed_claim
    exit 1
  fi
  if [ "$agent" = "$want_agent" ]; then
    [ -z "$want_model" ] || case "$model" in *"$want_model"*) adopt_pick_effort ;; esac
    return 0
  fi
  echo "worker-startup: refused $role on $agent while the pick is $want_agent: $flags; pass --sensitive for a sensitive unit or --route-override REASON to keep it" >&2
  [ ! -s "$pick_err" ] || cat "$pick_err" >&2
  unrecord_placed_claim
  exit 1
}

fleet_pull_has_grok_hosts() { # exit 0 when fleet pull config exists and defines a grok_hosts array
  local cfg
  cfg=$(resolve_fleet_pull_config)
  [ -f "$cfg" ] && jq -e '(.grok_hosts | type) == "array"' "$cfg" >/dev/null 2>&1
}

# A grok start runs only where the fleet config lists the Grok CLI under grok_hosts.
# Remote starts fail closed when grok_hosts is absent; local starts also fail closed when grok_hosts is an explicit array (#2374).
require_grok_host() { # <environment> [placed_host]
  local env=$1 target=${2:-$1} cfg want
  cfg=$(resolve_fleet_pull_config)
  if [ -z "$env" ]; then
    fleet_pull_has_grok_hosts || return 0
    target=${target:-$(this_host_name)}
  fi
  [ -n "$target" ] || return 0
  want=$(printf '%s' "$target" | tr '[:upper:]' '[:lower:]')
  [ -f "$cfg" ] && jq -e --arg h "$want" '(.grok_hosts // []) | map(ascii_downcase) | index($h)' "$cfg" >/dev/null 2>&1 \
    || { unrecord_placed_claim; die "refused: $target has no grok CLI (list it under grok_hosts in $cfg)"; }
}

# owner/repo of the repo a start works in: its worktree or its --repo selector (id:, path:, a path or owner/repo). Empty when unknown.
start_repo_slug() { # <repo_sel> <worktree>
  local sel=${1:-} wt=${2:-} src dir slug
  for src in sel wt; do
    dir=
    if [ "$src" = wt ]; then
      dir=$wt
    else
      case "$sel" in
        id:*) dir=$("$orca" repo list --json 2>/dev/null | jq -r --arg id "${sel#id:}" '.result.repos[]? | select(.id == $id) | .path // empty' 2>/dev/null | head -1) || dir= ;;
        path:*) dir=${sel#path:} ;;
        /*|.*|~*) dir=$sel ;;
        */*) printf '%s' "$sel"; return 0 ;;
        '') dir= ;;
        *) dir=$sel ;;
      esac
    fi
    [ -n "$dir" ] || continue
    dir=$(expand_tilde "$dir")
    # Only remote URLs (git@host:o/r, scheme://host/o/r) name a repo; a local path origin does not.
    slug=$(git -C "$dir" config --get remote.origin.url 2>/dev/null \
      | sed -nE 's#^(git@[^:/]+:|[A-Za-z+]+://[^/]+/)([^/]+/[^/]+)$#\2#p; ' | sed -E 's#\.git$##') || slug=
    [ -z "$slug" ] || { printf '%s' "$slug"; return 0; }
  done
}

# The repo issue a brief names: the first Refs, Closes, Fixes or Resolves line, as owner/repo#N or #N. Empty when none.
issue_ref_from_spec() { # <spec_file>
  grep -m1 -E '^(Refs|Closes|Fixes|Resolves):?[[:space:]]+([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#[0-9]+' "$1" \
    | sed -E 's/^(Refs|Closes|Fixes|Resolves):?[[:space:]]+//; s/^([^#]*#[0-9]+).*/\1/' || true
}

# The issue a start works on (#1811): the "#<n>|" title number, with the repo from a brief line that names it, else the
# repo of the first Refs line. A brief that quotes its parent issue first ("Refs <repo>#<parent>") still checks the child.
# A title with no number falls back to the first Refs, Closes, Fixes or Resolves line.
started_issue_ref() { # <spec_file> <title>
  local first num line repo
  first=$(issue_ref_from_spec "$1")
  case "$2" in "#"[0-9]*"|"*) num=${2#\#}; num=${num%%|*} ;; *) printf '%s\n' "$first"; return 0 ;; esac
  line=$(grep -oE "^(Refs|Closes|Fixes|Resolves):?[[:space:]]+([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#$num([^0-9]|\$)" "$1" | head -1 || true)
  if [ -n "$line" ]; then
    repo=$(sed -E 's/^[A-Za-z]+:?[[:space:]]+//; s/#.*//' <<<"$line")
  else
    repo=${first%%#*}
  fi
  printf '%s#%s\n' "$repo" "$num"
}

# Owner 2026-11-24 (#1692), updated #3334: every role (including qa-sdet and muggle) claims its issue before the worker
# starts, only when the issue is ready-for-agent or needs-triage. State writes go through script/issue_state.py so the issue
# always ends with one state label (status:進行中). A verifier start on an issue already in progress changes nothing.
# claimed_prev_state records the prior state so release_claim puts it back when the start fails.
claimed_ref=
claimed_prev_state=

issue_state_script() {
  if [ -f "$here/issue_state.py" ]; then
    printf '%s' "$here/issue_state.py"
  elif [ -n "${DOTFILES_DIR:-}" ] && [ -f "$DOTFILES_DIR/script/issue_state.py" ]; then
    printf '%s' "$DOTFILES_DIR/script/issue_state.py"
  else
    printf '%s' "$here/issue_state.py"
  fi
}

# A brief that says `Refs: #n` names no repo: the issue lives in the repo of the start (its --repo, or the worktree), not in the
# directory this script runs from (#1778). <repo_sel> and <worktree> are the start's own values.
claim_issue() { # <spec_file> <title> [<repo_sel> <worktree>]
  local spec_file=$1 title=$2 start_repo=${3:-} start_wt=${4:-} role btype ref repo num prev_state state_script err
  claimed_ref=
  claimed_prev_state=
  role=$(role_from_title "$title")
  [ -n "$role" ] || return 0
  btype=$(sed -n 's/^Type:[[:space:]]*//p' "$spec_file" | head -1)
  case "$btype" in rework|verify) return 0 ;; esac
  ref=$(started_issue_ref "$spec_file" "$title")
  [ -n "$ref" ] || return 0
  command -v gh >/dev/null 2>&1 || return 0
  if ! read_issue_labels "$ref" "$start_repo" "$start_wt"; then
    echo "worker-startup: could not read the labels of $labels_ref, not claimed" >&2
    return 0
  fi
  ref=$labels_ref
  num=${ref##*#}
  repo=${ref%%#*}
  [ -n "$repo" ] || repo=$(cwd_repo_slug)
  [ -n "$repo" ] || return 0
  # Claim only when the issue is ready-for-agent or needs-triage, and not already in progress or held.
  if grep -qxE 'status:進行中|blocked|owner|tracking|deferred|ready-for-human|needs-elon|needs-redesign' <<<"$labels_text"; then
    return 0
  fi
  if grep -qx 'ready-for-agent' <<<"$labels_text"; then
    prev_state=ready-for-agent
  elif grep -qx 'needs-triage' <<<"$labels_text"; then
    prev_state=needs-triage
  else
    return 0
  fi
  state_script=$(issue_state_script)
  if err=$(ISSUE_STATE_READER=rest "$python3" "$state_script" move --repo "$repo" --issue "$num" \
      --to "status:進行中" --actor worker --reason "worker-startup claim ($role)" --apply 2>&1 >/dev/null); then
    claimed_ref="$repo#$num"
    claimed_prev_state=$prev_state
  else
    echo "worker-startup: could not claim $repo#$num ($prev_state -> status:進行中)${err:+: $err}" >&2
  fi
  return 0
}

release_claim() { # a failed start: put back the state claim_issue changed
  local num repo prev_state state_script err
  [ -n "$claimed_ref" ] || return 0
  num=${claimed_ref##*#}
  repo=${claimed_ref%%#*}
  prev_state=${claimed_prev_state:-ready-for-agent}
  claimed_ref=
  claimed_prev_state=
  [ -n "$repo" ] || return 0
  state_script=$(issue_state_script)
  if ! err=$(ISSUE_STATE_READER=rest "$python3" "$state_script" move --repo "$repo" --issue "$num" \
      --to "$prev_state" --actor cron --reason "worker-startup failed start" --apply 2>&1 >/dev/null); then
    echo "worker-startup: could not restore $prev_state on $repo#$num after a failed start${err:+: $err}" >&2
  fi
  return 0
}

# A ready issue whose body says `Blocked by #N` with #N still open (or unreadable) is not startable, so it cannot hold other
# repos back (#1823). Uses fleet-watch's own blocker parser over stdin so large REST payloads never hit the argv limit (#3578).
# Any failure logs one warning line to stderr and returns the list unchanged.
drop_blocked_issues() { # <repo> <issues_json>
  local repo=$1 issues_json=$2 out errf err rc=0
  [ -n "$issues_json" ] && [ "$issues_json" != "[]" ] || { printf '%s' "$issues_json"; return 0; }
  errf=$(mktemp "${TMPDIR:-/tmp}/drop-blocked-err.XXXXXX" 2>/dev/null || true)
  if [ -n "$errf" ]; then
    out=$(printf '%s' "$issues_json" | "$python3" "$here/dotfiles-unblocked.py" "$here/fleet-watch.py" "$repo" 2>"$errf") || rc=$?
  else
    out=$(printf '%s' "$issues_json" | "$python3" "$here/dotfiles-unblocked.py" "$here/fleet-watch.py" "$repo" 2>/dev/null) || rc=$?
  fi
  if [ "$rc" -ne 0 ] || [ -z "$out" ]; then
    err=
    if [ -n "$errf" ]; then
      err=$(awk 'NF { line = $0 } END { print line }' "$errf" 2>/dev/null || true)
      rm -f "$errf"
    fi
    echo "worker-startup: drop_blocked_issues failed for $repo (exit $rc${err:+: $err}); continuing with unfiltered issues" >&2
    printf '%s' "$issues_json"
    return 0
  fi
  [ -z "$errf" ] || rm -f "$errf"
  printf '%s' "$out"
}

# fleet-watch never starts an issue with no acceptance criteria in its body or a comment, so it cannot hold other repos back
# (#2047). Uses fleet-watch's own parser, reads stdin (comments can exceed the argument limit) and drops the comments from
# the output. Fetches comments over REST only when the body lacks acceptance and the REST comments count is non-zero.
# Any failure returns the list unchanged.
drop_unaccepted_issues() { # <repo> <issues_json>
  local repo=$1 issues_json=$2 out
  [ -n "$issues_json" ] && [ "$issues_json" != "[]" ] || { printf '%s' "$issues_json"; return 0; }
  out=$(printf '%s' "$issues_json" | "$python3" -c '
import importlib.util, json, os, subprocess, sys
spec = importlib.util.spec_from_file_location("fleet_watch_acceptance", sys.argv[1])
fw = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = fw
spec.loader.exec_module(fw)
repo = sys.argv[2]
gh_rest_cli = sys.argv[3]

def run_rest(args):
    cmd = [gh_rest_cli] + args if os.access(gh_rest_cli, os.X_OK) else ["bash", gh_rest_cli] + args
    proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise RuntimeError(proc.stderr.strip() or "gh-rest failed")
    return json.loads(proc.stdout)

keep = []
for issue in json.load(sys.stdin):
    comments_val = issue.pop("comments", None)
    body = issue.get("body")
    if fw.issue_scan_has_acceptance(body):
        keep.append(issue)
        continue
    if isinstance(comments_val, list):
        comment_bodies = [c.get("body") for c in comments_val if isinstance(c, dict)]
    elif isinstance(comments_val, int) and comments_val > 0 and issue.get("number") is not None:
        rows = run_rest(["list-comments", "--repo", repo, "--number", str(issue["number"])])
        if not isinstance(rows, list):
            raise RuntimeError("list-comments returned non-list")
        comment_bodies = [c.get("body") for c in rows if isinstance(c, dict)]
    else:
        comment_bodies = []
    if any(fw.issue_scan_has_acceptance(t) for t in comment_bodies):
        keep.append(issue)
print(json.dumps(keep))
' "$here/fleet-watch.py" "$repo" "$gh_rest_cli" 2>/dev/null) || { printf '%s' "$issues_json"; return 0; }
  printf '%s' "$out"
}

# A ready dotfiles issue that already has an open PR is skipped by fleet-watch (unless a fix round is due), so it must not
# hold other repos back even when the local fleet-watch state file is absent or on another host (#3281). Uses fleet-watch's
# own open_pr_for_issue and classify_fix_round_pr matchers so a due fix round still blocks non-dotfiles starts. Any failure
# returns the list unchanged.
drop_open_pr_issues() { # <repo> <issues_json> [<state_file>]
  local repo=$1 issues_json=$2 state_file=${3:-} prs_json out
  [ -n "$issues_json" ] && [ "$issues_json" != "[]" ] || { printf '%s' "$issues_json"; return 0; }
  prs_json=$(gh_rest list-pulls --repo "$repo" --state open --limit 100 2>/dev/null) || { printf '%s' "$issues_json"; return 0; }
  [ -n "$prs_json" ] && [ "$prs_json" != "[]" ] || { printf '%s' "$issues_json"; return 0; }
  out=$("$python3" - "$here/fleet-watch.py" "$repo" "$state_file" "$gh_rest_cli" 3<<<"$issues_json" 4<<<"$prs_json" <<'PY' 2>/dev/null
import importlib.util, json, os, subprocess, sys
spec = importlib.util.spec_from_file_location("fleet_watch_open_prs", sys.argv[1])
fw = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = fw
spec.loader.exec_module(fw)
repo = sys.argv[2]
state_path = sys.argv[3]
gh_rest_cli = sys.argv[4]

def run_rest(args):
    cmd = [gh_rest_cli] + args if os.access(gh_rest_cli, os.X_OK) else ["bash", gh_rest_cli] + args
    proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise RuntimeError(proc.stderr.strip() or "gh-rest failed")
    return json.loads(proc.stdout)

def norm_pr(raw):
    head = raw.get("head") if isinstance(raw.get("head"), dict) else {}
    merged_at = raw.get("merged_at") if "merged_at" in raw else raw.get("mergedAt")
    closed_at = raw.get("closed_at") if "closed_at" in raw else raw.get("closedAt")
    state_val = "MERGED" if (raw.get("merged") is True or merged_at) else str(raw.get("state") or "OPEN").upper()
    row = {
        "number": raw.get("number"),
        "body": raw.get("body") or "",
        "headRefName": head.get("ref") or raw.get("headRefName") or "",
        "headRefOid": head.get("sha") or raw.get("headRefOid") or "",
        "state": state_val,
        "isDraft": bool(raw.get("draft")) if "draft" in raw else bool(raw.get("isDraft")),
        "labels": raw.get("labels") or [],
        "mergedAt": merged_at,
        "closedAt": closed_at,
    }
    if "comments" in raw and isinstance(raw.get("comments"), list):
        row["comments"] = raw["comments"]
    if "statusCheckRollup" in raw and isinstance(raw.get("statusCheckRollup"), list):
        row["statusCheckRollup"] = raw["statusCheckRollup"]
    return row

def norm_comment(c):
    created = c.get("created_at") or c.get("createdAt") or ""
    updated = c.get("updated_at") or c.get("updatedAt") or ""
    edited = bool(c.get("includesCreatedEdit")) or bool(created and updated and updated != created)
    user = c.get("user") if isinstance(c.get("user"), dict) else {}
    return {
        "body": c.get("body") or "",
        "url": c.get("html_url") or c.get("url") or "",
        "createdAt": created,
        "updatedAt": updated,
        "includesCreatedEdit": edited,
        "isMinimized": bool(c.get("isMinimized", False)),
        "author": c.get("author") or {"login": user.get("login") or ""},
    }

def norm_check_run(cr):
    return {
        "name": cr.get("name") or cr.get("context") or "",
        "status": str(cr.get("status") or "").upper(),
        "conclusion": str(cr.get("conclusion") or "").upper(),
    }

state = {}
if state_path and os.path.isfile(state_path):
    try:
        with open(state_path, encoding="utf-8") as sf:
            loaded = json.load(sf)
        if isinstance(loaded, dict):
            state = loaded
    except Exception:
        state = {}
with os.fdopen(3) as f:
    issues = json.load(f)
with os.fdopen(4) as f:
    prs = json.load(f)
if not isinstance(issues, list) or not isinstance(prs, list):
    print(json.dumps(issues))
    raise SystemExit(0)
norm_prs = [norm_pr(pr) for pr in prs if isinstance(pr, dict)]
keep = []
for issue in issues:
    pr = fw.open_pr_for_issue(norm_prs, int(issue["number"]))
    if pr is None:
        keep.append(issue)
        continue
    if fw.fix_round_ready_issue(issue) and not pr.get("isDraft"):
        if "comments" not in pr and pr.get("number") is not None:
            raw_comments = run_rest(["list-comments", "--repo", repo, "--number", str(pr["number"])])
            if not isinstance(raw_comments, list):
                raise RuntimeError("list-comments returned non-list")
            pr["comments"] = [norm_comment(c) for c in raw_comments if isinstance(c, dict)]
        if "statusCheckRollup" not in pr and pr.get("headRefOid"):
            raw_checks = run_rest(["list-check-runs", "--repo", repo, "--ref", str(pr["headRefOid"])])
            if not isinstance(raw_checks, list):
                raise RuntimeError("list-check-runs returned non-list")
            pr["statusCheckRollup"] = [norm_check_run(cr) for cr in raw_checks if isinstance(cr, dict)]
    fix_pr, _tok, _why = fw.classify_fix_round_pr(pr, issue, repo, [], state, {})
    if fix_pr is not None:
        keep.append(issue)
print(json.dumps(keep))
PY
) || { printf '%s' "$issues_json"; return 0; }
  [ -n "$out" ] && printf '%s' "$out" || printf '%s' "$issues_json"
}

# Returns a non-empty descriptor when at least one live worker for <dot_repo> is active in the fleet/run (#3185).
live_dotfiles_worker() { # <dot_repo> [run]
  local dot=$1 run=${2:-} tasks='{"ok":true,"result":{"tasks":[]}}' workers='{"ok":true,"result":{"workers":[]}}' fleet_workers='{"ok":true,"result":{"workers":[]}}'
  if [ -n "$run" ]; then
    tasks=$("$orca" orchestration task-list --run "$run" --full --json 2>/dev/null) || tasks='{"ok":true,"result":{"tasks":[]}}'
    workers=$("$orca" orchestration worker-list --run "$run" --include-remote --json 2>/dev/null) || workers='{"ok":true,"result":{"workers":[]}}'
  fi
  fleet_workers=$("$orca" orchestration worker-list --include-remote --terminal-state active --json --limit 100 2>/dev/null) || fleet_workers='{"ok":true,"result":{"workers":[]}}'
  WORKER_LIVENESS_PY=$worker_liveness_py "$python3" - "$dot" 3<<<"$tasks" 4<<<"$workers" 5<<<"$fleet_workers" <<'PY'
import json, os, re, sys
exec(os.environ['WORKER_LIVENESS_PY'])
dot = sys.argv[1].strip().lower()
dot_name = dot.rsplit('/', 1)[-1] if '/' in dot else dot
def load(fd, key):
    try:
        with os.fdopen(fd) as f:
            d = json.load(f)
        if not isinstance(d, dict) or d.get('ok') is False:
            return []
        v = (d.get('result') if isinstance(d.get('result'), dict) else d).get(key)
        return v if isinstance(v, list) else []
    except Exception:
        return []
by_id = {t.get('id'): t for t in load(3, 'tasks')}
seen = set()
workers = []
for w in load(4, 'workers') + load(5, 'workers'):
    did = w.get('dispatchId')
    if did and did in seen:
        continue
    if did:
        seen.add(did)
    workers.append(w)
dead = re.compile(r'^(completed|succeeded|failed|stopped|cancelled|abandoned|released|rejected)$')
ref_re = re.compile(r'^(?:Refs|Closes|Fixes|Resolves|Issues):?\s+' + re.escape(dot) + r'#[0-9]+', re.I | re.M)
ws_re = re.compile(r'(?:^|/)' + re.escape(dot_name) + r'(?:/|$)', re.I)
for w in workers:
    if dead.match(str(w.get('dispatchStatus') or w.get('workerState') or w.get('state') or '').lower()):
        continue
    if not worker_is_live(w):
        continue
    if re.match(r'^(released|release_unknown)$', str(w.get('terminalState') or 'active')):
        continue
    t = by_id.get(w.get('taskId')) or {}
    fields = [
        str(w.get('repo') or ''),
        str(w.get('repoSlug') or ''),
        str(w.get('repository') or ''),
        str(t.get('repo') or ''),
        str(t.get('repository') or ''),
    ]
    ws = str(w.get('workspace') or '')
    spec = str(t.get('spec') or '')
    title = str(t.get('title') or t.get('task_title') or t.get('display_name') or w.get('title') or '')
    explicit_repos = [f.strip().lower() for f in fields if f.strip()]
    for m in re.finditer(r'^(?:Refs|Closes|Fixes|Resolves|Issues):?\s+([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#[0-9]+', spec, re.M):
        explicit_repos.append(m.group(1).lower())
    if explicit_repos:
        matched = dot in explicit_repos
    else:
        matched = (
            (dot + '::') in ws.lower()
            or bool(ref_re.search(spec))
            or (dot + '#') in title.lower()
            or (bool(dot_name) and bool(ws_re.search(ws.split('::')[-1])))
        )
    if matched:
        did = w.get('dispatchId') or w.get('taskId') or 'live'
        print('%s (%s)' % (did, title) if title else did)
        break
PY
}

# True when FLEET_WATCH=1 is running a multi-lane round-robin fill pass where <dot_repo>'s lane is already scheduled/active (#3185).
fleet_watch_dotfiles_lane_active() { # <dot_repo> <state_file>
  local dot=$1 state_file=$2 now lock_root lock lrepo
  [ "${FLEET_WATCH:-}" = 1 ] || return 1
  if [ "${FLEET_WATCH_MULTILANE:-}" = 1 ] \
    || [ "${FLEET_WATCH_DOTFILES_ACTIVE:-}" = 1 ] \
    || [ "${FLEET_WATCH_DOTFILES_LANE:-}" = active ] \
    || [ "${FLEET_WATCH_DOTFILES_LANE:-}" = scheduled ]; then
    return 0
  fi
  now=$(date +%s)
  if [ -f "$state_file" ] && jq -e --argjson now "$now" '
    (.dotfiles_lane_active == true)
    or (.multilane_dotfiles_active == true)
    or (((.dotfiles_lane_scheduled_at // 0) | type == "number") and (.dotfiles_lane_scheduled_at > ($now - 900)))
  ' "$state_file" >/dev/null 2>&1; then
    return 0
  fi
  lock_root=${WORKER_STARTUP_LOCK_DIR:-$HOME/.local/state/agent-team/startup-locks}
  if [ -d "$lock_root" ]; then
    for lock in "$lock_root"/*; do
      [ -d "$lock" ] && [ -f "$lock/repo" ] || continue
      startup_lock_stale "$lock" && continue
      lrepo=$(tr '[:upper:]' '[:lower:]' <"$lock/repo" 2>/dev/null || true)
      if [ "$lrepo" = "$(printf '%s' "$dot" | tr '[:upper:]' '[:lower:]')" ]; then
        return 0
      fi
    done
  fi
  return 1
}

# Multi-lane non-starvation dotfiles-first guard (owner 2026-11-20, updated 2026-12-29, #3185):
# A non-dotfiles builder start is allowed automatically when either (a) at least one live dotfiles worker is already
# active in the fleet/run, or (b) FLEET_WATCH=1 is running a multi-lane fill pass with the dotfiles lane scheduled/active.
# Still fails closed when ready dotfiles issues wait, zero dotfiles workers are active, and neither (b) nor --skip-dotfiles-first is set.
refuse_before_dotfiles() { # <spec_file> <title> <skip_reason> [<run>]
  local spec_file=$1 title=$2 skip=$3 run=${4:-} role kind btype ref repo dot waiting active_dot=''
  role=$(role_from_title "$title")
  [ -n "$role" ] || return 0
  [ "$role" = qa-sdet ] && return 0 # a verifier start never edits the issue labels (#1271)
  kind=$(role_class "$role") || return 0
  [ "$kind" = builder ] || return 0
  btype=$(sed -n 's/^Type:[[:space:]]*//p' "$spec_file" | head -1)
  case "$btype" in rework|verify) return 0 ;; esac
  ref=$(grep -m1 -oE '^Refs [A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[0-9]+' "$spec_file" | sed 's/^Refs //' || true)
  [ -n "$ref" ] || return 0
  repo=${ref%%#*}
  dot=${DOTFILES_REPO:-}
  if [ -z "$dot" ]; then
    dot=$(git -C "$here/.." remote get-url origin 2>/dev/null | sed -E 's#^(git@[^:]+:|https?://[^/]+/)##; s#\.git$##' || true)
  fi
  [ -n "$dot" ] && [ "$dot" != off ] || return 0
  [ "$repo" != "$dot" ] || return 0
  # A dotfiles issue fleet-watch could not start in its last 15 minutes (placement, host cap, open PR, active fix round,
  # pass budget, overlap) cannot go first, so it does not hold back other repos (#1778, #3281). fleet-watch records it in
  # its state file under dotfiles_deferred and passes FLEET_WATCH_DOTFILES_DEFERRED for cross-host / custom-state starts.
  local state_file=${FLEET_WATCH_STATE:-} cant_start='[]' env_cant='[]' merged_cant='' ready_json eligible startable dot_tier ref_issue_json ref_tier cand_state
  if [ -z "$state_file" ]; then
    for cand_state in \
      "$HOME/.local/state/agent-team/fleet-watch.state.json" \
      "$HOME/.claude/state/fleet-watch-elon.state.json" \
      "$HOME/.local/state/fleet-watch/state.json"; do
      if [ -f "$cand_state" ]; then
        state_file=$cand_state
        break
      fi
    done
    [ -n "$state_file" ] || state_file="$HOME/.local/state/agent-team/fleet-watch.state.json"
  fi
  if [ -f "$state_file" ]; then
    cant_start=$(jq -c --argjson now "$(date +%s)" '(.dotfiles_deferred // {}) | with_entries(select((.value | type == "number") and .value > $now - 900)) | keys' "$state_file" 2>/dev/null) || cant_start='[]'
  fi
  [ -n "$cant_start" ] || cant_start='[]'
  if [ -n "${FLEET_WATCH_DOTFILES_DEFERRED:-}" ]; then
    env_cant=$(jq -cn --arg raw "$FLEET_WATCH_DOTFILES_DEFERRED" '[($raw | scan("[0-9]+"))]' 2>/dev/null) || env_cant='[]'
    merged_cant=$(jq -cn --argjson a "$cant_start" --argjson b "${env_cant:-[]}" '($a + $b) | unique' 2>/dev/null) || merged_cant=
    [ -n "$merged_cant" ] && cant_start=$merged_cant
  fi
  # The three tiers of issue_scan_queue_key in fleet-watch.py (#1791): 0 a main red or red gate fixer, 1 a P0 or bug issue,
  # 2 the rest. A lower tier in any repo starts first; within a tier dotfiles goes first.
  local tier_def='def tier: if ((.title // "") | startswith("main red: ") or startswith("red gate: ")) then 0 elif ([.labels[].name] | index("P0") != null or index("bug") != null) then 1 else 2 end; '
  ready_json=$(gh_rest list-issues --repo "$dot" --label ready-for-agent --state open --limit 100 2>/dev/null) || ready_json=
  ready_json=$(drop_unaccepted_issues "$dot" "$ready_json")
  ready_json=$(drop_blocked_issues "$dot" "$ready_json")
  eligible=$(printf '%s' "$ready_json" | jq -c --argjson cant "$cant_start" '[.[] | select(((.number | tostring) as $n | $cant | index($n)) == null) | select((.labels | map(.name)) as $l | ($l | index("ready-for-agent") != null) and (["blocked","owner","deferred","tracking","needs-redesign","needs-elon","status:進行中"] | map(. as $h | $l | index($h) != null) | any | not))]' 2>/dev/null) || eligible=
  eligible=$(drop_open_pr_issues "$dot" "$eligible" "$state_file")
  startable=$(printf '%s' "$eligible" | jq -c "$tier_def"'[.[] | {number, tier: tier}]' 2>/dev/null) || startable=
  waiting=$(printf '%s' "$startable" | jq -r 'map("#\(.number)") | join(", ")' 2>/dev/null) || waiting=
  [ -n "$waiting" ] || return 0
  dot_tier=$(printf '%s' "$startable" | jq -r 'map(.tier) | min' 2>/dev/null) || dot_tier=0
  if [ "${dot_tier:-0}" != 0 ]; then
    # A failed REST call lets the start go on.
    ref_issue_json=$(gh_rest get-issue --repo "$repo" --number "${ref##*#}" 2>/dev/null) || return 0
    ref_tier=$(printf '%s' "$ref_issue_json" | jq -r "$tier_def"'tier' 2>/dev/null) || return 0
    [ -n "$ref_tier" ] || return 0
    [ "$ref_tier" -ge "$dot_tier" ] || return 0
  fi
  active_dot=$(live_dotfiles_worker "$dot" "$run" || true)
  if [ -n "$active_dot" ]; then
    echo "worker-startup: multi-lane: allowing $ref in parallel while $dot lane is active ($active_dot; waiting: $waiting)" >&2
    return 0
  fi
  if fleet_watch_dotfiles_lane_active "$dot" "$state_file"; then
    echo "worker-startup: multi-lane: allowing $ref during FLEET_WATCH multi-lane fill while $dot lane is scheduled/active (waiting: $waiting)" >&2
    return 0
  fi
  if [ -n "$skip" ]; then
    echo "worker-startup: --skip-dotfiles-first: $ref starts while dotfiles $waiting wait ($skip)" >&2
    return 0
  fi
  die "refused: dotfiles issue $waiting is ready and not started (0 active $dot workers); start it first, or pass --skip-dotfiles-first REASON"
}

# Keep every open issue of the host repo carrying a state and a P label. Best effort.
run_label_gate() {
  [ -z "${WORKER_STARTUP_NO_LABEL_GATE:-}" ] && [ "${DOTFILES_REPO:-}" != off ] || return 0
  bash "$here/issue-label-gate.sh" --apply >/dev/null 2>&1 || true
}

# A qa-sdet start for a PR that already has a live verifier dispatch warns on stderr and goes on (#1222).
# Best effort: a failed orca call or a missing jq never blocks a start.
warn_live_verifier() { # <spec_file> <title> <name> <run> <allow_reason>
  local spec_file=$1 title=$2 name=$3 run=$4 allow=${5:-} role btype prs pr workers tasks head line id ltitle lhead
  role=$(role_from_title "$title")
  btype=$(sed -n 's/^Type:[[:space:]]*//p' "$spec_file" | head -1)
  [ "$role" = qa-sdet ] || [ "$btype" = verify ] || return 0
  [ -n "$run" ] || return 0
  prs=$({
    printf '%s\n' "${title#*|qa-sdet}" | grep -oE '(^|[^0-9A-Za-z#/.-])#?[0-9]{1,6}($|[^0-9A-Za-z.-])' | grep -oE '[0-9]+'
    if [[ $title == *"|qa-sdet" ]]; then printf '%s\n' "${title%%|qa-sdet}" | grep -oE '[0-9]+'; fi
    printf '%s\n' "$name" | sed -nE 's/^(verify|vd|v)-?([0-9]+)(-[a-z0-9]+)?$/\2/p'
    grep -oE '(^Refs [A-Za-z0-9_./-]*#|pull/)[0-9]+' "$spec_file" | grep -oE '[0-9]+$'
  } | sort -un) || prs=
  [ -n "$prs" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  workers=$("$orca" orchestration worker-list --run "$run" --include-remote --json 2>/dev/null) || return 0
  tasks=$("$orca" orchestration task-list --run "$run" --full --json 2>/dev/null) || tasks='{}'
  head=$(sed -nE 's/.*[Hh]ead[:= ]+([0-9a-f]{7,40}).*/\1/p' "$spec_file" | head -1)
  for pr in $prs; do
    while IFS=$'\t' read -r id ltitle lhead; do
      [ -n "$id" ] || continue
      # #1960: the same PR at the same head is a duplicate; another head (or none named) still warns and starts.
      if [ -n "$head" ] && [ -n "$lhead" ] && { [[ $head == "$lhead"* ]] || [[ $lhead == "$head"* ]]; }; then
        if [ -n "$allow" ]; then
          echo "worker-startup: --allow-overlap: live verifier $id ($ltitle) already holds PR #$pr at head ${lhead:0:7}, starting anyway ($allow)" >&2
          continue
        fi
        echo "worker-startup: refused: live verifier $id ($ltitle) already holds PR #$pr at head ${lhead:0:7}; pass --allow-overlap REASON to start a second one" >&2
        exit 2
      fi
      echo "worker-startup: warning: live verifier $id ($ltitle) is already running for PR #$pr" >&2
    done < <(printf '%s\n%s\n' "$workers" "$tasks" | jq -rs --arg pr "$pr" '
      (.[0].result.workers // .[0].workers // []) as $w
      | ((.[1].result.tasks // .[1].tasks // []) | map({(.id): {title: .title, spec: (.spec // "")}}) | add // {}) as $t
      | $w[]
      | select(((.dispatchStatus // .workerState // .state // "") | ascii_downcase | test("^(completed|succeeded|failed|stopped|cancelled|abandoned|released)$")) | not)
      | select(((.liveness // .projection.liveness.verdict // "live") | tostring) as $l | ($l | test("^(exited|sleep|settled)$")) | not)
      | select((.terminalState // "active") | test("^(released|release_unknown)$") | not)
      | {id: .dispatchId, title: ($t[.taskId].title // .title // ""), head: (($t[.taskId].spec // "") | capture("[Hh]ead[:= ]+(?<h>[0-9a-f]{7,40})").h // "")}
      | select(.title | test("^(#[0-9]+\\|)?qa-sdet"))
      | select((.title | sub("^#[0-9]+\\|qa-sdet"; "") | test("(^|[^0-9A-Za-z/.-])(#|PRs? #?)?" + $pr + "([^0-9A-Za-z.-]|$)")) or (.title | test("^#" + $pr + "\\|qa-sdet(\\|[^0-9]*)?$")) or (.title | test("verify-?" + $pr + "([^0-9]|$)")))
      | [.id, .title, .head] | @tsv' 2>/dev/null)
  done
}

# A full Orca repo id is 36 characters (8-4-4-4-12). A shorter hex string is not one.
# An existing folder keeps path: handling, including a folder named like a short id (#2474).
refuse_short_repo_id() { # <selector>
  local sel=$1
  [ -n "$sel" ] || return 0
  [ -d "$sel" ] && return 0
  [[ "$sel" =~ ^[0-9a-f]+$ ]] || return 0
  [ "${#sel}" -lt 36 ] || return 0
  echo "worker-startup: --repo $sel looks like a short repo id; pass the full id (orca repo list) or a folder path" >&2
  exit 2
}

# owner/name for gh. A checkout's origin is read when --repo is a path or an Orca id. Sets PR_GIT_DIR when that checkout exists.
pr_repo_slug() { # <repo selector>
  local sel=$1 dir='' origin slug
  PR_GIT_DIR=
  case "$sel" in
    id:*)
      dir=$("$orca" repo list --json 2>/dev/null | jq -r --arg id "${sel#id:}" '.result.repos[]? | select(.id == $id) | .path // empty' | head -1) || dir=
      ;;
    path:*) dir=${sel#path:} ;;
    /*|./*|../*|~*) dir=$sel ;;
    */*)
      if [ ! -e "$sel" ]; then
        printf '%s\n' "$sel"
        return 0
      fi
      dir=$sel
      ;;
    *) die "--pr needs --repo owner/name or a checkout (got $sel)" ;;
  esac
  [ -n "$dir" ] || die "--pr cannot resolve --repo $sel"
  [ -d "$dir" ] || die "--pr cannot resolve --repo $sel"
  PR_GIT_DIR=$dir
  origin=$(git -C "$dir" config --get remote.origin.url 2>/dev/null) || origin=
  slug=$(printf '%s' "$origin" | sed -nE 's#^(git@[^:/]+:|[A-Za-z+]+://[^/]+/)([^/]+/[^/]+)$#\2#p' | sed -E 's#\.git$##')
  [ -n "$slug" ] || die "--pr cannot read owner/name from $dir"
  printf '%s\n' "$slug"
}

# Sets PR_START_NUMBER and PR_START_BRANCH. Refuses a closed or merged pull request.
resolve_pr_branch() { # <number> <repo selector>
  local number=$1 sel=$2 slug json state merged head is_fork
  slug=$(pr_repo_slug "$sel")
  json=$(gh_rest get-pull --repo "$slug" --number "$number" 2>/dev/null) \
    || die "cannot read PR #$number in $slug"
  state=$(jq -r '.state // empty' <<<"$json" 2>/dev/null || true)
  merged=$(jq -r 'if .merged == true then "merged" else (.merged_at // .mergedAt // empty) end' <<<"$json" 2>/dev/null || true)
  head=$(jq -r '.head.ref // .headRefName // empty' <<<"$json" 2>/dev/null || true)
  is_fork=$(jq -r --arg slug "$slug" '
    if .isCrossRepository == true then "yes"
    elif ((.head | type) == "object" and (.head | has("repo")) and .head.repo == null) then "yes"
    elif (((.head.repo.full_name // "") != "") and ((.base.repo.full_name // "") != "") and (((.head.repo.full_name // "") | ascii_downcase) != ((.base.repo.full_name // "") | ascii_downcase))) then "yes"
    elif (((.head.repo.full_name // "") != "") and (((.head.repo.full_name // "") | ascii_downcase) != ($slug | ascii_downcase))) then "yes"
    else "no"
    end
  ' <<<"$json" 2>/dev/null || true)
  if [ "$is_fork" = yes ]; then
    echo "worker-startup: refused: PR #$number is from a fork" >&2
    exit 2
  fi
  [ -n "$head" ] || die "PR #$number has no head branch"
  if [ -n "$merged" ] || [ "$(printf '%s' "$state" | tr '[:upper:]' '[:lower:]')" = merged ]; then
    echo "worker-startup: refused: PR #$number is merged" >&2
    exit 2
  fi
  case "$(printf '%s' "$state" | tr '[:upper:]' '[:lower:]')" in
    open) ;;
    closed)
      echo "worker-startup: refused: PR #$number is closed" >&2
      exit 2 ;;
    *) die "PR #$number is ${state:-unreadable}" ;;
  esac
  PR_START_NUMBER=$number
  PR_START_BRANCH=$head
  PR_START_SLUG=$slug
}

# A live worker whose worktree is on this branch, or any checkout of it on the target host.
refuse_pr_branch_in_use() { # <run> <pr> <branch> [environment]
  local run=$1 pr=$2 branch=$3 env=${4:-} wts workers tasks holder
  wts=$("$orca" worktree list --json ${env:+--environment "$env"} 2>/dev/null) || {
    echo "worker-startup: refused: cannot read worktrees to check PR #$pr branch $branch" >&2
    exit 2
  }
  workers=$("$orca" orchestration worker-list --run "$run" --include-remote --json 2>/dev/null) || workers='{"result":{"workers":[]}}'
  tasks=$("$orca" orchestration task-list --run "$run" --json 2>/dev/null) || tasks='{"result":{"tasks":[]}}'
  printf '%s' "$wts" >"$WORKER_BRIEF_DIR/pr-wts.json"
  printf '%s' "$workers" >"$WORKER_BRIEF_DIR/pr-workers.json"
  printf '%s' "$tasks" >"$WORKER_BRIEF_DIR/pr-tasks.json"
  if ! holder=$("$python3" - "$branch" "$WORKER_BRIEF_DIR/pr-wts.json" "$WORKER_BRIEF_DIR/pr-workers.json" "$WORKER_BRIEF_DIR/pr-tasks.json" <<'PY'
import json, sys
branch, wts_path, workers_path, tasks_path = sys.argv[1:]

def load(path):
    with open(path) as handle:
        raw = handle.read().strip()
    return json.loads(raw) if raw else {}

def rows(doc, key):
    result = doc.get("result") if isinstance(doc, dict) else None
    if isinstance(result, dict) and isinstance(result.get(key), list):
        return result[key]
    if isinstance(doc, dict) and isinstance(doc.get(key), list):
        return doc[key]
    return []

want = branch[len("refs/heads/"):] if branch.startswith("refs/heads/") else branch
paths = []
for row in rows(load(wts_path), "worktrees"):
    if row.get("isArchived"):
        continue
    got = row.get("branch") or ""
    if got.startswith("refs/heads/"):
        got = got[len("refs/heads/"):]
    if got == want and row.get("path"):
        paths.append(row["path"])
if not paths:
    raise SystemExit(0)
workers = rows(load(workers_path), "workers")
titles = {}
for task in rows(load(tasks_path), "tasks"):
    if task.get("id"):
        titles[task["id"]] = task.get("title") or ""
for task in rows(load(workers_path), "tasks"):
    if task.get("id") and task["id"] not in titles:
        titles[task["id"]] = task.get("title") or ""
dead = {"completed", "succeeded", "failed", "stopped", "cancelled", "abandoned", "released", "rejected"}
quiet = {"exited", "sleep", "settled"}
term_dead = {"released", "release_unknown"}

def live(worker):
    state = (worker.get("dispatchStatus") or worker.get("workerState") or worker.get("state") or "").lower()
    if state in dead:
        return False
    liveness = worker.get("liveness")
    if not isinstance(liveness, str):
        liveness = ((worker.get("projection") or {}).get("liveness") or {}).get("verdict") or "live"
    if str(liveness) in quiet:
        return False
    if (worker.get("terminalState") or "active") in term_dead:
        return False
    return True

for path in paths:
    for worker in workers:
        if not live(worker):
            continue
        workspace = worker.get("workspace") or ""
        if workspace != path and not workspace.endswith("::" + path):
            continue
        title = worker.get("title") or titles.get(worker.get("taskId")) or ""
        print("live\t%s\t%s\t%s" % (worker.get("dispatchId") or "unknown", title, path))
        raise SystemExit(0)
print("path\t\t\t%s" % paths[0])
PY
  ); then
    echo "worker-startup: refused: cannot read worktrees to check PR #$pr branch $branch" >&2
    exit 2
  fi
  [ -n "$holder" ] || return 0
  case "$holder" in
    live*)
      echo "worker-startup: refused: PR #$pr branch $branch is already checked out by live worker $(printf '%s' "$holder" | cut -f2) ($(printf '%s' "$holder" | cut -f3)) at $(printf '%s' "$holder" | cut -f4)" >&2
      ;;
    *)
      echo "worker-startup: refused: PR #$pr branch $branch is already checked out at $(printf '%s' "$holder" | cut -f4)" >&2
      ;;
  esac
  exit 2
}

# orca --json puts error.message on stdout. The worker-start wrapper returns before printing that stdout,
# so a failed start showed only the code. This wrapper prints the message on stderr too.
install_start_error_wrapper() {
  local real wrap
  real=${ORCA_CLI_COMMAND:-$orca}
  wrap="$WORKER_BRIEF_DIR/orca-wrap"
  cat >"$wrap" <<EOS
#!/usr/bin/env bash
real=$(printf '%q' "$real")
err=\$(mktemp)
ec=0
out=\$("\$real" "\$@" 2>"\$err") || ec=\$?
cat "\$err" >&2
if [ "\$ec" -ne 0 ]; then
  msg=\$(printf '%s' "\$out" | jq -r '.error.message // empty' 2>/dev/null || true)
  code=\$(printf '%s' "\$out" | jq -r '.error.code // empty' 2>/dev/null || true)
  msg=\${msg%%\$'\\n'*}
  if [ -n "\$msg" ] && ! grep -qF -- "\$msg" "\$err"; then
    printf 'error: %s: %s\\n' "\${code:-runtime_error}" "\$msg" >&2
  fi
fi
rm -f "\$err"
printf '%s' "\$out"
exit "\$ec"
EOS
  chmod +x "$wrap"
  export ORCA_CLI_COMMAND="$wrap"
}

# Run COMMAND on ENV in a terminal at WT, then close that terminal only after MARKER=<digits> shows in its tail.
# Prints the digits. Returns 1 when the terminal never reports the marker. A remote terminal does not exit on its own.
remote_marker_rc() { # <environment> <worktree path> <command> <marker>
  local env=$1 wt=$2 command=$3 marker=${4:-} term_json handle read_json rc="" tries=0
  [ -n "$marker" ] || return 1
  term_json=$("$orca" terminal create --environment "$env" --worktree "path:$wt" --json --command "$command") || return 1
  handle=$(jq -r '.result.terminal.handle // empty' <<<"$term_json" 2>/dev/null || true)
  [ -n "$handle" ] || return 1
  while [ "$tries" -lt "${WORKER_STARTUP_GIT_ONLY_TRIES:-60}" ]; do
    read_json=$("$orca" terminal read --environment "$env" --terminal "$handle" --json 2>/dev/null) || read_json=""
    rc=$(printf '%s' "$read_json" | jq -r --arg marker "$marker" \
      '[.result.terminal.tail[]? | select(startswith($marker + "=")) | sub("^" + $marker + "="; "")] | first // empty' 2>/dev/null || true)
    case "$rc" in
      ''|*[!0-9]*) rc="" ;;
    esac
    [ -n "$rc" ] && break
    tries=$((tries + 1))
    sleep 2
  done
  "$orca" terminal close --environment "$env" --terminal "$handle" --json >/dev/null 2>&1 || true
  [ -n "$rc" ] || return 1
  printf '%s\n' "$rc"
}

# owner/name that is not a local path becomes the Orca repo id whose origin slug matches. Sets repo_selector.
# Sets PR_GIT_DIR when that checkout is on this machine. Other selectors keep the path: form.
apply_owner_repo() { # <selector>
  local sel=$1 json id path origin slug
  case "$sel" in
    */*)
      if [ ! -e "$sel" ]; then
        json=$("$orca" repo list --json 2>/dev/null) || json=
        while IFS=$'\t' read -r id path; do
          [ -n "$id" ] && [ -n "$path" ] && [ -d "$path" ] || continue
          origin=$(git -C "$path" config --get remote.origin.url 2>/dev/null) || continue
          slug=$(printf '%s' "$origin" | sed -nE 's#^(git@[^:/]+:|[A-Za-z+]+://[^/]+/)([^/]+/[^/]+)$#\2#p' | sed -E 's#\.git$##')
          [ "$slug" = "$sel" ] || continue
          PR_GIT_DIR=$path
          repo_selector="id:$id"
          return 0
        done < <(jq -r '.result.repos[]? | select(.id != null and .path != null) | [.id, .path] | @tsv' <<<"$json" 2>/dev/null || true)
        die "--repo $sel matches no Orca repo; pass id:<id> or path:<checkout>"
      fi
      ;;
  esac
  repo_selector="path:$sel"
}

# The target host's checkout must already have origin/<branch> before worktree create --base-branch.
fetch_pr_branch_on_host() { # <environment> <repo selector> <branch> <pr number>
  local env=$1 sel=$2 branch=$3 pr=$4 dir='' json id rc cmd
  case "$sel" in
    path:*) dir=${sel#path:} ;;
    id:*)
      json=$("$orca" repo list --environment "$env" --json 2>/dev/null) || json=
      id=${sel#id:}
      dir=$(jq -r --arg id "$id" '.result.repos[]? | select(.id == $id) | .path // empty' <<<"$json" 2>/dev/null | head -1 || true)
      ;;
  esac
  [ -n "$dir" ] || die "cannot find a checkout of $sel on $env to fetch PR #$pr"
  cmd="git -C $(printf '%q' "$dir") fetch --quiet origin $(printf '%q' "$branch") && { if l=\$(git -C $(printf '%q' "$dir") rev-parse --verify -q refs/heads/$(printf '%q' "$branch") 2>/dev/null); then r=\$(git -C $(printf '%q' "$dir") rev-parse --verify -q refs/remotes/origin/$(printf '%q' "$branch")); [ \"\$l\" = \"\$r\" ]; fi; }; echo PR_FETCH_RC=\$?"
  rc=$(remote_marker_rc "$env" "$dir" "$cmd" PR_FETCH_RC) || die "cannot fetch origin/$branch for PR #$pr on $env"
  [ "$rc" = 0 ] || die "cannot fetch or verify branch ancestry of origin/$branch for PR #$pr on $env"
}

# Point the pull request branch at origin when the checkout has no upstream yet.
set_pr_upstream() { # <worktree> <branch> [environment]
  local wt=$1 branch=$2 env=${3:-} quoted rc
  quoted=$(printf '%q' "$branch")
  if [ -z "$env" ]; then
    [ -e "$wt/.git" ] || return 0
    git -C "$wt" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' >/dev/null 2>&1 && return 0
    git -C "$wt" branch --set-upstream-to="origin/$branch" >/dev/null 2>&1 \
      || echo "worker-startup: could not set upstream of $branch to origin/$branch in $wt" >&2
    return 0
  fi
  rc=$(remote_marker_rc "$env" "$wt" \
    "git -C $(printf '%q' "$wt") branch --set-upstream-to=origin/$quoted >/dev/null 2>&1; echo PR_UPSTREAM_RC=\$?" \
    PR_UPSTREAM_RC) || {
    echo "worker-startup: could not set upstream of $branch to origin/$branch on $env" >&2
    return 0
  }
  [ "$rc" = 0 ] || echo "worker-startup: could not set upstream of $branch to origin/$branch on $env" >&2
}

run_mode() {
  local run='' spec='' title='' explicit_role='' agent='' model='' environment='' from=${ORCA_TERMINAL_HANDLE:-}
  local wt='' worktree_sel='' name='' repo='' base='' pr_number='' task='' retry_of='' route_override='' sensitive='' start_out=''
  local bounded='' no_ui='' avoid_family='' avoid_provider='' tier='' force_pull='' local_only='' walk_id=''
  local explicit_on=0 force_host='' owner_named_host='' on_raw='' allow_delivered='' allow_overlap='' allow_unreviewed='' skip_dotfiles='' force_over_cap='' allow_large=''
  local agy_swapped='' effort_args=() effort_for='' # the pick's cli_args after its model pair, and the agent/model it was picked for (#2509, #2534)
  while [ $# -gt 0 ]; do
    case "$1" in
      --run|--spec|--title|--role|--agent|--model|--from|--on|--worktree-path|--worktree|--name|--repo|--base-branch|--pr|--task|--retry-of|--route-override|--force-host|--owner-named-host|--allow-delivered|--allow-overlap|--allow-unreviewed|--skip-dotfiles-first|--force-over-cap|--allow-large|--avoid-family|--avoid-provider|--tier|--walk-id)
        [ $# -ge 2 ] || usage_run
        case "$1" in
          --run) run=$2 ;;
          --spec) spec=$2 ;;
          --title) title=$2 ;;
          --role) explicit_role=$2 ;;
          --agent) agent=$2 ;;
          --model) model=$2 ;;
          --from) from=$2 ;;
          --on) environment=$2; on_raw=$2; explicit_on=1 ;;
          --worktree-path) wt=$2 ;;
          --worktree) worktree_sel=$2 ;;
          --name) name=$2 ;;
          --repo) repo=$2 ;;
          --base-branch) base=$2 ;;
          --pr) pr_number=$2 ;;
          --task) task=$2 ;;
          --retry-of) retry_of=$2 ;;
          --route-override) route_override=$2; [ -n "$route_override" ] || die "route override needs a reason" ;;
          --force-host) force_host=$2; [ -n "$force_host" ] || die "force-host needs a reason" ;;
          --owner-named-host) owner_named_host=$2; [ -n "$owner_named_host" ] || { echo "worker-startup: owner-named-host needs a reason" >&2; exit 2; } ;;
          --allow-overlap) allow_overlap=$2; [ -n "$allow_overlap" ] || die "allow-overlap needs a reason" ;;
          --allow-delivered) allow_delivered=$2; [ -n "$allow_delivered" ] || die "allow-delivered needs a reason" ;;
          --allow-unreviewed) allow_unreviewed=$2; [ -n "$allow_unreviewed" ] || die "allow-unreviewed needs a reason" ;;
          --skip-dotfiles-first) skip_dotfiles=$2; [ -n "$skip_dotfiles" ] || die "skip-dotfiles-first needs a reason" ;;
          --allow-large) allow_large=$2; [ -n "$allow_large" ] || die "allow-large needs a reason" ;;
          --force-over-cap) force_over_cap=$2; [ -n "$force_over_cap" ] || die "force-over-cap needs a reason" ;;
          --avoid-family) avoid_family=$2 ;;
          --avoid-provider) avoid_provider=$2 ;;
          --tier) tier=$2 ;;
          --walk-id) walk_id=$2 ;;
        esac
        shift 2 ;;
      --sensitive) sensitive=1; shift ;;
      --bounded) bounded=1; shift ;;
      --no-ui) no_ui=1; shift ;;
      --force-pull) force_pull=1; shift ;;
      --local-only) local_only=1; shift ;;
      *) usage_run ;;
    esac
  done
  refuse_retired_role "$explicit_role" "$title"
  [ -z "$spec" ] || refuse_tmp_spec "$spec"
  [ -n "$force_pull" ] || fleet_pull_cache=1
  if [ -n "$environment" ]; then
    local me want
    me=$(this_host_name)
    want=$(printf '%s' "$environment" | tr '[:upper:]' '[:lower:]')
    if [ -n "$me" ] && [ "$want" = "$me" ]; then
      environment=
    fi
  fi
  if [ -n "$local_only" ] && [ -n "$environment" ]; then
    echo "worker-startup: --local-only conflicts with --on $environment; drop one of them" >&2
    exit 2
  fi
  [ "$force_host" != host-file ] || [ -n "$on_raw" ] || local_only=1
  if [ -n "$task" ] || [ -n "$retry_of" ]; then
    [ -n "$run" ] && [ -n "$task" ] && [ -n "$retry_of" ] && [ -n "$agent" ] || usage_run
    if [ -z "$worktree_sel" ] && [ -n "$wt" ]; then
      worktree_sel="path:$wt"
    fi
    [ -n "$worktree_sel" ] || usage_run
    [ -n "$from" ] || die "need --from or ORCA_TERMINAL_HANDLE"
    local retry_req=("$(resolve_dotfiles_dir)") retry_wt='' retry_target=''
    case "$worktree_sel" in
      path:*) retry_wt=${worktree_sel#path:} ;;
    esac
    if [ -n "$retry_wt" ] && [ "$(role_from_title "$title" || true)" != muggle ]; then
      refuse_main_checkout_worktree "$retry_wt" "$environment"
    fi
    retry_target=$(resolve_target_repo_dir "" "$retry_wt" "$(role_from_title "$title" || true)") || return $?
    [ -z "$retry_target" ] || retry_req+=("$retry_target")
    host_check "${retry_req[@]}" >&2
    if [ "$agent" = antigravity ] && ! agy_usable "$(agy_host_label '')"; then
      agy_host_rule before "$(agy_host_label '')" '' "$title"
    fi
    usage_gate_check "$agent" "$model" "$title" "$environment" \
      || { echo "worker-startup: refused by the usage gate" >&2; exit 3; }
    local wt_retry=""
    case "$worktree_sel" in
      path:*)
        wt_retry="${worktree_sel#path:}"
        if [ -n "$model" ]; then
          pr_review_gates_launch_record_worktree "$wt_retry" "$agent" "$model"
        fi
        ;;
    esac
    retry_claude_ready() { # a stall restart starts on this host
      [ "$agent" = claude ] || return 0
      claude_settings_ready '' "$wt_retry" || exit "$?"
    }
    retry_claude_check() {
      local claude_ec=0
      claude_prompt_check "$agent" "$start_out" || claude_ec=$?
      [ "$claude_ec" -eq 0 ] || { claude_prompt_line '' >&2; exit "$claude_ec"; }
    }
    local -a retry_pick_flags=()
    [ "$agent/$model" != "$effort_for" ] || retry_pick_flags=(${effort_args[@]+"${effort_args[@]}"})
    retry_claude_ready
    run_captured pr_review_gates_orchestration_worker_start "$agent" "${model:-}" "$wt_retry" -- \
      --run "$run" --task "$task" --retry-of "$retry_of" \
      --worktree "$worktree_sel" --agent "$agent" --from "$from" ${model:+--model "$model"} ${retry_pick_flags[@]+"${retry_pick_flags[@]}"} || exit $?
    local agy_ec=0
    surface_antigravity_screen "$agent" "$start_out" || agy_ec=$?
    [ "$agy_ec" -ne 0 ] || { retry_claude_check; return 0; }
    [ "$agy_ec" -eq "$AGY_SIGNIN_EXIT" ] || exit "$agy_ec"
    # A --retry-of start has no brief, so it swaps via usage-gate.py pick and fails closed when no backup is allowed.
    WORKER_STARTUP_AGY_SIGNIN= agy_host_rule after "$(agy_host_label '')" '' "$title" || exit $?
    usage_gate_check "$agent" "$model" "$title" "$environment" \
      || { echo "worker-startup: refused by the usage gate" >&2; exit 3; }
    retry_pick_flags=()
    [ "$agent/$model" != "$effort_for" ] || retry_pick_flags=(${effort_args[@]+"${effort_args[@]}"})
    retry_claude_ready
    run_captured pr_review_gates_orchestration_worker_start "$agent" "$model" "$wt_retry" -- \
      --run "$run" --task "$task" --retry-of "$retry_of" \
      --worktree "$worktree_sel" --agent "$agent" --from "$from" --model "$model" ${retry_pick_flags[@]+"${retry_pick_flags[@]}"} || exit $?
    retry_claude_check
    return 0
  fi
  refuse_short_repo_id "$repo"
  [ -n "$run" ] && [ -n "$spec" ] && [ -n "$title" ] || usage_run
  if [ -n "$pr_number" ]; then
    [[ "$pr_number" =~ ^[0-9]+$ ]] || die "--pr needs a pull request number"
    [ -n "$repo" ] || die "--pr needs --repo"
    [ -n "$name" ] || die "--pr needs --name"
    [ -z "$base" ] || die "--pr checks out the pull request branch; do not pass --base-branch"
    [ -z "$wt" ] || die "--pr creates the worktree; do not pass --worktree-path"
    resolve_pr_branch "$pr_number" "$repo"
  fi
  require_title_form "$title" "$spec"
  [ -f "$spec" ] || die "spec file not found: $spec"
  [ -n "$(tr -d '[:space:]' <"$spec" || true)" ] || die "spec file is empty: $spec"
  local start_role start_kind start_is_builder=0
  start_role=$(role_from_title "$title" || true)
  if [ -n "$explicit_role" ] && [ -n "$start_role" ] && [ "$explicit_role" != "$start_role" ]; then
    echo "worker-startup: refused: --role $explicit_role disagrees with --title role $start_role" >&2
    exit 2
  fi
  [ -n "$start_role" ] || start_role=$explicit_role
  refuse_retired_role "$start_role" "$title"
  if [ -n "$start_role" ] && [ "$start_role" != qa-sdet ]; then
    start_kind=$(role_class "$start_role") || die "cannot classify role $start_role"
    [ "$start_kind" != builder ] || start_is_builder=1
  fi
  if [ -z "$local_only" ] && [ -z "$on_raw" ] && [ -z "$force_host" ] && needs_admin_sign_in "$spec" "$start_role"; then
    local_only=1
    echo "worker-startup: signed-in admin brief: starting on this host (--local-only), where the Playground password is; pass --on <host> to place it elsewhere" >&2
  fi
  if [ "$start_is_builder" != 1 ]; then
    # #2501: a non-builder role has no preset pick, so name the missing pair instead of printing usage.
    [ -n "$agent" ] && [ -n "$model" ] \
      || die "$start_role is not a builder: pass --agent and --model (see .orca/presets.json)"
    if [ "$start_role" = architect-pm ]; then
      enforce_architect_pm_cross_family "$agent" "$model" "$route_override"
    fi
    if [ "$start_role" = muggle ]; then
      resolve_muggle_preset
      muggle_resolve_walk_id "$title" "$walk_id"
      muggle_scratch_check "$wt" "$environment"
      wt=${muggle_scratch:-$(cd "$wt" && pwd -P)} # the real path, so Orca and the hook entry name one folder (/tmp is a link on macOS)
    fi
  elif [ -n "$route_override" ]; then
    [ -n "$agent" ] && [ -n "$model" ] || usage_run
  elif { [ -n "$agent" ] && [ -z "$model" ]; } || { [ -z "$agent" ] && [ -n "$model" ]; }; then
    usage_run
  fi
  if [ -n "${PR_START_NUMBER:-}" ] && [ "$start_role" = qa-sdet ]; then
    refuse_unreviewed_verifier_pr "$PR_START_NUMBER" "${PR_START_SLUG:-}" "$allow_unreviewed"
  fi
  if [ "$start_role" != muggle ] && [ -n "$wt" ]; then
    refuse_main_checkout_worktree "$wt" "$environment"
  fi
  local lint_out lint_dir dispatch_log orig_spec=$spec
  acquire_startup_lock "$title" "$repo" "${wt:-$name}"
  refuse_merged_backlog_line "$spec" "$title"
  refuse_delivered_issue "$spec" "$title" "$allow_delivered" "$repo" "$wt"
  refuse_live_duplicate "$spec" "$title" "$run" "$allow_overlap" "$repo" "$wt" "$environment"
  refuse_overlapping_issue "$spec" "$title" "$allow_overlap" "$run" "$repo" "$wt"
  if [ -n "${PR_START_NUMBER:-}" ] && [ "$start_role" != qa-sdet ]; then
    refuse_pr_held_by_live_verifier "$run" "$PR_START_NUMBER" "${PR_START_BRANCH:-}"
  fi
  refuse_over_max_workers "$title" "$force_over_cap"
  refuse_after_two_fails "$spec" "$title"
  run_label_gate
  refuse_large_issue "$spec" "$title" "$allow_large" "$repo" "$wt" # after the gate: claim_issue reuses this read
  prime_builder_issue_labels "$spec" "$title" "$repo" "$wt"
  refuse_before_dotfiles "$spec" "$title" "$skip_dotfiles" "$run"
  claim_repo_sel=$repo # the caller's own selector, before a remote placement rewrites it (#1778)
  warn_live_verifier "$spec" "$title" "$name" "$run" "$allow_overlap"
  local lint_spec="$WORKER_BRIEF_DIR/lint-spec"
  rm -f "$lint_spec"
  spec=$(LINT_SPEC_OUT="$lint_spec" build_brief_spec "$orig_spec" "$run" "$title" "$agent" "$model") || exit "$?"
  lint_dir=${wt:-}
  if [ -z "$lint_dir" ] && [ "$agent" != cursor ]; then
    case "$repo" in
      id:*) lint_dir=$("$orca" repo list --json 2>/dev/null | jq -r --arg id "${repo#id:}" '.result.repos[]? | select(.id == $id) | .path // empty' 2>/dev/null | head -1) || lint_dir= ;;
      path:*) lint_dir=${repo#path:} ;;
      /*|.*|~*) lint_dir=$repo ;;
    esac
  fi
  if [ "$start_role" = muggle ]; then
    lint_out=$(muggle_brief_lint "$orig_spec") || die "$lint_out"
  else
    [ -f "$lint_spec" ] || lint_spec=$spec
    lint_out=$(bash "$here/brief-lint.sh" "$lint_spec" "$lint_dir" 2>&1) || die "$lint_out"
  fi
  [ -z "$lint_out" ] || printf '%s\n' "$lint_out" >&2
  [ -n "$from" ] || die "need --from or ORCA_TERMINAL_HANDLE"

  # A merge worker reads the local Orca run list, so it runs on the coordinator host, never on an overflow host.
  local merge_worker=''
  case "$title" in
    "release-manager: merge"*)
      [ -z "$environment" ] || die "refused: a 'release-manager: merge' worker runs on the coordinator host only, not --on $environment"
      merge_worker=1 ;;
    "#"[0-9]*"|release-manager"|"#"[0-9]*"|release-manager|"*)
      # The new title form carries no job, so a merge brief is the one whose first heading names a merge.
      if grep -m1 '^# ' "$spec" | grep -qi 'merge'; then
        [ -z "$environment" ] || die "refused: a release-manager merge worker runs on the coordinator host only, not --on $environment"
        merge_worker=1
      fi ;;
  esac

  print_worker_spread

  # A local-only start is judged like --on <this host>: no placement, no reason map (#2699).
  if [ -n "$local_only" ] && [ -z "$on_raw" ] && [ -z "$wt" ]; then
    on_raw=$(this_host_name)
    explicit_on=1
  fi

  # --force-host REASON names its host in worker_placement.reasons (fleet config), so --on is not needed.
  if [ -z "$local_only" ] && [ -z "$on_raw" ] && [ -n "$force_host" ] && [ -z "$merge_worker" ] && [ -z "$wt" ]; then
    local reason_cfg reason_target
    reason_cfg=$(resolve_placement_config)
    if [ -f "$reason_cfg" ] && reason_target=$("$python3" "$here/worker-placement.py" reason-host --reason "$force_host" --config "$reason_cfg"); then
      on_raw=$reason_target
      explicit_on=1
      echo "worker-placement: reason $force_host -> host=$reason_target" >&2
      if [ "$(printf '%s' "$reason_target" | tr '[:upper:]' '[:lower:]')" != "$(this_host_name)" ]; then
        environment=$reason_target
      fi
    fi
  fi

  if [ -n "$on_raw$wt" ]; then
    refuse_unsigned_ios_release "${on_raw:-$(this_host_name)}" "$spec"
  fi
  if [ -n "$on_raw" ] && [ -z "$merge_worker" ]; then
    check_forced_host "$on_raw" "$spec" "$repo" "$force_host" "$owner_named_host"
    lan_tcc_blocks "$on_raw" || true # a named host still starts, with the warning line
  fi

  # An explicit remote host (--on or a --force-host reason) maps a local repo id or path through
  # worker_placement.repos / repo_roots like auto placement does. An id with no mapping passes as given.
  if [ "$explicit_on" = 1 ] && [ -n "$environment" ] && [ -n "$repo" ] && [ -z "$merge_worker" ]; then
    local on_cfg mapped_repo on_repo_sel=$repo on_repo_path='' on_repo_json on_repo_id on_repo_dir
    if [[ "$on_repo_sel" == path:* || "$on_repo_sel" == /* || "$on_repo_sel" == ~* || "$on_repo_sel" == .* ]]; then
      on_repo_dir=$(resolve_abs_local_path "${on_repo_sel#path:}")
      on_repo_path=$on_repo_dir
      if on_repo_json=$("$orca" repo list --json 2>/dev/null) && jq -e '.result.repos | type == "array"' >/dev/null 2>&1 <<<"$on_repo_json"; then
        on_repo_id=$(jq -r --arg p "$on_repo_dir" '.result.repos[] | select((.path | rtrimstr("/")) == $p) | .id // empty' <<<"$on_repo_json" | head -1)
        [ -z "$on_repo_id" ] || on_repo_sel="id:$on_repo_id"
      fi
    fi
    on_cfg=$(resolve_placement_config)
    if [ -f "$on_cfg" ] && mapped_repo=$("$python3" "$here/worker-placement.py" translate-repo --environment "$environment" --repo "$on_repo_sel" ${on_repo_path:+--repo-path "$on_repo_path"} --config "$on_cfg" 2>/dev/null); then
      repo=$mapped_repo
    fi
  fi

  if [ "$explicit_on" != 1 ] && [ -z "$environment" ] && [ -z "$wt" ] && [ -z "$merge_worker" ]; then
    apply_worker_placement "$spec" "$repo" --record "$agent"
    if [ -n "${WORKER_STARTUP_PLACED_NO_AGY:-}" ]; then
      # No eligible host is signed in to agy: a verifier exits 4, any other start swaps and picks again (#1966).
      agy_host_rule before all "$orig_spec" "$title"
      agy_swapped=1
      spec=$(build_brief_spec "$orig_spec" "$run" "$title" "$agent" "$model") || fail_after_claim "$?"
      apply_worker_placement "$spec" "$repo" --record "$agent"
    fi
    [ -n "${WORKER_STARTUP_PLACED_ENV:-}" ] && environment=$WORKER_STARTUP_PLACED_ENV
  fi

  # The host is known now, so only the host the worker lands on is pulled (#2704).
  # On this host, ~/dotfiles and the target project repo always strictly fast-forward (#3097).
  if [ -z "$force_pull" ] && is_other_host "$environment"; then
    echo "fleet-pull: skipped on this host, the worker starts on $environment (pulled there before the start)" >&2
  else
    local required_repos=("$(resolve_dotfiles_dir)") target_repo_dir=''
    if is_other_host "$environment"; then
      target_repo_dir=$(resolve_target_repo_dir "$repo" "$wt" "$start_role" 2>/dev/null || true)
      [ -n "$target_repo_dir" ] && [ -e "$target_repo_dir/.git" ] && required_repos+=("$target_repo_dir")
    else
      target_repo_dir=$(resolve_target_repo_dir "$repo" "$wt" "$start_role") || return $?
      [ -z "$target_repo_dir" ] || required_repos+=("$target_repo_dir")
    fi
    host_check "${required_repos[@]}"
  fi
  if ! is_other_host "$environment"; then
    check_disk_space_preflight "${wt:-${target_repo_dir:-$HOME}}" ""
  fi

  local placed_host=${environment:-${WORKER_STARTUP_PLACED_HOST:-${on_raw:-$(this_host_name)}}}
  resolve_builder_provider "$placed_host" "$agy_swapped"

  # A host marked agy-unavailable (signed out): --on, a --force-host reason or a local start (#1240, #1966).
  if [ "$agent" = antigravity ] && ! agy_usable "$(agy_host_label "$environment")"; then
    agy_host_rule before "$(agy_host_label "$environment")" "$orig_spec" "$title"
    spec=$(build_brief_spec "$orig_spec" "$run" "$title" "$agent" "$model") || fail_after_claim "$?"
  fi

  if is_other_host "$environment"; then
    unset REMOTE_REPO
    case "${WORKER_STARTUP_PLACED_REPO:-}" in
      path:*) export REMOTE_REPO="${WORKER_STARTUP_PLACED_REPO#path:}" ;;
      /*|.*|~*) export REMOTE_REPO="$WORKER_STARTUP_PLACED_REPO" ;;
    esac
  elif [ -n "$repo" ]; then
    case "$repo" in
      id:*) ;;
      path:*) export REMOTE_REPO="${repo#path:}" ;;
      /*|.*|~*) export REMOTE_REPO="$repo" ;;
      */*)
        if [ -e "$repo" ]; then
          export REMOTE_REPO="$repo"
        elif [ -n "${target_repo_dir:-}" ]; then
          export REMOTE_REPO="$target_repo_dir"
        fi ;;
      *) export REMOTE_REPO="$repo" ;;
    esac
  fi

  [ "$agent" != grok ] || require_grok_host "$environment" "$placed_host"

  usage_gate_check "$agent" "$model" "$title" "$environment" \
    || { unrecord_placed_claim; echo "worker-startup: refused by the usage gate (provider=$agent)" >&2; exit 3; }

  # Dispatch point for team-audit-metrics.ts stage times (issue<TAB>dispatched_at<TAB>owner/repo<TAB>role, #1839); never blocks
  # a start. Older files keep their 3 column header and rows; readers take both.
  dispatch_log=${TEAM_AUDIT_DISPATCHES:-$agent_state_dir/team-dispatches.tsv}
  [ -s "$dispatch_log" ] || printf 'issue\tdispatched_at\trepo\trole\n' 2>/dev/null >"$dispatch_log" || true
  local ref ref_issue ref_repo dir origin
  ref=$(grep -oE 'Refs ([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#[0-9]+' "$spec" | head -1 | sed 's/^Refs //') || true
  ref_issue=${ref##*#}
  ref_repo=${ref%%#*}
  if [ -z "$ref_repo" ]; then
    dir=${wt:-}
    if [ -z "$dir" ]; then
      case "$repo" in
        id:*) dir=$("$orca" repo list --json 2>/dev/null | jq -r --arg id "${repo#id:}" '.result.repos[]? | select(.id == $id) | .path // empty' 2>/dev/null | head -1) || dir= ;;
        path:*) dir=${repo#path:} ;;
        /*|.*|~*) dir=$repo ;;
        */*) ref_repo=$repo ;;
        *) dir=$repo ;;
      esac
    fi
    if [ -z "$ref_repo" ] && [ -n "$dir" ]; then
      origin=$(git -C "$dir" config --get remote.origin.url 2>/dev/null) || origin=
      # Only remote URLs (git@host:o/r, scheme://host/o/r) name a repo; a local path origin does not.
      ref_repo=$(printf '%s' "$origin" | sed -nE 's#^(git@[^:/]+:|[A-Za-z+]+://[^/]+/)([^/]+/[^/]+)$#\2#p; ' | sed -E 's#\.git$##')
    fi
  fi
  [ -z "$ref_issue" ] || printf '%s\t%s\t%s\t%s\n' "$ref_issue" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$ref_repo" "$(role_from_title "$title")" \
    2>/dev/null >>"$dispatch_log" || true

  if [ "$agent" = cursor ]; then
    [ -z "${PR_START_BRANCH:-}" ] || die "--pr starts the worker on the pull request branch; a cursor start does not take --pr"
    # Placement's remote repo selector is the one Cursor must create. The caller's local id is not on that host.
    cursor_repo=$repo
    if [ -n "${WORKER_STARTUP_PLACED_REPO:-}" ]; then
      cursor_repo=$WORKER_STARTUP_PLACED_REPO
    fi
    claim_issue "$spec" "$title" "${claim_repo_sel:-$repo}" "$wt"
    run_captured bash "$here/start-cursor-worker.sh" --run "$run" --spec "$spec" --title "$title" --model "$model" \
      --from "$from" ${environment:+--on "$environment"} \
      ${wt:+--worktree-path "$wt"} ${name:+--name "$name"} ${cursor_repo:+--repo "$cursor_repo"} ${base:+--base-branch "$base"} \
      || { cursor_rc=$?; release_claim; exit "$cursor_rc"; }
    apply_terminal_title "$title" "$start_out" "$environment"
    return 0
  fi

  created_wt=0
  if [ -z "$wt" ]; then
    [ -n "$name" ] && [ -n "$repo" ] || usage_run
    case "$repo" in
      id:*|path:*) repo_selector=$repo ;;
      *) if [[ ! -e "$repo" && "$repo" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
           repo_selector="id:$repo" # A bare Orca repo id, not a folder (#2474).
         else
           apply_owner_repo "$repo"
         fi ;;
    esac
    if [ -n "${WORKER_STARTUP_PLACED_REPO:-}" ]; then
      repo_selector=$WORKER_STARTUP_PLACED_REPO
    fi
    repo_selector=$(pr_review_gates_canonicalize_repo "$repo_selector")
    if [ -n "${PR_START_BRANCH:-}" ]; then
      refuse_pr_branch_in_use "$run" "$PR_START_NUMBER" "$PR_START_BRANCH" "$environment"
      if [ -n "$environment" ]; then
        fetch_pr_branch_on_host "$environment" "$repo_selector" "$PR_START_BRANCH" "$PR_START_NUMBER"
      else
        local pr_local_dir=${PR_GIT_DIR:-}
        if [ -z "$pr_local_dir" ] && [[ "$repo_selector" == path:* ]]; then
          pr_local_dir=${repo_selector#path:}
        elif [ -z "$pr_local_dir" ] && [ -n "${target_repo_dir:-}" ]; then
          pr_local_dir=$target_repo_dir
        fi
        if [ -n "$pr_local_dir" ]; then
          git -C "$pr_local_dir" fetch --quiet origin "$PR_START_BRANCH" \
            || die "cannot fetch origin/$PR_START_BRANCH for PR #$PR_START_NUMBER"
          check_pr_branch_ancestry "$pr_local_dir" "$PR_START_BRANCH" "$PR_START_NUMBER"
        fi
      fi
      base="origin/$PR_START_BRANCH"
    elif [ -z "$base" ] && [ -z "$environment" ] && [[ "$repo_selector" == path:* ]]; then
      base=$(git -C "${repo_selector#path:}" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
    fi
    create_args=(--name "$name" --repo "$repo_selector")
    [ -z "${PR_START_BRANCH:-}" ] || create_args+=(--branch "$PR_START_BRANCH")
    [ -z "$base" ] || create_args+=(--base-branch "$base")
    # `Setup: none` briefs never run bun/node: skip the install hook, keep the fresh-main fast-forward.
    # On a remote host the same git-only step runs there in a terminal, before the worker starts.
    setup_mode=run
    if grep -q '^Setup: none' "$spec"; then setup_mode=skip; fi
    create_args+=(--setup "$setup_mode" --json)
    [ -z "$environment" ] || create_args+=(--environment "$environment")
    result=$("$orca" worktree create "${create_args[@]}") || {
      status=$?
      printf 'orca worktree create failed (exit %s)\n%s\n' "$status" "$result" >&2
      exit "$status"
    }
    wt=$(printf '%s' "$result" | jq -r '.result.worktree.path // empty')
    wt=${wt//$'\r'/}
    wt="${wt#"${wt%%[![:space:]]*}"}"
    wt="${wt%"${wt##*[![:space:]]}"}"
    [ -z "$wt" ] || created_wt=1
  fi
  remote_git_only() { # <remote worktree path>: fetch and fast-forward there, no install
    # The terminal is an interactive shell that never exits, and a remote `terminal wait --for exit` reports
    # exitCode 0 whatever the command did (host_status_unavailable). So the command prints its own result line
    # and this reads the terminal until that line shows up.
    local term_json term_handle read_json rc="" tries=0
    term_json=$("$orca" terminal create --environment "$environment" --worktree "path:$1" --json \
      --command "cd $(printf '%q' "$1") && bash \"\$HOME/dotfiles/script/worktree-setup.sh\" --git-only; echo GIT_ONLY_RC=\$?") || return 1
    term_handle=$(printf '%s' "$term_json" | jq -r '.result.terminal.handle // empty')
    [ -n "$term_handle" ] || return 1
    while [ "$tries" -lt "${WORKER_STARTUP_GIT_ONLY_TRIES:-60}" ]; do
      read_json=$("$orca" terminal read --environment "$environment" --terminal "$term_handle" --json 2>/dev/null) || read_json=""
      rc=$(printf '%s' "$read_json" | jq -r '[.result.terminal.tail[]? | capture("^GIT_ONLY_RC=(?<rc>[0-9]+)$").rc] | first // empty' 2>/dev/null)
      [ -z "$rc" ] || break
      tries=$((tries + 1))
      sleep 2
    done
    "$orca" terminal close --environment "$environment" --terminal "$term_handle" --json >/dev/null 2>&1 || true
    [ "$rc" = 0 ]
  }
  remote_install_agent_hooks() { # <remote worktree path>: the same hooks, installed by the remote copy of this script (#1940)
    local term_json term_handle read_json rc="" tries=0
    term_json=$("$orca" terminal create --environment "$environment" --worktree "path:$1" --json \
      --command "bash \"\$HOME/dotfiles/script/worker-startup.sh\" --install-agent-hooks $(printf '%q' "$1"); echo HOOKS_RC=\$?") || return 1
    term_handle=$(printf '%s' "$term_json" | jq -r '.result.terminal.handle // empty')
    [ -n "$term_handle" ] || return 1
    while [ "$tries" -lt "${WORKER_STARTUP_GIT_ONLY_TRIES:-60}" ]; do
      read_json=$("$orca" terminal read --environment "$environment" --terminal "$term_handle" --json 2>/dev/null) || read_json=""
      rc=$(printf '%s' "$read_json" | jq -r '[.result.terminal.tail[]? | capture("^HOOKS_RC=(?<rc>[0-9]+)$").rc] | first // empty' 2>/dev/null)
      [ -z "$rc" ] || break
      tries=$((tries + 1))
      sleep 2
    done
    "$orca" terminal close --environment "$environment" --terminal "$term_handle" --json >/dev/null 2>&1 || true
    [ "$rc" = 0 ]
  }
  grok_trust_worktree() { # <worktree path>: Grok blocks on its folder-trust question in a new worktree (#1312)
    bash "$here/grok-trust.sh" "$1" >&2
  }

  # A failed start removes the worktree this run created, so a retry does not leave a -2, -3 copy behind.
  start_failed() { # <exit code> [last stderr line]
    local ec=$1 last=${2:-} rm_args
    unrecord_placed_claim
    if [ "$created_wt" = 1 ]; then
      rm_args=(worktree rm --worktree "path:$wt" --force)
      [ -z "$environment" ] || rm_args+=(--environment "$environment")
      "$orca" "${rm_args[@]}" >/dev/null 2>&1 || echo "worker-startup: could not remove the worktree $wt after a failed start" >&2
    fi
    release_claim
    [ -z "$last" ] || echo "$last" >&2 # last, so fleet watch reads it as the reason (_start_reason)
    exit "$ec"
  }
  # A signed out antigravity start that may not swap undoes itself in this one call and exits, so fleet watch changes nothing:
  # an issue start with WORKER_STARTUP_AGY_SIGNIN=exit exits 10 (#1832), a verifier exits 4 (#1966). agy_host_rule marked the host
  # first. Order: stop, release on the remote host, release here, then start_failed (labels back, worktree removed, placement
  # unrecorded). Each call has its own ||.
  agy_signin_hold() { # <worker-start json> <exit code> <mark: notify|known|empty>
    local host dispatch
    host=$(agy_host_label "$environment")
    dispatch=$(jq -r '.result.dispatchId // empty' <<<"$1" 2>/dev/null || true)
    agy_stop_dispatch "$dispatch" "$environment"
    if [ -n "$environment" ]; then
      "$orca" orchestration worker-release --dispatch "$dispatch" --environment "$environment" >/dev/null 2>&1 \
        || echo "worker-startup: could not release $dispatch on $environment after the agy sign-in screen" >&2
    fi
    "$orca" orchestration worker-release --dispatch "$dispatch" >/dev/null 2>&1 \
      || echo "worker-startup: could not release $dispatch after the agy sign-in screen" >&2
    start_failed "$2" "agy-signin: host=$host ${3:-unmarked}"
  }
  case "$wt" in /*) ;; *) die "worktree path must be absolute" ;; esac
  if is_other_host "$environment"; then
    check_disk_space_preflight "$wt" "$environment" || start_failed "$?"
  fi
  if [ -n "${PR_START_BRANCH:-}" ]; then
    set_pr_upstream "$wt" "$PR_START_BRANCH" "$environment"
  elif [ -z "$environment" ] && [ "$start_role" != muggle ]; then
    check_worktree_branch_ancestry "$wt"
  fi
  if [ "${setup_mode:-}" = skip ]; then
    if [ -z "$environment" ]; then
      (cd "$wt" && bash "$here/worktree-setup.sh" --git-only) || { echo "worker-startup: git-only setup failed in $wt" >&2; start_failed 1; }
    else
      remote_git_only "$wt" || { echo "worker-startup: git-only setup failed in $wt on $environment" >&2; start_failed 1; }
    fi
  fi
  # The lockfile check for this worktree: a link whose lockfile or schema changed moves to its new key's entry (#2217).
  # A Setup: none brief never runs bun, also on an existing worktree (--worktree-path), where setup_mode is unset.
  if [ -z "$environment" ] && ! grep -q '^Setup: none' "$spec"; then
    local lock_path
    while IFS= read -r lock_path; do
      nm_store_link "$(dirname "$lock_path")" \
        || { echo "worker-startup: node_modules store link failed in $(dirname "$lock_path")" >&2; start_failed 1; }
    done < <(lockfile_paths "$wt")
    ensure_worktree_postinstall "$wt" || start_failed 1
  fi

  local brief
  brief=$(cat "$spec")
  pr_review_gates_launch_record_worktree "$wt" "$agent" "$model"
  [ "$start_role" != muggle ] || muggle_scratch_setup "$wt" "$agent" "$environment" "$spec" "$muggle_walk_id"
  case "$agent:$start_role" in
    *:muggle) ;; # a scratch folder has no git hooks to install
    antigravity:*|grok:*)
      if [ -z "$environment" ]; then
        install_agent_hooks "$wt" || echo "worker-startup: WARNING: git hooks not installed in $wt" >&2
      else
        remote_install_agent_hooks "$wt" || echo "worker-startup: WARNING: git hooks not installed in $wt on $environment" >&2
      fi
      ;;
  esac
  board_status_set "path:$wt" in-progress "$environment"
  board_display_name_set "path:$wt" "$title" "$environment"
  # A start that failed after Orca created its dispatch (the brief submit, #10098) did start: a retry would make a second
  # worker. So a failed start whose dispatch is live in this worktree prints the dispatch and exits 0 (#1839).
  # Only a dispatch that was not already in the worktree counts: a reused worktree may hold an older live worker.
  wt_dispatches() { # prints the live dispatch ids whose workspace is this worktree
    local workers
    workers=$("$orca" orchestration worker-list --run "$run" --include-remote --json 2>/dev/null) || return 0
    jq -r --arg wt "$wt" '(.result.workers // .workers // [])[]
        | select(((.dispatchStatus // .workerState // .state // "") | ascii_downcase | test("^(completed|succeeded|failed|stopped|cancelled|abandoned|released|rejected)$")) | not)
        | select((.liveness // "live" | tostring) | test("^(exited|sleep|settled)$") | not)
        | select((.terminalState // "active") | test("^(released|release_unknown)$") | not)
        | select((.workspace // "") | endswith("::" + $wt) or . == $wt) | .dispatchId // empty' <<<"$workers" 2>/dev/null || true
  }
  local pre_dispatches=''
  [ "$created_wt" = 1 ] || pre_dispatches=$(wt_dispatches)
  started_despite_failure() { # <exit code>
    local ec=$1 dispatch
    dispatch=$(jq -r '.result.dispatchId // empty' <<<"$start_out" 2>/dev/null || true)
    if [ -z "$dispatch" ]; then
      dispatch=$(wt_dispatches | grep -vxF -e "${pre_dispatches:-^none^}" | head -1 || true)
    fi
    [ -n "$dispatch" ] || return 1
    echo "worker-startup: dispatch $dispatch exists although a later start step failed (exit $ec); not starting again" >&2
    printf '%s\n' "$dispatch"
    claim_at_risk= # the worker runs, so its claim stays
    exit 0
  }
  local backup_attempted=0
  run_agent_worker_once() { # <use_retry: yes|no>; runs worker-start for the current agent, model and brief
    local use_retry=$1 ec=0 b_dispatch=''
    local -a pick_flags=() cmd=()
    [ "$agent/$model" != "$effort_for" ] || pick_flags=(${effort_args[@]+"${effort_args[@]}"})
    if [ "$agent" = grok ] && [ -z "$environment" ]; then
      grok_trust_worktree "$wt" || { echo "worker-startup: could not pre-trust $wt for grok (#1312)" >&2; start_failed 1; }
    fi
    if [ "$agent" = claude ]; then
      claude_settings_ready "$environment" "$wt" || start_failed "$?"
    fi
    if [ -n "$environment" ]; then
      cmd=(bash "$here/start-remote-worker.sh" --run "$run" --spec "$brief" --agent "$agent" --model "$model" ${pick_flags[@]+"${pick_flags[@]}"} \
        --on "$environment" --worktree "path:$wt" --task-title "$title" --from "$from" --json)
    else
      cmd=(pr_review_gates_orchestration_worker_start "$agent" "$model" "$wt" -- \
        --run "$run" --spec "$brief" --agent "$agent" --model "$model" ${pick_flags[@]+"${pick_flags[@]}"} \
        --worktree "path:$wt" --task-title "$title" --from "$from")
    fi
    if [ "$use_retry" = yes ]; then
      start_with_startup_retry "${cmd[@]}" || ec=$?
    else
      STARTUP_FAILURE_KIND=''
      run_captured "${cmd[@]}" || ec=$?
      if [ "$ec" -eq 0 ]; then
        b_dispatch=$(jq -r '.result.dispatchId // empty' <<<"$start_out" 2>/dev/null || true)
        if [ -n "$b_dispatch" ] && startup_exit_failure "$b_dispatch"; then
          "$orca" orchestration worker-release --dispatch "$b_dispatch" ${environment:+--environment "$environment"} >/dev/null 2>&1 \
            || echo "worker-startup: could not release $b_dispatch after backup startup failure" >&2
          start_out=''
          ec=1
        fi
      fi
    fi
    return "$ec"
  }
  start_agent_worker() { # starts the worker for the current agent, model and brief; fails over once on agent_not_in_foreground (#3218)
    local ec=0 pick_rc=0 failed_pair=''
    run_agent_worker_once yes || ec=$?
    [ "$ec" -ne 0 ] || return 0
    started_despite_failure "$ec" || true # never start a backup or remove the worktree when a live dispatch already exists
    if [ "$STARTUP_FAILURE_KIND" = agent_not_in_foreground ] && [ "$backup_attempted" -eq 0 ] && [ -z "$route_override" ]; then
      backup_attempted=1
      failed_pair="$agent:$model"
      pick_backup_model failed "$failed_pair" "$placed_host" "$orig_spec" "$title" || pick_rc=$?
      if [ "$pick_rc" -ne 0 ]; then
        echo "worker-startup: $failed_pair failed with agent_not_in_foreground after retry and no backup provider/model is available (pick exit $pick_rc)" >&2
        start_failed "$pick_rc"
      fi
      if [ "$agent" = grok ] && ! (require_grok_host "$environment" "$placed_host"); then
        start_failed 3
      fi
      usage_gate_check "$agent" "$model" "$title" "$environment" \
        || { echo "worker-startup: backup $agent/$model refused by the usage gate" >&2; start_failed 3; }
      echo "worker-startup: $failed_pair failed with agent_not_in_foreground after retry; failing over to $agent/$model" >&2
      spec=$(build_brief_spec "$orig_spec" "$run" "$title" "$agent" "$model") || start_failed "$?"
      brief=$(cat "$spec")
      pr_review_gates_launch_record_worktree "$wt" "$agent" "$model"
      case "$agent:$start_role" in
        *:muggle) ;;
        antigravity:*|grok:*)
          if [ -z "$environment" ]; then
            install_agent_hooks "$wt" || echo "worker-startup: WARNING: git hooks not installed in $wt" >&2
          else
            remote_install_agent_hooks "$wt" || echo "worker-startup: WARNING: git hooks not installed in $wt on $environment" >&2
          fi
          ;;
      esac
      ec=0
      run_agent_worker_once no || ec=$?
      [ "$ec" -ne 0 ] || return 0
    fi
    started_despite_failure "$ec" || start_failed "$ec"
  }
  claim_issue "$spec" "$title" "${claim_repo_sel:-$repo}" "$wt"
  install_start_error_wrapper
  start_agent_worker
  release_startup_lock # Orca returned the dispatch: later steps (agy screen) may wait, and refuse_live_duplicate now sees this worker
  local agy_ec=0 rule_ec=0
  surface_antigravity_screen "$agent" "$start_out" "$environment" nostop || agy_ec=$?
  if [ "$agy_ec" -eq "$AGY_SIGNIN_EXIT" ]; then
    agy_host_rule after "$(agy_host_label "$environment")" "$orig_spec" "$title" || rule_ec=$?
    [ "$rule_ec" -eq 0 ] || agy_signin_hold "$start_out" "$rule_ec" "$AGY_RULE_MARK"
    acquire_startup_lock "$title" "$repo" "${wt:-$name}" # the fallback starts a second dispatch, so it holds the lock again
    agy_stop_dispatch "$(jq -r '.result.dispatchId // empty' <<<"$start_out" 2>/dev/null || true)" "$environment"
    usage_gate_check "$agent" "$model" "$title" "$environment" \
      || { echo "worker-startup: refused by the usage gate" >&2; start_failed 3; }
    spec=$(build_brief_spec "$orig_spec" "$run" "$title" "$agent" "$model") || start_failed "$?"
    brief=$(cat "$spec")
    pr_review_gates_launch_record_worktree "$wt" "$agent" "$model"
    backup_attempted=1
    start_agent_worker
    release_startup_lock
  elif [ "$agy_ec" -ne 0 ]; then
    release_claim
    exit "$agy_ec"
  fi
  local claude_ec=0
  claude_prompt_check "$agent" "$start_out" "$environment" || claude_ec=$?
  [ "$claude_ec" -eq 0 ] || start_failed "$claude_ec" "$(claude_prompt_line "$environment")"
  apply_terminal_title "$title" "$start_out" "$environment"
  # Only a worktree this start created: a reused one may hold terminals that are not ours.
  [ "$created_wt" != 1 ] || close_extra_terminals "$start_out" "$wt" "$environment"
  return 0
}

# The close helper for a PR after two failed Reviews (#1839, owner Q5 A, #3334): close it with the lesson comment, then move
# every issue its body Closes, Fixes or Resolves (not a Refs parent) to needs-triage through issue_state.py.
close_after_fails() { # --repo owner/name --pr N --comment-file FILE
  local repo='' pr='' comment='' body ref num irepo target_repo state_script rc=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo|--pr|--comment-file)
        [ $# -ge 2 ] || die "$1 needs a value"
        case "$1" in --repo) repo=$2 ;; --pr) pr=$2 ;; --comment-file) comment=$2 ;; esac
        shift 2 ;;
      *) die "usage: worker-startup.sh --close-after-fails --repo owner/name --pr N --comment-file FILE" ;;
    esac
  done
  [ -n "$repo" ] && [ -n "$pr" ] && [ -f "$comment" ] \
    || die "usage: worker-startup.sh --close-after-fails --repo owner/name --pr N --comment-file FILE"
  local pr_json
  pr_json=$(gh_rest get-pull --repo "$repo" --number "$pr" 2>/dev/null) || die "cannot read PR #$pr in $repo"
  body=$(jq -r '.body // ""' <<<"$pr_json" 2>/dev/null) || die "cannot read PR #$pr in $repo"
  gh pr close "$pr" -R "$repo" --comment "$(cat "$comment")" >/dev/null || die "cannot close PR #$pr in $repo"
  state_script=$(issue_state_script)
  while read -r ref; do
    [ -n "$ref" ] || continue
    num=${ref##*#}
    irepo=${ref%%#*}
    target_repo=${irepo:-$repo}
    if ISSUE_STATE_READER=rest "$python3" "$state_script" move --repo "$target_repo" --issue "$num" \
        --to needs-triage --actor cron --reason "PR #$pr closed after two FAILs" --apply >/dev/null; then
      echo "worker-startup: $target_repo#$num relabeled needs-triage"
    else
      echo "worker-startup: could not relabel $target_repo#$num needs-triage" >&2
      rc=1
    fi
  done < <(grep -oiE '(close[sd]?|fix(e[sd])?|resolve[sd]?):?[[:space:]]+([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#[0-9]+' <<<"$body" \
    | sed -E 's/^[A-Za-z]+:?[[:space:]]+//' | sort -u)
  return "$rc"
}

# Antigravity and Grok load none of the Claude PreToolUse guards (#1940). Their worktree gets git hooks that refuse
# what the guards refuse, at commit time: an Owner-approved: trailer (only the coordinator adds one, after an owner yes)
# and a secret path. Hooks already in effect (core.hooksPath or the repo hooks dir) still run after these.
install_agent_hooks() { # <absolute worktree>
  local wt=$1 gitdir prior dir hook
  [ -d "$wt" ] || { echo "install-agent-hooks: no such worktree: $wt" >&2; return 1; }
  gitdir=$(git -C "$wt" rev-parse --absolute-git-dir) || { echo "install-agent-hooks: not a git worktree: $wt" >&2; return 1; }
  dir="$gitdir/agent-hooks"
  if [ -f "$dir/prior" ]; then
    prior=$(cat "$dir/prior")
  else
    prior=$(git -C "$wt" config --get core.hooksPath 2>/dev/null || true)
    case "$prior" in
      '') prior=$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)/hooks ;;
      /*) ;;
      *) prior=$(git -C "$wt" rev-parse --show-toplevel)/$prior ;;
    esac
  fi
  mkdir -p "$dir"
  printf '%s\n' "$prior" >"$dir/prior"
  cp "$here/agent-hooks/guard.sh" "$dir/guard.sh"
  for hook in commit-msg pre-commit pre-push; do
    printf '#!/usr/bin/env bash\nexec bash "$(dirname "$0")/guard.sh" %s "$@"\n' "$hook" >"$dir/$hook"
    chmod +x "$dir/$hook"
  done
  chmod +x "$dir/guard.sh"
  git -C "$wt" config extensions.worktreeConfig true
  git -C "$wt" config --worktree core.hooksPath "$dir"
  echo "worker-startup: installed git hooks for a non Claude worker in $wt" >&2
}

# One line per successful start: duration_s feeds team-audit.sh --report (#1330).
log_startup_duration() { # <run id> <seconds>
  local line
  line="worker-startup run=$1 duration_s=$2"
  echo "$line" >&2
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$line" >>"$state_dir/durations.log" 2>/dev/null || true
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
    --host-check)
      host_check
      ;;
    --pick-host-only)
      shift
      pick_host_only "$@"
      ;;
    --run)
      startup_began=$SECONDS
      startup_rc=0
      run_mode "$@" || startup_rc=$?
      [ "$startup_rc" -ne 0 ] || log_startup_duration "${2:-}" "$((SECONDS - startup_began))"
      exit "$startup_rc"
      ;;
    --close-after-fails)
      shift
      close_after_fails "$@"
      ;;
    --install-agent-hooks)
      install_agent_hooks "${2:-}"
      ;;
    -h|--help)
      echo "Usage: worker-startup.sh --host-check | --run ..." >&2
      exit 0
      ;;
    *)
      echo "usage: worker-startup.sh --host-check | --run ..." >&2
      exit 2
      ;;
  esac
fi
