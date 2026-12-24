#!/usr/bin/env bash
# Tests for script/wait-pr-checks.sh with a fake gh on PATH (#2938).
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
# Fake gh: `pr view` prints the next line of states.txt (the last line repeats); `pr checks` logs and exits CHECKS_EXIT.
cat > "$tmp/bin/gh" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$T/gh.log"
case "$1 $2" in
  "pr view")
    [ -z "${VIEW_FAIL:-}" ] || exit 1
    n=$(grep -c '^pr view' "$T/gh.log")
    line=$(sed -n "${n}p" "$T/states.txt"); [ -n "$line" ] || line=$(tail -1 "$T/states.txt")
    echo "$line" ;;
  "pr checks") exit "${CHECKS_EXIT:-0}" ;;
  *) exit 1 ;;
esac
FAKE
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" T="$tmp" WAIT_PR_MERGEABLE_SLEEP=0

pass=0; fail=0
run() { # name expected_exit output_regex [env...]
  local name=$1 want=$2 re=$3; shift 3
  : > "$tmp/gh.log"
  out=$(env "$@" "$here/wait-pr-checks.sh" 41 --repo o/r 2>&1); code=$?
  if [ "$code" = "$want" ] && grep -qE -- "$re" <<<"$out"; then pass=$((pass+1)); echo "ok   $name"
  else fail=$((fail+1)); echo "FAIL $name (exit $code)"; echo "$out"; fi
}

echo 'CONFLICTING mingster/issue-41' > "$tmp/states.txt"
run "conflicting PR fails fast" 3 '^CONFLICTING: merge origin/main first \(PR 41, branch mingster/issue-41\)'
if ! grep -q 'pr checks' "$tmp/gh.log"; then pass=$((pass+1)); echo "ok   conflicting PR never watches checks"
else fail=$((fail+1)); echo "FAIL conflicting PR watched checks"; fi

echo 'MERGEABLE b' > "$tmp/states.txt"
run "mergeable PR watches checks and passes" 0 '' CHECKS_EXIT=0
if grep -q 'pr checks 41 --repo o/r --watch --fail-fast' "$tmp/gh.log"; then pass=$((pass+1)); echo "ok   watch passes repo and fail-fast"
else fail=$((fail+1)); echo "FAIL watch args"; cat "$tmp/gh.log"; fi
run "failing checks keep their exit" 1 '' CHECKS_EXIT=1

printf 'UNKNOWN b\nUNKNOWN b\nCONFLICTING b\n' > "$tmp/states.txt"
run "unknown is read again until it settles" 3 'CONFLICTING'
echo 'UNKNOWN b' > "$tmp/states.txt"
run "still unknown after the tries watches anyway" 0 'still UNKNOWN' WAIT_PR_MERGEABLE_TRIES=2
[ "$(grep -c '^pr view' "$tmp/gh.log")" = 2 ] && { pass=$((pass+1)); echo "ok   tries bound the reads"; } \
  || { fail=$((fail+1)); echo "FAIL tries bound the reads"; }

run "gh cannot read the PR exits 2" 2 'cannot read PR 41' VIEW_FAIL=1
"$here/wait-pr-checks.sh" >/dev/null 2>&1
[ $? = 2 ] && { pass=$((pass+1)); echo "ok   usage exit 2"; } || { fail=$((fail+1)); echo "FAIL usage exit 2"; }

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
