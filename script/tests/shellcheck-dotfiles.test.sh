#!/usr/bin/env bash
# script/shellcheck-dotfiles.sh checks every file once in 4 batches and fails on any ShellCheck error (#2893).
# Runs a copy of the script in a small fixture tree, so the result does not depend on the repo's own scripts.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

repo="$tmp/repo"
mkdir -p "$repo/mac" "$repo/arch" "$repo/debian" "$repo/script/lib" "$tmp/bin"
cp "$ROOT/script/shellcheck-dotfiles.sh" "$repo/script/"
clean() { printf '#!/usr/bin/env bash\necho ok\n' >"$repo/$1"; }
for f in install.sh mac/stowall mac/system_setup.sh arch/system_setup.sh debian/system_setup.sh \
  script/a.sh script/b.sh "script/with space.sh" script/lib/c.sh script/lib/d.sh; do
  clean "$f"
done
# One big file, so the batches are uneven.
for _ in {1..200}; do echo 'echo padding'; done >>"$repo/script/b.sh"
run() { bash "$repo/script/shellcheck-dotfiles.sh" "$@"; }

if out=$(run 2>&1); then ok "clean tree exits 0"; else bad "clean tree exits non-zero: $out"; fi

# An unclosed if is an error in every ShellCheck version. Try each kind of path, the biggest file included.
for f in install.sh mac/stowall debian/system_setup.sh script/a.sh script/b.sh "script/with space.sh" script/lib/d.sh; do
  cp "$repo/$f" "$tmp/saved"
  printf 'if true; then\n  echo broken\n' >>"$repo/$f"
  out=$(run 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] && grep -Fq "$f" <<<"$out"; then
    ok "error in $f exits $rc and names the file"
  else
    bad "error in $f: exit $rc, output: $out"
  fi
  cp "$tmp/saved" "$repo/$f"
done

# A warning is below the error level and must not fail the run.
printf 'unused=1\n' >>"$repo/script/a.sh"
if out=$(run 2>&1); then ok "warning only exits 0"; else bad "warning only exits non-zero: $out"; fi
clean script/a.sh

run --bogus >/dev/null 2>&1
rc=$?
if [ "$rc" -eq 2 ]; then ok "unexpected argument exits 2"; else bad "unexpected argument exits $rc, want 2"; fi

# A stub ShellCheck records its arguments: every file once, both flags, at most 4 processes.
cat >"$tmp/bin/shellcheck" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = --help ]; then
  [ -n "${STUB_OLD:-}" ] || echo '  --extended-analysis=mode   Perform dataflow analysis'
  exit 0
fi
log=$(mktemp "$STUB_LOG/call.XXXXXX")
printf '%s\n' "$@" >"$log"
[ -z "${STUB_KILL:-}" ] || kill -9 $$
printf 'left-'; sleep 0.3; printf 'right\n'
STUB
chmod +x "$tmp/bin/shellcheck"
mkdir "$tmp/log"
if ! out=$(PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/log" run 2>&1); then bad "stubbed run exits non-zero"; fi
if [ "$(grep -Fxc 'left-right' <<<"$out")" -eq 4 ]; then ok "parallel output is not mixed"; else bad "mixed output: $out"; fi
(cd "$repo" && printf '%s\n' install.sh mac/stowall mac/system_setup.sh arch/system_setup.sh \
  debian/system_setup.sh script/*.sh script/lib/*.sh) | sort >"$tmp/want"
cat "$tmp"/log/call.* | grep -v '^-' | sort >"$tmp/got"
if diff "$tmp/want" "$tmp/got"; then ok "every file is checked exactly once"; else bad "checked files differ"; fi
calls=0
flags=true
for log in "$tmp"/log/call.*; do
  calls=$((calls + 1))
  grep -Fxq -- '-x' "$log" && grep -Fxq -- '--severity=error' "$log" || flags=false
done
if [ "$calls" -eq 4 ]; then ok "4 ShellCheck processes"; else bad "$calls ShellCheck processes, want 4"; fi
if $flags; then ok "every process gets -x --severity=error"; else bad "a process misses -x or --severity=error"; fi
if [ "$(cat "$tmp"/log/call.* | grep -Fxc -- '--extended-analysis=false')" -eq 4 ]; then
  ok "every process skips dataflow analysis"
else
  bad "a process misses --extended-analysis=false"
fi

# ShellCheck before 0.10.0 does not know the flag: it must not be passed, and every file is still checked.
mkdir "$tmp/log-old"
if ! PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/log-old" STUB_OLD=1 run >/dev/null 2>&1; then bad "old ShellCheck run exits non-zero"; fi
if grep -Fq -- '--extended-analysis' "$tmp"/log-old/call.*; then bad "old ShellCheck gets the flag"; else ok "old ShellCheck does not get the flag"; fi
cat "$tmp"/log-old/call.* | grep -v '^-' | sort >"$tmp/got-old"
if diff "$tmp/want" "$tmp/got-old"; then ok "old ShellCheck still checks every file"; else bad "old ShellCheck checked files differ"; fi

if PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/log" STUB_KILL=1 run >/dev/null 2>&1; then
  bad "killed ShellCheck exits 0"
else
  ok "killed ShellCheck exits non-zero"
fi
exit "$fail"
