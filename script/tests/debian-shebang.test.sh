#!/usr/bin/env bash
# Debian installers use bash only syntax, so their first line must name bash.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd -P)"
SCRIPTS="dev_setup launch"

fail=0
for s in $SCRIPTS; do
  first=$(head -1 "$ROOT/debian/$s.sh")
  if [ "$first" != "#!/bin/bash" ]; then
    echo "FAIL: debian/$s.sh starts with '$first', want '#!/bin/bash'"; fail=1
  fi
done

[ "$fail" = 0 ] || exit 1
echo "PASS: debian scripts use bash"
