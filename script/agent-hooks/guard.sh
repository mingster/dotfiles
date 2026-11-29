#!/usr/bin/env bash
# Written by worker-startup.sh --install-agent-hooks (#1940). Usage: guard.sh <commit-msg|pre-commit|pre-push> [args]
hook=$1; shift
dir=$(cd "$(dirname "$0")" && pwd)
prior=$(cat "$dir/prior" 2>/dev/null || true)
stdin_copy=""
[ "$hook" != pre-push ] || stdin_copy=$(cat)
refuse() { echo "agent-hook ($hook): refused: $*" >&2; exit 1; }
secret_path() { # <path>
  local p; p=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  case "$p" in *.example|*.sample|*.template) return 1 ;; esac
  case "$p" in
    secrets/*|*/secrets/*|.env|*/.env|.env.*|*/.env.*|*approval-secret*|id_rsa|*/id_rsa|id_ed25519|*/id_ed25519) return 0 ;;
  esac
  return 1
}
check_paths() { # <source>; one path per line on stdin
  local f
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    ! secret_path "$f" || refuse "$1 touches a secret path ($f). Agents never commit secrets."
  done
}
check_message() { # <source>; message on stdin
  if grep -v '^#' | grep -qiE '^[[:space:]]*owner-approved:'; then
    refuse "$1 has an Owner-approved: trailer. Only the coordinator adds one, after an owner yes."
  fi
}
case "$hook" in
  commit-msg)
    check_message "this commit message" <"$1"
    if [ -f "$HOME/dotfiles/script/check-commit-trailers.sh" ]; then
      out=$(bash "$HOME/dotfiles/script/check-commit-trailers.sh" --file "$1" 2>&1) || refuse "$out"
    fi
    ;;
  pre-commit)
    check_paths "this commit" <<<"$(git diff --cached --name-only --diff-filter=ACMR)"
    ;;
  pre-push)
    zero=0000000000000000000000000000000000000000
    while read -r _lref lsha _rref rsha; do
      [ -n "$lsha" ] && [ "$lsha" != "$zero" ] || continue
      if [ "$rsha" != "$zero" ] && git cat-file -e "$rsha^{commit}" 2>/dev/null; then
        commits=$(git rev-list "$rsha..$lsha" --not --remotes)
      else
        commits=$(git rev-list "$lsha" --not --remotes)
      fi
      for c in $commits; do
        check_message "commit ${c:0:12}" <<<"$(git show -s --format=%B "$c")"
        check_paths "commit ${c:0:12}" <<<"$(git diff-tree --no-commit-id --name-only -r --root -m --diff-filter=ACMR "$c")"
      done
    done <<<"$stdin_copy"
    ;;
esac
if [ -n "$prior" ] && [ -x "$prior/$hook" ]; then
  if [ "$hook" = pre-push ]; then printf '%s\n' "$stdin_copy" | "$prior/$hook" "$@" || exit $?
  else "$prior/$hook" "$@" || exit $?; fi
fi
exit 0
