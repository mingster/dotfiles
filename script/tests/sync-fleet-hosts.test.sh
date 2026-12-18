#!/usr/bin/env bash
# Tests for script/sync-fleet-hosts.sh. Every case works on temp files: a generic fixture hosts list
# (--hosts-file) and a temp hosts file (--file). Real fleet entries never appear in this repo.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
script="$here/sync-fleet-hosts.sh"
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok - $1"; }
no() { fail=$((fail + 1)); echo "not ok - $1" >&2; }

# Generic fixture entries standing in for the private fleet list.
printf '192.0.2.10 host-a\n192.0.2.11 host-b\n' >"$t/fleet.txt"
fleet=(--hosts-file "$t/fleet.txt")

# Original (pre-block) hosts content used by the append and dry-run cases.
cat >"$t/base" <<'EOF'
127.0.0.1 localhost
192.0.2.50      other-host
192.0.2.51  pinned-host #comment kept
198.51.100.7    outside-host
EOF

# 1. Append: the block is added at the end and every original line is kept as is.
cp "$t/base" "$t/append"
rc=0; "$script" "${fleet[@]}" --file "$t/append" >"$t/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && grep -qx '# BEGIN FLEET HOSTS' "$t/append" && grep -qx '# END FLEET HOSTS' "$t/append" \
  && grep -q '^192.0.2.11 *host-b$' "$t/append" && head -n 4 "$t/append" | cmp -s - "$t/base"; then ok "append adds block and keeps original lines"; else no "append adds block and keeps original lines"; fi

# 2. In-place update: stale block contents are replaced, lines outside the markers stay in place.
cat >"$t/stale" <<'EOF'
127.0.0.1 localhost
# BEGIN FLEET HOSTS
192.0.2.99 stale-host
# END FLEET HOSTS
198.51.100.9    host-specific
EOF
cp "$t/stale" "$t/update"
rc=0; "$script" "${fleet[@]}" --file "$t/update" >"$t/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(grep -c '^# BEGIN FLEET HOSTS$' "$t/update")" -eq 1 ] \
  && ! grep -q stale-host "$t/update" && grep -q '^192.0.2.10 *host-a$' "$t/update" \
  && [ "$(head -n 1 "$t/update")" = "127.0.0.1 localhost" ] \
  && [ "$(tail -n 1 "$t/update")" = "198.51.100.9    host-specific" ]; then ok "in-place update replaces block and keeps outside lines"; else no "in-place update replaces block and keeps outside lines"; fi

# 3. Idempotent: a second run leaves the file byte-identical and reports no change.
cp "$t/base" "$t/idem"
"$script" "${fleet[@]}" --file "$t/idem" >/dev/null 2>&1
cp "$t/idem" "$t/idem.first"
rc=0; "$script" "${fleet[@]}" --file "$t/idem" >"$t/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && cmp -s "$t/idem" "$t/idem.first" && grep -q '^No change' "$t/out"; then ok "second run produces zero diff"; else no "second run produces zero diff"; fi

# 4. Dry run prints the diff and does not modify the file.
cp "$t/base" "$t/dry"
rc=0; "$script" "${fleet[@]}" --file "$t/dry" --dry-run >"$t/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && cmp -s "$t/dry" "$t/base" && grep -q '^+192.0.2.10 *host-a' "$t/out" && grep -q '^Dry run' "$t/out"; then ok "dry run prints diff and leaves file untouched"; else no "dry run prints diff and leaves file untouched"; fi

# 5. Unknown flag exits 2 and does not touch the file.
cp "$t/base" "$t/flag"
rc=0; "$script" "${fleet[@]}" --file "$t/flag" --bogus >"$t/out" 2>&1 || rc=$?
if [ "$rc" -eq 2 ] && cmp -s "$t/flag" "$t/base"; then ok "unknown flag exits 2 and leaves file untouched"; else no "unknown flag exits 2 and leaves file untouched"; fi

# 6. Help exits 0 and prints usage.
rc=0; "$script" --help >"$t/out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && grep -q '^Usage:' "$t/out"; then ok "--help prints usage and exits 0"; else no "--help prints usage and exits 0"; fi

# 7. Malformed markers are refused and the file is left untouched.
printf '127.0.0.1 localhost\n# BEGIN FLEET HOSTS\n192.0.2.99 stale-host\n' >"$t/nobegin-end"
printf '127.0.0.1 localhost\n# END FLEET HOSTS\n# BEGIN FLEET HOSTS\n# END FLEET HOSTS\n' >"$t/endfirst"
for f in nobegin-end endfirst; do
  cp "$t/$f" "$t/$f.orig"
  rc=0; "$script" "${fleet[@]}" --file "$t/$f" >"$t/out" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ] && cmp -s "$t/$f" "$t/$f.orig"; then ok "malformed markers ($f) refused, file untouched"; else no "malformed markers ($f) refused, file untouched"; fi
done

# 8. Default run keeps duplicates; --prune-dups drops only plain lines that repeat a managed pair.
printf '127.0.0.1 localhost\n192.0.2.10 host-a\n192.0.2.51  pinned-host #comment kept\n' >"$t/dups"
cp "$t/dups" "$t/dups-keep"
"$script" "${fleet[@]}" --file "$t/dups-keep" >/dev/null 2>&1
cp "$t/dups" "$t/dups-prune"
"$script" "${fleet[@]}" --file "$t/dups-prune" --prune-dups >/dev/null 2>&1
if [ "$(grep -c 'host-a$' "$t/dups-keep")" -eq 2 ] && [ "$(grep -c 'host-a$' "$t/dups-prune")" -eq 1 ] \
  && grep -q 'pinned-host #comment' "$t/dups-prune"; then ok "--prune-dups removes plain duplicates only"; else no "--prune-dups removes plain duplicates only"; fi

# 9. Missing or empty fleet hosts file is refused and the target is untouched.
cp "$t/base" "$t/nofleet"
rc=0; "$script" --hosts-file "$t/does-not-exist" --file "$t/nofleet" >"$t/out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && grep -q 'missing' "$t/out" && cmp -s "$t/nofleet" "$t/base"; then ok "missing fleet hosts file refused, target untouched"; else no "missing fleet hosts file refused, target untouched"; fi
: >"$t/empty-fleet.txt"
rc=0; "$script" --hosts-file "$t/empty-fleet.txt" --file "$t/nofleet" >"$t/out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && grep -q "no 'IP host' entries" "$t/out" && cmp -s "$t/nofleet" "$t/base"; then ok "empty fleet hosts file refused, target untouched"; else no "empty fleet hosts file refused, target untouched"; fi

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
