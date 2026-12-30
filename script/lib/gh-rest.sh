#!/usr/bin/env bash
# Thin CLI wrapper around script/lib/gh_rest.py (GitHub REST + ETag conditional-GET cache).
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
exec python3 "$here/gh_rest.py" "$@"
