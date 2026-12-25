#!/usr/bin/env bash
# Unit tests for script/check-non-git-drift.sh and script/non-git-manifest.example.json.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script="$here/check-non-git-drift.sh"
example="$here/non-git-manifest.example.json"
# shellcheck source=tests/lib/asdf-pin.sh
. "$here/tests/lib/asdf-pin.sh"

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# 1. Example manifest schema check
if jq -e '
  .version == 1
  and (.entries | type == "array")
  and (.entries | length >= 4)
  and (.entries | all(
    has("tier") and has("label") and has("path") and has("source_host")
    and has("targets") and has("mode") and has("exclude") and has("sync_mode")
  ))
' "$example" >/dev/null 2>&1; then
  ok "non-git-manifest.example.json has valid schema and required fields"
else
  bad "non-git-manifest.example.json failed schema validation"
fi

# 2. --help exits 0; unknown flag exits 2
set +e
out_h=$(bash "$script" --help 2>&1); rc_h=$?
out_u=$(bash "$script" --bogus 2>&1); rc_u=$?
set -e
if [ "$rc_h" -eq 0 ] && grep -q '^Usage:' <<<"$out_h"; then
  ok "--help prints usage and exits 0"
else
  bad "--help failed (rc=$rc_h): $out_h"
fi
if [ "$rc_u" -eq 2 ] && grep -q '^Usage:' <<<"$out_u"; then
  ok "unknown flag exits 2"
else
  bad "unknown flag should exit 2 (rc=$rc_u): $out_u"
fi

# 3. Missing config fails cleanly
set +e
out_m=$(bash "$script" --config "$tmp/does-not-exist.json" 2>&1); rc_m=$?
set -e
if [ "$rc_m" -ne 0 ] && grep -qi 'missing manifest' <<<"$out_m"; then
  ok "missing config fails cleanly"
else
  bad "missing config should fail cleanly (rc=$rc_m): $out_m"
fi

# 4. Invalid JSON fails cleanly
printf 'not json\n' >"$tmp/bad.json"
set +e
out_j=$(bash "$script" --config "$tmp/bad.json" 2>&1); rc_j=$?
set -e
if [ "$rc_j" -ne 0 ] && grep -qi 'invalid manifest' <<<"$out_j"; then
  ok "invalid JSON manifest fails cleanly"
else
  bad "invalid JSON should fail cleanly (rc=$rc_j): $out_j"
fi

# 5. Valid Tier 2 key (0600) passes --local-only, never prints contents, never calls ssh
sentinel="SUPER_SECRET_SENTINEL_VALUE_DO_NOT_LEAK"
key_ok="$tmp/key-ok.p8"
printf '%s\n' "$sentinel" >"$key_ok"
chmod 600 "$key_ok"

ssh_trap="$tmp/ssh-trap"
mkdir -p "$ssh_trap"
cat >"$ssh_trap/ssh" <<EOS
#!/usr/bin/env bash
touch "$tmp/ssh-was-called"
exit 0
EOS
chmod +x "$ssh_trap/ssh"

cat >"$tmp/m-ok.json" <<EOF
{
  "version": 1,
  "entries": [
    {
      "tier": 2,
      "label": "good-key",
      "path": "$key_ok",
      "source_host": "local",
      "targets": ["remote-a"],
      "mode": "0600",
      "exclude": [],
      "sync_mode": "manual"
    },
    {
      "tier": 4,
      "label": "temp-cache",
      "path": "$tmp/missing-cache",
      "source_host": "local",
      "targets": [],
      "mode": "",
      "exclude": [],
      "sync_mode": "none"
    }
  ]
}
EOF

set +e
out_ok=$(PATH="$ssh_trap:$PATH" bash "$script" --config "$tmp/m-ok.json" --local-only 2>&1); rc_ok=$?
set -e
if [ "$rc_ok" -eq 0 ] && grep -q 'label=good-key' <<<"$out_ok" && grep -q 'skip.*label=temp-cache' <<<"$out_ok" \
  && ! grep -qF "$sentinel" <<<"$out_ok" && [ ! -e "$tmp/ssh-was-called" ]; then
  ok "Tier 2 0600 passes --local-only, skips Tier 4, never leaks contents, never calls ssh"
else
  bad "Tier 2 0600 local-only failed (rc=$rc_ok): $out_ok"
fi

# 6. Negative: Tier 2 key with 0644 fails and never prints contents
key_bad="$tmp/key-bad.p8"
printf '%s\n' "$sentinel" >"$key_bad"
chmod 644 "$key_bad"
cat >"$tmp/m-bad-mode.json" <<EOF
{
  "version": 1,
  "entries": [
    {
      "tier": 2,
      "label": "world-readable-key",
      "path": "$key_bad",
      "source_host": "local",
      "targets": [],
      "mode": "0600",
      "exclude": [],
      "sync_mode": "manual"
    }
  ]
}
EOF
set +e
out_bm=$(bash "$script" --config "$tmp/m-bad-mode.json" --local-only 2>&1); rc_bm=$?
set -e
if [ "$rc_bm" -ne 0 ] && grep -q 'mode mismatch: expected 0600, got 0644' <<<"$out_bm" \
  && ! grep -qF "$sentinel" <<<"$out_bm"; then
  ok "Tier 2 0644 fails mode check without leaking contents"
else
  bad "Tier 2 0644 should fail mode check (rc=$rc_bm): $out_bm"
fi

# 7. Negative: missing file fails
cat >"$tmp/m-missing.json" <<EOF
{
  "version": 1,
  "entries": [
    {
      "tier": 2,
      "label": "missing-key",
      "path": "$tmp/nope.p8",
      "source_host": "local",
      "targets": [],
      "mode": "0600",
      "exclude": [],
      "sync_mode": "manual"
    }
  ]
}
EOF
set +e
out_mi=$(bash "$script" --config "$tmp/m-missing.json" --local-only 2>&1); rc_mi=$?
set -e
if [ "$rc_mi" -ne 0 ] && grep -q 'label=missing-key.*(missing)' <<<"$out_mi"; then
  ok "missing Tier 2 key fails cleanly"
else
  bad "missing Tier 2 key should fail (rc=$rc_mi): $out_mi"
fi

# 8. Negative: wrong owner check catches mismatched owner (simulating root:staff .p8)
cat >"$tmp/m-owner.json" <<EOF
{
  "version": 1,
  "entries": [
    {
      "tier": 2,
      "label": "wrong-owner-key",
      "path": "$key_ok",
      "source_host": "local",
      "targets": [],
      "mode": "0600",
      "owner": "different_expected_owner",
      "exclude": [],
      "sync_mode": "manual"
    }
  ]
}
EOF
set +e
out_ow=$(bash "$script" --config "$tmp/m-owner.json" --local-only 2>&1); rc_ow=$?
set -e
if [ "$rc_ow" -ne 0 ] && grep -q 'owner mismatch: expected different_expected_owner' <<<"$out_ow"; then
  ok "wrong owner fails check"
else
  bad "wrong owner should fail (rc=$rc_ow): $out_ow"
fi

# 9. Tier 1 directory: 0700 passes, 0755 fails
t1_ok="$tmp/t1-ok"
t1_bad="$tmp/t1-bad"
mkdir -p "$t1_ok" "$t1_bad"
chmod 700 "$t1_ok"
chmod 755 "$t1_bad"
cat >"$tmp/m-t1.json" <<EOF
{
  "version": 1,
  "entries": [
    {
      "tier": 1,
      "label": "gate-ok",
      "path": "$t1_ok",
      "source_host": "local",
      "targets": [],
      "mode": "0700",
      "exclude": [],
      "sync_mode": "secrets-gate"
    }
  ]
}
EOF
set +e
out_t1ok=$(bash "$script" --config "$tmp/m-t1.json" --local-only 2>&1); rc_t1ok=$?
set -e
if [ "$rc_t1ok" -eq 0 ] && grep -q 'label=gate-ok' <<<"$out_t1ok"; then
  ok "Tier 1 0700 dir passes metadata check"
else
  bad "Tier 1 0700 dir failed (rc=$rc_t1ok): $out_t1ok"
fi

cat >"$tmp/m-t1-bad.json" <<EOF
{
  "version": 1,
  "entries": [
    {
      "tier": 1,
      "label": "gate-bad",
      "path": "$t1_bad",
      "source_host": "local",
      "targets": [],
      "mode": "0700",
      "exclude": [],
      "sync_mode": "secrets-gate"
    }
  ]
}
EOF
set +e
out_t1bad=$(bash "$script" --config "$tmp/m-t1-bad.json" --local-only 2>&1); rc_t1bad=$?
set -e
if [ "$rc_t1bad" -ne 0 ] && grep -q 'mode mismatch: expected 0700, got 0755' <<<"$out_t1bad"; then
  ok "Tier 1 0755 dir fails mode check"
else
  bad "Tier 1 0755 dir should fail (rc=$rc_t1bad): $out_t1bad"
fi

# 10. Remote SHA-256 comparison: matching dir (ignoring .DS_Store and secrets/) passes; hash drift fails
src_dir="$tmp/sales-src"
dst_dir="$tmp/sales-dst"
mkdir -p "$src_dir/secrets" "$dst_dir/secrets"
chmod 755 "$src_dir" "$dst_dir"
printf 'asset-bytes\n' >"$src_dir/banner.txt"
printf 'asset-bytes\n' >"$dst_dir/banner.txt"
printf 'junk1\n' >"$src_dir/.DS_Store"
printf 'junk2\n' >"$dst_dir/.DS_Store"
printf 'secret-src\n' >"$src_dir/secrets/token"
printf 'secret-dst\n' >"$dst_dir/secrets/token"

ssh_mirror="$tmp/ssh-mirror"
mkdir -p "$ssh_mirror"
cat >"$ssh_mirror/ssh" <<EOS
#!/usr/bin/env bash
while [ "\$#" -gt 0 ] && [ "\$1" != "bash" ]; do shift; done
shift # bash
shift # -s
shift # --
# Rewrite path from src_dir to dst_dir for simulated remote host.
p="\$1"
shift
case "\$p" in
  "$src_dir"*) p="$dst_dir\${p#"$src_dir"}" ;;
esac
exec bash -s -- "\$p" "\$@"
EOS
chmod +x "$ssh_mirror/ssh"

cat >"$tmp/m-remote.json" <<EOF
{
  "version": 1,
  "entries": [
    {
      "tier": 3,
      "label": "sales-assets",
      "path": "$src_dir",
      "source_host": "local",
      "targets": ["remote-ok"],
      "mode": "0755",
      "exclude": [".DS_Store", "secrets/"],
      "sync_mode": "rsync"
    }
  ]
}
EOF
set +e
out_rm=$(PATH="$ssh_mirror:$PATH" bash "$script" --config "$tmp/m-remote.json" 2>&1); rc_rm=$?
set -e
if [ "$rc_rm" -eq 0 ] && grep -q 'ok   tier=3 label=sales-assets host=remote-ok' <<<"$out_rm"; then
  ok "Tier 3 remote dir matches SHA-256 while excluding .DS_Store and secrets/"
else
  bad "Tier 3 remote match failed (rc=$rc_rm): $out_rm"
fi

# Introduce hash drift on remote
printf 'DRIFTED_CONTENT\n' >"$dst_dir/banner.txt"
set +e
out_dr=$(PATH="$ssh_mirror:$PATH" bash "$script" --config "$tmp/m-remote.json" 2>&1); rc_dr=$?
set -e
if [ "$rc_dr" -ne 0 ] && grep -q 'hash drift' <<<"$out_dr" && ! grep -q 'DRIFTED_CONTENT' <<<"$out_dr"; then
  ok "Tier 3 remote hash drift fails without printing file contents"
else
  bad "Tier 3 remote hash drift should fail (rc=$rc_dr): $out_dr"
fi

# 11. --json produces valid JSON on both failure and success
set +e
out_js=$(PATH="$ssh_mirror:$PATH" bash "$script" --config "$tmp/m-remote.json" --json 2>&1); rc_js=$?
set -e
if [ "$rc_js" -ne 0 ] && jq -e '.ok == false and (.failed >= 1) and (.results | length == 2)' <<<"$out_js" >/dev/null 2>&1; then
  ok "--json emits valid JSON with failure details"
else
  bad "--json output invalid (rc=$rc_js): $out_js"
fi

# 12. Unreachable target host fails cleanly
ssh_down="$tmp/ssh-down"
mkdir -p "$ssh_down"
printf '#!/usr/bin/env bash\nexit 255\n' >"$ssh_down/ssh"
chmod +x "$ssh_down/ssh"
set +e
out_un=$(PATH="$ssh_down:$PATH" bash "$script" --config "$tmp/m-remote.json" 2>&1); rc_un=$?
set -e
if [ "$rc_un" -ne 0 ] && grep -q 'unreachable' <<<"$out_un"; then
  ok "unreachable target host fails cleanly"
else
  bad "unreachable target host should fail (rc=$rc_un): $out_un"
fi

# 13. Regression (#2985): Tier 3 manifest entry with leading ~/ resolves cleanly under --local-only
tilde_home="$tmp/tilde-home"
mkdir -p "$tilde_home/projects/example.app/fileServer/sales"
chmod 755 "$tilde_home/projects/example.app/fileServer/sales"
cat >"$tmp/m-tilde.json" <<'EOF'
{
  "version": 1,
  "entries": [
    {
      "tier": 3,
      "label": "tilde-sales",
      "path": "~/projects/example.app/fileServer/sales",
      "source_host": "local",
      "targets": ["remote-a"],
      "mode": "0755",
      "exclude": [".DS_Store", "secrets/"],
      "sync_mode": "rsync"
    }
  ]
}
EOF
set +e
out_ti=$(HOME="$tilde_home" PATH="$ssh_trap:$PATH" bash "$script" --config "$tmp/m-tilde.json" --local-only 2>&1); rc_ti=$?
set -e
if [ "$rc_ti" -eq 0 ] && grep -q 'ok   tier=3 label=tilde-sales host=local (ok mode=0755' <<<"$out_ti" \
  && ! grep -q '(missing)' <<<"$out_ti"; then
  ok "Tier 3 ~/ path resolves cleanly under --local-only"
else
  bad "Tier 3 ~/ path failed under --local-only (rc=$rc_ti): $out_ti"
fi

# 13b. Missing ~/ path still reports (missing)
rm -rf "$tilde_home/projects/example.app/fileServer/sales"
set +e
out_ti_miss=$(HOME="$tilde_home" bash "$script" --config "$tmp/m-tilde.json" --local-only 2>&1); rc_ti_miss=$?
set -e
if [ "$rc_ti_miss" -ne 0 ] && grep -q 'fail tier=3 label=tilde-sales host=local (missing)' <<<"$out_ti_miss"; then
  ok "missing ~/ path still reports (missing)"
else
  bad "missing ~/ path should report (missing) (rc=$rc_ti_miss): $out_ti_miss"
fi

echo "check-non-git-drift: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
