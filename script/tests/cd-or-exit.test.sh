#!/usr/bin/env bash
# A failed cd stops an installer instead of writing into the caller's folder (#2176).
# sudo, pacman and wget are stubs, so nothing is installed and nothing goes to the network.
set -euo pipefail
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
root=$(cd "$(dirname "$0")/../.." && pwd -P)
work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT

mkdir "$work/bin"
for stub in sudo pacman; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/calls"\ncat >/dev/null\n' "$stub" "$work" > "$work/bin/$stub"
done
# The real wget saves the URL's file name into the current folder.
printf '#!/usr/bin/env bash\n: > "${1##*/}"\n' > "$work/bin/wget"
chmod +x "$work/bin"/*

run() { # <case> <script>: runs in an empty folder with a fresh HOME; sets cwd, home, ec
  cwd="$work/$1/cwd" home="$work/$1/home" ec=0
  mkdir -p "$cwd" "$home"
  : > "$work/calls"
  (cd "$cwd" && HOME="$home" PATH="$work/bin:/usr/bin:/bin" bash "$root/$2" </dev/null) >"$work/$1/out" 2>&1 || ec=$?
}

fail() { # <case> <label>
  printf 'FAIL: %s\n%s\ncalls: %s\n' "$2" "$(cat "$work/$1/out")" "$(cat "$work/calls")" >&2
  exit 1
}

if [ -d /System/Library/StartupItems ]; then
  echo "SKIP: /System/Library/StartupItems exists, the missing folder case cannot run here"
else
  run ramdisk mac/bin/MoveTempFoldersToRamDisk.sh
  [ "$ec" != 0 ] || fail ramdisk "ramdisk script exits non zero without StartupItems"
  [ ! -s "$work/calls" ] || fail ramdisk "ramdisk script makes no sudo call without StartupItems"
  echo "PASS: ramdisk script stops before sudo (exit $ec)"
fi

run ytdlp arch/install_ytdlp.sh
[ "$ec" = 0 ] || fail ytdlp "ytdlp install succeeds on a fresh HOME (exit $ec)"
[ -x "$home/.local/bin/yt-dlp" ] || fail ytdlp "yt-dlp lands in \$HOME/.local/bin"
[ -z "$(ls -A "$cwd")" ] || fail ytdlp "calling folder stays empty, got: $(ls -A "$cwd")"
echo "PASS: ytdlp installs into \$HOME/.local/bin"
