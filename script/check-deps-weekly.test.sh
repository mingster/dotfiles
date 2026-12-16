#!/usr/bin/env bash
# Tests for script/check-deps-weekly.sh. bun and orca are stubs that print fixtures, so nothing uses the network.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
script="$here/check-deps-weekly.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
pass=0 fail=0
ok() { echo "ok   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL $1: ${2:-}"; fail=$((fail + 1)); }

mkdir -p "$tmp/bin"
# The stub reads outdated.out, audit.out, *.err and *.rc from the project it runs in.
cat >"$tmp/bin/bun" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$BUN_LOG"
[ -f "$1.err" ] && cat "$1.err" >&2
[ -f "$1.out" ] && cat "$1.out"
[ -f "$1.rc" ] && exit "$(cat "$1.rc")"
exit 0
EOS
cat >"$tmp/bin/orca" <<'EOS'
#!/usr/bin/env bash
[ -n "${ORCA_REPOS:-}" ] || exit 1
cat "$ORCA_REPOS"
EOS
printf '#!/usr/bin/env bash\necho called >>"$GH_LOG"\n' >"$tmp/bin/gh"
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH" BUN_LOG="$tmp/bun.log" GH_LOG="$tmp/gh.log"
unset ORCA_REPOS
: >"$BUN_LOG"

# project <dir>: a clean bun project, as bun 1.4 reports one
project() {
  mkdir -p "$1"
  echo '{}' >"$1/package.json"
  : >"$1/bun.lock"
  echo 'bun outdated v1.4.5 (a7733435c)' >"$1/outdated.out"
  echo '{}' >"$1/audit.out"
}
# table <dir> <row>...: a bun outdated table, columns Package | Current | Update | Latest
table() {
  local dir="$1" row
  shift
  {
    echo 'bun outdated v1.4.5 (a7733435c)'
    echo '|--------------------------------------------|'
    echo '| Package             | Current | Update | Latest |'
    for row in "$@"; do
      echo '|---------------------|---------|--------|--------|'
      echo "$row"
    done
    echo '|--------------------------------------------|'
  } >"$dir/outdated.out"
}
run() { out=$(/bin/bash "$script" "$@" 2>&1); rc=$?; }
# want <name> <exact output>: the run exited 0 and printed exactly this
want() { [ "$rc" -eq 0 ] && [ "$out" = "$2" ] && ok "$1" || bad "$1" "rc=$rc out=$out"; }

# Clean
project "$tmp/clean"
run "$tmp/clean"
want 'clean project reports clean' 'deps clean: clean: 0 critical, 0 high advisories; pins up to date; 0 outdated packages'

# Critical and high advisories: bun audit exits 1 when it finds any
project "$tmp/vuln"
echo '{"pkg-b":[{"severity":"high"},{"severity":"critical"}],"pkg-a":[{"severity":"high"}],"pkg-c":[{"severity":"moderate"}]}' >"$tmp/vuln/audit.out"
echo 1 >"$tmp/vuln/audit.rc"
run "$tmp/vuln"
want 'critical and high advisories need action' 'deps vuln: ACTION REQUIRED: 1 critical, 2 high advisories (pkg-a, pkg-b); 1 lower severity advisories; pins up to date; 0 outdated packages'

# Every field of bun 1.4.5 output with placeholder values: each package maps to a list of advisories
project "$tmp/real"
cat >"$tmp/real/audit.out" <<'EOS'
{"pkg-d":[{"id":1,"url":"https://github.com/advisories/GHSA-0000-0000-0001","title":"pkg-d: example 1","severity":"critical","vulnerable_versions":">=1.0.0 <1.1.0","cwe":["CWE-78"],"cvss":{"score":0,"vectorString":null}},{"id":2,"url":"https://github.com/advisories/GHSA-0000-0000-0002","title":"pkg-d: example 2","severity":"high","vulnerable_versions":">=1.0.0 <1.1.0","cwe":["CWE-78"],"cvss":{"score":0,"vectorString":null}}]}
EOS
echo 1 >"$tmp/real/audit.rc"
run "$tmp/real"
want 'the full bun audit format is read' 'deps real: ACTION REQUIRED: 1 critical, 1 high advisories (pkg-d); pins up to date; 0 outdated packages'

# Moderate and low only
project "$tmp/minor"
echo '{"pkg-c":[{"severity":"moderate"},{"severity":"low"}]}' >"$tmp/minor/audit.out"
echo 1 >"$tmp/minor/audit.rc"
run "$tmp/minor"
want 'lower advisories alone need no action' 'deps minor: clean: 0 critical, 0 high advisories; 2 lower severity advisories; pins up to date; 0 outdated packages'

# Outdated pin: an exact pin shows Update equal to Current, so only Latest tells
project "$tmp/pins"
table "$tmp/pins" '| better-auth | 1.7.7 | 1.7.7 | 1.7.30 |' '| prisma (dev) | 7.10.1 | 7.11.0 | 7.11.0 |' '| left-pad | 1.0.0 | 1.0.1 | 1.0.1 |'
run "$tmp/pins"
want 'outdated pins need action' 'deps pins: ACTION REQUIRED: outdated pins: better-auth 1.7.7 -> 1.7.30, prisma 7.10.1 -> 7.11.0; 0 critical, 0 high advisories; 3 outdated packages'

# Names that only contain a pin name
project "$tmp/near"
table "$tmp/near" '| i18next | 1.0.0 | 1.0.0 | 2.0.0 |' '| @better-auth/passkey | 1.0.0 | 1.0.0 | 2.0.0 |' '| @prisma/client | 1.0.0 | 1.0.0 | 2.0.0 |'
run "$tmp/near"
want 'similar package names are not pins' 'deps near: clean: 0 critical, 0 high advisories; pins up to date; 3 outdated packages'

# A release candidate tagged latest: compare with the newest release in range instead
project "$tmp/rc"
table "$tmp/rc" '| prisma (dev) | 7.10.1 | 7.10.1 | 8.0.0-rc.43 |'
run "$tmp/rc"
want 'a prerelease is not an outdated pin' 'deps rc: clean: 0 critical, 0 high advisories; pins up to date; 1 outdated packages'

# Failures are never clean
project "$tmp/offline"
: >"$tmp/offline/audit.out"
echo 'error: POST audit - ConnectionRefused' >"$tmp/offline/audit.err"
echo 1 >"$tmp/offline/audit.rc"
echo 'error: ConnectionRefused downloading' >"$tmp/offline/outdated.err"
echo 1 >"$tmp/offline/outdated.rc"
run "$tmp/offline"
want 'a registry failure is reported' 'deps offline: CHECK FAILED: bun audit: error: POST audit - ConnectionRefused; bun outdated: error: ConnectionRefused downloading'

project "$tmp/format"
echo 'some new format' >>"$tmp/format/outdated.out"
echo '[]' >"$tmp/format/audit.out"
run "$tmp/format"
want 'unknown bun output is reported' 'deps format: CHECK FAILED: bun audit: unreadable output; bun outdated: unreadable output'

project "$tmp/half"
echo 1 >"$tmp/half/audit.rc"
table "$tmp/half" '| next | 1.0.0 | 1.0.0 | 2.0.0 |'
run "$tmp/half"
want 'a finding and a failure both show' 'deps half: ACTION REQUIRED: outdated pins: next 1.0.0 -> 2.0.0; bun audit: unreadable output; 1 outdated packages'

# Skips do not stop the round; web/ is found
mkdir -p "$tmp/plain" "$tmp/npm"
echo '{}' >"$tmp/npm/package.json"
project "$tmp/app/web"
run "$tmp/gone" "$tmp/plain" "$tmp/npm" "$tmp/app"
want 'missing and non bun directories are skipped' 'deps gone: skipped (no such directory)
deps plain: skipped (no package.json with a bun lockfile)
deps npm: skipped (no package.json with a bun lockfile)
deps app/web: clean: 0 critical, 0 high advisories; pins up to date; 0 outdated packages'

# No directory given: the Orca repo list
printf '{"result":{"repos":[{"path":"%s"},{"path":"%s"}]}}' "$tmp/clean" "$tmp/plain" >"$tmp/repos.json"
ORCA_REPOS="$tmp/repos.json" run
want 'falls back to the Orca repo list' 'deps clean: clean: 0 critical, 0 high advisories; pins up to date; 0 outdated packages
deps plain: skipped (no package.json with a bun lockfile)'
run
want 'a failed Orca listing is reported' 'deps: CHECK FAILED (no project given and orca repo list failed)'

# Only the two read only bun commands ran so far
extra=$(grep -vxE 'outdated --no-env-file|audit --json --no-env-file' "$BUN_LOG")
[ -s "$BUN_LOG" ] && [ -z "$extra" ] && ok 'runs only bun outdated and bun audit' || bad 'runs only bun outdated and bun audit' "$extra"

# Dry run
: >"$BUN_LOG"
run --dry-run "$tmp/app" "$tmp/gone"
want 'dry run lists the checks' 'PLANNED deps check app/web: bun outdated, bun audit --json
deps gone: skipped (no such directory)'
[ ! -s "$BUN_LOG" ] && ok 'dry run never runs bun' || bad 'dry run never runs bun' "$(cat "$BUN_LOG")"
[ ! -e "$GH_LOG" ] && ok 'never calls gh' || bad 'never calls gh'

run --apply
[ "$rc" -eq 2 ] && ok 'unknown flag exits 2' || bad 'unknown flag exits 2' "rc=$rc"

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
