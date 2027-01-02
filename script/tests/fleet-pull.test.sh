#!/usr/bin/env bash
# Tests for script/fleet-pull.sh and state-dir fast-forward in script/elon-startup.sh.
# shellcheck disable=SC1091,SC2015
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd -P)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
pull_script="$root/script/fleet-pull.sh"
elon_script="$root/script/elon-startup.sh"

pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# shellcheck source=lib/git-identity.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/git-identity.sh"
use_test_git_identity "$tmp"

make_repo() { # <workdir> <bare.git>
  rm -rf "$1" "$2"
  git init -q --bare -b main "$2"
  git init -q -b main "$1"
  git -C "$1" remote add origin "$2"
  echo init >"$1/file.txt"
  git -C "$1" add file.txt
  git -C "$1" commit -qm init
  git -C "$1" push -q -u origin main
}

advance_origin() { # <bare.git> [content]
  local w
  w=$(mktemp -d)
  git clone -q "$1" "$w"
  echo "${2:-more}" >>"$w/file.txt"
  git -C "$w" commit -qam advance
  git -C "$w" push -q origin main
  rm -rf "$w"
}

# 1. Reads fleet-pull.json from AGENT_STATE_DIR and fast-forwards AGENT_STATE_DIR itself + repos
state1="$tmp/state1"
state1_bare="$tmp/state1.git"
repo1="$tmp/repo1"
repo1_bare="$tmp/repo1.git"
make_repo "$state1" "$state1_bare"
make_repo "$repo1" "$repo1_bare"
cat >"$state1/fleet-pull.json" <<EOF
{"hosts":[],"repos":["$repo1"]}
EOF
git -C "$state1" add fleet-pull.json
git -C "$state1" commit -qm cfg
git -C "$state1" push -q origin main
advance_origin "$state1_bare" "state-advance"
advance_origin "$repo1_bare" "repo-advance"
state1_tip=$(git --git-dir="$state1_bare" rev-parse refs/heads/main)
repo1_tip=$(git --git-dir="$repo1_bare" rev-parse refs/heads/main)

set +e
out=$(env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
[ "$ec" -eq 0 ] && ok "clean pull via state_dir/fleet-pull.json exits 0" || bad "clean pull exit $ec: $out"
[ "$(git -C "$state1" rev-parse HEAD)" = "$state1_tip" ] && ok "state_dir itself fast-forwarded" || bad "state_dir not fast-forwarded"
[ "$(git -C "$repo1" rev-parse HEAD)" = "$repo1_tip" ] && ok "configured repo fast-forwarded" || bad "repo1 not fast-forwarded"

# 2. Reads fleet-config.json from AGENT_STATE_DIR when fleet-pull.json is absent
state2="$tmp/state2"
state2_bare="$tmp/state2.git"
repo2="$tmp/repo2"
repo2_bare="$tmp/repo2.git"
make_repo "$state2" "$state2_bare"
make_repo "$repo2" "$repo2_bare"
cat >"$state2/fleet-config.json" <<EOF
{"hosts":[],"repos":["$repo2"]}
EOF
git -C "$state2" add fleet-config.json
git -C "$state2" commit -qm cfg2
git -C "$state2" push -q origin main
advance_origin "$repo2_bare" "repo2-advance"
repo2_tip=$(git --git-dir="$repo2_bare" rev-parse refs/heads/main)

set +e
out=$(env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state2" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
[ "$ec" -eq 0 ] && [ "$(git -C "$repo2" rev-parse HEAD)" = "$repo2_tip" ] \
  && ok "fleet-config.json in AGENT_STATE_DIR used when fleet-pull.json absent" \
  || bad "fleet-config.json fallback failed (ec=$ec): $out"

# 3. Dirty main checkout is rescued to ~/.local/state/agent-team/agent-state-untracked-<date>/<repo>/ and reset cleanly to origin/main, keeping gitignored files untouched (#3153)
test_home="$tmp/test-home"
mkdir -p "$test_home"
today_str=$(date +%Y-%m-%d)
printf 'fileServer/\nignored.env\n' >"$repo1/.gitignore"
git -C "$repo1" add .gitignore
git -C "$repo1" commit -qm add_gitignore
git -C "$repo1" push -q origin main
advance_origin "$repo1_bare" "dirty-advance-3"
repo1_tip=$(git --git-dir="$repo1_bare" rev-parse refs/heads/main)
mkdir -p "$repo1/fileServer"
echo "asset-data" >"$repo1/fileServer/asset.png"
echo "secret=1" >"$repo1/ignored.env"
echo uncommitted >>"$repo1/file.txt"
echo scratch >"$repo1/scratch.txt"
set +e
out=$(HOME="$test_home" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
rescue3="$test_home/.local/state/agent-team/agent-state-untracked-$today_str/repo1"
if [ "$ec" -eq 0 ] \
  && [ "$(git -C "$repo1" rev-parse HEAD)" = "$repo1_tip" ] \
  && [ -z "$(git -C "$repo1" status --porcelain)" ] \
  && [ -f "$rescue3/tracked.patch" ] && grep -q "uncommitted" "$rescue3/tracked.patch" \
  && [ -f "$rescue3/untracked/scratch.txt" ] && grep -q "scratch" "$rescue3/untracked/scratch.txt" \
  && [ ! -e "$repo1/scratch.txt" ] \
  && [ -f "$repo1/fileServer/asset.png" ] && [ "$(cat "$repo1/fileServer/asset.png")" = "asset-data" ] \
  && [ -f "$repo1/ignored.env" ] && [ "$(cat "$repo1/ignored.env")" = "secret=1" ]; then
  ok "dirty main checkout rescues diff + untracked files, resets to origin/main, and preserves gitignored files"
else
  bad "dirty main rescue+reset failed (ec=$ec): $out"
fi

# 3a. Staged, unstaged, staged-then-deleted, and nested untracked files are rescued; empty parent dirs pruned; second same-day rescue does not overwrite first
echo staged-only >"$repo1/staged.txt"
git -C "$repo1" add staged.txt
echo staged-then-deleted >"$repo1/staged_del.txt"
git -C "$repo1" add staged_del.txt
rm -f "$repo1/staged_del.txt"
echo unstaged-edit >>"$repo1/file.txt"
mkdir -p "$repo1/tmp/nested"
echo nested-note >"$repo1/tmp/nested/note.txt"
advance_origin "$repo1_bare" "dirty-advance-3a"
repo1_tip=$(git --git-dir="$repo1_bare" rev-parse refs/heads/main)
set +e
out=$(HOME="$test_home" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
rescue3a=$(sed -n 's/^fix  local .* (rescued to \(.*\))$/\1/p' <<<"$out" | tail -n 1)
if [ "$ec" -eq 0 ] \
  && [ "$(git -C "$repo1" rev-parse HEAD)" = "$repo1_tip" ] \
  && [ -z "$(git -C "$repo1" status --porcelain)" ] \
  && [ -n "$rescue3a" ] && [ "$rescue3a" != "$rescue3" ] \
  && [ -f "$rescue3/tracked.patch" ] \
  && [ -f "$rescue3a/tracked.patch" ] && grep -q "unstaged-edit" "$rescue3a/tracked.patch" \
  && [ -f "$rescue3a/staged.patch" ] && grep -q "staged-then-deleted" "$rescue3a/staged.patch" \
  && [ -f "$rescue3a/untracked/tmp/nested/note.txt" ] \
  && [ ! -e "$repo1/tmp" ] \
  && [ -f "$repo1/fileServer/asset.png" ]; then
  ok "staged, unstaged, staged-then-deleted, and nested untracked files are rescued without overwriting prior same-day rescue"
else
  bad "second rescue / staged-then-deleted / empty-parent prune failed (ec=$ec rescue3a=$rescue3a): $out"
fi

# 3b. Untracked non-ignored file alone is rescued and cleaned; an untracked nested git repo is left untouched
echo scratch-only >"$repo1/untracked.tmp"
mkdir -p "$repo1/nested-repo"
git init -q -b main "$repo1/nested-repo"
echo nested-content >"$repo1/nested-repo/inside.txt"
set +e
out=$(HOME="$test_home" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] && [ ! -e "$repo1/untracked.tmp" ] && [ -f "$repo1/nested-repo/inside.txt" ] \
  && ! grep -qi "dirty" <<<"$out"; then
  ok "untracked file alone is rescued and cleaned while untracked nested git repo is untouched"
else
  bad "untracked file / nested git repo handling failed (ec=$ec): $out"
fi
rm -rf "$repo1/nested-repo"

# 3c. Negative: dirty checkout held open by another process fails closed without losing data
echo held-edit >>"$repo1/file.txt"
echo held-untracked >"$repo1/held.tmp"
advance_origin "$repo1_bare" "held-open-advance"
head_before=$(git -C "$repo1" rev-parse HEAD)
(cd "$repo1" && exec sleep 30) &
holder_pid=$!
sleep 0.2
set +e
out=$(HOME="$test_home" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
kill "$holder_pid" 2>/dev/null || true
wait "$holder_pid" 2>/dev/null || true
if [ "$ec" -ne 0 ] && grep -qF "fail local $repo1 (held open)" <<<"$out" \
  && [ "$(git -C "$repo1" rev-parse HEAD)" = "$head_before" ] \
  && grep -q "held-edit" "$repo1/file.txt" && [ -f "$repo1/held.tmp" ]; then
  ok "dirty checkout held open fails closed without losing edits or untracked files"
else
  bad "held-open dirty checkout should fail closed (ec=$ec): $out"
fi

# 3d. Negative: missing or failing lsof with an unusable proc folder fails closed without losing data
bad_lsof="$tmp/bad-lsof"
printf '#!/usr/bin/env bash\nexit 1\n' >"$bad_lsof"
chmod +x "$bad_lsof"
set +e
out_miss=$(HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" FLEET_PULL_PROC_ROOT="$tmp/no-such-proc" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec_miss=$?
out_fail=$(HOME="$test_home" FLEET_PULL_LSOF="$bad_lsof" FLEET_PULL_PROC_ROOT="$tmp/no-such-proc" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec_fail=$?
set -e
if [ "$ec_miss" -ne 0 ] && [ "$ec_fail" -ne 0 ] \
  && grep -q "lsof" <<<"$out_miss" && grep -q "/proc" <<<"$out_miss" \
  && grep -q "lsof" <<<"$out_fail" && grep -q "/proc" <<<"$out_fail" \
  && grep -q "held-edit" "$repo1/file.txt" && [ -f "$repo1/held.tmp" ]; then
  ok "missing or failing lsof fails closed without losing data"
else
  bad "missing/failing lsof should fail closed naming lsof and /proc (ec=$ec_miss/$ec_fail): $out_miss / $out_fail"
fi

# 3e. Negative: blocked rescue path fails closed without losing data
blocked_rescue="$tmp/blocked-rescue-file"
: >"$blocked_rescue"
set +e
out=$(HOME="$test_home" FLEET_PULL_RESCUE_DIR="$blocked_rescue" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -ne 0 ] && grep -q "rescue failed" <<<"$out" \
  && [ "$(git -C "$repo1" rev-parse HEAD)" = "$head_before" ] \
  && grep -q "held-edit" "$repo1/file.txt" && [ -f "$repo1/held.tmp" ]; then
  ok "blocked rescue path fails closed without losing data"
else
  bad "blocked rescue path should fail closed (ec=$ec): $out"
fi
git -C "$repo1" checkout -q -- file.txt
rm -f "$repo1/held.tmp"
git -C "$repo1" merge -q --ff-only origin/main

# 3f. Negative: diverged dirty checkout fails closed without losing local commit or uncommitted edit
echo local_diverge_dirty >>"$repo1/file.txt"
git -C "$repo1" commit -qam local_diverge_dirty
echo uncommitted_on_diverge >>"$repo1/file.txt"
advance_origin "$repo1_bare" "remote_diverge_dirty"
div_head=$(git -C "$repo1" rev-parse HEAD)
set +e
out=$(HOME="$test_home" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -ne 0 ] && grep -Eqi "diverged|not fast-forward" <<<"$out" \
  && [ "$(git -C "$repo1" rev-parse HEAD)" = "$div_head" ] \
  && grep -q "uncommitted_on_diverge" "$repo1/file.txt"; then
  ok "diverged dirty checkout fails closed keeping local commit and uncommitted edit"
else
  bad "diverged dirty checkout should fail closed (ec=$ec): $out"
fi
git -C "$repo1" reset -q --hard origin/main

# 3g. Intersection (a): uncommitted removal of a .gitignore rule preserves ignored files while removing ordinary untracked files
: >"$repo1/.gitignore"
echo scratch-3g >"$repo1/scratch-3g.txt"
set +e
out=$(HOME="$test_home" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] \
  && [ -z "$(git -C "$repo1" status --porcelain)" ] \
  && [ -f "$repo1/fileServer/asset.png" ] && [ "$(cat "$repo1/fileServer/asset.png")" = "asset-data" ] \
  && [ -f "$repo1/ignored.env" ] && [ "$(cat "$repo1/ignored.env")" = "secret=1" ] \
  && [ ! -e "$repo1/scratch-3g.txt" ]; then
  ok "uncommitted removal of .gitignore rule preserves gitignored files and cleans ordinary untracked files"
else
  bad "uncommitted .gitignore rule removal failed (ec=$ec): $out"
fi

# 3h. Intersection (b): upstream removal of a .gitignore rule preserves previously-gitignored files while cleaning ordinary untracked files
w_ig=$(mktemp -d)
git clone -q "$repo1_bare" "$w_ig"
printf 'ignored.env\n' >"$w_ig/.gitignore"
git -C "$w_ig" commit -qam remove_fileserver_ignore
git -C "$w_ig" push -q origin main
rm -rf "$w_ig"
repo1_tip=$(git --git-dir="$repo1_bare" rev-parse refs/heads/main)
echo dirty-3h >>"$repo1/file.txt"
echo scratch-3h >"$repo1/scratch-3h.txt"
set +e
out=$(HOME="$test_home" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] \
  && [ "$(git -C "$repo1" rev-parse HEAD)" = "$repo1_tip" ] \
  && [ -f "$repo1/fileServer/asset.png" ] && [ "$(cat "$repo1/fileServer/asset.png")" = "asset-data" ] \
  && [ -f "$repo1/ignored.env" ] \
  && [ ! -e "$repo1/scratch-3h.txt" ]; then
  ok "upstream removal of .gitignore rule preserves previously-gitignored files and cleans ordinary untracked files"
else
  bad "upstream .gitignore rule removal failed (ec=$ec): $out"
fi
# Restore fileServer/ ignore rule for subsequent tests
printf 'fileServer/\nignored.env\n' >"$repo1/.gitignore"
git -C "$repo1" commit -qam restore_fileserver_ignore
git -C "$repo1" push -q origin main

# 3i. Intersection (c): uncommitted addition of a .gitignore rule preserves those files
mkdir -p "$repo1/local-data"
echo keep-local >"$repo1/local-data/keep.bin"
echo "local-data/" >>"$repo1/.gitignore"
set +e
out=$(HOME="$test_home" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -f "$repo1/local-data/keep.bin" ] && [ "$(cat "$repo1/local-data/keep.bin")" = "keep-local" ]; then
  ok "uncommitted addition of .gitignore rule preserves files ignored before reset"
else
  bad "uncommitted .gitignore addition deleted local-data (ec=$ec): $out"
fi
rm -rf "$repo1/local-data"

# 3j. Dirty agent-state reset preserves untracked usage-gate-pauses.json and .sync-ok while rescuing tracked edits and cleaning scratch files
printf '{"pauses":[{"provider":"grok","until":"2099-01-01","reason":"owner"}]}\n' >"$state1/usage-gate-pauses.json"
touch "$state1/.sync-ok"
echo dirty-state >>"$state1/file.txt"
echo state-junk >"$state1/state-junk.tmp"
advance_origin "$state1_bare" "state-dirty-advance"
state1_tip=$(git --git-dir="$state1_bare" rev-parse refs/heads/main)
set +e
out=$(HOME="$test_home" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] \
  && [ "$(git -C "$state1" rev-parse HEAD)" = "$state1_tip" ] \
  && [ -f "$state1/usage-gate-pauses.json" ] && grep -q '"provider":"grok"' "$state1/usage-gate-pauses.json" \
  && [ -f "$state1/.sync-ok" ] \
  && [ ! -e "$state1/state-junk.tmp" ]; then
  ok "dirty agent-state reset preserves usage-gate-pauses.json and .sync-ok while cleaning stray untracked files"
else
  bad "dirty agent-state reset failed or removed pause file (ec=$ec): $out"
fi
# Clean agent-state holding only usage-gate-pauses.json + .sync-ok fast-forwards without triggering rescue
advance_origin "$state1_bare" "state-clean-with-pause"
state1_tip=$(git --git-dir="$state1_bare" rev-parse refs/heads/main)
set +e
out=$(HOME="$test_home" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] && [ "$(git -C "$state1" rev-parse HEAD)" = "$state1_tip" ] \
  && ! grep -q "rescued to" <<<"$out" \
  && [ -f "$state1/usage-gate-pauses.json" ]; then
  ok "clean agent-state with only usage-gate-pauses.json fast-forwards without triggering rescue"
else
  bad "clean agent-state with pause file triggered unexpected rescue (ec=$ec): $out"
fi
rm -f "$state1/usage-gate-pauses.json" "$state1/.sync-ok"

# 3k. Negative: ignored file colliding with origin/main (direct rename onto ignored path, and ignored file blocking child path) fails closed
col_repo="$tmp/repo-collision"
col_bare="$tmp/repo-collision.git"
make_repo "$col_repo" "$col_bare"
printf 'ignored.env\nblocked-leaf\n' >"$col_repo/.gitignore"
echo original >"$col_repo/rename-src.txt"
git -C "$col_repo" add .gitignore rename-src.txt
git -C "$col_repo" commit -qm seed_col
git -C "$col_repo" push -q origin main
w_col=$(mktemp -d)
git clone -q "$col_bare" "$w_col"
git -C "$w_col" mv rename-src.txt ignored.env
git -C "$w_col" commit -qm rename_onto_ignored
git -C "$w_col" push -q origin main
rm -rf "$w_col"
echo "local-secret" >"$col_repo/ignored.env"
echo "dirty-edit" >>"$col_repo/file.txt"
col_state="$tmp/state-col"
mkdir -p "$col_state"
printf '{"hosts":[],"repos":["%s"]}\n' "$col_repo" >"$col_state/fleet-pull.json"
set +e
out=$(HOME="$test_home" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$col_state" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -ne 0 ] && grep -q "collides" <<<"$out" \
  && [ "$(cat "$col_repo/ignored.env")" = "local-secret" ]; then
  ok "rename in origin/main onto local gitignored file fails closed without overwriting it"
else
  bad "rename onto ignored file should fail closed (ec=$ec): $out"
fi

# Ancestor file collision: origin/main adds blocked-leaf/child.txt where blocked-leaf is an ignored regular file
col2_repo="$tmp/repo-collision2"
col2_bare="$tmp/repo-collision2.git"
make_repo "$col2_repo" "$col2_bare"
printf 'blocked-leaf\n' >"$col2_repo/.gitignore"
git -C "$col2_repo" add .gitignore
git -C "$col2_repo" commit -qm seed_col2
git -C "$col2_repo" push -q origin main
w_col2=$(mktemp -d)
git clone -q "$col2_bare" "$w_col2"
mkdir -p "$w_col2/blocked-leaf"
echo child >"$w_col2/blocked-leaf/child.txt"
git -C "$w_col2" add -f blocked-leaf/child.txt
git -C "$w_col2" commit -qm add_under_ignored_leaf
git -C "$w_col2" push -q origin main
rm -rf "$w_col2"
echo "local-leaf" >"$col2_repo/blocked-leaf"
echo "dirty-edit" >>"$col2_repo/file.txt"
printf '{"hosts":[],"repos":["%s"]}\n' "$col2_repo" >"$col_state/fleet-pull.json"
set +e
out=$(HOME="$test_home" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$col_state" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -ne 0 ] && grep -q "collides" <<<"$out" \
  && [ -f "$col2_repo/blocked-leaf" ] && [ "$(cat "$col2_repo/blocked-leaf")" = "local-leaf" ]; then
  ok "origin/main adding child under local gitignored regular file fails closed without overwriting it"
else
  bad "ancestor ignored file collision should fail closed (ec=$ec): $out"
fi

# 3l. /proc fallback: lsof missing and idle proc folder rescues local changes and updates checkout (#3472)
real_repo1=$(cd "$repo1" && pwd -P)
elsewhere_dir="$tmp/proc-elsewhere"
mkdir -p "$elsewhere_dir"
real_elsewhere=$(cd "$elsewhere_dir" && pwd -P)
proc_idle="$tmp/proc-idle"
mkdir -p "$proc_idle/123/fd"
ln -s "$real_elsewhere" "$proc_idle/123/cwd"
ln -s / "$proc_idle/123/root"
ln -s "$real_elsewhere/other.txt" "$proc_idle/123/fd/0"

echo proc-idle-edit >>"$repo1/file.txt"
echo proc-idle-untracked >"$repo1/proc-idle.tmp"
advance_origin "$repo1_bare" "proc-idle-advance"
repo1_tip=$(git --git-dir="$repo1_bare" rev-parse refs/heads/main)
set +e
out=$(HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" FLEET_PULL_PROC_ROOT="$proc_idle" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
rescue_proc=$(sed -n 's/^fix  local .* (rescued to \(.*\))$/\1/p' <<<"$out" | tail -n 1)
if [ "$ec" -eq 0 ] \
  && [ "$(git -C "$repo1" rev-parse HEAD)" = "$repo1_tip" ] \
  && [ -z "$(git -C "$repo1" status --porcelain)" ] \
  && [ ! -e "$repo1/proc-idle.tmp" ] \
  && [ -n "$rescue_proc" ] && [ -f "$rescue_proc/tracked.patch" ] \
  && grep -q "proc-idle-edit" "$rescue_proc/tracked.patch" \
  && [ -f "$rescue_proc/untracked/proc-idle.tmp" ]; then
  ok "proc fallback rescues and updates dirty checkout when lsof is missing and proc is idle"
else
  bad "proc fallback with missing lsof and idle proc failed (ec=$ec): $out"
fi

# 3m. /proc fallback: failing lsof falls back to proc and rescues/updates dirty checkout
echo proc-fail-lsof-edit >>"$repo1/file.txt"
echo proc-fail-lsof-tmp >"$repo1/proc-fail-lsof.tmp"
advance_origin "$repo1_bare" "proc-fail-lsof-advance"
repo1_tip=$(git --git-dir="$repo1_bare" rev-parse refs/heads/main)
set +e
out=$(HOME="$test_home" FLEET_PULL_LSOF="$bad_lsof" FLEET_PULL_PROC_ROOT="$proc_idle" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] \
  && [ "$(git -C "$repo1" rev-parse HEAD)" = "$repo1_tip" ] \
  && [ -z "$(git -C "$repo1" status --porcelain)" ] \
  && [ ! -e "$repo1/proc-fail-lsof.tmp" ]; then
  ok "proc fallback rescues and updates dirty checkout when lsof fails"
else
  bad "proc fallback with failing lsof failed (ec=$ec): $out"
fi

# 3n. Negative: /proc fallback detects cwd, root, open fd, and (deleted) holders and keeps every local change
echo proc-held-edit >>"$repo1/file.txt"
echo proc-held-untracked >"$repo1/proc-held.tmp"
advance_origin "$repo1_bare" "proc-held-advance"
head_before=$(git -C "$repo1" rev-parse HEAD)
held_cases=(
  "cwd:$real_repo1"
  "cwd:$real_repo1/nested"
  "cwd:$real_repo1 (deleted)"
  "root:$real_repo1"
  "fd/0:$real_repo1/file.txt"
  "fd/0:$real_repo1/file.txt (deleted)"
)
held_all_ok=1
for hc in "${held_cases[@]}"; do
  h_link=${hc%%:*}
  h_dest=${hc#*:}
  proc_held="$tmp/proc-held-case"
  rm -rf "$proc_held"
  mkdir -p "$proc_held/123/fd"
  ln -s "$real_elsewhere" "$proc_held/123/cwd"
  ln -s / "$proc_held/123/root"
  ln -s "$real_elsewhere/other.txt" "$proc_held/123/fd/0"
  rm -f "$proc_held/123/$h_link"
  ln -s "$h_dest" "$proc_held/123/$h_link"
  set +e
  out=$(HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" FLEET_PULL_PROC_ROOT="$proc_held" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
  ec=$?
  set -e
  if [ "$ec" -eq 0 ] || ! grep -qF "fail local $repo1 (held open)" <<<"$out" \
    || [ "$(git -C "$repo1" rev-parse HEAD)" != "$head_before" ] \
    || ! grep -q "proc-held-edit" "$repo1/file.txt" || [ ! -f "$repo1/proc-held.tmp" ]; then
    bad "proc holder $h_link -> $h_dest should report held open and keep changes (ec=$ec): $out"
    held_all_ok=0
  fi
done
[ "$held_all_ok" -eq 1 ] && ok "proc fallback detects cwd, root, open file, and deleted holders and keeps local changes"

# 3o. Negative: missing, unreadable, or empty proc folder fails closed, names both checks, and keeps local changes
unreadable_proc="$tmp/proc-unreadable"
empty_proc="$tmp/proc-empty"
mkdir -p "$unreadable_proc" "$empty_proc"
chmod 000 "$unreadable_proc"
proc_bad_ok=1
for bad_proc in "$tmp/proc-missing" "$unreadable_proc" "$empty_proc"; do
  set +e
  out=$(HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" FLEET_PULL_PROC_ROOT="$bad_proc" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
  ec=$?
  set -e
  if [ "$ec" -eq 0 ] || ! grep -q "open-file check failed" <<<"$out" \
    || ! grep -q "lsof" <<<"$out" || ! grep -q "/proc" <<<"$out" \
    || [ "$(git -C "$repo1" rev-parse HEAD)" != "$head_before" ] \
    || ! grep -q "proc-held-edit" "$repo1/file.txt" || [ ! -f "$repo1/proc-held.tmp" ]; then
    bad "unusable proc dir $bad_proc should fail closed naming both checks (ec=$ec): $out"
    proc_bad_ok=0
  fi
done
chmod 700 "$unreadable_proc"
[ "$proc_bad_ok" -eq 1 ] && ok "missing, unreadable, or empty proc folder fails closed naming lsof and /proc"

# 3p. Negative: sibling prefix folder (repo-old next to repo) does not count as held
proc_sib="$tmp/proc-sibling"
mkdir -p "$proc_sib/123/fd"
ln -s "${real_repo1}-old" "$proc_sib/123/cwd"
ln -s / "$proc_sib/123/root"
ln -s "${real_repo1}-old/file.txt" "$proc_sib/123/fd/0"
ln -s "${real_repo1}-old (deleted)" "$proc_sib/123/fd/1"
repo1_tip=$(git --git-dir="$repo1_bare" rev-parse refs/heads/main)
set +e
out=$(HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" FLEET_PULL_PROC_ROOT="$proc_sib" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] && [ "$(git -C "$repo1" rev-parse HEAD)" = "$repo1_tip" ] \
  && [ -z "$(git -C "$repo1" status --porcelain)" ]; then
  ok "proc fallback ignores sibling prefix folder such as repo-old"
else
  bad "proc fallback falsely matched sibling prefix folder (ec=$ec): $out"
fi

# 3q. Exclusions: lock file, parent process, and self process do not count as held
# 3q-1: lock file excluded, while another open fd on the same pid still counts as held
proc_lock="$tmp/proc-lock"
mkdir -p "$proc_lock/123/fd"
ln -s "$real_elsewhere" "$proc_lock/123/cwd"
ln -s / "$proc_lock/123/root"
ln -s "$real_repo1/.git/fleet-pull.lock" "$proc_lock/123/fd/9"
echo proc-lock-edit >>"$repo1/file.txt"
advance_origin "$repo1_bare" "proc-lock-advance"
repo1_tip=$(git --git-dir="$repo1_bare" rev-parse refs/heads/main)
set +e
out=$(HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" FLEET_PULL_PROC_ROOT="$proc_lock" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] && [ "$(git -C "$repo1" rev-parse HEAD)" = "$repo1_tip" ]; then
  ok "proc fallback excludes .git/fleet-pull.lock"
else
  bad "proc fallback should exclude .git/fleet-pull.lock (ec=$ec): $out"
fi

ln -s "$real_repo1/file.txt" "$proc_lock/123/fd/10"
echo proc-lock-plus-fd >>"$repo1/file.txt"
set +e
out=$(HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" FLEET_PULL_PROC_ROOT="$proc_lock" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -ne 0 ] && grep -qF "fail local $repo1 (held open)" <<<"$out"; then
  ok "proc fallback still reports held when a pid holds both lock file and another checkout file"
else
  bad "proc fallback should report held when pid also holds checkout file (ec=$ec): $out"
fi
git -C "$repo1" checkout -q -- file.txt

# 3q-2: parent process excluded
proc_parent="$tmp/proc-parent"
mkdir -p "$proc_parent/123/fd"
ln -s "$real_elsewhere" "$proc_parent/123/cwd"
ln -s / "$proc_parent/123/root"
ln -s "$real_elsewhere/other.txt" "$proc_parent/123/fd/0"
echo proc-parent-edit >>"$repo1/file.txt"
advance_origin "$repo1_bare" "proc-parent-advance"
repo1_tip=$(git --git-dir="$repo1_bare" rev-parse refs/heads/main)
set +e
out=$(
  p=$(exec sh -c 'echo $PPID')
  mkdir -p "$proc_parent/$p/fd"
  ln -s "$real_repo1" "$proc_parent/$p/cwd"
  ln -s / "$proc_parent/$p/root"
  ln -s "$real_repo1/file.txt" "$proc_parent/$p/fd/0"
  exec env -u FLEET_PULL_CONFIG HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" FLEET_PULL_PROC_ROOT="$proc_parent" AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1
)
ec=$?
set -e
if [ "$ec" -eq 0 ] && [ "$(git -C "$repo1" rev-parse HEAD)" = "$repo1_tip" ]; then
  ok "proc fallback excludes parent fleet-pull process"
else
  bad "proc fallback should exclude parent process (ec=$ec): $out"
fi

# 3q-3: self process (remote bash $$) excluded
proc_self="$tmp/proc-self"
mkdir -p "$proc_self/123/fd"
ln -s "$real_elsewhere" "$proc_self/123/cwd"
ln -s / "$proc_self/123/root"
ln -s "$real_elsewhere/other.txt" "$proc_self/123/fd/0"
self_lsof="$tmp/self-lsof"
cat >"$self_lsof" <<EOS
#!/usr/bin/env bash
cur=\$PPID
while :; do
  gp=\$(ps -o ppid= -p "\$cur" | tr -d '[:space:]')
  [ "\$gp" = "\$TEST_FLEET_PULL_PARENT" ] && break
  [ -n "\$gp" ] && [ "\$gp" != 0 ] && [ "\$gp" != 1 ] || break
  cur=\$gp
done
mkdir -p "$proc_self/\$cur/fd"
ln -sfn "$real_repo1" "$proc_self/\$cur/cwd"
ln -sfn / "$proc_self/\$cur/root"
ln -sfn "$real_repo1/file.txt" "$proc_self/\$cur/fd/0"
printf '%s\n' "\$cur" >"$tmp/self-pid"
exit 1
EOS
chmod +x "$self_lsof"
echo proc-self-edit >>"$repo1/file.txt"
advance_origin "$repo1_bare" "proc-self-advance"
repo1_tip=$(git --git-dir="$repo1_bare" rev-parse refs/heads/main)
rm -f "$tmp/self-pid" "$tmp/self-parent-pid"
set +e
out=$(
  p=$(exec sh -c 'echo $PPID')
  printf '%s\n' "$p" >"$tmp/self-parent-pid"
  exec env -u FLEET_PULL_CONFIG TEST_FLEET_PULL_PARENT="$p" HOME="$test_home" FLEET_PULL_LSOF="$self_lsof" FLEET_PULL_PROC_ROOT="$proc_self" AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1
)
ec=$?
set -e
self_pid=$(cat "$tmp/self-pid" 2>/dev/null || true)
self_parent=$(cat "$tmp/self-parent-pid" 2>/dev/null || true)
if [ "$ec" -eq 0 ] && [ "$(git -C "$repo1" rev-parse HEAD)" = "$repo1_tip" ] \
  && [ -n "$self_pid" ] && [ "$self_pid" != "$self_parent" ] && [ -d "$proc_self/$self_pid" ]; then
  ok "proc fallback excludes script own process"
else
  bad "proc fallback should exclude script own process (ec=$ec self=$self_pid parent=$self_parent): $out"
fi

# 3r. /proc error handling: other-uid, own-uid permission denied, and vanished pid are skipped; unexpected I/O error fails closed
proc_err="$tmp/proc-err"
mkdir -p "$proc_err/123/fd" "$proc_err/456/fd" "$proc_err/789/fd"
ln -s "$real_elsewhere" "$proc_err/123/cwd"
ln -s / "$proc_err/123/root"
ln -s "$real_elsewhere/other.txt" "$proc_err/123/fd/0"
chmod 000 "$proc_err/456/fd"
ln -s "$real_elsewhere" "$proc_err/789/cwd"
ln -s / "$proc_err/789/root"
ln -s "$real_elsewhere/other.txt" "$proc_err/789/fd/0"

proc_err_bin="$tmp/proc-err-bin"
mkdir -p "$proc_err_bin"
real_stat=$(command -v stat)
real_find=$(command -v find)
real_readlink=$(command -v readlink)
cat >"$proc_err_bin/stat" <<EOS
#!/usr/bin/env bash
case "\$*" in
  *"$proc_err/789")
    if [ "\${FAKE_PROC_MODE:-}" = vanished ]; then
      echo "stat: $proc_err/789: No such file or directory" >&2
      exit 1
    fi ;;
  *"$proc_err/456")
    case "\$*" in
      '-c %u -- '*|'-f %u '*) echo "\$(( \$(id -u) + 1 ))"; exit 0 ;;
    esac ;;
esac
exec "$real_stat" "\$@"
EOS
cat >"$proc_err_bin/find" <<EOS
#!/usr/bin/env bash
if [ "\$1" = "$proc_err/789/fd" ]; then
  case "\${FAKE_PROC_MODE:-}" in
    fd-denied) echo "find: \$1: Permission denied" >&2; exit 1 ;;
    fd-error) echo "find: \$1: Input/output error" >&2; exit 1 ;;
  esac
fi
exec "$real_find" "\$@"
EOS
cat >"$proc_err_bin/readlink" <<EOS
#!/usr/bin/env bash
for link; do
  case "\$link" in
    "$proc_err/789/"*)
      case "\${FAKE_PROC_MODE:-}" in
        "\${link##*/}-denied") echo "readlink: \$link: Permission denied" >&2; exit 1 ;;
        "\${link##*/}-vanished") echo "readlink: \$link: No such file or directory" >&2; exit 1 ;;
        "\${link##*/}-error") echo "readlink: \$link: Input/output error" >&2; exit 1 ;;
      esac ;;
  esac
done
exec "$real_readlink" "\$@"
EOS
chmod +x "$proc_err_bin/stat" "$proc_err_bin/find" "$proc_err_bin/readlink"

proc_skip_ok=1
for pmode in vanished fd-denied cwd-denied 0-denied 0-vanished; do
  echo "proc-skip-$pmode" >>"$repo1/file.txt"
  advance_origin "$repo1_bare" "proc-skip-$pmode"
  repo1_tip=$(git --git-dir="$repo1_bare" rev-parse refs/heads/main)
  set +e
  out=$(PATH="$proc_err_bin:$PATH" FAKE_PROC_MODE="$pmode" HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" FLEET_PULL_PROC_ROOT="$proc_err" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
  ec=$?
  set -e
  if [ "$ec" -ne 0 ] || [ "$(git -C "$repo1" rev-parse HEAD)" != "$repo1_tip" ]; then
    bad "proc mode $pmode should be skipped and allow update (ec=$ec): $out"
    proc_skip_ok=0
  fi
done
[ "$proc_skip_ok" -eq 1 ] && ok "proc fallback skips other-uid, own-uid permission denied, and vanished pid errors"

# A vanished fd/0 must not skip checking fd/1 of the same live process
ln -s "$real_repo1/file.txt" "$proc_err/789/fd/1"
echo proc-vanished-fd-check >>"$repo1/file.txt"
set +e
out=$(PATH="$proc_err_bin:$PATH" FAKE_PROC_MODE=0-vanished HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" FLEET_PULL_PROC_ROOT="$proc_err" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -ne 0 ] && grep -qF "fail local $repo1 (held open)" <<<"$out"; then
  ok "proc fallback keeps scanning remaining fds of a live pid after one fd vanishes"
else
  bad "proc fallback missed fd/1 after fd/0 vanished (ec=$ec): $out"
fi
rm -f "$proc_err/789/fd/1"

proc_err_ok=1
for pmode in fd-error cwd-error 0-error; do
  set +e
  out=$(PATH="$proc_err_bin:$PATH" FAKE_PROC_MODE="$pmode" HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" FLEET_PULL_PROC_ROOT="$proc_err" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
  ec=$?
  set -e
  if [ "$ec" -eq 0 ] || ! grep -q "open-file check failed" <<<"$out" \
    || ! grep -q "lsof" <<<"$out" || ! grep -q "/proc" <<<"$out" \
    || ! grep -q "proc-vanished-fd-check" "$repo1/file.txt"; then
    bad "proc mode $pmode should fail closed naming both checks (ec=$ec): $out"
    proc_err_ok=0
  fi
done
[ "$proc_err_ok" -eq 1 ] && ok "proc fallback fails closed on unexpected I/O errors naming lsof and /proc"
chmod 700 "$proc_err/456/fd"

# 3s. macOS unchanged: with no lsof and no FLEET_PULL_PROC_ROOT set, non-Linux still fails closed without /proc fallback
set +e
out=$(OSTYPE=darwin22 HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" env -u FLEET_PULL_PROC_ROOT -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -ne 0 ] && grep -qF "open-file check failed: lsof unavailable or failed)" <<<"$out" \
  && grep -q "proc-vanished-fd-check" "$repo1/file.txt"; then
  ok "macOS with no lsof and no FLEET_PULL_PROC_ROOT fails closed unchanged"
else
  bad "macOS without lsof or FLEET_PULL_PROC_ROOT should fail closed unchanged (ec=$ec): $out"
fi

# 3t. Working lsof takes priority over /proc; on real Linux, real /proc fallback detects holder and updates when free
good_lsof="$tmp/good-lsof"
printf '#!/usr/bin/env bash\nprintf "p99999\\nn/tmp/not-this-repo\\n"\n' >"$good_lsof"
chmod +x "$good_lsof"
advance_origin "$repo1_bare" "lsof-first-advance"
repo1_tip=$(git --git-dir="$repo1_bare" rev-parse refs/heads/main)
set +e
out=$(HOME="$test_home" FLEET_PULL_LSOF="$good_lsof" FLEET_PULL_PROC_ROOT="$tmp/no-such-proc" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] && [ "$(git -C "$repo1" rev-parse HEAD)" = "$repo1_tip" ]; then
  ok "working lsof is used first even when FLEET_PULL_PROC_ROOT is unusable"
else
  bad "working lsof should take priority over proc fallback (ec=$ec): $out"
fi

if [ "$(uname -s)" = Linux ]; then
  echo linux-real-proc-edit >>"$repo1/file.txt"
  advance_origin "$repo1_bare" "linux-real-proc-advance"
  head_before=$(git -C "$repo1" rev-parse HEAD)
  repo1_tip=$(git --git-dir="$repo1_bare" rev-parse refs/heads/main)
  (cd "$repo1" && exec sleep 30) &
  linux_holder=$!
  sleep 0.2
  set +e
  out_held=$(HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" env -u FLEET_PULL_PROC_ROOT -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
  ec_held=$?
  set -e
  kill "$linux_holder" 2>/dev/null || true
  wait "$linux_holder" 2>/dev/null || true
  if [ "$ec_held" -ne 0 ] && grep -qF "fail local $repo1 (held open)" <<<"$out_held" \
    && [ "$(git -C "$repo1" rev-parse HEAD)" = "$head_before" ] \
    && grep -q "linux-real-proc-edit" "$repo1/file.txt"; then
    ok "real Linux /proc keeps dirty checkout when a process is inside it"
  else
    bad "real Linux /proc should keep held checkout (ec=$ec_held): $out_held"
  fi
  set +e
  out_free=$(HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" env -u FLEET_PULL_PROC_ROOT -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
  ec_free=$?
  set -e
  if [ "$ec_free" -eq 0 ] && [ "$(git -C "$repo1" rev-parse HEAD)" = "$repo1_tip" ] \
    && [ -z "$(git -C "$repo1" status --porcelain)" ]; then
    ok "real Linux /proc rescues and updates dirty checkout once process exits"
  else
    bad "real Linux /proc should rescue and update free checkout (ec=$ec_free): $out_free"
  fi
fi

# 3u. /proc find closed-file race: vanished fd on a live pid still checks cwd and listed fds; vanished pid is skipped; other find errors fail closed (#3602)
proc_race="$tmp/proc-find-race"
mkdir -p "$proc_race/123/fd" "$proc_race/789/fd"
ln -s "$real_elsewhere" "$proc_race/123/cwd"
ln -s / "$proc_race/123/root"
ln -s "$real_elsewhere/other.txt" "$proc_race/123/fd/0"

proc_race_bin="$tmp/proc-find-race-bin"
mkdir -p "$proc_race_bin"
cat >"$proc_race_bin/find" <<EOS
#!/usr/bin/env bash
if [ "\$1" = "$proc_race/789/fd" ]; then
  case "\${FAKE_FIND_RACE_MODE:-}" in
    vanished-fd-only)
      echo "find: \$1/99: No such file or directory" >&2
      exit 1 ;;
    vanished-fd-with-listed)
      printf '%s\0' "\$1/1"
      echo "find: \$1/99: No such file or directory" >&2
      exit 1 ;;
    pid-gone)
      rm -rf "$proc_race/789"
      echo "find: \$1: No such file or directory" >&2
      exit 1 ;;
    mixed-error)
      printf '%s\0' "\$1/1"
      echo "find: \$1/99: No such file or directory" >&2
      echo "find: \$1: Input/output error" >&2
      exit 1 ;;
    silent-error)
      exit 1 ;;
  esac
fi
exec "$real_find" "\$@"
EOS
chmod +x "$proc_race_bin/find"

# 3u-1: live pid with cwd inside checkout and find reporting one vanished fd still counts as held open
ln -sfn "$real_repo1" "$proc_race/789/cwd"
ln -sfn / "$proc_race/789/root"
ln -sfn "$real_elsewhere/other.txt" "$proc_race/789/fd/1"
echo proc-find-race-cwd >>"$repo1/file.txt"
advance_origin "$repo1_bare" "proc-find-race-advance"
head_before=$(git -C "$repo1" rev-parse HEAD)
set +e
out=$(PATH="$proc_race_bin:$PATH" FAKE_FIND_RACE_MODE=vanished-fd-only HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" FLEET_PULL_PROC_ROOT="$proc_race" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -ne 0 ] && grep -qF "fail local $repo1 (held open)" <<<"$out" \
  && [ "$(git -C "$repo1" rev-parse HEAD)" = "$head_before" ] \
  && grep -q "proc-find-race-cwd" "$repo1/file.txt"; then
  ok "proc fallback still checks cwd when find reports one vanished fd on a live pid"
else
  bad "proc fallback missed cwd after find vanished-fd error on live pid (ec=$ec): $out"
fi

# 3u-2: live pid with cwd elsewhere and an already-listed fd inside checkout still counts as held open
ln -sfn "$real_elsewhere" "$proc_race/789/cwd"
ln -sfn "$real_repo1/file.txt" "$proc_race/789/fd/1"
echo proc-find-race-fd >>"$repo1/file.txt"
head_before=$(git -C "$repo1" rev-parse HEAD)
set +e
out=$(PATH="$proc_race_bin:$PATH" FAKE_FIND_RACE_MODE=vanished-fd-with-listed HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" FLEET_PULL_PROC_ROOT="$proc_race" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -ne 0 ] && grep -qF "fail local $repo1 (held open)" <<<"$out" \
  && [ "$(git -C "$repo1" rev-parse HEAD)" = "$head_before" ] \
  && grep -q "proc-find-race-fd" "$repo1/file.txt"; then
  ok "proc fallback still checks already-listed fds when find reports one vanished fd on a live pid"
else
  bad "proc fallback missed listed fd after find vanished-fd error on live pid (ec=$ec): $out"
fi

# 3u-3: negative path: other find errors (mixed with vanished-fd, or silent failure) still fail closed and keep local changes
echo proc-find-race-err >>"$repo1/file.txt"
head_before=$(git -C "$repo1" rev-parse HEAD)
race_err_ok=1
for rmode in mixed-error silent-error; do
  set +e
  out=$(PATH="$proc_race_bin:$PATH" FAKE_FIND_RACE_MODE="$rmode" HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" FLEET_PULL_PROC_ROOT="$proc_race" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
  ec=$?
  set -e
  if [ "$ec" -eq 0 ] || ! grep -q "open-file check failed" <<<"$out" \
    || ! grep -q "lsof" <<<"$out" || ! grep -q "/proc" <<<"$out" \
    || [ "$(git -C "$repo1" rev-parse HEAD)" != "$head_before" ] \
    || ! grep -q "proc-find-race-err" "$repo1/file.txt"; then
    bad "proc find mode $rmode should fail closed leaving checkout untouched (ec=$ec): $out"
    race_err_ok=0
  fi
done
[ "$race_err_ok" -eq 1 ] && ok "proc fallback fails closed on non-skippable or silent find errors"

# 3u-4: live pid outside checkout with a vanished fd does not false-positive and allows update
ln -sfn "$real_elsewhere/other.txt" "$proc_race/789/fd/1"
echo proc-find-race-free >>"$repo1/file.txt"
repo1_tip=$(git --git-dir="$repo1_bare" rev-parse refs/heads/main)
set +e
out=$(PATH="$proc_race_bin:$PATH" FAKE_FIND_RACE_MODE=vanished-fd-with-listed HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" FLEET_PULL_PROC_ROOT="$proc_race" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] && [ "$(git -C "$repo1" rev-parse HEAD)" = "$repo1_tip" ] \
  && [ -z "$(git -C "$repo1" status --porcelain)" ]; then
  ok "proc fallback updates checkout when live pid with vanished fd holds nothing inside checkout"
else
  bad "proc fallback should allow update when live pid with vanished fd is outside checkout (ec=$ec): $out"
fi

# 3u-5: when the process itself vanishes during find, it is skipped and checkout updates cleanly
echo proc-find-pid-gone >>"$repo1/file.txt"
advance_origin "$repo1_bare" "proc-find-pid-gone-advance"
repo1_tip=$(git --git-dir="$repo1_bare" rev-parse refs/heads/main)
set +e
out=$(PATH="$proc_race_bin:$PATH" FAKE_FIND_RACE_MODE=pid-gone HOME="$test_home" FLEET_PULL_LSOF="$tmp/no-such-lsof" FLEET_PULL_PROC_ROOT="$proc_race" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] && [ "$(git -C "$repo1" rev-parse HEAD)" = "$repo1_tip" ] \
  && [ -z "$(git -C "$repo1" status --porcelain)" ] && [ ! -d "$proc_race/789" ]; then
  ok "proc fallback skips a process that vanishes during find"
else
  bad "proc fallback should skip process that vanishes during find (ec=$ec): $out"
fi

# 4. Diverged checkout exits non-zero and names host and repo
echo local_diverge >>"$repo1/file.txt"
git -C "$repo1" commit -qam local_diverge
advance_origin "$repo1_bare" "remote_diverge"
set +e
out=$(env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
[ "$ec" -ne 0 ] && grep -q "local" <<<"$out" && grep -qF "$repo1" <<<"$out" && grep -Eqi "diverged|not fast-forward" <<<"$out" \
  && ok "diverged checkout exits non-zero and names host and repo" \
  || bad "diverged checkout should fail and name local + $repo1 (ec=$ec): $out"
git -C "$repo1" reset -q --hard origin/main

# 5. Behind after pull exits non-zero and names host and repo
# Simulate a checkout where merge --ff-only exits 0 without advancing HEAD (still behind origin/main).
advance_origin "$repo1_bare" "still-behind"
git -C "$repo1" fetch -q origin
stub_bin="$tmp/stub-behind"
mkdir -p "$stub_bin"
real_git=$(command -v git)
cat >"$stub_bin/git" <<EOS
#!/usr/bin/env bash
for arg in "\$@"; do
  if [ "\$arg" = "merge" ]; then
    exit 0
  fi
done
exec "$real_git" "\$@"
EOS
chmod +x "$stub_bin/git"
set +e
out=$(PATH="$stub_bin:$PATH" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
[ "$ec" -ne 0 ] && grep -q "local" <<<"$out" && grep -qF "$repo1" <<<"$out" && grep -qi "behind" <<<"$out" \
  && ok "behind-after-pull checkout exits non-zero and names host and repo" \
  || bad "behind-after-pull should fail and name local + $repo1 (ec=$ec): $out"
git -C "$repo1" merge --ff-only -q origin/main

# 6. Unreachable remote host exits non-zero and names host and repo
git -C "$state1" fetch -q origin main
git -C "$state1" reset -q --hard origin/main
cat >"$state1/fleet-pull.json" <<EOF
{"hosts":["host-unreachable"],"repos":["$repo1"]}
EOF
git -C "$state1" commit -qam add_host
git -C "$state1" push -q origin main
ssh_bin="$tmp/ssh-fail"
mkdir -p "$ssh_bin"
cat >"$ssh_bin/ssh" <<'EOS'
#!/usr/bin/env bash
exit 255
EOS
chmod +x "$ssh_bin/ssh"
set +e
out=$(PATH="$ssh_bin:$PATH" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
[ "$ec" -ne 0 ] && grep -q "host-unreachable" <<<"$out" && grep -qF "$repo1" <<<"$out" && grep -qi "unreachable" <<<"$out" \
  && ok "unreachable host exits non-zero and names host and repo" \
  || bad "unreachable host should fail and name host-unreachable + $repo1 (ec=$ec): $out"

# 6b. A reachable host whose repo fails is not reported as unreachable
ssh_ok_bin="$tmp/ssh-runs"
mkdir -p "$ssh_ok_bin"
cat >"$ssh_ok_bin/ssh" <<'EOS'
#!/usr/bin/env bash
# Like real ssh: join the words into one command line for a remote shell, which expands ~.
while [ "$#" -gt 0 ] && [ "$1" != bash ]; do shift; done
exec sh -c "$*"
EOS
chmod +x "$ssh_ok_bin/ssh"
cat >"$state1/fleet-pull.json" <<'EOF'
{"hosts":["host-unreachable"],"repos":["~/repo1"]}
EOF
git -C "$state1" commit -qam tilde_repo
git -C "$state1" push -q origin main
echo diverged_remote >>"$repo1/file.txt"
git -C "$repo1" commit -qam diverged_remote
set +e
out=$(HOME="$tmp" PATH="$ssh_ok_bin:$PATH" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
git -C "$repo1" reset -q --hard origin/main
[ "$ec" -ne 0 ] && grep -q "host-unreachable .*repo1 (diverged: not fast-forward)" <<<"$out" && ! grep -q "unreachable host" <<<"$out" \
  && ok "failing repo on a reachable host is not reported as unreachable" \
  || bad "reachable host with a diverged repo reported wrong (ec=$ec): $out"

# 6c. Remote hosts also fast-forward their ~/agent-state
git -C "$state1" checkout -q -- . 2>/dev/null || true
cat >"$state1/fleet-pull.json" <<'EOF'
{"hosts":["host-a"],"repos":[]}
EOF
git -C "$state1" commit -qam remote_state
git -C "$state1" push -q origin main
remote_home="$tmp/remote-home"
mkdir -p "$remote_home"
git clone -q "$(git -C "$state1" remote get-url origin)" "$remote_home/agent-state"
git -C "$remote_home/agent-state" reset -q --hard HEAD~1
set +e
out=$(HOME="$remote_home" PATH="$ssh_ok_bin:$PATH" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
[ "$(git -C "$remote_home/agent-state" rev-parse HEAD)" = "$(git -C "$state1" rev-parse HEAD)" ] && grep -q "ok   host-a .*agent-state" <<<"$out" \
  && ok "remote host agent-state is fast-forwarded" \
  || bad "remote agent-state not pulled (ec=$ec): $out"

# 6d. Normal host rescues+resets dirty main while failing detached-with-commits; agent_hosts rescues+resets both dirty and detached repos to origin/main, keeping ignored files
dirty_repo="$remote_home/repo-dirty"
dirty_bare="$tmp/repo-dirty.git"
detached_repo="$remote_home/repo-detached"
detached_bare="$tmp/repo-detached.git"
make_repo "$dirty_repo" "$dirty_bare"
make_repo "$detached_repo" "$detached_bare"
echo "ignored.env" >"$dirty_repo/.gitignore"
git -C "$dirty_repo" add .gitignore
git -C "$dirty_repo" commit -qm gitignore
git -C "$dirty_repo" push -q origin main
advance_origin "$dirty_bare" "dirty-advance"
advance_origin "$detached_bare" "detached-advance"
dirty_tip=$(git --git-dir="$dirty_bare" rev-parse refs/heads/main)
dirty_short=$(git --git-dir="$dirty_bare" rev-parse --short refs/heads/main)
detached_tip=$(git --git-dir="$detached_bare" rev-parse refs/heads/main)
detached_short=$(git --git-dir="$detached_bare" rev-parse --short refs/heads/main)
echo "secret=1" >"$dirty_repo/ignored.env"
echo uncommitted >>"$dirty_repo/file.txt"
echo scratch >"$dirty_repo/untracked.txt"
git -C "$detached_repo" checkout -q --detach HEAD
# A local commit keeps this detached HEAD off origin/main, so the non-agent run in this same HOME fails it (#1683) and only the agent reset can clean it
echo local >>"$detached_repo/file.txt"
git -C "$detached_repo" commit -qam local_detached

cat >"$state1/fleet-pull.json" <<'EOF'
{"hosts":["host-normal"],"agent_hosts":["host-agent"],"repos":["~/repo-dirty","~/repo-detached"]}
EOF
git -C "$state1" commit -qam normal_host_cfg
git -C "$state1" push -q origin main
set +e
out=$(HOME="$remote_home" PATH="$ssh_ok_bin:$PATH" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" --host host-normal 2>&1)
ec=$?
set -e
[ "$ec" -ne 0 ] \
  && [ "$(git -C "$dirty_repo" rev-parse HEAD)" = "$dirty_tip" ] \
  && [ -z "$(git -C "$dirty_repo" status --porcelain)" ] \
  && [ -f "$dirty_repo/ignored.env" ] && [ ! -e "$dirty_repo/untracked.txt" ] \
  && grep -q "fix  host-normal .*repo-dirty (rescued to " <<<"$out" \
  && grep -q "ok   host-normal .*repo-dirty $dirty_short (reset)" <<<"$out" \
  && grep -q "fail host-normal .*repo-detached (not on main: detached, HEAD is not on origin/main)" <<<"$out" \
  && ok "normal host rescues and resets dirty main (keeping ignored files) while failing detached-with-commits" \
  || bad "normal host rescue+reset / detached-fail wrong (ec=$ec): $out"

# Re-dirty repo-dirty so agent_hosts proves rescue+reset on both dirty main and detached-with-commits
echo uncommitted_agent >>"$dirty_repo/file.txt"
echo scratch_agent >"$dirty_repo/untracked_agent.txt"
cat >"$state1/fleet-pull.json" <<'EOF'
{"hosts":["host-agent"],"agent_hosts":["host-agent"],"repos":["~/repo-dirty","~/repo-detached"]}
EOF
git -C "$state1" commit -qam agent_host_cfg
git -C "$state1" push -q origin main
set +e
out=$(HOME="$remote_home" PATH="$ssh_ok_bin:$PATH" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" --host host-agent 2>&1)
ec=$?
set -e
[ "$ec" -eq 0 ] \
  && [ "$(git -C "$dirty_repo" branch --show-current)" = main ] \
  && [ "$(git -C "$dirty_repo" rev-parse HEAD)" = "$dirty_tip" ] \
  && [ -z "$(git -C "$dirty_repo" status --porcelain)" ] \
  && [ "$(git -C "$detached_repo" branch --show-current)" = main ] \
  && [ "$(git -C "$detached_repo" rev-parse HEAD)" = "$detached_tip" ] \
  && [ -z "$(git -C "$detached_repo" status --porcelain)" ] \
  && grep -q "fix  host-agent .*repo-dirty (rescued to " <<<"$out" \
  && grep -q "ok   host-agent .*repo-dirty $dirty_short (reset)" <<<"$out" \
  && grep -q "ok   host-agent .*repo-detached $detached_short (reset)" <<<"$out" \
  && ! grep -q "agent-state .* (reset)" <<<"$out" \
  && ok "dirty and detached repos on agent host end on origin/main clean and report reset" \
  || bad "agent host repos not reset to origin/main clean (ec=$ec): $out"

[ -f "$dirty_repo/ignored.env" ] && [ ! -e "$dirty_repo/untracked_agent.txt" ] \
  && ok "ignored file on agent host survives while untracked file is cleaned" \
  || bad "ignored file missing or untracked file remained after agent host reset"

# 7. elon-startup.sh fast-forwards AGENT_STATE_DIR instead of only fetching it
elon_work="$tmp/elon"
mkdir -p "$elon_work/bin" "$elon_work/script" "$elon_work/home/.claude/state" "$elon_work/cwd"
cp "$elon_script" "$elon_work/script/elon-startup.sh"
printf 'print("[]")\n' >"$elon_work/script/usage-gate.py"
printf '#!/usr/bin/env bash\necho coord-host\n' >"$elon_work/bin/hostname"
printf '#!/usr/bin/env bash\necho load-ok\n' >"$elon_work/home/.claude/state/fleet-load.sh"
chmod +x "$elon_work/bin/hostname" "$elon_work/home/.claude/state/fleet-load.sh"
make_repo "$elon_work/state" "$elon_work/state.git"
printf 'coordinator coord-host\n' >"$elon_work/state/coordinator.conf"
cat >"$elon_work/state/fleet-pull.json" <<EOF
{"hosts":[],"repos":["$repo1"]}
EOF
git -C "$elon_work/state" add coordinator.conf fleet-pull.json
git -C "$elon_work/state" commit -qm coord
git -C "$elon_work/state" push -q origin main
echo .sync-ok >>"$elon_work/state/.git/info/exclude"
touch "$elon_work/state/.sync-ok"
advance_origin "$elon_work/state.git" "state-ff-in-elon-startup"
elon_tip=$(git --git-dir="$elon_work/state.git" rev-parse refs/heads/main)

set +e
elon_out=$(cd "$elon_work/cwd" && HOME="$elon_work/home" PATH="$elon_work/bin:$PATH" AGENT_STATE_DIR="$elon_work/state" \
  GIT_TERMINAL_PROMPT=0 bash "$elon_work/script/elon-startup.sh" --no-pull 2>&1)
elon_ec=$?
set -e
[ "$elon_ec" -eq 0 ] && [ "$(git -C "$elon_work/state" rev-parse HEAD)" = "$elon_tip" ] \
  && grep -q "ok coordinator coord-host, state fresh" <<<"$elon_out" \
  && ! grep -q "NO DISPATCH" <<<"$elon_out" \
  && ok "elon-startup.sh fast-forwards state repo to origin/main" \
  || bad "elon-startup.sh did not fast-forward state repo (ec=$elon_ec): $elon_out"

# 8. fleet-pull.sh refreshes user-level links (setup-claude-code.sh --keep-settings and setup-agent-skills.sh)
#    on the local host and each reachable remote host after fast-forwarding dotfiles
df_seed="$tmp/df-seed"
df_bare="$tmp/df.git"
make_repo "$df_seed" "$df_bare"
mkdir -p "$df_seed/script" "$df_seed/.agents/claude" "$df_seed/.agents/skills/tdd" \
  "$df_seed/templates/agent-team/.claude/hooks" "$df_seed/templates/agent-team/.claude/bin"
cp "$root/script/setup-claude-code.sh" "$df_seed/script/setup-claude-code.sh"
cp "$root/script/check-hook-paths.sh" "$df_seed/script/check-hook-paths.sh"
cp "$root/script/check-display-settings.sh" "$df_seed/script/check-display-settings.sh"
cp "$root/script/fix-display-settings.sh" "$df_seed/script/fix-display-settings.sh"
cp "$root/script/setup-agent-skills.sh" "$df_seed/script/setup-agent-skills.sh"
mkdir -p "$df_seed/script/lib"
cp "$root/script/lib/dotfiles-source.sh" "$df_seed/script/lib/dotfiles-source.sh"
printf '# claude\n' >"$df_seed/.agents/claude/CLAUDE.md"
printf '{"template_settings":true}\n' >"$df_seed/.agents/claude/settings.json"
printf '# tdd\n' >"$df_seed/.agents/skills/tdd/SKILL.md"
for h in guard-bash.py strikes.py worker-budget.py session-start.md; do
  printf '# %s\n' "$h" >"$df_seed/templates/agent-team/.claude/hooks/$h"
done
for b in env-peek.py state-of-play.sh; do
  printf '# %s\n' "$b" >"$df_seed/templates/agent-team/.claude/bin/$b"
done
for s in ceo deploy elon poteto-mode team-audit; do
  mkdir -p "$df_seed/templates/agent-team/.agents/skills/$s"
  printf '# %s\n' "$s" >"$df_seed/templates/agent-team/.agents/skills/$s/SKILL.md"
done
# A stand-in agent-team.sh records each machine render under the host's own home
cat >"$df_seed/script/agent-team.sh" <<'EOS'
#!/usr/bin/env bash
if [ -f "$HOME/agent-team-fail" ]; then echo "agent-team: templates missing" >&2; exit 1; fi
echo "$*" >>"$HOME/agent-team-machine.log"
EOS
git -C "$df_seed" add -A
git -C "$df_seed" commit -qm "seed dotfiles"
git -C "$df_seed" push -q origin main

local_home="$tmp/local-home"
rem_home="$tmp/rem-home"
mkdir -p "$local_home/.claude" "$rem_home/.claude"
printf '{"keep_settings":true,"verbose":false,"spinnerTipsEnabled":false,"prefersReducedMotion":true,"tui":"fullscreen"}\n' >"$local_home/.claude/settings.json"
printf '{"keep_settings":true,"verbose":false,"spinnerTipsEnabled":false,"prefersReducedMotion":true,"tui":"fullscreen"}\n' >"$rem_home/.claude/settings.json"
git clone -q "$df_bare" "$local_home/dotfiles"
git clone -q "$df_bare" "$rem_home/dotfiles"
advance_origin "$df_bare" "df-advance"
df_tip=$(git --git-dir="$df_bare" rev-parse refs/heads/main)

cat >"$state1/fleet-pull.json" <<'EOF'
{"hosts":["host-a"],"repos":["~/dotfiles"]}
EOF
git -C "$state1" commit -qam pull_dotfiles
git -C "$state1" push -q origin main
git clone -q "$(git -C "$state1" remote get-url origin)" "$rem_home/agent-state"

ssh_rem_bin="$tmp/ssh-rem"
# jq is not in /usr/bin on every host (Intel macOS keeps it in /usr/local/bin), so keep its directory on the trimmed PATH.
jq_dir=$(dirname "$(command -v jq)")
mkdir -p "$ssh_rem_bin"
cat >"$ssh_rem_bin/ssh" <<EOS
#!/usr/bin/env bash
while [ "\$#" -gt 0 ] && [ "\$1" != bash ]; do shift; done
export HOME="$rem_home"
exec sh -c "\$*"
EOS
cat >"$ssh_rem_bin/orca" <<'EOS'
#!/usr/bin/env bash
exit 0
EOS
chmod +x "$ssh_rem_bin/ssh" "$ssh_rem_bin/orca"

for hdir in "$local_home" "$rem_home"; do
  mkdir -p "$hdir/.claude/hooks"
  printf 'rendered copy\n' >"$hdir/.claude/hooks/session-start.md"
done

set +e
out8=$(HOME="$local_home" PATH="$ssh_rem_bin:/usr/bin:/bin:$jq_dir" env -u FLEET_PULL_CONFIG -u DOTFILES AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec8=$?
set -e

check_host_links() {
  local hdir="$1"
  [ "$(git -C "$hdir/dotfiles" rev-parse HEAD)" = "$df_tip" ] || return 1
  grep -q '"keep_settings":true' "$hdir/.claude/settings.json" || return 1
  for h in guard-bash.py strikes.py worker-budget.py; do
    [ -L "$hdir/.claude/hooks/$h" ] && [ -f "$hdir/.claude/hooks/$h" ] || return 1
  done
  # session-start.md is a rendered copy owned by agent-team.sh machine; the refresh must leave it alone.
  [ -f "$hdir/.claude/hooks/session-start.md" ] && [ ! -L "$hdir/.claude/hooks/session-start.md" ] &&
    [ "$(cat "$hdir/.claude/hooks/session-start.md")" = "rendered copy" ] || return 1
  for b in env-peek.py state-of-play.sh; do
    [ -L "$hdir/.claude/bin/$b" ] && [ -f "$hdir/.claude/bin/$b" ] || return 1
  done
  for s in ceo deploy elon poteto-mode team-audit; do
    [ -L "$hdir/.agents/skills/$s" ] && [ -L "$hdir/.claude/skills/$s" ] || return 1
  done
}

if [ "$ec8" -eq 0 ] && check_host_links "$local_home" && check_host_links "$rem_home"; then
  ok "fleet-pull refreshes user-level hooks, bin, and Tier 2 skills on local and remote hosts"
else
  bad "fleet-pull failed to refresh user-level links on local or remote host (ec=$ec8): $out8"
fi

# 842: the pull also renders role files and session-start.md with agent-team.sh machine on every host
if [ "$(cat "$local_home/agent-team-machine.log" 2>/dev/null)" = machine ] &&
   [ "$(cat "$rem_home/agent-team-machine.log" 2>/dev/null)" = machine ]; then
  ok "fleet-pull runs agent-team.sh machine once on local and remote hosts"
else
  bad "fleet-pull did not run agent-team.sh machine on every host: $out8"
fi

# 842: an agent host resets its checkouts instead of fast-forwarding, and still renders with machine
cat >"$state1/fleet-pull.json" <<'EOF2'
{"hosts":["host-a"],"repos":["~/dotfiles"],"agent_hosts":["host-a"]}
EOF2
git -C "$state1" commit -qam agent_host
git -C "$state1" push -q origin main
rm -f "$rem_home/agent-team-machine.log"
set +e
out9=$(HOME="$local_home" PATH="$ssh_rem_bin:/usr/bin:/bin:$jq_dir" env -u FLEET_PULL_CONFIG -u DOTFILES AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec9=$?
set -e
if [ "$ec9" -eq 0 ] && [ "$(cat "$rem_home/agent-team-machine.log" 2>/dev/null)" = machine ]; then
  ok "fleet-pull runs agent-team.sh machine on an agent host"
else
  bad "fleet-pull did not run agent-team.sh machine on an agent host (ec=$ec9): $out9"
fi

# 842: a failed render names the host and the last error line, and the run exits non-zero
touch "$rem_home/agent-team-fail"
set +e
out10=$(HOME="$local_home" PATH="$ssh_rem_bin:/usr/bin:/bin:$jq_dir" env -u FLEET_PULL_CONFIG -u DOTFILES AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec10=$?
set -e
rm -f "$rem_home/agent-team-fail"
if [ "$ec10" -ne 0 ] && grep -Eq "^fail host-a [^ ]*/dotfiles \(agent-team.sh machine failed: agent-team: templates missing\)$" <<<"$out10"; then
  ok "fleet-pull reports a failed agent-team.sh machine with its last error line"
else
  bad "fleet-pull did not report the failed render with its reason (ec=$ec10): $out10"
fi

# 1409: a host whose display keys drifted is named after the pull, and only the key is printed
printf '{"env":{"TOKEN":"s3cret"},"verbose":true,"spinnerTipsEnabled":false,"tui":"fullscreen"}\n' >"$rem_home/.claude/settings.json"
set +e
out13=$(HOME="$local_home" PATH="$ssh_rem_bin:/usr/bin:/bin:$jq_dir" env -u FLEET_PULL_CONFIG -u DOTFILES AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec13=$?
set -e
if [ "$ec13" -ne 0 ] && grep -Eq '^fail host-a [^ ]*/dotfiles \(display key verbose: true in \.claude/settings.json\)$' <<<"$out13" \
  && grep -q 'display key prefersReducedMotion: missing' <<<"$out13" && ! grep -q s3cret <<<"$out13"; then
  ok "fleet-pull names a host with drifted display keys without printing other settings values"
else
  bad "fleet-pull did not name the display drift (ec=$ec13): $out13"
fi

# 1682: --fix-display repairs the drift (python3, no jq on the host), leaves other keys, and fleet-pull then reports no display drift
printf '{"env":{"TOKEN":"s3cret"},"verbose":true,"spinnerTipsEnabled":false,"tui":"fullscreen"}\n' >"$rem_home/.claude/settings.json"
set +e
out14=$(HOME="$local_home" PATH="$ssh_rem_bin:/usr/bin:/bin:$jq_dir" env -u FLEET_PULL_CONFIG -u DOTFILES AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" --fix-display 2>&1)
set -e
if grep -Eq '^fix  host-a [^ ]*/dotfiles \(display keys set in \.claude/settings.json\)$' <<<"$out14" \
  && ! grep -Eq 'display key [A-Za-z]+:' <<<"$out14" && ! grep -q s3cret <<<"$out14" \
  && PATH="$jq_dir:$PATH" bash "$root/script/check-display-settings.sh" "$rem_home/.claude/settings.json" >/dev/null \
  && grep -q s3cret "$rem_home/.claude/settings.json"; then
  ok "fleet-pull --fix-display repairs drifted display keys and leaves other keys"
else
  bad "fleet-pull --fix-display did not repair the drift: $out14"
fi

# 1416: a settings hook pointing at a removed dotfiles script is named after the pull, and only its path is printed
printf '{"env":{"TOKEN":"s3cret"},"verbose":false,"spinnerTipsEnabled":false,"prefersReducedMotion":true,"tui":"fullscreen","hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"$HOME/dotfiles/script/gone.sh"}]}]}}\n' >"$rem_home/.claude/settings.json"
set +e
out11=$(HOME="$local_home" PATH="$ssh_rem_bin:/usr/bin:/bin:$jq_dir" env -u FLEET_PULL_CONFIG -u DOTFILES AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec11=$?
set -e
if [ "$ec11" -ne 0 ] && grep -Eq '^fail host-a [^ ]*/dotfiles \(stale hook SessionStart: \$HOME/dotfiles/script/gone.sh\)$' <<<"$out11" && ! grep -q s3cret <<<"$out11"; then
  ok "fleet-pull names a stale settings hook without printing other settings values"
else
  bad "fleet-pull did not name the stale hook (ec=$ec11): $out11"
fi

# 1648: a non-login ssh has no Homebrew prefix on PATH, so the remote run adds it and still finds jq
case "$jq_dir" in
  /opt/homebrew/bin | /usr/local/bin)
    # macOS ships /usr/bin/jq, so build a bare PATH that holds the system tools but not jq
    bare_bin="$tmp/bare-bin"
    mkdir -p "$bare_bin"
    for f in /usr/bin/* /bin/*; do [ "${f##*/}" = jq ] || ln -sf "$f" "$bare_bin/${f##*/}"; done
    cat >"$ssh_rem_bin/ssh" <<EOS
#!/usr/bin/env bash
while [ "\$#" -gt 0 ] && [ "\$1" != bash ]; do shift; done
export HOME="$rem_home"
exec env PATH="$bare_bin" sh -c "\$*"
EOS
    set +e
    out12=$(HOME="$local_home" PATH="$ssh_rem_bin:/usr/bin:/bin:$jq_dir" env -u FLEET_PULL_CONFIG -u DOTFILES AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
    set -e
    if grep -q 'stale hook SessionStart' <<<"$out12" && ! grep -q 'requires jq' <<<"$out12"; then
      ok "remote run without a Homebrew prefix on PATH still finds jq"
    else
      bad "remote run without Homebrew PATH did not find jq: $out12"
    fi
    ;;
  *) ok "skip: jq lives in $jq_dir, not a Homebrew prefix" ;;
esac

# 1464: --help prints usage and exits 0, an unknown flag exits 2 with usage, and neither touches a checkout or host
advance_origin "$state1_bare" arg-check
head_before=$(git -C "$state1" rev-parse HEAD)
set +e
out_h=$(AGENT_STATE_DIR="$state1" FLEET_PULL_CONFIG="$tmp/no-such-config.json" bash "$pull_script" --help 2>&1); ec_h=$?
if [ "$ec_h" -eq 0 ] && grep -q '^Usage:' <<<"$out_h" && ! grep -Eq '^(ok|fail|local)' <<<"$out_h" \
  && [ "$(git -C "$state1" rev-parse HEAD)" = "$head_before" ]; then
  ok "fleet-pull --help prints usage and pulls nothing"
else
  bad "fleet-pull --help ran or misreported (ec=$ec_h): $out_h"
fi
out_u=$(AGENT_STATE_DIR="$state1" FLEET_PULL_CONFIG="$tmp/no-such-config.json" bash "$pull_script" --dry-run 2>&1); ec_u=$?
set -e
if [ "$ec_u" -eq 2 ] && grep -q '^Usage:' <<<"$out_u" && ! grep -Eq '^(ok|fail|local)' <<<"$out_u" \
  && [ "$(git -C "$state1" rev-parse HEAD)" = "$head_before" ]; then
  ok "fleet-pull rejects an unknown flag with exit 2 and pulls nothing"
else
  bad "fleet-pull unknown flag ran or misreported (ec=$ec_u): $out_u"
fi

# 1683: a detached HEAD on origin/main history with a clean tree is switched back to main and fast-forwarded (logged as fix);
#       a detached HEAD with local commits, or a dirty detached tree, stays a fail that names the reason
state10="$tmp/state10"
state10_bare="$tmp/state10.git"
rep_ok="$tmp/rep-detached-ok"
rep_ok_bare="$tmp/rep-detached-ok.git"
rep_ahead="$tmp/rep-detached-ahead"
rep_ahead_bare="$tmp/rep-detached-ahead.git"
rep_dirty="$tmp/rep-detached-dirty"
rep_dirty_bare="$tmp/rep-detached-dirty.git"
make_repo "$state10" "$state10_bare"
make_repo "$rep_ok" "$rep_ok_bare"
make_repo "$rep_ahead" "$rep_ahead_bare"
make_repo "$rep_dirty" "$rep_dirty_bare"
cat >"$state10/fleet-pull.json" <<EOF
{"hosts":[],"repos":["$rep_ok","$rep_ahead","$rep_dirty"]}
EOF
git -C "$rep_ok" checkout -q --detach
advance_origin "$rep_ok_bare" "detached-ok"
rep_ok_tip=$(git --git-dir="$rep_ok_bare" rev-parse refs/heads/main)
git -C "$rep_ahead" checkout -q --detach
echo local_only >>"$rep_ahead/file.txt"
git -C "$rep_ahead" commit -qam local_only
git -C "$rep_dirty" checkout -q --detach
echo uncommitted >>"$rep_dirty/file.txt"
set +e
out10=$(env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state10" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec10=$?
set -e
if [ "$ec10" -ne 0 ] \
  && [ "$(git -C "$rep_ok" branch --show-current)" = main ] \
  && [ "$(git -C "$rep_ok" rev-parse HEAD)" = "$rep_ok_tip" ] \
  && grep -qF "fix  local $rep_ok (detached HEAD on origin/main history, switched to main)" <<<"$out10" \
  && grep -qF "ok   local $rep_ok" <<<"$out10"; then
  ok "detached clean checkout on origin/main history is switched to main and fast-forwarded with a log line"
else
  bad "detached clean checkout should return to main (ec=$ec10): $out10"
fi
if grep -qF "fail local $rep_ahead (not on main: detached, HEAD is not on origin/main)" <<<"$out10" \
  && [ -z "$(git -C "$rep_ahead" branch --show-current)" ]; then
  ok "detached checkout with local commits fails and stays detached"
else
  bad "detached checkout with local commits should fail and stay detached: $out10"
fi
if grep -qF "fail local $rep_dirty (not on main: detached and dirty)" <<<"$out10" \
  && [ -z "$(git -C "$rep_dirty" branch --show-current)" ] \
  && grep -q uncommitted "$rep_dirty/file.txt"; then
  ok "dirty detached checkout fails, stays detached, and keeps its changes"
else
  bad "dirty detached checkout should fail and keep its changes: $out10"
fi

# 1683 follow-up: a detached HEAD on origin/main while local main has an unpushed commit fails, stays detached, and keeps that commit on main
state11="$tmp/state11"
state11_bare="$tmp/state11.git"
rep_main_ahead="$tmp/rep-main-ahead"
rep_main_ahead_bare="$tmp/rep-main-ahead.git"
make_repo "$state11" "$state11_bare"
make_repo "$rep_main_ahead" "$rep_main_ahead_bare"
cat >"$state11/fleet-pull.json" <<EOF
{"hosts":[],"repos":["$rep_main_ahead"]}
EOF
echo unpushed >>"$rep_main_ahead/file.txt"
git -C "$rep_main_ahead" commit -qam unpushed
main_ahead_tip=$(git -C "$rep_main_ahead" rev-parse refs/heads/main)
git -C "$rep_main_ahead" checkout -q --detach origin/main
set +e
out13=$(env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state11" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec13=$?
set -e
if [ "$ec13" -ne 0 ] \
  && grep -qF "fail local $rep_main_ahead (not on main: detached, local main has commits not on origin/main)" <<<"$out13" \
  && [ -z "$(git -C "$rep_main_ahead" branch --show-current)" ] \
  && [ "$(git -C "$rep_main_ahead" rev-parse refs/heads/main)" = "$main_ahead_tip" ]; then
  ok "detached HEAD on origin/main with local main ahead fails, stays detached, and keeps the unpushed commit on main"
else
  bad "detached HEAD with local main ahead should fail, stay detached, and keep main (ec=$ec13): $out13"
fi

# 30. SECRETS_GATE at an executable gate reaches the fake sudo with that gate; a missing gate skips without sudo or gate
sync_bin="$tmp/sync-bin"
mkdir -p "$sync_bin"
printf '#!/usr/bin/env bash\necho "$*" >"%s"\n' "$tmp/sudo-called" >"$sync_bin/sudo"
printf '#!/usr/bin/env bash\ntouch "%s"\n' "$tmp/fake-gate-called" >"$tmp/fake-gate"
chmod +x "$sync_bin/sudo" "$tmp/fake-gate"
rm -f "$tmp/sudo-called" "$tmp/fake-gate-called"
set +e
sync_out=$(PATH="$sync_bin:$PATH" SECRETS_GATE="$tmp/fake-gate" bash "$root/script/secrets-sync.sh" 2>&1)
sync_ec=$?
set -e
if [ "$sync_ec" -eq 0 ] && [ -e "$tmp/sudo-called" ] \
  && grep -qF "$tmp/fake-gate sync" "$tmp/sudo-called"; then
  ok "SECRETS_GATE at an executable gate calls the fake sudo with that gate"
else
  bad "SECRETS_GATE at an executable gate should call the fake sudo with it (ec=$sync_ec): $sync_out"
fi
rm -f "$tmp/sudo-called" "$tmp/fake-gate-called"
set +e
sync_out=$(PATH="$sync_bin:$PATH" SECRETS_GATE="$tmp/no-gate" bash "$root/script/secrets-sync.sh" 2>&1)
sync_ec=$?
set -e
if [ "$sync_ec" -eq 0 ] && grep -qF "skipped" <<<"$sync_out" \
  && [ ! -e "$tmp/sudo-called" ] && [ ! -e "$tmp/fake-gate-called" ]; then
  ok "SECRETS_GATE at a missing path skips secrets-sync without calling sudo or a gate"
else
  bad "SECRETS_GATE at a missing path should skip without sudo (ec=$sync_ec): $sync_out"
fi
# 30b (#1988): end to end, fleet-pull.sh itself calls secrets-sync.sh and honors SECRETS_GATE; the fake sudo proves the call
state30="$tmp/state30"
mkdir -p "$state30"
printf '{"hosts":[],"repos":[]}\n' >"$state30/fleet-pull.json"
rm -f "$tmp/sudo-called" "$tmp/fake-gate-called"
set +e
fp30_out=$(env -u FLEET_PULL_CONFIG PATH="$sync_bin:$PATH" AGENT_STATE_DIR="$state30" SECRETS_GATE="$tmp/fake-gate" bash "$pull_script" 2>&1)
fp30_ec=$?
set -e
if [ "$fp30_ec" -eq 0 ] && [ -e "$tmp/sudo-called" ] && grep -qF "$tmp/fake-gate sync" "$tmp/sudo-called"; then
  ok "fleet-pull.sh invokes secrets-sync.sh, so SECRETS_GATE reaches the fake sudo"
else
  bad "fleet-pull.sh should call the fake sudo with the fake gate (ec=$fp30_ec): $fp30_out"
fi

# 31. No live_check_server entry in script/ship.local.json: one warning line naming it; an entry silences it; exit 0 in both
fp31="$tmp/fp31"
mkdir -p "$fp31/script"
cp "$pull_script" "$fp31/script/fleet-pull.sh"
state31="$tmp/state31"
state31_bare="$tmp/state31.git"
make_repo "$state31" "$state31_bare"
printf '{"hosts":[],"repos":[]}\n' >"$state31/fleet-pull.json"
git -C "$state31" add fleet-pull.json
git -C "$state31" commit -qm cfg31
git -C "$state31" push -q origin main
set +e
out31a=$(env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state31" SECRETS_GATE="$tmp/no-gate" bash "$fp31/script/fleet-pull.sh" 2>&1)
ec31a=$?
printf '{"live_check_server":{"default":{"dir":"/tmp/x"}}}\n' >"$fp31/script/ship.local.json"
out31b=$(env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state31" SECRETS_GATE="$tmp/no-gate" bash "$fp31/script/fleet-pull.sh" 2>&1)
ec31b=$?
set -e
warn31a=$(grep -c '^warning:.*live_check_server' <<<"$out31a" || true)
warn31b=$(grep -c '^warning:.*live_check_server' <<<"$out31b" || true)
if [ "$ec31a" -eq 0 ] && [ "$ec31b" -eq 0 ] && [ "$warn31a" -eq 1 ] && [ "$warn31b" -eq 0 ]; then
  ok "fleet-pull warns once when live_check_server is absent and stays quiet when it is set"
else
  bad "fleet-pull live_check_server warning (ec=$ec31a/$ec31b warn=$warn31a/$warn31b): $out31a"
fi

# 32 (#2985): non-source host (HOSTS= empty in secrets-gate.conf) triggers secrets-sync.sh on Tier 1 source_host (non-blocking)
#             and coordinator triggers sync-fileserver.sh --non-blocking on Tier 3 manifest source_hosts
state32="$tmp/state32"
mkdir -p "$state32" "$tmp/ssh32" "$tmp/gate32"
printf '{"hosts":[],"repos":[]}\n' >"$state32/fleet-pull.json"
printf 'coordinator %s\n' "$(hostname -s)" >"$state32/coordinator.conf"
printf '#!/usr/bin/env bash\necho "local-gate $*" >>"%s"\n' "$tmp/local-gate32.log" >"$tmp/gate32/secrets-gate"
chmod +x "$tmp/gate32/secrets-gate"
printf 'DIR=%s\nHOSTS=\nDEPLOY=\n' "$tmp/gate32/folder" >"$tmp/gate32/secrets-gate.conf"
cat >"$state32/non-git-manifest.json" <<'EOF'
{
  "version": 1,
  "entries": [
    {
      "tier": 1,
      "label": "secrets-gate-folder",
      "path": "/opt/secrets-gate/folder",
      "source_host": "secrets-host",
      "targets": ["fleet-host-1"],
      "mode": "0700",
      "exclude": [],
      "sync_mode": "secrets-gate"
    },
    {
      "tier": 3,
      "label": "fileserver-marketing-assets",
      "path": "~/projects/example.app/fileServer/marketing",
      "source_host": "bot-host",
      "targets": ["fleet-host-1"],
      "mode": "0755",
      "exclude": [".DS_Store", "secrets/"],
      "sync_mode": "rsync",
      "bidirectional": true
    }
  ]
}
EOF
cat >"$tmp/ssh32/ssh" <<EOS
#!/usr/bin/env bash
host=""
while [ \$# -gt 0 ]; do
  case "\$1" in -o) shift 2 ;; -*) shift ;; *) host=\$1; shift; break ;; esac
done
printf '%s | %s\n' "\$host" "\$*" >>"$tmp/ssh32.log"
if [ "\${SSH32_OFFLINE:-0}" = 1 ]; then exit 255; fi
echo "remote-ok \$host"
exit 0
EOS
chmod +x "$tmp/ssh32/ssh"
rm -f "$tmp/ssh32.log" "$tmp/local-gate32.log"
set +e
out32=$(env -u FLEET_PULL_CONFIG -u NON_GIT_MANIFEST PATH="$tmp/ssh32:$PATH" AGENT_STATE_DIR="$state32" \
  SECRETS_GATE="$tmp/gate32/secrets-gate" SECRETS_GATE_CONF="$tmp/gate32/secrets-gate.conf" \
  bash "$pull_script" 2>&1)
ec32=$?
set -e
if [ "$ec32" -eq 0 ] \
  && grep -q '^secrets-host | .*secrets-sync\.sh' "$tmp/ssh32.log" \
  && grep -q '^bot-host | .*sync-fileserver\.sh" --non-blocking' "$tmp/ssh32.log" \
  && [ ! -e "$tmp/local-gate32.log" ]; then
  ok "fleet-pull triggers remote secrets-sync on Tier 1 source_host and sync-fileserver on Tier 3 source_host"
else
  bad "fleet-pull remote Tier 1/Tier 3 trigger failed (ec=$ec32): $out32 / log=$(cat "$tmp/ssh32.log" 2>/dev/null || true)"
fi

# 32b: offline Tier 1 and Tier 3 source_hosts warn non-blockingly and exit 0
rm -f "$tmp/ssh32.log"
set +e
out32b=$(env -u FLEET_PULL_CONFIG -u NON_GIT_MANIFEST SSH32_OFFLINE=1 PATH="$tmp/ssh32:$PATH" AGENT_STATE_DIR="$state32" \
  SECRETS_GATE="$tmp/gate32/secrets-gate" SECRETS_GATE_CONF="$tmp/gate32/secrets-gate.conf" \
  bash "$pull_script" 2>&1)
ec32b=$?
set -e
if [ "$ec32b" -eq 0 ] \
  && grep -q 'warn: fleet-pull: Tier 1 source_host secrets-host unreachable' <<<"$out32b" \
  && grep -q 'warn: fleet-pull: Tier 3 source_host bot-host unreachable' <<<"$out32b"; then
  ok "offline Tier 1 and Tier 3 source_hosts warn non-blockingly without failing fleet-pull"
else
  bad "offline Tier 1/Tier 3 source_hosts failed (ec=$ec32b): $out32b"
fi

# 32c: non-coordinator host does not fan out remote sync-fileserver to Tier 3 source_hosts
printf 'coordinator other-coordinator\n' >"$state32/coordinator.conf"
rm -f "$tmp/ssh32.log"
set +e
out32c=$(env -u FLEET_PULL_CONFIG -u NON_GIT_MANIFEST PATH="$tmp/ssh32:$PATH" AGENT_STATE_DIR="$state32" \
  SECRETS_GATE="$tmp/gate32/secrets-gate" SECRETS_GATE_CONF="$tmp/gate32/secrets-gate.conf" \
  bash "$pull_script" 2>&1)
ec32c=$?
set -e
if [ "$ec32c" -eq 0 ] \
  && grep -q '^secrets-host | .*secrets-sync\.sh' "$tmp/ssh32.log" \
  && ! grep -q '^bot-host | .*sync-fileserver\.sh' "$tmp/ssh32.log"; then
  ok "non-coordinator host still triggers remote secrets-sync without Tier 3 coordinator fan-out"
else
  bad "non-coordinator fan-out check failed (ec=$ec32c): $out32c / log=$(cat "$tmp/ssh32.log" 2>/dev/null || true)"
fi

echo "fleet-pull: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
