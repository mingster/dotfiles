#!/usr/bin/env bash
# arch/install_github_desktop.sh runs its commands as written, with no Markdown fences (#2181).
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd -P)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL $1"; exit 1; }
mkdir -p "$tmp/bin"
log="$tmp/log"
for c in sudo yay; do
  printf '#!/bin/sh\necho "%s $*" >>"%s"\necho STUB\n' "$c" "$log" >"$tmp/bin/$c"
  chmod +x "$tmp/bin/$c"
done
out=$(PATH="$tmp/bin:$PATH" bash "$root/arch/install_github_desktop.sh" 2>&1) || fail "exit $?: $out"
grep -qx 'sudo pacman -Syu' "$log" || fail "missing sudo pacman -Syu: $(cat "$log")"
grep -qx 'yay -S github-desktop-bin --noconfirm' "$log" || fail "missing yay -S github-desktop-bin --noconfirm: $(cat "$log")"
echo "ok: install_github_desktop"
