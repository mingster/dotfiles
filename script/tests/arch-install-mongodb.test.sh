#!/usr/bin/env bash
# arch/install_mongodb.sh writes the replication block once, through sudo tee (#2177).
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd -P)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL $1"; exit 1; }
mkdir -p "$tmp/bin"
for c in yay su systemctl ps; do printf '#!/bin/sh\nexit 0\n' >"$tmp/bin/$c"; chmod +x "$tmp/bin/$c"; done
# sudo stub: record the command, then run it as the current user.
printf '#!/bin/sh\necho "$*" >>"%s/sudo.log"\nexec "$@"\n' "$tmp" >"$tmp/bin/sudo"
chmod +x "$tmp/bin/sudo"
conf="$tmp/mongodb.conf"
printf 'systemLog:\n  path: /tmp/x.log\n' >"$conf"
run() { PATH="$tmp/bin:$PATH" MONGOD_CONF="$conf" bash "$root/arch/install_mongodb.sh" >/dev/null 2>&1; }

run || fail "run 1"
run || fail "run 2"
[ "$(grep -c '^replication:' "$conf")" = 1 ] || fail "expected one replication: line, got $(grep -c '^replication:' "$conf")"
[ "$(grep -c 'replSetName: rs0' "$conf")" = 1 ] || fail "expected one replSetName: rs0 line"
grep -q '^tee -a ' "$tmp/sudo.log" 2>/dev/null || fail "write must go through sudo tee"
# A commented block is not a replication setting: still append once.
printf '#replication:\n#  replSetName: rs0\n' >"$conf"
run || fail "commented run 1"
run || fail "commented run 2"
[ "$(grep -c '^replication:' "$conf")" = 1 ] || fail "commented conf: expected one active replication: line"
[ "$(grep -c '^[[:space:]]*replSetName:' "$conf")" = 1 ] || fail "commented conf: expected one active replSetName"
echo "ok: arch install_mongodb"
