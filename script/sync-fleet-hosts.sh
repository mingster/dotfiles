#!/usr/bin/env bash
# Sync the managed FLEET HOSTS block of a hosts file (default /etc/hosts).
# Usage: sync-fleet-hosts.sh [--hosts-file <path>] [--file <path>] [--apply] [--dry-run] [--prune-dups] [--help]
# The fleet entries are private and never live in this repo: they are read from --hosts-file, which defaults to
# "${AGENT_STATE_DIR:-$HOME/agent-state}/fleet-hosts.txt". Each non-blank, non-comment line is 'IP host'.
# A missing or empty hosts file is refused.
# Replaces the block between '# BEGIN FLEET HOSTS' and '# END FLEET HOSTS' in place, or appends it when absent.
# Lines outside the markers are kept byte for byte. --prune-dups also removes plain 'IP host' lines outside
# the block that repeat a managed pair (lines with a trailing comment are kept).
# The default target is /etc/hosts and it is written only with --apply (via sudo when not writable).
# Malformed markers (unmatched, repeated, or END before BEGIN) make the script refuse and leave the file alone.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: sync-fleet-hosts.sh [--hosts-file <path>] [--file <path>] [--apply] [--dry-run] [--prune-dups] [--help]
  --hosts-file <path>  private fleet entries, one 'IP host' per line (default
                       ${AGENT_STATE_DIR:-$HOME/agent-state}/fleet-hosts.txt)
  --file <path>        hosts file to sync and write (default target is /etc/hosts)
  --apply              write the default target /etc/hosts (without it, /etc/hosts is only diffed)
  --dry-run            print the unified diff and leave the file untouched
  --prune-dups         drop plain 'IP host' lines outside the block that repeat a managed pair
  --help               print this help and exit 0
EOF
}

target=/etc/hosts
hosts_file="${AGENT_STATE_DIR:-$HOME/agent-state}/fleet-hosts.txt"
write=0
dry=0
prune=0
while [ $# -gt 0 ]; do
  case "$1" in
    --hosts-file) hosts_file=${2:?--hosts-file needs a path}; shift 2 ;;
    --file) target=${2:?--file needs a path}; write=1; shift 2 ;;
    --apply) write=1; shift ;;
    --dry-run) dry=1; shift ;;
    --prune-dups) prune=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done
if [ "$dry" -eq 1 ]; then
  write=0
fi

[ -f "$hosts_file" ] || { echo "Fleet hosts file missing: $hosts_file (create it, or pass --hosts-file)" >&2; exit 1; }
[ -f "$target" ] || { echo "Not a file: $target" >&2; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
awk 'NF == 2 && $1 !~ /^#/ { print $1 " " $2 }' "$hosts_file" >"$tmp/pairs.txt"
[ -s "$tmp/pairs.txt" ] || { echo "Fleet hosts file has no 'IP host' entries: $hosts_file" >&2; exit 1; }
{
  echo "# BEGIN FLEET HOSTS"
  awk '{ printf "%-16s%s\n", $1, $2 }' "$tmp/pairs.txt"
  echo "# END FLEET HOSTS"
} >"$tmp/block.txt"

# Refuse before touching anything when the markers do not pair up.
awk '
  { t = $0; sub(/[ \t\r]+$/, "", t) }
  t == "# BEGIN FLEET HOSTS" {
    if (open || seen) { print "Malformed FLEET HOSTS markers at line " NR ": one block only" | "cat 1>&2"; err = 1; exit 1 }
    open = 1; seen = 1; next
  }
  t == "# END FLEET HOSTS" {
    if (!open) { print "Malformed FLEET HOSTS markers at line " NR ": END without BEGIN" | "cat 1>&2"; err = 1; exit 1 }
    open = 0; next
  }
  END { if (!err && open) { print "Malformed FLEET HOSTS markers: BEGIN without END" | "cat 1>&2"; exit 1 } }
' "$target" || { echo "Refusing to change $target" >&2; exit 1; }

awk -v block="$tmp/block.txt" -v pairs="$tmp/pairs.txt" -v prune="$prune" '
  BEGIN {
    while ((getline l < block) > 0) blk[++nb] = l
    while ((getline p < pairs) > 0) pair[p] = 1
  }
  { t = $0; sub(/[ \t\r]+$/, "", t) }
  t == "# BEGIN FLEET HOSTS" { inblk = 1; found = 1; for (i = 1; i <= nb; i++) print blk[i]; next }
  t == "# END FLEET HOSTS" { inblk = 0; next }
  inblk { next }
  prune == "1" && NF == 2 && (($1 " " $2) in pair) { next }
  { print }
  END { if (!found) { print ""; for (i = 1; i <= nb; i++) print blk[i] } }
' "$target" >"$tmp/new.txt"

if cmp -s "$target" "$tmp/new.txt"; then
  echo "No change: $target already has the fleet hosts block"
  exit 0
fi

diff -u --label "$target (current)" --label "$target (synced)" "$target" "$tmp/new.txt" || true

if [ "$dry" -eq 1 ]; then
  echo "Dry run: $target not changed"
  exit 0
fi
if [ "$write" -eq 0 ]; then
  echo "Not applied: re-run with --apply to write $target"
  exit 0
fi
if [ -w "$target" ]; then
  cat "$tmp/new.txt" >"$target"
else
  sudo cp "$tmp/new.txt" "$target"
fi
echo "Synced $target"
