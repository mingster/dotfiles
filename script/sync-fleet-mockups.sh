#!/usr/bin/env bash
# Copy recent UI mockup directories (<repo>/fileServer/sales/<dir>) from this host to every peer fleet host (#2902).
# The directories are gitignored, so a UI worker on a peer cannot open a signed mockup until they are copied.
# Run on the coordinator. fleet-pull.sh runs it there when no non-git manifest covers fileServer/.
# Hosts and repos come from $FLEET_PULL_CONFIG, else fleet-pull.json, else fleet-config.json in $AGENT_STATE_DIR.
# Nothing is ever deleted on a peer, and a file that is newer on the peer is kept.
# Exit codes: 0 done (a failed peer is only a warning), 1 a peer failed and --strict is set, 2 usage or config error.
set -uo pipefail

usage() {
  cat <<'USAGE'
Usage: sync-fleet-mockups.sh [--repo PATH] [--hosts LIST] [--dir NAME]... [--max-age-days N] [--dry-run] [--strict] [--help]
--repo PATH       Repo that holds fileServer/sales/ (default: every repo in the fleet pull config).
--hosts LIST      Peer hosts, separated by commas or spaces (default: hosts in the fleet pull config).
--dir NAME        Copy only this directory under fileServer/sales/, whatever its age. Repeat for more.
--max-age-days N  Copy a directory only when a file in it changed in the last N days (default 30).
--dry-run         Print the planned rsync commands and contact no host.
--strict          Exit 1 when a peer is unreachable or its copy fails.
Copies only html, png, jpg, jpeg, webp, svg, md and json files up to 25 MB. Never copies a file or directory
named like .env, secret, credential, token, .key or .pem.
USAGE
}
die() { echo "sync-fleet-mockups: $1" >&2; exit 2; }

repo_arg="" hosts_arg="" max_age=30 dry_run=0 strict=0
only_dirs=()
while [ $# -gt 0 ]; do
  case "$1" in
    --repo|--hosts|--dir|--max-age-days)
      [ -n "${2:-}" ] || { usage >&2; die "$1 needs a value"; }
      case "$1" in
        --repo) repo_arg=$2 ;;
        --hosts) hosts_arg=$2 ;;
        --dir) only_dirs+=("$2") ;;
        --max-age-days) max_age=$2 ;;
      esac
      shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    --strict) strict=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
done
[[ "$max_age" =~ ^[1-9][0-9]{0,4}$ ]] || die "--max-age-days needs a whole number from 1 to 99999: $max_age"

# rsync has no case insensitive filter, so spell out both cases of each letter.
any_case() {
  local s=$1 out="" c i
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1}
    case "$c" in [a-z]) out+="[$c$(printf '%s' "$c" | tr '[:lower:]' '[:upper:]')]" ;; *) out+=$c ;; esac
  done
  printf '%s' "$out"
}
# The first matching rule wins, so the deny list leads and the final exclude drops every other file type.
filters=(--exclude=.DS_Store)
deny=()
for p in '.env*' '*secret*' '*credential*' '*token*' '*.key' '*.pem'; do
  p=$(any_case "$p")
  deny+=("$p")
  filters+=("--exclude=$p")
done
filters+=("--include=*/")
for ext in html png jpg jpeg webp svg md json; do filters+=("--include=*.$(any_case "$ext")"); done
filters+=("--exclude=*")

is_denied() {
  local d
  for d in "${deny[@]}"; do
    # shellcheck disable=SC2053 # the right side is a pattern on purpose
    [[ "$1" == $d ]] && return 0
  done
  return 1
}
for d in ${only_dirs[@]+"${only_dirs[@]}"}; do
  case "$d" in .|..|*/*) die "--dir takes one directory name under fileServer/sales/: $d" ;; esac
  ! is_denied "$d" || die "--dir names a blocked directory: $d"
done

state_dir=${AGENT_STATE_DIR:-$HOME/agent-state}
cfg=${FLEET_PULL_CONFIG:-}
if [ -z "$cfg" ]; then
  cfg="$state_dir/fleet-pull.json"
  [ -f "$cfg" ] || cfg="$state_dir/fleet-config.json"
fi
if [ -z "$repo_arg" ] || [ -z "$hosts_arg" ]; then
  command -v jq >/dev/null || die "requires jq to read $cfg"
  jq -e 'type == "object"' "$cfg" >/dev/null 2>&1 || die "missing or invalid config $cfg (or pass --repo and --hosts)"
fi

hosts=()
while IFS= read -r h; do
  [ -n "$h" ] || continue
  [[ "$h" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || die "invalid host name: $h"
  hosts+=("$h")
done < <(if [ -n "$hosts_arg" ]; then printf '%s\n' "$hosts_arg" | tr -s ', ' '\n'; else jq -r '(.hosts // [])[]' "$cfg"; fi)
[ "${#hosts[@]}" -gt 0 ] || { echo "sync-fleet-mockups: no peer hosts, nothing to sync"; exit 0; }

repos=()
if [ -n "$repo_arg" ]; then
  repo_abs=$(cd "${repo_arg/#\~/$HOME}" 2>/dev/null && pwd) || die "no such repo: $repo_arg"
  repos=("$repo_abs")
else
  while IFS= read -r r; do [ -n "$r" ] && repos+=("${r/#\~/$HOME}"); done < <(jq -r '(.repos // [])[]' "$cfg")
fi

ssh_opts=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=10 -o ServerAliveCountMax=3)
ok=0 skipped=0 failed=0 found=0
down=" "
for repo in ${repos[@]+"${repos[@]}"}; do
  repo=${repo%/}
  sales="$repo/fileServer/sales"
  if [ ! -d "$sales" ]; then
    echo "skip $repo (no fileServer/sales)"
    continue
  fi
  # The path goes into a remote command, and a linked sales folder could point at a private folder.
  [[ "$repo" =~ ^/[A-Za-z0-9/._-]+$ ]] || die "repo path has unsafe characters: $repo"
  [ "$(cd "$sales" && pwd -P)" = "$(cd "$repo" && pwd -P)/fileServer/sales" ] || die "refused $sales (it links to another folder)"

  sources=() names=""
  for path in "$sales"/*/; do
    path=${path%/}
    name=${path##*/}
    [ -d "$path" ] && [ ! -L "$path" ] || continue
    is_denied "$name" && continue
    if [ "${#only_dirs[@]}" -gt 0 ]; then
      wanted=0
      for d in "${only_dirs[@]}"; do [ "$d" = "$name" ] && wanted=1; done
      [ "$wanted" -eq 1 ] || continue
    elif [ -z "$(find "$path" -type f -mtime "-$max_age" -print 2>/dev/null | head -n 1)" ]; then
      continue
    fi
    sources+=("$path")
    names+=" $name"
  done
  if [ "${#sources[@]}" -eq 0 ]; then
    echo "skip $repo (no matching mockup directory)"
    continue
  fi
  found=1
  echo "$repo:$names"

  # An ssh command starts in the peer's home, so a path under this home stays right on Linux too.
  remote_repo=${repo#"$HOME"/}
  for h in "${hosts[@]}"; do
    cmd=(rsync -rtum --max-size=25m --timeout=60 -e "ssh ${ssh_opts[*]}" "${filters[@]}" -- "${sources[@]}" "$h:$remote_repo/fileServer/sales/")
    if [ "$dry_run" -eq 1 ]; then
      printf 'dry-run:'; printf ' %q' "${cmd[@]}"; echo
      continue
    fi
    case "$down" in *" $h "*) continue ;; esac
    rc=0
    # Exit 3 means no checkout there. Creating the folder anyway would block a later git clone.
    # shellcheck disable=SC2029 # the path expands here on purpose
    ssh -n "${ssh_opts[@]}" "$h" "[ -d '$remote_repo' ] || exit 3; mkdir -p '$remote_repo/fileServer/sales'" || rc=$?
    if [ "$rc" -eq 3 ]; then
      echo "skip $h (no checkout at $remote_repo)"
      skipped=$((skipped + 1))
      continue
    elif [ "$rc" -ne 0 ]; then
      echo "warning: $h unreachable or not writable (ssh exit $rc), continuing with the other hosts" >&2
      failed=$((failed + 1))
      [ "$rc" -ne 255 ] || down="$down$h "
      continue
    fi
    "${cmd[@]}" </dev/null || rc=$?
    if [ "$rc" -ne 0 ]; then
      echo "warning: copy to $h failed (rsync exit $rc), continuing with the other hosts" >&2
      failed=$((failed + 1))
    else
      echo "ok   $h"
      ok=$((ok + 1))
    fi
  done
done

[ "${#only_dirs[@]}" -eq 0 ] || [ "$found" -eq 1 ] || die "no directory under fileServer/sales/ matches --dir"
[ "$dry_run" -eq 1 ] || echo "sync-fleet-mockups: ok=$ok skipped=$skipped failed=$failed"
[ "$strict" -eq 0 ] || [ "$failed" -eq 0 ] || exit 1
exit 0
