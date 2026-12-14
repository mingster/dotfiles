#!/usr/bin/env bash
# #2585: the scheduled round's disk and load gate. Fake load, cores, df, uname and priority tools; no host state is touched.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$tmp/bin" "$tmp/app/bin"
export PATH="$tmp/bin:$PATH"
fail=0
ok() { echo "ok $*"; }
bad() { echo "FAIL $*" >&2; fail=1; }

cat > "$tmp/app/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'status --json') echo '{"result":{"runtime":{"state":"ready"}}}' ;;
  'repo list --json') echo '{"result":{"repos":[]}}' ;;
esac
FAKE
# df: prints the free KB from FAKE_FREE_KB in column 4, logs its arguments, and fails when FAKE_DF_FAIL is set.
cat > "$tmp/bin/df" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$TEST_DIR/df.log"
[ -z "${FAKE_DF_FAIL:-}" ] || exit 1
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\nfake 1 1 %s 50%% /\n' "${FAKE_FREE_KB:-0}"
FAKE
# uname -s answers FAKE_UNAME when set (a Linux run on a Mac); everything else is the real uname.
cat > "$tmp/bin/uname" <<'FAKE'
#!/usr/bin/env bash
if [ "$1" = -s ] && [ -n "${FAKE_UNAME:-}" ]; then echo "$FAKE_UNAME"; else exec /usr/bin/uname "$@"; fi
FAKE
for tool in renice taskpolicy ionice; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "$PRIO_LOG"\n' "$tool" > "$tmp/bin/$tool"
done
chmod +x "$tmp/app/bin/orca" "$tmp/bin/df" "$tmp/bin/uname" "$tmp/bin/renice" "$tmp/bin/taskpolicy" "$tmp/bin/ionice"

# One scheduled round. Args: <name> <load> <free KB>, then optional VAR=value pairs. The state, logs and fake
# records live in $tmp/<name>, so a second call with the same name is the next round on the same host.
round() {
  local d="$tmp/$1" rc=0
  mkdir -p "$d"; touch "$d/prio.log" "$d/df.log"
  env WRAP_UP_STATE_DIR="$d/state" WRAP_UP_SCHEDULED_LOG="$d/round.log" \
    WRAP_UP_SCHEDULED_LOAD_CMD="echo $2" WRAP_UP_SCHEDULED_CORES_CMD="echo 8" \
    WRAP_UP_SCHEDULED_LOAD_RETRIES=0 WRAP_UP_SCHEDULED_LOAD_WAIT=0 WRAP_UP_ORCA_APP_BIN="$tmp/app/bin" \
    FAKE_FREE_KB="$3" PRIO_LOG="$d/prio.log" TEST_DIR="$d" "${@:4}" \
    bash "$here/wrap-up.sh" --scheduled --apply >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || bad "$1: round exited $rc"
}
count() { grep -c -- "$2" "$tmp/$1/round.log" || true; }
prio_lines() { wc -l < "$tmp/$1/prio.log" | tr -d ' '; }

# The low-priority call differs by OS: taskpolicy -b on macOS, ionice -c 3 on Linux.
case "$(/usr/bin/uname -s)" in Darwin) io_re='^taskpolicy -b -p ' ;; *) io_re='^ionice -c 3 -p ' ;; esac
HEALTHY_KB=629145600   # 600 GB free
LOW_KB=52428800        # 50 GB free, under the 100 GB default

# 1. Healthy disk, high load: the first round skips and records streak=1 with the disk note.
round a 7.5 "$HEALTHY_KB"
if [ "$(count a 'skip: LOAD_SKIP')" -eq 1 ] && grep -q 'streak=1' "$tmp/a/round.log" && grep -q 'disk free_gb=600' "$tmp/a/round.log" \
  && [ "$(cat "$tmp/a/state/wrap-up-scheduled.load-skips")" = 1 ] && [ "$(prio_lines a)" -eq 0 ]; then
  ok "1st high-load round skips, streak=1, disk noted, no priority change"
else bad "1st high-load round: $(cat "$tmp/a/round.log")"; fi

# 2. Second high-load round in a row: runs at low priority, no second skip, streak cleared on completion.
round a 7.5 "$HEALTHY_KB"
if [ "$(count a 'skip: LOAD_SKIP')" -eq 1 ] && grep -q 'low priority (load 7.5 high, skip streak 1)' "$tmp/a/round.log" \
  && grep -q 'round ok' "$tmp/a/round.log" && grep -q '^renice -n 19 -p ' "$tmp/a/prio.log" \
  && grep -q "$io_re" "$tmp/a/prio.log" && [ ! -e "$tmp/a/state/wrap-up-scheduled.load-skips" ]; then
  ok "2nd high-load round runs at low priority and clears the streak"
else bad "2nd high-load round: $(cat "$tmp/a/round.log") / $(cat "$tmp/a/prio.log")"; fi

# 3. The streak is clear, so a high-load round after a completed round skips again.
round a 7.5 "$HEALTHY_KB"
if [ "$(count a 'skip: LOAD_SKIP')" -eq 2 ] && [ "$(cat "$tmp/a/state/wrap-up-scheduled.load-skips")" = 1 ]; then
  ok "streak restarts after a completed round"
else bad "streak restart: $(cat "$tmp/a/round.log")"; fi

# 4. LOW_DISK at high load: no skip at all, low priority on the first round.
round c 7.5 "$LOW_KB"
if [ "$(count c 'LOAD_SKIP')" -eq 0 ] && grep -q 'low priority (LOW_DISK free_gb=50)' "$tmp/c/round.log" \
  && grep -q '^renice -n 19 -p ' "$tmp/c/prio.log" && grep -q 'round ok' "$tmp/c/round.log"; then
  ok "LOW_DISK at high load runs at low priority, no skip"
else bad "LOW_DISK high load: $(cat "$tmp/c/round.log")"; fi

# 5. LOW_DISK at low load: still low priority, with the LOW_DISK reason.
round c2 1 "$LOW_KB"
if grep -q 'low priority (LOW_DISK free_gb=50)' "$tmp/c2/round.log" && grep -q "$io_re" "$tmp/c2/prio.log"; then
  ok "LOW_DISK at low load runs at low priority"
else bad "LOW_DISK low load: $(cat "$tmp/c2/round.log")"; fi

# 6. Healthy disk and low load: nothing changes.
round d 1 "$HEALTHY_KB"
if [ "$(prio_lines d)" -eq 0 ] && [ "$(count d 'LOAD_SKIP')" -eq 0 ] && grep -q 'round ok' "$tmp/d/round.log"; then
  ok "healthy disk, low load: no skip, no priority change"
else bad "healthy low load: $(cat "$tmp/d/round.log")"; fi

# 7. Unreadable disk (non-numeric df output): never a silent skip; the round runs at low priority.
round e 7.5 abc
if [ "$(count e 'LOAD_SKIP')" -eq 0 ] && grep -q 'low priority (disk unreadable)' "$tmp/e/round.log" && [ "$(prio_lines e)" -ge 1 ]; then
  ok "non-numeric df output runs at low priority, no skip"
else bad "unreadable disk: $(cat "$tmp/e/round.log")"; fi

# 8. df failing outright: same fallback.
round f 7.5 0 FAKE_DF_FAIL=1
if [ "$(count f 'LOAD_SKIP')" -eq 0 ] && grep -q 'low priority (disk unreadable)' "$tmp/f/round.log"; then
  ok "df failure runs at low priority, no skip"
else bad "df failure: $(cat "$tmp/f/round.log")"; fi

# 9. Non-numeric load: rejected, not skipped.
round g abc "$HEALTHY_KB"
if [ "$(count g 'LOAD_SKIP')" -eq 0 ] && grep -q 'load unreadable' "$tmp/g/round.log" && [ ! -e "$tmp/g/state/wrap-up-scheduled.load-skips" ]; then
  ok "non-numeric load is rejected, no skip"
else bad "bad load: $(cat "$tmp/g/round.log")"; fi

# 10. The probe reads the macOS data volume, not the sealed system volume. Only checked on a Mac, where the volume exists.
if [ "$(/usr/bin/uname -s)" = Darwin ] && [ -d /System/Volumes/Data ]; then
  if grep -q -- '-Pk /System/Volumes/Data' "$tmp/c/df.log" && ! grep -q -- '-Pk /$' "$tmp/c/df.log"; then
    ok "macOS probe uses /System/Volumes/Data"
  else bad "macOS probe path: $(cat "$tmp/c/df.log")"; fi
else
  echo "skip macOS probe path (not a Mac)"
fi

# 11. Linux branch (uname faked): probes /, and the low-priority round uses the idle I/O class.
round h 1 "$LOW_KB" FAKE_UNAME=Linux
if grep -q -- '-Pk /$' "$tmp/h/df.log" && grep -q '^ionice -c 3 -p ' "$tmp/h/prio.log" && grep -q '^renice -n 19 -p ' "$tmp/h/prio.log" \
  && grep -q 'nice 19 and ionice -c 3, applied' "$tmp/h/round.log"; then
  ok "Linux branch probes / and uses nice 19 with ionice -c 3"
else bad "Linux branch: $(cat "$tmp/h/round.log") / $(cat "$tmp/h/prio.log") / $(cat "$tmp/h/df.log")"; fi

[ "$fail" -eq 0 ] || exit 1
echo 'ok wrap-up load gate (#2585)'
