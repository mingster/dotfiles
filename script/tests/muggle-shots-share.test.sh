#!/usr/bin/env bash
# #3155 (refs #3147 D6): unit tests for script/muggle-shots-share.sh.
# Covers valid local and remote (--from) sharing, neutral manifest.tsv generation,
# byte-exact non-downscaled copies, idempotent re-run, and all negative-path refusals.
set -euo pipefail
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"

root=$(cd "$(dirname "$0")/../.." && pwd -P)
script="$root/script/muggle-shots-share.sh"
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'chmod -R u+rwx "$tmp" 2>/dev/null || true; rm -rf "$tmp"' EXIT

export HOME="$tmp/home"
unset AGENT_SCRATCH_ROOT
walks="$HOME/.cache/agent-team/walks"
mkdir -p "$walks/slot-1/.claude" "$walks/slot-2/.claude"
echo '{"hooks":{}}' >"$walks/slot-1/.claude/settings.json"
echo '{"hooks":{}}' >"$walks/slot-2/.claude/settings.json"

passed=0
failed=0
check() {
  local label=$1; shift
  if "$@"; then
    echo "ok   $label"
    passed=$((passed + 1))
  else
    echo "FAIL $label" >&2
    failed=$((failed + 1))
  fi
}

# Build genuine valid PNG files at exact requested pixel dimensions using Python stdlib.
make_png() { # <output_path> <width> <height> <r> <g> <b>
  python3 - "$@" <<'PY'
import struct
import sys
import zlib

out_path = sys.argv[1]
w, h = int(sys.argv[2]), int(sys.argv[3])
r, g, b = int(sys.argv[4]), int(sys.argv[5]), int(sys.argv[6])

def chunk(ctype: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)

ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
row = b"\x00" + bytes([r, g, b]) * w
raw = row * h
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")
with open(out_path, "wb") as f:
    f.write(png)
PY
}

sha256_of() {
  python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$1"
}

# 1. Valid local sharing: copies ONLY screenshots/*.png (never report.md/brief.md), preserves exact bytes/dimensions,
#    and builds a neutral manifest.tsv sorted numerically by seq.
w1="$walks/slot-1/2026-12-28-audit-1"
w2="$walks/slot-2/2026-12-28-audit-1"
mkdir -p "$w1/screenshots"
echo "secret findings: everything is broken and confusing" >"$w1/report.md"
echo "persona brief" >"$w1/brief.md"
echo "extra text" >"$w1/notes.txt"

make_png "$w1/screenshots/10-orders-overflow-menu.png" 1170 2532 10 20 30
make_png "$w1/screenshots/01-signin-frontdoor.png" 390 844 40 50 60
make_png "$w1/screenshots/02-signin-password-input.png" 1280 800 70 80 90
make_png "$w1/screenshots/03-checkout-error-banner.png" 780 1688 100 110 120

sha01=$(sha256_of "$w1/screenshots/01-signin-frontdoor.png")
sha02=$(sha256_of "$w1/screenshots/02-signin-password-input.png")
sha03=$(sha256_of "$w1/screenshots/03-checkout-error-banner.png")
sha10=$(sha256_of "$w1/screenshots/10-orders-overflow-menu.png")

out=$(bash "$script" "$w1" "$w2" 2>&1)
check 'local valid share prints summary' grep -Fq 'copied 4 PNG(s)' <<<"$out"
check 'shared-screenshots dir created' test -d "$w2/shared-screenshots"
check 'manifest.tsv created' test -f "$w2/shared-screenshots/manifest.tsv"
check 'report.md not copied into target walk' test ! -e "$w2/report.md"
check 'report.md not copied into shared-screenshots' test ! -e "$w2/shared-screenshots/report.md"
check 'brief.md not copied into target walk' test ! -e "$w2/brief.md"
check 'notes.txt not copied into target walk' test ! -e "$w2/notes.txt"
check 'copied PNGs are regular files, not symlinks' bash -c '
  for f in "$1"/*.png; do [ -f "$f" ] && [ ! -L "$f" ] || exit 1; done
' _ "$w2/shared-screenshots"
check 'copied PNGs are byte-identical (not downscaled)' bash -c '
  cmp -s "$1/01-signin-frontdoor.png" "$2/01-signin-frontdoor.png" &&
  cmp -s "$1/02-signin-password-input.png" "$2/02-signin-password-input.png" &&
  cmp -s "$1/03-checkout-error-banner.png" "$2/03-checkout-error-banner.png" &&
  cmp -s "$1/10-orders-overflow-menu.png" "$2/10-orders-overflow-menu.png"
' _ "$w1/screenshots" "$w2/shared-screenshots"

expected_manifest=$(printf 'seq\tfile\tunit\tscreen\twidth\theight\tsha256\n01\t01-signin-frontdoor.png\tsignin\tfrontdoor\t390\t844\t%s\n02\t02-signin-password-input.png\tsignin\tpassword-input\t1280\t800\t%s\n03\t03-checkout-error-banner.png\tcheckout\terror-banner\t780\t1688\t%s\n10\t10-orders-overflow-menu.png\torders\toverflow-menu\t1170\t2532\t%s\n' \
  "$sha01" "$sha02" "$sha03" "$sha10")
actual_manifest=$(cat "$w2/shared-screenshots/manifest.tsv")
check 'manifest.tsv exact schema, numeric sort, dimensions, and sha256' test "$actual_manifest" = "$expected_manifest"

# 2. Idempotent re-run into existing clean target walk replaces shared-screenshots cleanly.
rm -f "$w1/screenshots/10-orders-overflow-menu.png"
bash "$script" "$w1" "$w2" >/dev/null 2>&1
check 'idempotent re-run removes stale PNG from shared-screenshots' test ! -e "$w2/shared-screenshots/10-orders-overflow-menu.png"
check 'idempotent re-run updates manifest row count to 3 data rows' test "$(wc -l <"$w2/shared-screenshots/manifest.tsv" | tr -d ' ')" -eq 4

# Helper to create a clean pair of slots for each negative-path test.
setup_case() { # <name>
  local name=$1
  mkdir -p "$tmp/cases/$name/slot-1/walk-1/screenshots" "$tmp/cases/$name/slot-2/.claude"
  echo '{"hooks":{}}' >"$tmp/cases/$name/slot-2/.claude/settings.json"
}

# 3. Negative path: non-PNG files (wrong extension, fake .png text, trailing garbage after IEND, subdir, symlink).
setup_case non-png-ext
make_png "$tmp/cases/non-png-ext/slot-1/walk-1/screenshots/01-signin-home.png" 10 10 1 2 3
echo "not an image" >"$tmp/cases/non-png-ext/slot-1/walk-1/screenshots/notes.txt"
rc=0; out=$(bash "$script" "$tmp/cases/non-png-ext/slot-1/walk-1" "$tmp/cases/non-png-ext/slot-2/walk-1" 2>&1) || rc=$?
check 'refuses non-PNG file extension in screenshots/' test "$rc" -ne 0
check 'non-PNG refusal mentions non-PNG' grep -Fq 'non-PNG' <<<"$out"
check 'non-PNG refusal creates nothing in target slot' test ! -e "$tmp/cases/non-png-ext/slot-2/walk-1"

setup_case fake-png-bytes
printf 'this is plain text pretending to be png\n' >"$tmp/cases/fake-png-bytes/slot-1/walk-1/screenshots/01-signin-home.png"
rc=0; out=$(bash "$script" "$tmp/cases/fake-png-bytes/slot-1/walk-1" "$tmp/cases/fake-png-bytes/slot-2/walk-1" 2>&1) || rc=$?
check 'refuses non-PNG bytes with .png extension' test "$rc" -ne 0
check 'fake PNG refusal mentions valid PNG' grep -Fq 'valid PNG' <<<"$out"
check 'fake PNG refusal leaves target clean' test ! -e "$tmp/cases/fake-png-bytes/slot-2/walk-1"

setup_case trailing-data-png
make_png "$tmp/cases/trailing-data-png/slot-1/walk-1/screenshots/01-signin-home.png" 10 10 1 2 3
printf 'VERDICT: HOLD' >>"$tmp/cases/trailing-data-png/slot-1/walk-1/screenshots/01-signin-home.png"
rc=0; out=$(bash "$script" "$tmp/cases/trailing-data-png/slot-1/walk-1" "$tmp/cases/trailing-data-png/slot-2/walk-1" 2>&1) || rc=$?
check 'refuses PNG with trailing bytes after IEND' test "$rc" -ne 0
check 'trailing data refusal leaves target clean' test ! -e "$tmp/cases/trailing-data-png/slot-2/walk-1"

setup_case subdir-in-shots
make_png "$tmp/cases/subdir-in-shots/slot-1/walk-1/screenshots/01-signin-home.png" 10 10 1 2 3
mkdir -p "$tmp/cases/subdir-in-shots/slot-1/walk-1/screenshots/nested"
rc=0; bash "$script" "$tmp/cases/subdir-in-shots/slot-1/walk-1" "$tmp/cases/subdir-in-shots/slot-2/walk-1" >/dev/null 2>&1 || rc=$?
check 'refuses subdirectory inside screenshots/' test "$rc" -ne 0

setup_case symlink-in-shots
make_png "$tmp/outside.png" 10 10 1 2 3
ln -s "$tmp/outside.png" "$tmp/cases/symlink-in-shots/slot-1/walk-1/screenshots/01-signin-home.png"
rc=0; bash "$script" "$tmp/cases/symlink-in-shots/slot-1/walk-1" "$tmp/cases/symlink-in-shots/slot-2/walk-1" >/dev/null 2>&1 || rc=$?
check 'refuses symlink inside screenshots/' test "$rc" -ne 0

setup_case empty-shots
rc=0; bash "$script" "$tmp/cases/empty-shots/slot-1/walk-1" "$tmp/cases/empty-shots/slot-2/walk-1" >/dev/null 2>&1 || rc=$?
check 'refuses empty screenshots/ directory' test "$rc" -ne 0

# 4. Negative path: malformed filenames not matching <seq>-<unit>-<screen>.png.
for bad_name in \
  "01-home.png" \
  "signin-home-screen.png" \
  "01--home.png" \
  "01-signin-.png" \
  "01-signin-home-.png" \
  "01-signin-home.PNG" \
  "01-signin-home screen.png"; do
  case_id="badname-$(printf '%s' "$bad_name" | tr -cs 'A-Za-z0-9' '_')"
  setup_case "$case_id"
  make_png "$tmp/cases/$case_id/slot-1/walk-1/screenshots/$bad_name" 10 10 1 2 3
  rc=0; bash "$script" "$tmp/cases/$case_id/slot-1/walk-1" "$tmp/cases/$case_id/slot-2/walk-1" >/dev/null 2>&1 || rc=$?
  check "refuses malformed filename: $bad_name" test "$rc" -ne 0
  check "malformed filename leaves target clean: $bad_name" test ! -e "$tmp/cases/$case_id/slot-2/walk-1"
done

# 5. Negative path: filenames containing verdict words (single word, uppercase, camelCase, compound phrase).
for verdict_name in \
  "01-signin-pass.png" \
  "01-signin-FAIL.png" \
  "01-signin-hold-gate.png" \
  "01-signin-bug-modal.png" \
  "01-signin-broken-button.png" \
  "01-signin-confusing-copy.png" \
  "01-signin-stuck.png" \
  "01-signin-lost-nav.png" \
  "01-signin-annoyed-owner.png" \
  "01-signin-p1-defect.png" \
  "01-signin-bugFound.png" \
  "01-signin-dead-end.png" \
  "01-verdict-home.png" \
  "01-signin-jargon-label.png"; do
  case_id="verdict-$(printf '%s' "$verdict_name" | tr -cs 'A-Za-z0-9' '_')"
  setup_case "$case_id"
  make_png "$tmp/cases/$case_id/slot-1/walk-1/screenshots/$verdict_name" 10 10 1 2 3
  rc=0; out=$(bash "$script" "$tmp/cases/$case_id/slot-1/walk-1" "$tmp/cases/$case_id/slot-2/walk-1" 2>&1) || rc=$?
  check "refuses verdict filename: $verdict_name" test "$rc" -ne 0
  check "verdict refusal names verdict: $verdict_name" grep -Fq 'verdict' <<<"$out"
  check "verdict refusal leaves target clean: $verdict_name" test ! -e "$tmp/cases/$case_id/slot-2/walk-1"
done

# 6. Negative path: dirty target slot (anything besides .claude/ and the new walk folder).
setup_case dirty-slot-stray-file
make_png "$tmp/cases/dirty-slot-stray-file/slot-1/walk-1/screenshots/01-signin-home.png" 10 10 1 2 3
echo "old report" >"$tmp/cases/dirty-slot-stray-file/slot-2/report.md"
rc=0; out=$(bash "$script" "$tmp/cases/dirty-slot-stray-file/slot-1/walk-1" "$tmp/cases/dirty-slot-stray-file/slot-2/walk-1" 2>&1) || rc=$?
check 'refuses target slot with stray file' test "$rc" -ne 0
check 'dirty slot refusal names unexpected entry' grep -Fq 'unexpected entry' <<<"$out"
check 'dirty slot leaves target walk uncreated' test ! -e "$tmp/cases/dirty-slot-stray-file/slot-2/walk-1"

setup_case dirty-slot-old-walk
make_png "$tmp/cases/dirty-slot-old-walk/slot-1/walk-1/screenshots/01-signin-home.png" 10 10 1 2 3
mkdir -p "$tmp/cases/dirty-slot-old-walk/slot-2/2026-12-27-earlier"
rc=0; bash "$script" "$tmp/cases/dirty-slot-old-walk/slot-1/walk-1" "$tmp/cases/dirty-slot-old-walk/slot-2/walk-1" >/dev/null 2>&1 || rc=$?
check 'refuses target slot with earlier walk folder' test "$rc" -ne 0
check 'earlier walk refusal leaves target walk uncreated' test ! -e "$tmp/cases/dirty-slot-old-walk/slot-2/walk-1"

setup_case dirty-slot-hidden-file
make_png "$tmp/cases/dirty-slot-hidden-file/slot-1/walk-1/screenshots/01-signin-home.png" 10 10 1 2 3
echo "hidden" >"$tmp/cases/dirty-slot-hidden-file/slot-2/.secret"
rc=0; bash "$script" "$tmp/cases/dirty-slot-hidden-file/slot-1/walk-1" "$tmp/cases/dirty-slot-hidden-file/slot-2/walk-1" >/dev/null 2>&1 || rc=$?
check 'refuses target slot with stray hidden file' test "$rc" -ne 0

setup_case dirty-slot-symlink-claude
make_png "$tmp/cases/dirty-slot-symlink-claude/slot-1/walk-1/screenshots/01-signin-home.png" 10 10 1 2 3
rm -rf "$tmp/cases/dirty-slot-symlink-claude/slot-2/.claude"
mkdir -p "$tmp/outside-claude"
ln -s "$tmp/outside-claude" "$tmp/cases/dirty-slot-symlink-claude/slot-2/.claude"
rc=0; bash "$script" "$tmp/cases/dirty-slot-symlink-claude/slot-1/walk-1" "$tmp/cases/dirty-slot-symlink-claude/slot-2/walk-1" >/dev/null 2>&1 || rc=$?
check 'refuses target slot with symlinked .claude' test "$rc" -ne 0

setup_case dirty-target-walk-report
make_png "$tmp/cases/dirty-target-walk-report/slot-1/walk-1/screenshots/01-signin-home.png" 10 10 1 2 3
mkdir -p "$tmp/cases/dirty-target-walk-report/slot-2/walk-1"
echo "already ran" >"$tmp/cases/dirty-target-walk-report/slot-2/walk-1/report.md"
rc=0; bash "$script" "$tmp/cases/dirty-target-walk-report/slot-1/walk-1" "$tmp/cases/dirty-target-walk-report/slot-2/walk-1" >/dev/null 2>&1 || rc=$?
check 'refuses target walk folder that already contains report.md' test "$rc" -ne 0

setup_case same-source-target
mkdir -p "$tmp/cases/same-source-target/slot-2/walk-1/screenshots"
make_png "$tmp/cases/same-source-target/slot-2/walk-1/screenshots/01-signin-home.png" 10 10 1 2 3
rc=0; bash "$script" "$tmp/cases/same-source-target/slot-2/walk-1" "$tmp/cases/same-source-target/slot-2/walk-1" >/dev/null 2>&1 || rc=$?
check 'refuses sharing a walk directory onto itself' test "$rc" -ne 0

setup_case pre-existing-empty-screenshots
make_png "$tmp/cases/pre-existing-empty-screenshots/slot-1/walk-1/screenshots/01-signin-home.png" 10 10 1 2 3
mkdir -p "$tmp/cases/pre-existing-empty-screenshots/slot-2/walk-1/screenshots"
bash "$script" "$tmp/cases/pre-existing-empty-screenshots/slot-1/walk-1" "$tmp/cases/pre-existing-empty-screenshots/slot-2/walk-1" >/dev/null 2>&1
check 'allows pre-existing target walk with empty screenshots/ dir' test -f "$tmp/cases/pre-existing-empty-screenshots/slot-2/walk-1/shared-screenshots/manifest.tsv"

setup_case pre-existing-nonempty-screenshots
make_png "$tmp/cases/pre-existing-nonempty-screenshots/slot-1/walk-1/screenshots/01-signin-home.png" 10 10 1 2 3
mkdir -p "$tmp/cases/pre-existing-nonempty-screenshots/slot-2/walk-1/screenshots"
make_png "$tmp/cases/pre-existing-nonempty-screenshots/slot-2/walk-1/screenshots/01-live-shot.png" 10 10 4 5 6
rc=0; bash "$script" "$tmp/cases/pre-existing-nonempty-screenshots/slot-1/walk-1" "$tmp/cases/pre-existing-nonempty-screenshots/slot-2/walk-1" >/dev/null 2>&1 || rc=$?
check 'refuses target walk with non-empty screenshots/ dir' test "$rc" -ne 0

# 7. Remote sharing via --from <host> (stubbed ssh executing against a separate remote_home).
remote_home="$tmp/remote-home"
remote_w1="$remote_home/.cache/agent-team/walks/slot-1/2026-12-28-remote"
mkdir -p "$remote_w1/screenshots" "$tmp/remote-target/slot-2/.claude" "$tmp/stub-bin"
echo "remote secret report" >"$remote_w1/report.md"
make_png "$remote_w1/screenshots/01-booking-month-view.png" 430 932 11 22 33
make_png "$remote_w1/screenshots/02-booking-day-picker.png" 430 932 44 55 66
rsha01=$(sha256_of "$remote_w1/screenshots/01-booking-month-view.png")
rsha02=$(sha256_of "$remote_w1/screenshots/02-booking-day-picker.png")

cat >"$tmp/stub-bin/ssh" <<EOS
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$*" >>"$tmp/ssh.log"
if [ "\${STUB_SSH_FAIL:-0}" = "1" ]; then
  echo "ssh: connect to host remote-host: Operation timed out" >&2
  exit 255
fi
while [ "\$1" != "--" ]; do shift; done
shift # --
shift # host
HOME="$remote_home" exec "\$@"
EOS
chmod +x "$tmp/stub-bin/ssh"

remote_w2="$tmp/remote-target/slot-2/2026-12-28-remote"
remote_w1_tilde='~'"/.cache/agent-team/walks/slot-1/2026-12-28-remote"
out=$(PATH="$tmp/stub-bin:$PATH" bash "$script" "$remote_w1_tilde" "$remote_w2" --from remote-host 2>&1)
check 'remote --from share succeeds' grep -Fq 'copied 2 PNG(s)' <<<"$out"
check 'remote ssh invoked with expected host' grep -Fq -- '-- remote-host bash -s' "$tmp/ssh.log"
check 'remote report.md not copied' test ! -e "$remote_w2/report.md"
check 'remote PNGs byte-identical' bash -c '
  cmp -s "$1/01-booking-month-view.png" "$2/01-booking-month-view.png" &&
  cmp -s "$1/02-booking-day-picker.png" "$2/02-booking-day-picker.png"
' _ "$remote_w1/screenshots" "$remote_w2/shared-screenshots"

expected_remote_manifest=$(printf 'seq\tfile\tunit\tscreen\twidth\theight\tsha256\n01\t01-booking-month-view.png\tbooking\tmonth-view\t430\t932\t%s\n02\t02-booking-day-picker.png\tbooking\tday-picker\t430\t932\t%s\n' \
  "$rsha01" "$rsha02")
check 'remote manifest.tsv matches expected values' test "$(cat "$remote_w2/shared-screenshots/manifest.tsv")" = "$expected_remote_manifest"

# 8. Remote negative paths: non-PNG on remote, verdict filename on remote, unreachable host, invalid host option.
mkdir -p "$tmp/remote-neg-nonpng/slot-2/.claude"
echo "stray" >"$remote_w1/screenshots/extra.txt"
rc=0; PATH="$tmp/stub-bin:$PATH" bash "$script" "$remote_w1_tilde" "$tmp/remote-neg-nonpng/slot-2/2026-12-28-remote" --from remote-host >/dev/null 2>&1 || rc=$?
check 'remote refuses non-PNG file in screenshots/' test "$rc" -ne 0
check 'remote non-PNG leaves target clean' test ! -e "$tmp/remote-neg-nonpng/slot-2/2026-12-28-remote"
rm -f "$remote_w1/screenshots/extra.txt"

mkdir -p "$tmp/remote-neg-verdict/slot-2/.claude"
make_png "$remote_w1/screenshots/03-booking-failed.png" 10 10 1 2 3
rc=0; PATH="$tmp/stub-bin:$PATH" bash "$script" "$remote_w1_tilde" "$tmp/remote-neg-verdict/slot-2/2026-12-28-remote" --from remote-host >/dev/null 2>&1 || rc=$?
check 'remote refuses verdict word in filename' test "$rc" -ne 0
check 'remote verdict refusal leaves target clean' test ! -e "$tmp/remote-neg-verdict/slot-2/2026-12-28-remote"
rm -f "$remote_w1/screenshots/03-booking-failed.png"

mkdir -p "$tmp/remote-neg-down/slot-2/.claude"
rc=0; STUB_SSH_FAIL=1 PATH="$tmp/stub-bin:$PATH" bash "$script" "$remote_w1_tilde" "$tmp/remote-neg-down/slot-2/2026-12-28-remote" --from remote-host >/dev/null 2>&1 || rc=$?
check 'remote unreachable host fails non-zero' test "$rc" -ne 0
check 'remote unreachable host leaves target clean' test ! -e "$tmp/remote-neg-down/slot-2/2026-12-28-remote"

rc=0; bash "$script" "$w1" "$w2" --from "-badhost" >/dev/null 2>&1 || rc=$?
check 'invalid --from host refused' test "$rc" -eq 2

rc=0; bash "$script" "$w1" "../escape/walk-1" >/dev/null 2>&1 || rc=$?
check 'traversal in target path refused' test "$rc" -eq 2

rc=0; bash "$script" --help >/dev/null 2>&1 || rc=$?
check '--help exits 0' test "$rc" -eq 0

echo "muggle-shots-share: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
