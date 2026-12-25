#!/usr/bin/env bash
# Check non-git fleet files for missing paths, wrong permissions/owners, and SHA-256 hash drift.
# Reads metadata (stat) and SHA-256 digests only. Never reads, logs, or prints any file contents.
# Usage: check-non-git-drift.sh [--config FILE] [--local-only] [--json] [-h|--help]
# Exit codes: 0 clean, 1 drift/missing/permission/unreachable failure, 2 usage error.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: check-non-git-drift.sh [--config FILE] [--local-only] [--json] [-h|--help]
Checks non-git manifest entries across the 4-tier standard without printing file contents.
--config FILE  Manifest JSON path (default: $NON_GIT_MANIFEST, $AGENT_STATE_DIR/non-git-manifest.json,
               script/non-git-manifest.local.json, or script/non-git-manifest.json).
--local-only   Check local host presence, owner, and mode only (never calls ssh).
--json         Emit structured JSON output to stdout.
USAGE
}

config_arg=""
local_only=0
json_out=0
while [ $# -gt 0 ]; do
  case "$1" in
    --config)
      [ $# -ge 2 ] || { echo "check-non-git-drift: --config needs a file path" >&2; usage >&2; exit 2; }
      config_arg=$2
      shift 2
      ;;
    --local-only) local_only=1; shift ;;
    --json) json_out=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "check-non-git-drift: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
state_dir=${AGENT_STATE_DIR:-$HOME/agent-state}

command -v jq >/dev/null 2>&1 || { echo "check-non-git-drift: requires jq" >&2; exit 1; }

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
  echo "check-non-git-drift: missing manifest $cfg (copy script/non-git-manifest.example.json)" >&2
  exit 1
fi
if ! jq -e 'type == "object" and (.entries | type == "array")' "$cfg" >/dev/null 2>&1; then
  echo "check-non-git-drift: invalid manifest JSON (expected object with .entries array): $cfg" >&2
  exit 1
fi

normalize_mode() {
  local m=${1:-}
  [ -n "$m" ] || { printf '\n'; return; }
  if ! printf '%s\n' "$m" | grep -qE '^[0-7]{3,4}$'; then
    printf 'INVALID\n'
    return
  fi
  printf '%04d\n' "$((10#$m))"
}

valid_host() {
  local h=$1
  [[ "$h" =~ ^[A-Za-z0-9._-]+$ ]] && [[ "$h" != -* ]]
}

# Portable host probe run locally via bash -c or remotely via ssh bash -s.
# Outputs exactly one line:
#   MISSING
#   OK|<kind>|<4-digit-mode>|<owner>|<uid>|<sha256-or-dash>
# Never prints file contents.
# shellcheck disable=SC2016
probe_script='
set -euo pipefail
raw_path=$1
need_hash=$2
shift 2
extra_excludes=("$@")

case "$raw_path" in
  "~") p=$HOME ;;
  # Escape the tilde: bash expands a bare one in the pattern, so nothing would be stripped.
  "~/"*) p="$HOME/${raw_path#\~/}" ;;
  *) p=$raw_path ;;
esac

if [ ! -e "$p" ] && [ ! -L "$p" ]; then
  echo "MISSING"
  exit 0
fi

if [ -d "$p" ]; then
  kind=dir
elif [ -f "$p" ]; then
  kind=file
else
  kind=other
fi

if stat_out=$(stat -f "%Lp %Su %u" -- "$p" 2>/dev/null); then
  :
elif stat_out=$(stat -f "%Lp %Su %u" "$p" 2>/dev/null); then
  :
else
  stat_out=$(stat -c "%a %U %u" -- "$p" 2>/dev/null)
fi
raw_mode=${stat_out%% *}
rest=${stat_out#* }
owner=${rest%% *}
uid=${rest#* }
mode=$(printf "%04d" "$((10#$raw_mode))")

hash_cmd() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -- "$1" | awk "{print \$1}"
  else
    shasum -a 256 -- "$1" | awk "{print \$1}"
  fi
}

hash_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk "{print \$1}"
  else
    shasum -a 256 | awk "{print \$1}"
  fi
}

is_excluded() {
  local rel=$1 base ex pat
  base=${rel##*/}
  [ "$base" = ".DS_Store" ] && return 0
  case "/$rel/" in
    */secrets/*) return 0 ;;
  esac
  for ex in ${extra_excludes[@]+"${extra_excludes[@]}"}; do
    pat=${ex%/}
    [ -n "$pat" ] || continue
    if [ "$rel" = "$pat" ] || [ "$base" = "$pat" ]; then
      return 0
    fi
    case "$rel" in
      "$pat"/*) return 0 ;;
    esac
    case "/$rel/" in
      */"$pat"/*) return 0 ;;
    esac
  done
  return 1
}

digest="-"
if [ "$need_hash" = "1" ]; then
  if [ "$kind" = "file" ]; then
    if [ ! -r "$p" ]; then
      digest="UNREADABLE"
    else
      digest=$(hash_cmd "$p")
    fi
  elif [ "$kind" = "dir" ]; then
    if [ ! -r "$p" ] || [ ! -x "$p" ]; then
      digest="UNREADABLE"
    else
      manifest=$(
        cd "$p"
        find . -type f | sed "s|^\./||" | LC_ALL=C sort | while IFS= read -r rel; do
          [ -n "$rel" ] || continue
          if is_excluded "$rel"; then
            continue
          fi
          if [ ! -r "$rel" ]; then
            echo "UNREADABLE"
            exit 0
          fi
          fh=$(hash_cmd "$rel")
          printf "%s  %s\n" "$fh" "$rel"
        done
      )
      if [ "$manifest" = "UNREADABLE" ] || printf "%s\n" "$manifest" | grep -qx "UNREADABLE"; then
        digest="UNREADABLE"
      else
        digest=$(printf "%s" "$manifest" | hash_stdin)
      fi
    fi
  fi
fi

printf "OK|%s|%s|%s|%s|%s\n" "$kind" "$mode" "$owner" "$uid" "$digest"
'

tmp_results=$(mktemp)
trap 'rm -f "$tmp_results"' EXIT

checked=0
failed=0
overall_rc=0

record_result() {
  local label=$1 tier=$2 path=$3 host=$4 status=$5 detail=$6
  checked=$((checked + 1))
  if [ "$status" = "fail" ]; then
    failed=$((failed + 1))
    overall_rc=1
  fi
  jq -cn \
    --arg label "$label" \
    --argjson tier "$tier" \
    --arg path "$path" \
    --arg host "$host" \
    --arg status "$status" \
    --arg detail "$detail" \
    '{label:$label,tier:$tier,path:$path,host:$host,status:$status,detail:$detail}' >>"$tmp_results"
  if [ "$json_out" -eq 0 ]; then
    printf '%-4s tier=%s label=%s host=%s (%s)\n' "$status" "$tier" "$label" "$host" "$detail"
  fi
}

check_probe_result() {
  local label=$1 tier=$2 path=$3 host=$4 expected_mode=$5 expected_owner=$6 source_digest=$7 probe_out=$8
  if [ "$probe_out" = "MISSING" ]; then
    record_result "$label" "$tier" "$path" "$host" "fail" "missing"
    return 1
  fi
  local tag kind mode owner uid digest
  IFS='|' read -r tag kind mode owner uid digest <<<"$probe_out"
  if [ "$tag" != "OK" ] || [ -z "$mode" ]; then
    record_result "$label" "$tier" "$path" "$host" "fail" "unexpected probe output"
    return 1
  fi

  local eff_mode=$expected_mode
  if [ -z "$eff_mode" ] && [ "$tier" = "2" ]; then
    if [ "$kind" = "dir" ]; then
      eff_mode="0700"
    else
      eff_mode="0600"
    fi
  fi
  if [ -z "$eff_mode" ] && [ "$tier" = "1" ]; then
    eff_mode="0700"
  fi

  if [ -n "$eff_mode" ] && [ "$mode" != "$eff_mode" ]; then
    record_result "$label" "$tier" "$path" "$host" "fail" "mode mismatch: expected $eff_mode, got $mode"
    return 1
  fi

  if [ -n "$expected_owner" ]; then
    if [ "$owner" != "$expected_owner" ]; then
      record_result "$label" "$tier" "$path" "$host" "fail" "owner mismatch: expected $expected_owner, got $owner"
      return 1
    fi
  elif [ "$tier" = "2" ] && [ "$(id -u)" -ne 0 ]; then
    local me
    me=$(id -un)
    if [ "$owner" = "root" ] || [ "$owner" != "$me" ]; then
      record_result "$label" "$tier" "$path" "$host" "fail" "wrong owner: expected $me, got $owner"
      return 1
    fi
  fi

  if [ "$digest" = "UNREADABLE" ]; then
    record_result "$label" "$tier" "$path" "$host" "fail" "unreadable for hash check"
    return 1
  fi

  if [ -n "$source_digest" ] && [ "$source_digest" != "-" ] && [ "$digest" != "-" ] && [ "$digest" != "$source_digest" ]; then
    record_result "$label" "$tier" "$path" "$host" "fail" "hash drift: expected ${source_digest:0:12}, got ${digest:0:12}"
    return 1
  fi

  local detail="ok mode=$mode owner=$owner"
  if [ "$digest" != "-" ]; then
    detail="$detail sha256=${digest:0:12}"
  fi
  record_result "$label" "$tier" "$path" "$host" "ok" "$detail"
  return 0
}

entry_count=$(jq '.entries | length' "$cfg")
i=0
while [ "$i" -lt "$entry_count" ]; do
  entry=$(jq -c --argjson idx "$i" '.entries[$idx]' "$cfg")
  tier=$(jq -r '.tier // empty' <<<"$entry")
  label=$(jq -r '.label // empty' <<<"$entry")
  path=$(jq -r '.path // empty' <<<"$entry")
  raw_mode=$(jq -r '.mode // ""' <<<"$entry")
  expected_owner=$(jq -r '.owner // ""' <<<"$entry")
  sync_mode=$(jq -r '.sync_mode // ""' <<<"$entry")

  if [ -z "$label" ]; then label="entry-$i"; fi
  if ! [[ "$tier" =~ ^[1-4]$ ]]; then
    record_result "$label" "0" "${path:-<empty>}" "local" "fail" "invalid tier: ${tier:-missing}"
    i=$((i + 1))
    continue
  fi
  if [ -z "$path" ]; then
    record_result "$label" "$tier" "<empty>" "local" "fail" "missing path"
    i=$((i + 1))
    continue
  fi

  if [ "$tier" = "4" ] || [ "$sync_mode" = "none" ]; then
    record_result "$label" "$tier" "$path" "local" "skip" "ephemeral runtime state"
    i=$((i + 1))
    continue
  fi

  expected_mode=$(normalize_mode "$raw_mode")
  if [ "$expected_mode" = "INVALID" ]; then
    record_result "$label" "$tier" "$path" "local" "fail" "invalid mode in manifest: $raw_mode"
    i=$((i + 1))
    continue
  fi

  excludes=()
  while IFS= read -r ex; do
    [ -n "$ex" ] && excludes+=("$ex")
  done < <(jq -r '(.exclude // [])[]' <<<"$entry")

  targets=()
  while IFS= read -r th; do
    [ -n "$th" ] && targets+=("$th")
  done < <(jq -r '(.targets // [])[]' <<<"$entry")

  # Tier 1 is root-owned 0700: metadata only, never hash contents.
  need_hash=0
  if [ "$local_only" -eq 0 ] && [ "${#targets[@]}" -gt 0 ] && { [ "$tier" = "2" ] || [ "$tier" = "3" ]; }; then
    need_hash=1
  fi

  local_probe=$(bash -c "$probe_script" _ "$path" "$need_hash" ${excludes[@]+"${excludes[@]}"} 2>/dev/null || echo "PROBE_ERROR")
  if [ "$local_probe" = "PROBE_ERROR" ]; then
    record_result "$label" "$tier" "$path" "local" "fail" "local stat/hash probe failed"
    local_digest=""
  else
    local_digest=""
    if [ "$local_probe" != "MISSING" ]; then
      IFS='|' read -r _ _ _ _ _ local_digest <<<"$local_probe"
      if [ "$local_digest" = "-" ] || [ "$local_digest" = "UNREADABLE" ]; then
        local_digest=""
      fi
    fi
    check_probe_result "$label" "$tier" "$path" "local" "$expected_mode" "$expected_owner" "" "$local_probe" || true
  fi

  if [ "$local_only" -eq 0 ] && [ "${#targets[@]}" -gt 0 ]; then
    for target in "${targets[@]}"; do
      if ! valid_host "$target"; then
        record_result "$label" "$tier" "$path" "$target" "fail" "invalid target hostname"
        continue
      fi
      remote_need_hash=0
      if [ "$tier" = "2" ] || [ "$tier" = "3" ]; then
        remote_need_hash=1
      fi
      ssh_rc=0
      remote_probe=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$target" bash -s -- "$path" "$remote_need_hash" ${excludes[@]+"${excludes[@]}"} <<<"$probe_script" 2>/dev/null) || ssh_rc=$?
      if [ "$ssh_rc" -ne 0 ]; then
        record_result "$label" "$tier" "$path" "$target" "fail" "unreachable (ssh exit $ssh_rc)"
        continue
      fi
      remote_probe=$(printf '%s\n' "$remote_probe" | tail -n 1)
      check_probe_result "$label" "$tier" "$path" "$target" "$expected_mode" "$expected_owner" "$local_digest" "$remote_probe" || true
    done
  fi

  i=$((i + 1))
done

if [ "$json_out" -eq 1 ]; then
  ok_bool=true
  [ "$overall_rc" -eq 0 ] || ok_bool=false
  jq -s \
    --argjson ok "$ok_bool" \
    --argjson checked "$checked" \
    --argjson failed "$failed" \
    '{ok:$ok,checked:$checked,failed:$failed,results:.}' "$tmp_results"
fi

exit "$overall_rc"
