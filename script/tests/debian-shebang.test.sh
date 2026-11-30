#!/usr/bin/env bash
# Debian installers use bash only syntax, so their first line must name bash.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd -P)"
SCRIPTS="dev_setup install_qmk install_zotero install_singularity install_texlive launch"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail=0
for s in $SCRIPTS; do
  first=$(head -1 "$ROOT/debian/$s.sh")
  if [ "$first" != "#!/bin/bash" ]; then
    echo "FAIL: debian/$s.sh starts with '$first', want '#!/bin/bash'"; fail=1
  fi
done

mkdir -p "$TMP/bin"
for c in zotero qmk wget pipx; do printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/$c"; done
printf '#!/bin/sh\necho "$@" >> "%s/sudo.log"\nexit 0\n' "$TMP" > "$TMP/bin/sudo"
chmod +x "$TMP/bin"/*

for s in install_zotero install_qmk; do
  first=$(head -1 "$ROOT/debian/$s.sh")
  interp=${first#\#!}
  [ "$interp" = "/bin/sh" ] && interp=dash
  rm -f "$TMP/sudo.log"
  out=$(PATH="$TMP/bin:$PATH" "$interp" "$ROOT/debian/$s.sh" 2>&1 || true)
  if ! printf '%s' "$out" | grep -q 'already installed'; then
    echo "FAIL: $s.sh under $interp did not print 'already installed'"; fail=1
  fi
  if [ -e "$TMP/sudo.log" ]; then
    echo "FAIL: $s.sh under $interp called sudo"; fail=1
  fi
done

[ "$fail" = 0 ] || exit 1
echo "PASS: debian scripts use bash and skip installed tools"
