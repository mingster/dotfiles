#!/usr/bin/env bash
# prune-node-versions.sh with a fake asdf and ps (#2218, cases N1 to N4). Never touches the real asdf or HOME.
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
pass=0; fail=0
check() { if [ "$2" = 0 ]; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; fi; }
mkdir -p "$tmp/bin" "$tmp/home"
cat > "$tmp/bin/asdf" <<'FAKE'
#!/usr/bin/env bash
case "$1 $2" in
  'list nodejs') for v in $FAKE_NODES; do printf '  %s\n' "$v"; done ;;
  'uninstall nodejs') echo "$3" >> "$FAKE_LOG" ;;
esac
FAKE
cat > "$tmp/bin/ps" <<'FAKE'
#!/usr/bin/env bash
[ -z "${FAKE_PS:-}" ] || echo "$FAKE_PS"
FAKE
chmod +x "$tmp/bin/"*
export HOME="$tmp/home" FAKE_LOG="$tmp/log" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export FAKE_NODES='18.20.0 20.17.0 20.18.0 22.11.0 22.12.0'
mk() { git init -q -b main "$1"; git -C "$1" -c user.name=T -c user.email=t@example.invalid commit -q --allow-empty -m c; }
mk "$tmp/a"; mk "$tmp/b"
echo 'nodejs 22.12.0' > "$tmp/a/.tool-versions"; echo 'nodejs 20.18.0' > "$tmp/b/.tool-versions"
run() { PATH="$tmp/bin:$PATH" bash "$here/prune-node-versions.sh" "$@"; }

: > "$tmp/log"; out=$(run --repo "$tmp/a" --repo "$tmp/b")
[ "$(cat "$tmp/log")" = 18.20.0 ]; check 'N1 uninstalls only 18.20.0' $?
[ "$(run --keep-set --repo "$tmp/a" --repo "$tmp/b" | paste -sd' ' -)" = '20.17.0 20.18.0 22.11.0 22.12.0' ]; check 'N1 keep set' $?
printf '%s\n' "$out" | grep -q 'keep 20.17.0 (previous pin of 20.18.0)'; check 'N1 logs each keep' $?
printf '%s\n' "$out" | grep -q 'uninstalled 18.20.0'; check 'N1 logs the uninstall' $?

: > "$tmp/log"; FAKE_PS='/h/.asdf/installs/nodejs/18.20.0/bin/node server.js' run --repo "$tmp/a" --repo "$tmp/b" >/dev/null
[ ! -s "$tmp/log" ]; check 'N2 a version a running process uses is kept' $?
# A long process list with the match first: grep stops early, which must not lose the match (#2907).
: > "$tmp/log"; FAKE_PS="/h/.asdf/installs/nodejs/18.20.0/bin/node server.js
$(awk 'BEGIN { for (i = 0; i < 4000; i++) print "/usr/bin/some-other-process --with-a-long-argument " i }')" run --repo "$tmp/a" --repo "$tmp/b" >/dev/null 2>&1
[ ! -s "$tmp/log" ]; check 'N2 the running version is kept with a long process list' $?

git -C "$tmp/a" worktree add -q "$tmp/wt" -b wt; echo 'nodejs 18.20.0' > "$tmp/wt/.tool-versions"
: > "$tmp/log"; run --repo "$tmp/a" --repo "$tmp/b" >/dev/null
[ ! -s "$tmp/log" ]; check 'N3 a version pinned only by a live worktree is kept' $?
git -C "$tmp/a" worktree remove --force "$tmp/wt"

mkdir "$tmp/nobin"; ln -s "$(command -v dirname)" "$tmp/nobin/dirname"
out=$(PATH="$tmp/nobin:/usr/bin:/bin" /bin/bash "$here/prune-node-versions.sh" --repo "$tmp/a"); rc=$?
{ [ "$rc" = 0 ] && printf '%s\n' "$out" | grep -q skipped; }; check 'N4 no asdf prints skipped, exits 0' $?

: > "$tmp/log"; out=$(run --dry-run --repo "$tmp/a" --repo "$tmp/b")
{ [ ! -s "$tmp/log" ] && printf '%s\n' "$out" | grep -q 'would uninstall 18.20.0'; }; check '--dry-run lists and uninstalls nothing' $?

echo 'nodejs 22' > "$tmp/b/.tool-versions"
[ "$(run --keep-set --repo "$tmp/b" | paste -sd' ' -)" = '22.11.0 22.12.0' ]; check 'prefix pin 22 resolves to 22.12.0 and its previous' $?
mkdir "$tmp/empty"; mk "$tmp/empty/r"; : > "$tmp/log"
out=$(run --repo "$tmp/empty/r"); { [ ! -s "$tmp/log" ] && printf '%s\n' "$out" | grep -q 'no node pin'; }; check 'no pin anywhere: nothing is uninstalled' $?
# A pin committed before its install keeps the highest installed version below it (the pin-bump window).
FAKE_NODES='26.13.0 26.13.1'; echo 'nodejs 26.13.2' > "$tmp/b/.tool-versions"; : > "$tmp/log"
run --repo "$tmp/b" >/dev/null; [ ! -s "$tmp/log" ] || [ "$(cat "$tmp/log")" = 26.13.0 ]; check 'uninstalled pin keeps the highest version below it' $?
[ "$(run --keep-set --repo "$tmp/b")" = 26.13.1 ]; check 'uninstalled pin: keep set is 26.13.1' $?
# The daily automation PATH has the stock macOS sort, which rejects -V: a fake sort that does so must not matter.
printf '#!/usr/bin/env bash\nfor a in "$@"; do case "$a" in *V*) echo "sort: illegal option -V" >&2; exit 2;; esac; done\nexec /usr/bin/sort "$@"\n' > "$tmp/bin/sort"; chmod +x "$tmp/bin/sort"
FAKE_NODES='16.0.0 18.20.0 20.18.0'; echo 'nodejs 20.18.0' > "$tmp/b/.tool-versions"; : > "$tmp/log"; run --repo "$tmp/b" >/dev/null
[ "$(cat "$tmp/log")" = 16.0.0 ]; check 'works when sort rejects -V' $?
rm -f "$tmp/bin/sort"
# A pin in a subdirectory of the repo counts, even when the home file pins a newer version (#2907).
mk "$tmp/n"; mkdir -p "$tmp/n/web" "$tmp/n/a/b" "$tmp/n/x/node_modules/dep"
echo 'nodejs 26.13.1' > "$tmp/n/web/.tool-versions"; echo 'nodejs 24.5.0' > "$tmp/n/a/b/.tool-versions"
echo 'nodejs 18.20.0' > "$tmp/n/x/node_modules/dep/.tool-versions"
git -C "$tmp/n" add -f .
echo 'nodejs 26.15.1' > "$HOME/.tool-versions"
FAKE_NODES='16.0.0 18.20.0 24.5.0 26.13.1 26.14.0 26.15.1'; : > "$tmp/log"
[ "$(run --keep-set --repo "$tmp/n" | paste -sd' ' -)" = '18.20.0 24.5.0 26.13.1 26.14.0 26.15.1' ]; check 'subdirectory pins are in the keep set' $?
run --repo "$tmp/n" >/dev/null
[ "$(cat "$tmp/log")" = 16.0.0 ]; check 'subdirectory pins stay, the unpinned older version is uninstalled' $?
# Without the a/b pin, 18.20.0 is pinned only inside node_modules, which does not count.
git -C "$tmp/n" rm -qf a/b/.tool-versions; : > "$tmp/log"; run --repo "$tmp/n" >/dev/null
[ "$(paste -sd' ' - < "$tmp/log")" = '16.0.0 18.20.0' ]; check 'a pin inside node_modules does not count' $?
# A subdirectory pin that only a live worktree has.
git -C "$tmp/n" worktree add -q "$tmp/nwt" -b nwt; mkdir "$tmp/nwt/web"; echo 'nodejs 18.20.0' > "$tmp/nwt/web/.tool-versions"; git -C "$tmp/nwt" add .
: > "$tmp/log"; run --repo "$tmp/n" >/dev/null
[ ! -s "$tmp/log" ]; check 'a subdirectory pin of a live worktree is kept' $?
rm -f "$HOME/.tool-versions"
[ "$fail" = 0 ] || { echo "$fail failed"; exit 1; }
echo "all $pass passed"
