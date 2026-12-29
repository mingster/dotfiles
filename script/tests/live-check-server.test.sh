#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
# shellcheck disable=SC1091
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# Unit tests for script/live-check-server.sh.
set -euo pipefail

here=$(cd "$(dirname "$0")/../.." && pwd)
SUT="$here/script/live-check-server.sh"
tmp=$(mktemp -d)

cleanup() {
  if [ -d "$tmp/state" ]; then
    bash "$SUT" --state-dir "$tmp/state" stop >/dev/null 2>&1 || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok - $1"; }
bad() { fail=$((fail + 1)); echo "not ok - $1" >&2; }

port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
url="http://127.0.0.1:${port}"
state_dir="$tmp/state"
start_count_file="$tmp/start-count"
echo 0 > "$start_count_file"

# Set up bare origin repo and local shared checkout
origin_repo="$tmp/origin.git"
checkout_dir="$tmp/checkout"
git init -q --bare "$origin_repo"
git init -q "$checkout_dir"
git -C "$checkout_dir" config user.email "test@example.com"
git -C "$checkout_dir" config user.name "Test"
git -C "$checkout_dir" checkout -q -b main
echo "v1" > "$checkout_dir/index.txt"
git -C "$checkout_dir" add index.txt
git -C "$checkout_dir" commit -qm "initial main"
git -C "$checkout_dir" remote add origin "$origin_repo"
git -C "$checkout_dir" push -q -u origin main
sha1=$(git -C "$checkout_dir" rev-parse HEAD)

start_cmd="cnt=\$(cat '$start_count_file'); echo \$((cnt + 1)) > '$start_count_file'; exec python3 -m http.server '$port' --bind 127.0.0.1"

# 1. Starts server once when down, runs verifier command, and releases lock while keeping server up
out1=$(bash "$SUT" \
  --host local \
  --dir "$checkout_dir" \
  --port "$port" \
  --url "$url" \
  --state-dir "$state_dir" \
  --start-cmd "$start_cmd" \
  --ready-seconds 15 \
  -- bash -c 'printf "url=%s sha=%s pid=%s\n" "$LIVE_CHECK_URL" "$LIVE_CHECK_SHA" "$LIVE_CHECK_PID"' 2>"$tmp/err1")

if [[ "$out1" == *"url=${url} sha=${sha1}"* ]] \
  && grep -q "started server" "$tmp/err1" \
  && [ "$(cat "$start_count_file")" -eq 1 ] \
  && [ ! -d "$state_dir/lock" ] \
  && bash "$SUT" --dir "$checkout_dir" --state-dir "$state_dir" --port "$port" --url "$url" status >/dev/null; then
  ok "starts shared server on main, runs verifier command, releases lock, keeps server up"
else
  bad "starts shared server on main (out=$out1 err=$(cat "$tmp/err1"))"
fi
pid1=$(cat "$state_dir/server.pid")

# 2. Second verifier run reuses running server on same main SHA without restarting
out2=$(bash "$SUT" \
  --host local \
  --dir "$checkout_dir" \
  --port "$port" \
  --url "$url" \
  --state-dir "$state_dir" \
  --start-cmd "$start_cmd" \
  --ready-seconds 15 \
  -- bash -c 'printf "pid=%s sha=%s\n" "$LIVE_CHECK_PID" "$LIVE_CHECK_SHA"' 2>"$tmp/err2")

if [[ "$out2" == "pid=${pid1} sha=${sha1}" ]] \
  && grep -q "reusing server" "$tmp/err2" \
  && [ "$(cat "$start_count_file")" -eq 1 ]; then
  ok "reuses running server when origin/main SHA matches"
else
  bad "reuses running server (out=$out2 err=$(cat "$tmp/err2") count=$(cat "$start_count_file"))"
fi

# 3. Advancing origin/main restarts the server on the new main SHA
work_clone="$tmp/work-clone"
git clone -q -b main "$origin_repo" "$work_clone"
git -C "$work_clone" config user.email "test@example.com"
git -C "$work_clone" config user.name "Test"
echo "v2" > "$work_clone/index.txt"
git -C "$work_clone" commit -am "advance main" -q
git -C "$work_clone" push -q origin main
sha2=$(git -C "$work_clone" rev-parse HEAD)

out3=$(bash "$SUT" \
  --host local \
  --dir "$checkout_dir" \
  --port "$port" \
  --url "$url" \
  --state-dir "$state_dir" \
  --start-cmd "$start_cmd" \
  --ready-seconds 15 \
  -- bash -c 'printf "sha=%s body=%s\n" "$LIVE_CHECK_SHA" "$(curl -fsS "$LIVE_CHECK_URL/index.txt")"' 2>"$tmp/err3")

if [[ "$out3" == "sha=${sha2} body=v2" ]] \
  && [ "$(cat "$start_count_file")" -eq 2 ]; then
  ok "restarts server on latest origin/main when main advances"
else
  bad "restarts server when origin/main advances (out=$out3 err=$(cat "$tmp/err3"))"
fi

# 4. Reclaims stale lock from dead PID
mkdir -p "$state_dir/lock"
echo 999999 > "$state_dir/lock/pid"
if bash "$SUT" \
  --host local \
  --dir "$checkout_dir" \
  --port "$port" \
  --url "$url" \
  --state-dir "$state_dir" \
  --start-cmd "$start_cmd" \
  -- true 2>/dev/null; then
  ok "reclaims stale lock from dead PID"
else
  bad "reclaims stale lock from dead PID"
fi

# 5. Waits when lock is held by a live process, then proceeds once released
sleep 30 &
holder_pid=$!
mkdir -p "$state_dir/lock"
echo "$holder_pid" > "$state_dir/lock/pid"
(
  sleep 2
  rm -rf "$state_dir/lock"
) &
releaser_pid=$!

if bash "$SUT" \
  --host local \
  --dir "$checkout_dir" \
  --port "$port" \
  --url "$url" \
  --state-dir "$state_dir" \
  --start-cmd "$start_cmd" \
  --wait-seconds 6 \
  --poll-seconds 1 \
  -- true 2>"$tmp/err5"; then
  ok "waits on live lock holder and proceeds after release"
else
  bad "waits on live lock holder (err=$(cat "$tmp/err5"))"
fi
wait "$releaser_pid" 2>/dev/null || true

# 6. Exits 75 naming the 30m wait limit when lock remains held past --wait-seconds
mkdir -p "$state_dir/lock"
echo "$holder_pid" > "$state_dir/lock/pid"
set +e
bash "$SUT" \
  --host local \
  --dir "$checkout_dir" \
  --port "$port" \
  --url "$url" \
  --state-dir "$state_dir" \
  --start-cmd "$start_cmd" \
  --wait-seconds 2 \
  --poll-seconds 1 \
  -- true 2>"$tmp/err6"
rc6=$?
set -e
rm -rf "$state_dir/lock"
kill "$holder_pid" 2>/dev/null || true
wait "$holder_pid" 2>/dev/null || true

if [ "$rc6" -eq 75 ] \
  && grep -q "30m wait limit" "$tmp/err6" \
  && bash "$SUT" --dir "$checkout_dir" --state-dir "$state_dir" --port "$port" --url "$url" status >/dev/null; then
  ok "exits 75 naming 30m wait limit on lock timeout without stopping running server"
else
  bad "lock timeout exit code or message (rc=$rc6 err=$(cat "$tmp/err6"))"
fi

# 7. Reads per-host config via apply-local-overlay.py (ship.local.json overlay) and supports acquire/release
local_cfg="$tmp/ship.local.json"
cat > "$local_cfg" <<EOF
{
  "live_check_server": {
    "example-org/sample-web": {
      "host": "local",
      "dir": "$checkout_dir",
      "port": $port,
      "url": "$url",
      "start_cmd": "$start_cmd",
      "state_dir": "$state_dir",
      "wait_seconds": 1800
    }
  }
}
EOF

acq_out=$(bash "$SUT" --config "$local_cfg" --repo "example-org/sample-web" acquire 2>"$tmp/err7")
tok7=$(printf '%s\n' "$acq_out" | sed -n 's/^LIVE_CHECK_TOKEN=//p')
if [[ "$acq_out" == *"LIVE_CHECK_URL=${url}"* ]] \
  && [ -n "$tok7" ] \
  && [ -d "$state_dir/lock" ] \
  && bash "$SUT" --config "$local_cfg" --repo "example-org/sample-web" --token "$tok7" release \
  && [ ! -d "$state_dir/lock" ]; then
  ok "reads config from ship.local.json overlay and supports acquire/release"
else
  bad "ship.local.json overlay acquire/release (out=$acq_out err=$(cat "$tmp/err7"))"
fi

# 8. Remote host delegation via ssh
mkdir -p "$tmp/bin"
cat > "$tmp/bin/ssh" <<'EOF'
#!/usr/bin/env bash
printf 'SSH_HOST=%s SSH_CMD=%s\n' "$1" "$2"
EOF
chmod +x "$tmp/bin/ssh"

ssh_out=$(PATH="$tmp/bin:$PATH" bash "$SUT" \
  --host "remote-box" \
  --repo "example-org/sample-web" \
  -- status)
if [[ "$ssh_out" == *"SSH_HOST=remote-box"* ]] && [[ "$ssh_out" == *"--host local"* ]]; then
  ok "delegates to remote live-check host over ssh when host is non-local"
else
  bad "remote ssh delegation (out=$ssh_out)"
fi

# 9. acquire keeps the lock after the calling shell exits (no PPID ownership)
sh -c "bash '$SUT' --host local --dir '$checkout_dir' --port '$port' --url '$url' --state-dir '$state_dir' --start-cmd '$start_cmd' acquire >'$tmp/acq9' 2>/dev/null"
tok9=$(sed -n 's/^LIVE_CHECK_TOKEN=//p' "$tmp/acq9")
set +e
bash "$SUT" --host local --dir "$checkout_dir" --port "$port" --url "$url" --state-dir "$state_dir" \
  --start-cmd "$start_cmd" --wait-seconds 2 --poll-seconds 1 -- true 2>"$tmp/err9"
rc9=$?
set -e
if [ -n "$tok9" ] && [ "$rc9" -eq 75 ] && [ -d "$state_dir/lock" ]; then
  ok "acquire keeps the lock after the caller's shell exits"
else
  bad "acquire lock lost after caller exit (tok=$tok9 rc=$rc9 err=$(cat "$tmp/err9"))"
fi

# 10. release refuses to delete a lock it does not own
set +e
bash "$SUT" --state-dir "$state_dir" release 2>/dev/null
rc10a=$?
bash "$SUT" --state-dir "$state_dir" --token wrong-token release 2>/dev/null
rc10b=$?
set -e
still=0
[ -d "$state_dir/lock" ] && still=1
bash "$SUT" --state-dir "$state_dir" --token "$tok9" release 2>/dev/null
if [ "$rc10a" -ne 0 ] && [ "$rc10b" -ne 0 ] && [ "$still" -eq 1 ] && [ ! -d "$state_dir/lock" ]; then
  ok "release refuses a lock it does not own and frees it for the owner"
else
  bad "release ownership (rc=$rc10a/$rc10b still=$still)"
fi

# 11. Remote host resolves its own state dir, not the caller's local TMPDIR
ssh_out11=$(TMPDIR="$tmp/caller-tmp" PATH="$tmp/bin:$PATH" bash "$SUT" \
  --host "remote-box" \
  --repo "example-org/sample-web" \
  status)
if [[ "$ssh_out11" == *"SSH_HOST=remote-box"* ]] \
  && [[ "$ssh_out11" != *"caller-tmp"* ]] \
  && [[ "$ssh_out11" != *"--state-dir"* ]]; then
  ok "remote host does not receive the caller's local state dir"
else
  bad "remote state dir leaked (out=$ssh_out11)"
fi

# 12. No checkout for this host (no --dir, no env, empty ship.local.json): status exits 3 and names the missing key
empty_cfg="$tmp/empty-ship.local.json"
echo '{}' > "$empty_cfg"
set +e
env -u LIVE_CHECK_DIR bash "$SUT" --config "$empty_cfg" --repo "example-org/sample-web" \
  --state-dir "$tmp/state12" status >"$tmp/out12" 2>"$tmp/err12"
rc12=$?
set -e
if [ "$rc12" -eq 3 ] && grep -q 'live_check_server\.example-org/sample-web\.dir' "$tmp/err12"; then
  ok "missing checkout config exits 3 and names live_check_server.<repo>.dir"
else
  bad "missing checkout config (rc=$rc12 err=$(cat "$tmp/err12"))"
fi

# 13. --ref is documented, and --ref with no value exits 2 without touching the server
pid_before=$(cat "$state_dir/server.pid")
sha_before=$(cat "$state_dir/server.sha")
set +e
bash "$SUT" --help >"$tmp/out13h" 2>"$tmp/err13h"
rc13h=$?
bash "$SUT" --host local --dir "$checkout_dir" --port "$port" --url "$url" \
  --state-dir "$state_dir" --start-cmd "$start_cmd" --ref >"$tmp/out13" 2>"$tmp/err13"
rc13=$?
set -e
if [ "$rc13h" -eq 0 ] && grep -q -- '--ref <sha|ref>' "$tmp/err13h" \
  && [ "$rc13" -eq 2 ] && grep -q 'needs a value' "$tmp/err13" \
  && [ "$(cat "$state_dir/server.pid")" = "$pid_before" ] \
  && [ "$(cat "$state_dir/server.sha")" = "$sha_before" ] \
  && kill -0 "$pid_before" 2>/dev/null; then
  ok "--ref is documented and a missing value exits 2 without stopping the server"
else
  bad "--ref usage or missing value (help=$rc13h rc=$rc13 err=$(cat "$tmp/err13"))"
fi

# 14. --ref <sha> detaches to that commit and restarts when server.sha differs
git -C "$work_clone" checkout -q -b pr-head
echo "pr" > "$work_clone/index.txt"
git -C "$work_clone" add index.txt
git -C "$work_clone" commit -qm "pr head"
git -C "$work_clone" push -q origin pr-head
sha_pr=$(git -C "$work_clone" rev-parse HEAD)
count_before=$(cat "$start_count_file")

out14=$(bash "$SUT" \
  --host local \
  --dir "$checkout_dir" \
  --port "$port" \
  --url "$url" \
  --state-dir "$state_dir" \
  --start-cmd "$start_cmd" \
  --ready-seconds 15 \
  --ref "$sha_pr" \
  -- bash -c 'printf "sha=%s body=%s\n" "$LIVE_CHECK_SHA" "$(curl -fsS "$LIVE_CHECK_URL/index.txt")"' 2>"$tmp/err14")

if [[ "$out14" == "sha=${sha_pr} body=pr" ]] \
  && [ "$(cat "$state_dir/server.sha")" = "$sha_pr" ] \
  && [ "$(cat "$start_count_file")" -eq $((count_before + 1)) ] \
  && grep -q "started server" "$tmp/err14" \
  && [ ! -d "$state_dir/lock" ]; then
  ok "restarts the server on --ref when server.sha differs"
else
  bad "restart on --ref (out=$out14 err=$(cat "$tmp/err14") sha=$(cat "$state_dir/server.sha" 2>/dev/null))"
fi
pid_pr=$(cat "$state_dir/server.pid")

# 15. The same sha reuses the running server, including via LIVE_CHECK_REF
out15=$(bash "$SUT" \
  --host local \
  --dir "$checkout_dir" \
  --port "$port" \
  --url "$url" \
  --state-dir "$state_dir" \
  --start-cmd "$start_cmd" \
  --ready-seconds 15 \
  --ref "$sha_pr" \
  -- bash -c 'printf "pid=%s sha=%s\n" "$LIVE_CHECK_PID" "$LIVE_CHECK_SHA"' 2>"$tmp/err15")
out15e=$(LIVE_CHECK_REF="$sha_pr" bash "$SUT" \
  --host local \
  --dir "$checkout_dir" \
  --port "$port" \
  --url "$url" \
  --state-dir "$state_dir" \
  --start-cmd "$start_cmd" \
  --ready-seconds 15 \
  -- bash -c 'printf "pid=%s sha=%s\n" "$LIVE_CHECK_PID" "$LIVE_CHECK_SHA"' 2>"$tmp/err15e")

if [[ "$out15" == "pid=${pid_pr} sha=${sha_pr}" ]] \
  && [[ "$out15e" == "pid=${pid_pr} sha=${sha_pr}" ]] \
  && grep -q "reusing server" "$tmp/err15" \
  && grep -q "reusing server" "$tmp/err15e" \
  && [ "$(cat "$start_count_file")" -eq $((count_before + 1)) ]; then
  ok "reuses the server when --ref or LIVE_CHECK_REF already matches server.sha"
else
  bad "reuse on --ref (out=$out15 env=$out15e count=$(cat "$start_count_file"))"
fi

# 16. An unresolvable ref fails by name, leaves the server running, and drops the lock
set +e
bash "$SUT" \
  --host local \
  --dir "$checkout_dir" \
  --port "$port" \
  --url "$url" \
  --state-dir "$state_dir" \
  --start-cmd "$start_cmd" \
  --ready-seconds 15 \
  --ref deadbeef0000 \
  -- true >"$tmp/out16" 2>"$tmp/err16"
rc16=$?
set -e
body16=$(curl -fsS "$url/index.txt" || true)
if [ "$rc16" -ne 0 ] \
  && grep -q 'deadbeef0000' "$tmp/err16" \
  && [ "$(cat "$state_dir/server.pid")" = "$pid_pr" ] \
  && [ "$(cat "$state_dir/server.sha")" = "$sha_pr" ] \
  && [ "$body16" = "pr" ] \
  && [ ! -d "$state_dir/lock" ] \
  && [ "$(cat "$start_count_file")" -eq $((count_before + 1)) ]; then
  ok "unresolvable --ref names the ref, leaves the server up, and releases the lock"
else
  bad "unresolvable --ref (rc=$rc16 err=$(cat "$tmp/err16") body=$body16 lock=$( [ -d "$state_dir/lock" ] && echo held || echo free))"
fi

# 17. A remote host receives --ref on the delegated command
ssh_out17=$(PATH="$tmp/bin:$PATH" bash "$SUT" \
  --host "remote-box" \
  --repo "example-org/sample-web" \
  --ref "$sha_pr" \
  -- status)
if [[ "$ssh_out17" == *"SSH_HOST=remote-box"* ]] && [[ "$ssh_out17" == *"--ref"* ]] && [[ "$ssh_out17" == *"$sha_pr"* ]]; then
  ok "forwards --ref to the remote live-check host"
else
  bad "remote --ref forwarding (out=$ssh_out17)"
fi

# 18. A run lock records its holder, and a killed holder's lock is reaped at once with one warning (#2965)
sut=(bash "$SUT" --host local --dir "$checkout_dir" --port "$port" --url "$url"
  --state-dir "$state_dir" --start-cmd "$start_cmd" --poll-seconds 1)
ORCA_DISPATCH_ID=ctx_run ORCA_TERMINAL_HANDLE=term_run "${sut[@]}" -- sleep 30 2>/dev/null &
run_pid=$!
for _ in $(seq 1 100); do
  [ -f "$state_dir/lock/pid" ] && break
  sleep 0.1
done
owner18=$(cat "$state_dir/lock/owner" 2>/dev/null || true)
set +e
"${sut[@]}" --wait-seconds 1 -- true 2>"$tmp/err18live"
rc18live=$?
set -e
held18=$(cat "$state_dir/lock/owner" 2>/dev/null || true)
child18=$(pgrep -P "$run_pid" 2>/dev/null || true)
kill -9 "$run_pid" 2>/dev/null || true
wait "$run_pid" 2>/dev/null || true
[ -z "$child18" ] || kill "$child18" 2>/dev/null || true
# An unexpired lease on the dead run lock must not delay the reap.
[ ! -d "$state_dir/lock" ] || echo $(($(date +%s) + 3600)) > "$state_dir/lock/expires"
set +e
"${sut[@]}" --wait-seconds 0 -- true 2>"$tmp/err18"
rc18=$?
set -e
if [ "$owner18" = "$(printf 'mode=run\npid=%s\ndispatch=ctx_run\nterminal=term_run' "$run_pid")" ] \
  && [ "$rc18live" -eq 75 ] && [ "$held18" = "$owner18" ]; then
  ok "a live run holder is recorded in lock/owner and its lock is never stolen"
else
  bad "live run holder (rc=$rc18live owner=$owner18 held=$held18 err=$(cat "$tmp/err18live"))"
fi
if [ "$rc18" -eq 0 ] && [ "$(grep -c "reaping stale lock: run holder pid $run_pid is dead" "$tmp/err18")" -eq 1 ] \
  && [ ! -d "$state_dir/lock" ]; then
  ok "a dead run holder's lock is reaped without waiting for expires"
else
  bad "dead run holder reap (rc=$rc18 err=$(cat "$tmp/err18"))"
fi
rm -rf "$state_dir/lock"

# 19. acquire defaults to a 600s lease, names its dispatch, and is not reaped though its process has exited
before19=$(date +%s)
tok19=$(env -u LIVE_CHECK_LEASE_SECONDS ORCA_DISPATCH_ID=ctx_acq ORCA_TERMINAL_HANDLE=term_acq "${sut[@]}" acquire 2>/dev/null | sed -n 's/^LIVE_CHECK_TOKEN=//p')
after19=$(date +%s)
owner19=$(cat "$state_dir/lock/owner" 2>/dev/null || true)
expires19=$(cat "$state_dir/lock/expires" 2>/dev/null || echo 0)
set +e
"${sut[@]}" --wait-seconds 1 -- true 2>"$tmp/err19"
rc19=$?
set -e
if [[ "$owner19" == "mode=acquire"$'\n'"pid="*$'\n'"dispatch=ctx_acq"$'\n'"terminal=term_acq" ]] \
  && [ "$expires19" -ge $((before19 + 600)) ] && [ "$expires19" -le $((after19 + 600)) ] \
  && [ "$rc19" -eq 75 ] && [ -d "$state_dir/lock" ]; then
  ok "acquire records its dispatch and holds an unexpired 600s lease after its process exits"
else
  bad "acquire owner or lease (rc=$rc19 owner=$owner19 expires=$expires19 err=$(cat "$tmp/err19"))"
fi
"${sut[@]}" --token "$tok19" release || true
env -u ORCA_DISPATCH_ID -u ORCA_TERMINAL_HANDLE "${sut[@]}" acquire >"$tmp/acq19" 2>/dev/null
if [ -f "$state_dir/lock/owner" ] && ! grep -Eq '^(dispatch|terminal)=' "$state_dir/lock/owner"; then
  ok "no dispatch or terminal line is written when Orca sets neither"
else
  bad "dispatch or terminal line without the Orca variables"
fi
"${sut[@]}" --token "$(sed -n 's/^LIVE_CHECK_TOKEN=//p' "$tmp/acq19")" release || true

# 20. The dispatch and terminal reach the remote host, where the lock is written
ssh_out20=$(ORCA_DISPATCH_ID=ctx_remote ORCA_TERMINAL_HANDLE=term_remote PATH="$tmp/bin:$PATH" bash "$SUT" --host "remote-box" --repo "example-org/sample-web" acquire)
if [[ "$ssh_out20" == *"SSH_CMD=ORCA_DISPATCH_ID=ctx_remote ORCA_TERMINAL_HANDLE=term_remote \$HOME/dotfiles/script/live-check-server.sh --host local"* ]]; then
  ok "forwards the dispatch ID and terminal to the remote live-check host"
else
  bad "remote dispatch forwarding (out=$ssh_out20)"
fi

# 21. A settled Orca dispatch acquire lock is auto-reaped even with an unexpired lease,
# while an active live dispatch lock is still refused with exit 75 (#3176).
orca_stub="$tmp/orca-stub"
cat > "$orca_stub" <<'EOF'
#!/usr/bin/env bash
dispatch=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dispatch) dispatch="${2:-}"; shift 2 ;;
    *) shift ;;
  esac
done
case "$dispatch" in
  ctx_settled)
    printf '{"ok":true,"result":{"worker":{"dispatchId":"ctx_settled","state":"succeeded","liveness":"exited"}}}\n'
    ;;
  ctx_active)
    printf '{"ok":true,"result":{"worker":{"dispatchId":"ctx_active","state":"ready","liveness":"live"}}}\n'
    ;;
  *)
    printf '{"ok":false,"error":"not found"}\n'
    ;;
esac
EOF
chmod +x "$orca_stub"

tok21a=$(ORCA_DISPATCH_ID=ctx_active ORCA_TERMINAL_HANDLE=term_active "${sut[@]}" --lease-seconds 600 acquire 2>/dev/null | sed -n 's/^LIVE_CHECK_TOKEN=//p')
set +e
ORCA_CLI_COMMAND="$orca_stub" "${sut[@]}" --wait-seconds 0 -- true 2>"$tmp/err21a"
rc21a=$?
set -e
if [ "$rc21a" -eq 75 ] && [ -d "$state_dir/lock" ]; then
  ok "refuses to reap an acquire lock held by an active live dispatch"
else
  bad "active dispatch acquire lock should refuse (rc=$rc21a err=$(cat "$tmp/err21a"))"
fi
"${sut[@]}" --token "$tok21a" release || true

ORCA_DISPATCH_ID=ctx_settled ORCA_TERMINAL_HANDLE=term_settled "${sut[@]}" --lease-seconds 600 acquire >/dev/null 2>&1
set +e
ORCA_CLI_COMMAND="$orca_stub" "${sut[@]}" --wait-seconds 0 -- true 2>"$tmp/err21b"
rc21b=$?
set -e
if [ "$rc21b" -eq 0 ] \
  && grep -q 'reaping stale lock: acquire dispatch ctx_settled is settled' "$tmp/err21b" \
  && [ ! -d "$state_dir/lock" ]; then
  ok "auto-reaps a settled Orca dispatch acquire lock before lease expiry"
else
  bad "settled dispatch acquire lock was not reaped (rc=$rc21b err=$(cat "$tmp/err21b"))"
fi

# 22. An orphaned empty lock directory past the grace window is auto-reaped (#3176).
mkdir -p "$state_dir/lock"
set +e
LIVE_CHECK_ORPHAN_GRACE_SECONDS=0 "${sut[@]}" --wait-seconds 0 -- true 2>"$tmp/err22"
rc22=$?
set -e
if [ "$rc22" -eq 0 ] \
  && grep -q 'reaping stale lock: orphaned lock directory without metadata' "$tmp/err22" \
  && [ ! -d "$state_dir/lock" ]; then
  ok "auto-reaps an orphaned empty lock directory past grace window"
else
  bad "orphaned empty lock directory was not reaped (rc=$rc22 err=$(cat "$tmp/err22"))"
fi

bash "$SUT" --state-dir "$state_dir" stop >/dev/null 2>&1 || true

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
