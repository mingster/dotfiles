#!/usr/bin/env bash
# env-peek.py: masks secrets, shows short plain values, and fingerprints non dotenv files. Fake values only.
here=$(cd "$(dirname "$0")/../.." && pwd)
peek="$here/templates/agent-team/.claude/bin/env-peek.py"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
pass=0; fail=0
check() { if [ "$2" = 0 ]; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; fi; }
fp() { printf %s "$1" | shasum -a 256 | cut -c1-8; }
# has <output> <regex>; lacks <output> <fixed string>. Neither prints the output.
has() { grep -qE -- "$2" <<<"$1" && echo 0 || echo 1; }
lacks() { grep -qF -- "$2" <<<"$1" && echo 1 || echo 0; }

S_PLAIN=fake-not-real-1; S_TOKEN=fake-token-value; S_URLPW=fakeurlpw; S_URLUSER=fakeurluser
S_KVPW=fakekvpw; S_KVUSER=fakekvuser; S_QUOTED="fake quoted secret"
cat >"$tmp/.env" <<ENV
# a comment
PLAIN=short
API_TOKEN=$S_TOKEN
DATABASE_URL=postgres://$S_URLUSER:$S_URLPW@db.example.com:5432/app
MSSQL=sqlserver://host:1433;database=app_test;user=$S_KVUSER;password=$S_KVPW
QUOTED_PASSWORD="$S_QUOTED"
QUOTED_PLAIN='two words'
EMPTY=
ENV

out=$(python3 "$peek" "$tmp/.env" PLAIN API_TOKEN DATABASE_URL MSSQL QUOTED_PASSWORD QUOTED_PLAIN EMPTY ABSENT)
line() { grep "^$1 = " <<<"$out"; }

check "short plain value shown" "$([ "$(line PLAIN)" = "PLAIN = short" ] && echo 0 || echo 1)"
check "secret named key masked with length and fingerprint" "$([ "$(line API_TOKEN)" = "API_TOKEN = <set, ${#S_TOKEN} chars, fp $(fp "$S_TOKEN")>" ] && echo 0 || echo 1)"
check "secret value not printed" "$(lacks "$out" "$S_TOKEN")"
url=$(line DATABASE_URL)
check "URL masked to its scheme" "$([ "$url" = "DATABASE_URL = postgres://***  (fp $(fp "postgres://$S_URLUSER:$S_URLPW@db.example.com:5432/app"))" ] && echo 0 || echo 1)"
check "URL credentials not printed" "$([ "$(lacks "$url" "$S_URLUSER")" = 0 ] && lacks "$url" "$S_URLPW" || echo 1)"
check "URL line carries a fingerprint" "$(has "$url" '\(fp [0-9a-f]{8}\)$')"
kv=$(line MSSQL)
check "connection string masked to its scheme" "$([ "$kv" = "MSSQL = sqlserver://***  (fp $(fp "sqlserver://host:1433;database=app_test;user=$S_KVUSER;password=$S_KVPW"))" ] && echo 0 || echo 1)"
check "key value credentials not printed" "$([ "$(lacks "$kv" "$S_KVPW")" = 0 ] && lacks "$kv" "$S_KVUSER" || echo 1)"
check "quoted secret masked" "$([ "$(line QUOTED_PASSWORD)" = "QUOTED_PASSWORD = <set, ${#S_QUOTED} chars, fp $(fp "$S_QUOTED")>" ] && echo 0 || echo 1)"
check "quoted plain value loses its quotes" "$([ "$(line QUOTED_PLAIN)" = "QUOTED_PLAIN = two words" ] && echo 0 || echo 1)"
check "empty key" "$([ "$(line EMPTY)" = "EMPTY = <empty>" ] && echo 0 || echo 1)"
check "missing key" "$([ "$(line ABSENT)" = "ABSENT = <missing>" ] && echo 0 || echo 1)"

# Fail closed: every leak case from the two #2146 Reviews, plus # and ; in a password.
# Each line must be exactly "KEY = <scheme>://***  (fp <fp>)" (or "***" with no known scheme), so no
# secret part can show. The lacks sweep strips the "(fp ...)" suffix first: abc and 12345 are valid hex.
leak=(
  "R2_DOTTED_PW|postgres://s3cret.pass?x=abc@db.example.com/prod|postgres://***|s3cret pass abc example"
  "R2_PORT_PW|postgres://app.user:12345?x=abc@db.example.com/prod|postgres://***|app.user 12345 abc example"
  "R2_NO_SCHEME|app.user:12345?x=abc@db.example.com|***|app.user 12345 abc example"
  "R2_AT_IN_PW|redis://:p@ssw0rd/0|redis://***|p@ss ssw0rd"
  "R2_LATER_AT|redis://u:p@s.s?x=a@h.example.com|redis://***|s.s h.example"
  "R1_MSSQL_AT|sqlserver://dbhost;databaseName=app;user=alice;password=correct@horse|sqlserver://***|dbhost alice correct horse"
  "R1_PW_AT|sqlserver://dbhost;user=bob;password=x@Sup3rSecret|sqlserver://***|Sup3rSecret bob dbhost"
  "R1_USER_AT|sqlserver://dbhost;user=alice@corp.com;password=pw|sqlserver://***|alice corp.com"
  "R1_DOTTED_TAIL|postgres://u:correct@horse.staple@db.example.com/app|postgres://***|correct horse staple example"
  "R1_IPV6|https://[2001:db8::1]:443/log?email=oncall@example.com|https://***|2001 db8 oncall example"
  "R1_IPV6_BARE|https://[::1]?email=oncall@example.com|https://***|::1 oncall example"
  "HASH_PW|postgres://app:pa#ss@db.example.com/prod|postgres://***|pa#ss example"
  "SEMI_PW|redis://:sec;ret@cache.example.com|redis://***|sec;ret ret@ example"
  "SEMI_NO_SCHEME|Server=dbhost;Password=se;cr3t|***|dbhost se;cr3t cr3t"
  "UNKNOWN_SCHEME|s3cret.pass://u:pw@db.example.com|***|s3cret example"
  "USER_PASS|admin:hunter2x|***|admin hunter2x"
  "ALLOWED_HOST_WITH_CREDS|http://u:pw@localhost:3000|http://***|localhost pw"
  "ALLOWED_HOST_LATER_AT|http://localhost:3000@db.example.com|http://***|localhost example"
)
: >"$tmp/leak.env"
for c in "${leak[@]}"; do IFS='|' read -r k v _ _ <<<"$c"; printf '%s=%s\n' "$k" "$v" >>"$tmp/leak.env"; done
lout=$(python3 "$peek" "$tmp/leak.env")
for c in "${leak[@]}"; do
  IFS='|' read -r k v want parts <<<"$c"
  got=$(grep "^$k = " <<<"$lout")
  check "$k: prints only $want and the fingerprint" "$([ "$got" = "$k = $want  (fp $(fp "$v"))" ] && echo 0 || echo 1)"
  bare=${got%  (fp *}; bare=${bare#"$k = "}; r=0
  for part in $parts; do [ "$(lacks "$bare" "$part")" = 0 ] || r=1; done
  check "$k: no secret part printed" "$r"
done

# The allowlist: only an exact known safe value prints in the clear.
printf 'LOCAL_URL=http://localhost:3000\nLOCAL_DB=postgres://127.0.0.1:5432\n' >"$tmp/safe.env"
safe=$(python3 "$peek" "$tmp/safe.env")
check "allowlisted local URL shown" "$(grep -qxF 'LOCAL_URL = http://localhost:3000' <<<"$safe" && echo 0 || echo 1)"
check "allowlisted local database shown" "$(grep -qxF 'LOCAL_DB = postgres://127.0.0.1:5432' <<<"$safe" && echo 0 || echo 1)"

all=$(python3 "$peek" "$tmp/.env")
check "no key args lists every key sorted" "$([ "$(cut -d' ' -f1 <<<"$all" | tr '\n' ' ')" = "API_TOKEN DATABASE_URL EMPTY MSSQL PLAIN QUOTED_PASSWORD QUOTED_PLAIN " ] && echo 0 || echo 1)"
long=$(printf 'x%.0s' $(seq 61))
printf 'LONG=%s\n' "$long" >"$tmp/long.env"
check "plain key with a value over 60 chars is masked" "$([ "$(python3 "$peek" "$tmp/long.env" LONG)" = "LONG = <set, 61 chars, fp $(fp "$long")>" ] && echo 0 || echo 1)"

# An IV joined to other letters is masked (#3499, #3535); an ordinary word holding "iv" is not.
iv_names="AESIVHEX AES_IVHEX hashivHex IVBASE64 MERCHANTIV DESIV ENCRYPTIONIV IVS ivs INIT_VECTOR initVector AESIVUTF8 IVOUTPUT IVINPUT MERCHANTIVUTF8"
iv_words="LIVE_MODE ARCHIVE_DIR DRIVER_NAME ACTIVE_ENV DELIVERY_URL IVORY_COLOR DIV1 APIVERSION UNIVERSE RECEIVER PIVOT"
for k in $iv_names $iv_words; do printf '%s=%s\n' "$k" "$S_PLAIN"; done >"$tmp/iv.env"
ivout=$(python3 "$peek" "$tmp/iv.env")
for k in $iv_names; do
  check "$k masked" "$(grep -qxF "$k = <set, ${#S_PLAIN} chars, fp $(fp "$S_PLAIN")>" <<<"$ivout" && echo 0 || echo 1)"
done
for k in $iv_words; do check "$k shown" "$(grep -qxF "$k = $S_PLAIN" <<<"$ivout" && echo 0 || echo 1)"; done

printf 'not a dotenv file, just text\n' >"$tmp/note.txt"
size=$(wc -c <"$tmp/note.txt" | tr -d " ")
nd=$(python3 "$peek" "$tmp/note.txt")
check "non dotenv file prints a fingerprint" "$([ "$nd" = "$tmp/note.txt: not a dotenv file; $size bytes, fp $(shasum -a 256 <"$tmp/note.txt" | cut -c1-8)" ] && echo 0 || echo 1)"
check "non dotenv file content not printed" "$(lacks "$nd" "just text")"

python3 "$peek" "$tmp/nope" >/dev/null 2>&1; rc=$?
check "missing file exits 1" "$([ "$rc" = 1 ] && echo 0 || echo 1)"

echo "env-peek: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
