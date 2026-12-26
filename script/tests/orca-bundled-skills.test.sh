#!/usr/bin/env bash
# Orca owns its bundled skills: setup installs them through orca, the collision check rejects copies.
ROOT="$(cd "$(dirname "$0")/../.." && pwd -P)"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fails=0
check() { if "${@:2}"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
has() { grep -q -- "$1" "$2"; }
lacks() { ! grep -q -- "$1" "$2"; }

# Fake orca: `skills list` prints bundled names, `skills install` logs its arguments.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/orca" <<'EOS'
#!/usr/bin/env bash
case "$1 $2" in
  "skills list") printf 'orca-cli: Operate worktrees.\nbundled-one: Something.\n' ;;
  "skills install")
    echo "$*" >> "$ORCA_LOG"
    [ -z "${ORCA_WRITES:-}" ] || { mkdir -p "$HOME/.agents/skills/orca-cli"; echo x > "$HOME/.agents/skills/orca-cli/SKILL.md"; } ;;
esac
EOS
chmod +x "$tmp/bin/orca"
# PATH without any real orca, with only the tools the scripts need.
base_path="/usr/bin:/bin"
export ORCA_LOG="$tmp/orca.log"
# No app bundle fallback unless a case sets one: never look in the real /Applications.
export ORCA_FALLBACK_BINS=

# Fixture dotfiles tree: one tracked skill, one untracked skill named like an Orca bundled one.
D="$tmp/dotfiles"
mkdir -p "$D/.agents/skills/tdd" "$D/.agents/skills/bundled-one"
echo tdd > "$D/.agents/skills/tdd/SKILL.md"
echo shadow > "$D/.agents/skills/bundled-one/SKILL.md"
git -C "$D" init -q
git -C "$D" add -f .agents/skills/tdd/SKILL.md .agents/skills/bundled-one/SKILL.md

# 1. setup with orca: install --all runs, bundled names never linked.
# shellcheck source=lib/asdf-pin.sh
. "$ROOT/script/tests/lib/asdf-pin.sh"
export HOME="$tmp/home1"; mkdir -p "$HOME"
PATH="$tmp/bin:$base_path" DOTFILES="$D" bash "$ROOT/script/setup-agent-skills.sh" > "$tmp/setup1.out" 2>&1
check "setup runs orca skills install --all" has 'skills install --all' "$ORCA_LOG"
check "setup links dotfiles skill" test -L "$HOME/.claude/skills/tdd"
check "setup never links a bundled name" test ! -e "$HOME/.claude/skills/bundled-one"

# 2. setup without orca: one line, still links, exit 0.
export HOME="$tmp/home2"; mkdir -p "$HOME"
PATH="$base_path" DOTFILES="$D" bash "$ROOT/script/setup-agent-skills.sh" > "$tmp/setup2.out" 2>&1
check "setup without orca exits 0 and links" test -L "$HOME/.claude/skills/tdd"
check "setup without orca prints one line" test "$(grep -c 'orca not found' "$tmp/setup2.out")" -eq 1

# 3. collision check: dotfiles set holding a bundled name fails.
out="$tmp/coll1.out"
PATH="$tmp/bin:$base_path" DOTFILES="$D" bash "$ROOT/script/check-skill-collisions.sh" "$tmp/noroot" > "$out" 2>&1; rc=$?
check "collision check fails on bundled name in dotfiles" test "$rc" -eq 1
check "collision output names the skill" has 'bundled-one' "$out"

# 4. project skill set holding a bundled name fails.
rm -rf "$D/.agents/skills/bundled-one"
P="$tmp/proj"; mkdir -p "$P/.claude/skills/orca-cli"; echo x > "$P/.claude/skills/orca-cli/SKILL.md"
out="$tmp/coll2.out"
PATH="$tmp/bin:$base_path" DOTFILES="$D" bash "$ROOT/script/check-skill-collisions.sh" "$P" > "$out" 2>&1; rc=$?
check "collision check fails on bundled name in project" test "$rc" -eq 1
check "project failure mentions orca bundles it" has 'bundled by orca' "$out"

# 5. clean sets pass.
rm -rf "$P/.claude/skills/orca-cli"; mkdir -p "$P/.claude/skills/mine"; echo x > "$P/.claude/skills/mine/SKILL.md"
out="$tmp/coll3.out"
PATH="$tmp/bin:$base_path" DOTFILES="$D" bash "$ROOT/script/check-skill-collisions.sh" "$P" > "$out" 2>&1; rc=$?
check "clean sets pass" test "$rc" -eq 0

# 6. orca missing: WARN, rule skipped, exit 0.
out="$tmp/coll4.out"
PATH="$base_path" DOTFILES="$D" bash "$ROOT/script/check-skill-collisions.sh" "$P" > "$out" 2>&1; rc=$?
check "missing orca warns and passes" test "$rc" -eq 0
check "missing orca prints WARN" has 'WARN.*orca' "$out"

# 7. orca only at $HOME/.orca/cli/bin/orca (not on PATH): both scripts use it.
export HOME="$tmp/home3"; mkdir -p "$HOME/.orca/cli/bin"
cp "$tmp/bin/orca" "$HOME/.orca/cli/bin/orca"
: > "$ORCA_LOG"
PATH="$base_path" DOTFILES="$D" bash "$ROOT/script/setup-agent-skills.sh" > "$tmp/setup3.out" 2>&1
check "setup uses orca from home cli dir" has 'skills install --all' "$ORCA_LOG"
check "setup with home cli orca prints no missing line" lacks 'orca not found' "$tmp/setup3.out"
mkdir -p "$P/.claude/skills/orca-cli"; echo x > "$P/.claude/skills/orca-cli/SKILL.md"
out="$tmp/coll5.out"
PATH="$base_path" DOTFILES="$D" bash "$ROOT/script/check-skill-collisions.sh" "$P" > "$out" 2>&1; rc=$?
check "collision check uses orca from home cli dir" test "$rc" -eq 1
check "home cli orca collision names bundling" has 'bundled by orca' "$out"

# 8. old layout (tree links): orca installs after migration, so the repo gets no untracked Orca folder.
export HOME="$tmp/home4"; mkdir -p "$HOME"
touch "$D/install.sh"
ln -s "$D/.agents" "$HOME/.agents"
mkdir -p "$HOME/.claude"; ln -s "$D/.agents/skills" "$HOME/.claude/skills"
ORCA_WRITES=1 PATH="$tmp/bin:$base_path" DOTFILES="$D" bash "$ROOT/script/setup-agent-skills.sh" > "$tmp/setup4.out" 2>&1
check "tree link host: repo has no untracked orca folder" test ! -e "$D/.agents/skills/orca-cli"
check "tree link host: orca skill lands in the real home folder" test -f "$HOME/.agents/skills/orca-cli/SKILL.md"
check "tree link host: home is migrated to real directories" test ! -L "$HOME/.agents"

# 9. #836: dangling links into a dotfiles checkout are relinked (moved) or removed (retired); foreign ones stay.
export HOME="$tmp/home5"; mkdir -p "$HOME/.agents/skills" "$HOME/.claude/skills"
for dst in "$HOME/.agents/skills" "$HOME/.claude/skills"; do
  ln -s "$D/templates/agent-team/.agents/skills/tdd" "$dst/tdd"
  ln -s "$D/.agents/skills/retired" "$dst/retired"
  ln -s "$tmp/elsewhere/gone" "$dst/gone"
done
PATH="$tmp/bin:$base_path" DOTFILES="$D" bash "$ROOT/script/setup-agent-skills.sh" > "$tmp/setup5.out" 2>&1
real_d=$(cd "$D" && pwd -P)
for dst in "$HOME/.agents/skills" "$HOME/.claude/skills"; do
  check "moved skill relinked in $dst" test "$(readlink "$dst/tdd")" = "$real_d/.agents/skills/tdd"
  check "retired skill link removed in $dst" test ! -L "$dst/retired"
  check "foreign dangling link kept in $dst" test -L "$dst/gone"
done

# 10. #3030: orca only in a macOS app bundle: missing, non-executable and directory entries are passed over.
app="$tmp/Orca Dev.app/Contents/Resources/bin"; mkdir -p "$app" "$tmp/dir-orca"
cp "$tmp/bin/orca" "$app/orca"
cp "$tmp/bin/orca" "$tmp/noexec-orca"; chmod -x "$tmp/noexec-orca"
unusable="$tmp/missing-orca:$tmp/noexec-orca:$tmp/dir-orca"
export HOME="$tmp/home6"; mkdir -p "$HOME"
: > "$ORCA_LOG"
ORCA_FALLBACK_BINS="$unusable:$app/orca" PATH="$base_path" DOTFILES="$D" \
  bash "$ROOT/script/setup-agent-skills.sh" > "$tmp/setup6.out" 2>&1; rc=$?
check "setup with fallback orca exits 0" test "$rc" -eq 0
check "setup uses orca from a fallback path" has 'skills install --all' "$ORCA_LOG"
check "setup with fallback orca prints no missing line" lacks 'orca not found' "$tmp/setup6.out"

# 11. only unusable fallback paths: the usual skip line, no error, links still made.
export HOME="$tmp/home7"; mkdir -p "$HOME"
: > "$ORCA_LOG"
ORCA_FALLBACK_BINS="$unusable" PATH="$base_path" DOTFILES="$D" \
  bash "$ROOT/script/setup-agent-skills.sh" > "$tmp/setup7.out" 2>&1; rc=$?
check "setup with unusable fallbacks exits 0" test "$rc" -eq 0
check "setup with unusable fallbacks prints one skip line" test "$(grep -c 'orca not found, skipping bundled Orca skills' "$tmp/setup7.out")" -eq 1
check "setup with unusable fallbacks runs no orca" test ! -s "$ORCA_LOG"
check "setup with unusable fallbacks prints no shell error" lacks 'setup-agent-skills.sh: line' "$tmp/setup7.out"
check "setup with unusable fallbacks still links" test -L "$HOME/.claude/skills/tdd"

# 12. precedence: PATH, then the home cli dir, then the fallbacks in order.
named_orca() { mkdir -p "$(dirname "$1")"; printf '#!/bin/sh\necho "%s $*" >> "$ORCA_LOG"\n' "$2" > "$1"; chmod +x "$1"; }
named_orca "$tmp/named/path/orca" from-path
named_orca "$tmp/named/fb1/orca" from-fallback-1
named_orca "$tmp/named/fb2/orca" from-fallback-2
export HOME="$tmp/home8"; named_orca "$HOME/.orca/cli/bin/orca" from-home
used() {
  : > "$ORCA_LOG"
  ORCA_FALLBACK_BINS="$tmp/named/fb1/orca:$tmp/named/fb2/orca" PATH="$1" DOTFILES="$D" \
    bash "$ROOT/script/setup-agent-skills.sh" > /dev/null 2>&1
  sed -n 's/ skills install --all$//p' "$ORCA_LOG"
}
check "PATH orca wins" test "$(used "$tmp/named/path:$base_path")" = from-path
check "home cli orca wins over fallbacks" test "$(used "$base_path")" = from-home
rm "$HOME/.orca/cli/bin/orca"
check "first fallback wins over the second" test "$(used "$base_path")" = from-fallback-1

# 13. ORCA_FALLBACK_BINS unset: app_path finds the app in either app folder; with no app the skip line stays.
default_run() { # <home> <app dirs> <output>
  : > "$ORCA_LOG"
  (unset ORCA_FALLBACK_BINS
    export HOME="$1" APP_PATH_DIRS="$2"; mkdir -p "$HOME"
    PATH="$base_path" DOTFILES="$D" bash "$ROOT/script/setup-agent-skills.sh" > "$3" 2>&1)
}
named_orca "$tmp/apps-old/Orca.app/Contents/Resources/bin/orca" from-old-folder
default_run "$tmp/home9" "$tmp/apps-new $tmp/apps-old" "$tmp/setup9.out"
check "default lookup finds the app in the second app folder" has 'from-old-folder skills install --all' "$ORCA_LOG"
default_run "$tmp/home10" "$tmp/apps-new" "$tmp/setup10.out"; rc=$?
check "default lookup with no app exits 0" test "$rc" -eq 0
check "default lookup with no app prints the skip line" has 'orca not found, skipping bundled Orca skills' "$tmp/setup10.out"

[ "$fails" -eq 0 ] && echo "PASS" || { echo "$fails failure(s)"; exit 1; }
