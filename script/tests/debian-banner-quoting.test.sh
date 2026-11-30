#!/usr/bin/env bash
# Five debian installers print a green banner. The dashes must sit inside the quotes (SC2140)
# and the printed bytes must stay the same as before the rewrite.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd -P)"
FILES="install_zotero install_qmk install_singularity install_texlive install_r"
DASHES=$(printf -- '-%.0s' $(seq 1 98))
EXPECTED=$(printf '\033[1;32m%s\033[0m' "$DASHES")

fail=0
paths=()
for s in $FILES; do paths+=("$ROOT/debian/$s.sh"); done

if ! out=$(shellcheck --severity=warning --include=SC2140 "${paths[@]}" 2>&1); then
  echo "FAIL: SC2140 still reported:"; echo "$out" | head -20; fail=1
fi

for s in $FILES; do
  f="$ROOT/debian/$s.sh"
  lines=$(grep -nE '^echo -e "\\033\[1;32m"?-{20,}' "$f" | cut -d: -f1 || true)
  n=$(printf '%s\n' "$lines" | grep -c . || true)
  if [ "$n" != 2 ]; then echo "FAIL: $s.sh has $n banner dash lines, want 2"; fail=1; fi
  for l in $lines; do
    got=$(bash -c "$(sed -n "${l}p" "$f")")
    # Old form printed the same bytes; echo -e adds a newline, so compare with one.
    if [ "$got" != "$EXPECTED" ]; then
      echo "FAIL: $s.sh line $l prints different bytes"; fail=1
    fi
  done
done

[ "$fail" = 0 ] || exit 1
echo "PASS: banner dashes are quoted and print the same bytes"
