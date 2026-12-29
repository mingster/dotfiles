#!/usr/bin/env bash
# Tests for sync-mattpocock-skills.sh against a fake upstream git repo.
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
U="$tmp/up" D="$tmp/dotfiles"
mkdir -p "$U/skills/engineering/wizard" "$U/skills/engineering/domain-modeling" "$D/script" "$D/.agents/skills/wizard" "$D/.agents/skills/mine"
printf 'new wizard\n' > "$U/skills/engineering/wizard/SKILL.md"
printf 'see GLOSSARY.md\n' > "$U/skills/engineering/domain-modeling/SKILL.md"
printf 'format\n' > "$U/skills/engineering/domain-modeling/GLOSSARY-FORMAT.md"
git -C "$U" init -q && git -C "$U" add -A && git -C "$U" -c user.name=t -c user.email=t@t commit -qm init
cp "$here/sync-mattpocock-skills.sh" "$D/script/"
printf 'old wizard\n' > "$D/.agents/skills/wizard/SKILL.md"; printf 'mine\n' > "$D/.agents/skills/mine/SKILL.md"
printf 'sha=old\nskills=wizard domain-modeling gone\n' > "$D/.agents/skills/.mattpocock-upstream"
git -C "$D" init -q

pass=0; fail=0
t() { if eval "$2"; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; fi; }
out=$(DOTFILES="$D" MP_REPO="$U" "$D/script/sync-mattpocock-skills.sh" 2>&1); code=$?
t "exits 0" '[ "$code" = 0 ]'
t "copies upstream content" 'grep -q "new wizard" "$D/.agents/skills/wizard/SKILL.md"'
t "keeps CONTEXT naming" 'grep -q "CONTEXT.md" "$D/.agents/skills/domain-modeling/SKILL.md" && [ -f "$D/.agents/skills/domain-modeling/CONTEXT-FORMAT.md" ]'
t "never touches a local only skill" 'grep -q mine "$D/.agents/skills/mine/SKILL.md"'
t "records the new sha" 'grep -q "^sha=$(git -C "$U" rev-parse HEAD)" "$D/.agents/skills/.mattpocock-upstream"'
t "warns on a skill gone upstream" 'echo "$out" | grep -q "WARN gone"'

# Empty stage: every listed skill gone upstream, run from inside the skills dir.
printf 'sha=old\nskills=gone1 gone2\n' > "$D/.agents/skills/.mattpocock-upstream"
mkdir -p "$D/.agents/skills/aaa-local"; printf 'keep\n' > "$D/.agents/skills/aaa-local/SKILL.md"
before=$(cd "$D/.agents/skills" && find . -type f | sort | md5sum 2>/dev/null || true)
out2=$(cd "$D/.agents/skills" && DOTFILES="$D" MP_REPO="$U" "$D/script/sync-mattpocock-skills.sh" 2>&1); code2=$?
after=$(cd "$D/.agents/skills" && find . -type f | sort | md5sum 2>/dev/null || true)
t "empty stage exits 1" '[ "$code2" = 1 ]'
t "empty stage says so" 'echo "$out2" | grep -qi "stage is empty"'
t "empty stage deletes no local skill" '[ "$before" = "$after" ] && [ -f "$D/.agents/skills/aaa-local/SKILL.md" ] && [ -f "$D/.agents/skills/wizard/SKILL.md" ]'
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
