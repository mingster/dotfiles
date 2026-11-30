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
check "URL credentials masked" "$(has "$url" '^DATABASE_URL = postgres://\*\*\*@db\.example\.com:5432  ')"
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

# #11396: URL userinfo fails closed. Every leak case from the #2145 Review, made-up values only.
P1='sec;ret'; P2='my pass'; P3='super'; P4='realpw11396'; P5='12345'; U1=fakeuser11396
printf '%s\n' \
  "SEMI=redis://:$P1@cache.example.com:6379/0" \
  "SEMI_USER=postgres://$U1:$P1@db.example.com/prod" \
  "SPACE=postgres://$U1:$P2@db.example.com/prod" \
  "AT_SEMI=redis://:p@ss;word@cache.example.com:6379/0" \
  "Q_IN_USER=redis://$U1:$P3?token=abc@host" \
  "Q_AMP_IN_USER=redis://$U1:$P3&pwd=abc@host" \
  "Q_DIGITS=redis://$U1:$P5?x=abc@host" \
  "LATER_AT=redis://:$P4@cache.example.com:6379/0?notify=ops@example.com" \
  "EMPTY_USER=redis://:$P4@cache.example.com:6379/0" \
  "EMAIL_Q=https://logs.example.com/ingest?email=oncall@example.com" \
  "SLASH_AT=redis://u:p@ss/word@host/0" \
  "NO_HOST=redis://:$P4@" \
  "BAD_HOST=redis://:$P4@bad host/0" \
  "KV_AT=Server=db;User Id=$U1;Password=p@ss11396" \
  "Q_NAME_URL=https://api.example.com/v1?api_key=$P4" \
  "DB_PASSWORD_URL=postgres://$U1:$P4@db.example.com/app" \
  "KV_URL_AT=sqlserver://dbhost;databaseName=app;user=alice;password=correct@horse" \
  "KV_URL_AT_DOTTED=sqlserver://dbhost;databaseName=app;pass=x@Sup3rFake.example" \
  "KV_URL_USER_AT=sqlserver://dbhost;databaseName=app;user=alice@corp.example;password=fakepw" \
  "IPV6_EMAIL=https://[2001:db8::1]:443/log?email=oncall@example.com" \
  "IPV6_BARE_EMAIL=https://[::1]?email=oncall@example.com" >"$tmp/urls.env"
u=$(python3 "$peek" "$tmp/urls.env")
ul() { grep "^$1 = " <<<"$u"; }
# no <line> <fixed string>...: 0 when the line holds none of them.
no() { local l=$1 s; shift; for s in "$@"; do [ "$(lacks "$l" "$s")" = 0 ] || { echo 1; return; }; done; echo 0; }
check "; in password: scheme and host only" "$(has "$(ul SEMI)" '^SEMI = redis://\*\*\*@cache\.example\.com:6379  \(fp [0-9a-f]{8}\)$')"
check "; in password: user and password not printed" "$(no "$(ul SEMI_USER)" "$U1" "sec" "ret")"
check "space in password: scheme and host only" "$(has "$(ul SPACE)" '^SPACE = postgres://\*\*\*@db\.example\.com  ')"
check "space in password: not printed" "$(no "$(ul SPACE)" "$U1" "my" "pass")"
check "@ and ; in password: host from the last @" "$(has "$(ul AT_SEMI)" '^AT_SEMI = redis://\*\*\*@cache\.example\.com:6379  ')"
check "@ and ; in password: no part printed" "$(no "$(ul AT_SEMI)" "ss;word" "word")"
check "?token= in userinfo: masked whole" "$(no "$(ul Q_IN_USER)" "$U1" "$P3" "abc")"
check "&pwd= in userinfo: masked whole" "$(no "$(ul Q_AMP_IN_USER)" "$U1" "$P3" "abc")"
check "digits then ? in password: not printed" "$(no "$(ul Q_DIGITS)" "$P5" "abc")"
check "later @ in the query keeps the real host" "$(has "$(ul LATER_AT)" '^LATER_AT = redis://\*\*\*@cache\.example\.com:6379  ')"
check "later @ in the query: password not printed" "$(no "$(ul LATER_AT)" "$P4")"
check "empty user: scheme and host only" "$(has "$(ul EMPTY_USER)" '^EMPTY_USER = redis://\*\*\*@cache\.example\.com:6379  ')"
check "empty user: password not printed" "$(no "$(ul EMPTY_USER)" "$P4")"
check "email in query keeps the host" "$(has "$(ul EMAIL_Q)" '^EMAIL_Q = https://logs\.example\.com/\*\*\*  ')"
check "email in query: no fake credentials" "$(no "$(ul EMAIL_Q)" '***@' '***:***')"
check "/ and @ in password: no part printed" "$(no "$(ul SLASH_AT)" "@ss" "word")"
check "no host after @: whole value masked" "$(has "$(ul NO_HOST)" '^NO_HOST = \*\*\*  \(fp [0-9a-f]{8}\)$')"
check "host that is not host shaped: whole value masked" "$(has "$(ul BAD_HOST)" '^BAD_HOST = \*\*\*  ')"
check "key value password with @ not printed" "$(no "$(ul KV_AT)" "ss11396" "$U1")"
check "secret query name masks the whole value" "$(no "$(ul Q_NAME_URL)" "$P4" "api.example.com")"
check "secret key name masks a URL value whole" "$(has "$(ul DB_PASSWORD_URL)" '^DB_PASSWORD_URL = <set, [0-9]+ chars, fp [0-9a-f]{8}>$')"
check "; key=value URL with @ in the password: whole value masked" "$(has "$(ul KV_URL_AT)" '^KV_URL_AT = \*\*\*  ')"
check "; key=value URL: no password tail" "$(no "$(ul KV_URL_AT)" "horse" "alice")"
check "; key=value URL: no dotted password tail" "$(no "$(ul KV_URL_AT_DOTTED)" "Sup3rFake")"
check "; key=value URL: no user domain" "$(no "$(ul KV_URL_USER_AT)" "corp.example" "fakepw")"
check "IPv6 host with a later @ is kept whole" "$(has "$(ul IPV6_EMAIL)" '^IPV6_EMAIL = https://\[2001:db8::1\]/\*\*\*  ')"
check "bare IPv6 host with a later @ is kept whole" "$(has "$(ul IPV6_BARE_EMAIL)" '^IPV6_BARE_EMAIL = https://\[::1\]/\*\*\*  ')"

echo "env-peek: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
