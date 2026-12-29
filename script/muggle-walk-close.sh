#!/usr/bin/env bash
# muggle-walk-close.sh: archive a finished muggle walk folder into walks/archive/
# and delete any shared-screenshots/ copies inside it (#3154).
#
# Usage:
#   script/muggle-walk-close.sh [--dry-run] <slot> <walk-id>
#
# <slot> is either a slot name under ${AGENT_SCRATCH_ROOT:-$HOME/.cache/agent-team}/walks/
# (for example slot-1 or slot-2) or a path to the slot folder.
# <walk-id> is the single-segment walk folder name inside <slot>.
set -euo pipefail

usage() {
  echo "Usage: muggle-walk-close.sh [--dry-run] <slot> <walk-id>" >&2
  exit "${1:-2}"
}

die() {
  echo "muggle-walk-close: $*" >&2
  exit "${2:-1}"
}

dry=0
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry=1; shift ;;
    -h|--help) usage 0 ;;
    --) shift; while [ $# -gt 0 ]; do args+=("$1"); shift; done ;;
    -*) die "unknown option: $1" 2 ;;
    *) args+=("$1"); shift ;;
  esac
done

[ "${#args[@]}" -eq 2 ] || usage 2
slot_arg=${args[0]}
walk_id=${args[1]}

case "$walk_id" in
  ''|.|..|.claude|archive|*/*) die "invalid walk-id: $walk_id" 2 ;;
esac
[[ "$walk_id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "invalid walk-id: $walk_id" 2

scratch_root=${AGENT_SCRATCH_ROOT:-$HOME/.cache/agent-team}
scratch_root=${scratch_root%/}

case "$slot_arg" in
  '~'*) slot_path="$HOME${slot_arg#\~}" ;;
  */*) slot_path=$slot_arg ;;
  ''|.|..|archive) die "invalid slot: $slot_arg" 2 ;;
  *)
    [[ "$slot_arg" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "invalid slot: $slot_arg" 2
    slot_path="$scratch_root/walks/$slot_arg"
    ;;
esac

case "$slot_path/" in
  */../*|*/./*) die "refused: slot path contains traversal: $slot_arg" 2 ;;
esac
slot_path=${slot_path%/}
[ -n "$slot_path" ] || die "invalid slot: $slot_arg" 2
[ ! -L "$slot_path" ] || die "refused: slot path is a symlink: $slot_path" 1
[ -d "$slot_path" ] || die "slot folder does not exist: $slot_path" 1

slot_real=$(cd -P "$slot_path" && pwd -P)
walks_root="$scratch_root/walks"
walks_real=$(cd -P "$walks_root" 2>/dev/null && pwd -P) || walks_real=''
parent_dir=$(dirname "$slot_real")
slot_base=$(basename "$slot_real")
case "$slot_base" in
  slot-?*) ;;
  *) slot_base='' ;;
esac
if [ -z "$walks_real" ] || [ -L "$walks_root" ] || [ "$parent_dir" != "$walks_real" ] || [ -z "$slot_base" ]; then
  die "refused: $slot_real is not a walk slot (expected a slot-* folder under $walks_root)" 1
fi
archive_dir="$walks_real/archive"
[ ! -L "$archive_dir" ] || die "refused: walks archive is a symlink: $archive_dir" 1

walk_dir="$slot_real/$walk_id"
[ ! -L "$walk_dir" ] || die "refused: walk folder is a symlink: $walk_dir" 1
[ -d "$walk_dir" ] || die "walk folder does not exist: $walk_dir" 1

shared_dir="$walk_dir/shared-screenshots"
if [ -L "$shared_dir" ]; then
  die "refused: shared-screenshots is a symlink: $shared_dir" 1
fi
if [ -e "$shared_dir" ] && [ ! -d "$shared_dir" ]; then
  die "refused: shared-screenshots is not a directory: $shared_dir" 1
fi

# R23: fail closed before mutating disk when screenshot filenames or Finding blocks violate the muggle contract.
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ -f "$script_dir/check-muggle-report.py" ]; then
  python3 "$script_dir/check-muggle-report.py" "$walk_dir" >&2 \
    || die "refused: muggle report or screenshot check failed for $walk_dir" 1
fi

dest="$archive_dir/$walk_id"
if [ -e "$dest" ] || [ -L "$dest" ]; then
  stamp=$(date +%Y%m%dT%H%M%S)
  dest="$archive_dir/${walk_id}-${stamp}"
  suffix=0
  while [ -e "$dest" ] || [ -L "$dest" ]; do
    suffix=$((suffix + 1))
    dest="$archive_dir/${walk_id}-${stamp}-${suffix}"
  done
fi

if [ "$dry" -eq 1 ]; then
  if [ -d "$shared_dir" ]; then
    echo "[dry-run] would remove $shared_dir"
  fi
  echo "[dry-run] would archive $walk_dir -> $dest"
  exit 0
fi

if [ -d "$shared_dir" ]; then
  case "$shared_dir" in
    "$walk_dir/shared-screenshots")
      chmod -R u+w -- "$shared_dir" 2>/dev/null || true
      rm -rf -- "$shared_dir" || die "cannot remove $shared_dir" 1
      echo "muggle-walk-close: removed $shared_dir"
      ;;
    *)
      die "refused: unexpected shared-screenshots path: $shared_dir" 1 ;;
  esac
fi

mkdir -p "$archive_dir" || die "cannot create archive folder $archive_dir" 1
mv -- "$walk_dir" "$dest" || die "cannot archive $walk_dir to $dest" 1
echo "muggle-walk-close: archived $walk_dir -> $dest"
