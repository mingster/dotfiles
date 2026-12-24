#!/usr/bin/env bash
# The script-tests-shard matrix in checks.yml must run every selected test exactly once (#2894).
set -euo pipefail
# The caller (CI or checks-local.sh) exports these for its own run.
unset SELECT_SCRIPT_TESTS_SHARD SELECT_SCRIPT_TESTS_FIRST SELECT_SCRIPT_TESTS_EXTRA SELECT_SCRIPT_TESTS_SKIP SELECT_SCRIPT_TESTS_ROOT
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
wf=$root/.github/workflows/checks.yml
selector=$root/script/select-changed-script-tests.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok $*"; }

# An unmapped script selects the full suite, and the extra glob adds the hook tests as a push to main does.
list_full() {
  SELECT_SCRIPT_TESTS_EXTRA='templates/agent-team/.claude/hooks/tests/test_*.py' \
    bash "$selector" --list-only script/no-such-script-2894.sh
}

# The matrix must list 1..N and the shard spec must divide by the same N, or some shards never run.
total=$(sed -n 's|^ *SELECT_SCRIPT_TESTS_SHARD: \${{ matrix.shard }}/\([0-9]*\)$|\1|p' "$wf")
[ -n "$total" ] || fail "no SELECT_SCRIPT_TESTS_SHARD in $wf"
read -r -a shards <<<"$(sed -n 's/^ *shard: \[\(.*\)\]$/\1/p' "$wf" | tr -d ',')"
want=()
for ((s = 1; s <= total; s++)); do want+=("$s"); done
[ "${shards[*]-}" = "${want[*]}" ] || fail "matrix [${shards[*]-}] does not list shards 1..$total"
ok "matrix lists shards 1..$total"

first=$(sed -n "s/^ *SELECT_SCRIPT_TESTS_FIRST: '\(.*\)'$/\1/p" "$wf")
[ -n "$first" ] || fail "no SELECT_SCRIPT_TESTS_FIRST in $wf"
read -r -a heavy <<<"$first"
for t in "${heavy[@]}"; do
  [ -f "$root/$t" ] || fail "SELECT_SCRIPT_TESTS_FIRST names a missing test: $t"
done
[ -z "$(printf '%s\n' "${heavy[@]}" | sort | uniq -d)" ] || fail "SELECT_SCRIPT_TESTS_FIRST lists a test twice"
ok "every SELECT_SCRIPT_TESTS_FIRST entry exists once"

list_full >"$tmp/full.out" &
pids=("$!")
for s in "${shards[@]}"; do
  SELECT_SCRIPT_TESTS_FIRST=$first SELECT_SCRIPT_TESTS_SHARD="$s/$total" list_full >"$tmp/shard-$s.out" &
  pids+=("$!")
done
for pid in "${pids[@]}"; do wait "$pid" || fail "a selector run failed"; done
sed -n 's/^Selected: //p' "$tmp/full.out" | LC_ALL=C sort >"$tmp/full"
[ "$(grep -c . "$tmp/full")" -gt "${#heavy[@]}" ] || fail "full suite is too small: $(cat "$tmp/full.out")"
for s in "${shards[@]}"; do sed -n 's/^Selected: //p' "$tmp/shard-$s.out"; done | LC_ALL=C sort >"$tmp/union"
# No sort -u: a test in two shards shows up as an extra line, a dropped one as a missing line.
diff "$tmp/full" "$tmp/union" || fail "the shards do not hold every test exactly once"
ok "$(grep -c . "$tmp/full") tests each belong to exactly one of $total shards"

# The N heaviest tests must not share a shard.
for s in "${shards[@]}"; do
  grep -Fxq "Selected: ${heavy[s - 1]}" "$tmp/shard-$s.out" || fail "shard $s does not hold heavy test ${heavy[s - 1]}"
done
ok "the $total heaviest tests are on $total different shards"

for bad in 0/8 9/8 1/0 abc 1/ /8 -1/8 1/8/8 ' 1/8' 08/8 1/08 8/010 99999999999999999999/8 1/99999999999999999999; do
  rc=0
  SELECT_SCRIPT_TESTS_SHARD=$bad list_full >"$tmp/bad.out" 2>"$tmp/bad.err" || rc=$?
  [ "$rc" -eq 2 ] || fail "shard '$bad' want exit 2 got $rc"
  grep -Fq "invalid SELECT_SCRIPT_TESTS_SHARD=$bad" "$tmp/bad.err" || fail "shard '$bad' has no clear error: $(cat "$tmp/bad.err")"
  if grep -q '^Selected: ' "$tmp/bad.out"; then fail "shard '$bad' still selected tests"; fi
done
ok "malformed and out of range shard specs exit 2 and select nothing"
echo "PASS: checks sharding"
