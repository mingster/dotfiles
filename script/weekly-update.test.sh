#!/usr/bin/env bash
# Tests for the dependency check step of script/weekly-update.sh. The update slices are covered by
# script/tests/weekly-update.test.sh. The real helper runs with stub bun, orca and gh, so nothing uses the network.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# shellcheck source=tests/lib/git-identity.sh
. "$here/tests/lib/git-identity.sh"
use_test_git_identity "$tmp"
pass=0 fail=0
ok() { echo "ok   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL $1: ${2:-}"; fail=$((fail + 1)); }
has() { grep -qxF -- "$2" <<<"$out" && ok "$1" || bad "$1" "$out"; }

work="$tmp/dotfiles"
mkdir -p "$tmp/bin" "$work/script" "$tmp/app/web"
cp "$here/weekly-update.sh" "$here/check-deps-weekly.sh" "$work/script/"
printf '#!/usr/bin/env bash\nexit 0\n' >"$work/script/agent-team.sh"
chmod +x "$work/script/agent-team.sh"
git init -q -b main "$work"
git -C "$work" add -A
git -C "$work" commit -qm init

echo '{}' >"$tmp/app/web/package.json"
: >"$tmp/app/web/bun.lock"
cat >"$tmp/bin/bun" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$BUN_LOG"
case "$1" in
  outdated) printf 'bun outdated v1.4.5\n| Package | Current | Update | Latest |\n| better-auth | 1.0.0 | 1.0.0 | 1.0.1 |\n' ;;
  audit) echo '{"pkg-a":[{"severity":"critical"}]}'; exit 1 ;;
esac
EOS
cat >"$tmp/bin/orca" <<'EOS'
#!/usr/bin/env bash
[ "$1" = repo ] && printf '{"result":{"repos":[{"path":"%s"}]}}' "$APP"
exit 0
EOS
printf '#!/usr/bin/env bash\necho "$*" >>"$GH_LOG"\n' >"$tmp/bin/gh"
chmod +x "$tmp/bin/"*

run() {
  : >"$tmp/bun.log"
  : >"$tmp/gh.log"
  out=$(env PATH="$tmp/bin:$PATH" APP="$tmp/app" BUN_LOG="$tmp/bun.log" GH_LOG="$tmp/gh.log" \
    WEEKLY_UPDATE_DOTFILES="$work" WEEKLY_UPDATE_PROJECTS="$projects" \
    WEEKLY_UPDATE_PROJECTS_CONF="$tmp/no-conf" WEEKLY_UPDATE_SKIP_APPLY=1 WEEKLY_UPDATE_NO_PUSH=1 \
    WEEKLY_UPDATE_TESTS_mattpocock=true WEEKLY_UPDATE_TESTS_pstack=true WEEKLY_UPDATE_TESTS_toolchain=true \
    /bin/bash "$work/script/weekly-update.sh" "$@" 2>&1)
  rc=$?
}

finding='deps app/web: ACTION REQUIRED: 1 critical, 0 high advisories (pkg-a); outdated pins: better-auth 1.0.0 -> 1.0.1; 1 outdated packages'
planned='PLANNED deps check app/web: bun outdated, bun audit --json'

projects="$tmp/gone:$tmp/app"
run
[ "$rc" -eq 0 ] && ok 'findings do not fail the weekly run' || bad 'findings do not fail the weekly run' "rc=$rc $out"
has 'a missing project is skipped' 'deps gone: skipped (no such directory)'
sed -n '/^weekly-update: summary$/,$p' <<<"$out" | grep -qxF -- "$finding" \
  && ok 'the finding is in the summary' || bad 'the finding is in the summary' "$out"

run --dry-run
has 'dry run lists the deps check' "$planned"
[ "$rc" -eq 0 ] && [ ! -s "$tmp/bun.log" ] && [ ! -s "$tmp/gh.log" ] && ok 'dry run calls neither bun nor gh' \
  || bad 'dry run calls neither bun nor gh' "rc=$rc $(cat "$tmp/bun.log" "$tmp/gh.log")"
[ -z "$(git -C "$work" status --porcelain)" ] && ok 'dry run leaves the tree clean' || bad 'dry run leaves the tree clean'

projects=''
run
has 'no configured project falls back to Orca' "$finding"

git -C "$work" rm -q script/check-deps-weekly.sh
git -C "$work" commit -qm 'no helper'
run
[ "$rc" -eq 0 ] && ok 'a missing helper does not fail the run' || bad 'a missing helper does not fail the run' "rc=$rc $out"
has 'a missing helper is named' 'deps: skipped (check-deps-weekly.sh missing)'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
