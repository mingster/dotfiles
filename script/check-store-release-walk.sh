#!/usr/bin/env bash
# R24: Verify a matching UX-UI-WALK: PASS (mode: full, platform: ios|android, sha: <40-hex>)
# stands as the newest verdict on the release issue before App Store / Play Store submission.
# Usage: check-store-release-walk.sh --platform <ios|android> --sha <40-hex-sha>
#        (--issue <N> [--repo <owner/name>] | --comments-file <path>)
#   -h, --help  print this Usage block
set -euo pipefail

print_usage() { sed -n '/^# Usage:/,/^[^#]/{/^#/s/^# \{0,1\}//p;}' "${BASH_SOURCE[0]}"; }
die() { echo "check-store-release-walk: $*" >&2; exit "${2:-1}"; }

platform="" sha="" issue="" repo="" comments_file=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) print_usage; exit 0 ;;
    --platform) [ $# -ge 2 ] || die "--platform needs a value" 2; platform=$2; shift 2 ;;
    --sha) [ $# -ge 2 ] || die "--sha needs a value" 2; sha=$2; shift 2 ;;
    --issue) [ $# -ge 2 ] || die "--issue needs a value" 2; issue=$2; shift 2 ;;
    --repo) [ $# -ge 2 ] || die "--repo needs a value" 2; repo=$2; shift 2 ;;
    --comments-file) [ $# -ge 2 ] || die "--comments-file needs a value" 2; comments_file=$2; shift 2 ;;
    *) die "unknown argument: $1" 2 ;;
  esac
done

case "$platform" in
  ios|android) ;;
  *) die "--platform must be ios or android (got: ${platform:-empty})" 2 ;;
esac
sha=$(printf '%s' "$sha" | tr '[:upper:]' '[:lower:]')
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || die "--sha must be a full 40 character hex commit sha" 2

if [ -n "$comments_file" ] && [ -n "$issue" ]; then
  die "choose --issue or --comments-file, not both" 2
fi
if [ -z "$comments_file" ] && [ -z "$issue" ]; then
  die "provide --issue <N> or --comments-file <path>" 2
fi

if [ -n "$comments_file" ]; then
  [ -r "$comments_file" ] || die "cannot read --comments-file: $comments_file" 1
  comments_json=$(cat "$comments_file")
else
  [[ "$issue" =~ ^[0-9]+$ ]] || die "--issue must be numeric" 2
  gh_args=(issue view "$issue" --json comments)
  [ -z "$repo" ] || gh_args+=(--repo "$repo")
  comments_json=$(gh "${gh_args[@]}" 2>&1) || die "cannot read issue #$issue via gh: $comments_json"
fi

python3 -c '
import json
import re
import sys

want_platform = sys.argv[1].lower()
want_sha = sys.argv[2].lower()

try:
    raw = json.load(sys.stdin)
except ValueError as exc:
    print(f"check-store-release-walk: FAIL: invalid comments JSON: {exc}", file=sys.stderr)
    sys.exit(1)

if isinstance(raw, dict) and isinstance(raw.get("comments"), list):
    comments = raw["comments"]
elif isinstance(raw, list):
    comments = raw
else:
    print("check-store-release-walk: FAIL: unexpected comments payload shape", file=sys.stderr)
    sys.exit(1)

VERDICT_RE = re.compile(r"(?im)^UX-UI-WALK:\s*(PASS|HOLD)\b")
MODE_RE = re.compile(r"(?i)\bmode:\s*([a-z0-9_-]+)\b")
PLATFORM_RE = re.compile(r"(?i)\bplatform:\s*([a-z0-9_-]+)\b")
SHA_RE = re.compile(r"(?i)\bsha:\s*([0-9a-f]{7,40})\b")

latest_match = None
saw_any = []

for c in comments:
    if not isinstance(c, dict):
        continue
    body = (c.get("body") or "").replace("\r", "")
    vm = VERDICT_RE.search(body)
    if not vm:
        continue
    result = vm.group(1).upper()
    minimized = bool(c.get("isMinimized") or c.get("minimized"))
    if minimized and result != "HOLD":
        continue
    mm = MODE_RE.search(body)
    pm = PLATFORM_RE.search(body)
    sm = SHA_RE.search(body)
    mode = mm.group(1).lower() if mm else ""
    plat = pm.group(1).lower() if pm else ""
    csha = sm.group(1).lower() if sm else ""
    saw_any.append((result, mode, plat, csha))
    if plat == want_platform:
        if result == "HOLD" and csha and want_sha.startswith(csha):
            latest_match = (result, mode, plat, csha)
        elif result == "PASS" and csha == want_sha:
            latest_match = (result, mode, plat, csha)

if latest_match is None:
    if not saw_any:
        print(
            f"check-store-release-walk: FAIL: no active UX-UI-WALK verdict found for platform={want_platform} sha={want_sha}",
            file=sys.stderr,
        )
    else:
        q = "?"
        summary = "; ".join(f"{r}(mode={m or q}, platform={p or q}, sha={s or q})" for r, m, p, s in saw_any[-3:])
        print(
            f"check-store-release-walk: FAIL: no matching UX-UI-WALK: PASS (mode: full, platform: {want_platform}, sha: {want_sha}); found: {summary}",
            file=sys.stderr,
        )
    sys.exit(1)

result, mode, plat, csha = latest_match
if result != "PASS":
    print(
        f"check-store-release-walk: FAIL: latest UX-UI-WALK for platform={plat} sha={csha} is {result} (must be PASS with mode: full)",
        file=sys.stderr,
    )
    sys.exit(1)

if mode != "full":
    shown_mode = mode or "missing"
    print(
        f"check-store-release-walk: FAIL: UX-UI-WALK: PASS for platform={plat} sha={csha} has mode: {shown_mode} (store submission requires mode: full)",
        file=sys.stderr,
    )
    sys.exit(1)

print(f"check-store-release-walk: ok (UX-UI-WALK: PASS mode: full platform: {plat} sha: {csha})")
' "$platform" "$sha" <<<"$comments_json"
