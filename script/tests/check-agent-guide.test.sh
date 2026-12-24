#!/usr/bin/env bash
# Tests script/check-agent-guide.sh on temp fixtures (#2522), under /bin/bash (3.2 on macOS).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
script="$here/../check-agent-guide.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0

# expect <name> <exit code> <output substring or ""> -- args...
expect() {
  local name=$1 want=$2 text=$3 out rc=0
  shift 4
  out=$(GUIDE_ROOT="$root" /bin/bash "$script" "$@" 2>&1) || rc=$?
  if [ "$rc" -eq "$want" ] && { [ -z "$text" ] || [[ "$out" == *"$text"* ]]; }; then
    echo "ok   $name"
  else
    echo "FAIL $name (exit $rc, want $want, text '$text')"; printf '%s\n' "$out"; fail=1
  fi
}

root="$tmp/dotfiles"
guide="$root/templates/agent-team"
mkdir -p "$guide/docs/agents" "$guide/.claude/agents" "$root/script"
touch "$root/script/ship.sh" "$root/README.md"
cat >"$guide/docs/agents/team.md" <<'DOC'
Run `bash ~/dotfiles/script/ship.sh <pr>` or `ship.sh`, see [role](../../.claude/agents/dev.md#x).
Skip `docs/intent/<dir>/spec.md`, `active_run.md`, `intent.md`, `tickets.md`, `adr/NNNN-x.md`,
`YYYY-MM-DD.md`, `test_*.py`, `~/.claude/state/asks.md` and [web](https://example.com/a.md).
Skip `.sh` files, `refs/remotes/origin/main:docs/x.md`, `<for example bin/x.sh <sha>>`,
`bin/owner-approve.sh`, `docs/SDLC.md` and `elon-wait.sh`.
Skip `CONTEXT.md`, `SOUL.md`, `docs/agents/owner-taste.md`, `docs/agents/ui-walk-facts.md`,
`.claude/bots/sales-bot.md`, `.claude/bots/support-bot.md` and `.claude/bots/support-<project>.md`.
DOC
echo 'See `docs/agents/team.md`.' >"$guide/.claude/agents/dev.md"

expect "clean fixture passes" 0 "" --

echo 'See `.claude/bots/gone.md`.' >"$guide/.claude/agents/dev.md"
expect "missing non-allowlisted bot file fails" 1 ".claude/bots/gone.md" --
echo 'See `docs/agents/gone.md`.' >"$guide/.claude/agents/dev.md"
expect "missing backticked path fails" 1 "docs/agents/gone.md" --
echo 'See [x](gone.md).' >"$guide/.claude/agents/dev.md"
expect "missing markdown link fails" 1 "gone.md" --
echo 'Run `bash script/gone.sh --now`.' >"$guide/.claude/agents/dev.md"
expect "missing script inside a command fails" 1 "script/gone.sh" --
echo 'See `lost/ship.sh`.' >"$guide/.claude/agents/dev.md"
expect "a path is not matched by file name alone" 1 "lost/ship.sh" --
printf 'See `~/dotfiles/script/gone.sh` and `a/gone.md`.\n' >"$guide/.claude/agents/dev.md"
expect "every missing path is listed, not only the first" 1 "script/gone.sh" --
expect "the check keeps going after a missing path" 1 "a/gone.md" --
echo 'Run `deploy-stage.sh` and `playground-sign-in.sh`.' >"$guide/.claude/agents/dev.md"
expect "bare project-owned scripts pass" 0 "" --
echo 'Run `deploy-gone.sh`.' >"$guide/.claude/agents/dev.md"
expect "a missing dotfiles script still fails" 1 "MISSING .claude/agents/dev.md: deploy-gone.sh" --
for ref in script/deploy-stage.sh script/playground-sign-in.sh; do
  echo "Run \`$ref\`." >"$guide/.claude/agents/dev.md"
  expect "dotfiles path $ref still fails" 1 "MISSING .claude/agents/dev.md: $ref" --
done
: >"$guide/.claude/agents/dev.md"

GUIDE_MAX_BYTES=10 expect "oversized guide fails" 1 "docs/agents/team.md" --
head -c 26000 /dev/zero | tr '\0' 'a' >"$guide/.claude/agents/dev.md"
expect "guide over 25 KB is reported but passes" 0 "26000 bytes" --
: >"$guide/.claude/agents/dev.md"

git -C "$root" init -q
git -C "$root" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m one
pin=$(git -C "$root" rev-parse HEAD)
git -C "$root" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m two

repo="$tmp/project"
mkdir -p "$repo/.agents/skills/alpha" "$repo/.agents/skills/beta" "$repo/.claude/skills"
ln -s ../../.agents/skills/alpha "$repo/.claude/skills/alpha"
echo "$pin" >"$repo/.claude/agent-team-pin"
expect "missing skill alias fails" 1 "beta" -- --project "$repo"
ln -s ../../.agents/skills/beta "$repo/.claude/skills/beta"
expect "pin drift is reported" 0 "1 commit(s) behind" -- --project "$repo"
echo nonsense >"$repo/.claude/agent-team-pin"
expect "invalid pin fails" 1 "not a commit" -- --project "$repo"
rm "$repo/.claude/agent-team-pin"
expect "no pin is reported" 0 "no .claude/agent-team-pin" -- --project "$repo"
expect "--project with no folder is a usage error" 2 "needs a repo folder" -- --project
expect "unknown project dir is a usage error" 2 "" -- --project "$tmp/nope"

# Mobile UI standards live in docs/standards, which is not a bare name folder: team.md needs the full path (#2889).
mkdir -p "$root/docs/standards"
echo 'See `ios-ui-standards.md` and `android-ui-standards.md` in `~/dotfiles/docs/standards/`.' >"$guide/docs/agents/team.md"
touch "$root/docs/standards/ios-ui-standards.md" "$root/docs/standards/android-ui-standards.md"
expect "bare iOS standards name in team.md fails" 1 "MISSING docs/agents/team.md: ios-ui-standards.md" --
expect "bare Android standards name in team.md fails" 1 "MISSING docs/agents/team.md: android-ui-standards.md" --
echo 'See `~/dotfiles/docs/standards/ios-ui-standards.md` and `~/dotfiles/docs/standards/android-ui-standards.md`.' >"$guide/docs/agents/team.md"
expect "full standards paths in team.md pass" 0 "ok   agent guide" --
rm "$root/docs/standards/ios-ui-standards.md"
expect "a deleted standards file fails" 1 "MISSING docs/agents/team.md: ~/dotfiles/docs/standards/ios-ui-standards.md" --

# The shipped guide itself has no broken reference (#2889).
root=$(cd "$here/../.." && pwd)
expect "the shipped guide passes" 0 "ok   agent guide" --

exit "$fail"
