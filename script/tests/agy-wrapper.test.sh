#!/usr/bin/env bash
# bin/agy with a fake agy: the SSH variables are gone, arguments pass through, no agy is an error.
here=$(cd "$(dirname "$0")/../../bin" && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/../script/tests/lib/asdf-pin.sh"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
pass=0; fail=0
check() { if [ "$2" = 0 ]; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; fi; }

mkdir -p "$tmp/real" "$tmp/wrap" "$tmp/empty-home"
cp "$here/agy" "$tmp/wrap/agy"
ln -s "$tmp/wrap" "$tmp/wrap-link"
cat > "$tmp/real/agy" <<'EOS'
#!/bin/sh
echo "conn=${SSH_CONNECTION-unset} tty=${SSH_TTY-unset} client=${SSH_CLIENT-unset} args=$*"
EOS
chmod +x "$tmp/real/agy"

out=$(HOME="$tmp/empty-home" SSH_CONNECTION='a b c d' SSH_TTY=/dev/ttys001 SSH_CLIENT='a b c' PATH="$tmp/wrap:$tmp/real:/usr/bin:/bin" "$tmp/wrap/agy" models --x 2>&1)
check "SSH variables are unset" "$([ "$out" = 'conn=unset tty=unset client=unset args=models --x' ]; echo $?)"

out=$(HOME="$tmp/empty-home" SSH_CONNECTION=x PATH="$tmp/wrap-link:$tmp/real:/usr/bin:/bin" "$tmp/wrap/agy" a 2>&1)
check "wrapper found through a symlinked PATH entry is skipped, no loop" "$([ "$out" = 'conn=unset tty=unset client=unset args=a' ]; echo $?)"

out=$(HOME="$tmp/empty-home" PATH="$tmp/wrap:/usr/bin:/bin" "$tmp/wrap/agy" 2>&1); rc=$?
check "no real agy exits 127" "$([ "$rc" = 127 ] && echo "$out" | grep -q 'no agy found'; echo $?)"

# Run a wrapper in the background and kill it after 5s, setting out and rc (124 = timed out).
# macOS has no timeout(1), and an alarm does not stop a script that keeps exec'ing.
bounded() { # <PATH> <wrapper> [args...]
  local path=$1 pid i=0; shift
  HOME="${AGY_TEST_HOME-$tmp/empty-home}" PATH="$path" "$@" >"$tmp/out" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i+1)); done
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid"; wait "$pid" 2>/dev/null; rc=124
  else
    wait "$pid"; rc=$?
  fi
  out=$(cat "$tmp/out")
}

# Two wrapper copies on PATH, no real agy: must end fast with a non-zero exit, not loop.
mkdir -p "$tmp/wrap2"; cp "$here/agy" "$tmp/wrap2/agy"
bounded "$tmp/wrap:$tmp/wrap2:/usr/bin:/bin" "$tmp/wrap/agy"
check "two wrappers and no real agy exits 127 without looping" "$([ "$rc" = 127 ] && echo "$out" | grep -q '(no agy found)'; echo $?)"

# A real agy behind two wrappers is still found.
bounded "$tmp/wrap:$tmp/wrap2:$tmp/real:/usr/bin:/bin" "$tmp/wrap/agy" z
check "real agy behind two wrappers is found" "$([ "$out" = 'conn=unset tty=unset client=unset args=z' ]; echo $?)"

# Fallback to $HOME/.local/bin when $PATH omits it.
mkdir -p "$tmp/home-real/.local/bin"
cp "$tmp/real/agy" "$tmp/home-real/.local/bin/agy"
out=$(HOME="$tmp/home-real" SSH_CONNECTION='a b c d' SSH_TTY=/dev/ttys001 SSH_CLIENT='a b c' PATH="$tmp/wrap:/usr/bin:/bin" "$tmp/wrap/agy" fallback-arg 2>&1); rc=$?
check "real agy in HOME/.local/bin is found when PATH omits it" "$([ "$rc" = 0 ] && [ "$out" = 'conn=unset tty=unset client=unset args=fallback-arg' ]; echo $?)"

# $PATH takes precedence over $HOME/.local/bin when both contain a real agy.
mkdir -p "$tmp/path-real"
printf '#!/bin/sh\necho from-path\n' > "$tmp/path-real/agy"
chmod +x "$tmp/path-real/agy"
out=$(HOME="$tmp/home-real" PATH="$tmp/wrap:$tmp/path-real:/usr/bin:/bin" "$tmp/wrap/agy" 2>&1); rc=$?
check "PATH agy takes precedence over HOME/.local/bin" "$([ "$rc" = 0 ] && [ "$out" = from-path ]; echo $?)"

# A wrapper copy in $HOME/.local/bin is skipped and exits 127 without looping.
mkdir -p "$tmp/home-wrap/.local/bin"
cp "$here/agy" "$tmp/home-wrap/.local/bin/agy"
AGY_TEST_HOME="$tmp/home-wrap" bounded "$tmp/wrap:/usr/bin:/bin" "$tmp/wrap/agy"
check "wrapper copy in HOME/.local/bin exits 127 without looping" "$([ "$rc" = 127 ] && echo "$out" | grep -q '(no agy found)'; echo $?)"

# Empty HOME does not fall back to /.local/bin/agy and still exits 127.
AGY_TEST_HOME="" bounded "$tmp/wrap:/usr/bin:/bin" "$tmp/wrap/agy"
check "empty HOME with no real agy exits 127" "$([ "$rc" = 127 ] && echo "$out" | grep -q '(no agy found)'; echo $?)"

# A copy from before the marker looks like a real agy, so only the re-entry guard ends this loop.
mkdir -p "$tmp/old"
cat > "$tmp/old/agy" <<'EOS'
#!/bin/sh
self=$(cd "$(dirname "$0")" && pwd -P)
IFS=:
for dir in $PATH; do
  [ "$(cd "$dir" 2>/dev/null && pwd -P)" = "$self" ] && continue
  [ -x "$dir/agy" ] && exec "$dir/agy" "$@"
done
exit 127
EOS
chmod +x "$tmp/old/agy"
bounded "$tmp/wrap:$tmp/old:/usr/bin:/bin" "$tmp/wrap/agy"
check "new wrapper next to an old copy, no real agy, exits 127" "$([ "$rc" = 127 ] && echo "$out" | grep -q 'wrapper re-entered'; echo $?)"
bounded "$tmp/old:$tmp/wrap:/usr/bin:/bin" "$tmp/old/agy"
check "old copy first, then new wrapper, exits 127" "$([ "$rc" = 127 ] && echo "$out" | grep -q 'wrapper re-entered'; echo $?)"

# The guard is per process: an agy that runs agy again as a child still works.
mkdir -p "$tmp/nest"
cat > "$tmp/nest/agy" <<'EOS'
#!/bin/sh
[ "$1" = outer ] || { echo inner-ok; exit 0; }
agy inner
exit $?
EOS
chmod +x "$tmp/nest/agy"
bounded "$tmp/wrap:$tmp/nest:/usr/bin:/bin" "$tmp/wrap/agy" outer
check "agy started from inside agy is not treated as a loop" "$([ "$rc" = 0 ] && [ "$out" = inner-ok ]; echo $?)"

# No script in the repo starts agy except through bin/agy.
root=$(cd "$here/.." && pwd)
direct=$(cd "$root" && git grep -nE "(^|[ (;&|\"'])agy +(update|models|--?[a-z])|\[\"agy\"" -- 'script/*.sh' 'script/*.py' 'mac/*.sh' 'install.sh' ':!script/tests' ':!script/*.test.sh' | grep -v 'bin/agy')
check "no script launches agy directly" "$([ -z "$direct" ]; echo $?)"
[ -z "$direct" ] || echo "$direct"

echo "$pass passed, $fail failed"; [ "$fail" = 0 ]
