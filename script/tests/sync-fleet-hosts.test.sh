#!/usr/bin/env bash
# Tests for script/sync-fleet-hosts.sh. Every case works on a temp hosts file via --file.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
script="$here/sync-fleet-hosts.sh"
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok - $1"; }
no() { fail=$((fail + 1)); echo "not ok - $1" >&2; }

# Original (pre-block) hosts content used by the append and dry-run cases.
cat >"$t/base" <<'EOF'
127.0.0.1 localhost
192.168.2.5     niteKing
192.168.2.12  pi2 #B8-27-EB-54-4B-83
192.154.111.78  hostb
EOF

# 1. Append: the block is added at the end and every original line is kept as is.
cp "$t/base" "$t/append"
rc=0; "$script" --file "$t/append" >"$t/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && grep -qx '# BEGIN FLEET HOSTS' "$t/append" && grep -qx '# END FLEET HOSTS' "$t/append" \
  && head -n 4 "$t/append" | cmp -s - "$t/base"; then ok "append adds block and keeps original lines"; else no "append adds block and keeps original lines"; fi

# 2. In-place update: stale block contents are replaced, lines outside the markers stay in place.
cat >"$t/stale" <<'EOF'
127.0.0.1 localhost
# BEGIN FLEET HOSTS
192.168.2.3     miniu
# END FLEET HOSTS
192.168.2.99    host-specific
EOF
cp "$t/stale" "$t/update"
rc=0; "$script" --file "$t/update" >"$t/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(grep -c '^# BEGIN FLEET HOSTS$' "$t/update")" -eq 1 ] \
  && grep -qx '192.168.2.6     mini5' "$t/update" \
  && [ "$(head -n 1 "$t/update")" = "127.0.0.1 localhost" ] \
  && [ "$(tail -n 1 "$t/update")" = "192.168.2.99    host-specific" ]; then ok "in-place update replaces block and keeps outside lines"; else no "in-place update replaces block and keeps outside lines"; fi

# 3. Idempotent: a second run leaves the file byte-identical and reports no change.
cp "$t/base" "$t/idem"
"$script" --file "$t/idem" >/dev/null 2>&1
cp "$t/idem" "$t/idem.first"
rc=0; "$script" --file "$t/idem" >"$t/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && cmp -s "$t/idem" "$t/idem.first" && grep -q '^No change' "$t/out"; then ok "second run produces zero diff"; else no "second run produces zero diff"; fi

# 4. Dry run prints the diff and does not modify the file.
cp "$t/base" "$t/dry"
rc=0; "$script" --file "$t/dry" --dry-run >"$t/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && cmp -s "$t/dry" "$t/base" && grep -q '^+192.168.2.6     mini5' "$t/out" && grep -q '^Dry run' "$t/out"; then ok "dry run prints diff and leaves file untouched"; else no "dry run prints diff and leaves file untouched"; fi

# 5. Unknown flag exits 2 and does not touch the file.
cp "$t/base" "$t/flag"
rc=0; "$script" --file "$t/flag" --bogus >"$t/out" 2>&1 || rc=$?
if [ "$rc" -eq 2 ] && cmp -s "$t/flag" "$t/base"; then ok "unknown flag exits 2 and leaves file untouched"; else no "unknown flag exits 2 and leaves file untouched"; fi

# 6. Help exits 0 and prints usage.
rc=0; "$script" --help >"$t/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && grep -q '^Usage:' "$t/out"; then ok "--help prints usage and exits 0"; else no "--help prints usage and exits 0"; fi

# 7. Malformed markers are refused and the file is left untouched.
printf '127.0.0.1 localhost\n# BEGIN FLEET HOSTS\n192.168.2.3 miniu\n' >"$t/nobegin-end"
printf '127.0.0.1 localhost\n# END FLEET HOSTS\n# BEGIN FLEET HOSTS\n# END FLEET HOSTS\n' >"$t/endfirst"
for f in nobegin-end endfirst; do
  cp "$t/$f" "$t/$f.orig"
  rc=0; "$script" --file "$t/$f" >"$t/out" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ] && cmp -s "$t/$f" "$t/$f.orig"; then ok "malformed markers ($f) refused, file untouched"; else no "malformed markers ($f) refused, file untouched"; fi
done

# 8. Default run keeps duplicates; --prune-dups drops only plain lines that repeat a managed pair.
printf '127.0.0.1 localhost\n192.168.2.3 miniu\n192.168.2.12  pi2 #B8-27-EB-54-4B-83\n' >"$t/dups"
cp "$t/dups" "$t/dups-keep"
"$script" --file "$t/dups-keep" >/dev/null 2>&1
cp "$t/dups" "$t/dups-prune"
"$script" --file "$t/dups-prune" --prune-dups >/dev/null 2>&1
if [ "$(grep -c 'miniu$' "$t/dups-keep")" -eq 2 ] && [ "$(grep -c 'miniu$' "$t/dups-prune")" -eq 1 ] \
  && grep -q 'pi2 #B8' "$t/dups-prune"; then ok "--prune-dups removes plain duplicates only"; else no "--prune-dups removes plain duplicates only"; fi

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
