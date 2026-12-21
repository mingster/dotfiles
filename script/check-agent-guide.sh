#!/usr/bin/env bash
# Checks the agent team guide: broken file references and file size (#2522).
# Usage: check-agent-guide.sh [-h | --help] [--project <repo>]
# Guide files are templates/agent-team/docs/agents/*.md and templates/agent-team/.claude/**/*.md.
# A reference is a .md, .sh or .py name in backticks or a Markdown link. A path (with a /) must exist
# from the file's folder, the template root or the repo root (~/dotfiles/ is the repo root). A bare
# name must exist in one of the known folders below. Placeholders (<...>, *, NNNN, YYYY, active_run.md,
# intent.md, spec.md, tickets.md), URLs, git refs (rev:path), other ~/ paths and the files in `external`
# below (they exist only in an adopted project or on a host) are skipped.
# Files over 25000 bytes are listed; files over GUIDE_MAX_BYTES (default 40000) fail.
# --project <repo> also checks that .claude/skills/ has every skill in .agents/skills/, and reports how
# many commits .claude/agent-team-pin is behind the dotfiles HEAD.
# GUIDE_ROOT overrides the dotfiles root (tests). Exit 1 on a problem, 2 on bad usage.
set -euo pipefail

usage() { echo "check-agent-guide: $*" >&2; exit 2; }

project=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) sed -n '/^# Usage:/,/^[^#]/{/^#/s/^# \{0,1\}//p;}' "${BASH_SOURCE[0]}"; exit 0 ;;
    --project) [ -n "${2:-}" ] || usage "--project needs a repo folder"; project=$2; shift 2 ;;
    *) usage "unknown argument $1" ;;
  esac
done
[ -z "$project" ] || [ -d "$project" ] || usage "no such folder: $project"

root=${GUIDE_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}
template="$root/templates/agent-team"
max=${GUIDE_MAX_BYTES:-40000}
status=0

# Where a bare file name may live.
bare_dirs=(
  "$root" "$root/script" "$root/script/lib" "$root/script/agent-hooks"
  "$template" "$template/bin" "$template/docs/agents" "$template/.claude" "$template/.claude/agents"
  "$template/.claude/bin" "$template/.claude/hooks" "$root/.agents/claude/hooks"
  "$root/.agents/skills/orca-team" "$root/docs/agents"
)

# Named by the guide but not shipped here: project scripts and documents, bot souls, host state, agent-state repo.
external=" bin/owner-approve.sh bin/apply-production-sql.sh bin/set-production-secret.sh docs/SDLC.md elon-wait.sh fleet-load.sh sync.sh CONTEXT.md SOUL.md docs/agents/owner-taste.md docs/agents/ui-walk-facts.md .claude/bots/sales-bot.md .claude/bots/support-bot.md deploy-stage.sh playground-sign-in.sh "
# Literal text as the guide writes it, never expanded by the shell.
# shellcheck disable=SC2088
home='~/' dotfiles='~/dotfiles/'

# refs <file>: each referenced name, one per line. Spaced <...> placeholders are dropped first.
refs() {
  {
    awk -F'`' '{ for (i = 2; i <= NF; i += 2) { gsub(/<[^<> ]*>/, "NNNN", $i); gsub(/<[^<>]*>/, "", $i); n = split($i, w, /[ \t]+/); for (j = 1; j <= n; j++) print w[j] } }' "$1"
    { grep -oE '\]\([^) ]+\)' "$1" || true; } | sed 's/^](//; s/)$//'
  } | sed 's/#.*//; s/^["'\''(]*//; s/["'\''),.:;]*$//' | { grep -E '\.(md|sh|py)$' || true; } | sort -u
}

resolves() { # <ref> <dir of the referencing file>
  local ref=$1 dir
  case "$ref" in
    "$dotfiles"*) [ -e "$root/${ref#"$dotfiles"}" ]; return ;;
    */*) [ -e "$2/$ref" ] || [ -e "$template/$ref" ] || [ -e "$root/$ref" ]; return ;;
  esac
  [ -e "$2/$ref" ] && return 0
  for dir in "${bare_dirs[@]}"; do [ -e "$dir/$ref" ] && return 0; done
  return 1
}

skipped() {
  [[ "$external" != *" $1 "* ]] || return 0
  case "$1" in
    .md|.sh|.py|*'<'*|*'>'*|*'*'*|*NNNN*|*YYYY*|*:*|*'$'*) return 0 ;;
    "$dotfiles"*) return 1 ;;
    "$home"*) return 0 ;;
  esac
  case "${1##*/}" in active_run.md|intent.md|spec.md|tickets.md) return 0 ;; esac
  return 1
}

files=()
while IFS= read -r f; do files+=("$f"); done < <(
  { find "$template/docs/agents" -maxdepth 1 -name '*.md'; find "$template/.claude" -name '*.md'; } | sort
)
[ "${#files[@]}" -gt 0 ] || usage "no guide files under $template"

for f in "${files[@]}"; do
  name=${f#"$template"/}
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    skipped "$ref" && continue
    resolves "$ref" "$(dirname "$f")" || { echo "MISSING $name: $ref"; status=1; }
  done < <(refs "$f")
  bytes=$(($(wc -c <"$f")))
  lines=$(($(wc -l <"$f")))
  if [ "$bytes" -gt "$max" ]; then
    echo "TOO BIG $name: $bytes bytes, $lines lines (limit $max)"; status=1
  elif [ "$bytes" -gt 25000 ]; then
    echo "LARGE $name: $bytes bytes, $lines lines"
  fi
done

if [ -n "$project" ]; then
  for d in "$project/.agents/skills"/*/; do
    [ -d "$d" ] || continue
    skill=$(basename "$d")
    [ -e "$project/.claude/skills/$skill" ] || { echo "NO ALIAS .claude/skills/$skill"; status=1; }
  done
  if [ ! -f "$project/.claude/agent-team-pin" ]; then
    echo "PIN no .claude/agent-team-pin"
  else
    pin=$(head -n 1 "$project/.claude/agent-team-pin" | tr -d '\r')
    if [[ "$pin" =~ ^[0-9a-f]{40}$ ]] && git -C "$root" cat-file -e "$pin^{commit}" 2>/dev/null; then
      echo "PIN $(git -C "$root" rev-list --count "$pin..HEAD") commit(s) behind dotfiles HEAD"
    else
      echo "PIN ${pin:-empty} is not a commit in $root"; status=1
    fi
  fi
fi

[ "$status" -ne 0 ] || echo "ok   agent guide: ${#files[@]} files checked"
exit "$status"
