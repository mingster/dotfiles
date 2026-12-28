#!/usr/bin/env bash
# Fast-forward the main checkout of the state dir and each configured repo on this host and every fleet host.
# Reads config from $AGENT_STATE_DIR/{fleet-pull.json,fleet-config.json} (default ~/agent-state),
# falling back to script/fleet-pull.config.json only if that is missing.
# Dirty main checkouts with no open-file holder are rescued to ~/.local/state/agent-team/agent-state-untracked-<date>/<repo>/
# and reset cleanly to origin/main (keeping gitignored files intact).
# Exits non-zero and names the host and repo for a held-open, rescue-failed, behind-after-pull, diverged or unreachable checkout.
set -u
usage() {
  cat <<'USAGE'
Usage: fleet-pull.sh [--host <name>] [--fix-display] [--help]
Pulls the state dir and each configured repo on this host and every fleet host.
An agent host checkout is reset hard to origin/main. There is no dry run mode.
--host <name>  Pull only that host: a name in the config's hosts list, or local for this host. Skips the secrets push.
               A name not in the config exits 2 and pulls nothing.
--fix-display  Before the display check, set the four Claude display keys to the fleet value in
               ~/.claude/settings.json and every Orca profile settings.json (python3, atomic, symlinks skipped).
USAGE
}
fix_display=0
only_host=
while [ $# -gt 0 ]; do
  case "$1" in
    --fix-display) fix_display=1; shift ;;
    --host)
      [ -n "${2:-}" ] || { echo 'fleet-pull: --host needs a host name' >&2; usage >&2; exit 2; }
      [ -z "$only_host" ] || { echo 'fleet-pull: --host given twice' >&2; usage >&2; exit 2; }
      only_host=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "fleet-pull: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done
pulls_local() { [ -z "$only_host" ] || [ "$only_host" = local ]; }
here=$(cd "$(dirname "$0")" && pwd)
state_dir=${AGENT_STATE_DIR:-$HOME/agent-state}
command -v jq >/dev/null || { echo 'fleet-pull requires jq' >&2; exit 1; }

# shellcheck disable=SC2016
remote='
# A non-login ssh has a bare PATH, so add both Homebrew prefixes (Apple silicon, Intel) to find jq (#1648)
PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:/usr/sbin"
host_label=$1
agent_host=$2
fix_display=$3
parent_pid=$4
shift 4
rc=0
held_reason=""
rescue_dir=""
rescue_err=""
resolve_lsof_bin() {
  if [ -n "${FLEET_PULL_LSOF:-}" ]; then
    [ -x "$FLEET_PULL_LSOF" ] && { printf "%s\n" "$FLEET_PULL_LSOF"; return 0; }
    command -v "$FLEET_PULL_LSOF" 2>/dev/null && return 0
    return 1
  fi
  command -v lsof 2>/dev/null && return 0
  [ -x /usr/sbin/lsof ] && { printf "%s\n" /usr/sbin/lsof; return 0; }
  [ -x /usr/bin/lsof ] && { printf "%s\n" /usr/bin/lsof; return 0; }
  return 1
}
# Returns 0 when the checkout is held open or cannot be verified (fail closed), 1 when verified free.
checkout_held_open() {
  local d=$1 a b skip2="" bin errf snap lrc=0
  held_reason=""
  if ! bin=$(resolve_lsof_bin); then
    held_reason="lsof unavailable"
    return 0
  fi
  errf=$(mktemp 2>/dev/null) || { held_reason="lsof failed"; return 0; }
  snap=$(cd / && "$bin" -w -nP -Fn 2>"$errf") || lrc=$?
  if [ "$lrc" -gt 1 ] || [ -s "$errf" ] || [ -z "$snap" ]; then
    rm -f "$errf"
    held_reason="lsof failed"
    return 0
  fi
  rm -f "$errf"
  a=${d%/}; [ -n "$a" ] || a=/
  b=$(cd -P "$d" 2>/dev/null && pwd || true)
  b=${b%/}
  [ "$parent_pid" = 0 ] || skip2=$parent_pid
  if WANT_A="$a" WANT_B="$b" SKIP_PID1="$$" SKIP_PID2="$skip2" awk "
    BEGIN { a = ENVIRON[\"WANT_A\"]; b = ENVIRON[\"WANT_B\"]; s1 = ENVIRON[\"SKIP_PID1\"]; s2 = ENVIRON[\"SKIP_PID2\"]; pid = \"\"; found = 0 }
    substr(\$0, 1, 1) == \"p\" { pid = substr(\$0, 2); next }
    substr(\$0, 1, 1) == \"n\" {
      if ((s1 != \"\" && pid == s1) || (s2 != \"\" && pid == s2)) next
      n = substr(\$0, 2)
      if (n == a || index(n, a \"/\") == 1 || (b != \"\" && (n == b || index(n, b \"/\") == 1))) { found = 1; exit }
    }
    END { exit !found }
  " <<<"$snap"; then
    held_reason="held open by a running process"
    return 0
  fi
  return 1
}
# Returns 0 when origin/main adds a path that currently exists on disk as a gitignored file (fail closed).
ignored_collides_with_origin() {
  local d=$1 added p
  added=$(git -C "$d" -c core.quotePath=false diff --name-only --diff-filter=A HEAD..origin/main 2>/dev/null || true)
  [ -n "$added" ] || return 1
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if [ -e "$d/$p" ] || [ -L "$d/$p" ]; then
      if git -C "$d" check-ignore -q -- "$p" 2>/dev/null; then
        return 0
      fi
    fi
  done <<<"$added"
  return 1
}
# Saves tracked diffs (git diff HEAD) and untracked non-ignored files into
# ~/.local/state/agent-team/agent-state-untracked-<date>/<repo>/ before any reset (#3153).
rescue_dirty_checkout() {
  local d=$1 clean_d repo_name state_root day_dir base_dir ts idx tracked untracked rel src dst parent
  rescue_dir=""
  rescue_err=""
  clean_d=${d%/}
  repo_name=$(basename "$clean_d" 2>/dev/null || true)
  case "$repo_name" in
    ""|"."|".."|*/*) rescue_err="invalid repo name"; return 1 ;;
  esac
  state_root=${FLEET_PULL_STATE_DIR:-$HOME/.local/state/agent-team}
  day_dir="$state_root/agent-state-untracked-$(date +%Y-%m-%d)"
  base_dir="$day_dir/$repo_name"
  if [ -L "$state_root" ] || { [ -e "$state_root" ] && [ ! -d "$state_root" ]; }; then
    rescue_err="invalid state dir $state_root"; return 1
  fi
  if [ -L "$day_dir" ] || { [ -e "$day_dir" ] && [ ! -d "$day_dir" ]; }; then
    rescue_err="invalid rescue day dir $day_dir"; return 1
  fi
  if [ -L "$base_dir" ] || { [ -e "$base_dir" ] && [ ! -d "$base_dir" ]; }; then
    rescue_err="invalid rescue dir $base_dir"; return 1
  fi
  if [ ! -e "$base_dir" ]; then
    rescue_dir="$base_dir"
  else
    ts=$(date +%H%M%S)
    rescue_dir="$base_dir/run-$ts-$$"
    idx=1
    while [ -e "$rescue_dir" ] || [ -L "$rescue_dir" ]; do
      rescue_dir="$base_dir/run-$ts-$$-$idx"
      idx=$((idx + 1))
    done
  fi
  mkdir -p -- "$rescue_dir" 2>/dev/null || { rescue_err="cannot create $rescue_dir"; return 1; }
  if ! tracked=$(git -C "$d" status --porcelain --untracked-files=no 2>/dev/null); then
    rescue_err="git status failed"; return 1
  fi
  if [ -n "$tracked" ]; then
    if ! git -C "$d" diff --binary HEAD >"$rescue_dir/tracked.patch.tmp" 2>/dev/null \
      || ! mv -f -- "$rescue_dir/tracked.patch.tmp" "$rescue_dir/tracked.patch" 2>/dev/null; then
      rm -f -- "$rescue_dir/tracked.patch.tmp" 2>/dev/null || true
      rescue_err="saving tracked diff failed"
      return 1
    fi
    if ! git -C "$d" diff --cached --quiet HEAD 2>/dev/null; then
      if ! git -C "$d" diff --binary --cached HEAD >"$rescue_dir/staged.patch.tmp" 2>/dev/null \
        || ! mv -f -- "$rescue_dir/staged.patch.tmp" "$rescue_dir/staged.patch" 2>/dev/null; then
        rm -f -- "$rescue_dir/staged.patch.tmp" 2>/dev/null || true
        rescue_err="saving staged diff failed"
        return 1
      fi
    fi
  fi
  if ! untracked=$(git -C "$d" -c core.quotePath=false ls-files --others --exclude-standard 2>/dev/null); then
    rescue_err="listing untracked files failed"; return 1
  fi
  if [ -n "$untracked" ]; then
    while IFS= read -r rel; do
      rel=${rel%/}
      [ -n "$rel" ] || continue
      case "/$rel/" in
        /\"*|//*|*/../*) rescue_err="unsafe untracked path $rel"; return 1 ;;
      esac
      src="$d/$rel"
      dst="$rescue_dir/untracked/$rel"
      parent=$(dirname "$dst")
      if ! mkdir -p -- "$parent" 2>/dev/null; then
        rescue_err="cannot create $parent"; return 1
      fi
      if [ -d "$src" ] && [ ! -L "$src" ]; then
        if ! cp -RpP -- "$src" "$dst" 2>/dev/null; then
          rescue_err="copying untracked dir $rel failed"; return 1
        fi
      else
        if ! cp -pP -- "$src" "$dst" 2>/dev/null; then
          rescue_err="copying untracked file $rel failed"; return 1
        fi
      fi
    done <<<"$untracked"
  fi
  return 0
}
# Role files and session-start.md are rendered copies, so only agent-team.sh machine refreshes them
render_team() {
  local out
  [ -f "$1/script/agent-team.sh" ] || return 0
  out=$(DOTFILES="$1" bash "$1/script/agent-team.sh" machine 2>&1) && return 0
  echo "fail $host_label $2 (agent-team.sh machine failed: $(printf "%s\n" "$out" | tail -n 1))"
  rc=1
}
# A hook left in ~/.claude/settings.json that points at a removed dotfiles script prints an error every session (#1416)
check_hooks() {
  local out
  [ -f "$1/script/check-hook-paths.sh" ] && [ -f "$HOME/.claude/settings.json" ] || return 0
  out=$(bash "$1/script/check-hook-paths.sh" "$HOME/.claude/settings.json" 2>&1) && return 0
  printf "%s\n" "$out" | while IFS= read -r line; do echo "fail $host_label $2 ($line)"; done
  rc=1
}
# The four Claude display keys must match on every host and Orca profile, or the subagent list differs per machine (#1409)
check_display() {
  local f out
  [ -f "$1/script/check-display-settings.sh" ] || return 0
  for f in "$HOME/.claude/settings.json" "$HOME"/Library/Application\ Support/orca/claude-profiles/*/home/settings.json; do
    [ -f "$f" ] || continue
    # With --fix-display, fix first. A symlink is skipped and invalid JSON is left alone, so the check below still reports them (#1682)
    if [ "$fix_display" = 1 ] && [ -f "$1/script/fix-display-settings.sh" ]; then
      out=$(bash "$1/script/fix-display-settings.sh" "$f" 2>&1) || true
      case "$out" in "fixed "*) echo "fix  $host_label $2 (display keys set in ${f#"$HOME"/})" ;; esac
    fi
    out=$(bash "$1/script/check-display-settings.sh" "$f" 2>&1) && continue
    printf "%s\n" "$out" | while IFS= read -r line; do echo "fail $host_label $2 ($line in ${f#"$HOME"/})"; done
    rc=1
  done
}
# A detached dirty tree is left untouched: name it and the uncommitted file count (#1683).
dirty_skip() {
  local n
  n=$(git -C "$2" status --porcelain --untracked-files=no 2>/dev/null | wc -l | tr -d " ")
  echo "fleet-pull: dirty-skip $1 ($n uncommitted files)"
}
for raw in "$@"; do
  d=${raw/#\~/$HOME}
  if [ ! -e "$d/.git" ]; then
    echo "fail $host_label $raw (unreachable checkout: missing $d)"
    rc=1
    continue
  fi
  if [ "$agent_host" = 1 ] && [ "$d" != "$HOME/agent-state" ]; then
    if ! git -C "$d" fetch -q origin 2>/dev/null; then
      echo "fail $host_label $raw (unreachable origin on fetch)"
      rc=1
      continue
    fi
    b=$(git -C "$d" branch --show-current 2>/dev/null || true)
    if ! dirty=$(git -C "$d" status --porcelain 2>/dev/null); then
      echo "fail $host_label $raw (git status failed)"
      rc=1
      continue
    fi
    ahead=$(git -C "$d" rev-list --count origin/main..HEAD 2>/dev/null || echo 0)
    reset_note=""
    if [ "$b" != main ] || [ -n "$dirty" ] || [ "${ahead:-0}" != 0 ]; then
      if checkout_held_open "$d"; then
        echo "fail $host_label $raw (held open: $held_reason)"
        rc=1
        continue
      fi
      if ignored_collides_with_origin "$d"; then
        echo "fail $host_label $raw (ignored file collides with origin/main)"
        rc=1
        continue
      fi
      if [ -n "$dirty" ]; then
        if ! rescue_dirty_checkout "$d"; then
          echo "fail $host_label $raw (dirty: rescue failed: $rescue_err)"
          rc=1
          continue
        fi
        echo "fleet-pull: rescued $raw to $rescue_dir"
      fi
      reset_note=" (reset)"
    fi
    # Clean before resetting so any pre-reset gitignored files stay untouched if .gitignore changes.
    if ! git -C "$d" clean -fd -q >/dev/null 2>&1 \
      || ! (git -C "$d" checkout -f -q main 2>/dev/null || git -C "$d" checkout -f -q -b main origin/main 2>/dev/null) \
      || ! git -C "$d" reset -q --hard origin/main >/dev/null 2>&1; then
      echo "fail $host_label $raw (reset to origin/main failed)"
      rc=1
      continue
    fi
    echo "ok   $host_label $d $(git -C "$d" rev-parse --short HEAD)$reset_note"
    render_team "$d" "$raw"
    check_hooks "$d" "$raw"
    check_display "$d" "$raw"
    continue
  fi
  b=$(git -C "$d" branch --show-current 2>/dev/null || true)
  if [ -z "$b" ]; then
    # A detached HEAD on origin/main history with a clean tree goes back to main. Local commits or a dirty tree stay a fail (#1683)
    if ! git -C "$d" fetch -q origin 2>/dev/null; then
      echo "fail $host_label $raw (unreachable origin on fetch)"
      rc=1
      continue
    fi
    if [ -n "$(git -C "$d" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
      dirty_skip "$raw" "$d"
      echo "fail $host_label $raw (not on main: detached and dirty)"
      rc=1
      continue
    fi
    if ! git -C "$d" merge-base --is-ancestor HEAD origin/main 2>/dev/null; then
      echo "fail $host_label $raw (not on main: detached, HEAD is not on origin/main)"
      rc=1
      continue
    fi
    if git -C "$d" rev-parse -q --verify refs/heads/main >/dev/null \
      && ! git -C "$d" merge-base --is-ancestor main origin/main 2>/dev/null; then
      echo "fail $host_label $raw (not on main: detached, local main has commits not on origin/main)"
      rc=1
      continue
    fi
    if ! git -C "$d" checkout -q -B main HEAD >/dev/null 2>&1; then
      echo "fail $host_label $raw (not on main: detached, switch to main failed)"
      rc=1
      continue
    fi
    echo "fix  $host_label $raw (detached HEAD on origin/main history, switched to main)"
    b=main
  fi
  if [ "$b" != main ]; then
    echo "fail $host_label $raw (not on main: $b)"
    rc=1
    continue
  fi
  if ! dirty_all=$(git -C "$d" status --porcelain 2>/dev/null); then
    echo "fail $host_label $raw (git status failed)"
    rc=1
    continue
  fi
  if ! dirty_tracked=$(git -C "$d" status --porcelain --untracked-files=no 2>/dev/null); then
    echo "fail $host_label $raw (git status failed)"
    rc=1
    continue
  fi
  if ! git -C "$d" fetch -q origin 2>/dev/null; then
    echo "fail $host_label $raw (unreachable origin on fetch)"
    rc=1
    continue
  fi
  is_state_repo=0
  state_cmp=${AGENT_STATE_DIR:-$HOME/agent-state}
  state_cmp=${state_cmp%/}
  if [ "${d%/}" = "$state_cmp" ] || [ "${d%/}" = "$HOME/agent-state" ]; then
    is_state_repo=1
  fi
  needs_rescue_reset=0
  if [ -n "$dirty_tracked" ]; then
    needs_rescue_reset=1
  elif [ -n "$dirty_all" ] && [ "$is_state_repo" = 0 ]; then
    needs_rescue_reset=1
  fi
  reset_note=""
  if [ "$needs_rescue_reset" = 0 ]; then
    if ! git -C "$d" merge --ff-only -q origin/main >/dev/null 2>&1; then
      if [ -n "$dirty_all" ] && [ "$is_state_repo" = 1 ]; then
        needs_rescue_reset=1
      else
        echo "fail $host_label $raw (diverged: not fast-forward)"
        rc=1
        continue
      fi
    fi
  fi
  if [ "$needs_rescue_reset" = 1 ]; then
    ahead=$(git -C "$d" rev-list --count origin/main..HEAD 2>/dev/null || echo 1)
    if [ "${ahead:-1}" != 0 ]; then
      echo "fail $host_label $raw (diverged: not fast-forward)"
      rc=1
      continue
    fi
    if checkout_held_open "$d"; then
      echo "fail $host_label $raw (dirty: $held_reason)"
      rc=1
      continue
    fi
    if ignored_collides_with_origin "$d"; then
      echo "fail $host_label $raw (dirty: ignored file collides with origin/main)"
      rc=1
      continue
    fi
    if ! rescue_dirty_checkout "$d"; then
      echo "fail $host_label $raw (dirty: rescue failed: $rescue_err)"
      rc=1
      continue
    fi
    echo "fleet-pull: rescued $raw to $rescue_dir"
    if [ "$is_state_repo" = 1 ]; then
      # Keep untracked runtime state files in ~/agent-state (such as usage-gate-pauses.json) while cleaning before reset.
      if ! git -C "$d" clean -fd -q -e usage-gate-pauses.json -e fleet-pull.json -e fleet-config.json -e .sync-ok >/dev/null 2>&1 \
        || ! git -C "$d" checkout -f -q main 2>/dev/null \
        || ! git -C "$d" reset -q --hard origin/main >/dev/null 2>&1; then
        echo "fail $host_label $raw (reset to origin/main failed; rescued to $rescue_dir)"
        rc=1
        continue
      fi
    else
      # Run git clean -fd before reset so pre-reset gitignored files stay untouched if .gitignore changes.
      if ! git -C "$d" clean -fd -q >/dev/null 2>&1 \
        || ! git -C "$d" checkout -f -q main 2>/dev/null \
        || ! git -C "$d" reset -q --hard origin/main >/dev/null 2>&1; then
        echo "fail $host_label $raw (reset to origin/main failed; rescued to $rescue_dir)"
        rc=1
        continue
      fi
    fi
    reset_note=" (rescued+reset)"
  fi
  behind=$(git -C "$d" rev-list --count HEAD..origin/main 2>/dev/null || echo 1)
  if [ "${behind:-1}" != 0 ]; then
    echo "fail $host_label $raw (behind after pull: $behind commits behind origin/main)"
    rc=1
    continue
  fi
  echo "ok   $host_label $d $(git -C "$d" rev-parse --short HEAD)$reset_note"
  if [ -f "$d/script/setup-claude-code.sh" ] && [ -f "$d/script/setup-agent-skills.sh" ]; then
    DOTFILES="$d"
    export DOTFILES
    if ! bash "$DOTFILES/script/setup-claude-code.sh" --keep-settings >/dev/null 2>&1 ||
       ! bash "$DOTFILES/script/setup-agent-skills.sh" >/dev/null 2>&1; then
      echo "fail $host_label $raw (user-level link refresh failed)"
      rc=1
      continue
    fi
    render_team "$d" "$raw"
    check_hooks "$d" "$raw"
    check_display "$d" "$raw"
  fi
done
exit "$rc"
'

status=0
! pulls_local || echo "local"
if pulls_local && [ -e "$state_dir/.git" ]; then
  bash -c "$remote" _ local 0 "$fix_display" "$$" "$state_dir" || status=1
fi

resolve_fleet_pull_config() {
  if [ -n "${FLEET_PULL_CONFIG:-}" ]; then
    printf '%s\n' "$FLEET_PULL_CONFIG"
    return
  fi
  if [ -f "$state_dir/fleet-pull.json" ]; then
    printf '%s\n' "$state_dir/fleet-pull.json"
    return
  fi
  if [ -f "$state_dir/fleet-config.json" ] && jq -e 'has("repos") or has("hosts") or has("agent_hosts")' "$state_dir/fleet-config.json" >/dev/null 2>&1; then
    printf '%s\n' "$state_dir/fleet-config.json"
    return
  fi
  if [ -f "$here/fleet-pull.config.json" ]; then
    printf '%s\n' "$here/fleet-pull.config.json"
    return
  fi
  if [ -f "$state_dir/fleet-config.json" ]; then
    printf '%s\n' "$state_dir/fleet-config.json"
    return
  fi
  printf '%s\n' "$here/fleet-pull.config.json"
}

cfg=$(resolve_fleet_pull_config)
[ -f "$cfg" ] || { echo "missing $cfg (copy fleet-pull.config.example.json)" >&2; exit 1; }
if ! pulls_local && ! jq -e --arg h "$only_host" '(.hosts // []) | index([$h])' "$cfg" >/dev/null; then
  echo "fleet-pull: unknown host: $only_host (not in the hosts list of $cfg)" >&2
  exit 2
fi

repos=()
while IFS= read -r r; do
  [ -n "$r" ] && repos+=("$r")
done < <(jq -r '(.repos // [])[]' "$cfg")

agent_hosts=()
while IFS= read -r ah; do
  [ -n "$ah" ] && agent_hosts+=("$ah")
done < <(jq -r '(.agent_hosts // [])[]' "$cfg")

is_agent_host() {
  local target=$1 ah
  for ah in ${agent_hosts[@]+"${agent_hosts[@]}"}; do
    [ "$ah" = "$target" ] && return 0
  done
  return 1
}

local_agent=0
is_agent_host local && local_agent=1
if pulls_local && [ "${#repos[@]}" -gt 0 ]; then
  bash -c "$remote" _ local "$local_agent" "$fix_display" "$$" "${repos[@]}" || status=1
fi

# The remote shell expands ~, so each host pulls its own state dir.
# shellcheck disable=SC2088
remote_state='~/agent-state'
for h in $(jq -r '(.hosts // [])[]' "$cfg"); do
  [ -n "$h" ] || continue
  [ -z "$only_host" ] || [ "$h" = "$only_host" ] || continue
  echo "$h"
  agent_flag=0
  is_agent_host "$h" && agent_flag=1
  rc=0
  out=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$h" bash -s -- "$h" "$agent_flag" "$fix_display" 0 "$remote_state" ${repos[@]+"${repos[@]}"} <<<"$remote" 2>&1) || rc=$?
  [ -n "$out" ] && printf '%s\n' "$out"
  [ "$rc" -eq 0 ] || status=1
  # ssh exits 255 when it cannot reach the host; any other failure already named its repo.
  if [ "$rc" -eq 255 ]; then
    for r in "$remote_state" ${repos[@]+"${repos[@]}"}; do echo "fail $h $r (unreachable host)"; done
  fi
done

[ -z "$only_host" ] || exit "$status"

non_git_cfg=""
if [ -n "${NON_GIT_MANIFEST:-}" ] && [ -f "$NON_GIT_MANIFEST" ]; then
  non_git_cfg=$NON_GIT_MANIFEST
elif [ -f "$state_dir/non-git-manifest.json" ]; then
  non_git_cfg="$state_dir/non-git-manifest.json"
elif [ -f "$here/non-git-manifest.local.json" ]; then
  non_git_cfg="$here/non-git-manifest.local.json"
elif [ -f "$here/non-git-manifest.json" ]; then
  non_git_cfg="$here/non-git-manifest.json"
fi

valid_fleet_host() {
  local h=$1
  [[ "$h" =~ ^[A-Za-z0-9._-]+$ ]] && [[ "$h" != -* ]]
}

host_is_local() {
  local want short_h full_h
  want=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  case "$want" in ''|local|localhost) return 0 ;; esac
  short_h=$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo "")
  full_h=$(hostname 2>/dev/null || echo "")
  [ "$want" = "$(printf '%s' "$short_h" | tr '[:upper:]' '[:lower:]')" ] \
    || [ "$want" = "$(printf '%s' "$full_h" | tr '[:upper:]' '[:lower:]')" ]
}

is_coordinator_host() {
  local coord_host
  [ -f "$state_dir/coordinator.conf" ] || return 1
  coord_host=$(awk '$1 == "coordinator" { print $2; exit }' "$state_dir/coordinator.conf" 2>/dev/null || true)
  [ -n "$coord_host" ] && host_is_local "$coord_host"
}

is_secrets_source_host() {
  local gate conf k v hosts_val=""
  gate=${SECRETS_GATE:-/opt/secrets-gate/secrets-gate}
  [ -x "$gate" ] || return 1
  conf=${SECRETS_GATE_CONF:-${gate%/*}/secrets-gate.conf}
  # When no config sits beside a test fake gate, treat this host as the source host so SECRETS_GATE tests run.
  [ -r "$conf" ] || return 0
  while IFS='=' read -r k v; do
    [ "$k" = "HOSTS" ] && hosts_val=$v
  done <"$conf"
  [ -n "${hosts_val// /}" ]
}

# Push the credential folder and helpers from the secrets-gate source host.
# On a non-source host (gate absent or HOSTS= empty in secrets-gate.conf), trigger secrets-sync.sh
# on the manifest's Tier 1 source_host over SSH (non-blocking), skipping cleanly if offline or unconfigured.
if is_secrets_source_host; then
  if [ -x "$here/secrets-sync.sh" ]; then
    "$here/secrets-sync.sh" || status=1
  fi
else
  t1_triggered=0
  if [ -n "$non_git_cfg" ]; then
    while IFS= read -r t1_host; do
      [ -n "$t1_host" ] || continue
      host_is_local "$t1_host" && continue
      if ! valid_fleet_host "$t1_host"; then
        echo "warn: fleet-pull: invalid Tier 1 source_host '$t1_host', skipping remote secrets-sync"
        continue
      fi
      t1_triggered=1
      t1_rc=0
      # shellcheck disable=SC2016
      t1_out=$(ssh -n -o BatchMode=yes -o ConnectTimeout=10 "$t1_host" \
        'PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"; if [ -x "$HOME/dotfiles/script/secrets-sync.sh" ]; then bash "$HOME/dotfiles/script/secrets-sync.sh"; else echo "secrets-sync: missing on remote host, skipped"; fi' 2>&1) || t1_rc=$?
      if [ "$t1_rc" -eq 0 ]; then
        [ -n "$t1_out" ] && printf '%s\n' "$t1_out"
      elif [ "$t1_rc" -eq 255 ]; then
        echo "warn: fleet-pull: Tier 1 source_host $t1_host unreachable, skipping remote secrets-sync"
      else
        echo "warn: fleet-pull: remote secrets-sync on $t1_host failed (exit $t1_rc): $(printf '%s\n' "$t1_out" | tail -n 1)"
      fi
    done < <(jq -r '[.entries[] | select(.tier == 1 and (.source_host // "") != "") | .source_host] | unique[]' "$non_git_cfg" 2>/dev/null || true)
  fi
  if [ "$t1_triggered" -eq 0 ] && [ -x "$here/secrets-sync.sh" ]; then
    "$here/secrets-sync.sh" || status=1
  fi
fi

# Sync Tier 3 non-git fileServer assets (including fileServer/sales/ and fileServer/marketing/) non-blockingly.
if [ -f "$here/sync-fileserver.sh" ]; then
  if [ -n "$non_git_cfg" ]; then
    bash "$here/sync-fileserver.sh" --non-blocking --config "$non_git_cfg" || status=1
    if is_coordinator_host; then
      while IFS= read -r t3_host; do
        [ -n "$t3_host" ] || continue
        host_is_local "$t3_host" && continue
        if ! valid_fleet_host "$t3_host"; then
          echo "warn: fleet-pull: invalid Tier 3 source_host '$t3_host', skipping remote sync-fileserver"
          continue
        fi
        t3_rc=0
        # shellcheck disable=SC2016
        t3_out=$(ssh -n -o BatchMode=yes -o ConnectTimeout=10 "$t3_host" \
          'PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"; if [ -f "$HOME/dotfiles/script/sync-fileserver.sh" ]; then bash "$HOME/dotfiles/script/sync-fileserver.sh" --non-blocking; else echo "warn: sync-fileserver.sh missing on remote host, skipped"; fi' 2>&1) || t3_rc=$?
        if [ "$t3_rc" -eq 0 ]; then
          [ -n "$t3_out" ] && printf '%s\n' "$t3_out"
        elif [ "$t3_rc" -eq 255 ]; then
          echo "warn: fleet-pull: Tier 3 source_host $t3_host unreachable, skipping remote sync-fileserver"
        else
          echo "warn: fleet-pull: remote sync-fileserver on $t3_host failed (exit $t3_rc): $(printf '%s\n' "$t3_out" | tail -n 1)"
        fi
      done < <(jq -r '[.entries[] | select(.tier == 3 and (.sync_mode // "") == "rsync" and (.source_host // "") != "") | .source_host] | unique[]' "$non_git_cfg" 2>/dev/null || true)
    fi
  elif is_coordinator_host; then
    targets_json=$(jq -c '.hosts // []' "$cfg")
    if [ "$targets_json" != "[]" ]; then
      for r in ${repos[@]+"${repos[@]}"}; do
        r_exp=${r/#\~/$HOME}
        case "${r_exp%/}" in
          */fileServer)
            for sub in sales marketing; do
              if [ -d "${r_exp%/}/$sub" ]; then
                sub_manifest=$(mktemp)
                jq -n \
                  --arg label "fileserver-$sub" \
                  --arg path "${r%/}/$sub" \
                  --argjson targets "$targets_json" \
                  '{version:1,entries:[{tier:3,label:$label,path:$path,source_host:"local",targets:$targets,mode:"0755",exclude:[".DS_Store","secrets/"],sync_mode:"rsync"}]}' \
                  >"$sub_manifest"
                bash "$here/sync-fileserver.sh" --non-blocking --config "$sub_manifest" || status=1
                rm -f "$sub_manifest"
              fi
            done
            ;;
        esac
      done
      # A project repo keeps signed UI mockups in its own gitignored fileServer/sales/ (#2902). An offline peer is only a warning.
      FLEET_PULL_CONFIG="$cfg" bash "$here/sync-fleet-mockups.sh" || echo "warning: mockup sync did not run"
    fi
  fi
fi

# A host with no live_check_server entry cannot run the phone check; warn only, the exit code does not change.
if ! jq -e '(.live_check_server // {}) | length > 0' "$here/ship.local.json" >/dev/null 2>&1; then
  echo "warning: $here/ship.local.json has no live_check_server entry, so the phone check cannot run on this host (host setup, see script/live-check-server.sh)"
fi
exit "$status"
