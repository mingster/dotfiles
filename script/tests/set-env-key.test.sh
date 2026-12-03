#!/usr/bin/env bash
# Behavioral tests for script/set-env-key.py (#2083): it swaps one URL host in place, keeps every other byte,
# the mode and the owner, and never prints a value, on success or on any refusal.
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TOOL="$ROOT/script/set-env-key.py"
TMP="$(mktemp -d)"
trap 'chmod -R u+rwx "$TMP" 2>/dev/null || true; rm -rf "$TMP"' EXIT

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

# 6. --quote mode (R1 to R6) and atomic_write hardening (W1 to W3) (#2339).
QF="$TMP/quote.env"
OUT="$TMP/out.txt"
ERR="$TMP/err.txt"
BEFORE="$TMP/before.env"
WANT="$TMP/want.env"

check_no_leak() {
  local label="$1" out_f="$2" err_f="$3"; shift 3
  local leaked=0 tok
  for tok in "$@"; do
    [ -n "$tok" ] || continue
    if grep -Fq -- "$tok" "$out_f" "$err_f"; then
      leaked=1
      bad "$label leaked fixture token"
      break
    fi
  done
  [ "$leaked" = 0 ] && ok "$label prints no fixture value"
}

check_mode_and_clean() {
  local label="$1" file="$2" dir="$3"
  local mode
  mode=$(python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$file")
  [ "$mode" = 600 ] && ok "$label keeps mode 600" || bad "$label mode is $mode"
  [ -z "$(find "$dir" -maxdepth 1 -name '.set-env-key.*')" ] && ok "$label leaves no temp file" || bad "$label left temp file"
}

quote_ok() {
  local label="$1" line="$2" want_line="$3" want_out="$4" want_rt="$5" leak_tok="$6"
  printf '%s\n%s\n%s\n' "# relay" "$line" "OTHER=tok_$SECRET" > "$QF"
  chmod 600 "$QF"
  printf '%s\n%s\n%s\n' "# relay" "$want_line" "OTHER=tok_$SECRET" > "$WANT"
  python3 "$TOOL" "$QF" KEY --quote >"$OUT" 2>"$ERR"; local rc=$?
  local got_out got_err got_rt
  got_out=$(cat "$OUT")
  got_err=$(cat "$ERR")
  if [ "$rc" = 0 ] && [ "$got_out" = "$want_out" ] && [ -z "$got_err" ] && cmp -s "$QF" "$WANT"; then
    ok "$label"
  else
    bad "$label (rc=$rc out='$got_out' err='$got_err')"
  fi
  check_no_leak "$label" "$OUT" "$ERR" "$SECRET" "$leak_tok"
  check_mode_and_clean "$label" "$QF" "$TMP"
  got_rt=$(bar=EXPANDED F="$QF" sh -c '. "$F"; printf "%sX" "$KEY"' _ a b c d EXPANDED); local sh_rc=$?
  if [ "$sh_rc" = 0 ] && [ "$got_rt" = "${want_rt}X" ]; then
    ok "$label round trip"
  else
    bad "$label round trip (rc=$sh_rc got='$got_rt')"
  fi
}

quote_refuse() {
  local label="$1" line="$2" want_rc="$3" want_err="$4" leak_tok="$5"; shift 5
  printf '%s\n%s\n%s\n' "# relay" "$line" "OTHER=tok_$SECRET" > "$QF"
  chmod 600 "$QF"
  cp "$QF" "$BEFORE"
  python3 "$TOOL" "$QF" KEY --quote "$@" >"$OUT" 2>"$ERR"; local rc=$?
  local got_out got_err
  got_out=$(cat "$OUT")
  got_err=$(cat "$ERR")
  if [ "$rc" = "$want_rc" ] && [ -z "$got_out" ] && grep -Fq -- "$want_err" "$ERR" && cmp -s "$QF" "$BEFORE"; then
    ok "$label"
  else
    bad "$label (rc=$rc out='$got_out' err='$got_err')"
  fi
  check_no_leak "$label" "$OUT" "$ERR" "$SECRET" "$leak_tok"
}

# T1: unquoted multi-word value wrapped in single quotes (R6).
quote_ok "T1 multi-word wrap" \
  "KEY=alpha playground" \
  "KEY='alpha playground'" \
  "quoted KEY" \
  "alpha playground" \
  "playground"

# T2: export prefix and CRLF line ending preserved (R6).
printf 'export KEY=alpha playground\r\nOTHER=tok_%s\r\n' "$SECRET" > "$QF"
chmod 600 "$QF"
printf "export KEY='alpha playground'\r\nOTHER=tok_%s\r\n" "$SECRET" > "$WANT"
python3 "$TOOL" "$QF" KEY --quote >"$OUT" 2>"$ERR"; rc=$?
if [ "$rc" = 0 ] && [ "$(cat "$OUT")" = "quoted KEY" ] && [ ! -s "$ERR" ] && cmp -s "$QF" "$WANT"; then
  ok "T2 export and CRLF kept"
else
  bad "T2 export and CRLF (rc=$rc out='$(cat "$OUT")' err='$(cat "$ERR")')"
fi
check_no_leak "T2 export and CRLF" "$OUT" "$ERR" "$SECRET" "playground"
check_mode_and_clean "T2 export and CRLF" "$QF" "$TMP"
tr -d '\r' < "$QF" > "$TMP/t2.lf"
got_t2=$(F="$TMP/t2.lf" sh -c '. "$F"; printf "%sX" "$KEY"'); t2_rc=$?
[ "$t2_rc" = 0 ] && [ "$got_t2" = "alpha playgroundX" ] && ok "T2 round trip" || bad "T2 round trip (rc=$t2_rc)"

# T3: trailing spaces kept byte for byte outside single quotes (R6).
quote_ok "T3 trailing spaces kept" \
  "KEY=alpha playground  " \
  "KEY='alpha playground'  " \
  "quoted KEY" \
  "alpha playground" \
  "playground"

# T4: already double-quoted and already single-quoted values are no-ops (R1).
quote_ok "T4a already double-quoted" \
  'KEY="alpha playground"' \
  'KEY="alpha playground"' \
  "already quoted KEY" \
  "alpha playground" \
  "playground"
quote_ok "T4b already single-quoted" \
  "KEY='alpha playground'" \
  "KEY='alpha playground'" \
  "already quoted KEY" \
  "alpha playground" \
  "playground"

# T5: already quoted with trailing space (R1).
quote_ok "T5 quoted with trailing space" \
  'KEY="alpha playground" ' \
  'KEY="alpha playground" ' \
  "already quoted KEY" \
  "alpha playground" \
  "playground"

# T6: already quoted with inline comment (R1).
quote_ok "T6 quoted with comment" \
  'KEY="alpha playground" # note' \
  'KEY="alpha playground" # note' \
  "already quoted KEY" \
  "alpha playground" \
  "playground"

# T7: already double-quoted with escaped quote (R1).
quote_ok "T7 escaped quote in double quotes" \
  'KEY="a \" b"' \
  'KEY="a \" b"' \
  "already quoted KEY" \
  'a " b' \
  'a " b'

# T8: single word with trailing space or comment is a no-op (R3).
quote_ok "T8a singleword with trailing space" \
  "KEY=singleword " \
  "KEY=singleword " \
  "nothing to quote KEY" \
  "singleword" \
  "singleword"
quote_ok "T8b singleword with comment" \
  "KEY=singleword # note" \
  "KEY=singleword # note" \
  "nothing to quote KEY" \
  "singleword" \
  "singleword"

# T9: empty value is a no-op (R3).
quote_ok "T9 empty value" \
  "KEY=" \
  "KEY=" \
  "nothing to quote KEY" \
  "" \
  ""

# T10: partial or mixed double quoting refused (R2).
quote_refuse "T10 mixed double quoting" \
  'KEY="alpha" playground "beta"' \
  1 \
  "has mixed quoting" \
  "playground"

# T11: embedded single quote refused (R2).
quote_refuse "T11 embedded single quote" \
  "KEY=it's broken" \
  1 \
  "has mixed quoting" \
  "broken"

# T12: dollar sign stays literal inside single quotes (R6).
quote_ok "T12 dollar sign literal" \
  'KEY=cost $5 playground' \
  "KEY='cost \$5 playground'" \
  "quoted KEY" \
  'cost $5 playground' \
  "playground"

# T13: command substitution and backticks stay literal and never execute (R6).
M1="$TMP/marker1"
M2="$TMP/marker2"
T13_VAL="run \$(touch $M1) and \`touch $M2\`"
quote_ok "T13 command substitution literal" \
  "KEY=$T13_VAL" \
  "KEY='$T13_VAL'" \
  "quoted KEY" \
  "$T13_VAL" \
  "touch"
if [ ! -e "$M1" ] && [ ! -e "$M2" ]; then
  ok "T13 no command substitution side effects"
else
  bad "T13 marker file created"
fi

# T14: backslash stays literal inside single quotes (R6).
quote_ok "T14 backslash literal" \
  'KEY=foo \$bar baz' \
  "KEY='foo \\\$bar baz'" \
  "quoted KEY" \
  'foo \$bar baz' \
  "baz"

# T14b: leading space (R4) and multi-word value with comment (R5) refused.
quote_refuse "T14b leading space" \
  "KEY= alpha beta" \
  1 \
  "starts with a space" \
  "beta"
quote_refuse "T14b comment after unquoted multi-word" \
  "KEY=alpha beta # note" \
  1 \
  "has a comment after an unquoted value" \
  "beta"

# T15: read-only directory causes clean atomic_write error without traceback (W1).
if [ "$(id -u)" -eq 0 ]; then
  echo "skip T15 read-only folder (running as root; chmod 500 does not block mkstemp)"
else
  RODIR="$TMP/rodir"
  mkdir -p "$RODIR"
  ROFILE="$RODIR/secret.env"
  printf 'KEY=alpha playground %s\n' "$SECRET" > "$ROFILE"
  chmod 600 "$ROFILE"
  cp "$ROFILE" "$BEFORE"
  chmod 500 "$RODIR"
  python3 "$TOOL" "$ROFILE" KEY --quote >"$OUT" 2>"$ERR"; rc=$?
  chmod 700 "$RODIR"
  if [ "$rc" = 1 ] && [ ! -s "$OUT" ] && grep -Fq "cannot write" "$ERR" && ! grep -Fq "Traceback" "$ERR" \
     && cmp -s "$ROFILE" "$BEFORE" && [ -z "$(find "$RODIR" -maxdepth 1 -name '.set-env-key.*')" ]; then
    ok "T15 read-only folder fails cleanly"
  else
    bad "T15 read-only folder (rc=$rc err='$(cat "$ERR")')"
  fi
  check_no_leak "T15 read-only folder" "$OUT" "$ERR" "$SECRET" "playground"
fi

# T16: failed unlink during cleanup never hides the first OSError from os.replace (W2).
T16DIR="$TMP/t16"
mkdir -p "$T16DIR"
T16FILE="$T16DIR/secret.env"
printf 'KEY=alpha playground %s\n' "$SECRET" > "$T16FILE"
chmod 600 "$T16FILE"
cp "$T16FILE" "$BEFORE"
python3 - "$TOOL" "$T16FILE" >"$OUT" 2>"$ERR" <<'PY'
import errno, importlib.machinery, importlib.util, os, sys
loader = importlib.machinery.SourceFileLoader("sek", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("sek", loader))
loader.exec_module(mod)
def bad_replace(*a):
    raise OSError(errno.EIO, "replace failed")
def bad_unlink(*a):
    raise OSError(errno.EPERM, "unlink failed")
os.replace = bad_replace
os.unlink = bad_unlink
target = sys.argv[2]
st = os.stat(target)
mod.atomic_write(target, st, [b"KEY='alpha playground'\n"])
PY
rc=$?
if [ "$rc" = 1 ] && [ ! -s "$OUT" ] && grep -Fq "cannot write" "$ERR" && grep -Fq "replace failed" "$ERR" \
   && ! grep -Fq "unlink failed" "$ERR" && ! grep -Fq "Traceback" "$ERR" && cmp -s "$T16FILE" "$BEFORE"; then
  ok "T16 unlink failure does not hide replace error"
else
  bad "T16 unlink hides error (rc=$rc err='$(cat "$ERR")')"
fi
check_no_leak "T16 unlink error" "$OUT" "$ERR" "$SECRET" "playground"

# T17: atomic_write chowns before it chmods so setuid/setgid mode bits survive (W3).
order=$(python3 - "$TOOL" "$TMP" <<'PY'
import importlib.machinery, importlib.util, os, sys
loader = importlib.machinery.SourceFileLoader("sek", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("sek", loader))
loader.exec_module(mod)
calls = []
real_chmod = os.chmod
os.chown = lambda *a: calls.append(("chown", a[1], a[2]))
os.chmod = lambda *a: (calls.append(("chmod", oct(a[1]))), real_chmod(a[0], a[1] & 0o777))[1]
target = os.path.join(sys.argv[2], "order.env")
open(target, "w").write("A=1\n")
st = os.stat(target)
other = type("S", (), {"st_uid": st.st_uid + 1, "st_gid": st.st_gid, "st_mode": 0o102600})()
mod.atomic_write(target, other, [b"A=1"])
print(calls[0][0], calls[1][0], calls[1][1])
PY
)
[ "$order" = "chown chmod 0o2600" ] && ok "T17 chown runs before chmod with mode bits" || bad "T17 chown/chmod order: $order"

# T18: missing key refused with stderr reason.
printf 'OTHER=tok_%s\n' "$SECRET" > "$QF"
chmod 600 "$QF"
cp "$QF" "$BEFORE"
python3 "$TOOL" "$QF" NO_SUCH_KEY --quote >"$OUT" 2>"$ERR"; rc=$?
if [ "$rc" = 1 ] && [ ! -s "$OUT" ] && grep -Fq "is not set" "$ERR" && cmp -s "$QF" "$BEFORE"; then
  ok "T18 missing key refused with reason"
else
  bad "T18 missing key (rc=$rc err='$(cat "$ERR")')"
fi
check_no_leak "T18 missing key" "$OUT" "$ERR" "$SECRET"

# T19: duplicate key refused with stderr reason.
printf 'KEY=one two %s\nKEY=three four %s\n' "$SECRET" "$SECRET" > "$QF"
chmod 600 "$QF"
cp "$QF" "$BEFORE"
python3 "$TOOL" "$QF" KEY --quote >"$OUT" 2>"$ERR"; rc=$?
if [ "$rc" = 1 ] && [ ! -s "$OUT" ] && grep -Fq "set more than once" "$ERR" && cmp -s "$QF" "$BEFORE"; then
  ok "T19 duplicate key refused with reason"
else
  bad "T19 duplicate key (rc=$rc err='$(cat "$ERR")')"
fi
check_no_leak "T19 duplicate key" "$OUT" "$ERR" "$SECRET" "one" "three"

# T20: extra argument after --quote refused with exit 2 and usage.
quote_refuse "T20 extra argument after --quote" \
  "KEY=alpha playground" \
  2 \
  "usage:" \
  "playground" \
  "extra"

echo "set-env-key: $pass passed, $fail failed"
[ "$fail" = 0 ]
