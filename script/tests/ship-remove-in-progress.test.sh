#!/usr/bin/env bash
# Tests for ship.sh: a merge takes status:進行中 off every issue the PR closes, and a failed edit only warns (#3059).
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
. "$here/tests/lib/asdf-pin.sh"
# shellcheck source=script/tests/lib/ship-fixture.sh disable=SC1091
. "$here/tests/lib/ship-fixture.sh"

# `gh issue edit` logs its arguments and exits EDIT_RC. A failed `gh pr merge` comes from MERGE_RC. The rest is the fixture gh.
mkdir -p "$MF_DIR/edit-bin"
cat >"$MF_DIR/edit-bin/gh" <<EOS
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "issue edit") echo "\$*" >>"$MF_DIR/edits"; exit "\${EDIT_RC:-0}" ;;
  "pr merge") [ "\${MERGE_RC:-0}" = 0 ] || exit "\$MERGE_RC" ;;
esac
exec "$so_dir/bin/gh" "\$@"
EOS
chmod +x "$MF_DIR/edit-bin/gh"
PATH="$MF_DIR/edit-bin:$PATH"
for n in 31 32 33 34; do echo 'no secops line' >"$so_dir/issue-$n.txt"; done

ready_pr() { # <n> <body> ; a PR that passes every gate
  local h
  mf_pr_add "$1" "feat-inprog-$1" "$2"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$1.json")
  mf_self_review "$1" "$h"
  set_checks "$1" "$green_checks"
  post_verdict "$1" PASS "$h"
  : >"$MF_DIR/edits"
}
check() { # <label> <condition rc>
  if [ "$2" -eq 0 ]; then ok "$1"; else bad "$1" "rc=$SHIP_RC out=$SHIP_OUT edits=$(cat "$MF_DIR/edits")"; fi
}
edit_line() { echo "issue edit $1 --repo $2 --remove-label status:進行中"; }

ready_pr 1 $'Closes #31\nfixes: #32\nResolves acme/other#33\nCloses https://github.com/acme/web/issues/34\nRefs #35'
run_ship --repo example/repo --pr 1 --dry-run
[ "$SHIP_RC" -eq 0 ] && [ ! -s "$MF_DIR/edits" ]; check "a dry run edits no issue" $?
MERGE_RC=1 run_ship --repo example/repo --pr 1
[ "$SHIP_RC" -ne 0 ] && [ ! -s "$MF_DIR/edits" ]; check "a failed merge edits no issue" $?
run_ship --repo example/repo --pr 1
want=$({ edit_line 31 example/repo; edit_line 32 example/repo; edit_line 33 acme/other; edit_line 34 acme/web; } | sort)
[ "$SHIP_RC" -eq 0 ] && [ "$(sort "$MF_DIR/edits")" = "$want" ]
check "a merge clears every closing issue in its own repo and leaves Refs alone" $?

ready_pr 2 $'Closes #31\nCloses #32'
SHIP_OUT=$(EDIT_RC=1 bash "$here/ship.sh" --repo example/repo --pr 2 2>"$MF_DIR/err"); SHIP_RC=$?
[ "$SHIP_RC" -eq 0 ] && grep -q '^shipped PR 2 as ' <<<"$SHIP_OUT" && [ "$(jq -r .state "$MF_GH_DIR/pr-2.json")" = MERGED ]
check "a failed label edit leaves the merge and exit 0" $?
grep -q 'could not remove status:進行中 from example/repo#31' "$MF_DIR/err" && grep -q 'example/repo#32' "$MF_DIR/err"
check "each failed label edit warns on stderr and the next issue is still tried" $?

ready_pr 3 "No closing line"
run_ship --repo example/repo --pr 3
[ "$SHIP_RC" -eq 0 ] && [ ! -s "$MF_DIR/edits" ]; check "a PR that closes nothing edits no issue" $?

rm -rf "$so_dir"
echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
