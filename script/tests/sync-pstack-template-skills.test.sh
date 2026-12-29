#!/usr/bin/env bash
# Tests for sync-pstack-template-skills.sh against a fake plugins repo.
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home"
mkdir -p "$HOME/.agents/docs" "$HOME/.agents/agents"
U="$tmp/up"
D="$tmp/dotfiles"
P="$U/harness/pstack/claude-code"
C="$U/cursor-team-kit"
T="$D/templates/agent-team"
mkdir -p "$P/skills/poteto-mode/playbooks" "$P/skills/poteto-mode/scripts" "$P/skills/tdd" "$P/agents" "$P/docs/harness" \
  "$C/skills/deslop" "$C/rules" "$C/agents" "$U/dyl-stack/skills/principle-the-algorithm" "$U/dyl-stack/skills/dyl-mode" \
  "$D/script" "$D/.agents/skills/tdd" "$D/.agents/skills/grilling" \
  "$T/.agents/skills/poteto-mode" "$T/.agents/skills/gone" "$T/.agents/skills/orca-adapter" "$T/.agents/skills/elon" \
  "$T/docs/agents"
printf 'upstream poteto\n' >"$P/skills/poteto-mode/SKILL.md"
printf 'orchestrate\n' >"$P/skills/poteto-mode/playbooks/orchestrate.md"
printf '#!/bin/sh\n' >"$P/skills/poteto-mode/scripts/worktree-audit.sh"
printf -- '---\nname: tdd\n---\npstack tdd\n' >"$P/skills/tdd/SKILL.md"
printf 'agent\n' >"$P/agents/poteto-agent.md"
printf 'comment sicko\n' >"$P/agents/comment-sicko.md"
printf 'run /tdd, see **tdd** and `tdd` and [t](../tdd/SKILL.md), not /tdd-bugfix or /tddx\n' >"$P/docs/harness/claude-code.md"
printf 'MIT\n' >"$P/LICENSE"
printf 'deslop\n' >"$C/skills/deslop/SKILL.md"
printf 'rule\n' >"$C/rules/no-inline-imports.mdc"
printf 'ci\n' >"$C/agents/ci-watcher.md"
printf 'MIT\n' >"$C/LICENSE"
printf 'algorithm\n' >"$U/dyl-stack/skills/principle-the-algorithm/SKILL.md"
printf 'not pulled\n' >"$U/dyl-stack/skills/dyl-mode/SKILL.md"
git -C "$U" init -q
git -C "$U" add -A
git -C "$U" -c user.name=t -c user.email=t@t commit -qm init
cp "$here/sync-pstack-template-skills.sh" "$D/script/"
chmod +x "$D/script/sync-pstack-template-skills.sh"
printf 'old poteto\n' >"$T/.agents/skills/poteto-mode/SKILL.md"
printf 'stale\n' >"$T/.agents/skills/poteto-mode/stale.md"
printf 'gone\n' >"$T/.agents/skills/gone/SKILL.md"
printf 'orca adapter\n' >"$T/.agents/skills/orca-adapter/ORCA-ADAPTER.md"
printf 'elon\n' >"$T/.agents/skills/elon/SKILL.md"
printf 'keep local doc\n' >"$HOME/.agents/docs/local-note.md"
printf 'keep local agent\n' >"$HOME/.agents/agents/local-agent.md"
printf 'keep home root\n' >"$HOME/.agents/local-root.txt"
printf 'Vendored from [cursor/plugins](https://github.com/cursor/plugins/tree/6b0300214a09fd6029cfb7077043125758cd1fd2), pinned at `6b0300214a09fd6029cfb7077043125758cd1fd2`.\n' >"$T/docs/agents/pstack-attribution.md"
printf 'tier1 tdd\n' >"$D/.agents/skills/tdd/SKILL.md"
printf 'grilling\n' >"$D/.agents/skills/grilling/SKILL.md"
printf 'sha=abc\nskills=grilling tdd wizard\n' >"$D/.agents/skills/.mattpocock-upstream"
cat >"$D/script/.pstack-template-upstream" <<'EOF'
sha=old
tree=harness/pstack/claude-code .agents
tree=cursor-team-kit vendor/cursor-team-kit
skill=dyl-stack/skills/principle-the-algorithm
rename=tdd tdd-bugfix
skills=gone poteto-mode
EOF
git -C "$D" init -q

pass=0
fail=0
t() { if eval "$2"; then pass=$((pass + 1)); echo "ok   $1"; else fail=$((fail + 1)); echo "FAIL $1"; fi; }
sync() { DOTFILES="$D" PLUGINS_REPO="$U" "$D/script/sync-pstack-template-skills.sh" "$@" 2>&1; }

out=$(sync)
code=$?
t "exits 0" '[ "$code" = 0 ]'
t "pstack skills are exact copies" 'diff -r "$P/skills/poteto-mode" "$T/.agents/skills/poteto-mode" >/dev/null && diff -r -x SKILL.md "$P/skills/tdd" "$T/.agents/skills/tdd-bugfix" >/dev/null'
t "pstack files outside skills land under .agents" 'diff -r -x skills -x claude-code.md "$P" "$T/.agents" >/dev/null'
t "cursor-team-kit skills land in .agents/skills" 'diff -r "$C/skills/deslop" "$T/.agents/skills/deslop" >/dev/null'
t "cursor-team-kit rest lands in vendor" 'diff -r -x skills "$C" "$T/vendor/cursor-team-kit" >/dev/null'
t "single skill entry is copied" 'diff -r "$U/dyl-stack/skills/principle-the-algorithm" "$T/.agents/skills/principle-the-algorithm" >/dev/null'
t "other dyl-stack skills are not pulled" '[ ! -e "$T/.agents/skills/dyl-mode" ]'
t "skill gone upstream is removed" '[ ! -e "$T/.agents/skills/gone" ]'
t "local template skills are untouched" 'grep -q "orca adapter" "$T/.agents/skills/orca-adapter/ORCA-ADAPTER.md" && grep -q elon "$T/.agents/skills/elon/SKILL.md"'
t "renamed skill lands under the local name only" '[ -f "$T/.agents/skills/tdd-bugfix/SKILL.md" ] && [ ! -e "$T/.agents/skills/tdd" ]'
t "rename rewrites the name: line" 'grep -qx "name: tdd-bugfix" "$T/.agents/skills/tdd-bugfix/SKILL.md"'
t "rename rewrites references, not lookalikes" 'grep -qxF "run /tdd-bugfix, see **tdd-bugfix** and \`tdd-bugfix\` and [t](../tdd-bugfix/SKILL.md), not /tdd-bugfix or /tddx" "$T/.agents/docs/harness/claude-code.md"'
t "Tier 1 tdd survives a pstack tdd" 'grep -q "tier1 tdd" "$D/.agents/skills/tdd/SKILL.md" && grep -q grilling "$D/.agents/skills/grilling/SKILL.md"'
t "Matt Pocock list keeps tdd" 'grep -qx "skills=grilling tdd wizard" "$D/.agents/skills/.mattpocock-upstream"'
t "a second sync changes nothing" 'snap() { (cd "$D" && find . -path ./.git -prune -o -type f -exec cat {} + | cksum); }; a=$(snap); sync >/dev/null; [ "$a" = "$(snap)" ]'
t "records the new sha" 'grep -q "^sha=$(git -C "$U" rev-parse HEAD)$" "$D/script/.pstack-template-upstream"'
t "auto-syncs pinned upstream sha into pstack-attribution.md" 'sha=$(git -C "$U" rev-parse HEAD); grep -q "cursor/plugins/tree/$sha" "$T/docs/agents/pstack-attribution.md" && grep -q "pinned at \`$sha\`" "$T/docs/agents/pstack-attribution.md" && ! grep -q "6b030021" "$T/docs/agents/pstack-attribution.md"'
t "installs pstack docs/ and agents/ into target home so relative links resolve" '[ -f "$HOME/.agents/docs/harness/claude-code.md" ] && grep -qx "comment sicko" "$HOME/.agents/agents/comment-sicko.md"'
t "protects unrelated local files in target home from accidental --delete" 'grep -qx "keep local doc" "$HOME/.agents/docs/local-note.md" && grep -qx "keep local agent" "$HOME/.agents/agents/local-agent.md" && grep -qx "keep home root" "$HOME/.agents/local-root.txt"'
# Verify --target-home flag and template-level local file protection without disturbing earlier diff check.
alt_home="$tmp/alt-home"
mkdir -p "$alt_home/.agents/docs"
printf 'alt local\n' >"$alt_home/.agents/docs/alt-local.md"
printf 'keep template local\n' >"$T/.agents/local-template.txt"
sync --target-home "$alt_home" >/dev/null
t "--target-home installs docs/ and agents/ and preserves unrelated local files" '[ -f "$alt_home/.agents/docs/harness/claude-code.md" ] && [ -f "$alt_home/.agents/agents/comment-sicko.md" ] && grep -qx "alt local" "$alt_home/.agents/docs/alt-local.md" && grep -qx "keep template local" "$T/.agents/local-template.txt"'
rm -f "$T/.agents/local-template.txt"
# Dry-run does not modify a fresh target home.
dry_home="$tmp/dry-home"
sync --dry-run --target-home "$dry_home" >/dev/null
t "--dry-run does not write into target home" '[ ! -e "$dry_home/.agents/docs" ] && [ ! -e "$dry_home/.agents/agents" ]'
t "records the vendored skill names" 'grep -qx "skills=deslop poteto-mode principle-the-algorithm tdd-bugfix" "$D/script/.pstack-template-upstream"'
t "keeps the hand edited entries" '[ "$(grep -c "^tree=" "$D/script/.pstack-template-upstream")" = 2 ]'

git -C "$D" add -A
git -C "$D" -c user.name=t -c user.email=t@t commit -qm synced
out=$(sync)
t "second run on the same sha changes nothing" '[ -z "$(git -C "$D" status --porcelain)" ]'

mkdir -p "$U/cursor-team-kit/skills/elon"
printf 'upstream elon\n' >"$U/cursor-team-kit/skills/elon/SKILL.md"
git -C "$U" add -A
git -C "$U" -c user.name=t -c user.email=t@t commit -qm elon
out=$(sync)
code=$?
t "refuses to replace a local template skill" '[ "$code" != 0 ] && grep -q elon "$T/.agents/skills/elon/SKILL.md" && echo "$out" | grep -q "local template skill"'

# skip= keeps an upstream skill out: elon no longer clashes, and a skill vendored earlier is pruned.
state="$D/script/.pstack-template-upstream"
printf 'skip=elon\nskip=deslop\nskip=nope\n' >>"$state"
out=$(sync)
code=$?
t "skip=: exits 0 and leaves a local skill of that name alone" '[ "$code" = 0 ] && grep -qx elon "$T/.agents/skills/elon/SKILL.md"'
t "skip=: a skill vendored earlier is removed" '[ ! -e "$T/.agents/skills/deslop" ]'
t "skip=: other skills stay" '[ -f "$T/.agents/skills/tdd-bugfix/SKILL.md" ] && [ -f "$T/.agents/skills/poteto-mode/SKILL.md" ]'
t "skip=: skipped names are not recorded, skip lines are kept" 'grep -qx "skills=poteto-mode principle-the-algorithm tdd-bugfix" "$state" && [ "$(grep -c "^skip=" "$state")" = 3 ]'
t "skip=: a name upstream does not ship is reported" 'echo "$out" | grep -q "skip=nope matches no upstream skill" && ! echo "$out" | grep -q "skip=elon matches"'
git -C "$D" add -A
git -C "$D" -c user.name=t -c user.email=t@t commit -qm skipped
out=$(sync)
t "skip=: a second run changes nothing" '[ -z "$(git -C "$D" status --porcelain)" ]'

# An upstream skills/ folder with files only: no skill, no literal * directory, nothing written, exit 1.
U2="$tmp/up2"
D2="$tmp/dotfiles2"
T2="$D2/templates/agent-team"
mkdir -p "$U2/pstack/skills" "$D2/script" "$T2/.agents/skills/keep"
printf 'readme\n' >"$U2/pstack/skills/README.md"
printf 'file\n' >"$U2/pstack/file.txt"
git -C "$U2" init -q
git -C "$U2" add -A
git -C "$U2" -c user.name=t -c user.email=t@t commit -qm init
cp "$here/sync-pstack-template-skills.sh" "$D2/script/"
printf 'kept\n' >"$T2/.agents/skills/keep/SKILL.md"
printf 'sha=old\ntree=pstack pstack\nskills=keep\n' >"$D2/script/.pstack-template-upstream"
git -C "$D2" init -q
out=$(DOTFILES="$D2" PLUGINS_REPO="$U2" "$D2/script/sync-pstack-template-skills.sh" 2>&1)
code=$?
t "skills folder with no subfolder: exit 1 with a clear message" '[ "$code" = 1 ] && echo "$out" | grep -q "no upstream skill found"'
t "skills folder with no subfolder: no * directory" '[ ! -e "$T2/.agents/skills/*" ]'
t "skills folder with no subfolder: tree not copied" '[ ! -e "$T2/pstack" ]'
t "skills folder with no subfolder: listed skill not pruned" 'grep -q kept "$T2/.agents/skills/keep/SKILL.md"'
t "skills folder with no subfolder: state untouched" 'grep -qx "sha=old" "$D2/script/.pstack-template-upstream" && grep -qx "skills=keep" "$D2/script/.pstack-template-upstream"'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
