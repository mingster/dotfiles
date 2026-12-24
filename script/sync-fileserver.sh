#!/usr/bin/env bash
# Sync Tier 3 fileServer/ directories from the source host to target fleet hosts via rsync.
# An entry with "bidirectional": true merges both ways (newer wins, nothing is deleted) and also runs on a target host.
# Always excludes .DS_Store and secrets/. Refuses any path inside secrets/ or /opt/secrets-gate/.
# Usage: sync-fileserver.sh [--config FILE] [--dry-run] [--non-blocking] [-h|--help]
# Exit codes: 0 clean (or non-blocking host warning), 1 refusal/missing config/sync failure, 2 usage error.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: sync-fileserver.sh [--config FILE] [--dry-run] [--non-blocking] [-h|--help]
Syncs Tier 3 rsync entries from the non-git manifest via rsync -a --exclude=.DS_Store --exclude=secrets/.
An entry with "bidirectional": true syncs both ways via rsync -rtum (newer wins, never deletes) and also
excludes files named like .env, secret, credential, token, .key or .pem. On source_host it merges with every
target. On a target host it merges with source_host only.
--config FILE   Manifest JSON path (default: $NON_GIT_MANIFEST, $AGENT_STATE_DIR/non-git-manifest.json,
                script/non-git-manifest.local.json, or script/non-git-manifest.json).
--dry-run       Validate manifest and paths, print planned rsync commands, contact no host.
--non-blocking  Warn and continue if a target host is offline or rsync fails.
                Refused paths (secrets/ or /opt/secrets-gate/) still exit non-zero.
USAGE
}

config_arg=""
dry_run=0
non_blocking=0
while [ $# -gt 0 ]; do
  case "$1" in
    --config)
      [ $# -ge 2 ] || { echo "sync-fileserver: --config needs a file path" >&2; usage >&2; exit 2; }
      config_arg=$2
      shift 2
      ;;
    --dry-run) dry_run=1; shift ;;
    --non-blocking) non_blocking=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "sync-fileserver: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
state_dir=${AGENT_STATE_DIR:-$HOME/agent-state}

command -v jq >/dev/null 2>&1 || { echo "sync-fileserver: requires jq" >&2; exit 1; }
command -v rsync >/dev/null 2>&1 || { echo "sync-fileserver: requires rsync" >&2; exit 1; }

resolve_config() {
  if [ -n "$config_arg" ]; then
    printf '%s\n' "$config_arg"
    return
  fi
  if [ -n "${NON_GIT_MANIFEST:-}" ]; then
    printf '%s\n' "$NON_GIT_MANIFEST"
    return
  fi
  if [ -f "$state_dir/non-git-manifest.json" ]; then
    printf '%s\n' "$state_dir/non-git-manifest.json"
    return
  fi
  if [ -f "$here/non-git-manifest.local.json" ]; then
    printf '%s\n' "$here/non-git-manifest.local.json"
    return
  fi
  printf '%s\n' "$here/non-git-manifest.json"
}

cfg=$(resolve_config)
if [ ! -f "$cfg" ]; then
  echo "sync-fileserver: missing manifest $cfg (copy script/non-git-manifest.example.json)" >&2
  exit 1
fi
if ! jq -e 'type == "object" and (.entries | type == "array")' "$cfg" >/dev/null 2>&1; then
  echo "sync-fileserver: invalid manifest JSON (expected object with .entries array): $cfg" >&2
  exit 1
fi

valid_host() {
  local h=$1
  [[ "$h" =~ ^[A-Za-z0-9._-]+$ ]] && [[ "$h" != -* ]]
}

# Normalize redundant slashes for prefix/segment checks (works on BSD and GNU sed).
collapse_slashes() {
  printf '%s\n' "$1" | sed -E 's|/+|/|g; s|(.+)/$|\1|'
}

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# Any case: on macOS "Secrets" opens the same folder as "secrets", and a resolved link keeps the case it was written in.
is_forbidden_path() {
  local norm
  norm=$(lower "$1")
  case "$norm" in
    /opt/secrets-gate|/opt/secrets-gate/*) return 0 ;;
  esac
  case "/$norm/" in
    */secrets/*) return 0 ;;
  esac
  return 1
}

has_traversal_or_unsafe_chars() {
  local p=$1
  case "/$p/" in
    */../*) return 0 ;;
  esac
  # Reject quotes, expansions, and shell separators before building remote commands.
  case "$p" in
    *"'"*|*'"'*|*'`'*|*'$'*|*';'*|*'|'*|*'&'*|*$'\n'*) return 0 ;;
  esac
  return 1
}

resolve_realpath() {
  local p=$1
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$p"
    return
  fi
  if [ -d "$p" ]; then
    (cd -P "$p" && pwd -P)
    return
  fi
  printf '%s\n' "$p"
}

matches_local_host() {
  local src=$1 short_h full_h
  [ -z "$src" ] && return 0
  case "$src" in
    local|localhost) return 0 ;;
  esac
  short_h=$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo "")
  full_h=$(hostname 2>/dev/null || echo "")
  [ "$src" = "$short_h" ] || [ "$src" = "$full_h" ]
}

host_is_local_any_case() {
  local want short_h full_h
  want=$(lower "$1")
  short_h=$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo "")
  full_h=$(hostname 2>/dev/null || echo "")
  [ -n "$want" ] && { [ "$want" = "$(lower "$short_h")" ] || [ "$want" = "$(lower "$full_h")" ]; }
}

# rsync has no case insensitive filter, so spell out both cases of each letter.
any_case() {
  local s=$1 out="" c i
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1}
    case "$c" in [a-z]) out+="[$c$(printf '%s' "$c" | tr '[:lower:]' '[:upper:]')]" ;; *) out+=$c ;; esac
  done
  printf '%s' "$out"
}

# The checkout that must already exist: the part before /fileServer/, else the parent directory.
# Creating it for a host that never cloned the repo would block a later git clone.
checkout_dir() {
  case "$1" in
    */fileServer/*) printf '%s\n' "${1%%/fileServer/*}" ;;
    *) dirname "$1" ;;
  esac
}

# A host failure is a warning with --non-blocking, else it fails the run.
host_failure() {
  if [ "$non_blocking" -eq 1 ]; then
    echo "warn: sync-fileserver: $1"
  else
    echo "fail: sync-fileserver: $1" >&2
    overall_rc=1
  fi
}

# rsync_newer <label> <host> <from> <to>: copy files that are newer in <from>. Never deletes.
rsync_newer() {
  local cmd=(rsync -rtum -e "$ssh_cmd" "${exclude_args[@]}" -- "$3" "$4") rc=0
  if [ "$dry_run" -eq 1 ]; then
    printf 'dry-run:'
    printf ' %q' "${cmd[@]}"
    echo
    return 0
  fi
  "${cmd[@]}" </dev/null >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] && return 0
  host_failure "rsync failed for $1 with $2 (rc=$rc, $3 to $4)"
  return 1
}

# prepare_remote <label> <host> <path>: create the folder on <host> when its checkout exists. Returns 1 to leave the host out.
prepare_remote() {
  local label=$1 host=$2 dir=$3 repo home_ref rc=0
  if ! valid_host "$host"; then
    echo "sync-fileserver: refused $label (invalid hostname: $host)" >&2
    overall_rc=1
    return 1
  fi
  [ "$dry_run" -eq 0 ] || return 0
  # shellcheck disable=SC2016 # the remote shell expands its own HOME
  home_ref='$HOME'
  repo=$(checkout_dir "$dir")
  repo=${repo/#\~/$home_ref}
  dir=${dir/#\~/$home_ref}
  # Exit 3: no checkout there. Exit 4: the folder links into a forbidden path, so a pull would read secrets.
  # shellcheck disable=SC2029
  ssh -n -o BatchMode=yes -o ConnectTimeout=10 "$host" "[ -d \"$repo\" ] || exit 3; mkdir -p -- \"$dir\" || exit 5; \
real=\$(cd \"$dir\" && pwd -P) || exit 5; \
case \"\$(printf %s \"\$real/\" | tr '[:upper:]' '[:lower:]')\" in */secrets/*|/opt/secrets-gate/*) exit 4 ;; esac" \
    >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) return 0 ;;
    3) echo "skip $label on $host (no checkout at $(checkout_dir "$3"))" ;;
    4)
      echo "sync-fileserver: refused $label (path on $host resolves inside secrets/ or /opt/secrets-gate/)" >&2
      overall_rc=1
      ;;
    255) host_failure "host $host unreachable for $label (ssh exit $rc)" ;;
    *) host_failure "cannot prepare $3 on $host for $label (ssh exit $rc)" ;;
  esac
  return 1
}

ssh_cmd="ssh -o BatchMode=yes -o ConnectTimeout=10"
overall_rc=0
entry_count=$(jq '.entries | length' "$cfg")
i=0

while [ "$i" -lt "$entry_count" ]; do
  entry=$(jq -c --argjson idx "$i" '.entries[$idx]' "$cfg")
  tier=$(jq -r '.tier // empty' <<<"$entry")
  sync_mode=$(jq -r '.sync_mode // ""' <<<"$entry")
  label=$(jq -r '.label // empty' <<<"$entry")
  raw_path=$(jq -r '.path // ""' <<<"$entry")
  source_host=$(jq -r '.source_host // ""' <<<"$entry")
  bidirectional=0
  [ "$(jq -r '.bidirectional == true' <<<"$entry")" = true ] && bidirectional=1

  if [ -z "$label" ]; then label="entry-$i"; fi

  # Only Tier 3 rsync entries are handled here.
  if [ "$tier" != "3" ] || [ "$sync_mode" != "rsync" ]; then
    i=$((i + 1))
    continue
  fi

  if [ -z "$raw_path" ]; then
    echo "sync-fileserver: refused $label (empty path)" >&2
    overall_rc=1
    i=$((i + 1))
    continue
  fi

  if has_traversal_or_unsafe_chars "$raw_path"; then
    echo "sync-fileserver: refused $label (unsafe path or traversal: $raw_path)" >&2
    overall_rc=1
    i=$((i + 1))
    continue
  fi

  raw_norm=$(collapse_slashes "$raw_path")
  if is_forbidden_path "$raw_norm"; then
    echo "sync-fileserver: refused $label (forbidden path inside secrets/ or /opt/secrets-gate/: $raw_path)" >&2
    overall_rc=1
    i=$((i + 1))
    continue
  fi

  # A bidirectional path also goes to a remote shell as an rsync source, so allow only plain characters.
  if [ "$bidirectional" -eq 1 ]; then
    plain_path='^~?/[A-Za-z0-9/._-]+$'
    if ! [[ "$raw_path" =~ $plain_path ]]; then
      echo "sync-fileserver: refused $label (unsafe bidirectional path: $raw_path)" >&2
      overall_rc=1
      i=$((i + 1))
      continue
    fi
  fi

  case "$raw_path" in
    "~") local_path=$HOME ;;
    # Escape the tilde: bash expands a bare one in the pattern, so nothing would be stripped.
    "~/"*) local_path="$HOME/${raw_path#\~/}" ;;
    *) local_path=$raw_path ;;
  esac

  local_norm=$(collapse_slashes "$local_path")
  if is_forbidden_path "$local_norm"; then
    echo "sync-fileserver: refused $label (forbidden path inside secrets/ or /opt/secrets-gate/: $raw_path)" >&2
    overall_rc=1
    i=$((i + 1))
    continue
  fi

  if [ -e "$local_path" ] || [ -L "$local_path" ] || [ "$bidirectional" -eq 1 ]; then
    if ! real_path=$(resolve_realpath "$local_path"); then
      echo "sync-fileserver: refused $label (cannot resolve $raw_path)" >&2
      overall_rc=1
      i=$((i + 1))
      continue
    fi
    real_norm=$(collapse_slashes "$real_path")
    if is_forbidden_path "$real_norm"; then
      echo "sync-fileserver: refused $label (resolved path lies inside secrets/ or /opt/secrets-gate/: $raw_path)" >&2
      overall_rc=1
      i=$((i + 1))
      continue
    fi
  fi

  targets=()
  while IFS= read -r th; do
    [ -n "$th" ] && targets+=("$th")
  done < <(jq -r '(.targets // [])[]' <<<"$entry")

  on_source=0
  on_peer=0
  if matches_local_host "$source_host"; then
    on_source=1
  elif [ "$bidirectional" -eq 1 ]; then
    if host_is_local_any_case "$source_host"; then
      on_source=1
    else
      for target in ${targets[@]+"${targets[@]}"}; do
        host_is_local_any_case "$target" && on_peer=1
      done
    fi
  fi
  if [ "$on_source" -eq 0 ] && [ "$on_peer" -eq 0 ]; then
    echo "skip $label (source_host is $source_host, not this host)"
    i=$((i + 1))
    continue
  fi

  if [ "${#targets[@]}" -eq 0 ]; then
    echo "skip $label (no target hosts configured)"
    i=$((i + 1))
    continue
  fi

  if [ "$bidirectional" -eq 1 ] && [ ! -e "$local_path" ]; then
    if [ -d "$(checkout_dir "$local_path")" ]; then
      if [ "$dry_run" -eq 0 ] && ! mkdir -p -- "$local_path" 2>/dev/null; then
        host_failure "cannot create $raw_path on this host for $label"
        i=$((i + 1))
        continue
      fi
    elif [ "$on_peer" -eq 1 ]; then
      echo "skip $label (no checkout at $(checkout_dir "$raw_path") on this host)"
      i=$((i + 1))
      continue
    fi
  fi

  if [ ! -e "$local_path" ] && { [ "$bidirectional" -eq 0 ] || [ ! -d "$(checkout_dir "$local_path")" ]; }; then
    echo "sync-fileserver: missing source path for $label: $local_path" >&2
    overall_rc=1
    i=$((i + 1))
    continue
  fi

  # Mandatory excludes always lead and cannot be dropped by manifest config.
  exclude_args=(--exclude=.DS_Store --exclude=secrets/)
  if [ "$bidirectional" -eq 1 ]; then
    for ex in '.env*' '*secret*' '*credential*' '*token*' '*.key' '*.pem'; do
      exclude_args+=("--exclude=$(any_case "$ex")")
    done
  fi
  while IFS= read -r ex; do
    [ -n "$ex" ] || continue
    case "$ex" in
      .DS_Store|secrets|secrets/) continue ;;
    esac
    exclude_args+=("--exclude=$ex")
  done < <(jq -r '(.exclude // [])[]' <<<"$entry")

  if [ "$bidirectional" -eq 1 ]; then
    if [ -e "$local_path" ] && [ ! -d "$local_path" ]; then
      echo "sync-fileserver: refused $label (a bidirectional path must be a directory: $raw_path)" >&2
      overall_rc=1
      i=$((i + 1))
      continue
    fi
    here_dir="${local_path%/}/"
    there_dir="${raw_path%/}/"
    if [ "$on_peer" -eq 1 ]; then
      if prepare_remote "$label" "$source_host" "$raw_path"; then
        synced=1
        rsync_newer "$label" "$source_host" "$here_dir" "$source_host:$there_dir" || synced=0
        rsync_newer "$label" "$source_host" "$source_host:$there_dir" "$here_dir" || synced=0
        [ "$dry_run" -eq 1 ] || [ "$synced" -eq 0 ] || echo "ok   $label <-> $source_host ($raw_path)"
      fi
    else
      # Pull from every target before the first push, so a file from one target reaches the others in the same run.
      ready=()
      pull_failed=" "
      for target in "${targets[@]}"; do
        host_is_local_any_case "$target" && continue
        prepare_remote "$label" "$target" "$raw_path" || continue
        ready+=("$target")
        rsync_newer "$label" "$target" "$target:$there_dir" "$here_dir" || pull_failed="$pull_failed$target "
      done
      for target in ${ready[@]+"${ready[@]}"}; do
        rsync_newer "$label" "$target" "$here_dir" "$target:$there_dir" || continue
        case "$pull_failed" in *" $target "*) continue ;; esac
        [ "$dry_run" -eq 1 ] || echo "ok   $label <-> $target ($raw_path)"
      done
    fi
    i=$((i + 1))
    continue
  fi

  is_dir=0
  [ -d "$local_path" ] && is_dir=1
  if [ "$is_dir" -eq 1 ]; then
    src_arg="${local_path%/}/"
    remote_dest="${raw_path%/}/"
    remote_dir_raw="${raw_path%/}"
  else
    src_arg="$local_path"
    remote_dest="$raw_path"
    remote_dir_raw=$(dirname "$raw_path")
  fi

  case "$remote_dir_raw" in
    "~") remote_mkdir_arg='~' ;;
    "~/"*) remote_mkdir_arg="\"\$HOME/${remote_dir_raw#\~/}\"" ;;
    *) remote_mkdir_arg="\"$remote_dir_raw\"" ;;
  esac

  for target in "${targets[@]}"; do
    if ! valid_host "$target"; then
      echo "sync-fileserver: refused $label (invalid target hostname: $target)" >&2
      overall_rc=1
      continue
    fi

    if [ "$dry_run" -eq 1 ]; then
      printf 'dry-run: rsync -a --dry-run -e "%s" %s -- "%s" "%s:%s"\n' \
        "$ssh_cmd" "${exclude_args[*]}" "$src_arg" "$target" "$remote_dest"
      continue
    fi

    mkdir_rc=0
    # shellcheck disable=SC2029
    ssh -o BatchMode=yes -o ConnectTimeout=10 "$target" "mkdir -p -- $remote_mkdir_arg" >/dev/null 2>&1 || mkdir_rc=$?
    if [ "$mkdir_rc" -ne 0 ]; then
      if [ "$non_blocking" -eq 1 ]; then
        echo "warn: sync-fileserver: host $target unreachable for $label (ssh exit $mkdir_rc)"
      else
        echo "fail: sync-fileserver: host $target unreachable for $label (ssh exit $mkdir_rc)" >&2
        overall_rc=1
      fi
      continue
    fi

    sync_rc=0
    rsync -a -e "$ssh_cmd" "${exclude_args[@]}" -- "$src_arg" "$target:$remote_dest" >/dev/null 2>&1 || sync_rc=$?
    if [ "$sync_rc" -ne 0 ]; then
      if [ "$non_blocking" -eq 1 ]; then
        echo "warn: sync-fileserver: rsync failed for $label to $target (rc=$sync_rc)"
      else
        echo "fail: sync-fileserver: rsync failed for $label to $target (rc=$sync_rc)" >&2
        overall_rc=1
      fi
    else
      echo "ok   $label -> $target ($raw_path)"
    fi
  done

  i=$((i + 1))
done

exit "$overall_rc"
