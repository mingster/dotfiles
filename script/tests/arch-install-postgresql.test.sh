#!/usr/bin/env bash
# arch/install_PostgreSQL.sh must not run psql-only lines as shell commands (#2200).
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd -P)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL $1"; exit 1; }
mkdir -p "$tmp/bin"
# PATH holds only stubs, so no real package, service or firewall command can run.
for c in sudo su systemctl postgres initdb ufw; do printf '#!/bin/sh\nexit 0\n' >"$tmp/bin/$c"; chmod +x "$tmp/bin/$c"; done
printf '#!/bin/sh\necho "$*" >>"%s/psql.log"\nexit 0\n' "$tmp" >"$tmp/bin/psql"
chmod +x "$tmp/bin/psql"
: >"$tmp/psql.log"
out=$(PATH="$tmp/bin" /bin/bash "$root/arch/install_PostgreSQL.sh" </dev/null 2>&1) || fail "script exited non-zero: $out"
case $out in *"command not found"*) fail "command not found in output: $out" ;; esac
grep -qi 'app_user' "$tmp/psql.log" && fail "stub psql called with app_user: $(cat "$tmp/psql.log")"
[ -s "$tmp/psql.log" ] || fail "psql stub was never called"
echo "ok: arch install_PostgreSQL"
