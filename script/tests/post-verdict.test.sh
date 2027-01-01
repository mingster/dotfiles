#!/usr/bin/env bash
# T21 (spec #286, R6): post-verdict.sh output is what ship.sh parses, for PASS, PASS+NOTES and FAIL.
# Real git, fake gh and orca from the shared fixture; nothing leaves the temp dir.
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/merge-fixture.sh
. "$here/tests/lib/merge-fixture.sh"
mf_setup; trap mf_teardown EXIT
# shellcheck source=lib/asdf-pin.sh
. "$here/tests/lib/asdf-pin.sh"
export HOME="$MF_DIR/home" ORCA_CLI_COMMAND="$MF_BIN/orca" MF_TOPLEVEL="$MF_DIR/home/orca/workspaces/proj/lead-x"
mkdir -p "$MF_TOPLEVEL"
printf '#!/usr/bin/env bash\nexit 0\n' > "$MF_BIN/cleanup"; chmod +x "$MF_BIN/cleanup"
mf_orca_add_run run_a; mf_orca_add_worker run_a ctx_verify completed /w/v; mf_orca_add_worker run_a ctx_author completed /w/a
cd "$MF_REPO" || exit 1
# ship.sh checks the PR text for private names and fails without a pattern file.
printf 'xyzzynomatch\nzzprivproj\n' >"$MF_DIR/names.pattern"
export NO_PROJECT_NAMES_FILE="$MF_DIR/names.pattern"

pass=0 fail=0
ok() { echo "ok   $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; fail=$((fail+1)); }
say() { if [ "$1" = 0 ]; then ok "$2"; else bad "$2${3:+ ($3)}"; fi; }

body=$'## Verification\n- Passed.'
new_pr() {
  mf_pr_add "$1" "pv$1" "$body" "script/pv$1.sh"
  local h f="$MF_GH_DIR/pr-$1.json"
  h=$(jq -r .headRefOid "$f")
  jq '.body += "\n\nBuilder: agent=cursor model=grok-4.7-high\n\n## Self-check\n$ bash script/checks-local.sh\nexit 0\n" | .statusCheckRollup = [{"name":"t","status":"COMPLETED","conclusion":"SUCCESS"}]' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  printf '%s' "$h"
}
post_checks() { gh pr comment "$1" --repo example/repo --body "Checks: PASS head=$2" >/dev/null; }
verdict() { bash "$here/post-verdict.sh" --repo example/repo --pr "$@" 2>&1; }
merge() { bash "$here/ship.sh" --repo example/repo --pr "$1" "${@:3}" 2>&1; }
first_line() { jq -r '[.comments[] | select(.body | startswith("Verdict:"))][-1].body | split("\n")[0]' "$MF_GH_DIR/pr-$1.json"; }

# PASS
h=$(new_pr 41); post_checks 41 "$h"
out=$(verdict 41 --result PASS --head "$h" --verifier ctx_verify --author ctx_author --agent claude --model opus); code=$?
say "$code" "PASS: helper posts" "$out"
[ "$(first_line 41)" = "Verdict: PASS head=$h verifier=ctx_verify author=ctx_author agent=claude model=opus" ] && ok "PASS: first line is exactly the parsed form" || bad "PASS line: $(first_line 41)"
grep -Fq "gh api -X POST repos/example/repo/statuses/$h -f state=success -f context=review" "$MF_GH_LOG" && ok "PASS: posts review success commit status" || bad "PASS review status missing"
out=$(merge 41 "$h"); code=$?
[ "$code" -eq 0 ] && grep -q '^shipped' <<<"$out" && ok "PASS: ship accepts it" || bad "PASS merge: $out"

# PASS+NOTES with a Command line and ## Notes bullet
h=$(new_pr 42); post_checks 42 "$h"
verdict 42 --result PASS+NOTES --head "$h" --verifier ctx_verify --author ctx_author --agent claude --model opus --command "bun test a.test.ts" --notes $'## Notes\n- Unchecked paths covered by hand.' >/dev/null
[ "$(first_line 42)" = "Verdict: PASS+NOTES head=$h verifier=ctx_verify author=ctx_author agent=claude model=opus" ] && ok "PASS+NOTES: first line parsed form" || bad "NOTES line: $(first_line 42)"
jq -r '.comments[-1].body' "$MF_GH_DIR/pr-42.json" | grep -qx 'Command: bun test a.test.ts' && ok "PASS+NOTES: Command line present" || bad "no Command line"
out=$(merge 42 "$h"); code=$?
[ "$code" -ne 0 ] && [[ "$out" == *"PASS+NOTES"* ]] && ok "PASS+NOTES: ship refuses until note is addressed" || bad "NOTES unaddressed merge: $code $out"
gh pr comment 42 --repo example/repo --body "verified safe: unchecked paths checked by hand" >/dev/null
out=$(merge 42 "$h"); code=$?
[ "$code" -eq 0 ] && grep -q '^shipped' <<<"$out" && ok "PASS+NOTES: ship accepts it once addressed" || bad "NOTES merge: $out"

# #3333: PASS+NOTES without ## Notes and a top-level "- " bullet exits non-zero, prints the form, and posts nothing
h=$(new_pr 67); post_checks 67 "$h"; before=$(jq '.comments|length' "$MF_GH_DIR/pr-67.json")
for bad_notes in "" \
                 "Unchecked paths covered by hand." \
                 $'## Notes\n' \
                 $'## Notes\n  - indented bullet' \
                 $'## Notes\n* star bullet' \
                 $'## Notes\n- ' \
                 $'## Notes\n\n## Evidence\n- bullet under other heading' \
                 $'## Notes\n\nUnchecked paths:\n- script/alpha.sh'; do
  out=$(verdict 67 --result PASS+NOTES --head "$h" --verifier ctx_verify --author ctx_author --agent claude --model opus --notes "$bad_notes"); code=$?
  [ "$code" -ne 0 ] && [[ "$out" == *"## Notes"* ]] && [[ "$out" == *"- "* ]] && [ "$(jq '.comments|length' "$MF_GH_DIR/pr-67.json")" = "$before" ] \
    && ok "PASS+NOTES refuses invalid notes (${bad_notes//$'\n'/\\n})" \
    || bad "PASS+NOTES invalid notes (${bad_notes//$'\n'/\\n}): rc=$code out=$out"
done
out=$(verdict 67 --result PASS+NOTES --head "$h" --verifier ctx_verify --author ctx_author --agent claude --model opus --notes $'Checked locally.\n\n## Notes\n\n- Confirm retry limit'); code=$?
say "$code" "PASS+NOTES with ## Notes and one top-level - bullet posts" "$out"
[ "$(jq '.comments|length' "$MF_GH_DIR/pr-67.json")" = "$((before + 1))" ] && ok "PASS+NOTES valid form adds one comment" || bad "PASS+NOTES comment count mismatch"

# FAIL is read as a FAIL: alone it blocks, and a newer PASS decides
h=$(new_pr 43); post_checks 43 "$h"
verdict 43 --result FAIL --head "$h" --verifier ctx_other --author ctx_author --command "bash script/tests/post-verdict.test.sh" --notes "- [ ] name the failing command" >/dev/null
grep -Fq "gh api -X POST repos/example/repo/statuses/$h -f state=failure -f context=review" "$MF_GH_LOG" && ok "FAIL: posts review failure commit status" || bad "FAIL review status missing"
mf_orca_add_worker run_a ctx_other completed /w/o
out=$(merge 43 "$h"); code=$?
[ "$code" -eq 1 ] && ! grep -q 'ignored Verdict' <<<"$out" && ok "FAIL: parsed, not named as ignored" || bad "FAIL alone: $out"
verdict 43 --result PASS --head "$h" --verifier ctx_verify --author ctx_author --agent claude --model opus >/dev/null
out=$(merge 43 "$h"); code=$?
[ "$code" -eq 0 ] && grep -q '^shipped' <<<"$out" && ok "FAIL: a newer PASS decides" || bad "FAIL+PASS: $out"

# 1027: a FAIL without --command, or without a "- [ ]" fix line, posts nothing
h=$(new_pr 54); before=$(jq '.comments|length' "$MF_GH_DIR/pr-54.json")
out=$(verdict 54 --result FAIL --head "$h" --verifier ctx_verify --author ctx_author); code=$?
[ "$code" -ne 0 ] && [[ "$out" == *"FAIL needs --command"* ]] && [ "$(jq '.comments|length' "$MF_GH_DIR/pr-54.json")" = "$before" ] && ok "FAIL without --command posts nothing" || bad "FAIL no command: $out"
out=$(verdict 54 --result FAIL --head "$h" --verifier ctx_verify --author ctx_author --command "   " --notes "- [ ] fix it"); code=$?
[ "$code" -ne 0 ] && [[ "$out" == *"FAIL needs --command"* ]] && [ "$(jq '.comments|length' "$MF_GH_DIR/pr-54.json")" = "$before" ] && ok "FAIL with a blank --command posts nothing" || bad "FAIL blank command: $out"
out=$(verdict 54 --result FAIL --head "$h" --verifier ctx_verify --author ctx_author --command "bash script/tests/post-verdict.test.sh" --notes "prose only"); code=$?
[ "$code" -ne 0 ] && [[ "$out" == *"FAIL needs a - [ ] fix line"* ]] && [ "$(jq '.comments|length' "$MF_GH_DIR/pr-54.json")" = "$before" ] && ok "FAIL without a fix line posts nothing" || bad "FAIL no fix line: $out"
out=$(verdict 54 --result FAIL --head "$h" --verifier ctx_verify --author ctx_author --command "bash script/tests/post-verdict.test.sh" --notes "- [ ]" ); code=$?
[ "$code" -ne 0 ] && [[ "$out" == *"FAIL needs a - [ ] fix line"* ]] && [ "$(jq '.comments|length' "$MF_GH_DIR/pr-54.json")" = "$before" ] && ok "FAIL with an empty checkbox posts nothing" || bad "FAIL empty box: $out"
out=$(verdict 54 --result FAIL --head "$h" --verifier ctx_verify --author ctx_author --command "bash script/tests/post-verdict.test.sh" --notes $'- [x] already done\n- [ ] fix the missing command' --print); code=$?
[ "$code" -eq 0 ] && [[ "$out" == *"Command: bash script/tests/post-verdict.test.sh"* ]] && [[ "$out" == *"- [ ] fix the missing command"* ]] && [ "$(jq '.comments|length' "$MF_GH_DIR/pr-54.json")" = "$before" ] && ok "FAIL --print shows the command and the fix line and posts nothing" || bad "FAIL print: $out"
out=$(verdict 54 --result FAIL --head "$h" --verifier ctx_verify --author ctx_author --command "bash script/tests/post-verdict.test.sh" --notes $'- [ ] fix the missing command'); code=$?
say "$code" "FAIL with --command and a fix line posts" "$out"
body=$(jq -r '.comments[-1].body' "$MF_GH_DIR/pr-54.json")
[[ "$body" == *"Command: bash script/tests/post-verdict.test.sh"* ]] && [[ "$body" == *"- [ ] fix the missing command"* ]] && ok "FAIL comment carries the command and the fix line" || bad "FAIL body: $body"

# Bad flags post nothing
h=$(new_pr 44); before=$(jq '.comments|length' "$MF_GH_DIR/pr-44.json")
for args in "--result MAYBE --head $h --verifier ctx_verify --author ctx_author" \
            "--result PASS --head abc123 --verifier ctx_verify --author ctx_author" \
            "--result PASS --head $h --verifier ctx_verify --author ctx_verify" \
            "--result PASS --head $h --verifier bad\$id --author ctx_author" \
            "--result PASS --head $h --verifier ctx_verify"; do
  # shellcheck disable=SC2086
  out=$(verdict 44 $args); code=$?
  [ "$code" -ne 0 ] && [ "$(jq '.comments|length' "$MF_GH_DIR/pr-44.json")" = "$before" ] && ok "refuses: ${args%% --head*}${args##*--head $h}" || bad "bad flags posted or exited 0: $args"
done

# --correction links a prior comment
h=$(new_pr 46); post_checks 46 "$h"
out=$(verdict 46 --result PASS --head "$h" --verifier ctx_verify --author ctx_author --correction "https://example.test/pull/46#issuecomment-99" --notes "Resolved findings."); code=$?
say "$code" "--correction posts successfully" "$out"
[ "$(first_line 46)" = "Verdict: PASS head=$h verifier=ctx_verify author=ctx_author" ] && ok "--correction: first line parsed form" || bad "correction line: $(first_line 46)"
jq -r '.comments[-1].body' "$MF_GH_DIR/pr-46.json" | grep -qx 'Correction: https://example.test/pull/46#issuecomment-99' && ok "--correction line present" || bad "missing Correction line"

# --print builds the body without posting
h=$(new_pr 45)
out=$(verdict 45 --result PASS --head "$h" --verifier ctx_verify --author ctx_author --print); code=$?
[ "$code" -eq 0 ] && [ "$(head -1 <<<"$out")" = "Verdict: PASS head=$h verifier=ctx_verify author=ctx_author" ] && [ "$(jq '.comments|length' "$MF_GH_DIR/pr-45.json")" = 0 ] && ok "--print shows the body and posts nothing" || bad "--print: $out"

# T544: --author must be a dispatch id (ctx_...), unknown, or a configured coordinator id
h=$(new_pr 47); before=$(jq '.comments|length' "$MF_GH_DIR/pr-47.json")
out=$(verdict 47 --result PASS --head "$h" --verifier ctx_verify --author term_59f754da-570d-4e18-a384-083e793d930c); code=$?
[ "$code" -ne 0 ] && [ "$(jq '.comments|length' "$MF_GH_DIR/pr-47.json")" = "$before" ] && ok "T544: a terminal id author is refused, nothing posted" || bad "T544 terminal id: $out"
out=$(verdict 47 --result PASS --head "$h" --verifier ctx_verify --author ctx_author); code=$?
say "$code" "T544: a dispatch id author is accepted" "$out"
h=$(new_pr 48)
out=$(verdict 48 --result PASS --head "$h" --verifier ctx_verify --author unknown); code=$?
say "$code" "T544: author=unknown is accepted" "$out"
cfg="$MF_DIR/pvcfg"; mkdir -p "$cfg"; cp "$here/post-verdict.sh" "$here/apply-local-overlay.py" "$here/ship.config.example.json" "$cfg/"
h=$(new_pr 49)
out=$(bash "$cfg/post-verdict.sh" --repo example/repo --pr 49 --result PASS --head "$h" --verifier ctx_verify --author term_coord 2>&1); code=$?
[ "$code" -ne 0 ] && ok "T544: a coordinator id is refused when none is configured" || bad "T544 unconfigured coordinator: $out"
printf '{"coordinator_ids":["term_coord"]}\n' > "$cfg/ship.local.json"
out=$(bash "$cfg/post-verdict.sh" --repo example/repo --pr 49 --result PASS --head "$h" --verifier ctx_verify --author term_coord 2>&1); code=$?
say "$code" "T544: a configured coordinator id is accepted" "$out"

# Issue 866: --agent and --model record the verifier's agent and model on the Verdict line, together or not at all
h=$(new_pr 50)
out=$(verdict 50 --result PASS --head "$h" --verifier ctx_verify --author ctx_author --agent claude --model opus --print); code=$?
[ "$code" -eq 0 ] && [ "$(head -1 <<<"$out")" = "Verdict: PASS head=$h verifier=ctx_verify author=ctx_author agent=claude model=opus" ] && ok "--agent and --model go on the Verdict line" || bad "agent/model line: $out"
out=$(verdict 50 --result PASS --head "$h" --verifier ctx_verify --author ctx_author --agent claude --print); code=$?
[ "$code" -ne 0 ] && ok "--agent without --model is refused" || bad "agent without model: $out"
out=$(verdict 50 --result PASS --head "$h" --verifier ctx_verify --author ctx_author --agent 'cl aude' --model opus --print); code=$?
[ "$code" -ne 0 ] && ok "--agent with a space is refused" || bad "agent with space: $out"

# Issue 1386: a Verdict for a head the PR has moved past is refused and nothing is posted
h=$(new_pr 51)
old=$(printf '%040d' 1)
before=$(jq '.comments|length' "$MF_GH_DIR/pr-51.json")
out=$(verdict 51 --result PASS --head "$old" --verifier ctx_verify --author ctx_author); code=$?
[ "$code" -ne 0 ] && [[ "$out" == *"stale head: PR is at $h"* ]] && [ "$(jq '.comments|length' "$MF_GH_DIR/pr-51.json")" = "$before" ] && ok "a stale head is refused, nothing posted" || bad "stale head: $out"

before=$(jq '.comments|length' "$MF_GH_DIR/pr-51.json")
out=$(bash "$here/post-verdict.sh" --help 2>&1); code=$?
[ "$code" -eq 0 ] && [[ "$out" == *--corrects* && "$out" == *--supersedes* ]] && [ "$(jq '.comments|length' "$MF_GH_DIR/pr-51.json")" = "$before" ] \
  && ok "--help prints the Usage block with the aliases and posts nothing" || bad "--help: $code $out"

# Issue 1937: PR merged through --ship (the real ship.sh) completes the card.
board_orca="$MF_DIR/board-orca"; board_log="$MF_DIR/board.log"; : > "$board_log"
cat > "$board_orca" <<FAKE
#!/usr/bin/env bash
case "\$1 \$2" in
  'worktree list') echo '{"ok":true,"result":{"worktrees":[{"path":"/wt/pv55","branch":"refs/heads/pv55"}]}}' ;;
  'worktree set') echo "\$*" >> "$board_log" ;;
  *) exec "$MF_BIN/orca" "\$@" ;;
esac
FAKE
chmod +x "$board_orca"
h=$(new_pr 55); post_checks 55 "$h"
out=$(ORCA_CLI_COMMAND="$board_orca" verdict 55 --result PASS --head "$h" --verifier ctx_verify --author ctx_author --agent claude --model opus --ship); code=$?
[ "$code" -eq 0 ] && [[ "$out" == *"shipped PR 55"* ]] && grep -Fxq 'worktree set --worktree path:/wt/pv55 --workspace-status completed' "$board_log" \
  && ok "--ship: the merge sets the card completed" || bad "--ship board ($code): $out / $(cat "$board_log")"

# Issue 1679: --ship runs ship.sh after a PASS at the current head, no bypass flags. Fake ship.sh and a fake dotfiles checkout.
ship_log="$MF_DIR/ship.log"; : > "$ship_log"
fake_ship="$MF_DIR/fake-ship.sh"
printf '#!/usr/bin/env bash\necho "ship $*" >> "%s"\n[ -z "${FAKE_SHIP_REFUSE:-}" ] || { echo "ship: refused: $FAKE_SHIP_REFUSE" >&2; exit 1; }\n' "$ship_log" > "$fake_ship"
df_origin="$MF_DIR/df-origin.git"; df="$MF_DIR/df"
git init -q --bare "$df_origin"; git clone -q "$df_origin" "$df" 2>/dev/null
mkdir -p "$df/script"; printf '#!/usr/bin/env bash\necho fleet-pull >> "%s"\n' "$ship_log" > "$df/script/fleet-pull.sh"
git -C "$df" add -A >/dev/null; git -C "$df" -c user.email=t@t -c user.name=t commit -qm init
git -C "$df" push -q origin HEAD:main 2>/dev/null; git -C "$df" branch -u origin/main >/dev/null 2>&1
# Move origin/main ahead of $df so a stray git pull advances HEAD, and symlink $HOME/dotfiles to $df too.
echo ahead > "$df/ahead.txt"
git -C "$df" add ahead.txt >/dev/null; git -C "$df" -c user.email=t@t -c user.name=t commit -qm ahead
git -C "$df" push -q origin HEAD:main 2>/dev/null
git -C "$df" reset -q --hard HEAD~1
df_head_before=$(git -C "$df" rev-parse HEAD)
ln -s "$df" "$HOME/dotfiles"
real_git=$(command -v git)
git_spy_dir="$MF_DIR/git-spy"; mkdir -p "$git_spy_dir"
pull_log="$MF_DIR/git-pull.log"; : > "$pull_log"
cat > "$git_spy_dir/git" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
  if [ "\$arg" = pull ]; then
    echo "git \$*" >> "$pull_log"
    break
  fi
done
exec "$real_git" "\$@"
EOF
chmod +x "$git_spy_dir/git"
export POST_VERDICT_SHIP_SH="$fake_ship" POST_VERDICT_DOTFILES="$df"
h=$(new_pr 60)
out=$(verdict 60 --result PASS --head "$h" --verifier ctx_verify --author ctx_author --agent claude --model opus --ship); code=$?
[ "$code" -eq 0 ] && grep -qx 'ship --repo example/repo --pr 60' "$ship_log" && ! grep -q fleet-pull "$ship_log" \
  && [[ "$out" != *"fleet-pull-after-ship.log"* ]] && [[ "$out" != *"dotfiles sync"* ]] \
  && ok "--ship: PASS at head runs ship.sh with only --repo and --pr, no fleet-pull or sync log for another repo" || bad "--ship PASS: $out / $(cat "$ship_log")"
: > "$ship_log"; h=$(new_pr 61)
out=$(FAKE_SHIP_REFUSE="Checks on main is red" verdict 61 --result PASS --head "$h" --verifier ctx_verify --author ctx_author --agent claude --model opus --ship); code=$?
[ "$code" -eq 0 ] && [[ "$out" == *"SHIP REFUSED"*"Checks on main is red"* ]] && [ "$(grep -c '^ship ' "$ship_log")" = 1 ] && ok "--ship: a refusal is printed with ship.sh's reason, once, verdict stays posted" || bad "--ship refusal: $code $out"
: > "$ship_log"; h=$(new_pr 62); old=$(printf '%040d' 2)
out=$(verdict 62 --result PASS --head "$old" --verifier ctx_verify --author ctx_author --ship); code=$?
[ "$code" -ne 0 ] && [ ! -s "$ship_log" ] && ok "--ship: PASS at an old head posts nothing and ships nothing" || bad "--ship old head: $code $out"
out=$(verdict 62 --result FAIL --head "$h" --verifier ctx_verify --author ctx_author --command c --notes "- [ ] x" --ship); code=$?
[ "$code" -ne 0 ] && [ ! -s "$ship_log" ] && ok "--ship: a FAIL Verdict never ships" || bad "--ship FAIL: $code $out"
# #3483: dotfiles repo runs no second git pull or fleet-pull.sh; it names the sync log ship.sh writes to.
: > "$ship_log"; : > "$pull_log"; h=$(new_pr 63)
out=$(env -u SHIP_FLEET_PULL_LOG PATH="$git_spy_dir:$PATH" bash "$here/post-verdict.sh" --repo example/dotfiles --pr 63 --result PASS --head "$h" --verifier ctx_verify --author ctx_author --agent claude --model opus --ship 2>&1); code=$?
[ "$code" -eq 0 ] && grep -qx 'ship --repo example/dotfiles --pr 63' "$ship_log" \
  && ! grep -q fleet-pull "$ship_log" && [ ! -s "$pull_log" ] \
  && [ "$(git -C "$df" rev-parse HEAD)" = "$df_head_before" ] \
  && [[ "$out" == *"post-verdict: shipped PR 63"* ]] \
  && [[ "$out" == *"$HOME/.claude/state/fleet-pull-after-ship.log"* ]] \
  && ok "--ship: dotfiles runs no git pull or fleet-pull.sh and prints the default sync log" \
  || bad "--ship dotfiles default ($code): $out / ship=$(cat "$ship_log") / pull=$(cat "$pull_log")"
: > "$ship_log"; : > "$pull_log"; h=$(new_pr 68)
out=$(SHIP_FLEET_PULL_LOG="$MF_DIR/custom-sync.log" PATH="$git_spy_dir:$PATH" bash "$here/post-verdict.sh" --repo example/dotfiles --pr 68 --result PASS --head "$h" --verifier ctx_verify --author ctx_author --agent claude --model opus --ship 2>&1); code=$?
[ "$code" -eq 0 ] && ! grep -q fleet-pull "$ship_log" && [ ! -s "$pull_log" ] \
  && [[ "$out" == *"$MF_DIR/custom-sync.log"* ]] && [[ "$out" != *"$HOME/.claude/state/fleet-pull-after-ship.log"* ]] \
  && ok "--ship: dotfiles prints SHIP_FLEET_PULL_LOG when set" \
  || bad "--ship dotfiles custom log ($code): $out / ship=$(cat "$ship_log") / pull=$(cat "$pull_log")"
: > "$ship_log"; : > "$pull_log"; h=$(new_pr 69)
out=$(FAKE_SHIP_REFUSE="Checks on main is red" SHIP_FLEET_PULL_LOG="$MF_DIR/custom-sync.log" PATH="$git_spy_dir:$PATH" bash "$here/post-verdict.sh" --repo example/dotfiles --pr 69 --result PASS --head "$h" --verifier ctx_verify --author ctx_author --agent claude --model opus --ship 2>&1); code=$?
[ "$code" -eq 0 ] && [[ "$out" == *"post-verdict: SHIP REFUSED: ship: refused: Checks on main is red"* ]] \
  && [[ "$out" != *"$MF_DIR/custom-sync.log"* ]] && [[ "$out" != *"fleet-pull-after-ship.log"* ]] \
  && [[ "$out" != *"dotfiles sync"* ]] && ! grep -q fleet-pull "$ship_log" && [ ! -s "$pull_log" ] \
  && ok "--ship: dotfiles refusal prints SHIP REFUSED with exit 0 and no sync log" \
  || bad "--ship dotfiles refusal ($code): $out / ship=$(cat "$ship_log") / pull=$(cat "$pull_log")"
unset POST_VERDICT_SHIP_SH POST_VERDICT_DOTFILES

# Issue 1836: run from a dotfiles checkout, --ship runs ship.sh in the example/repo checkout, not in cwd.
# The fake ship refuses from a checkout whose origin is not --repo, as the real one does.
repo_co="$MF_DIR/checkouts/repo"; df_co="$MF_DIR/checkouts/dotfiles"
mkdir -p "$repo_co" "$df_co"
git init -q -b main "$repo_co"; git -C "$repo_co" remote add origin https://github.com/example/repo.git
git init -q -b main "$df_co"; git -C "$df_co" remote add origin https://github.com/example/dotfiles.git
cwd_ship_log="$MF_DIR/cwd-ship.log"; : > "$cwd_ship_log"
cwd_ship="$MF_DIR/cwd-ship.sh"
cat > "$cwd_ship" <<'EOF'
#!/usr/bin/env bash
slug=$(git remote get-url origin 2>/dev/null | sed -E 's#.*github\.com[:/]##; s#\.git$##')
echo "ship cwd=$(pwd -P) origin=$slug" >> "$CWD_SHIP_LOG"
[ "$slug" = "$2" ] || { echo "ship: refused: run from inside the ${2##*/} checkout (cwd origin is $slug)" >&2; exit 1; }
EOF
h=$(new_pr 64)
out=$(cd "$df_co" && CWD_SHIP_LOG="$cwd_ship_log" POST_VERDICT_SHIP_SH="$cwd_ship" POST_VERDICT_REPO_DIR="$repo_co" \
  bash "$here/post-verdict.sh" --repo example/repo --pr 64 --result PASS --head "$h" --verifier ctx_verify --author ctx_author --agent claude --model opus --ship 2>&1); code=$?
repo_co_real=$(cd "$repo_co" && pwd -P)
[ "$code" -eq 0 ] && [[ "$out" == *"post-verdict: shipped PR 64"* ]] && [ "$(wc -l < "$cwd_ship_log" | tr -d ' ')" = 1 ] \
  && grep -qxF "ship cwd=$repo_co_real origin=example/repo" "$cwd_ship_log" \
  && ok "--ship from a dotfiles checkout runs ship.sh in the example/repo checkout" || bad "--ship from dotfiles cwd: $code $out / $(cat "$cwd_ship_log")"

# No local example/repo checkout: ship.sh runs from cwd, so its own refusal is printed
: > "$cwd_ship_log"; h=$(new_pr 65)
out=$(cd "$df_co" && CWD_SHIP_LOG="$cwd_ship_log" POST_VERDICT_SHIP_SH="$cwd_ship" \
  bash "$here/post-verdict.sh" --repo example/repo --pr 65 --result PASS --head "$h" --verifier ctx_verify --author ctx_author --agent claude --model opus --ship 2>&1); code=$?
[ "$code" -eq 0 ] && [[ "$out" == *"post-verdict: SHIP REFUSED: ship: refused: run from inside the repo checkout (cwd origin is example/dotfiles)"* ]] \
  && ok "--ship with no example/repo checkout falls back to cwd and prints ship.sh's refusal" || bad "--ship no checkout: $code $out"


# #2142: --role secops-finops appends role as the last field; without it the line is unchanged
h=$(new_pr 66)
pv_args=(--result PASS --head "$h" --verifier ctx_verify --author ctx_author)
out=$(verdict 66 "${pv_args[@]}" --agent claude --model opus --role secops-finops --print)
[ "$(head -n 1 <<<"$out")" = "Verdict: PASS head=$h verifier=ctx_verify author=ctx_author agent=claude model=opus role=secops-finops" ] \
  && ok "--role secops-finops --print ends the first line with role=secops-finops" || bad "role line: $out"
out=$(verdict 66 "${pv_args[@]}" --agent claude --model opus --print)
[ "$(head -n 1 <<<"$out")" = "Verdict: PASS head=$h verifier=ctx_verify author=ctx_author agent=claude model=opus" ] \
  && ok "without --role the printed line is unchanged" || bad "plain line: $out"
out=$(verdict 66 "${pv_args[@]}" --agent claude --model opus --role qa --print); code=$?
[ "$code" -ne 0 ] && ok "--role qa is refused" || bad "--role qa: $out"
out=$(verdict 66 "${pv_args[@]}" --role secops-finops --print); code=$?
[ "$code" -ne 0 ] && grep -q -- '--role needs --agent and --model' <<<"$out" && ok "--role without --agent is refused" || bad "--role no agent: $out"
echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
