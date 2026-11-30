#!/usr/bin/env bash
# Three scripts must start with a real bash shebang on line 1 (SC1128, SC2148).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd -P)"
FILES="mac/uninstall_mysql.sh debian/uninstall_realvnc.sh debian/pi-os-upgrade.sh"

fail=0
for f in $FILES; do
  first=$(head -1 "$ROOT/$f")
  if [ "$first" != "#!/bin/bash" ]; then
    echo "FAIL: $f starts with '$first', want '#!/bin/bash'"; fail=1
  fi
done

[ "$fail" = 0 ] || exit 1
echo "PASS: three scripts start with #!/bin/bash"
