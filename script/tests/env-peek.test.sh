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
check "URL credentials masked" "$(has "$url" 'postgres://\*\*\*:\*\*\*@db\.example\.com:5432/app')"
check "URL credentials not printed" "$([ "$(lacks "$url" "$S_URLUSER")" = 0 ] && lacks "$url" "$S_URLPW" || echo 1)"
check "URL line carries a fingerprint" "$(has "$url" '\(fp [0-9a-f]{8}\)$')"
kv=$(line MSSQL)
check ";password= masked" "$(has "$kv" ';password=\*\*\*')"
check "user= masked" "$(has "$kv" ';user=\*\*\*')"
check "key value credentials not printed" "$([ "$(lacks "$kv" "$S_KVPW")" = 0 ] && lacks "$kv" "$S_KVUSER" || echo 1)"
check "key value keeps non secret parts" "$(has "$kv" 'sqlserver://host:1433;database=app_test')"
check "quoted secret masked" "$([ "$(line QUOTED_PASSWORD)" = "QUOTED_PASSWORD = <set, ${#S_QUOTED} chars, fp $(fp "$S_QUOTED")>" ] && echo 0 || echo 1)"
check "quoted plain value loses its quotes" "$([ "$(line QUOTED_PLAIN)" = "QUOTED_PLAIN = two words" ] && echo 0 || echo 1)"
check "empty key" "$([ "$(line EMPTY)" = "EMPTY = <empty>" ] && echo 0 || echo 1)"
check "missing key" "$([ "$(line ABSENT)" = "ABSENT = <missing>" ] && echo 0 || echo 1)"

# URL shapes (#11396): empty user, user and password, special character password, no password. Fake values only.
P_EMPTY=fakeemptyuserpw; P_BOTH=fakebothpw; P_SPECIAL='fa/ke@pw:#1'; U_ONLY=fakeonlyuser; U_BOTH=fakebothuser
cat >"$tmp/url.env" <<ENV
REDIS_EMPTY=redis://:$P_EMPTY@cache.example.com:6379/0
REDIS_BOTH=redis://$U_BOTH:$P_BOTH@cache.example.com:6379
PG_SPECIAL=postgres://fakeuser:$P_SPECIAL@db.example.com:5432/app
PG_NOPW=postgres://$U_ONLY@db.example.com:5432/app
NO_CREDS=https://api.example.com/v1
QUERY_AT=postgres://fakeuser:fakepw@db.example.com/app?password=@@@fakequerysecret
TOKEN_AT=https://api.example.com/v1?token=@faketokentail
SEMI=postgres://fakesemiuser:fake;semi@db.example.com/prod
SPACE=postgres://fakespaceuser:fake space@db.example.com/prod
QMARK=redis://fakeqmarkuser:fakeq?token=abc@cache.example.com
ENV
uout=$(python3 "$peek" "$tmp/url.env")
uline() { grep "^$1 = " <<<"$uout"; }
check "empty user URL masks the password" "$(lacks "$(uline REDIS_EMPTY)" "$P_EMPTY")"
check "empty user URL keeps the host" "$(has "$(uline REDIS_EMPTY)" '@cache\.example\.com:6379/0')"
check "user and password URL masks both" "$([ "$(lacks "$(uline REDIS_BOTH)" "$P_BOTH")" = 0 ] && lacks "$(uline REDIS_BOTH)" "$U_BOTH" || echo 1)"
check "special character password fully masked" "$([ "$(lacks "$(uline PG_SPECIAL)" "fa/ke")" = 0 ] && [ "$(lacks "$(uline PG_SPECIAL)" "pw:#1")" = 0 ] && lacks "$(uline PG_SPECIAL)" "ke@pw" || echo 1)"
check "special character URL keeps the host" "$(has "$(uline PG_SPECIAL)" '@db\.example\.com:5432/app')"
check "user only URL masks the user" "$(lacks "$(uline PG_NOPW)" "$U_ONLY")"
check "query password holding @ is fully masked" "$([ "$(lacks "$(uline QUERY_AT)" fakequerysecret)" = 0 ] && lacks "$(uline QUERY_AT)" fakepw || echo 1)"
check "query token starting with @ is fully masked" "$(lacks "$(uline TOKEN_AT)" faketokentail)"
check "password with a semicolon fully masked" "$([ "$(lacks "$(uline SEMI)" fakesemiuser)" = 0 ] && [ "$(lacks "$(uline SEMI)" "fake;semi")" = 0 ] && lacks "$(uline SEMI)" "semi@" || echo 1)"
check "password with a space fully masked" "$([ "$(lacks "$(uline SPACE)" fakespaceuser)" = 0 ] && lacks "$(uline SPACE)" "fake space" || echo 1)"
check "password holding a query-like token still masked" "$([ "$(lacks "$(uline QMARK)" fakeqmarkuser)" = 0 ] && lacks "$(uline QMARK)" fakeq || echo 1)"
check "URL with no credentials is unchanged" "$(has "$(uline NO_CREDS)" '^NO_CREDS = https://api\.example\.com/v1  \(fp ')"

all=$(python3 "$peek" "$tmp/.env")
check "no key args lists every key sorted" "$([ "$(cut -d' ' -f1 <<<"$all" | tr '\n' ' ')" = "API_TOKEN DATABASE_URL EMPTY MSSQL PLAIN QUOTED_PASSWORD QUOTED_PLAIN " ] && echo 0 || echo 1)"
long=$(printf 'x%.0s' $(seq 61))
printf 'LONG=%s\n' "$long" >"$tmp/long.env"
check "plain key with a value over 60 chars is masked" "$([ "$(python3 "$peek" "$tmp/long.env" LONG)" = "LONG = <set, 61 chars, fp $(fp "$long")>" ] && echo 0 || echo 1)"

printf 'not a dotenv file, just text\n' >"$tmp/note.txt"
size=$(wc -c <"$tmp/note.txt" | tr -d " ")
nd=$(python3 "$peek" "$tmp/note.txt")
check "non dotenv file prints a fingerprint" "$([ "$nd" = "$tmp/note.txt: not a dotenv file; $size bytes, fp $(shasum -a 256 <"$tmp/note.txt" | cut -c1-8)" ] && echo 0 || echo 1)"
check "non dotenv file content not printed" "$(lacks "$nd" "just text")"

python3 "$peek" "$tmp/nope" >/dev/null 2>&1; rc=$?
check "missing file exits 1" "$([ "$rc" = 1 ] && echo 0 || echo 1)"

echo "env-peek: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
