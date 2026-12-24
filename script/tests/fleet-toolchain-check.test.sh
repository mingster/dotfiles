#!/usr/bin/env bash
# fleet-toolchain-check.sh with stubbed versions, fake ssh, and fake tools (no network).
# The fake ssh runs lib/toolchain-probe.sh as it is.
# Version comparison, --apply, --update-agy, the peer and Orca upgrades, and the arguments. The other parts are
# fleet-toolchain-check-{probe,orca-daemon,verdict,toolchain-path}.test.sh (#2900).
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
. "$here/tests/lib/asdf-pin.sh"
# shellcheck source=script/tests/lib/fleet-toolchain-fixture.sh disable=SC1091
. "$here/tests/lib/fleet-toolchain-fixture.sh"

out=$("$here/fleet-toolchain-check.sh" 2>&1)
check "older orca on worker-a is reported against the coordinator" "$(echo "$out" | grep -q 'worker-a orca 1.4.251 is below coord-a 1.4.253'; echo $?)"
check "coord-a at latest is quiet for orca" "$(echo "$out" | grep -q 'coord-a orca' && echo 1 || echo 0)"
line_cnt=$(printf '%s\n' "$out" | wc -l | tr -d ' ')
check "same bun and node produce no extra lines" "$([ "$line_cnt" = 1 ] && echo 0 || echo 1)"

export FLEET_TOOLCHAIN_LATEST_ORCA=1.4.254
export FLEET_TOOLCHAIN_VERSIONS="{
  \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
  \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}
}"
out_or=$(FLEET_TOOLCHAIN_LATEST_ORCA=1.4.254 FLEET_TOOLCHAIN_VERSIONS="$FLEET_TOOLCHAIN_VERSIONS" \
  FLEET_PULL_CONFIG="$FLEET_PULL_CONFIG" FLEET_TOOLCHAIN_RUN="$FLEET_TOOLCHAIN_RUN" \
  DOTFILES_DIR="$DOTFILES_DIR" "$here/fleet-toolchain-check.sh" 2>&1)
check "842 peer level with the coordinator is quiet when both trail latest" \
  "$(echo "$out_or" | grep -q 'worker-a orca' && echo 1 || echo 0)"
check "842 coordinator below latest is still reported" \
  "$(echo "$out_or" | grep -q 'coord-a orca 1.4.253 is below latest 1.4.254'; echo $?)"

# 842: a peer ahead of the coordinator is drift; the coordinator is never below a peer
ahead_out=$(FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 FLEET_TOOLCHAIN_VERSIONS="{
  \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
  \"worker-a\": {${base_tools/2.1.319/2.1.320}, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}
}" "$here/fleet-toolchain-check.sh" 2>&1)
check "842 peer ahead of the coordinator is reported as drift" \
  "$(echo "$ahead_out" | grep -q 'worker-a claude 2.1.320 is above coord-a 2.1.319'; echo $?)"
check "842 coordinator is not reported below a peer" \
  "$(echo "$ahead_out" | grep -q 'coord-a claude' && echo 1 || echo 0)"

export FLEET_TOOLCHAIN_LATEST_ORCA=1.4.251
export FLEET_TOOLCHAIN_VERSIONS="{
  \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
  \"worker-a\": {$base_tools, \"orca\": \"1.4.251\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}
}"
out_floor=$(FLEET_TOOLCHAIN_LATEST_ORCA=1.4.251 FLEET_TOOLCHAIN_VERSIONS="$FLEET_TOOLCHAIN_VERSIONS" \
  FLEET_PULL_CONFIG="$FLEET_PULL_CONFIG" FLEET_TOOLCHAIN_RUN="$FLEET_TOOLCHAIN_RUN" \
  DOTFILES_DIR="$DOTFILES_DIR" "$here/fleet-toolchain-check.sh" 2>&1)
check "677 host below coordinator floor is reported" \
  "$(echo "$out_floor" | grep -q 'worker-a orca 1.4.251 is below coord-a 1.4.253'; echo $?)"

# 842: with no coordinator version for a tool, a peer falls back to latest
nofloor_out=$(FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 FLEET_TOOLCHAIN_VERSIONS="{
  \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"node\": \"24.22.1\"},
  \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.3\", \"node\": \"24.22.1\"}
}" "$here/fleet-toolchain-check.sh" 2>&1)
check "842 peer falls back to latest when the coordinator has no version" \
  "$(echo "$nofloor_out" | grep -q 'worker-a bun 1.4.3 is below latest 1.4.4'; echo $?)"

# Missing coordinator.conf fails with a clear message instead of a built-in name
no_conf_out=$(AGENT_STATE_DIR="$tmp/no-state" FLEET_TOOLCHAIN_BASELINE_HOST='' "$here/fleet-toolchain-check.sh" 2>&1)
no_conf_rc=$?
check "missing coordinator.conf exits non-zero" "$([ "$no_conf_rc" -ne 0 ] && echo 0 || echo 1)"
check "missing coordinator.conf names coordinator.conf" "$(echo "$no_conf_out" | grep -q 'coordinator.conf'; echo $?)"

# Coordinator is checked even when omitted from fleet-pull.config.json .hosts
printf '%s\n' '{"hosts":["worker-a"],"repos":[]}' > "$tmp/fleet-no-coord.json"
export FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253
coord_gap_versions="{
  \"coord-a\": {$base_tools, \"orca\": \"1.4.250\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
  \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}
}"
coord_gap_out=$(FLEET_PULL_CONFIG="$tmp/fleet-no-coord.json" FLEET_TOOLCHAIN_VERSIONS="$coord_gap_versions" \
  "$here/fleet-toolchain-check.sh" 2>&1)
check "coordinator host is checked when omitted from .hosts" \
  "$(echo "$coord_gap_out" | grep -q 'coord-a orca 1.4.250 is below latest 1.4.253'; echo $?)"

remote_bin="$tmp/remote-bin"
mkdir -p "$remote_bin"
make_tool "$remote_bin" git "git version 2.55.0"
make_tool "$remote_bin" gh "gh version 2.100.0"
make_tool "$remote_bin" jq "jq-1.7.1-apple"
make_tool "$remote_bin" python3 "Python 3.15.1"
make_tool "$remote_bin" shellcheck $'ShellCheck\nversion: 0.10.0'
make_tool "$remote_bin" bun "1.4.3"
make_tool "$remote_bin" node "v24.22.0"
make_tool "$remote_bin" orca "1.4.251"
make_tool "$remote_bin" claude "2.1.311 (Claude Code)"
make_tool "$remote_bin" agent "2026.10.22-27dcf5f"
make_tool "$remote_bin" agy "1.5.2"
make_tool "$remote_bin" grok "0.1.0"

cat > "$tmp/fake-ssh" <<EOS
#!/usr/bin/env bash
host=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    -o) shift 2 ;;
    -*) shift ;;
    *) host="\$1"; shift; break ;;
  esac
done
if [ "\$host" = "down-host" ]; then
  exit 255
fi
cmd="\${*: -1}"
PATH="$remote_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$remote_bin:/usr/bin:/bin" FLEET_ORCA_APP_BIN="$remote_bin" /bin/bash -c "\$cmd"
EOS
chmod +x "$tmp/fake-ssh"

probe_out=$(
  PATH="$fake_bin:/usr/bin:/bin" \
  FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" \
  FLEET_ORCA_APP_BIN="$fake_bin" \
  FLEET_PULL_CONFIG="$tmp/fleet-no-coord.json" \
  FLEET_TOOLCHAIN_RUN="$tmp/fake-ssh" \
  FLEET_TOOLCHAIN_VERSIONS='' \
  "$here/fleet-toolchain-check.sh" 2>&1
)
for t in git gh jq python3 shellcheck bun node orca claude agent agy; do
  check "reports older $t on worker-a via fake ssh" \
    "$(echo "$probe_out" | grep -q "worker-a $t "; echo $?)"
done
# Deliberate refuse (#1074): the probe must not check or report Codex.
check "never checks or reports codex" "$(echo "$probe_out" | grep -qi 'codex' && echo 1 || echo 0)"

# Missing tool exits non-zero
rm -f "$remote_bin/agy"
miss_out=$(
  PATH="$fake_bin:/usr/bin:/bin" \
  FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" \
  FLEET_ORCA_APP_BIN="$fake_bin" \
  FLEET_PULL_CONFIG="$tmp/fleet-no-coord.json" \
  FLEET_TOOLCHAIN_RUN="$tmp/fake-ssh" \
  FLEET_TOOLCHAIN_VERSIONS='' \
  "$here/fleet-toolchain-check.sh" 2>&1
)
miss_rc=$?
check "missing tool exits non-zero" "$([ "$miss_rc" -ne 0 ] && echo 0 || echo 1)"
check "missing tool prints missing line" "$(echo "$miss_out" | grep -q 'worker-a agy missing'; echo $?)"
make_tool "$remote_bin" agy "1.5.2"
rm -f "$remote_bin/grok"
grok_out=$(
  PATH="$fake_bin:/usr/bin:/bin" \
  FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" \
  FLEET_ORCA_APP_BIN="$fake_bin" \
  FLEET_PULL_CONFIG="$tmp/fleet-no-coord.json" \
  FLEET_TOOLCHAIN_RUN="$tmp/fake-ssh" \
  FLEET_TOOLCHAIN_VERSIONS='' \
  "$here/fleet-toolchain-check.sh" 2>&1
)
check "missing grok prints missing line" "$(echo "$grok_out" | grep -q 'worker-a grok missing'; echo $?)"
make_tool "$remote_bin" grok "0.1.0"

# Unreadable version exits non-zero
make_tool "$remote_bin" claude "error: unreadable"
unread_out=$(
  PATH="$fake_bin:/usr/bin:/bin" \
  FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" \
  FLEET_ORCA_APP_BIN="$fake_bin" \
  FLEET_PULL_CONFIG="$tmp/fleet-no-coord.json" \
  FLEET_TOOLCHAIN_RUN="$tmp/fake-ssh" \
  FLEET_TOOLCHAIN_VERSIONS='' \
  "$here/fleet-toolchain-check.sh" 2>&1
)
unread_rc=$?
check "unreadable version exits non-zero" "$([ "$unread_rc" -ne 0 ] && echo 0 || echo 1)"
check "unreadable version prints unreadable line" "$(echo "$unread_out" | grep -q 'worker-a claude version unreadable'; echo $?)"
make_tool "$remote_bin" claude "2.1.319 (Claude Code)"

# Unreachable host exits non-zero
printf '%s\n' '{"hosts":["down-host"],"repos":[]}' > "$tmp/fleet-down.json"
down_out=$(
  PATH="$fake_bin:/usr/bin:/bin" \
  FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" \
  FLEET_ORCA_APP_BIN="$fake_bin" \
  FLEET_PULL_CONFIG="$tmp/fleet-down.json" \
  FLEET_TOOLCHAIN_RUN="$tmp/fake-ssh" \
  FLEET_TOOLCHAIN_VERSIONS='' \
  "$here/fleet-toolchain-check.sh" 2>&1
)
down_rc=$?
down_cnt=$(echo "$down_out" | grep -c 'down-host')
check "unreachable host exits non-zero" "$([ "$down_rc" -ne 0 ] && echo 0 || echo 1)"
check "unreachable host prints unreachable line" "$(echo "$down_out" | grep -q 'down-host unreachable'; echo $?)"
check "unreachable host prints single line for down-host" "$([ "$down_cnt" = 1 ] && echo 0 || echo 1)"

# --apply upgrades brew tools, asdf tools, CLIs and Orca skills; a live claude on the coordinator holds Orca back
fleet_apply_host
apply_out=$(
  PATH="$fake_bin:/usr/bin:/bin" \
  FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" \
  FLEET_ORCA_APP_BIN="$fake_bin" \
  DOTFILES_DIR="$fake_dotfiles" \
  FLEET_PULL_CONFIG="$tmp/fleet-local-only.json" \
  FLEET_TOOLCHAIN_VERSIONS="{
    \"coord-a\": {$base_tools, \"orca\": \"1.4.250\", \"bun\": \"1.4.3\", \"node\": \"24.22.0\"}
  }" \
  "$fake_dotfiles/script/fleet-toolchain-check.sh" --apply 2>&1
)
check "--apply runs brew upgrade" "$(grep -q '^brew upgrade' "$apply_log"; echo $?)"
check "--apply runs bootstrap-asdf-tools" "$(grep -q '^bootstrap-asdf-tools' "$apply_log"; echo $?)"
check "--apply runs bun upgrade" "$(grep -q '^bun upgrade' "$apply_log"; echo $?)"
check "--apply runs claude update" "$(grep -q '^claude update' "$apply_log"; echo $?)"
check "--apply runs agent update" "$(grep -q '^agent update' "$apply_log"; echo $?)"
check "--apply does not run agy update (#2323)" "$(grep -q '^agy update' "$apply_log"; echo $((1 - $?)))"
check "--apply runs orca skills install --all" "$(grep -q '^orca skills install --all' "$apply_log"; echo $?)"
check "--apply skips the Orca upgrade on a coordinator with live agents" \
  "$(echo "$apply_out" | grep -q 'coord-a apply: orca upgrade skipped, live agents: claude'; echo $?)"

# 2323: --update-agy updates agy, probes the host, and names a signed out host in one notice
: > "$apply_log"
cat > "$tmp/fake-orca" <<EOS
#!/usr/bin/env bash
echo "orca \$*" >> "$apply_log"
case "\$*" in
  *"worktree list"*) echo '{"result":{"worktrees":[{"path":"/w","isMainWorktree":true}]}}' ;;
  *"terminal create"*) echo '{"result":{"terminal":{"handle":"t1"}}}' ;;
  *"terminal read"*) cat "$tmp/probe-screen" ;;
  *) echo '{}' ;;
esac
EOS
chmod +x "$tmp/fake-orca"
mkdir -p "$tmp/real-py"; ln -sf "$(PATH=/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin command -v python3)" "$tmp/real-py/python3" # the probe parses with the real python3, not the fake tool
run_update_agy() { # <screen text>
  printf '%s\n' "$1" > "$tmp/probe-screen"; rm -f "$tmp/agy-state.json"
  PATH="$tmp/real-py:$fake_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" DOTFILES_DIR="$fake_dotfiles" \
    FLEET_PULL_CONFIG="$tmp/fleet-local-only.json" ORCA_CLI_COMMAND="$tmp/fake-orca" AGY_UNAVAILABLE_STATE="${AGY_STATE_OVERRIDE:-$tmp/agy-state.json}" \
    FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}}" \
    "$fake_dotfiles/script/fleet-toolchain-check.sh" --update-agy 2>&1
}
cp "$here/agy-signin.py" "$fake_dotfiles/script/"
out_in=$(run_update_agy 'gemini-3.5-flash  Gemini 3.5 Flash')
check "--update-agy runs agy update" "$(grep -q '^agy update' "$apply_log"; echo $?)"
check "--update-agy probes agy models in an Orca terminal" "$(grep 'terminal create' "$apply_log" | grep -q 'agy.* models'; echo $?)"
check "--update-agy says only the clean line when the host is still signed in" "$([ "$out_in" = 'fleet-toolchain-check: clean' ]; echo $?)"
out_out=$(run_update_agy 'Please sign in to view available models')
check "--update-agy names the signed out host in one notice" "$([ "$(echo "$out_out" | grep -c 'signed agy out on: coord-a')" = 1 ]; echo $?)"
check "--update-agy marks the signed out host unavailable" "$(grep -q coord-a "$tmp/agy-state.json"; echo $?)"
out_unk=$(run_update_agy 'something else')
printf 'x' > "$tmp/not-a-dir"
out_ro=$(AGY_STATE_OVERRIDE="$tmp/not-a-dir/state.json" run_update_agy 'Please sign in to view available models')
check "--update-agy reports a mark it could not write" "$(echo "$out_ro" | grep -q 'could not be marked agy-unavailable'; echo $?)"
mkdir -p "$tmp/ro-state"; printf '{"coord-a":{"until":9999999999}}' > "$tmp/ro-state/state.json"; chmod 555 "$tmp/ro-state"
out_clr=$(AGY_STATE_OVERRIDE="$tmp/ro-state/state.json" run_update_agy 'gemini-3.5-flash  Gemini 3.5 Flash')
chmod 755 "$tmp/ro-state"
check "--update-agy reports a mark it could not clear" "$(echo "$out_clr" | grep -q 'could not be cleared'; echo $?)"
check "--update-agy reports an unknown probe result" "$(echo "$out_unk" | grep -q 'sign-in state unknown'; echo $?)"
agy_left() { left_has "$1" 1 "$2"; echo $?; } # run_update_agy's exit code is checked once, below
check "2473 T11 row 21: a signed out agy is in the closing line" "$(agy_left "$out_out" 'coord-a agy signed out, sign in: agy-signin-host.sh coord-a')"
check "2473 T11 row 22: a mark not written is in the closing line" "$(agy_left "$out_ro" 'coord-a agy-unavailable mark not written')"
check "2473 T11 row 23: a mark not cleared is in the closing line" "$(agy_left "$out_clr" 'coord-a agy-unavailable mark not cleared')"
check "2473 T11 row 24: an unknown sign-in is in the closing line" "$(agy_left "$out_unk" 'coord-a agy sign-in unknown')"
out=$(run_update_agy 'Please sign in to view available models'); rc=$?
check "2473 T11 a signed out agy exits 1 with its closing line" "$(left_has "$out" "$rc" 'agy signed out'; echo $?)"
cp "$fake_bin/agy" "$tmp/agy.ok"
printf '#!/usr/bin/env bash\necho "download failed" >&2\nexit 1\n' > "$fake_bin/agy"
out=$(run_update_agy 'gemini-3.5-flash'); rc=$?
cp "$tmp/agy.ok" "$fake_bin/agy"
check "2473 row 20: a failed agy update is in the closing line" "$(left_has "$out" "$rc" 'coord-a agy update failed: download failed'; echo $?)"

# 842: --apply prints a failing command, swaps Apple jq for Homebrew jq,
# and moves a peer below the coordinator to the coordinator's claude and bun, never past it
fleet_peer_host
peer_apply_out=$(
  PATH="$fake_bin:/usr/bin:/bin" \
  FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" \
  FLEET_ORCA_APP_BIN="$fake_bin" \
  DOTFILES_DIR="$fake_dotfiles" \
  FLEET_PULL_CONFIG="$tmp/fleet-peer.json" \
  FLEET_TOOLCHAIN_RUN="$tmp/peer-ssh" \
  FLEET_TOOLCHAIN_VERSIONS="{
    \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
    \"worker-a\": {${base_tools/2.1.319/2.1.300}, \"orca\": \"1.4.253\", \"bun\": \"1.4.2\", \"node\": \"24.22.1\"}
  }" \
  "$fake_dotfiles/script/fleet-toolchain-check.sh" --apply 2>&1
)
peer_apply_rc=$?
check "842 --apply prints the failing command and its error" \
  "$(echo "$peer_apply_out" | grep -q 'coord-a apply: claude update failed: network down'; echo $?)"
check "2473 row 9: a failed apply step is in the closing line" \
  "$(left_has "$peer_apply_out" "$peer_apply_rc" 'coord-a apply: claude update failed: network down'; echo $?)"
check "842 --apply failure exits non-zero" "$([ "$peer_apply_rc" -ne 0 ] && echo 0 || echo 1)"
check "842 --apply installs Homebrew jq over Apple jq" "$(grep -q '^brew install jq' "$peer_log"; echo $?)"
check "842 peer below the coordinator installs the coordinator's claude" \
  "$(grep -q '^claude install 2.1.319' "$peer_log"; echo $?)"
check "842 peer below the coordinator installs the coordinator's bun" \
  "$(grep -q 'bun-install .*bun-v1.4.4' "$peer_log"; echo $?)"
check "842 peer never runs claude update or bun upgrade" \
  "$(grep -qE '^(claude update|bun upgrade)' "$peer_log" && echo 1 || echo 0)"
check "842 successful peer commands stay quiet" \
  "$(echo "$peer_apply_out" | grep -q 'worker-a apply' && echo 1 || echo 0)"

# 842: a peer level with or above the coordinator keeps its claude and bun; a login banner is not a failure
: > "$peer_log"
sed 's|^PATH=|echo "Welcome to worker-a"; PATH=|' "$tmp/peer-ssh" > "$tmp/peer-ssh-banner"; chmod +x "$tmp/peer-ssh-banner"
ahead_out=$(
  PATH="$fake_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" FLEET_ORCA_APP_BIN="$fake_bin" \
  DOTFILES_DIR="$fake_dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-peer.json" FLEET_TOOLCHAIN_RUN="$tmp/peer-ssh-banner" \
  FLEET_TOOLCHAIN_VERSIONS="{
    \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
    \"worker-a\": {${base_tools/2.1.319/2.1.320}, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}
  }" \
  "$fake_dotfiles/script/fleet-toolchain-check.sh" --apply 2>&1
)
check "842 peer above the coordinator keeps claude and bun" \
  "$(grep -qE '^(claude|bun) |bun-install' "$peer_log" && echo 1 || echo 0)"
check "842 a login banner on a peer is not an apply failure" \
  "$(echo "$ahead_out" | grep -q 'worker-a apply' && echo 1 || echo 0)"

rm "$fake_bin/uname"
# 842: an apply that dies on the host prints its exit and last error line
printf '#!/usr/bin/env bash\necho "Connection reset by peer" >&2\nexit 255\n' > "$tmp/dead-ssh"; chmod +x "$tmp/dead-ssh"
dead_out=$(
  PATH="$fake_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" FLEET_ORCA_APP_BIN="$fake_bin" \
  DOTFILES_DIR="$fake_dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-peer.json" FLEET_TOOLCHAIN_RUN="$tmp/dead-ssh" \
  FLEET_TOOLCHAIN_VERSIONS="{
    \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
    \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}
  }" \
  "$fake_dotfiles/script/fleet-toolchain-check.sh" --apply 2>&1
)
dead_rc=$?
check "842 a dead ssh during apply is printed" \
  "$(echo "$dead_out" | grep -q 'worker-a apply: stopped with exit 255: Connection reset by peer'; echo $?)"
check "2473 T14 row 13: ssh dying mid apply is in the closing line" \
  "$(left_has "$dead_out" "$dead_rc" 'worker-a apply stopped with exit 255'; echo $?)"

# 842: a peer runs bootstrap from its own home, not the coordinator's absolute path
home_a="$tmp/home-a"; home_b="$tmp/home-b"
mkdir -p "$home_a/dotfiles/script/lib" "$home_b/dotfiles/script"
cp "$fake_dotfiles/script/fleet-toolchain-check.sh" "$home_a/dotfiles/script/"
cp "$fake_dotfiles/script/lib/find-orca-dir.sh" "$fake_dotfiles/script/lib/app-path.sh" "$fake_dotfiles/script/lib/orca-daemon.sh" "$home_a/dotfiles/script/lib/"
printf '#!/usr/bin/env bash\necho peer-bootstrap >> %q\n' "$peer_log" > "$home_b/dotfiles/script/bootstrap-asdf-tools.sh"
sed "s|/bin/bash -c|HOME=$home_b /bin/bash -c|" "$tmp/peer-ssh" > "$tmp/peer-ssh-home"; chmod +x "$tmp/peer-ssh-home"
: > "$peer_log"
HOME="$home_a" PATH="$fake_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" FLEET_ORCA_APP_BIN="$fake_bin" \
  DOTFILES_DIR="$home_a/dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-peer.json" FLEET_TOOLCHAIN_RUN="$tmp/peer-ssh-home" \
  FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
    \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}}" \
  "$home_a/dotfiles/script/fleet-toolchain-check.sh" --apply >/dev/null 2>&1
check "842 peer runs bootstrap from its own home" "$(grep -q '^peer-bootstrap' "$peer_log"; echo $?)"

# 842: --apply upgrades Orca on an idle peer below the coordinator to the coordinator's version,
# and skips a peer with live agents, naming them
orca_bin_dir="$tmp/orca-peer-bin"; mkdir -p "$orca_bin_dir" "$tmp/apps/Orca.app/Contents"
orca_log="$tmp/orca-apply.log"
echo old > "$tmp/apps/Orca.app/Contents/version"
for cli in brew bun claude agent agy orca pkill open; do
  cat > "$orca_bin_dir/$cli" <<EOS
#!/usr/bin/env bash
[ "\${1:-}" = "--version" ] && { echo "1.0.0"; exit 0; }
echo "\$STUB_HOST $cli \$*" >> "$orca_log"
EOS
  chmod +x "$orca_bin_dir/$cli"
done
cat > "$orca_bin_dir/uname" <<EOS
#!/usr/bin/env bash
case "\${1:-}" in -m) echo "\${FAKE_UNAME_M:-arm64}" ;; *) echo "\${FAKE_UNAME_S:-Darwin}" ;; esac
EOS
cat > "$orca_bin_dir/ps" <<EOS
#!/usr/bin/env bash
case "\$*" in
  *pid=,ppid=,args=*) echo "    1     0 /sbin/launchd" ;;
  *ppid*) echo 1 ;;
  *-p*) echo "\${FAKE_COMM:-bash}" ;;
  *) printf '%s\n' "\${FAKE_PS:-/usr/sbin/sshd}" ;;
esac
EOS
cat > "$orca_bin_dir/curl" <<EOS
#!/usr/bin/env bash
echo "\$STUB_HOST curl \$*" >> "$orca_log"
while [ \$# -gt 0 ]; do [ "\$1" = -o ] && { echo zip > "\$2"; shift; }; shift; done
EOS
cat > "$orca_bin_dir/ditto" <<EOS
#!/usr/bin/env bash
echo "\$STUB_HOST ditto \$*" >> "$orca_log"
mkdir -p "\${*: -1}/Orca.app/Contents" && echo new > "\${*: -1}/Orca.app/Contents/version"
EOS
cat > "$orca_bin_dir/yay" <<EOS
#!/usr/bin/env bash
echo "\$STUB_HOST yay \$*" >> "$orca_log"
[ "\${1:-}" = -Si ] && printf 'Name            : stably-orca-bin\nVersion         : %s-1\n' "\${FAKE_AUR:-1.4.253}"
exit 0
EOS
chmod +x "$orca_bin_dir/uname" "$orca_bin_dir/ps" "$orca_bin_dir/curl" "$orca_bin_dir/ditto" "$orca_bin_dir/yay"
fake_asdf "$orca_bin_dir"
cat > "$tmp/orca-ssh" <<EOS
#!/usr/bin/env bash
while [ \$# -gt 0 ]; do case "\$1" in -o) shift 2 ;; -*) shift ;; *) host=\$1; shift; break ;; esac; done
STUB_HOST=\$host FLEET_PROBE_OS="\${FAKE_UNAME_S:-Darwin}" FLEET_PROBE_PS_CMD="$orca_bin_dir/ps" PATH="$orca_bin_dir:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$orca_bin_dir:/usr/bin:/bin" FLEET_ORCA_APP_BIN="$orca_bin_dir" \
  FLEET_ORCA_APP="$tmp/apps/Orca.app" /bin/bash -c "\${*: -1}"
EOS
chmod +x "$tmp/orca-ssh"
mkdir -p "$tmp/coord-apps/Orca.app/Contents"
orca_apply() { # <worker orca> -> output of --apply with coord-a (local, logged as "local") at 1.4.253 and latest 1.4.255
  STUB_HOST=local FLEET_PROBE_OS="${FAKE_UNAME_S:-Darwin}" FLEET_PROBE_PS_CMD="$orca_bin_dir/ps" PATH="$orca_bin_dir:$fake_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$orca_bin_dir:$fake_bin:/usr/bin:/bin" \
    FLEET_ORCA_APP_BIN="$orca_bin_dir" FLEET_ORCA_APP="$tmp/coord-apps/Orca.app" \
    DOTFILES_DIR="$fake_dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-peer.json" FLEET_TOOLCHAIN_RUN="$tmp/orca-ssh" \
    FLEET_TOOLCHAIN_LATEST_ORCA=1.4.255 \
    FLEET_TOOLCHAIN_VERSIONS="{
      \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
      \"worker-a\": {$base_tools, \"orca\": \"$1\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}
    }" \
    "$fake_dotfiles/script/fleet-toolchain-check.sh" --apply 2>&1
}
: > "$orca_log"
orca_out=$(orca_apply 1.4.251)
check "842 idle macOS peer downloads the coordinator's Orca, not latest" \
  "$(grep -q '^worker-a curl .*releases/download/v1.4.253/Orca-1.4.253-arm64-mac.zip' "$orca_log"; echo $?)"
check "842 idle macOS peer gets the new Orca.app in place" \
  "$(grep -qx new "$tmp/apps/Orca.app/Contents/version"; echo $?)"
check "842 idle peer reports the Orca upgrade" \
  "$(echo "$orca_out" | grep -q 'worker-a apply: orca upgraded to 1.4.253'; echo $?)"
: > "$orca_log"
FAKE_UNAME_M=x86_64 orca_apply 1.4.251 >/dev/null
check "842 Intel macOS peer downloads the x64 zip" \
  "$(grep -q '^worker-a curl .*/Orca-1.4.253-mac.zip' "$orca_log"; echo $?)"
: > "$orca_log"
orca_out=$(FAKE_PS=$'/usr/sbin/sshd\n2.1.319\nclaude --dangerously-skip-permissions' orca_apply 1.4.251)
check "842 peer with live agents is skipped and named" \
  "$(echo "$orca_out" | grep -q 'worker-a apply: orca upgrade skipped, live agents: claude'; echo $?)"
check "842 peer with live agents downloads nothing" "$(grep -q '^worker-a curl' "$orca_log" && echo 1 || echo 0)"
out=$(FAKE_PS=$'/usr/sbin/sshd\nclaude' orca_apply 1.4.251); rc=$?
# this fixture also leaves real findings (brew bun kept), so the run still exits 1 and the skip sits in the deferred= part
last=$(tail -1 <<<"$out")
check "2473 row 12, 2586: an Orca upgrade held back by live agents is listed as deferred, not as a failure" \
  "$([[ $last == *'deferred='*'worker-a orca upgrade skipped, live agents: claude'* ]] && [[ ${last%%deferred=*} != *'orca upgrade skipped'* ]]; echo $?)"
check "1577 peer with only grok live is skipped and named" \
  "$(FAKE_PS=$'/usr/sbin/sshd\ngrok' orca_apply 1.4.251 | grep -q 'worker-a apply: orca upgrade skipped, live agents: grok'; echo $?)"
check "1577 TOOLS lists grok" "$(grep -q '^TOOLS=.*\bgrok\b' "$here/fleet-toolchain-check.sh"; echo $?)"
check "1577 header names grok among the live agents" "$(grep -q 'agy or grok process' "$here/fleet-toolchain-check.sh"; echo $?)"

# 1578: usage and unknown arguments stop before the config is read or ssh is opened
ssh_log="$tmp/args-ssh.log"; : > "$ssh_log"
printf '#!/usr/bin/env bash\necho ssh >> "%s"\n' "$ssh_log" > "$tmp/args-ssh"; chmod +x "$tmp/args-ssh"
args_run() { FLEET_PULL_CONFIG="$tmp/missing-config.json" FLEET_TOOLCHAIN_RUN="$tmp/args-ssh" "$here/fleet-toolchain-check.sh" "$@" 2>&1; }
for a in -h --help; do
  out=$(args_run "$a"); rc=$?
  check "1578 $a prints usage, exits 0" "$([ "$rc" = 0 ] && echo "$out" | grep -qF 'Usage: fleet-toolchain-check.sh [--apply]'; echo $?)"
done
for a in --bogus --aply -apply; do
  out=$(args_run "$a"); rc=$?
  check "1578 $a exits 2 with usage" "$([ "$rc" = 2 ] && echo "$out" | grep -qF 'Usage: fleet-toolchain-check.sh [--apply]'; echo $?)"
done
out=$(args_run --apply extra); rc=$?
check "1578 a second argument exits 2 with usage" "$([ "$rc" = 2 ] && echo "$out" | grep -qF 'Usage: fleet-toolchain-check.sh [--apply]'; echo $?)"
check "1578 bad arguments never open ssh" "$([ -s "$ssh_log" ] && echo 1 || echo 0)"

: > "$orca_log"
# Deliberate refuse (#1074): a Codex process is not a live agent, so it does not skip the Orca upgrade.
orca_out=$(FAKE_PS=$'/opt/homebrew/bin/codex exec' orca_apply 1.4.251)
check "codex alone does not skip the Orca upgrade" \
  "$(echo "$orca_out" | grep -q 'orca upgrade skipped' && echo 1 || echo 0)"
check "codex alone still upgrades Orca" \
  "$(echo "$orca_out" | grep -q 'worker-a apply: orca upgraded to 1.4.253'; echo $?)"
: > "$orca_log"
orca_out=$(FAKE_COMM=/Applications/Orca.app/Contents/MacOS/Orca orca_apply 1.4.251)
check "842 a run inside Orca never kills its own Orca" \
  "$(echo "$orca_out" | grep -q 'worker-a apply: orca upgrade skipped, running inside Orca'; echo $?)"
check "842 a run inside Orca downloads nothing" "$(grep -qE '^worker-a (curl|pkill)' "$orca_log" && echo 1 || echo 0)"
: > "$orca_log"
echo old > "$tmp/apps/Orca.app/Contents/version"
cat > "$orca_bin_dir/ditto.empty" <<EOS
#!/usr/bin/env bash
echo "\$STUB_HOST ditto" >> "$orca_log"
EOS
mv "$orca_bin_dir/ditto" "$orca_bin_dir/ditto.real"; mv "$orca_bin_dir/ditto.empty" "$orca_bin_dir/ditto"; chmod +x "$orca_bin_dir/ditto"
orca_out=$(orca_apply 1.4.251)
mv "$orca_bin_dir/ditto.real" "$orca_bin_dir/ditto"
check "842 a bad release zip keeps the old Orca.app" "$(grep -qx old "$tmp/apps/Orca.app/Contents/version"; echo $?)"
check "842 a bad release zip leaves Orca running" "$(grep -q '^worker-a pkill' "$orca_log" && echo 1 || echo 0)"
check "842 a bad release zip is printed" \
  "$(echo "$orca_out" | grep -q 'worker-a apply: orca upgrade 1.4.253 failed: no Orca.app in Orca-1.4.253-arm64-mac.zip'; echo $?)"
: > "$orca_log"
orca_out=$(FAKE_UNAME_S=Linux orca_apply 1.4.251)
check "842 idle Arch peer installs stably-orca-bin" \
  "$(grep -q '^worker-a yay -S .*stably-orca-bin' "$orca_log"; echo $?)"
: > "$orca_log"
orca_out=$(FAKE_UNAME_S=Linux FAKE_AUR=1.4.255 orca_apply 1.4.251)
check "842 Arch peer never installs an AUR Orca other than the coordinator's" \
  "$(grep -q '^worker-a yay -S ' "$orca_log" && echo 1 || echo 0)"
check "842 Arch AUR mismatch is printed" \
  "$(echo "$orca_out" | grep -q 'worker-a apply: orca upgrade 1.4.253 failed: AUR has 1.4.255'; echo $?)"
: > "$orca_log"
mv "$orca_bin_dir/yay" "$orca_bin_dir/yay.off"
orca_out=$(FAKE_UNAME_S=Linux orca_apply 1.4.251); orca_rc=$?
mv "$orca_bin_dir/yay.off" "$orca_bin_dir/yay"
check "842 Linux without yay is skipped, not failed" \
  "$(echo "$orca_out" | grep -q 'worker-a apply: orca upgrade skipped, no yay on this host'; echo $?)"
check "842 Linux without yay exits 1, the skip is left for the owner" "$([ "$orca_rc" = 1 ]; echo $?)"
: > "$orca_log"
orca_apply 1.4.253 >/dev/null
check "842 peer level with the coordinator leaves Orca alone" "$(grep -qE '^worker-a (curl|yay)' "$orca_log" && echo 1 || echo 0)"
check "842 idle coordinator below latest upgrades Orca to latest" \
  "$(grep -q '^local curl .*releases/download/v1.4.255/' "$orca_log"; echo $?)"
: > "$orca_log"
orca_apply 1.4.256 >/dev/null
check "842 peer above the coordinator is never downgraded" "$(grep -qE '^worker-a (curl|yay)' "$orca_log" && echo 1 || echo 0)"

echo "$pass passed, $fail failed"; [ "$fail" = 0 ]
