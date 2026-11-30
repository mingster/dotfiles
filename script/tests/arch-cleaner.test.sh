#!/usr/bin/env bash
# arch/bin/Arch_Cleaner.sh orphan step (#2196). Every package and network command is a stub.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/work"

# sudo only records: one line per call, each argument in <>, so a joined list shows. It runs nothing.
cat > "$TMP/bin/sudo" <<'STUB'
#!/bin/sh
{ printf 'sudo'; printf ' <%s>' "$@"; printf '\n'; } >> "$CALLS"
STUB
# Real pacman -Qtdq exits 1 with no output when there are no orphans.
cat > "$TMP/bin/pacman" <<'STUB'
#!/bin/sh
[ "$1" = -Qtdq ] && [ -n "$ORPHANS" ] && { printf '%s\n' $ORPHANS; exit 0; }
exit 1
STUB
for cmd in python curl updatedb; do printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/$cmd"; done
chmod +x "$TMP/bin/"*

fails=0
check() { # <label> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fails=1; fi
}
run() { # <orphan names>; sets out and removals
  : > "$TMP/calls"
  out="$(cd "$TMP/work" && echo y | PATH="$TMP/bin:$PATH" CALLS="$TMP/calls" ORPHANS="$1" \
    bash "$ROOT/arch/bin/Arch_Cleaner.sh" 2>&1)"
  removals="$(grep -F 'sudo <pacman> <-Rns>' "$TMP/calls")"
}

run ""
check "no orphans: no pacman -Rns call" "" "$removals"
check "no orphans: says so" "No unused packages to remove." "$(grep -x 'No unused packages to remove.' <<<"$out")"

run "libfoo libbar"
check "two orphans: one call, two arguments" "sudo <pacman> <-Rns> <libfoo> <libbar>" "$removals"

exit "$fails"
