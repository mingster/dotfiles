#!/usr/bin/env bash
# #3300: verify pr-review.sh remote temp dir prefix + INT/TERM/HUP cleanup and
# wrap-up.sh --daily stale review temp dir sweep (dry-run, apply, and negative paths).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd -P)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"

tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'chmod -R u+rwx "$tmp" 2>/dev/null || true; rm -rf "$tmp"' EXIT

passed=0
failed=0
check() {
  if "${@:2}"; then
    printf 'ok %s\n' "$1"
    passed=$((passed + 1))
  else
    printf 'FAIL %s\n' "$1"
    failed=$((failed + 1))
  fi
}

mins_ago() { # <minutes> <path>
  local at stamp flag=()
  at=$(($(date +%s) - $1 * 60))
  stamp=$(date -r "$at" +%Y%m%d%H%M.%S 2>/dev/null || date -d "@$at" +%Y%m%d%H%M.%S)
  [ ! -L "$2" ] || flag=(-h)
  touch "${flag[@]+"${flag[@]}"}" -t "$stamp" "$2"
}

# ==============================================================================
# Part A: wrap-up.sh --daily stale pr-review temp dir sweep under ${TMPDIR:-/tmp}
# ==============================================================================
d="$tmp/daily"
mkdir -p "$d/bin" "$d/home" "$d/state" "$d/fake-tmp" "$d/outside/target"
echo keep > "$d/outside/target/keep.txt"

cat > "$d/bin/orca" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  'status --json') echo '{"ok":true,"result":{"runtime":{"state":"starting"}}}' ;;
  *) echo '{"ok":true,"result":{}}' ;;
esac
FAKE
cat > "$d/bin/lsof" <<'FAKE'
#!/usr/bin/env bash
[ -z "${FAKE_LSOF_FAIL:-}" ] || exit 1
printf 'p1\nn/\n'
if [ -n "${FAKE_LSOF_OPEN:-}" ]; then
  while IFS= read -r p; do
    [ -z "$p" ] || printf 'p99\nn%s\n' "$p"
  done <<< "$FAKE_LSOF_OPEN"
fi
FAKE
chmod +x "$d/bin/orca" "$d/bin/lsof"

ft="$d/fake-tmp"
setup_tmp_fixture() {
  chmod -R u+rwx "$ft" 2>/dev/null || true
  rm -rf "${ft:?}"/* "${ft:?}"/.[!.]* "$d/state/"* "$d/round.log" "$d/round-detail.log"
  echo keep > "$d/outside/target/keep.txt"

  # 1. Stale (>120m) pr-review.* dir with full review tree -> should be removed.
  mkdir -p "$ft/pr-review.old123/head"
  echo '{}' > "$ft/pr-review.old123/pr.json"
  echo 'diff' > "$ft/pr-review.old123/diff.patch"
  echo 'code' > "$ft/pr-review.old123/head/app.ts"
  for p in "$ft/pr-review.old123/head/app.ts" "$ft/pr-review.old123/head" \
    "$ft/pr-review.old123/pr.json" "$ft/pr-review.old123/diff.patch" "$ft/pr-review.old123"; do
    mins_ago 180 "$p"
  done

  # 2. Stale (>120m) empty pr-review.* dir (SSH died before tar) -> should be removed.
  mkdir -p "$ft/pr-review.empty1"
  mins_ago 180 "$ft/pr-review.empty1"

  # 3. Stale (>120m) legacy tmp.* dir with both pr.json and diff.patch -> should be removed.
  mkdir -p "$ft/tmp.legold/head"
  echo '{}' > "$ft/tmp.legold/pr.json"
  echo 'diff' > "$ft/tmp.legold/diff.patch"
  echo 'code' > "$ft/tmp.legold/head/app.ts"
  for p in "$ft/tmp.legold/head/app.ts" "$ft/tmp.legold/head" \
    "$ft/tmp.legold/pr.json" "$ft/tmp.legold/diff.patch" "$ft/tmp.legold"; do
    mins_ago 180 "$p"
  done

  # 4. Active (<120m) pr-review.* dir -> must be kept.
  mkdir -p "$ft/pr-review.fresh1"
  echo '{}' > "$ft/pr-review.fresh1/pr.json"
  echo 'diff' > "$ft/pr-review.fresh1/diff.patch"
  for p in "$ft/pr-review.fresh1/pr.json" "$ft/pr-review.fresh1/diff.patch" "$ft/pr-review.fresh1"; do
    mins_ago 30 "$p"
  done

  # 5. Old dir mtime with a recently written child (<120m) -> must be kept.
  mkdir -p "$ft/pr-review.mixed1"
  echo '{}' > "$ft/pr-review.mixed1/pr.json"
  echo 'diff' > "$ft/pr-review.mixed1/diff.patch"
  mins_ago 180 "$ft/pr-review.mixed1/diff.patch"
  mins_ago 30 "$ft/pr-review.mixed1/pr.json"
  mins_ago 180 "$ft/pr-review.mixed1"

  # 6. Stale (>120m) pr-review.* dir held open in lsof -> must be kept.
  mkdir -p "$ft/pr-review.inuse1"
  echo '{}' > "$ft/pr-review.inuse1/pr.json"
  mins_ago 180 "$ft/pr-review.inuse1/pr.json"
  mins_ago 180 "$ft/pr-review.inuse1"

  # 7. Active (<120m) legacy tmp.* dir with pr.json + diff.patch -> must be kept.
  mkdir -p "$ft/tmp.legnew"
  echo '{}' > "$ft/tmp.legnew/pr.json"
  echo 'diff' > "$ft/tmp.legnew/diff.patch"
  for p in "$ft/tmp.legnew/pr.json" "$ft/tmp.legnew/diff.patch" "$ft/tmp.legnew"; do
    mins_ago 30 "$p"
  done

  # 8-10. Stale (>120m) unrelated tmp.* dirs (missing pr.json, diff.patch, or both) -> must be kept.
  mkdir -p "$ft/tmp.onlypr" "$ft/tmp.onlydf" "$ft/tmp.unrel1"
  echo '{}' > "$ft/tmp.onlypr/pr.json"
  echo 'diff' > "$ft/tmp.onlydf/diff.patch"
  echo 'hi' > "$ft/tmp.unrel1/notes.txt"
  for p in "$ft/tmp.onlypr/pr.json" "$ft/tmp.onlypr" \
    "$ft/tmp.onlydf/diff.patch" "$ft/tmp.onlydf" \
    "$ft/tmp.unrel1/notes.txt" "$ft/tmp.unrel1"; do
    mins_ago 180 "$p"
  done

  # 11. Symlink named pr-review.* pointing outside -> must never be removed or followed.
  ln -s "$d/outside/target" "$ft/pr-review.symlink"
  mins_ago 180 "$ft/pr-review.symlink"

  # 12. Stale tmp.* whose pr.json/diff.patch are symlinks -> must be kept.
  mkdir -p "$ft/tmp.symfake"
  ln -s "$d/outside/target/keep.txt" "$ft/tmp.symfake/pr.json"
  ln -s "$d/outside/target/keep.txt" "$ft/tmp.symfake/diff.patch"
  mins_ago 180 "$ft/tmp.symfake/pr.json"
  mins_ago 180 "$ft/tmp.symfake/diff.patch"
  mins_ago 180 "$ft/tmp.symfake"
}

run_daily() {
  rm -f "$d/state/"* "$d/round.log" "$d/round-detail.log"
  HOME="$d/home" TMPDIR="$ft/" PATH="$d/bin:$PATH" \
    WRAP_UP_ORCA_APP_BIN="$d/bin" WRAP_UP_EXTRA_BIN='' \
    WRAP_UP_STATE_DIR="$d/state" WRAP_UP_DAILY_LOG="$d/round.log" \
    WRAP_UP_LSOF="$d/bin/lsof" \
    AGENT_STATE_DIR="$d/no-agent-state" \
    WRAP_UP_LOW_DISK_GB=0 \
    WRAP_UP_SCHEDULED_LOAD_CMD='echo 0.1' WRAP_UP_SCHEDULED_CORES_CMD='echo 4' \
    bash "$root/script/wrap-up.sh" --daily "$@" > "$d/out" 2>&1 || true
}

# A1: --dry-run previews stale review dirs and deletes nothing.
setup_tmp_fixture
FAKE_LSOF_OPEN="$ft/pr-review.inuse1/pr.json" run_daily --dry-run
check 'dry-run lists stale pr-review.* dir' grep -Fq "scratch: would remove $ft/pr-review.old123" "$d/out"
check 'dry-run lists stale empty pr-review.* dir' grep -Fq "scratch: would remove $ft/pr-review.empty1" "$d/out"
check 'dry-run lists stale legacy tmp.* dir with pr.json + diff.patch' grep -Fq "scratch: would remove $ft/tmp.legold" "$d/out"
check 'dry-run does not list fresh pr-review.* dir' bash -c '! grep -Fq "$1" "$2"' _ "pr-review.fresh1" "$d/out"
check 'dry-run does not list unrelated tmp.* dir' bash -c '! grep -Fq "$1" "$2"' _ "tmp.unrel1" "$d/out"
check 'dry-run deletes nothing' test -d "$ft/pr-review.old123" -a -d "$ft/pr-review.empty1" -a -d "$ft/tmp.legold"

# A2: failing lsof fails closed and keeps all dirs.
FAKE_LSOF_FAIL=1 run_daily --apply
check 'failing lsof fails closed and keeps stale pr-review.* dir' test -d "$ft/pr-review.old123"
check 'failing lsof fails closed and keeps stale legacy tmp.* dir' test -d "$ft/tmp.legold"

# A3: --apply removes stale review dirs and preserves recent, in-use, unrelated, and symlinked dirs.
FAKE_LSOF_OPEN="$ft/pr-review.inuse1/pr.json" run_daily --apply
check 'apply removes stale pr-review.* dir' test ! -e "$ft/pr-review.old123"
check 'apply removes stale empty pr-review.* dir' test ! -e "$ft/pr-review.empty1"
check 'apply removes stale legacy tmp.* dir with pr.json + diff.patch' test ! -e "$ft/tmp.legold"
check 'apply keeps active (<120m) pr-review.* dir' test -d "$ft/pr-review.fresh1"
check 'apply keeps pr-review.* dir with recent child (<120m)' test -d "$ft/pr-review.mixed1"
check 'apply keeps in-use pr-review.* dir held open in lsof' test -d "$ft/pr-review.inuse1"
check 'apply keeps active (<120m) legacy tmp.* dir' test -d "$ft/tmp.legnew"
check 'apply keeps stale tmp.* dir with only pr.json' test -d "$ft/tmp.onlypr"
check 'apply keeps stale tmp.* dir with only diff.patch' test -d "$ft/tmp.onlydf"
check 'apply keeps stale unrelated tmp.* dir' test -d "$ft/tmp.unrel1"
check 'apply keeps pr-review.* symlink and outside target' test -L "$ft/pr-review.symlink" -a -f "$d/outside/target/keep.txt"
check 'apply keeps stale tmp.* dir with symlinked pr.json/diff.patch' test -d "$ft/tmp.symfake"

# ==============================================================================
# Part B: pr-review.sh remote SSH command uses pr-review. prefix and traps INT TERM HUP
# ==============================================================================
pr_dir="$tmp/pr"
mkdir -p "$pr_dir/bin" "$pr_dir/remote-home/dotfiles/bin" "$pr_dir/remote-tmp"
sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
echo "Review PR {{PR}}." > "$pr_dir/prompt.txt"
echo "script/foo.sh" > "$pr_dir/files"
printf 'diff --git a/script/foo.sh b/script/foo.sh\n--- a/script/foo.sh\n+++ b/script/foo.sh\n@@ -1 +1 @@\n-old\n+new\n' > "$pr_dir/diff-patch"
echo '[]' > "$pr_dir/issue-comments.json"

cat > "$pr_dir/bin/gh" <<'FAKE'
#!/usr/bin/env bash
case "$1" in
  repo) echo "fake/o" ;;
  pr)
    case "$2" in
      view)
        case "$*" in
          *"--json headRefOid,headRefName,state,title,body,labels,closingIssuesReferences,commits"*)
            body=$(printf '## Verification\n- `bash script/checks-local.sh` -> ok\n\nCloses #41\nBuilder: agent=claude model=sonnet\n')
            jq -nc --arg oid "$FAKE_HEAD" --arg body "$body" \
              '{headRefOid:$oid,headRefName:"feat-x",state:"OPEN",title:"fix",body:$body,labels:[],closingIssuesReferences:[{number:41}],commits:[]}'
            ;;
          *) echo "{}" ;;
        esac
        ;;
      diff)
        case "$*" in
          *name-only*) cat "$FAKE/files" ;;
          *) cat "$FAKE/diff-patch" ;;
        esac
        ;;
      comment) cp "${@: -1}" "$FAKE/posted" ;;
    esac
    ;;
  issue) echo '{"number":41,"title":"t","body":"## Acceptance\n- [ ] ok"}' ;;
  api)
    if [[ "$2" == "user" ]]; then
      echo "reviewer"
    elif [[ "$*" == *"/issues/"*"/comments"* ]]; then
      cat "$FAKE/issue-comments.json"
    elif [[ "$*" == *"/contents/.agents/head-checks.conf"* ]]; then
      echo "HTTP 404" >&2; exit 1
    elif [[ "$*" == *"/tarball/"* ]]; then
      tar -czf - -C "$FAKE/tarball-root" .
    elif [[ "$*" == *"/contents/"* ]]; then
      echo "content"
    elif [[ "$*" == *"/pulls/"*"/files"* ]]; then
      echo '[{"filename":"script/foo.sh","additions":1,"deletions":1,"changes":2}]'
    else
      echo '{}'
    fi
    ;;
esac
FAKE

cat > "$pr_dir/remote-gate" <<'FAKE'
#!/usr/bin/env bash
host=""
prev=""
for arg in "$@"; do
  [ "$prev" != --host ] || host=$arg
  prev=$arg
done
if [ "$host" = "remotea" ]; then
  printf '{"selected":{"provider":"antigravity","model":"gemini-4-neon-high","verdict":"allowed","headroom":80.0,"cli_args":["--model","gemini-4-neon-high"]}}\n'
  exit 0
fi
printf '{"selected":null}\n'
exit 3
FAKE

cat > "$pr_dir/remote-home/dotfiles/bin/agy" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$PWD" > "$FAKE/remote-rdir"
if [ -n "${FAKE_AGY_SLEEP:-}" ]; then
  echo "$$" > "$FAKE/remote-agy-pid"
  exec sleep 30
fi
printf 'Review: PASS\nRemote review ok.\n'
FAKE

cat > "$pr_dir/remote-ssh" <<'FAKE'
#!/usr/bin/env bash
# Capture the unescaped remote bash -c script and execute it inside our isolated remote-tmp.
cmd=${6:-}
case "$cmd" in
  *rdir=*)
    eval "set -- $cmd"
    printf '%s\n' "$3" > "$FAKE/captured-remote-cmd"
    HOME="$FAKE/remote-home" TMPDIR="$FAKE/remote-tmp/" "$@"
    ;;
  *)
    echo "ok"
    ;;
esac
FAKE
chmod +x "$pr_dir/bin/gh" "$pr_dir/remote-gate" "$pr_dir/remote-home/dotfiles/bin/agy" "$pr_dir/remote-ssh"

mkdir -p "$pr_dir/tarball-root/repo/script"
echo '#!/usr/bin/env bash' > "$pr_dir/tarball-root/repo/script/foo.sh"

# B1: Normal remote review uses pr-review.* prefix under TMPDIR and cleans up on EXIT.
rm -f "$pr_dir/posted" "$pr_dir/captured-remote-cmd" "$pr_dir/remote-rdir"
FAKE="$pr_dir" FAKE_HEAD="$sha" PATH="$pr_dir/bin:$PATH" GITHUB_REPOSITORY=fake/o \
  REVIEW_USAGE_GATE="$pr_dir/remote-gate" \
  REVIEW_PROMPT_FILE="$pr_dir/prompt.txt" \
  PR_REVIEW_SSH="$pr_dir/remote-ssh" \
  PR_REVIEW_REMOTE_HOSTS="remotea" \
  FLEET_WATCH_CONFIG=/nonexistent \
  AUTHOR_FAMILY=claude \
  bash "$root/script/pr-review.sh" 7 "$sha" >/dev/null 2>"$pr_dir/run.err" || { cat "$pr_dir/run.err" >&2; exit 1; }

captured=$(cat "$pr_dir/captured-remote-cmd")
seen_rdir=$(cat "$pr_dir/remote-rdir")
check 'pr-review remote command creates temp dir with pr-review. prefix' grep -Fq 'pr-review.XXXXXX' "$pr_dir/captured-remote-cmd"
check 'pr-review remote command traps INT TERM HUP' grep -Fq 'INT TERM HUP' "$pr_dir/captured-remote-cmd"
check 'remote review cwd uses pr-review.* prefix under remote TMPDIR' bash -c 'case "$1" in "$2"/pr-review.*) exit 0 ;; *) exit 1 ;; esac' _ "$seen_rdir" "$pr_dir/remote-tmp"
check 'remote review cleans up pr-review.* dir on normal EXIT' test ! -e "$seen_rdir"

# B2: Executing the captured remote command cleans up rdir when interrupted by INT, TERM, or HUP.
mkdir -p "$pr_dir/payload"
echo "prompt" > "$pr_dir/payload/.pr-review-prompt.txt"
tar -czf "$pr_dir/payload.tgz" -C "$pr_dir/payload" .

for sig in INT TERM HUP; do
  rm -f "$pr_dir/remote-rdir" "$pr_dir/remote-agy-pid"
  rm -rf "$pr_dir/remote-tmp"/pr-review.*
  # Restore default INT/TERM/HUP dispositions before exec (non-interactive & ignores SIGINT by POSIX).
  perl -e '$SIG{INT}="DEFAULT"; $SIG{TERM}="DEFAULT"; $SIG{HUP}="DEFAULT"; exec @ARGV' -- \
    env FAKE="$pr_dir" FAKE_AGY_SLEEP=1 HOME="$pr_dir/remote-home" TMPDIR="$pr_dir/remote-tmp/" \
    bash -c "$captured" < "$pr_dir/payload.tgz" >/dev/null 2>&1 &
  shell_pid=$!
  for _ in $(seq 1 50); do
    [ -s "$pr_dir/remote-agy-pid" ] && break
    sleep 0.1
  done
  agy_pid=$(cat "$pr_dir/remote-agy-pid" 2>/dev/null || true)
  sig_rdir=$(cat "$pr_dir/remote-rdir" 2>/dev/null || true)
  check "remote review on $sig creates pr-review.* dir" test -n "$sig_rdir" -a -d "$sig_rdir"
  # Simulate SSH session drop/termination delivering the signal to remote bash and its child.
  kill "-$sig" "$shell_pid" ${agy_pid:+"$agy_pid"} 2>/dev/null || true
  rc=0
  wait "$shell_pid" 2>/dev/null || rc=$?
  check "remote review on $sig exits non-zero" test "$rc" -ne 0
  check "remote review on $sig cleans up pr-review.* dir" test ! -e "$sig_rdir"
done

printf '%s tests passed; %s failed\n' "$passed" "$failed"
test "$failed" -eq 0
