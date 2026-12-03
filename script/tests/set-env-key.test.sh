#!/usr/bin/env bash
# Behavioral tests for script/set-env-key.py (#2083): it swaps one URL host in place, keeps every other byte,
# the mode and the owner, and never prints a value, on success or on any refusal.
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TOOL="$ROOT/script/set-env-key.py"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

SECRET='pw-Zq81x'
F="$TMP/support.env"
seed() {
  printf '%s\n' "# support login" "SUPPORT_RO_DATABASE_URL=postgresql://ro_user:$SECRET@old.example.org:5432/db?sslmode=require" \
    "SUPPORT_GH_TOKEN=ghp_$SECRET" > "$F"
  chmod 600 "$F"
}

# 1. The host changes, nothing else does, and the output holds no value.
seed
out=$(python3 "$TOOL" "$F" SUPPORT_RO_DATABASE_URL --replace-host old.example.org 127.0.0.1 2>&1); rc=$?
want=$(printf '%s\n' "# support login" "SUPPORT_RO_DATABASE_URL=postgresql://ro_user:$SECRET@127.0.0.1:5432/db?sslmode=require" \
  "SUPPORT_GH_TOKEN=ghp_$SECRET")
[ "$rc" = 0 ] && [ "$(cat "$F")" = "$want" ] && ok "host replaced, other bytes kept" || bad "host replaced (rc=$rc)"
case "$out" in *"$SECRET"*|*ro_user*|*5432*) bad "success output printed a value" ;; *) ok "success output prints no value" ;; esac
mode=$(python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$F")
[ "$mode" = 600 ] && ok "mode 600 kept" || bad "mode is $mode"
[ -z "$(find "$TMP" -name '.set-env-key.*')" ] && ok "no temp file left" || bad "temp file left"

# 2. Refusals change nothing and print no value.
refuse() {
  local label="$1"; shift
  seed
  local before out rc
  before=$(cat "$F")
  out=$(python3 "$TOOL" "$@" 2>&1); rc=$?
  if [ "$rc" != 0 ] && [ "$(cat "$F")" = "$before" ]; then ok "$label refused"; else bad "$label (rc=$rc)"; fi
  case "$out" in *"$SECRET"*|*ro_user*) bad "$label printed a value" ;; esac
}
refuse "wrong old host" "$F" SUPPORT_RO_DATABASE_URL --replace-host other.example.org 127.0.0.1
refuse "missing key" "$F" NO_SUCH_KEY --replace-host old.example.org 127.0.0.1
refuse "key that is not a URL" "$F" SUPPORT_GH_TOKEN --replace-host old.example.org 127.0.0.1
refuse "host with a slash" "$F" SUPPORT_RO_DATABASE_URL --replace-host old.example.org 'evil/x'
refuse "host with a colon" "$F" SUPPORT_RO_DATABASE_URL --replace-host old.example.org '1.2.3.4:99'
refuse "a full value instead of a host" "$F" SUPPORT_RO_DATABASE_URL --replace-host old.example.org 'postgresql://a:b@c/d'
refuse "no --replace-host" "$F" SUPPORT_RO_DATABASE_URL old.example.org 127.0.0.1
refuse "extra argument" "$F" SUPPORT_RO_DATABASE_URL --replace-host old.example.org 127.0.0.1 x
refuse "missing file" "$TMP/none.env" SUPPORT_RO_DATABASE_URL --replace-host old.example.org 127.0.0.1

# 3. A key set twice is refused.
seed
echo "SUPPORT_RO_DATABASE_URL=postgresql://u:$SECRET@old.example.org/db" >> "$F"
before=$(cat "$F")
out=$(python3 "$TOOL" "$F" SUPPORT_RO_DATABASE_URL --replace-host old.example.org 127.0.0.1 2>&1); rc=$?
[ "$rc" != 0 ] && [ "$(cat "$F")" = "$before" ] && ok "key set twice refused" || bad "key set twice (rc=$rc)"

# 4. export prefix, quotes and no userinfo.
printf '%s\n' "export DB_URL=\"postgres://old.example.org/db\"" > "$F"
python3 "$TOOL" "$F" DB_URL --replace-host OLD.example.org new.example.org >/dev/null 2>&1
[ "$(cat "$F")" = 'export DB_URL="postgres://new.example.org/db"' ] && ok "export and quotes kept" || bad "export and quotes: $(cat "$F")"

# 5. --replace-db swaps the database name only (#2091).
seed
out=$(python3 "$TOOL" "$F" SUPPORT_RO_DATABASE_URL --replace-db db dev_db 2>&1); rc=$?
want=$(printf '%s\n' "# support login" "SUPPORT_RO_DATABASE_URL=postgresql://ro_user:$SECRET@old.example.org:5432/dev_db?sslmode=require" \
  "SUPPORT_GH_TOKEN=ghp_$SECRET")
[ "$rc" = 0 ] && [ "$(cat "$F")" = "$want" ] && ok "db replaced, other bytes kept" || bad "db replaced (rc=$rc)"
case "$out" in *"$SECRET"*|*ro_user*|*5432*) bad "db success output printed a value" ;; *) ok "db success output prints no value" ;; esac
printf '%s\n' "export DB_URL=\"postgres://u:$SECRET@h/prod_db\"" > "$F"
python3 "$TOOL" "$F" DB_URL --replace-db prod_db dev_db >/dev/null 2>&1
[ "$(cat "$F")" = "export DB_URL=\"postgres://u:$SECRET@h/dev_db\"" ] && ok "db with export, quotes, no query" || bad "db export: $(cat "$F")"
refuse "db wrong old name" "$F" SUPPORT_RO_DATABASE_URL --replace-db other dev_db
refuse "db bad new name" "$F" SUPPORT_RO_DATABASE_URL --replace-db db 'a-b'
refuse "db new name with slash" "$F" SUPPORT_RO_DATABASE_URL --replace-db db 'a/b'
refuse "db name over 63 chars" "$F" SUPPORT_RO_DATABASE_URL --replace-db db "$(printf 'a%.0s' $(seq 64))"
refuse "db on key that is not a URL" "$F" SUPPORT_GH_TOKEN --replace-db db dev_db
printf '%s\n' "K=postgresql://u:p@h:5432" > "$F"
before=$(cat "$F")
python3 "$TOOL" "$F" K --replace-db db dev_db >/dev/null 2>&1; rc=$?
[ "$rc" != 0 ] && [ "$(cat "$F")" = "$before" ] && ok "URL with no database refused" || bad "no database (rc=$rc)"

# 6. --quote wraps an unquoted multi-word value in double quotes, no-op when already quoted, prints no value (#2339).
printf '%s\n' "# relay" "RELAY_LABEL=alpha playground $SECRET" "OTHER_TOKEN=tok_$SECRET" > "$F"
chmod 600 "$F"
out=$(python3 "$TOOL" "$F" RELAY_LABEL --quote 2>&1); rc=$?
want=$(printf '%s\n' "# relay" "RELAY_LABEL=\"alpha playground $SECRET\"" "OTHER_TOKEN=tok_$SECRET")
[ "$rc" = 0 ] && [ "$(cat "$F")" = "$want" ] && ok "quote wraps unquoted multi-word value" || bad "quote wrap (rc=$rc)"
[ "$out" = "quoted RELAY_LABEL" ] && ok "quote prints only 'quoted KEY'" || bad "quote output: $out"
case "$out" in *"$SECRET"*|*alpha*|*playground*) bad "quote output printed a value" ;; *) ok "quote output prints no value" ;; esac
mode=$(python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$F")
[ "$mode" = 600 ] && ok "quote keeps mode 600" || bad "quote mode is $mode"
[ -z "$(find "$TMP" -name '.set-env-key.*')" ] && ok "quote leaves no temp file" || bad "quote left temp file"

# Already double-quoted: no-op.
before=$(cat "$F")
out=$(python3 "$TOOL" "$F" RELAY_LABEL --quote 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(cat "$F")" = "$before" ] && ok "quote is no-op when already double-quoted" || bad "already double-quoted (rc=$rc)"
[ "$out" = "already quoted RELAY_LABEL" ] && ok "already double-quoted prints only 'already quoted KEY'" || bad "already double-quoted output: $out"

# Already single-quoted: no-op.
printf '%s\n' "RELAY_LABEL='alpha playground $SECRET'" > "$F"
before=$(cat "$F")
out=$(python3 "$TOOL" "$F" RELAY_LABEL --quote 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(cat "$F")" = "$before" ] && ok "quote is no-op when already single-quoted" || bad "already single-quoted (rc=$rc)"
[ "$out" = "already quoted RELAY_LABEL" ] && ok "already single-quoted prints only 'already quoted KEY'" || bad "already single-quoted output: $out"

# export prefix kept.
printf '%s\n' "export RELAY_LABEL=alpha playground" > "$F"
out=$(python3 "$TOOL" "$F" RELAY_LABEL --quote 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(cat "$F")" = 'export RELAY_LABEL="alpha playground"' ] && ok "quote keeps export prefix" || bad "quote export: $(cat "$F")"

# Unquoted single-word value: no-op.
printf '%s\n' "RELAY_LABEL=singleword" > "$F"
before=$(cat "$F")
out=$(python3 "$TOOL" "$F" RELAY_LABEL --quote 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(cat "$F")" = "$before" ] && ok "quote is no-op when value has no space" || bad "quote single-word (rc=$rc)"

# Embedded double-quote/backslash escaped and CRLF preserved.
printf 'RELAY_LABEL=a "b" \\c\r\n' > "$F"
out=$(python3 "$TOOL" "$F" RELAY_LABEL --quote 2>&1); rc=$?
want=$(printf 'RELAY_LABEL="a \\"b\\" \\\\c"\r\n')
[ "$rc" = 0 ] && [ "$(cat "$F")" = "$want" ] && ok "quote escapes backslash/quote and keeps CRLF" || bad "quote escape/CRLF (rc=$rc)"

# Missing key, duplicate key, extra arg refused with no value printed.
refuse "quote missing key" "$F" NO_SUCH_KEY --quote
refuse "quote extra argument" "$F" SUPPORT_GH_TOKEN --quote extra
seed
printf '%s\n' "DUP_KEY=one two $SECRET" "DUP_KEY=three four $SECRET" >> "$F"
before=$(cat "$F")
out=$(python3 "$TOOL" "$F" DUP_KEY --quote 2>&1); rc=$?
[ "$rc" != 0 ] && [ "$(cat "$F")" = "$before" ] && ok "quote duplicate key refused" || bad "quote duplicate key (rc=$rc)"
case "$out" in *"$SECRET"*|*one*|*three*) bad "quote duplicate key printed a value" ;; *) ok "quote duplicate key prints no value" ;; esac

# atomic_write chowns before it chmods, so setuid/setgid bits survive an owner change.
order=$(python3 - "$TOOL" "$TMP" <<'PY'
import importlib.machinery, importlib.util, os, sys
loader = importlib.machinery.SourceFileLoader("sek", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("sek", loader))
loader.exec_module(mod)
calls = []
real_chmod = os.chmod
os.chown = lambda *a: calls.append("chown")
os.chmod = lambda *a: (calls.append("chmod"), real_chmod(*a))[1]
target = os.path.join(sys.argv[2], "order.env")
open(target, "w").write("A=1\n")
st = os.stat(target)
other = type("S", (), {"st_uid": st.st_uid + 1, "st_gid": st.st_gid, "st_mode": st.st_mode})()
mod.atomic_write(target, other, [b"A=1"])
print(" ".join(calls))
PY
)
[ "$order" = "chown chmod" ] && ok "chown runs before chmod" || bad "chown/chmod order: $order"

echo "set-env-key: $pass passed, $fail failed"
[ "$fail" = 0 ]
