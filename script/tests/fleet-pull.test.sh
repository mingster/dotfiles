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
export FLEET_PULL_STATE_DIR="$tmp/rescue-state"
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

# 3. Dirty main checkout is rescued (tracked diff + untracked files) and reset cleanly to origin/main,
#    leaving gitignored paths untouched (#3153).
printf 'fileServer/\nignored.env\n' >"$repo1/.gitignore"
git -C "$repo1" add .gitignore
git -C "$repo1" commit -qm "add gitignore"
git -C "$repo1" push -q origin main
advance_origin "$repo1_bare" "dirty-rescue-advance"
repo1_tip=$(git --git-dir="$repo1_bare" rev-parse refs/heads/main)
mkdir -p "$repo1/fileServer/sales" "$repo1/sub dir"
echo "keep-asset" >"$repo1/fileServer/sales/keep.png"
echo "secret=1" >"$repo1/ignored.env"
echo "edited-line" >>"$repo1/file.txt"
echo "staged-line" >"$repo1/staged.txt"
git -C "$repo1" add staged.txt
echo "untracked-note" >"$repo1/untracked.tmp"
echo "nested-note" >"$repo1/sub dir/nested note.txt"
rescue_home="$tmp/rescue-home"
mkdir -p "$rescue_home"
rescue_today=$(date +%Y-%m-%d)
rescue_dir="$rescue_home/.local/state/agent-team/agent-state-untracked-$rescue_today/repo1"
set +e
out=$(HOME="$rescue_home" env -u FLEET_PULL_CONFIG -u FLEET_PULL_STATE_DIR AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] \
  && [ "$(git -C "$repo1" branch --show-current)" = main ] \
  && [ "$(git -C "$repo1" rev-parse HEAD)" = "$repo1_tip" ] \
  && [ -z "$(git -C "$repo1" status --porcelain)" ] \
  && grep -qF "+edited-line" "$rescue_dir/tracked.patch" \
  && grep -qF "+staged-line" "$rescue_dir/tracked.patch" \
  && [ "$(cat "$rescue_dir/untracked/untracked.tmp" 2>/dev/null)" = "untracked-note" ] \
  && [ "$(cat "$rescue_dir/untracked/sub dir/nested note.txt" 2>/dev/null)" = "nested-note" ] \
  && [ ! -e "$rescue_dir/untracked/fileServer" ] \
  && [ ! -e "$rescue_dir/untracked/ignored.env" ] \
  && [ ! -e "$repo1/untracked.tmp" ] \
  && [ ! -e "$repo1/staged.txt" ] \
  && [ "$(cat "$repo1/fileServer/sales/keep.png" 2>/dev/null)" = "keep-asset" ] \
  && [ "$(cat "$repo1/ignored.env" 2>/dev/null)" = "secret=1" ]; then
  ok "dirty main checkout rescues tracked diff and untracked files, resets to origin/main, and preserves gitignored paths"
else
  bad "dirty main rescue-then-reset failed (ec=$ec): $out"
fi

# 3a. A second dirty rescue on the same day creates a subfolder and never overwrites the earlier rescue
echo "second-edit" >>"$repo1/file.txt"
echo "second-untracked" >"$repo1/second.tmp"
set +e
out=$(HOME="$rescue_home" env -u FLEET_PULL_CONFIG -u FLEET_PULL_STATE_DIR AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
second_run=$(find "$rescue_dir" -mindepth 1 -maxdepth 1 -type d -name 'run-*' | head -n 1)
if [ "$ec" -eq 0 ] \
  && [ -z "$(git -C "$repo1" status --porcelain)" ] \
  && grep -qF "+edited-line" "$rescue_dir/tracked.patch" \
  && [ -n "$second_run" ] \
  && grep -qF "+second-edit" "$second_run/tracked.patch" \
  && [ "$(cat "$second_run/untracked/second.tmp" 2>/dev/null)" = "second-untracked" ]; then
  ok "second rescue on the same day preserves earlier rescue files"
else
  bad "second rescue on same day failed (ec=$ec, second_run=$second_run): $out"
fi

# 3b. Untracked files alone are rescued and cleaned without failing the pull
echo scratch >"$repo1/untracked.tmp"
set +e
out=$(env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
rm -f "$repo1/untracked.tmp"
[ "$ec" -eq 0 ] && ! grep -qi "dirty" <<<"$out" \
  && ok "untracked files alone do not fail the pull" \
  || bad "untracked files should not fail the pull (ec=$ec): $out"

# 3c. Negative path: dirty checkout held open by a live process fails closed without losing data
echo "held-edit" >>"$repo1/file.txt"
echo "held-staged" >"$repo1/staged.txt"
git -C "$repo1" add staged.txt
echo "held-untracked" >"$repo1/untracked.tmp"
sum_before=$(cat "$repo1/file.txt" "$repo1/staged.txt" "$repo1/untracked.tmp" "$repo1/fileServer/sales/keep.png" | git hash-object --stdin)
head_before=$(git -C "$repo1" rev-parse HEAD)
status_before=$(git -C "$repo1" status --porcelain)
(cd "$repo1" && exec sleep 30) &
holder_pid=$!
lsof_real=$(command -v lsof || echo /usr/sbin/lsof)
for _ in 1 2 3 4 5 6 7 8 9 10; do
  "$lsof_real" -w -a -p "$holder_pid" -d cwd -Fn 2>/dev/null | grep -qF "repo1" && break
  sleep 0.2
done
set +e
out=$(env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
kill "$holder_pid" 2>/dev/null || true
wait "$holder_pid" 2>/dev/null || true
sum_after=$(cat "$repo1/file.txt" "$repo1/staged.txt" "$repo1/untracked.tmp" "$repo1/fileServer/sales/keep.png" | git hash-object --stdin)
if [ "$ec" -ne 0 ] && grep -qF "$repo1" <<<"$out" && grep -qi "held open" <<<"$out" \
  && [ "$sum_after" = "$sum_before" ] && [ "$(git -C "$repo1" rev-parse HEAD)" = "$head_before" ] \
  && [ "$(git -C "$repo1" status --porcelain)" = "$status_before" ]; then
  ok "held-open dirty checkout fails closed and preserves all edits and gitignored files"
else
  bad "held-open dirty checkout should fail closed without losing data (ec=$ec): $out"
fi

# 3d. Negative path: missing or failing lsof fails closed without losing data
set +e
out=$(FLEET_PULL_LSOF="$tmp/no-such-lsof" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
sum_after=$(cat "$repo1/file.txt" "$repo1/staged.txt" "$repo1/untracked.tmp" "$repo1/fileServer/sales/keep.png" | git hash-object --stdin)
if [ "$ec" -ne 0 ] && grep -qi "lsof unavailable" <<<"$out" && [ "$sum_after" = "$sum_before" ]; then
  ok "missing lsof fails closed without losing data"
else
  bad "missing lsof should fail closed (ec=$ec): $out"
fi

bad_lsof="$tmp/bad-lsof"
printf '#!/usr/bin/env bash\nexit 2\n' >"$bad_lsof"
chmod +x "$bad_lsof"
set +e
out=$(FLEET_PULL_LSOF="$bad_lsof" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
sum_after=$(cat "$repo1/file.txt" "$repo1/staged.txt" "$repo1/untracked.tmp" "$repo1/fileServer/sales/keep.png" | git hash-object --stdin)
if [ "$ec" -ne 0 ] && grep -qi "lsof failed" <<<"$out" && [ "$sum_after" = "$sum_before" ]; then
  ok "failing lsof fails closed without losing data"
else
  bad "failing lsof should fail closed (ec=$ec): $out"
fi

# 3e. Negative path: rescue failure (blocked rescue path) fails closed without losing data
blocked_state="$tmp/blocked-state"
mkdir -p "$blocked_state/agent-state-untracked-$rescue_today"
echo "blocker" >"$blocked_state/agent-state-untracked-$rescue_today/repo1"
set +e
out=$(FLEET_PULL_STATE_DIR="$blocked_state" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
sum_after=$(cat "$repo1/file.txt" "$repo1/staged.txt" "$repo1/untracked.tmp" "$repo1/fileServer/sales/keep.png" | git hash-object --stdin)
if [ "$ec" -ne 0 ] && grep -qi "rescue failed" <<<"$out" && [ "$sum_after" = "$sum_before" ] \
  && [ "$(git -C "$repo1" rev-parse HEAD)" = "$head_before" ]; then
  ok "rescue failure fails closed without resetting or losing data"
else
  bad "rescue failure should fail closed without losing data (ec=$ec): $out"
fi

# Clean up repo1 before subsequent tests
git -C "$repo1" rm -q --cached staged.txt
rm -f "$repo1/staged.txt" "$repo1/untracked.tmp"
git -C "$repo1" checkout -q -- file.txt

# 3f. Negative path: dirty AND diverged (unpushed local commit) fails closed without losing local commits
echo "local-unpushed" >>"$repo1/file.txt"
git -C "$repo1" commit -qam local_unpushed_dirty
echo "dirty-on-top" >>"$repo1/file.txt"
ahead_head=$(git -C "$repo1" rev-parse HEAD)
set +e
out=$(env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -ne 0 ] && grep -Eqi "diverged|not fast-forward" <<<"$out" \
  && [ "$(git -C "$repo1" rev-parse HEAD)" = "$ahead_head" ] \
  && grep -qF "dirty-on-top" "$repo1/file.txt"; then
  ok "dirty and diverged main checkout fails closed without losing local commits"
else
  bad "dirty and diverged checkout should fail closed (ec=$ec): $out"
fi
git -C "$repo1" reset -q --hard origin/main

# 3g. Negative path: uncommitted .gitignore addition keeps newly ignored local-data/ untouched (never deleted unrescued)
echo "local-data/" >>"$repo1/.gitignore"
mkdir -p "$repo1/local-data"
echo "keep-local" >"$repo1/local-data/item.txt"
set +e
out=$(env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] \
  && [ "$(cat "$repo1/local-data/item.txt" 2>/dev/null)" = "keep-local" ]; then
  ok "dirty .gitignore reset preserves pre-reset gitignored local-data/ without unrescued deletion"
else
  bad "dirty .gitignore reset deleted local-data/ or failed (ec=$ec): $out"
fi
rm -rf "$repo1/local-data"

# 3h. Negative path: upstream removal of an ignore rule keeps previously ignored files untouched during dirty reset
gi_repo="$tmp/gi-repo"
gi_bare="$tmp/gi-repo.git"
make_repo "$gi_repo" "$gi_bare"
printf 'old-ignored/\n' >"$gi_repo/.gitignore"
git -C "$gi_repo" add .gitignore
git -C "$gi_repo" commit -qm "add old-ignored"
git -C "$gi_repo" push -q origin main
gi_w=$(mktemp -d)
git clone -q "$gi_bare" "$gi_w"
: >"$gi_w/.gitignore"
git -C "$gi_w" commit -qam "drop old-ignored"
git -C "$gi_w" push -q origin main
rm -rf "$gi_w"
gi_tip=$(git --git-dir="$gi_bare" rev-parse refs/heads/main)
mkdir -p "$gi_repo/old-ignored"
echo "keep-old-ignored" >"$gi_repo/old-ignored/asset.txt"
echo "dirty-gi" >>"$gi_repo/file.txt"
gi_state="$tmp/gi-state"
mkdir -p "$gi_state"
printf '{"hosts":[],"repos":["%s"]}\n' "$gi_repo" >"$gi_state/fleet-pull.json"
set +e
out=$(env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$gi_state" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] \
  && [ "$(git -C "$gi_repo" rev-parse HEAD)" = "$gi_tip" ] \
  && [ "$(cat "$gi_repo/old-ignored/asset.txt" 2>/dev/null)" = "keep-old-ignored" ]; then
  ok "upstream ignore rule removal during dirty reset preserves previously ignored files"
else
  bad "upstream ignore rule removal lost ignored files (ec=$ec): $out"
fi

# 3i. Negative path: dirty ~/agent-state reset preserves untracked usage-gate-pauses.json while resetting tracked edits and colliding files
st_repo="$tmp/agent-state-pause"
st_bare="$tmp/agent-state-pause.git"
make_repo "$st_repo" "$st_bare"
printf '{"hosts":[],"repos":[]}\n' >"$st_repo/fleet-pull.json"
git -C "$st_repo" add fleet-pull.json
git -C "$st_repo" commit -qm "add cfg"
git -C "$st_repo" push -q origin main
st_w=$(mktemp -d)
git clone -q "$st_bare" "$st_w"
echo "upstream-collide" >"$st_w/collide.txt"
git -C "$st_w" add collide.txt
git -C "$st_w" commit -qm "add collide"
git -C "$st_w" push -q origin main
rm -rf "$st_w"
st_tip=$(git --git-dir="$st_bare" rev-parse refs/heads/main)
echo '{"pauses":[{"provider":"claude"}]}' >"$st_repo/usage-gate-pauses.json"
echo "local-collide" >"$st_repo/collide.txt"
echo "state-tracked-edit" >>"$st_repo/file.txt"
st_rescue_root="$tmp/st-rescue"
set +e
out=$(FLEET_PULL_STATE_DIR="$st_rescue_root" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$st_repo" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
st_rescue_dir="$st_rescue_root/agent-state-untracked-$rescue_today/agent-state-pause"
if [ "$ec" -eq 0 ] \
  && [ "$(git -C "$st_repo" rev-parse HEAD)" = "$st_tip" ] \
  && [ "$(cat "$st_repo/usage-gate-pauses.json" 2>/dev/null)" = '{"pauses":[{"provider":"claude"}]}' ] \
  && [ "$(cat "$st_repo/collide.txt" 2>/dev/null)" = "upstream-collide" ] \
  && grep -qF "+state-tracked-edit" "$st_rescue_dir/tracked.patch" \
  && [ "$(cat "$st_rescue_dir/untracked/collide.txt" 2>/dev/null)" = "local-collide" ]; then
  ok "dirty agent-state reset rescues tracked edits and colliding files while keeping usage-gate-pauses.json intact"
else
  bad "dirty agent-state reset lost usage-gate-pauses.json or failed (ec=$ec): $out"
fi

# 3j. Staged-then-deleted new file is still captured in staged.patch
echo "staged-only-content" >"$repo1/vanished.txt"
git -C "$repo1" add vanished.txt
rm -f "$repo1/vanished.txt"
van_rescue_root="$tmp/van-rescue"
set +e
out=$(FLEET_PULL_STATE_DIR="$van_rescue_root" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
van_rescue_dir="$van_rescue_root/agent-state-untracked-$rescue_today/repo1"
if [ "$ec" -eq 0 ] \
  && [ -z "$(git -C "$repo1" status --porcelain)" ] \
  && grep -qF "+staged-only-content" "$van_rescue_dir/staged.patch"; then
  ok "staged-then-deleted file is captured in staged.patch before reset"
else
  bad "staged-then-deleted file not captured in staged.patch (ec=$ec): $out"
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
git -C "$repo1" checkout -q -b side-fail
set +e
out=$(HOME="$tmp" PATH="$ssh_ok_bin:$PATH" env -u FLEET_PULL_CONFIG AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1)
ec=$?
set -e
git -C "$repo1" checkout -q main
git -C "$repo1" branch -q -D side-fail
[ "$ec" -ne 0 ] && grep -q "host-unreachable .*repo1 (not on main: side-fail)" <<<"$out" && ! grep -q "unreachable host" <<<"$out" \
  && ok "failing repo on a reachable host is not reported as unreachable" \
  || bad "reachable host with an off-main repo reported wrong (ec=$ec): $out"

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

# 6d. agent_hosts resets dirty and detached repos to origin/main, keeps ignored files, and leaves normal hosts untouched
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
out=$(HOME="$remote_home" PATH="$ssh_ok_bin:$PATH" env -u FLEET_PULL_CONFIG -u FLEET_PULL_STATE_DIR AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" --host host-normal 2>&1)
ec=$?
set -e
normal_rescue="$remote_home/.local/state/agent-team/agent-state-untracked-$rescue_today/repo-dirty"
[ "$ec" -ne 0 ] \
  && [ "$(git -C "$dirty_repo" rev-parse HEAD)" = "$dirty_tip" ] \
  && [ -z "$(git -C "$dirty_repo" status --porcelain)" ] \
  && [ -f "$dirty_repo/ignored.env" ] && [ ! -e "$dirty_repo/untracked.txt" ] \
  && grep -qF "+uncommitted" "$normal_rescue/tracked.patch" \
  && [ "$(cat "$normal_rescue/untracked/untracked.txt" 2>/dev/null)" = "scratch" ] \
  && grep -q "fail host-normal .*repo-detached (not on main: detached" <<<"$out" \
  && ok "normal host rescues and resets dirty main repo (keeping ignored files) while failing detached repo" \
  || bad "normal host dirty rescue or detached fail wrong (ec=$ec): $out"

# Re-dirty repo-dirty so host-agent exercises its rescue-then-reset path too
echo uncommitted_agent >>"$dirty_repo/file.txt"
echo scratch_agent >"$dirty_repo/untracked.txt"
cat >"$state1/fleet-pull.json" <<'EOF'
{"hosts":["host-agent"],"agent_hosts":["host-agent"],"repos":["~/repo-dirty","~/repo-detached"]}
EOF
git -C "$state1" commit -qam agent_host_cfg
git -C "$state1" push -q origin main
set +e
out=$(HOME="$remote_home" PATH="$ssh_ok_bin:$PATH" env -u FLEET_PULL_CONFIG -u FLEET_PULL_STATE_DIR AGENT_STATE_DIR="$state1" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" --host host-agent 2>&1)
ec=$?
set -e
[ "$(git -C "$dirty_repo" branch --show-current)" = main ] \
  && [ "$(git -C "$dirty_repo" rev-parse HEAD)" = "$dirty_tip" ] \
  && [ -z "$(git -C "$dirty_repo" status --porcelain)" ] \
  && [ "$(git -C "$detached_repo" branch --show-current)" = main ] \
  && [ "$(git -C "$detached_repo" rev-parse HEAD)" = "$detached_tip" ] \
  && [ -z "$(git -C "$detached_repo" status --porcelain)" ] \
  && grep -q "ok   host-agent .*repo-dirty $dirty_short (reset)" <<<"$out" \
  && grep -q "ok   host-agent .*repo-detached $detached_short (reset)" <<<"$out" \
  && ! grep -q "agent-state .* (reset)" <<<"$out" \
  && ok "dirty and detached repos on agent host end on origin/main clean and report reset" \
  || bad "agent host repos not reset to origin/main clean (ec=$ec): $out"

[ -f "$dirty_repo/ignored.env" ] && [ ! -e "$dirty_repo/untracked.txt" ] \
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
