#!/usr/bin/env bash
# Tests for ship.sh: a merge moves each closing issue carrying status:進行中 to closed via issue_state.py (#3059, #3393).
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

set_issue() { # <n> [label...]
  local n=$1
  shift
  echo 'no secops line' >"$so_dir/issue-$n.txt"
  if [ "$#" -gt 0 ]; then
    printf '%s\n' "$@" >"$so_dir/issue-$n.labels"
  else
    rm -f "$so_dir/issue-$n.labels"
  fi
}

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
  if [ "$2" -eq 0 ]; then ok "$1"; else bad "$1" "rc=$SHIP_RC out=$SHIP_OUT err=$(cat "$MF_DIR/err" 2>/dev/null) edits=$(cat "$MF_DIR/edits")"; fi
}
edit_line() { echo "issue edit $1 --repo $2 --remove-label status:進行中"; }

# Source guard: no direct `gh issue edit` state label write remains in script/ship.sh.
direct_edit_hits=$(grep -nE '^[[:space:]]*[^#]*\bgh[[:space:]]+issue[[:space:]]+edit\b' "$here/ship.sh" || true)
direct_label_hits=$(grep -nE '^[[:space:]]*[^#]*--(add|remove)-label\b' "$here/ship.sh" || true)
if [ -z "$direct_edit_hits" ] && [ -z "$direct_label_hits" ] \
  && grep -q 'issue_state.py' "$here/ship.sh" \
  && grep -q -- '--to closed --actor ship' "$here/ship.sh"; then
  ok "source guard: no direct gh issue edit state label write in script/ship.sh"
else
  bad "source guard: found direct label write or missing issue_state.py call" "edit=[$direct_edit_hits] label=[$direct_label_hits]"
fi

# Dry run, failed merge, and successful merge across own repo and other repos, leaving Refs untouched.
for n in 31 32 33 34 35; do set_issue "$n" "P1" "status:進行中"; done
ready_pr 1 $'Closes #31\nfixes: #32\nResolves acme/other#33\nCloses https://github.com/acme/web/issues/34\nRefs #35'
run_ship --repo example/repo --pr 1 --dry-run
[ "$SHIP_RC" -eq 0 ] && [ ! -s "$MF_DIR/edits" ]; check "a dry run edits no issue" $?
MERGE_RC=1 run_ship --repo example/repo --pr 1
[ "$SHIP_RC" -ne 0 ] && [ ! -s "$MF_DIR/edits" ]; check "a failed merge edits no issue" $?
SHIP_OUT=$(bash "$here/ship.sh" --repo example/repo --pr 1 2>"$MF_DIR/err"); SHIP_RC=$?
want=$({ edit_line 31 example/repo; edit_line 32 example/repo; edit_line 33 acme/other; edit_line 34 acme/web; } | sort)
[ "$SHIP_RC" -eq 0 ] && [ "$(sort "$MF_DIR/edits")" = "$want" ] && [ ! -s "$MF_DIR/err" ]
check "a merge clears every closing issue in its own or another repo and leaves Refs alone" $?

# Issues without status:進行中 (no state label or another state label) are skipped quietly with no warning.
set_issue 36 "P2"
set_issue 37 "ready-for-agent"
set_issue 38
ready_pr 4 $'Closes #36\nCloses #37\nCloses #38'
SHIP_OUT=$(bash "$here/ship.sh" --repo example/repo --pr 4 2>"$MF_DIR/err"); SHIP_RC=$?
[ "$SHIP_RC" -eq 0 ] && grep -q '^shipped PR 4 as ' <<<"$SHIP_OUT" && [ ! -s "$MF_DIR/edits" ] && [ ! -s "$MF_DIR/err" ]
check "issues without status:進行中 are skipped with no edit and no warning" $?

# Failure path 1: refused move by issue_state.py warns with issue number, next issue is still cleared, exit stays 0.
set_issue 31 "status:進行中" "blocked"
set_issue 32 "status:進行中"
ready_pr 5 $'Closes #31\nCloses #32'
SHIP_OUT=$(bash "$here/ship.sh" --repo example/repo --pr 5 2>"$MF_DIR/err"); SHIP_RC=$?
want=$(edit_line 32 example/repo)
[ "$SHIP_RC" -eq 0 ] && grep -q '^shipped PR 5 as ' <<<"$SHIP_OUT" && [ "$(jq -r .state "$MF_GH_DIR/pr-5.json")" = MERGED ]
check "a refused move leaves the merge and exit 0" $?
grep -q 'example/repo#31' "$MF_DIR/err" && grep -qi 'refused' "$MF_DIR/err" && [ "$(cat "$MF_DIR/edits")" = "$want" ]
check "a refused move warns with the issue number and still clears the next issue" $?

# Failure path 2: failed gh issue edit inside issue_state.py warns with each issue number, tries next, exit stays 0.
set_issue 31 "status:進行中"
set_issue 32 "status:進行中"
ready_pr 2 $'Closes #31\nCloses #32'
SHIP_OUT=$(EDIT_RC=1 bash "$here/ship.sh" --repo example/repo --pr 2 2>"$MF_DIR/err"); SHIP_RC=$?
[ "$SHIP_RC" -eq 0 ] && grep -q '^shipped PR 2 as ' <<<"$SHIP_OUT" && [ "$(jq -r .state "$MF_GH_DIR/pr-2.json")" = MERGED ]
check "a failed label edit leaves the merge and exit 0" $?
grep -q 'could not remove status:進行中 from example/repo#31' "$MF_DIR/err" && grep -q 'example/repo#32' "$MF_DIR/err"
check "each failed label edit warns on stderr and the next issue is still tried" $?

# A PR that closes nothing edits no issue and prints no warning.
ready_pr 3 "No closing line"
SHIP_OUT=$(bash "$here/ship.sh" --repo example/repo --pr 3 2>"$MF_DIR/err"); SHIP_RC=$?
[ "$SHIP_RC" -eq 0 ] && [ ! -s "$MF_DIR/edits" ] && [ ! -s "$MF_DIR/err" ]
check "a PR that closes nothing edits no issue" $?

rm -rf "$so_dir"
echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
