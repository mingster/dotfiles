#!/usr/bin/env bash
# sync-pstack-template-skills.sh: copy whole upstream trees from cursor/plugins into the team template.
#
# Usage: ~/dotfiles/script/sync-pstack-template-skills.sh [--dry-run]
#
# Reads script/.pstack-template-upstream. One cursor/plugins clone feeds every entry, so sha= is the
# upstream sha of all of them. Hand edited keys:
#   tree=<upstream dir> <template dir>   every file of the dir: skills/* into .agents/skills/<name>,
#                                        the rest into templates/agent-team/<template dir>
#   skill=<upstream skill dir>           one skill into .agents/skills/<basename>
#   rename=<upstream name> <local name>  a vendored skill lands under another name (its name: line and every
#                                        /name, **name**, `name` and name/SKILL.md in the copied Markdown follow)
#   skip=<name>                          a skill (by local name) that is never vendored, and removed if it was
# Written by the script: sha= and skills= (the vendored skill names, used to prune skills gone upstream).
# Copies are exact (rsync --delete), so local files never live in a vendored directory. An upstream
# skill that shares a name with a Tier 1 skill in .agents/skills replaces it: the Tier 1 copy is deleted
# and dropped from .agents/skills/.mattpocock-upstream. An upstream skill named like a local template
# skill (elon, team-audit, ...) stops the sync. Scripts are copied as files only.
#
# Env: DOTFILES, PLUGINS_REPO (default https://github.com/cursor/plugins).
set -euo pipefail

DOTFILES="${DOTFILES:-$HOME/dotfiles}"
DOTFILES=$(cd "$DOTFILES" && pwd -P)
PLUGINS_REPO="${PLUGINS_REPO:-https://github.com/cursor/plugins}"
STATE="$DOTFILES/script/.pstack-template-upstream"
TEMPLATE="$DOTFILES/templates/agent-team"
TEMPLATE_SKILLS="$TEMPLATE/.agents/skills"
TIER1_SKILLS="$DOTFILES/.agents/skills"
MP_STATE="$TIER1_SKILLS/.mattpocock-upstream"
DRY=0

case "${1:-}" in
  --dry-run) DRY=1 ;;
  -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
  "") ;;
  *) echo "sync-pstack-template-skills: unknown flag $1" >&2; exit 2 ;;
esac

die() { echo "sync-pstack-template-skills: $*" >&2; exit "${2:-1}"; }

[ -f "$STATE" ] || die "missing $STATE" 2
trees=$(sed -n 's/^tree=//p' "$STATE")
skill_dirs=$(sed -n 's/^skill=//p' "$STATE")
renames=$(sed -n 's/^rename=//p' "$STATE")
skips=$(sed -n 's/^skip=//p' "$STATE")
old_names=$(sed -n 's/^skills=//p' "$STATE")
[ -n "$trees$skill_dirs" ] || die "state has no tree= or skill= entry" 2

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git clone -q --depth 1 "$PLUGINS_REPO" "$tmp/up" || exit 1
new=$(git -C "$tmp/up" rev-parse HEAD)

# Renames edit the throwaway clone, so the copy, the dry run and the clash checks all see the local name.
while read -r old_name new_name; do
  [ -n "$old_name" ] || continue
  [ -n "$new_name" ] || die "rename=$old_name has no local name" 2
  while IFS= read -r d; do
    [ ! -e "$(dirname "$d")/$new_name" ] || die "rename=$old_name: $new_name already exists upstream"
    mv "$d" "$(dirname "$d")/$new_name"
    sed -i.bak "s/^name: $old_name\$/name: $new_name/" "$(dirname "$d")/$new_name/SKILL.md"
    rm -f "$(dirname "$d")/$new_name/SKILL.md.bak"
  done < <(find "$tmp/up" -not -path '*/.git/*' -path '*/skills/*' -type d -name "$old_name")
  find "$tmp/up" -name '*.md' -not -path '*/.git/*' -print0 | xargs -0 sed -i.bak -E \
    -e "s#/$old_name/SKILL\\.md#/$new_name/SKILL.md#g" \
    -e "s#/$old_name([^A-Za-z0-9_/-]|\$)#/$new_name\\1#g" \
    -e "s#\\*\\*$old_name\\*\\*#**$new_name**#g" \
    -e "s#\`$old_name\`#\`$new_name\`#g"
  find "$tmp/up" -name '*.md.bak' -not -path '*/.git/*' -delete
done <<<"$renames"

# Collect <name> <source dir> pairs and <source> <dest> tree pairs before touching anything.
: >"$tmp/skills"
: >"$tmp/rest"
while read -r up dest; do
  [ -n "$up" ] || continue
  [ -n "$dest" ] || die "tree=$up has no template dir" 2
  [ -d "$tmp/up/$up" ] || die "upstream missing $up"
  printf '%s %s\n' "$up" "$dest" >>"$tmp/rest"
  if [ -d "$tmp/up/$up/skills" ]; then
    for d in "$tmp/up/$up/skills"/*/; do
      [ -d "$d" ] || continue
      printf '%s %s\n' "$(basename "$d")" "${d%/}" >>"$tmp/skills"
    done
  fi
done <<<"$trees"
for up in $skill_dirs; do
  [ -d "$tmp/up/$up" ] || die "upstream missing $up"
  printf '%s %s\n' "$(basename "$up")" "$tmp/up/$up" >>"$tmp/skills"
done

for n in $skips; do
  awk -v n="$n" '$1 == n { f = 1 } END { exit !f }' "$tmp/skills" || echo "sync-pstack-template-skills: skip=$n matches no upstream skill"
  awk -v n="$n" '$1 != n' "$tmp/skills" >"$tmp/kept"
  mv "$tmp/kept" "$tmp/skills"
done

dup=$(cut -d' ' -f1 "$tmp/skills" | sort | uniq -d | head -1)
[ -z "$dup" ] || die "two upstream entries ship skill $dup"
new_names=$(cut -d' ' -f1 "$tmp/skills" | sort | tr '\n' ' ' | sed 's/ $//')
# A tree that listed skills last time and yields none now is a broken upstream, not a prune: stop before any write.
[ -n "$new_names" ] || [ -z "$old_names" ] || die "no upstream skill found, but skills= lists: $old_names; nothing changed"

for n in $new_names; do
  case " $old_names " in *" $n "*) continue ;; esac
  [ ! -e "$TEMPLATE_SKILLS/$n" ] || die "upstream skill $n would replace a local template skill"
done

if [ "$DRY" -eq 1 ]; then
  while read -r n from; do diff -rq "$from" "$TEMPLATE_SKILLS/$n" 2>/dev/null || true; done <"$tmp/skills"
  while read -r up dest; do
    diff -rq -x skills "$tmp/up/$up" "$TEMPLATE/$dest" 2>/dev/null || true
  done <"$tmp/rest"
  echo "sync-pstack-template-skills: dry run against upstream $new"
  exit 0
fi

while read -r up dest; do
  mkdir -p "$TEMPLATE/$dest"
  rsync -a --delete --exclude /skills/ "$tmp/up/$up/" "$TEMPLATE/$dest/"
done <"$tmp/rest"

while read -r n from; do
  mkdir -p "$TEMPLATE_SKILLS/$n"
  rsync -a --delete "$from/" "$TEMPLATE_SKILLS/$n/"
  if [ -e "$TIER1_SKILLS/$n" ]; then
    rm -rf "${TIER1_SKILLS:?}/$n"
    if [ -f "$MP_STATE" ]; then
      sed -i.bak -E "/^skills=/{s/(=| )$n( |\$)/\1\2/;s/  +/ /g;s/ \$//;s/= /=/;}" "$MP_STATE"
      rm -f "$MP_STATE.bak"
    fi
    echo "sync-pstack-template-skills: upstream $n replaces Tier 1 .agents/skills/$n"
  fi
done <"$tmp/skills"

for n in $old_names; do
  case " $new_names " in *" $n "*) continue ;; esac
  rm -rf "${TEMPLATE_SKILLS:?}/$n"
  echo "sync-pstack-template-skills: removed $n (gone upstream or skipped)"
done

sed -i.bak -e "s/^sha=.*/sha=$new/" -e "s/^skills=.*/skills=$new_names/" "$STATE"
rm -f "$STATE.bak"
grep -q '^skills=' "$STATE" || printf 'skills=%s\n' "$new_names" >>"$STATE"
echo "sync-pstack-template-skills: upstream $new"
git -C "$DOTFILES" diff --stat -- templates/agent-team .agents/skills script/.pstack-template-upstream
