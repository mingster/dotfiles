#!/usr/bin/env bash
# Compile changelog.d/*.md fragments into CHANGELOG.md, directly under the top
# "## [Unreleased]" heading, then delete the fragments. README.md is skipped.
# Run from the repo root. No fragments: no change. Missing heading: exit 1.
# Usage: changelog-compile.sh [--max-files N | -h | --help]
#   --max-files N  merge at most N fragments (file name order) per run, default 200, 0 means no limit.
#                  Fragments past N stay for the next run, and the count left is printed.
#   -h, --help     print this usage to stdout and exit 0; any other argument prints it to stderr and exits 2.
set -eu

usage() { sed -n '/^# Usage:/,/^[^#]/{/^#/s/^# \{0,1\}//p;}' "$0"; }
max=200
case "$#:${1-}" in
  0:) ;;
  1:-h|1:--help) usage; exit 0 ;;
  2:--max-files)
    case "$2" in ''|*[!0-9]*) usage >&2; exit 2 ;; esac
    max="${2#"${2%%[!0]*}"}"; max="${max:-0}" ;;
  *) usage >&2; exit 2 ;;
esac

CHANGELOG="${CHANGELOG:-CHANGELOG.md}"
DIR="${FRAGMENTS_DIR:-changelog.d}"
export LC_ALL=C

frags=()
if [ -d "$DIR" ]; then
  for f in "$DIR"/*.md; do
    [ -e "$f" ] || continue
    [ "$(basename "$f")" = "README.md" ] && continue
    frags+=("$f")
  done
fi
[ "${#frags[@]}" -eq 0 ] && exit 0
left=0
if [ "$max" -gt 0 ] && [ "${#frags[@]}" -gt "$max" ]; then
  left=$((${#frags[@]} - max))
  frags=("${frags[@]:0:max}")
fi

line="$(grep -n '^## \[Unreleased\]' "$CHANGELOG" | head -1 | cut -d: -f1 || true)"
if [ -z "$line" ]; then
  echo "changelog-compile: no '## [Unreleased]' heading in $CHANGELOG" >&2
  exit 1
fi

tmp="$(mktemp)"
{
  head -n "$line" "$CHANGELOG"
  for f in "${frags[@]}"; do
    cat "$f"
    [ -n "$(tail -c1 "$f")" ] && echo
  done
  tail -n +"$((line + 1))" "$CHANGELOG"
} > "$tmp"
cat "$tmp" > "$CHANGELOG"
rm -f "$tmp" "${frags[@]}"
echo "changelog-compile: merged ${#frags[@]} fragment(s) into $CHANGELOG"
[ "$left" -eq 0 ] || echo "changelog-compile: $left fragment(s) remain in $DIR; run again to merge them"
