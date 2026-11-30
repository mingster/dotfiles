#!/usr/bin/env bash
# mac/install_nginx.sh copies the repo's config under the Homebrew prefix from any folder (#2183).
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/mac/install_nginx.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PREFIX="$TMP/prefix"
LOG="$TMP/log"
mkdir -p "$TMP/bin" "$TMP/work"

# Every command that could touch the system is a stub that only logs.
for name in brew mv cp mkdir open; do
	cat >"$TMP/bin/$name" <<'STUB'
#!/bin/bash
echo "${0##*/} $*" >>"$LOG"
if [[ "${0##*/}" == brew && "$1" == --prefix ]]; then echo "$PREFIX"; fi
if [[ "${0##*/}" == cp && "$1" == -r && -n "${FAIL_COPY:-}" ]]; then exit 1; fi
exit 0
STUB
	chmod +x "$TMP/bin/$name"
done

run() {
	: >"$LOG"
	(cd "$TMP/work" && PATH="$TMP/bin:/usr/bin:/bin" LOG="$LOG" PREFIX="$PREFIX" FAIL_COPY="$1" bash "$SCRIPT")
}

fail=0
check() {
	if "${@:2}"; then echo "ok: $1"; else
		echo "FAIL: $1"
		fail=1
	fi
}
logged() { grep -qxF -- "$1" "$LOG"; }
not_logged() { ! logged "$1"; }

conf="$PREFIX/etc/nginx"

run ""
status=$?
check "exits 0" test "$status" -eq 0
check "backs up nginx.conf under the prefix" logged "mv $conf/nginx.conf $conf/nginx.conf.bak"
check "restores nginx.conf under the prefix" logged "cp $conf/nginx.conf.bak $conf/nginx.conf"
check "copies the repo config contents to the prefix" logged "cp -r $ROOT/etc/nginx/. $conf/"
check "starts nginx" logged "brew services start nginx"

run 1
status=$?
check "failed copy exits non-zero" test "$status" -ne 0
check "failed copy does not start nginx" not_logged "brew services start nginx"

exit "$fail"
