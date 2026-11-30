#!/usr/bin/env bash
# mac/install_python_dev.sh installs Homebrew only when brew is not on PATH (#2136).
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/mac/install_python_dev.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
LOG="$TMP/log"
mkdir -p "$TMP/bin" "$TMP/nobrew"

# Every command that could touch the system is a stub that only logs.
for name in sudo brew asdf python curl sleep; do
	cat >"$TMP/bin/$name" <<'STUB'
#!/bin/bash
echo "${0##*/} $*" >>"$LOG"
exit 0
STUB
	chmod +x "$TMP/bin/$name"
done
# A `which` that prints "brew not found" on stdout when brew is absent, as some systems do.
for d in "$TMP/bin" "$TMP/nobrew"; do
	cat >"$d/which" <<'STUB'
#!/bin/bash
if [[ -x "${0%/*}/$1" ]]; then echo "${0%/*}/$1"; else echo "$1 not found"; fi
STUB
	chmod +x "$d/which"
done
# Same stubs without brew, so the script sees no Homebrew.
for name in sudo asdf python curl sleep; do cp "$TMP/bin/$name" "$TMP/nobrew/$name"; done

run() {
	: >"$LOG"
	PATH="$1:/usr/bin:/bin" LOG="$LOG" bash "$SCRIPT" >"$TMP/out" 2>&1
}

fail=0
check() {
	if "${@:2}"; then echo "ok: $1"; else
		echo "FAIL: $1"
		fail=1
	fi
}
curl_calls() { grep -c '^curl ' "$LOG"; }

run "$TMP/bin"
check "brew present: no curl call" test "$(curl_calls)" -eq 0

run "$TMP/nobrew"
check "brew absent: curl called once" test "$(curl_calls)" -eq 1

exit "$fail"
